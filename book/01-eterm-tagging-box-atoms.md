# ERL-01｜值、进程与邮箱｜Eterm 位标记、立即数、Boxed 堆对象与全局 Atom 表

> **一句话**：BEAM 把所有运行时值统一压进单个 64-bit 机器字 `Eterm`，借 8 字节对齐空出的低 2/4/6 位区分立即数、列表指针、装箱堆对象与字面量标记，既让 60-bit 整数、Atom 与本地 PID 零堆分配流转，也把全局 Atom 表「只增不回收」的设计锚定成全节点最锋利的硬崩溃红线。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的 `Eterm` 三级位标记编码、Small Int 与 Bignum 装箱跃迁、16 槽位 Header Subtag 的 GC 边界、Ordinary/Magic Reference 对齐位区分技巧，以及全局 `erts_atom_table` 双路径索引与字面量存储机制拆解到源码行级，帮助排查「64-bit 业务 ID 引发三倍堆膨胀」「动态 Atom 泄漏打满表致整节点硬崩溃」「误把 `binary_to_term([safe])` 当不可信反序列化唯一防线」三类线上顽疾。
>
> 使用方式：可顺读建立从单机器字位布局到全局符号表的完整模型，也可直接对照末节 Runbook 核查线上 `atom_count` 增速、大整数装箱率与反序列化边界。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（低 2/4/6 位标签把类型检测压进 1–2 条指令）**：OTP 29.2 在 `erl_term.h` 用 2-bit Primary Tag 划分 `HEADER`（`0b00`）、`LIST`（`0b01`）、`BOXED`（`0b10`）与 `IMMED1`（`0b11`），再由 4-bit `IMMED1` 与 6-bit `IMMED2` 细分本地 PID/Port、Small Int、Atom、Catch 与 Nil [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)。因 Small Int 取全 1 编码 `0x0F`，`is_both_small(x, y)` 只需一次按位与加比较；BeamAsm JIT 在已知 `Number` 类型时进一步缩减为单条 `test reg, 1` [[18]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_arith.cpp)。
- **结论 2（60-bit 立即数与 64-bit 整数之间存在隐形三倍扩容台阶）**：64-bit BEAM 将 `SMALL_BITS` 定为 60 位，有符号范围为 $`[-2^{59}, 2^{59}-1]`$（-576,460,752,303,423,488 至 576,460,752,303,423,487，保底 17 位十进制数）。Snowflake ID、纳秒时间戳或 64-bit 哈希一旦越过 $`2^{59}-1`$，ERTS 立刻分配 2 词（16 B）Bignum [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/big.h)；100 万元素元组内存由 Small Int 的 7.63 MiB 增至 22.89 MiB（3.00x）。
- **结论 3（Header 4-bit Subtag 划清 GC 递归扫描与整块跳过边界）**：堆上 Boxed 对象均以 `0b00` 主标签 Header 词打头，bits 5..2 为 16 槽位 Subtag。仅 `0b0000 ARITYVAL`（Tuple）与 OTP 29 启用的 `0b0111 RECORD`（Native Record）属透明头，由 GC 逐词扫描；其余 Bignum、Float、Ref、Bitstring 与 External Thing 均为不透明 Thing，GC 按 `thing_arityval` 整块搬移并跃过 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.c)。
- **结论 4（全局 Atom 表用「只增不减」换来无锁读与单周期相等判断，但上限即硬中止）**：`erts_atom_table` 维护按 1,024 槽分页的 `seg_table`（无锁 $`O(1)`$ 读）与 Fibonacci 散列哈希表（`atom_table_lock` 保护） [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/index.h)[[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/hash.h)。`atom_to_binary/2` 零拷贝返回全局字面量 `u.bin` [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_unicode.c)；但槽位触达默认上限 `ATOM_LIMIT = 1,048,576`（`+t` 最高 2,147,483,647）时，`index_put_entry()` 直接调用 `erts_exit(ERTS_DUMP_EXIT, ...)` 终止整台虚拟机 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/index.c)。
- **结论 5（OTP 28 解除 255 字节源码限制后，动态 Atom 防线仍是首要安全课题）**：OTP 28 PR `#8913` 取消源码 255 字节限制，保留 255 字符上限（UTF-8 最长 1,020 字节） [[23]](https://github.com/erlang/otp/pull/8913)。2026 年 Plug.Cowboy HTTP/2 `:scheme`（`CVE-2026-32688`）、RabbitMQ JSON `atomize_keys`（`CVE-2026-67229`）与 OTP `inets` ESI 前缀自馈放大（`CVE-2026-116382`）表明：外源文本优先保留 Binary 或走显式白名单，且 `binary_to_term([safe])` 仅拦截新 Atom 而非完整沙箱 [[30]](https://erlef.github.io/security-wg/secure_coding_and_deployment_hardening/atom_exhaustion)。

从四维视角看，本篇在结构上剖开 64-bit `Eterm` 三级位域、16 槽位 Header Subtag、三类 Reference 重叠布局与 `IndexTable` 分页索引；在时序上追踪动态 Atom 穿越读锁、写锁与 `global_literal_lock` 直至 `erts_exit` 的硬中止链路；在成本上量化 60-bit 跨界装箱 3.00x 膨胀、Bignum 词耗阶梯、Atom 表满载内存（88.01 MiB 至 1,172.01 MiB）与崩溃倒计时；在演进上回溯 BEAM 值表示从 32-bit Latin-1 标签到 OTP 28 长 UTF-8 原子与 OTP 29 Native Record 的四代变迁。

![BEAM 值模型演进：从 32 位标签到全 UTF-8 字面量](assets/01-eterm-tagging-box-atoms/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 动态类型语言为何不必给每个整数分配堆对象？ | 2/4/6-bit `Eterm`、`TAG_LITERAL_PTR`、JIT 单指令标签检测 | `erlang:system_info(wordsize)`、`literal_test` |
| 第 2 章 | 为什么 64-bit 业务 ID 悄悄吃掉三倍进程内存？ | `SMALL_BITS = 60`、`IS_SSMALL`、本地 vs 远端 PID/Port | `erts_debug:flat_size/1`、`max_integer` |
| 第 3 章 | GC 如何在毫秒内分辨堆上是指针还是原始字节？ | `header_is_transparent` vs `header_is_thing`、Ref 对齐重叠 | `erts_debug:size/1`、`process_info(Pid, memory)` |
| 第 4 章 | 为什么 Atom 表从不回收，且 `[safe]` 仍不够安全？ | `IndexTable` 分页、Fibonacci 散列、全局字面量零拷贝 | `erlang:system_info(atom_count)`、`atom_limit` |
| 第 5 章 | 一条请求或 15 MB JSON 如何打死整台 BEAM 节点？ | Plug.Cowboy、RabbitMQ、OTP `inets` 三起事故 + 网关算例 | `erl_crash.dump`（`=atoms` / `=index_table`） |
| 第 6 章 | 上线前与排障中按什么红线守住值内存与 Atom 表？ | 12 项量化核查与灰度压测基线 | `recon` / `telemetry` / `Credo` |

---

## 第 1 章 · 64-bit Eterm 三级位标记方案：用低 2/4/6 位区分万千运行时类型

### 1.1 为什么 BEAM 放弃统一堆对象头，把类型压进单个机器字

动态类型虚拟机面对的首个底层抉择在于「变量槽位里存什么」。CPython 等装箱模型将所有值表示为堆上 `PyObject` 指针，小整数与短标识都背负 16 B 引用计数与类型头。而在 Share-Nothing 的 BEAM 中，百万轻量进程各持独立小堆且消息传递伴随深拷贝，若连计数器与 `ok`/`error` 标签都需堆分配对象头，缓存命中率与每进程基线将承受沉重负担 [[24]](https://github.com/happi/theBeamBook)。

BEAM 的解法是「带标签指针与立即数混编」。在 64-bit（`ARCH_64`）下，一切 Erlang 值无论位于寄存器、栈槽、元组或 Cons 单元，均表现为单个 64-bit 无符号机器字 `typedef UWord Eterm`（8 B）。由于堆分配按 8 字节对齐，合法堆指针的最低 3 位（bits 2..0）恒为 `0b000`。ERTS 征用这片低位空间，把「指针还是立即数」「Cons 还是普通堆对象」「是否位于字面量区」直接编码进句柄本身，换来三项直接收益：

- **热路径零堆分配**：60-bit 整数、Atom、空列表 `[]`、本地 PID 与本地 Port 全作立即数装进单字 `Eterm`，传参、入栈、发消息仅复制 8 B，不触碰 `htop` 与 GC [[21]](https://www.erlang.org/doc/system/memory.html)。
- **槽位定长统一**：X/Y 寄存器与元组槽位无需平行类型位图，Cheney 复制式 GC 读单字测低 2 位即可立判放过或搬移。
- **寻址偏移融合**：取真实堆地址只需常量减法（如 `x - TAG_PRIMARY_BOXED`），在 x86-64/ARM64 上可直接融进基址负偏移寻址（如 `mov rax, [rbx - 2]`）。

调试构建中，`erl_term.h:39–53` 开启 `ET_DEBUG`，将 `boxed_val`、`list_val`、`atom_val` 等宏替换为带源码行号断言的 `checked_*` 函数，防止 C 代码误解引用立即数；发布版中 `ET_DEBUG = 0`，宏内联为单条位运算或减法指令，零调试开销。

### 1.2 三级位宽精算：2-bit Primary、4-bit Immed1 与 6-bit Immed2

OTP 29.2 的 `erts/emulator/beam/erl_term.h:55–91` 定义了完整的三级位标记表 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)：

```c
/* erts/emulator/beam/erl_term.h (OTP 29.2) */
#define _TAG_PRIMARY_SIZE   2
#define _TAG_PRIMARY_MASK   0x3
#define TAG_PRIMARY_HEADER  0x0   /* 00: 仅现于堆对象首词，绝不流入寄存器 */
#define TAG_PRIMARY_LIST    0x1   /* 01: 指向 2-word Cons cell (CAR/CDR) */
#define TAG_PRIMARY_BOXED   0x2   /* 10: 指向带 HEADER 首词的堆对象 */
#define TAG_PRIMARY_IMMED1  0x3   /* 11: 立即数家族，再看高 2 位 */

#define _TAG_IMMED1_SIZE    4
#define _TAG_IMMED1_MASK    0xF
#define _TAG_IMMED1_PID     ((0x0 << 2) | 0x3)  /* 0011 = 0x3: 本节点 PID */
#define _TAG_IMMED1_PORT    ((0x1 << 2) | 0x3)  /* 0111 = 0x7: 本节点 Port */
#define _TAG_IMMED1_IMMED2  ((0x2 << 2) | 0x3)  /* 1011 = 0xB: 二级立即数分支 */
#define _TAG_IMMED1_SMALL   ((0x3 << 2) | 0x3)  /* 1111 = 0xF: 60-bit Small Int */

#define _TAG_IMMED2_SIZE    6
#define _TAG_IMMED2_MASK    0x3F
#define _TAG_IMMED2_ATOM    ((0x0 << 4) | 0xB)  /* 001011 = 0x0B: 58-bit Atom 索引 */
#define _TAG_IMMED2_CATCH   ((0x1 << 4) | 0xB)  /* 011011 = 0x1B: 栈内 Catch 标记 */
#define _TAG_IMMED2_NIL     ((0x3 << 4) | 0xB)  /* 111011 = 0x3B: 空列表 [] */
```

![64 位 Eterm 三级位标记：低 2/4/6 位划定全类型空间](assets/01-eterm-tagging-box-atoms/fig-02.svg)

每一处编码选值都对应明确的指令级优化：

1. **全 1 编码实现双操作数合并检测**：二元算术与比较需同时确认两数均为立即数或 Small Int。因 `TAG_PRIMARY_IMMED1 = 0b11`、`_TAG_IMMED1_SMALL = 0b1111`，按位与结果仍为全 1 当且仅当两数各自为全 1，`erl_term.h:183–185` 与 `284–285` 直接写出零分支合并宏：
   ```c
   #define is_both_immed(x,y)  ((((x) & (y)) & 0x3) == 0x3)
   #define is_both_small(x,y)  (((x) & (y) & 0xF) == 0xF)
   ```
   只需一条 `and`、一条 `and imm` 和一次比较即可同时检验左右两个寄存器。
2. **BeamAsm JIT 将类型推导压至单比特测试**：OTP 25 起编译器向 BeamAsm 传递 SSA 类型流。`jit/x86/instr_arith.cpp:44–56` 展示：若已知操作数必为 `Number`（只能是 Small Int `...1111` 或 Boxed Bignum/Float `...10`），Small Int 的 bit 0 为 1 而一切 Boxed 数字的 bit 0 为 0，于是 `emit_is_small()` 连掩码比较都省去，仅生成单条 `test` 指令 [[18]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_arith.cpp)：
   ```c
   /* erts/emulator/beam/jit/x86/instr_arith.cpp (OTP 29.2) */
   if (always_small(Arg)) {
       comment("skipped test for small operand since it is always small");
   } else if (always_one_of<BeamTypeId::Number>(Arg)) {
       comment("simplified test for small operand since it is a number");
       a.test(Reg.r8(), imm(TAG_PRIMARY_LIST)); /* 仅测 bit 0 */
       a.short_().je(fail);
   }
   ```
   同理，在排除仅现于堆首的 `0b00 HEADER` 后，`erl_term.h:203` 与 `223` 把 `_is_not_boxed(x)` 写作 `(x) & 0x1`（合法值中唯有 `0b10 BOXED` 的 bit 0 为 0），把 `_unchecked_is_not_list(x)` 写作 `(x) & 0x2`（唯有 `0b01 LIST` 的 bit 1 为 0），指针分类压成单比特测试。
3. **`LIST` 独占主标签免去 Cons Header**：Cons 单元无 Header 词，仅由紧邻两词 `[CAR, CDR]`（16 B）组成，比装箱对象省去 33.3% 头部开销，且 `[H | T]` 模式匹配无需二次解引用读 Header Subtag。
4. **`0b00` 主标签复用 `HEADER`、`CP` 与 `THE_NON_VALUE`**：栈上函数返回地址 `CP` 按 4 字节以上对齐，低 2 位恒为 `0b00`（`is_CP(x)`），与堆区的 `HEADER` 在地址空间上天然隔离。错误哨兵 `THE_NON_VALUE` 在发布版为 `0x0`，在 `ET_DEBUG` 下改用非零的 `_make_header(0, _TAG_HEADER_FLOAT)` 揪出误假设零值的 C 代码；GC 阶段它还会覆写进已搬移 Cons 的 `CAR` 充当转发标记（Forwarding Marker），将新地址写入 `CDR` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)。

### 1.3 第 2 位字面量标记 `TAG_LITERAL_PTR` 与地址范围检测双路线

64-bit 下 8 字节对齐空出低 3 位（`TAG_PTR_MASK__ = 0x7`），Primary Tag 只用 bits 1..0，bit 2（`0x4`）遂作可选的字面量标记 `TAG_LITERAL_PTR`。模块常量、Atom 文本与 `persistent_term` 数据均存放在只读字面量区（`literal_alloc`），发送消息或 GC 只要 $`O(1)`$ 判出字面量指针，便可直接复制指针跳过深拷贝。OTP 29.2 在 `global.h:1573–1590` 依据 OS 能力提供两条实现，线上可用 `erlang:system_info(literal_test)` 查询 [[20]](https://www.erlang.org/doc/apps/erts/erlang.html)：

- **`range` 路线（现代 64-bit Linux/macOS 默认）**：支持按需提交的虚拟地址预留（`ERTS_HAVE_OS_PHYSICAL_MEMORY_RESERVATION`）时，ERTS 经 `erts_literal_mmapper` 预留连续区间并 `#undef TAG_LITERAL_PTR`；判定字面量仅做无符号范围比较 `ErtsInArea(ptr, erts_literals_start, erts_literals_size)`，解引用指针只需常量减法 `x - 2` 或 `x - 1`。
- **`tag` 路线（无虚拟预留平台及 `DEBUG` 构建）**：启用 `TAG_LITERAL_PTR = 0x4`，由 `erts_set_literal_tag()` 为字面量块内全部 `LIST`/`BOXED` 指针及 `SUB_BITS.orig` 打上 bit 2 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c)，判定只需 `x & 0x4`，代价是每次解引用前须掩掉低 3 位（`x & ~0x7`）。32-bit 平台则走超对齐位图 `range_bitmask`。

---

## 第 2 章 · 立即数家族：60-bit Small Int、Atom 索引、本地 PID/Port 与 Nil

### 2.1 60-bit Small Int 与 64-bit 边界：隐形的三倍内存台阶

64-bit BEAM 中，4-bit `IMMED1` 标签占最低 4 位（`0b1111`），高 60 位以补码保存有符号整数（`SMALL_BITS = 60`）：

$$
\text{MIN\_SMALL}_{64} = -2^{59} = -576,460,752,303,423,488,\quad \text{MAX\_SMALL}_{64} = 2^{59} - 1 = 576,460,752,303,423,487
$$

$`2^{59}-1 \approx 5.7646 \times 10^{17}`$ 保底覆盖 17 位十进制数（`SMALL_DIGITS = 17`），但严格小于有符号 64-bit 上限（$`9.22 \times 10^{18}`$）和无符号 64-bit 上限（$`1.84 \times 10^{19}`$）；32-bit BEAM 的 `SMALL_BITS` 仅 28 位（-134,217,728 至 134,217,727）。

`erl_term.h:271–282` 与 `big.h:78–95` 为 Small Int 实现了无分支编解码与边界检验：

- **编码与单移位范围判定**：`make_small(x)` 为 `((Uint)(x) << 4) + 0xF`，`signed_val(x)` 用算术右移 `(Sint)(x) >> 4` 保留符号扩展。为避开双边比较生成两条条件跳转，`big.h:93` 将范围检测写作单次无符号比较：
  ```c
  /* erts/emulator/beam/big.h (OTP 29.2) */
  #define _IS_SSMALL64(x) (((Uint64) ((((x)) >> (SMALL_BITS - 1)) + 1)) < 2)
  ```
  有符号 64-bit 整数算术右移 59 位后，合法非负数得 0、合法负数得 -1；加 1 后唯有 60-bit 合法值落入 `{0, 1}`，转无符号 `< 2` 即一次完成双边检验。BeamAsm 对两 Small Int 做加法时，只清除一侧低 4 位（`a & ~0xF`）再与带标签的 `b` 原生相加，借硬件 `OF` 标志同步完成结果打标与溢出检测。

59 位与 64 位之间的 5 比特缝隙，恰恰击中三类现代分布式系统高频字段：64-bit Snowflake ID（当前纪元约 $`1.8 \times 10^{18}`$）、Unix 纳秒时间戳（2026 年约 $`1.79 \times 10^{18}`$，微秒级 $`1.79 \times 10^{15}`$ 则安全留在 Small Int 内）与 64-bit 无符号哈希（96.9% 随机值超界）。一旦越界，ERTS 立即分配 2 词（16 B）Bignum。按 `calc/01.py` 核算 100 万元素元组：Small Int 仅占 8,000,008 B（7.63 MiB），64-bit Bignum 则需 24,000,008 B（22.89 MiB），整整膨胀 3.00 倍。

| 数据形态（64-bit BEAM） | 单个对象堆占用 | 100 万元素元组总内存 | 相对 Small Int 倍数 | 典型触发场景 |
|---|---|---|---|---|
| Small Int（$`\le 2^{59}-1`$） | 0 词（0 B） | 7.63 MiB | 1.00x | 微秒/毫秒时间戳、自增小 ID、计数器 |
| 64-bit Bignum（$`[2^{59}, 2^{64}-1]`$） | 2 词（16 B） | 22.89 MiB | 3.00x | Snowflake ID、纳秒时间戳、64-bit 哈希 |
| 128-bit Bignum（UUID 整数化） | 3 词（24 B） | 30.52 MiB | 4.00x | 128-bit UUID 转为整数而非 16 B Binary |
| Boxed Float（IEEE 754 `double`） | 2 词（16 B） | 22.89 MiB | 3.00x | 浮点指标、未定点化的金额与读数 |

### 2.2 本地 PID 与本地 Port：60-bit 载荷切分与跨节点分化

本节点 PID 与 Port 同样为 0 堆分配的 1 词立即数，占 `IMMED1` 标签 `0b0011`（`0x3`）与 `0b0111`（`0x7`），高 60 位为载荷（`erl_term.h:645–710`）：

- **本地 PID / Port**：本地 PID 高 60 位切为低 28 位 `number`（最多寻址 268,435,456 个进程槽，经 `internal_pid_index()` 位掩码 $`O(1)`$ 直达 PCB）与高 32 位 `serial`（42.9 亿轮槽位复用代际防撞号）；本地 Port 高 60 位整体作编号映射。
- **跨节点分化（External PID / Port）**：本地句柄因隐含归属 `erts_this_node` 省去节点字段；跨 Erlang Distribution 发往远端节点后，接收方在堆上分配 4 词（32 B）`ExternalThing`（Subtag `0b1100`/`0b1101`，含 Header、`ErlNode*`、MSO `next` 与 64-bit `num`/`ser` 或 `port.id`）并挂入 MSO 链表，长寿进程若囤积已断连节点 PID 且久未 Fullsweep 会拖延节点表释放；传回原节点时自动还原为 1 词立即数。

![立即数与装箱对象内存对照：单字零拷贝与多词堆分配](assets/01-eterm-tagging-box-atoms/fig-03.svg)

### 2.3 `NIL`、`CATCH` 与 Atom：立即数编码、`ord0` 排序与双路散列

4-bit `IMMED1` 的 `0b1011`（`0xB`）分支扩出低 6 位 `IMMED2`：`NIL`（`0x3B`，空列表 `[]`，高 58 位全 0）、`CATCH`（`0x1B`，仅现于进程栈帧，存 Catch 表索引）与 `ATOM`（`0x0B`，高 58 位存 `erts_atom_table` 索引 `ix`）。虽然 58 位理论上限为 288,230,376,151,711,743，但 `atom.h:41` 为防分布式 Atom 缓存 32-bit 溢出，将表上限裁顶为 `MAX_ATOM_TABLE_SIZE = 2,147,483,647` [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/atom.h)。

Atom 立即数在三类操作中呈现鲜明速度分层：

1. **相等比较（`==` / `=:=`）**：同一字符串全节点对应唯一索引，单周期 64-bit 寄存器 `cmp`，与文本长度（2 B 或 1,020 B）无关。
2. **字典序比较与 `ord0` 加速**：`atom_alloc()`（`atom.c:173–184`）预计算名称前 3 字节与第 4 字节高 7 位存入 31-bit 非负整型 `ord0`（留出符号位防减法溢出） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/atom.c)；`erts_cmp_atoms()`（`erl_utils.h:193–220`）先做 `aa->ord0 - bb->ord0`，仅前 31 位相等才回退 `sys_memcmp`；Flatmap 内部键排序 `erts_cmp_flatmap_keys()` 甚至直接算 `key_a - key_b` 免查表。
3. **内部散列 vs 便携散列**：`erl_term_hashing.h` 分离了内部散列（`erts_internal_hash`、`erts_map_hash`）与跨版本兼容的便携散列（`make_hash2` / `erlang:phash2/1`） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.h)。`erl_term_hashing.c:973–994` 中 `make_hash2()` 快路径遇 Atom 直接返回表项缓存的 `slot.bucket.hvalue`，遇超 28 位 Small Int 切入多字节分支保证 32/64-bit 算值一致；主循环遇本地 PID 仅散列低 15 位（`erl_term_hashing.c:1465`）保持历史兼容 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.c)。

---

## 第 3 章 · Boxed 堆对象与 Header Subtag：Bignum、Float、Ref 与透明/不透明边界

### 3.1 16 槽位 Header Subtag：透明容器与不透明 Thing 的 GC 分水岭

无法装入立即数的复合值与变长值，均以 `0b10`（`TAG_PRIMARY_BOXED`）指针指向堆上连续内存块，首词为主标签 `0b00` 的 Header 词：bits 5..2 为 4-bit Subtag（16 槽位），高 58 位记词数或元信息（`erl_term.h:93–176`）。

| Subtag（bits 5..2） | 宏值 | 运行时对象类型 | 透明 / 不透明 | 堆词占用（含 Header，64-bit） |
|---|---|---|---|---|
| `0b0000` | `0x00` | `ARITYVAL`（Tuple） | 透明（逐词扫描） | `1 + N`（`{}` 共享全局字面量） |
| `0b0001` | `0x04` | 预留空闲（FREE） | — | — |
| `0b0010` / `0b0011` | `0x08` / `0x0C` | `POS_BIG` / `NEG_BIG` | 不透明 Thing | `1 + ceil(bits/64)`，最高 65,536 词 |
| `0b0100` | `0x10` | `REF`（Ordinary/Magic/PID） | 不透明 Thing | Ordinary/Magic 3 词；PID Ref 4 词 |
| `0b0101` | `0x14` | `FUN`（闭包与外部函数） | 特殊 Thing | 定长头 + 捕获环境变量 |
| `0b0110` | `0x18` | `FLONUM`（IEEE 754 `double`） | 不透明 Thing | 2 词（16 B） |
| `0b0111` | `0x1C` | `RECORD`（OTP 29 Native Record） | 透明（逐词扫描） | `1 + 1 (Def) + N` 字段词 |
| `0b1000` / `0b1001` | `0x20` / `0x24` | `HEAP_BITS` / `SUB_BITS` | 不透明 Thing | HeapBits `2+ceil(B/8)`；SubBits 5 词 |
| `0b1010` | `0x28` | `BIN_REF`（堆外 Binary 句柄） | 不透明 Thing | 3 词（挂进程 MSO 链表） |
| `0b1011` | `0x2C` | `MAP`（Flatmap / HAMT） | 特殊复合头 | 压缩 2b 类型 + 8b 槽数 + 16b 位图 |
| `0b1100`–`0b1110` | `0x30`–`0x38` | `EXTERNAL_PID`/`PORT`/`REF` | 不透明 Thing | PID/Port 4 词；Ref `3+DW` 词（挂 MSO） |
| `0b1111` | `0x3C` | 预留外部对象 | — | — |

`erl_term.h:127–176` 与 `erl_term.c:105–160` 体现了三处位掩码巧思：其一，`POS_BIG`/`NEG_BIG` 与 `HEAP_BITS`/`SUB_BITS` 各自仅差 bit 2，三类 `EXTERNAL_*` 共享高两位 `0b11xx`，单次掩码即可判类，并由 `erts_term_init()` 启动断言防串台；其二，透明头与不透明 Thing 头划定 Cheney 复制 GC 的扫描边界：

```c
/* erts/emulator/beam/erl_term.h (OTP 29.2) */
#define header_is_transparent(x) \
    (((x) & _TRANSPARENT_TAG_MASK) == ARITYVAL_SUBTAG || \
     ((x) & _TAG_HEADER_MASK) == RECORD_SUBTAG)
#define header_is_thing(x) (!header_is_transparent((x)))
```

遇透明头（Tuple 的 `ARITYVAL` 或 OTP 29 Native Record 的 `RECORD`），GC 逐词将元素当 `Eterm` 搬移；遇不透明 Thing 头（Bignum、Float、HeapBits），GC 按 `scan += thing_arityval(*scan)` 整块跃过，绝不误解引用原始字节流。元组最大元数由 `MAX_ARITYVAL = 16,777,215`（24-bit）封顶。其三，因转发指针假定堆对象至少 2 词，所有 `{}` 共享全局字面量 `ERTS_GLOBAL_LIT_EMPTY_TUPLE`；`FUN` Header 则将 `arity` 排在 bits 15..8、`num_free` 排在 bits 23..16，令 BeamAsm 单条 16-bit 比较同时核验函数类型与元数。

![Boxed 对象布局：透明头递归扫描，Thing 整块跳过](assets/01-eterm-tagging-box-atoms/fig-04.svg)

### 3.2 Bignum 内存布局、双字算术与 `BIG_ARITY_MAX` 硬件上限

整数溢出 60-bit 后转为 Bignum。`big.h` 定义基元 `typedef Uint ErtsDigit`（64-bit 平台 `D_EXP = 64`），采用小端字序（最高有效字恒非 0）与符号-幅值编码（符号位于 Header `_BIG_SIGN_BIT`）。$`b`$ 位大整数堆词耗为 $`1 + \lceil b / 64 \rceil`$：60–64 位占 2 词（16 B）、128 位占 3 词（24 B）、256 位占 5 词（40 B）、2,048 位占 33 词（264 B）。在 GCC/Clang 64-bit 下，`big.h:43` 启用 `__uint128_t ErtsDoubleDigit`，将 `DMULc`/`DDIV` 编译为硬件 128-bit 乘除 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/big.c)；超大数转十进制（`integer_to_list/2`）按每 16 位扣 1 归约，超预算自动移交 Dirty CPU 调度器。

Bignum 同样存在硬上限：`erl_term.h:466` 设定 `BIG_ARITY_MAX = 65,535`（32-bit 为 131,071），单整数最大 $`65,535 \times 64 = 4,194,240`$ 位（约 1,262,593 位十进制数），堆占用 65,536 词（512.0 KiB），可通过 `erlang:system_info(max_integer)` 读取。越界运算或 ETF 解码直接抛可捕获的 `error:system_limit`；而运算结果缩回 $`[-2^{59}, 2^{59}-1]`$ 时，`big.c` 立即归一化回 Small Int，保证全系统规范表示唯一。

![整数与标识符形态跃迁：跨过 59 位或跨节点立即触发装箱](assets/01-eterm-tagging-box-atoms/fig-05.svg)

### 3.3 Boxed Float 与三种 Reference：`-0.0` 全序与 `0xffffffff` 对齐位魔法

- **Float（`0b0110 FLONUM`）**：因 Erlang 禁止 `NaN`/`Infinity`（溢出或除零直接抛 `badarith`）且保留低位标签体系，BEAM 不采用 NaN-Boxing，所有堆上浮点均占 2 词（16 B：`HEADER_FLONUM` + IEEE 754 `double`）。紧密浮点算式由 BEAM 独立的无装箱 F 寄存器与 SIMD 寄存器接管，仅在逃逸到堆或返回值时装箱一次。针对 `-0.0` 与 `+0.0` 在 `=:=` 与 Map 键排序中的严格区分，`erl_utils.h:227–236` 的 `erts_float_exact_sortable()` 对负数位全取反、正数仅翻符号位，单调映射为无符号 64-bit 整数，确立 `-0.0 < +0.0` 全序 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_utils.h)。
- **三种内部 Reference（`0b0100 REF`）**：`erl_term.h:794–870` 在同一个 Subtag 下塞进三种结构：Ordinary Ref（`ErtsORefThing`，3 词 = 24 B，含 Header + `marker = 0xffffffff` + `num[0..2]`）；Magic Ref（`ErtsMRefThing`，3 词 = 24 B，NIF Resource、ETS 句柄与 `atomics`/`counters` 载体，含 Header + `ErtsMagicBinary *mb` + MSO `next`）；PID Ref（`ErtsPRefThing`，4 词 = 32 B，Process Alias 与 Monitor 载体，尾部多 2 个 32-bit 槽位内嵌目标 PID）。

小端 64-bit 下 Ordinary Ref 与 Magic Ref 共享完全相同的 Header 词与 3 词尺寸，区分依靠指针 8 字节对齐不变量（`erl_term.h:829–868`）：

```text
64-bit 小端下 Ordinary Ref 与 Magic Ref 的 3 词重叠布局（erl_term.h:829-868）
Word 0: [            ERTS_REF_THING_HEADER (arity=2, subtag=0100)            ]
Word 1: Ordinary -> [  num[0] (32-bit)  |  marker = 0xffffffff (低 32 位)    ]
        Magic    -> [       struct magic_binary *mb (64-bit 8B 对齐指针)      ]
Word 2: Ordinary -> [  num[2] (32-bit)  |  num[1] (32-bit)                   ]
        Magic    -> [   struct erl_off_heap_header *next (64-bit 对齐指针)    ]
```

`Magic Ref` 的 `mb` 指针最低 3 位恒为 `0b000`，绝不可能等于 `0xffffffff`；`Ordinary Ref` 故意将 `0xffffffff` 叠在 `mb` 低 32 位上（大端叠在 `next` 低 32 位）并在 `erts_term_init()` 启动断言验证，从而省出一个宝贵的 Subtag 槽位且零额外空间开销。

---

## 第 4 章 · 全局 Atom 表（`erts_atom_table`）：只增不回收的架构取舍与动态转换雷区

### 4.1 `IndexTable` 双路径结构：无锁分页直查与 Fibonacci 散列读写锁

全局单例 `IndexTable erts_atom_table` 负责全部 Atom 的双向映射。启动时 `init_atom_table()` 先装载 `atom.names` 中 739 个核心 7-bit ASCII 原子，随后随 `kernel`/`stdlib` 与业务模块加载填充至约 8,000–20,000 条。其内部由两条方向相反的索引构成 [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/hash.c)：

1. **正向读路径（`index -> Atom*`）：二级分段数组 `seg_table`，完全无锁**：启动按上限 `limit`（默认 `ATOM_LIMIT = 1,048,576`，`+t` 可调区间 `[8192, 2147483647]` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)）分配顶层页目录（默认 1,024 项 = 8 KiB），每页固定 `INDEX_PAGE_SIZE = 1024` 个指针槽（8 KiB/页）按需分配。查询展开为两步数组寻址：
   ```c
   /* erts/emulator/beam/index.h (OTP 29.2) */
   ERTS_GLB_INLINE IndexSlot* erts_index_lookup(IndexTable* t, Uint ix) {
       return t->seg_table[ix >> 10][ix & 1023];
   }
   ```
   因页目录固定、已分配页与槽位永不回收改写，`index_put_entry()` 写入槽位后仅执行 `ERTS_THR_WRITE_MEMORY_BARRIER` 再递增 `entries`，所有调度器读取 `atom_tab(ix)` 彻底免锁。
2. **反向写与查重路径（`name -> index`）：`Hash` 链式散列表 + `atom_table_lock`**：受读偏向读写锁 `atom_table_lock`（`ERTS_RWMTX_TYPE_FREQUENT_READ`）保护。`atom_hash()` 采用龙书 `hashpjw`，`hash_get_slot()` 用 64-bit Fibonacci 乘法常量 `0x9E3779B97F4A7C15`（11,400,714,819,323,198,485）加右移异或打散桶冲突，桶数保持 2 的幂次并在负载率达 160%（`8 * slots / 5`）时倍增 `rehash()`。

![全局 Atom 表双路径：读走分页直查，写锁哈希表](assets/01-eterm-tagging-box-atoms/fig-06.svg)

`erts_atom_put_index()`（`atom.c:230–334`）采用双检加锁：先取读锁查 `index_get()`，命中即放锁返回；未命中才做 UTF-8 校验并抢独占 `atom_write_lock()` 调用 `index_put()`。高频查找已有 Atom 仅吃读锁，而高频铸造新 Atom 既吞噬有限槽位，又反复阻塞全局写锁与 `global_literal_lock`。

### 4.2 文本落在全局字面量区：零拷贝 `atom_to_binary` 与 OTP 28 长 UTF-8 内存成本

现代 OTP 中，`atom_alloc()`（`atom.c:129–186`）把 Atom 文本直接包装成驻留全局只读字面量区的 Erlang Binary `obj->u.bin`：UTF-8 长度 `len <= 64` B（`ERL_ONHEAP_BINARY_LIMIT`）时在 `global_literal_chunk` 分配 `2 + ceil(len / 8)` 词的 `ErlHeapBits`；`len > 64` B 时分配 `ERL_REFC_BITS_SIZE = 8` 词（`BinRef` 3 词 + `ErlSubBits` 5 词 = 64 B）再挂堆外 `Binary`（32 B 头 + `len` 字节）。于是 `atom_to_binary_2()`（`erl_unicode.c:1929–1961`）在请求 `utf8`/`unicode` 或纯 ASCII `latin1` 时直接 `BIF_RET(ap->u.bin)`，零分配、零拷贝。

OTP 28 通过 PR `#8913`（`OTP-19285`）取消了源码与 BEAM 文件 `AtU8` 块的 255 字节硬限，仅保留 255 个 Unicode 字符上限（UTF-8 最坏 `MAX_ATOM_SZ_LIMIT = 1,020` B），此前纯 4 字节 emoji 最多写 63 个的掣肘被解除。`AtU8` 块改用变长长度编码（15 B 内仍占 1 B），导致 OTP 28+ `.beam` 无法回退加载至 OTP 27 及以下节点，直接解析 `AtU8` 的外部工具需同步升级（`beam_lib:chunks(Beam, [atoms])` 兼容）。按 `calc/01.py` 累加 64-bit LP64 下 4 项原始结构（`sizeof(Atom) = 40 B` + `seg_table` 8 B + `Hash` 桶 8 B + 全局字面量文本，不含分配器块头）：

| Atom 数量 | 平均 UTF-8 长度 | 全局字面量文本/条 | 综合均摊/条 | 原始结构总内存（不含分配器头） |
|---|---|---|---|---|
| 18,576（典型启动基线） | 16 B | 32 B（4 词 HeapBits） | 87.9 B | 1.56 MiB |
| 1,048,576（默认满表） | 16 B | 32 B（4 词 HeapBits） | 88.0 B | 88.01 MiB |
| 1,048,576（默认满表） | 64 B | 80 B（10 词 HeapBits） | 136.0 B | 136.01 MiB |
| 1,048,576（默认满表） | 1,020 B（255×4 B） | 1,116 B（Refc + Binary） | 1,172.0 B | 1,172.01 MiB |

### 4.3 为什么 Atom 表绝不 GC，以及动态转换的四条安全防线

`atom.c:188–191` 的 `atom_free()` 是一个空函数体——BEAM 从未实现 Atom 回收。根源在于两项并发不变量：其一，Share-Nothing 模型没有全局 STW GC，Atom 立即数散落在百万进程堆、离线信号队列、ETS、Mnesia、`persistent_term`、指令流、NIF 与分布网缓存中，安全回收任一 Atom 都要冻结全节点扫描全量内存与跨节点 Atom Cache，直接违背软实时根基；其二，允许删除复用槽位会摧毁无锁 `atom_tab(ix)` 读路径。

一旦总条目触达 `limit`，`index.c:87–91` 不抛可捕获异常（单条超 255 字符才会给当前进程抛 `error:system_limit`），直接终止整台虚拟机：

```c
/* erts/emulator/beam/index.c (OTP 29.2) */
if (ix >= t->limit) {
    /* A core dump is unnecessary */
    erts_exit(ERTS_DUMP_EXIT, "no more index entries in %s (max=%d)\n",
              t->htable.name, t->limit);
}
```

![动态 Atom 写入与耗尽时序：双锁写入直达硬崩溃不可捕获](assets/01-eterm-tagging-box-atoms/fig-07.svg)

此退出绕过 `try/catch` 与监督树，直接写 `erl_crash.dump` 结束 OS 进程。除显式的 `list_to_atom/1`、`binary_to_atom/2`（Elixir `String.to_atom/1`、`:"#{var}"`、`Jason.decode!(..., keys: :atoms)`）外，隐蔽入口还包括未传 `[safe]` 的 `binary_to_term/1`（`external.c:3096–3106` 直接调 `erts_atom_put()` [[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c)）、`file:consult/1` 与动态远端节点名（每个节点名永驻 Atom 表 [[22]](https://www.erlang.org/doc/system/system_limits.html)）。

同样需要厘清：`binary_to_term(Bin, [safe])` 绝非完整安全边界。`external.c:2174–2176` 的 `ERTS_DIST_EXT_BTT_SAFE` 仅将 `erts_atom_put` 改为 `erts_atom_get` 并校验导出函数是否存在，挡不住压缩炸弹、合法已有 Fun 或 Elixir `__struct__`/`Enumerable` 协议分派链，也挡不住 C 层 ETF 解码器边界缺陷。综合 EEF 安全工作组与 OTP 规范，四条工程防线清晰明确：

1. **开放集合全程用 UTF-8 Binary**：JSON 键、HTTP 头部、指标标签、租户 ID 保持 Binary，随进程 GC 回收。
2. **封闭集合优先用显式模式匹配白名单**：用纯函数 `parse_key(<<"status">>) -> {ok, status}` 替代动态转换，零锁且免疫协议扩张。
3. **确需复用已有 Atom 时用 `*_to_existing_atom` 且绝不二次拼接**：避免查完已有 Atom 后再拼前缀调用 `*_to_atom`。
4. **跨信任边界弃用 `binary_to_term/1,2`**：改用 JSON/Protobuf，或强制前置 AEAD/HMAC 验签。

![外部文本转标识符选型树：白名单与二进制优先于动态原子](assets/01-eterm-tagging-box-atoms/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：动态 Atom 泄漏与自馈放大如何击穿整节点

在真实生产边界上，只要存在一处不受约束的文本转 Atom 入口，几分钟乃至单个 HTTP 请求便足以打满 1,048,576 槽位。以下三起 2026 年公开披露的高危事故，分别对应「协议升级暴露隐蔽字段」「单包 JSON 批量键」与「绕过已存在检查的自馈放大」三类典型机制。

### 5.1 【公开事故】Plug.Cowboy HTTP/2 `:scheme` 伪头部未校验引发无认证 Atom 表耗尽（2026）

- **涉事项目与编号**：Elixir Web 适配器 `elixir-plug/plug_cowboy`（`>= 2.0.0` 且 `< 2.8.1`，波及开启 HTTP/2 的 Phoenix/Plug 服务），编号 `CVE-2026-32688` / `GHSA-q8x4-x7mp-5vg2`，CVSS 4.0 评分 8.7（High） [[26]](https://github.com/elixir-plug/plug_cowboy/security/advisories/GHSA-q8x4-x7mp-5vg2)。
- **故障机理**：HTTP/1.1 下协议方案由监听端口决定，封闭在 `<<"http">>` 与 `<<"https">>` 之间，故 `Plug.Cowboy.Conn.conn/1` 对 `:cowboy_req.scheme/1` 调 `String.to_atom/1` 长期未出事。升级 HTTP/2 后，客户端每帧显式携带 `:scheme` 伪头部，`cowlib` 未校验枚举即原样透传，令 2 元素封闭集合退化为无认证外部字符串入口。
- **影响与修复**：匿名客户端在单条 HTTP/2 连接上持续发送唯一 `:scheme` 即可打满 Atom 表致整台 BEAM 节点硬崩溃。官方在 `plug_cowboy` 2.8.1 改为严格校验枚举值移除动态 `to_atom`；无法即时升级时可在传输选项关闭 HTTP/2 止损。教训在于：协议升级会静默打破「封闭集合」假设，网络边界字段用显式模式匹配既更快又免疫未来扩张。

### 5.2 【公开事故】RabbitMQ Management HTTP API 单包 15 MB JSON 触发 `atomize_keys` 与 `to_atom` 瞬间击穿节点（2026）

- **涉事项目与编号**：RabbitMQ Server 管理插件（涵盖 4.0.x / 4.1.x / 4.2.x），包括 `CVE-2026-67229` / `GHSA-ggrw-qm45-hwpv`（vhost 元数据导入）与 `CVE-2026-67226` / `GHSA-34c7-r8w9-5wv8`（`PUT /api/users` 标签列表，CVSS 4.0 评分 6.9） [[27]](https://github.com/rabbitmq/rabbitmq-server/security/advisories/GHSA-ggrw-qm45-hwpv)[[28]](https://github.com/rabbitmq/rabbitmq-server/security/advisories/GHSA-34c7-r8w9-5wv8)。
- **故障机理与单包威力**：`add_vhost/2` 导入 `POST /api/definitions` 的 vhost `metadata` 时调用了基于 `binary_to_atom/2` 的 `rabbit_data_coercion:atomize_keys/1`；`set_tags/2` 处理 `PUT /api/users` 时对 `tags` 列表映射 `to_atom/1`。Management API 默认请求体上限 20 MB，一份约 15 MB JSON 即可在 `metadata` 中塞入约 100 万短键（`{"k0000001":1,...}`），单次请求即触顶 `atom_limit` 硬中止；20 MB 请求体在 `tags` 列表更可装入 300–400 万短标签。
- **影响与修复**：RabbitMQ 分别在 4.2.6（及 3.13.15 / 4.0.20 / 4.1.11）修复 `CVE-2026-67229`，并在 4.2.7 / 4.3.1（公告正文亦注明 4.0.22 / 4.1.14）修复 `CVE-2026-67226`。教训在于：批量 JSON 接口 QPS = 1 即可在单包内携带百万唯一键，权限控制与限流无法替代 Binary 键与键数上限。

### 5.3 【公开事故】Erlang/OTP `inets` ESI 头部前缀自馈放大：绕过「已存在 Atom」检查打满全表（2026）

- **涉事项目与编号**：Erlang/OTP 标准库 `inets`（OTP 17.0 至 27.3.4.20 / 28.5.0.9 / 29.1.3 之前），编号 `CVE-2026-116382` / `GHSA-7fjc-wcvc-vp96`，CVSS 4.0 评分 8.2（High） [[29]](https://github.com/erlang/otp/security/advisories/GHSA-7fjc-wcvc-vp96)。
- **故障机理与归纳雪球**：`httpd` 默认开启 `mod_esi` 时，`httpd_script_env:http_env_element/3` 先检验客户端 HTTP 头部名是否为「已存在的 Atom」，但放行后无条件拼上前缀 `http_` 再调 `list_to_atom/1`。每次新造出的 `http_<hdr>` 立刻变成下一轮合法的「已存在 Atom」，匿名客户端仅靠普通 HTTP 请求即可滚雪球打满全表：
  ```text
  请求 1: Header "node"           -> 校验 node 存在           -> 铸造 http_node
  请求 2: Header "http_node"      -> 校验 http_node 存在      -> 铸造 http_http_node
  请求 3: Header "http_http_node" -> 校验 http_http_node 存在 -> 铸造 http_http_http_node
  ```
  官方公告指出：生产节点已加载的基础 Atom 越多，初始种子池越大且剩余槽位越少，节点反而越快硬崩溃。
- **影响与修复**：OTP 于 2026 年 11 月在 OTP 27.3.4.20、28.5.0.9 与 29.1.3 修复，未升级节点可关闭 ESI 或隔离访问边界。教训在于：「先查已有 Atom、再拼接铸造新 Atom」等价于无限生成机，存在性检查会被归纳法击穿。

![三起 Atom 耗尽事故对照：入口、速率与防线](assets/01-eterm-tagging-box-atoms/fig-09.svg)

### 5.4 【示意】API 网关动态键耗尽时间模型：从慢泄漏 2.38 天到单包 12.77 MiB 瞬时击穿与 `+t` 扩容误区

以下为按机制构造的示意场景，数字为算例，全部经 `calc/01.py` 复算核对。

设某 64-bit 多租户 API 网关采用默认上限 $`L_{\text{atom}} = 1,048,576`$，启动加载完毕后基线为 $`N_0 = 18,576`$（16 B 均长下占 1.56 MiB），剩余空槽 $`\Delta N = 1,030,000`$。若某路径以净速率 $`R_{\text{new}}`$（条/秒）写入唯一新 Atom，抵达硬中止的倒计时为：

$$
T_{\text{crash}} = \frac{\Delta N}{R_{\text{new}}}
$$

| 情景 | 触发机制 | 净写入速率 / 载荷规模 | 抵达硬崩溃耗时 $`T_{\text{crash}}`$ | 饱和时表结构内存（16 B 均长） |
|---|---|---|---|---|
| 情景 A（慢泄漏） | 监控埋点将租户/路径指标名转 Atom | 5 条/秒 | 206,000 s = 57.22 小时（2.38 天） | 88.01 MiB |
| 情景 B（高频滥用） | 未认证外部请求头/查询键转 Atom | 2,000 条/秒 | 515.0 s = 8.58 分钟 | 88.01 MiB |
| 情景 C（单包击穿） | 批量 JSON `atomize_keys`（每键 13 B） | 12.77 MiB 单包（1,030,000 键） | 单次解析内（约数秒） | 88.01 MiB |
| 情景 D（误调 `+t` 10 倍） | `+t 10485760` 仍不修泄漏 | 2,000 条/秒（余量 10,467,184） | 5,233.6 s = 87.23 分钟（1.45 小时） | 864.08 MiB |

对比可见两类典型误判：情景 A 每秒仅漏 5 条，在 30 分钟灰度期间仅增加 9,000 条（占表不到 1%）毫无察觉，却在上线 2.38 天后令整批副本集中硬重启；情景 D 盲目把 `+t` 拉高十倍，面对 2,000 条/秒的持续写入仅延缓至 87.23 分钟，却将不可回收内存推高至 864.08 MiB 并拉长每次 160% 负载 `rehash()` 的写锁停顿。仅当大型静态代码库经观测稳态 `atom_count` 收敛、净增速归零时，上调 `+t` 才具合理性。

---

## 第 6 章 · Runbook：Eterm 装箱膨胀与 Atom 表耗尽的 12 项线上核查清单

本节检查项均为生产只读命令或编译期门禁，按「Atom 水位与增速 → 外部入口防线 → 整数与堆对象装箱 → 崩溃取证」排序。

- [ ] **检查项 1（Atom 表水位占比基线）**：执行 `C = erlang:system_info(atom_count), L = erlang:system_info(atom_limit), {C, L, C / L * 100}.`；稳态健康值低于 30%，超 50% 预警，超 75% 立即响应并准备摘流重启。
- [ ] **检查项 2（Atom 净增速率零漂移告警）**：将 `atom_count` 接入监控，每 60 秒采样统计 10 分钟净增量 $`\Delta C`$；预热后无发版窗口稳态 $`\Delta C = 0`$，连续 3 窗 $`\Delta C > 0`$ 即判定存在动态 Atom 泄漏。
- [ ] **检查项 3（核验字宽与 `+t` 配置）**：执行 `erlang:system_info(wordsize)` 确认值为 8（排除误部署 32-bit 镜像致 Small Int 缩水至 28 位），核对 `atom_limit` 与 `vm.args` 一致，未修泄漏前不上调 `+t` [[19]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)。
- [ ] **检查项 4（CI 静态扫描动态 Atom 原语）**：全仓扫描 `list_to_atom`、`binary_to_atom`、`String.to_atom`、`Module.concat`、`:"#{...}"` 与 `keys: :atoms`（Elixir 启 `Credo.Check.Warning.UnsafeToAtom`），要求保留点均附封闭集合证明。
- [ ] **检查项 5（排查「存在性校验 + 拼接」自馈链路）**：审计全部 `*_to_existing_atom` 上下文，确认返回值不再拼接前后缀后传入 `*_to_atom`（杜绝 `CVE-2026-116382` 模式），发现即改白名单 Map 或 Binary。
- [ ] **检查项 6（审计 `binary_to_term` 与 `file:consult` 边界）**：面向网络、Cookie、Webhook 或上传文件的反序列化停止裸调 `binary_to_term/1`；即便带 `[safe]` 亦需前置 AEAD/HMAC 验签或迁移至 JSON/Protobuf。
- [ ] **检查项 7（核验 2026 年高危依赖补丁版本）**：确认 Erlang/OTP 升级至 29.1.3+ / 28.5.0.9+ / 27.3.4.20+、`plug_cowboy` 升级至 2.8.1+、RabbitMQ 升级至 4.2.7+ / 4.3.1+。
- [ ] **检查项 8（监控 `atom_used` 内存异常爬升）**：执行 `erlang:memory([atom, atom_used])` 对比基线；默认上限下若 `atom_used` 超 40 MiB 且持续上涨，排查超长 UTF-8 动态 Atom（OTP 28+ 单条可达 1,020 B）或大量瞬态节点名。
- [ ] **检查项 9（抽检 64-bit 业务整数 Bignum 装箱率）**：对热点进程与 ETS 样本跑 `erts_debug:flat_size/1`，核查 Snowflake ID、纳秒时间戳与 64-bit 哈希是否超过 576,460,752,303,423,487（$`2^{59}-1`$）；超大规模缓存可改相对微秒偏移或 8 B Binary 消除 3.00x 膨胀。
- [ ] **检查项 10（核查 `literal_test` 模式与大常量共享）**：执行 `erlang:system_info(literal_test)` 确认 64-bit 生产节点处于 `range` 模式，并用 `erts_debug:same/2` 验证大型只读配置已落入字面量区而非进程堆反复复制。
- [ ] **检查项 11（排查长寿进程滞留 External PID / Magic Ref）**：对堆持续上涨的分布式长寿进程核查是否堆积大量已断连节点 `ExternalThing`（每条 4 词挂 MSO），必要时调低 `fullsweep_after` 或定期触发 `erlang:garbage_collect/1`。
- [ ] **检查项 12（`erl_crash.dump` 逆序快速溯源）**：遇 `no more index entries in atom_tab` 崩溃后，先核 `Slogan` 与 `=index_table:atom_tab` 确认 `entries == limit`，再直接读取 `=atoms` 节最顶部数百行——`dump_atoms()`（`atom.c:501–514`）刻意按逆序从最后分配的槽位往前输出，最新注入的异常文本正位于顶部，30 秒内即可定位业务入口 [[25]](https://www.erlang-in-anger.com/)。

---

## 延伸阅读

### 本书相邻篇章

- [ERL-00｜索引｜Erlang 源码长卷：地图、篇目与阅读路径](./README.md)：全书六大阶段与 22 篇源码路线总览。
- [ERL-02｜值、进程与邮箱｜Binary 四种内部表示、Sub-binary 视图与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)：接续 `HEAP_BITS`/`SUB_BITS`/`BIN_REF`，剖析 `binary_alloc` 共享池与 `virtual_heap` 泄漏。
- [ERL-03｜值、进程与邮箱｜Tuple、List、Map（Flatmap/HAMT）与 OTP 29 Native Records](./03-tuples-lists-maps-records.md)：展开 `ARITYVAL`、`MAP` 与 OTP 29 `RECORD` 透明容器内部结构。
- [ERL-04｜值、进程与邮箱｜进程控制块 PCB、共享栈堆布局与 hibernate/0 瘦身](./04-process-pcb-heap-stack-mailbox.md)：观察 `Eterm` 值在每进程共享栈堆与初始堆中的分配增长。
- [ERL-12｜并发存储与内存回收｜每进程分代复制 GC、Fullsweep 触发与 MSO 堆外清单](./12-per-process-gc-generational-mso.md)：详解 GC 如何依据透明头、字面量标记与 `THE_NON_VALUE` 完成无 STW 回收。
- [ERL-15｜并发存储与内存回收｜persistent_term、字面量区全局 GC 与 atomics/counters 无锁原语](./15-persistent-term-atomics-literals.md)：深入 `literal_alloc` 与 `erts_literal_area_collector` 全局扫描代价。

### 兄弟书跨语言对照

- [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：对比 CPython 3.15.3 全装箱 `PyObject`、小整数池、字符串驻留与 BEAM 立即数位标记。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对比 Go 1.26.1 静态值布局、接口双字（`iface`/`eface`）与 BEAM 单字动态标签。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：对比 Rust 1.91.1 编译期枚举空位优化（niche optimization）与 BEAM 运行时低位标签。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言运行时线上内存膨胀、符号表泄漏与硬崩溃治理通识。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_term.h` — Eterm Tagging, Subtags & Ref/External Layouts (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_term.c` — `erts_set_literal_tag` & `erts_term_init` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.c)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_term_hashing.h` — Internal vs Portable Term Hashing (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.h)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_term_hashing.c` — `make_hash2` Fast Paths (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.c)

[5] Erlang/OTP Team. `erts/emulator/beam/atom.h` — `ATOM_LIMIT`, `MAX_ATOM_CHARACTERS` & `struct atom` (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/atom.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/atom.h)

[6] Erlang/OTP Team. `erts/emulator/beam/atom.c` — `erts_atom_table`, `atom_alloc` & `dump_atoms` (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/atom.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/atom.c)

[7] Erlang/OTP Team. `erts/emulator/beam/index.h` — `IndexTable` & Lock-Free `erts_index_lookup` (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/index.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/index.h)

[8] Erlang/OTP Team. `erts/emulator/beam/index.c` — `index_put_entry` & `ERTS_DUMP_EXIT` (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/index.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/index.c)

[9] Erlang/OTP Team. `erts/emulator/beam/hash.h` — Fibonacci Hashing `hash_get_slot` (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/hash.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/hash.h)

[10] Erlang/OTP Team. `erts/emulator/beam/hash.c` — Hash Resizing at 160% Load (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/hash.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/hash.c)

[11] Erlang/OTP Team. `erts/emulator/beam/big.h` — `ErtsDigit`, `IS_SSMALL` & `BIG_NEED_FOR_BITS` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/big.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/big.h)

[12] Erlang/OTP Team. `erts/emulator/beam/big.c` — Arbitrary-Precision Arithmetic & `BIG_ARITY_MAX` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/big.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/big.c)

[13] Erlang/OTP Team. `erts/emulator/beam/erl_init.c` — `+t` Atom Table Size Flag (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)

[14] Erlang/OTP Team. `erts/emulator/beam/erl_unicode.c` — Zero-Copy `atom_to_binary_2` & `binary_to_atom_2` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_unicode.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_unicode.c)

[15] Erlang/OTP Team. `erts/emulator/beam/erl_global_literals.c` — Global Literal Bump Allocator (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c)

[16] Erlang/OTP Team. `erts/emulator/beam/erl_utils.h` — `erts_cmp_atoms` & `erts_float_exact_sortable` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_utils.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_utils.h)

[17] Erlang/OTP Team. `erts/emulator/beam/external.c` — `binary_to_term_2` & `ERTS_DIST_EXT_BTT_SAFE` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c)

[18] Erlang/OTP Team. `erts/emulator/beam/jit/x86/instr_arith.cpp` — BeamAsm Small Integer Tag Checks (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_arith.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_arith.cpp)

[19] Erlang/OTP Team. `erl` Emulator Command-Line Flags Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_cmd.html](https://www.erlang.org/doc/apps/erts/erl_cmd.html)

[20] Erlang/OTP Team. `erlang` Module BIF Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erlang.html](https://www.erlang.org/doc/apps/erts/erlang.html)

[21] Erlang/OTP Team. Erlang System Documentation — Memory Usage (OTP 29.2, 2026) [https://www.erlang.org/doc/system/memory.html](https://www.erlang.org/doc/system/memory.html)

[22] Erlang/OTP Team. Erlang System Documentation — System Limits (OTP 29.2, 2026) [https://www.erlang.org/doc/system/system_limits.html](https://www.erlang.org/doc/system/system_limits.html)

[23] Björn Gustavsson / Erlang/OTP PR #8913. Support long UTF-8 encoded atoms (OTP 28.0, 2024–2025) [https://github.com/erlang/otp/pull/8913](https://github.com/erlang/otp/pull/8913)

[24] Erik Stenman. The BEAM Book — Tagging and Global Atom Table (2017–2025) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

[25] Fred Hebert. Stuff Goes Bad: Erlang in Anger (2014–2024) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[26] Plug Team. `GHSA-q8x4-x7mp-5vg2` (`CVE-2026-32688`) — Plug.Cowboy HTTP/2 `:scheme` Atom Exhaustion (2026) [https://github.com/elixir-plug/plug_cowboy/security/advisories/GHSA-q8x4-x7mp-5vg2](https://github.com/elixir-plug/plug_cowboy/security/advisories/GHSA-q8x4-x7mp-5vg2)

[27] RabbitMQ Team. `GHSA-ggrw-qm45-hwpv` (`CVE-2026-67229`) — `atomize_keys` on Vhost Metadata (2026) [https://github.com/rabbitmq/rabbitmq-server/security/advisories/GHSA-ggrw-qm45-hwpv](https://github.com/rabbitmq/rabbitmq-server/security/advisories/GHSA-ggrw-qm45-hwpv)

[28] RabbitMQ Team. `GHSA-34c7-r8w9-5wv8` (`CVE-2026-67226`) — `PUT /api/users` Tags Atom Exhaustion (2026) [https://github.com/rabbitmq/rabbitmq-server/security/advisories/GHSA-34c7-r8w9-5wv8](https://github.com/rabbitmq/rabbitmq-server/security/advisories/GHSA-34c7-r8w9-5wv8)

[29] Erlang/OTP Team. `GHSA-7fjc-wcvc-vp96` (`CVE-2026-116382`) — `inets` ESI Header Atom-Table Growth (2026) [https://github.com/erlang/otp/security/advisories/GHSA-7fjc-wcvc-vp96](https://github.com/erlang/otp/security/advisories/GHSA-7fjc-wcvc-vp96)

[30] EEF Security Working Group. Preventing Atom Exhaustion (2020–2026) [https://erlef.github.io/security-wg/secure_coding_and_deployment_hardening/atom_exhaustion](https://erlef.github.io/security-wg/secure_coding_and_deployment_hardening/atom_exhaustion)

---

上一篇：[ERL-00｜索引｜Erlang 源码长卷：地图、篇目与阅读路径](./README.md) · [目录](./README.md) · 下一篇：[ERL-02｜值、进程与邮箱｜Binary 四种内部表示、Sub-binary 视图与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)
