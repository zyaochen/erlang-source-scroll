# ERL-07｜编译与 BeamAsm JIT｜BEAM 寄存器虚拟机、X/Y/F 寄存器与模块加载器

> **一句话**：BEAM 通过「X/Y/F 分层寄存器 + 稳定外部 Generic ISA + 加载期滑窗超指令融合 + 三代 `code_ix` 非阻塞原子提交」四道解耦层，让同一份 `.beam` 字节码在解释器与 x86-64 / ARM64 BeamAsm JIT 上既保持跨版本二进制兼容，又可在运行中零停顿完成模块热装载。
>
> 🎯 **这篇文档解决什么问题**：将 Erlang/OTP 29.2 的寄存器虚拟机布局、`.beam` IFF 容器与 16 类 Chunk、`beam_makeops` 变换引擎，以及 `prepare_loading/2` / `finish_loading/1` 原子提交路径拆解至源码行级，用于定位「跨 OTP 版本加载报 `badfile` 或 `corrupt atom table`」「JIT 浮点寄存器别名或 255 参数溢出」「千模块并发热装载引发内存尖刺或 `code_server` 挂死」三类问题。源码核对于 OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（三组寄存器按生命周期分层，压缩切换拷贝与浮点装箱）**：OTP 29.2 为每个调度器线程分配缓存行对齐的 `ErtsSchedulerRegisters`（1,027 词 `x_reg_array` 占 8,256 B + 1,024 槽 `f_reg_array` 占 8,192 B，每核 16.06 KiB，64 核仅 1.00 MiB） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)[[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)。上下文切换仅保存 `c_p->arity` 个 X 槽（常见 `arity <= 6` 落入 PCB 内联 `def_arg_reg[6]`，仅 48 B，占满表 0.59%）；跨调用变量留在进程私有栈作为 Y 寄存器；无装箱 F 寄存器不跨调用、不参 GC，128 步连续浮点运算把堆分配从 2,048 B 压至 16 B（省 99.22%）。
- **结论 2（`.beam` 容器以 IFF 块与 3-bit 变长标签兼顾密度与演进）**：`beam_file.c` 解析 `FOR1/BEAM` 中 16 类 4 字节对齐 Chunk，`Code`/`AtU8`/`ImpT`/`ExpT` 为必需块 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_file.c)。OTP 29.2 加载器强制 `max_opcode` 落于 `[169, 191]`，编译器则把地板抬至 181 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c)[[18]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_asm.erl)。Compact Term Encoding 平均每操作数仅 1.11 B（较 64-bit 定长压缩 86.12%）；OTP 28 取消 `LitT` 块内 zlib 后，`beam_lib:strip/1` 整文件压缩产物反而缩小 82,489 B（-0.92%） [[30]](https://github.com/erlang/otp/issues/8967)。
- **结论 3（Generic 与 Specific 指令解耦，解释器与 JIT 融合分化）**：`genop.tab` 维护 191 条编号外部指令（132 活跃、59 废弃永不复用） [[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/genop.tab)。加载期 `erts_transform_engine()` 配合 `mask[3]` 位掩码按后端重写：`emu/ops.tab` 用 330 条规则加 64-bit 指令字打包将 `3x move` 压成 2 词 `move3`（分派减 66.67%、词数减 77.78%） [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/ops.tab)；BeamAsm x86-64 / ARM64 精简至 235 / 250 条规则，去掉纯分派融合，保留跳转表降维与栈槽批量清零 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/ops.tab)。
- **结论 4（两阶段加载与三代 `code_ix` 用指针表换掉全节点急刹）**：`erlang:prepare_loading/2` 多核无锁并行解包编译，`erlang:finish_loading/1` 借 `ERTS_NUM_CODE_IX = 3` 复制更新 6 类访问表，经指令屏障与 Thread Progress 后单次原子写翻转 `the_active_code_index` [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)[[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c)。运行期无屏障读依靠 IPC 隐式屏障保证因果可见。
- **结论 5（寄存器偏移契约、参数上限与加载锁协议构成三大故障面）**：OTP 28.5–29.2 的 `jit/asm_load.c` 沿用解释器浮点字节偏移乘法后又被 JIT 二次缩放与 `REG_MASK` 掩码，使 `{fr, 128}` 静默覆写 `{fr, 0}` [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/asm_load.c)[[25]](https://github.com/erlang/otp/issues/11910)；255 参 `fun` 捕获自由变量突破 `MAX_ARG = 255` 曾在 OTP 27.0 引发加载 `SIGSEGV` [[26]](https://github.com/erlang/otp/issues/9113)；客户端并行准备失败漏发解锁回调曾在 OTP 26.1 令 `code:ensure_loaded/1` 永久挂死 [[28]](https://github.com/erlang/otp/issues/7725)。

![BEAM 指令集与加载器四代演进：从栈机到无锁提交](assets/07-beam-isa-loader-registers/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 百万进程为何切换快且连续浮点不触发 GC？ | `ErtsSchedulerRegisters`、X/Y/F、红区 `S_RESERVED` | `erlc -S` / `erts_debug:df/1` |
| 第 2 章 | 跨 OTP 版本为何报 `badfile`？裁剪该留哪些块？ | `FOR1/BEAM` 16 类 Chunk、`max_opcode`、Compact 编码 | `beam_lib:info/1` / `chunks/2` |
| 第 3 章 | 同一 `.beam` 如何在解释器与 JIT 上各自提速？ | `genop.tab`、`erts_transform_engine`、`mask[3]` | `erts_debug:df/1` / `+JDdump` |
| 第 4 章 | 热加载为何不卡全节点？批量提交有何约束？ | `prepare_loading/2`、`finish_loading/1`、三代 `code_ix` | `code:atomic_load/1` |
| 第 5 章 | 浮点别名、加载段错误与 `ensure_loaded` 挂死如何发生？ | `#11910`、`#9113`、`#7725` + 千模块算例 | `code:ensure_loaded/1` / `md5/1` |
| 第 6 章 | 发布、升级与排障按什么阈值逐项检查？ | 12 项量化检查清单与回滚基线 | `beam_lib` / `erlang:memory/1` |

---

## 第 1 章 · BEAM 寄存器虚拟机架构：X/Y/F 三组寄存器与控制指针映射

### 1.1 从 JAM 栈机到每调度器共享寄存器块

Erlang 早期虚拟机 JAM 采用求值栈模型，每条运算反复出入栈，指令流长且内存流量大 [[24]](https://github.com/happi/theBeamBook)。BEAM 改为寄存器虚拟机，并按生命周期把存储切为四类：承担传参与基本块临时值的 X 寄存器（`x(0)..x(1023)`）、承担跨调用局部变量的进程私有栈 Y 寄存器（`y(0)..y(1023)`）、承担无装箱双精度浮点的 F 寄存器（`fr(0)..fr(1023)`），以及控制指针 `I`、`CP`、`E`、`HTOP`、`FCALLS`、`active_code_ix`。

若把 1,024 槽 X 与 F 塞进每个进程控制块，百万并发进程单靠空寄存器就将吃掉约 16 GiB。OTP 29.2 在 `erl_process.h:626–685` 将 X 与 F 提升为每调度器线程独占一份、按 64 B 缓存行对齐的 `ErtsSchedulerRegisters` [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)：

```c
/* erts/emulator/beam/erl_process.h:626-667 (OTP 29.2 精简) */
typedef struct ErtsSchedulerRegisters_ {
    union {
        struct aux_regs__ {
#ifdef BEAMASM
            UWord runtime_stack[1];
            UWord TMP_MEM[5];
#endif
            struct erl_bits_state erl_bits_state;
        } d;
        char align__[ERTS_ALC_CACHE_LINE_ALIGN_SIZE(sizeof(struct aux_regs__))];
    } aux_regs;
    union { Eterm d[ERTS_X_REGS_ALLOCATED]; char align__[...]; } x_reg_array;
    union { FloatDef d[MAX_REG];            char align__[...]; } f_reg_array;
} ErtsSchedulerRegisters;
```

64-bit 平台上 `x_reg_array` 分配 `ERTS_X_REGS_ALLOCATED = MAX_REG + 3 = 1027` 词（`erl_vm.h:55,64`，尾部 3 槽供 Guard BIF 与 trapping `length/1` 预留），原始 8,216 B、64 B 对齐后 8,256 B；`f_reg_array` 含 1,024 个 IEEE 754 `double` 占 8,192 B [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)。单核合计 16,448 B（16.06 KiB），64 核总量仅 1,028.00 KiB（1.00 MiB），常驻各核 L1/L2 缓存且无伪共享。BeamAsm 甚至直接在调度器 C 栈上分配该结构，令 `aux_regs.d.runtime_stack` 紧贴顶部，切换回 C 栈只需常量加减。

![调度器寄存器块与进程栈帧剖面：X/F 共享与 Y 私有](assets/07-beam-isa-loader-registers/fig-02.svg)

### 1.2 X 寄存器：`MAX_ARG = 255`、内联换出与居中锚定

函数调用将前 `Arity` 个实参依次放入 `x(0)..x(Arity - 1)`，返回值固定落入 `x(0)`。单函数最大参数受 `MAX_ARG = 255` 限制（C BIF 更窄，`MAX_BIF_ARITY = 4`），基本块临时值可使用全部 `x(0)..x(1023)`。进程让出调度器时，`copy_out_registers(c_p, reg)` 只拷贝存活的 `c_p->arity` 个 X 寄存器（`emu/beam_emu.c:496`） [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/beam_emu.c)；`struct process` 内联预留 6 词 `def_arg_reg[6]`，仅 `arity > 6` 时动态分配 `c_p->arg_reg`。Minor/Fullsweep GC 同样只按指令自带的 `Live` 操作数扫描 `x(0)..x(Live - 1)`：

| 存活参数数 `arity` | 换出字节数（64-bit） | 占 1,024 槽比例 | 保存位置 |
|---|---|---|---|
| 0 | 0 B | 0.00% | 零拷贝（`def_arg_reg[6]`） |
| 2 | 16 B | 0.20% | PCB 内联 `def_arg_reg[6]` |
| 6 | 48 B | 0.59% | PCB 内联 `def_arg_reg[6]` |
| 12 | 96 B | 1.17% | 动态 `c_p->arg_reg` |
| 255（上限） | 2,040 B | 24.90% | 动态 `c_p->arg_reg` |

底层硬件映射对 X 寄存器寻址做了激进压缩：

- **解释器（`emu/beam_emu.c:250–255`）**：amd64 显式绑定 `reg=%r12`、`E=%r13`、`I=%rbx`、`FCALLS=%r14`，加载期将序号预乘 8 转为字节偏移，`xb(N)` 直接基址加字节偏移访存。
- **BeamAsm x86-64（`jit/x86/beam_asm.hpp:103–136, 232–239`）**：`rbx` 居中锚定在 `x_reg_array.d` 起点，`E=rsp`、`c_p=r13`、`FCALLS=r14d`、`HTOP=r15`、`active_code_ix=r12` [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp)。由此 `x(0)..x(15)`（`0..120 B`）全部落入 x86 单字节带符号位移 `[-128, +127]`，前方的 `aux_regs` 也借编译期断言 `x_reg_offset <= 128` 走负 8-bit 短位移。
- **BeamAsm ARM64（`jit/arm/beam_asm.hpp:81–139, 240–259`）**：以 `x19` 锚定 `ErtsSchedulerRegisters` 首址（`getXRef` 再加 `x_reg_array.d` 偏移）、`E=x20`、`c_p=x21`、`FCALLS=w22`、`HTOP=x23`、`active_code_ix=x24`，并把高频的 `x(0)..x(5)` 直接常驻物理寄存器（非调试构建 `XREG0..3 = x25..x28`，`XREG4..5 = x15..x16`） [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp)。

### 1.3 Y 寄存器、红区 `S_RESERVED` 与 `init_yregs`

跨非尾调用存活的局部变量直接存放在进程私有栈中，栈顶 `E`（`c_p->stop`）与堆顶 `HTOP` 在同一块连续进程内存内相向生长。进程切出只需回写 1 词指针 `c_p->stop = E`，换出成本与栈深无关。函数入口 `allocate Ns Live` 预检空间不少于 `Ns + CP_SIZE + S_RESERVED`，下移 `E` 并在 `E[0]` 存入返回地址 `CP`，`y(0)..y(Ns - 1)` 位于 `E[CP_SIZE .. CP_SIZE + Ns - 1]`，退出经 `deallocate Ns` 或中段 `trim N Remaining` 回收；序号由 `beam_file.c:2333` 校验小于 `MAX_REG`（1,024）。

OTP 29.2 栈帧有两项硬约束（`erl_vm.h:70–117`）：其一，常规构建 `CP_SIZE = 1` 词（8 B），开启 `ERLANG_FRAME_POINTERS` 供 `perf` 原生帧指针回溯时须同时存 FP 与 RA，`CP_SIZE = 2` 词（16 B）；其二，BeamAsm `NATIVE_ERLANG_STACK` / ARM64 的原生 `call` 直接压栈，为防止 `test_heap` 恰好放行 2 词后紧随的 `call` 压栈覆写刚分配的堆对象，强制在栈堆交界保留 `S_REDZONE = CP_SIZE * 3`，使 `S_RESERVED = CP_SIZE + S_REDZONE` 为 4 词或 8 词。以每帧 4 个 Y 槽的 100 层非尾递归计：`CP_SIZE = 1` 时每帧 5 词（40 B）、总占 500 词（4,000 B）；开启帧指针 `CP_SIZE = 2` 时每帧 6 词（48 B）、总占 600 词（4,800 B，+20.00%）。尾递归复用 `CP` 不建新帧，栈增量恒为 0 B。

此外，OTP 24 废弃了整帧清零的 `allocate_zero` / `allocate_heap_zero`，改为 `allocate` 配显式 `init_yregs/1` 列表 [[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/genop.tab)，仅把首次 GC 前尚未赋值的槽位写为 `NIL`，消除无效内存写。

### 1.4 F 寄存器：无装箱双精度浮点与生命周期护栏

64-bit 浮点数落在进程堆上时为 Boxed Float，占 `FLOAT_SIZE_OBJECT = 2` 词（16 B）。F 寄存器 `f_reg_array.d[1024]` 允许 7 条活跃指令（`fmove`、`fconv`、`fadd`、`fsub`、`fmul`、`fdiv`、`fnegate`）全程在未装箱 `double` 域内完成算术链，仅在离开基本块时执行一次 `fmove {fr, K}, {x, D}` 装箱写堆（16 B）。对比步步装箱与 F 寄存器末步单次装箱（见 `calc/07.py`）：

| 连续浮点运算步数 | 步步装箱堆分配 | F 寄存器末步装箱 | 节省堆分配 |
|---|---|---|---|
| 8 步 | 16 词（128 B） | 2 词（16 B） | 87.50% |
| 32 步 | 64 词（512 B） | 2 词（16 B） | 96.88% |
| 128 步 | 256 词（2,048 B） | 2 词（16 B） | 99.22% |

为维持零切换拷贝与零 GC 扫描，F 寄存器绝不跨越函数调用、GC 或进程切出。ARM64 BeamAsm 将 `fr(0)..fr(7)` 固定绑定至 callee-save 向量寄存器 `d8..d15`（`num_register_backed_fregs = 8`）免去内存访存；OTP 24 同时废弃了旧版 `fclearerror/0` 与 `fcheckerror/1`，改由算术指令内联检测 `NaN`/无穷大直接跳异常标签。

![X/Y/F 三组寄存器对照：生命周期、存储与硬件映射](assets/07-beam-isa-loader-registers/fig-03.svg)

---

## 第 2 章 · `.beam` 外部二进制格式：IFF 容器、16 类 Chunk 与紧凑操作数编码

### 2.1 `FOR1` / `BEAM` 容器布局与 16 类 Chunk 演进

`.beam` 文件沿用 EA IFF 变体结构：首 12 字节为魔数 `FOR1`（4 B，不设子块嵌套）、大端 32-bit `form_size`（4 B）与类型 `BEAM`（4 B）；其后平铺若干 Chunk，每块含 4 B ASCII `chunk_id`、4 B 大端 `chunk_size` 与载荷，末尾补 0–3 个零字节按 `storage_size = (chunk_size + 3) & ~3` 满足 4 字节对齐 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_file.c)。`beam_file.c` 解析前逐块检查边界并用 `CHECK_ITEM_COUNT` 拦截超 1 GiB 畸形表分配，未知 Chunk（如 Elixir `ExDc`）静默跳过。

OTP 29.2 的 `beamfile_read()`（`beam_file.c:1586–1838`）共识别 16 类 Chunk，缺失 `Code`、`AtU8`、`ImpT`、`ExpT` 任一必需块即中止加载：

| Chunk ID | 必需/可选 | 入 MD5 | 结构与 OTP 28–29 关键演进 |
|---|---|---|---|
| `AtU8` | 必需 | 是 | UTF-8 原子表（0 号槽留给 `NIL` 填 `THE_NON_VALUE`，1 号槽为模块名）；OTP 28 起首 4 B `count < 0` 启用变长原子字节长度 |
| `Atom` | 已废除 | 是 | 旧 Latin-1 原子表；缺 `AtU8` 时返回 `BEAMFILE_READ_OBSOLETE_ATOM_TABLE` |
| `Code` | 必需 | 是 | 16 B 子头（`head_size`、`version=0`、`max_opcode`、`label_count`、`function_count`）+ Compact 字节码 |
| `ImpT` / `ExpT` | 必需 | 是 | 导入表与导出表：每项 12 B，`ImpT` 逐项校验 `arity <= 255` |
| `StrT` | 可选 | 是 | 字符串字面量拼接池，供二进制匹配零拷贝切片 |
| `FunT` | 可选 | 是 | 匿名函数表：每项 24 B，算 MD5 时将 4 B `old_uniq` 置零消除历史差异 |
| `LitT` | 可选 | 是 | 静态字面量池：OTP 28 起首 4 B `uncompressed_size = 0` 停用 zlib，旧非零值仍兼容解压 |
| `Line` | 可选 | 否 | 源码行号表：0 号项未定义，单文件行 `<= 65535` 用 2 B `Uint16`，否则升 4 B `MAKE_LOCATION`（8 bit 文件号 `< 255` + 24 bit 行号） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_code.h) |
| `Type` | 可选 | 否 | 静态类型表：OTP 29 升至 `BEAM_TYPES_VERSION = 4`，增 `BEAM_TYPE_RECORD`（`1 << 12`）并兼容 v3 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_types.h) |
| `Recs` | 可选 | 是 | OTP 29 新增（EEP 79 Native Records）：加载期按 `erts_cmp_flatmap_keys` 预排序字段并存入动态字面量 |
| `DbgB` | 可选 | 是 | OTP 28 新增原生调试器行断点与变量映射表（v1），配合 `debug_line/4` |
| `LocT` / `Meta` | 可选 | 否/是 | `LocT` 仅在 BeamAsm 汇编转储时解析；`Meta` 为保留模块元数据 |
| `Attr` / `CInf` | 可选 | 否 | 模块属性与编译信息（`module_info/1` 读取），生产可经 `beam_lib:strip/1` 裁剪 |

围绕版本兼容与产物裁剪，有四条直接影响发布的工程红线：

1. **`max_opcode` 双门槛（`beam_load.c:189–225`、`beam_asm.erl:99`）**：OTP 29.2 加载器仅放行 `genop_swap_2`（169，OTP 23）至 `MAX_GENERIC_OPCODE`（191，OTP 29）区间的模块，拒绝 OTP 22 及更早产物也拒绝更新版本产物 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c)；OTP 29 编译器反手把生成模块的 `highest_opcode` 地板抬到 `update_record/5`（181，OTP 26），拦截新产物误投 OTP 25 及更早节点 [[18]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_asm.erl)。
2. **OTP 28 取消 `LitT` 块内 zlib（`#8967`）**：免去每次加载临时解压分配并支持嵌入式 `mmap`；OTP 标准库实测未裁剪体积由 46,171,884 B 增至 47,351,240 B（+1,179,356 B，+2.55%），而经 `beam_lib:strip/1` 整文件 gzip 后反由 9,009,382 B 降至 8,926,893 B（-82,489 B，-0.92%），因消除双重压缩提升了外层词典复用 [[30]](https://github.com/erlang/otp/issues/8967)。
3. **`AtU8` 负计数向下不兼容**：OTP 28 遇长 UTF-8 原子将 `AtU8` 计数写负值启用变长，OTP 27 及更早版本无法识别而直接报 `corrupt atom table`。
4. **裁剪边界与 MD5 稳定（`beam_lib.erl:1376–1390`）**：`beam_lib:strip/1` 保留 `significant_chunks`（`Line`、`Type` + 全部 `md5_chunks`），剥离 `Abst`/`Dbgi`/`Attr`/`CInf` [[19]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/beam_lib.erl)[[23]](https://www.erlang.org/doc/apps/stdlib/beam_lib.html)。典型 48.03 KiB 模块（49,184 B，载荷 49,076 B）裁剪后缩至 36.88 KiB（37,768 B，-23.21%），其中 MD5 覆盖 32,884 B 保持与原文件完全一致；若手工工具误删 `Type` 块，加载虽退回 `fallback` 类型表不报错，但 BeamAsm 会丧失全部静态类型边界提示。

### 2.2 Compact Term Encoding 紧凑操作数编码

`Code` 块内每条指令由 1 字节 `opcode` 加变长操作数构成。`beamreader_read_tagged()`（`beam_file.c:167–205`）按首字节低 3 bit 拆出 8 类主标签（`TAG_u` 无符号、`TAG_i` 有符号、`TAG_a` 原子、`TAG_x`/`TAG_y` 寄存器、`TAG_f` 标签、`TAG_h` 废弃字符、`TAG_z` 扩展前缀），按 bit 3 与 bit 4 分三级长度解码：

```c
/* erts/emulator/beam/beam_file.c:167-205 (OTP 29.2 核心位解码) */
val->tag = len_code & 0x07;
if ((len_code & 0x08) == 0) {
    val->word_value = len_code >> 4;                       /* 1 字节: 0..15 */
} else if ((len_code & 0x10) == 0) {
    byte extra_byte;
    LoadAssert(beamreader_read_u8(reader, &extra_byte));
    val->word_value = ((len_code >> 5) << 8) | extra_byte; /* 2 字节: 0..2047 */
} else {
    size_t count = (len_code >> 5) < 7 ? (len_code >> 5) + 2 : read_tag_u() + 9;
    /* 读取 count 字节；超出 60-bit 小整数范围经 marshal_integer 转动态字面量 TAG_q */
}
```

主标签命中 `TAG_z` 时，`beamcodereader_read_next()`（`beam_file.c:2335–2443`）再分派 5 类扩展操作数：`z = 1` 变长参数列表（仅限末操作数，超 8 槽自动从内联 `def_args` 扩至堆）；`z = 2` 浮点寄存器 `TAG_l`（校验 `< 1024`）；`z = 3` 堆分配列表（按普通词/浮点/Fun 汇总并检 32-bit 溢出）；`z = 4` 静态字面量 `TAG_q`（严检 `< static_literals.count` 禁伪造负索引）；`z = 5` 带类型提示的 `TAG_x`/`TAG_y`（`word_value |= index << 10`，依赖 `REG_MASK < 1024`）；旧 `z = 0` 内联浮点已废除直接报错。

由此 `x(0)..x(15)`、`y(0)..y(15)` 与小常量全占 1 B，全部 1,024 槽寄存器至多 2 B。按典型流分布（90% 1 B、9% 2 B、1% 3 B）复算，平均操作数仅 1.11 B，较 32-bit 定长压缩 72.25%，较 64-bit 定长压缩 86.12%。

![BEAM 文件容器与紧凑操作数编码：四字节对齐加变长标签](assets/07-beam-isa-loader-registers/fig-04.svg)

---

## 第 3 章 · Generic ISA → Transform Engine → Specific ISA：指令重写、超指令融合与紧凑打包

### 3.1 外部 Generic ISA 与内部 Specific ISA 的分层契约

`.beam` 文件持久化的是稳定外部 Generic ISA（`lib/compiler/src/genop.tab`），OTP 29.2 从 `1: label/1` 编至 `191: get_record_field/5`，其中 132 条活跃（69.11%，含 OTP 27 `executable_line/2`、OTP 28 `debug_line/4` 及 OTP 29 `bif3/6` 与 6 条原生记录指令），59 条以 `-` 标记废弃永不复用（30.89%，如 OTP 24 废弃的 `allocate_zero/2`、`make_fun2/1` 与 OTP 28 废弃的 `bs_append/8`） [[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/genop.tab)。

把外部 Generic 指令与内部 Specific 指令拆成两层，使编译器只需面向稳定抽象机发射语义规整的字节码，而 ERTS 在每个小版本都能自由增删内部 `i_*` 指令与后端超指令，无需用户重编译旧 `.beam` [[21]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/beam_makeops.md)。送入变换引擎前，`beamcodereader_next()` 还会把 `label | [line] | func_info` 合成伪指令 `int_func_start/5` 并在函数尾补 `int_func_end/2`，统一对齐 NIF 补齐最小尺寸（`BEAM_NATIVE_MIN_FUNC_SZ`：BeamAsm 30 词、解释器 4 词）。

### 3.2 `beam_makeops`、前向滑窗状态机与 `mask[3]` 位掩码匹配

构建期 Perl 工具 `beam_makeops` 将 `genop.tab` 与后端 `ops.tab` 编译为 `gen_opc[]`、`opc[]` 与确定性重写引擎 `erts_transform_engine()`。加载期 `load_code()`（`beam_load.c:417–681`）在单遍前向滑窗中完成流式重写与特化发射 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c)：

```c
/* erts/emulator/beam/beam_load.c:454-494 (OTP 29.2 滑窗核心) */
do_transform:
    if (gen_opc[stp->genop->op].transform) {
        if (stp->genop->next == NULL) goto get_next_instr; /* 预取降短窗率 */
        switch (erts_transform_engine(stp)) {
        case TE_FAIL:         break;                       /* 无规则命中转匹配 */
        case TE_OK:           if (!stp->genop) goto get_next_instr;
                              last_op_next = NULL;
                              goto do_transform;           /* 链式递归融合 */
        case TE_SHORT_WINDOW: goto get_next_instr;         /* 补读 1 条继续 */
        }
    }
```

这套引擎依赖四项关键工程设计：

1. **链式递归合成与批分配**：`TE_OK` 后跳回 `do_transform` 立即对新链表头再匹配，使递推规则可以把相邻 `move` 逐级合并为 `move2_par`、`move3`，把连续 `i_init` 合成 `i_init_seq3..5`；指令节点由 `BeamOpAllocator` 按每块 32 个从 `ERTS_ALC_T_LOADER_TMP` 批申批放，消除逐条 `malloc`。
2. **`mask[3]` 六操作数位掩码特化（`beam_load.c:500–588`）**：每条待发射指令将各操作数类型转为 `1u << type`，每 2 个打包进 1 个 `Uint32`，3 词正好覆盖 6 操作数；随后顺序扫描按「最特化优先」排好序的 `opc[specific]`，三次按位与即可锁定目标 Specific 指令。源码特意以 `if (num_specific != 0)` 护栏跳过废弃的 8 操作数 `bs_append/8`，防写穿 `mask[3]`。
3. **解释器独有的 `r`（`x(0)`）二次核验**：非 BeamAsm 构建对 `involves_r` 指令验证对应 `TAG_x` 确为 0 后改标 `TAG_r` 省去偏移解包；`#ifdef BEAMASM` 直接跳过。

![加载期指令变换状态机：滑窗融合与位掩码特化](assets/07-beam-isa-loader-registers/fig-05.svg)

### 3.3 解释器与 BeamAsm 融合分化及 64-bit 指令字打包复算

传统直接线程化解释器 `emu/beam_emu.c` 每条指令尾部都有一次间接跳转 `goto *((void *)next_pf)`（且实测强制 16 B 对齐 `OpCase` 反而慢约 5%，故放弃对齐） [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/beam_emu.c)。为了砍掉高频间接跳转与字节码体积，解释器在 `emu/ops.tab` 配置了 330 条 `=>` 规则 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/ops.tab)：先重排 `move | line => line | move` 扫清融合障碍（并直接消除非 BIF 尾调用前的 `line`），再在 64-bit Small Code Model 下把标签地址 `&&lb_op` 放进指令词低 32 bit、把最多 2 个 16-bit 寄存器偏移塞进高 32 bit `BeamExtraData(I[0])`（`BEAM_TIGHT_SHIFT = 16`），让 `move_xx` 缩成 1 个 64-bit 机器词（`I += 1`）：

```c
/* 64-bit Small Code Model 下生成的 move_xx（beam_makeops.md:202-210） */
OpCase(move_xx): {
    Eterm tmp_packed1 = BeamExtraData(I[0]);
    BeamInstr next_pf = BeamCodeAddr(I[1]);
    xb((tmp_packed1 >> BEAM_TIGHT_SHIFT)) = xb(tmp_packed1 & BEAM_TIGHT_MASK);
    I += 1;
    GotoPF(next_pf);
}
```

BeamAsm JIT 直接生成顺序执行的原生机器码，摆脱了解释器间接分派环，`jit/x86/ops.tab` 与 `jit/arm/ops.tab` 分别瘦身至 235 条（-28.79%）与 250 条（-24.24%） [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/ops.tab)：x86-64 砍掉 `move2_par`/`move3`/`move_call` 且保留 `init_yregs` 直接批量清零；ARM64 仅保留少数能合并 `ldp`/`stp` 成对访存的尾调融合。两后端共同保留的高收益变换是把 `select_val` 降维为 $`O(1)`$ 跳转表、$`O(\log n)`$ 二分或线性搜索，并在加载期借 `beam_load_map_key_sort()` 预排 Map 键序。

![解释器与 BeamAsm 融合分化：分派压缩对原生码生成](assets/07-beam-isa-loader-registers/fig-06.svg)

对照四类高频指令序列在解释器下的分派与内存词数压缩比（详见 `calc/07.py`）：

| 典型指令序列 | 分派变化（降幅） | 朴素未打包 | 单条打包 | 融合+打包（较未打包 / 较单条） |
|---|---|---|---|---|
| 3× `move y, x` → `move3` | 3 → 1（-66.67%） | 9 词 | 3 词 | 2 词（-77.78% / -33.33%） |
| 5× `i_init` → `i_init_seq5` | 5 → 1（-80.00%） | 10 词 | 5 词 | 1 词（-90.00% / -80.00%） |
| `move \| deallocate \| return` | 3 → 1（-66.67%） | 6 词 | 3 词 | 1 词（-83.33% / -66.67%） |
| `move x, x(0) \| call f` | 2 → 1（-50.00%） | 6 词 | 3 词 | 2 词（-66.67% / -33.33%） |

仅 64-bit 高位打包即压缩 50.00%–66.67% 词数，叠加超指令融合后 5 槽初始化被压成 1 词 1 次分派（-90.00% 词数、-80.00% 分派）。

---

## 第 4 章 · 非阻塞两阶段模块加载器：`prepare_loading`、`finish_loading` 与三代 `code_ix`

### 4.1 并行无锁准备与双权限非阻塞提交

OTP R16 以前，加载任何 `.beam` 模块都会暂停全节点调度器（Stop-The-World）单线程改写全局代码表，在多核大机上引发明显尾延迟抖动 [[22]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md)。R16 引入的两阶段原语将重活与提交彻底拆离（`beam_bif_load.c:231–568`） [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)：

- **`erlang:prepare_loading(Module, Binary)`（多核并行、零全局锁）**：在调用方普通进程内创建封装 `LoaderState` 的 Magic Binary（`ERTS_ALC_T_PREPARED_CODE`，挂析构函数 `beam_load_prepared_dtor`），完成全部 Chunk 校验、`max_opcode` 核验、模块名比对、`load_code()` 变换及 BeamAsm 本地机器码生成，全程不触碰活跃全局表；若放弃提交，GC 自动回收。OTP 26 起 `code:ensure_loaded/1` 也将准备阶段卸载给调用方进程执行，仅由 `code_server` 管锁与提交 [[20]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code.erl)。
- **`erlang:finish_loading(PreparedList)`（单写者、零 STW 原子批量提交）**：为分离代码加载、Purge 与在线追踪断点，OTP 29.2 在 `code_ix.c:77–82, 378–428` 维护两把无阻塞进程队列权限——`code_stage_permission` 与 `code_mod_permission`，并规定只准先 `stage` 后 `mod` 防死锁 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c)。未抢到时仅 `erts_suspend()` 挂起加载进程让出，其余业务进程照常运行；唤醒等待者时还会检查 `ERTS_PXSFLG_GC`，先放行待 GC 进程防其捏锁卡死全节点。

拿锁后 `finish_loading_1` 依次执行四道门禁：① 校验正规列表与未提交 Magic Binary；② 若批量 `n > 1` 且含 `-on_load()` 模块，因无法对任意回调做多模块原子回滚直接返 `system_limit`；③ 开启 `erts_start_staging_code_ix(n)` 检查同批重名（`duplicated`）与占满 `curr`+`old` 未 Purge 槽位（`not_purged`），有错则 `abort` 无损回滚；④ 通过后进入不可失败提交区，仅目标存在活跃 trace 断点或全局 `on_load` 追踪时临时走 `erts_thr_progress_block()` 短阻塞，其余常规路径全程无阻塞。

![两阶段非阻塞加载时序：并行准备与指令屏障原子切换](assets/07-beam-isa-loader-registers/fig-07.svg)

### 4.2 三代 `code_ix`、指令屏障与无屏障读因果可见性

为让最热的外部调用 `Mod:Fun/Arity` 实现无锁、无内存屏障只读，`code_ix.c` 采用 `ERTS_NUM_CODE_IX = 3` 三代环形槽位（`active`、`staging`、`prev_active`），在 `start_staging` 时统一复制更新 6 类访问表：`beam_catches`、`fun`、`export`、`record`（OTP 29 新增）、`module` 与 `beam_ranges` [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c)。采用 3 代而非 2 代，是因为上一轮提交已越过 Thread Progress 屏障，使两轮前的索引天然洗净可立即复用为下轮 `staging`，免去起步前额外等待一轮全局进度。其指针表内存代价极低：10,000 个导出函数在解释器（3 槽）仅占 240,000 B（234.38 KiB），BeamAsm（4 槽，第 4 槽 `ERTS_SAVE_CALLS_CODE_IX = 3` 供 `save_calls` 拦截且 `Export` 与 `ErlFunEntry` 共享 `ErtsDispatchable` 布局）仅占 320,000 B（312.50 KiB）。

`staging_epilogue()` 写入完毕并不立即切索引，而是经 `erts_schedule_code_barrier()` 派发两步屏障：在需显式同步指令缓存的 BeamAsm 平台（如 ARM64）先向全普通调度器下发 `ERTS_THR_INSTRUCTION_BARRIER` aux work，末核完成后再挂接 Thread Progress 回调等待全托管线程推进一纪元；回调 `commit_code_ix` 随后以单次原子写翻转索引并唤醒加载进程：

```c
/* erts/emulator/beam/code_ix.c:154-168 (OTP 29.2 原子翻页) */
export_staged_write_lock(); fun_staged_write_lock(); record_staged_write_lock();
{
    ix = erts_staging_code_ix();
    erts_atomic32_set_nob(&the_active_code_index, ix);
    erts_atomic32_set_nob(&the_staging_code_index, (ix + 1) % ERTS_NUM_CODE_IX);
}
record_staged_write_unlock(); fun_staged_write_unlock(); export_staged_write_unlock();
```

运行态经 `erts_atomic32_read_nob` 无屏障读取索引（BeamAsm 缓存在 `r12`/`x24`），各核虽在微秒窗口内先后见新，但发消息、写 ETS 等一切 IPC 均隐含硬件内存屏障——只要进程 A 按新版代码发出消息，接收方 B 读消息时必然同步看见新版代码索引，守住因果一致性 [[22]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md)。原生 BIF 则须在单次调用内只读一次快照并复用，避免并发切换读到跨代元数据。

![三代代码索引轮转环与六类访问表的无锁读隔离](assets/07-beam-isa-loader-registers/fig-09.svg)

### 4.3 `BeamCodeHeader`、正负双字面量表与 `ErtsLiteralArea` 定型

加载完成的模块由 `BeamCodeHeader`（`beam_code.h:59–138`）统一索引，包含函数总数、`attr_ptr`/`compile_ptr`、`literal_area`、`on_load`、`line_table`、BeamAsm 覆盖率与调试表、`md5_ptr`、`-nifs()` 位表以及带末尾边界哨兵的 `functions[num_functions + 1]` [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_code.h)。每个函数入口正前方紧贴 `ErtsCodeInfo`（含 `gen_bp` 断点指针与 `ErtsCodeMFA`），使异常回溯只需对指令指针 `I` 前移固定偏移即 $`O(1)`$ 反查 MFA。

字面量采用正负隔离双表（`beam_file.c:1918–2038`）：静态表（`0..count-1`）承载 `LitT` 解码结果，指令流 `TAG_q` 只准索引非负项；动态表（按位取反 `~0, ~1, ...`）承载溢出大整数、文件名列表、`Recs` 原生记录定义及变换合成常量，支持逆向去重。最终在 `beam_load_finalize_code()`（`jit/asm_load.c:1032–1057`）把两张表的临时堆碎片一次性拷贝入 `ERTS_ALC_T_LITERAL` 分配的连续只读 `ErtsLiteralArea` 并回填机器码指针 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/asm_load.c)，使进程传递常量零拷贝且每进程 GC 凭 `erts_is_literal()` 单次地址区间比较即跳过整棵字面量树。

![模块加载异常排查与裁剪选型树：先判版本再验锁与块](assets/07-beam-isa-loader-registers/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：浮点寄存器回绕、255 参数溢出段错误与加载锁挂死

### 5.1 【公开事故】Erlang/OTP（BeamAsm JIT / `asm_load.c`）浮点寄存器二次缩放致 `{fr, 128}` 静默覆写 `{fr, 0}`（`erlang/otp#11910`，2026）

- **现象与证据**：2026 年 10 月 `erlang/otp#11910` 报告 x86-64 BeamAsm（复现于 OTP 28.5、29.0.2、29.1.2）下，单函数同时活跃超 128 个浮点寄存器时，`{fr, N}` 与 `{fr, N - 128}` 静默别名碰撞且不抛异常 [[25]](https://github.com/erlang/otp/issues/11910)。报告者的自动微分生成代码 82 个输出梯度静默算错 39 个；3 指令最简复现写入 `{fr, 0} = 1.0` 与 `{fr, 128} = 2.0` 后读 `{fr, 0}` 返回 `2.0`。
- **OTP 29.2 源码级根因**：传统解释器 `emu/emu_load.c:1097–1100` 把浮点操作数 `case 'l'` 预乘 `sizeof(FloatDef) = 8` 转为字节偏移以配合 `lb(N)` [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/emu_load.c)；而 BeamAsm 加载器 `jit/asm_load.c:554–557` 照搬了这行乘法：

```c
/* erts/emulator/beam/jit/asm_load.c:554-557 (OTP 29.2) */
case 'l': /* Floating point register. */
    BeamLoadVerifyTag(stp, tag_to_letter[tag], *sign);
    curr->val = curr->val * sizeof(FloatDef);
    break;
```

  但 JIT 后端按数组下标消费该值：`jit/beam_jit_args.hpp:315–317` 的 `ArgFRegister::get()` 先对 `val` 执行 `val & REG_MASK`（模 1,024） [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_args.hpp)，随后 `x86/arm` 的 `getFRef()` 再次乘以 `sizeof(FloatDef)`。结果 `fr(N)` 落入物理槽位 $`(8 N) \bmod 1024`$：`fr(127)` 落槽 1,016（8,128 B），`fr(128)` 回绕至槽 0 覆写 `fr(0)`，`[128..1023]` 共 896 个高位槽全部以 128 为周期精准撞车（`calc/07.py` 实证 896/896）。截至 OTP 29.2 发版该缺陷仍在开放跟踪；补丁落地前，超多活跃浮点函数可通过拆分函数压低峰值寄存器号至 `< 128` 或加 `+no_ssa_opt_float` 临时规避。

### 5.2 【公开事故】Erlang/OTP（模块加载器 `beam_load.c` / `MAX_ARG = 255`）255 参 `fun` 捕获自由变量触发 OTP 27.0 `SIGSEGV`（`erlang/otp#9113`，2024）

- **现象与证据**：2024 年 11 月 `erlang/otp#9113` 报告，拥有 255 个显式参数的 `fun` 只要额外捕获 1 个外层自由变量，虽能编译通过，加载时却报 `beam/beam_load.c(632): Error loading function ... op i_func_info: IaaI: too many arguments: 256` 并返回 `{error, badfile}`，且在 OTP 27.0 上直接触发 `SIGSEGV` 进程崩溃 [[26]](https://github.com/erlang/otp/issues/9113)。
- **根因与修复**：BEAM 把匿名函数提升为模块隐藏函数，并将 `num_free` 个捕获变量作为隐藏实参追加至 X 寄存器末端，使真实元数达 256，突破 `MAX_ARG = 255`。编译器前端曾漏检闭包展平后的总元数，把非法字节码漏入 `.beam` 导致 OTP 27.0 加载越界崩溃。PR `#9121`（合入 OTP 28.0）在最终门禁 `beam_validator` 强制拦截所有超 `MAX_ARG` 函数并修正了系统限制文档 [[27]](https://github.com/erlang/otp/pull/9121)。

### 5.3 【公开事故】Erlang/OTP（`code_server` 两阶段加载协议）校验失败漏释放锁致 `code:ensure_loaded/1` 永久挂死（`erlang/otp#7725`，2023–2024）

- **现象与证据**：2023 年 10 月 `erlang/otp#7725` 报告在 macOS 大小写不敏感文件系统运行 OTP 26.1 / 26.1.1 时，拼错模块大小写调用 `code:ensure_loaded('Elixir.FOo')` 首次因模块名不匹配返回 `{error, badfile}`，第二次调用即永久挂死 [[28]](https://github.com/erlang/otp/issues/7725)。
- **根因与修复**：OTP 26.1 把 `prepare_loading/2` 卸载给调用方进程后，`code_server` 先对模块加锁并将磁盘上 `'Elixir.Foo.beam'` 交给客户端；客户端在 `beam_load.c:185` 校验模块名失败返回 `{error, badfile}` 时，初版代码漏掉了向 `code_server` 回调释放锁，使后续所有加载请求永久死等。PR `#7755` 在 `lib/kernel/src/code.erl:591–594` 的错误分支补全 `call({load_error, Mod, Ref})` 解锁清理，彻底封堵此类协议缺口 [[29]](https://github.com/erlang/otp/pull/7755)。

### 5.4 【示意】千模块热发布下串行、全量原子与分批原子加载的时延与内存算例

以下为按机制构造的示意场景，数字为算例（不含真实企业，由 `calc/07.py` 确定性复算）。设 16 核节点热加载 1,000 个模块（每模块 `.beam` 48 KiB，准备态 `ERTS_ALC_T_PREPARED_CODE` 占 96 KiB，定型常驻代码+字面量 56 KiB；单模块 `prepare_loading` 1.60 ms、写入 staging 表 0.08 ms、每轮指令屏障 + Thread Progress 0.80 ms）：

| 加载编排策略 | 准备耗时 | 提交耗时（屏障轮数） | 总耗时（加速比） | `PREPARED_CODE` 瞬时峰值 |
|---|---|---|---|---|
| 方案 A：逐模块串行（1×1,000） | 1,600.0 ms | 880.0 ms（1,000 轮） | 2,480.0 ms（1.00x） | 0.09 MiB |
| 方案 B：8 并发准备 + 1 次原子提交 | 200.0 ms | 80.8 ms（1 轮） | 280.8 ms（8.83x） | 93.75 MiB |
| 方案 C：8 并发准备 + 10×100 分批提交 | 208.0 ms | 88.0 ms（10 轮） | 296.0 ms（8.38x） | 9.38 MiB（较 B 降 90.00%） |

方案 A 把 35.48% 时间耗在 1,000 轮全局屏障；方案 B 虽然提速至 8.83x，但千份 Magic Binary 峰值 93.75 MiB 叠加 Purge 前 `curr`+`old` 双版本常驻 109.38 MiB（$`54.69 \times 2`$），总瞬时增量达 203.13 MiB，在紧配额容器内易触 OOM；方案 C 按每批 100 模块提交，仅多花 15.2 ms（仍 8.38x 加速）却把临时峰值压低 90.00% 至 9.38 MiB。凡含 `-on_load()` 模块还须提前经 `erlang:has_prepared_code_on_load/1` 拆出单模块提交，以免触发批量 `system_limit`。

---

## 第 6 章 · Runbook：BEAM 模块格式、寄存器压力与加载器健康检查清单

- [ ] **发布前校验目标节点 OTP 版本与 `max_opcode` 窗口**：用 `beam_lib:chunks(Beam, ["Code"])` 读取子头第 3 字段 `max_opcode`；OTP 29.2 加载器仅放行 `[169, 191]`，编译器默认地板 181（仅兼容 OTP 26+），滚动升级先升运行时再发新产物。
- [ ] **排查 `AtU8` 负计数跨版本兼容**：混跑 OTP 27 与 OTP 28/29 时检查 `AtU8` 首 4 B 计数是否为负（长 UTF-8 原子变长标记），避免旧节点报 `corrupt atom table` 拒载。
- [ ] **规范 `.beam` 裁剪保留 `Type` 与 `Line`**：发布瘦身统一用 `beam_lib:strip_files/1` 或 `strip_release/1`，确认 `beam_lib:info/1` 保留全部 `significant_chunks`，避免自研脚本误删 `Type` 使 BeamAsm 退化为 `fallback` 无类型检查。
- [ ] **核对运行态与磁盘 MD5 排除幽灵版本**：比对 `Mod:module_info(md5)` 与 `beam_lib:md5(BeamPath)`，不一致时查 `code:which(Mod)` 与 `code:get_path()` 排查多路径遮蔽。
- [ ] **审查 OTP 29 默认代码路径顺序**：确认 `code:get_path()` 中当前目录 `.` 位于系统库之后，避免启动脚本 `-pa .` 强行前置引入损坏 `.beam` 劫持核心模块。
- [ ] **巡检未 Purge 旧版滞留与代码内存**：采集 `erlang:memory(code)` 与 `length([M || {M, _} <- code:all_loaded(), erlang:check_old_code(M)])`，稳态预期为 0；持续大于 0 时排查滞留旧代码的进程并执行 `code:soft_purge/1`。
- [ ] **批量热加载前分流 `-on_load()` 与控批大小**：调用 `erlang:finish_loading/1` 前用 `erlang:has_prepared_code_on_load/1` 拆出 `on_load` 模块单提交防 `system_limit`，每批控制在 100 模块内将 `PREPARED_CODE` 峰值压在 15 MiB 下。
- [ ] **排查 `code_server` 积压与加载锁挂死**：若 `code_server` 队列持续高于 10 或 `code:ensure_loaded/1` 超时 5 秒，检查 `-on_load()` 是否外部自调用本模块；OTP 26.1 / 26.1.1 升级至含 PR `#7755` 修复版本。
- [ ] **审查生成代码的 Y 槽深与 255 参数上限**：对宏或 DSL 生成的大模块跑 `erlc -S` 检查 `allocate` 槽数与函数元数；元数接近 255（含闭包自由变量）或活动 Y 槽超 200 时改为元组/Map 传参并拆分函数。
- [ ] **排查 OTP 28.5–29.2 JIT 高位浮点寄存器别名**：对数值计算/自动微分模块扫描 `.S` 文件是否含 `{fr, N}` 且 `N >= 128`；命中则拆块压低活跃浮点数量至 `< 128` 或临时传 `+no_ssa_opt_float` 等待 `#11910` 官方补丁。
- [ ] **开启帧指针采样前核算栈深余量**：启用 `ERLANG_FRAME_POINTERS`（`CP_SIZE` 1→2 词、`S_RESERVED` 4→8 词）前抽检深递归进程 `stack_size`，为栈深超 5,000 词的进程预留至少 20% `max_heap_size` 余量。
- [ ] **接入加载告警与 1 分钟回滚基线**：对日志 `Error loading module`、`too many arguments`、`not_purged`、`corrupt` 配置发布阻断告警；上线前留存 15 分钟 `erlang:memory(code)` 与热点 RPC P99 基线，异常切换上一批已核 MD5 归档回滚。

---

## 延伸阅读

- 本书相邻篇：[ERL-01 Eterm 与 Atom 表](./01-eterm-tagging-box-atoms.md)、[ERL-03 Tuple/List/Map 与 Native Records](./03-tuples-lists-maps-records.md)、[ERL-04 PCB 与共享栈堆](./04-process-pcb-heap-stack-mailbox.md)、[ERL-06 编译器管线与 BEAM SSA](./06-compiler-pipeline-core-ssa.md)、[ERL-08 BeamAsm 原生 JIT](./08-beamasm-jit-x86-arm64.md)、[ERL-15 persistent_term 与字面量区全局 GC](./15-persistent-term-atomics-literals.md)、[ERL-19 双版本代码表与热升级](./19-code-loading-hot-upgrade-purge.md)。
- 跨语言兄弟书：[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)、[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_vm.h` — `MAX_ARG`, `MAX_REG`, `CP_SIZE` & `S_RESERVED` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_process.h` — `ErtsSchedulerRegisters` & `struct process` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)

[3] Erlang/OTP Team. `erts/emulator/beam/beam_file.c` — IFF Parser, 16 Chunks, Compact Encoding & `Recs` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_file.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_file.c)

[4] Erlang/OTP Team. `erts/emulator/beam/beam_load.c` — `max_opcode` Bounds, `load_code` & `mask[3]` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c)

[5] Erlang/OTP Team. `erts/emulator/beam/beam_bif_load.c` — `prepare_loading/2` & `finish_loading/1` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)

[6] Erlang/OTP Team. `erts/emulator/beam/beam_code.h` — `BeamCodeHeader` & `MAKE_LOCATION` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_code.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_code.h)

[7] Erlang/OTP Team. `erts/emulator/beam/beam_types.h` — `BEAM_TYPES_VERSION = 4` & `BEAM_TYPE_RECORD` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_types.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_types.h)

[8] Erlang/OTP Team. `erts/emulator/beam/code_ix.c` — Three-Generation `code_ix` & Permission Queues (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c)

[9] Erlang/OTP Team. `erts/emulator/beam/emu/beam_emu.c` — Direct-Threaded `process_main` & Register Bindings (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/beam_emu.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/beam_emu.c)

[10] Erlang/OTP Team. `erts/emulator/beam/emu/emu_load.c` — Interpreter Emission & Byte-Offset Scaling (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/emu_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/emu_load.c)

[11] Erlang/OTP Team. `erts/emulator/beam/emu/ops.tab` — 330 Interpreter Superinstruction Rules (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/ops.tab](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/emu/ops.tab)

[12] Erlang/OTP Team. `erts/emulator/beam/jit/asm_load.c` — JIT Loader, Float Scaling & `ErtsLiteralArea` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/asm_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/asm_load.c)

[13] Erlang/OTP Team. `erts/emulator/beam/jit/beam_jit_args.hpp` — `ArgFRegister::get()` & `REG_MASK` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_args.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_args.hpp)

[14] Erlang/OTP Team. `erts/emulator/beam/jit/x86/beam_asm.hpp` — x86-64 Register Anchoring & `getFRef` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp)

[15] Erlang/OTP Team. `erts/emulator/beam/jit/arm/beam_asm.hpp` — ARM64 Register Anchoring (`XREG0..5`, `d8..d15`) (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp)

[16] Erlang/OTP Team. `erts/emulator/beam/jit/x86/ops.tab` — 235 x86-64 BeamAsm Rules (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/ops.tab](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/ops.tab)

[17] Erlang/OTP Team. `lib/compiler/src/genop.tab` — 191 External Generic BEAM Opcodes (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/genop.tab](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/genop.tab)

[18] Erlang/OTP Team. `lib/compiler/src/beam_asm.erl` — Minimum `highest_opcode` Floor (`update_record/5`) (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_asm.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_asm.erl)

[19] Erlang/OTP Team. `lib/stdlib/src/beam_lib.erl` — `md5_chunks`, `significant_chunks` & `strip/1` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/beam_lib.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/beam_lib.erl)

[20] Erlang/OTP Team. `lib/kernel/src/code.erl` — Client-Side `ensure_prepare_loading/3` & `load_error` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code.erl)

[21] Björn Gustavsson / Erlang/OTP Team. The `beam_makeops` Script (OTP 29.2, 2017–2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/beam_makeops.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/beam_makeops.md)

[22] Sverker Eriksson / Erlang/OTP Team. Non-blocking Code Loading (OTP 29.2, 2014–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md)

[23] Erlang/OTP Team. `beam_lib` Module Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/stdlib/beam_lib.html](https://www.erlang.org/doc/apps/stdlib/beam_lib.html)

[24] Erik Stenman. The BEAM Book — Register VM, Instructions & Code Loading (2017–2025) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

[25] Erlang/OTP Issue #11910. JIT: float register `{fr,N}` aliases `{fr,N-128}` (2026) [https://github.com/erlang/otp/issues/11910](https://github.com/erlang/otp/issues/11910)

[26] Erlang/OTP Issue #9113. Maximum number of `fun` arguments — 255 + captured variable segfaults OTP 27.0 (2024) [https://github.com/erlang/otp/issues/9113](https://github.com/erlang/otp/issues/9113)

[27] John Högberg / Erlang/OTP PR #9121. `beam_validator`: Reject functions with more than `MAX_ARG` arguments (2024) [https://github.com/erlang/otp/pull/9121](https://github.com/erlang/otp/pull/9121)

[28] Erlang/OTP Issue #7725. `code:ensure_loaded/1` hangs on case typo in module (2023–2024) [https://github.com/erlang/otp/issues/7725](https://github.com/erlang/otp/issues/7725)

[29] José Valim / Erlang/OTP PR #7755. Fix regressions in `code:ensure_loaded/1` (2023) [https://github.com/erlang/otp/pull/7755](https://github.com/erlang/otp/pull/7755)

[30] Erlang/OTP Issue #8967. Make literals chunk uncompressed on Erlang/OTP 28 (PR #8988, 2024) [https://github.com/erlang/otp/issues/8967](https://github.com/erlang/otp/issues/8967)

---

上一篇：[ERL-06｜编译与 BeamAsm JIT｜编译器管线：Erlang AST、Core Erlang、BEAM SSA 与别名分析](./06-compiler-pipeline-core-ssa.md) · [目录](./README.md) · 下一篇：[ERL-08｜编译与 BeamAsm JIT｜BeamAsm 原生 JIT：从解释器到 AsmJit 模板编译（OTP 24–29）](./08-beamasm-jit-x86-arm64.md)
