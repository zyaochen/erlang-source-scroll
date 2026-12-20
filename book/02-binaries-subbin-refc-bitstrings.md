# ERL-02｜值、进程与邮箱｜Binary 四种内部表示、Sub-binary 视图与 Refc Binary 堆外陷阱

> **一句话**：BEAM 以 64 B 切分进程私有堆与全局共享堆，并在 OTP 27–29.2 将经典四套位串结构体统一为 `ErlHeapBits`、`ErlSubBits` 与 `BinRef` 三种物理载体；这套设计让跨进程零拷贝扇出省出近百倍内存，却也引入老年代滞留、Sub-binary 钉死母块、驱动层泄漏与虚拟堆 GC 抖动四类生产顽疾。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2（ERTS 17.1.3）的位串物理词布局、64 B 隐性复制切分边界、MSO 链表与 `bin_vheap_sz` 虚拟堆 GC 触发链、可写二进制原地追加与惰性收缩、以及 BeamAsm x86-64/ARM64 小端多段 JIT 合并逐层拆到源码行级，帮助定位「`erlang:memory(binary)` 持续增长但单进程堆很小」「ETS 仅存百字节字段却占用数 GiB 内存」「`recon:bin_leak/1` 查不到任何进程持有者」「升级 OTP 27+ 后高频小消息吞吐回退」四类线上疑难。
>
> 使用方式：可顺读建立从 64-bit 词布局到堆外回收与 JIT 机器码的完整模型，也可直接对照末节 Runbook 排查线上异常。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（64 B 切分与 OTP 27 三结构体统一）**：OTP 29.2 在 `erl_bits.h` 保持 `ERL_ONHEAP_BINARY_LIMIT = 64`（512 bits）作为私有堆与全局 `binary_alloc` 共享堆的分水岭 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)。自 OTP 27 位串重构（PR `#7828`）起，直接暴露的 `ProcBin` 退役，堆外位串统一为 5 词 `ErlSubBits` 指向 3 词 `BinRef`（`ERL_REFC_BITS_SIZE = 8` 词，64-bit 下 64 B） [[23]](https://github.com/erlang/otp/pull/7828)。64 KiB 负载向 100 进程扇出时总内存仅 72,032 B，较全拷贝 6,620,752 B 省 91.91 倍。
- **结论 2（Sub-binary 64 B 隐性内联与钉死分水岭）**：`erts_build_sub_bitstring()` 对 `<= 64 B` 切片直接内联为 `ErlHeapBits` 并脱钩母块；`>= 65 B` 才生成 `ErlSubBits` 复用母 `BinRef`。1 MiB 母块切出 65 B 留存即放大 16,133.4 倍；10,000 条 128 B 钉死 9.77 GiB，调 `binary:copy/1` 后仅 2.14 MiB（省 99.98%），单次仅耗 2.0 归约（时间片 0.05%）。
- **结论 3（虚拟堆默认门槛是 46,422 词，高于字面 32,768 词）**：`erl_vm.h` 定义 `VH_DEFAULT_SIZE = 32768`，但 `erl_init.c` 启动时经 `erts_next_heap_size(32768, 0)` 对齐 Fibonacci+1 堆尺码表，实际 `BIN_VH_MIN_SIZE` 为 46,422 词（64-bit 下 371,376 B，约 362.67 KiB）。Minor GC 遇老年代 `BinRef` 即 `break`，直到 `bin_old_vheap >= bin_old_vheap_sz` 才升级 Fullsweep。
- **结论 4（尾部可写追加与 OTP 29 小端 JIT 消除主热路径拷贝）**：独占尾部追加与 OTP 26+ 别名分析 `private_append` 实现摊销 $`O(N)`$ 扩容（`<= 16 MiB` 翻倍、`> 16 MiB` 增 20%），10,000 次 1 KiB 追加仅 13 次 `realloc`、写放大 2.64 倍，而朴素头插拷贝 47.69 GiB、写放大 5,000.5 倍。OTP 29（PR `#10126`）在 `beam_jit_bs.cpp` 补齐小端多段逆序 64-bit 寄存器累加与匹配窗口融合。
- **结论 5（三类线上异常工具盲区迥异）**：Heroku Logplex（2013）长寿缓冲进程滞留十万级引用（20 分钟 `binary` 2.79 → 3.21 GB），靠 `recon:bin_leak/1` 捕获；Apache CouchDB（2022–2023，`#5876`/`#7834`）分布网分片致 `tcp_inet` 泄漏 794,203 块，`recon:bin_leak/1` 失明，需用 `instrument:allocations()`；RabbitMQ（2024，`#8229`）OTP 27.0-rc1 上 100 B 消息吞吐 90k → 55k msgs/s，揭示精确 `vheap` 计费下 `min_bin_vheap_size` 的关键作用。

本篇按四维展开：结构上拆解 64-bit `ErlHeapBits`/`ErlSubBits`/`BinRef`/`Binary` 与 `base_flags` 2-bit 复用；时序上追踪跨进程传递、老年代滞留与可写块钉死；成本上复算 64 B 阈值、虚拟堆迟滞带与 `binary:copy/1` 让出节奏；演进上梳理经典四结构体到 OTP 29 小端 JIT 的四代脉络。

![BEAM 二进制四代演进：从四结构体到小端 JIT](assets/02-binaries-subbin-refc-bitstrings/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 64 B 阈值背后的物理结构是什么？OTP 27 改了什么？ | `ErlHeapBits`、`ErlSubBits`、`BinRef`、`Binary`、`base_flags` | `erts_debug:flat_size/1`、`erlang:memory/1` |
| 第 2 章 | 为何小切片会锁死数 GiB 内存？64 B 内外有何区别？ | `erts_build_sub_bitstring`、64 B 内联、`binary:copy/1` Trapping | `binary:referenced_byte_size/1`、`byte_size/1` |
| 第 3 章 | 进程堆很小为何不回收堆外大二进制？虚拟堆怎么算？ | MSO、`BIN_VH_MIN_SIZE = 46422`、`sweep_off_heap`、`+hmaxib` | `erlang:process_info(Pid, binary)`、`recon:bin_leak/1` |
| 第 4 章 | 拼接为何有时 $`O(N)`$ 有时 $`O(N^2)`$？OTP 29 JIT 快在哪？ | `GROW_PROC_BIN_SIZE`、`private_append`、`beam_ssa_bsm`、小端累加 | `compile` `+bin_opt_info`、`erts_debug:disassemble/1` |
| 第 5 章 | 长寿滞留、驱动层泄漏与升级吞吐回退如何发生？ | Heroku Logplex、CouchDB `#5876`/`#7834`、RabbitMQ `#8229` + 算例 | `instrument:allocations/0`、`msacc:print/1` |
| 第 6 章 | 上线前与排障中按什么量化红线逐项核查？ | 12 项二进制内存与位语法治理核查清单 | `recon` / `instrument` / `msacc` / `observer` |

---

## 第 1 章 · 四类逻辑角色与 OTP 27–29.2 三结构体大统一

### 1.1 Share-Nothing 的代价与 64 B 分水岭

BEAM 每进程拥有独立私有堆与私有 GC，跨进程发送消息默认深拷贝以消除全节点 STW；但面对数 KiB 至数十 MiB 的网络帧与文件分片，全量深拷贝会迅速耗尽带宽 [[17]](https://www.erlang.org/doc/system/binaryhandling.html)。BEAM 因此按 64 B 硬阈值将位串（位长为 8 倍数者称 Binary）切为两套后端：

- **私有堆内联（Heap Binary）**：净长 `<= ERL_ONHEAP_BINARY_LIMIT`（64 B / 512 bits）直接落在私有堆上，发送或写入 ETS 时按字节深拷贝，避开全局分配器争用与原子计数缓存行乒乓。
- **全局共享堆（Refc Binary）**：净长 `>= 65 B` 将载荷分配在全局 `binary_alloc` 的 `Binary` 中并维护原子计数 `erts_refc_t refc` [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_binary.h)，跨进程传递与 ETS 写入仅拷贝句柄并令 `refc` 加一。

64 B 源于元数据平衡：64-bit 下堆外句柄（`ErlSubBits`+`BinRef`）占私有堆 8 词（64 B），叠堆外 `Binary` 32 B 头共 96 B 固定元数据；而 64 B 内联 `ErlHeapBits` 总占 10 词（80 B）且零原子开销。`IS_BINARY_SIZE_OK` 约束单块上限为 `ERTS_UWORD_MAX / CHAR_BIT`（$`2^{61}-1`$ B），防止位长溢出 64-bit `Uint`。下表核算 64-bit 开销与 100 路扇出（101 持有者）总内存（不含分配器块头）：

| 载荷 | OTP 29.2 载体 | 私有堆 | 堆外 | 单持有者 | 101 持有者（BEAM vs 全拷贝） |
|---|---|---|---|---|---|
| 0 B | `ErlHeapBits` | 2 词（16 B） | 0 B | 16 B | 1,616 B vs 1,616 B（1.00x） |
| 32 B | `ErlHeapBits` | 6 词（48 B） | 0 B | 48 B | 4,848 B vs 4,848 B（1.00x） |
| 64 B | `ErlHeapBits` | 10 词（80 B） | 0 B | 80 B | 8,080 B vs 8,080 B（1.00x） |
| 65 B | `ErlSubBits`+`BinRef`→`Binary` | 8 词（64 B） | 97 B | 161 B | 6,561 B vs 8,888 B（省 1.35x） |
| 256 B | `ErlSubBits`+`BinRef`→`Binary` | 8 词（64 B） | 288 B | 352 B | 6,752 B vs 27,472 B（省 4.07x） |
| 4,096 B | `ErlSubBits`+`BinRef`→`Binary` | 8 词（64 B） | 4,128 B | 4,192 B | 10,592 B vs 415,312 B（省 39.21x） |
| 65,536 B | `ErlSubBits`+`BinRef`→`Binary` | 8 词（64 B） | 65,568 B | 65,632 B | 72,032 B vs 6,620,752 B（省 91.91x） |

65 B 单份（161 B）略大于 64 B（80 B），但扇出 10 路（11 持有者）即以 801 B 低于全拷贝 968 B（省 1.21x）；64 KiB 扇出 100 路省出 91.91 倍。

### 1.2 从传统四结构体到 OTP 27 三结构体大统一（PR `#7828`）

OTP 26 之前沿用经典四结构体模型：`ErlHeapBin`、直接暴露的 `ProcBin`（6 词）、切片 `ErlSubBin`（4 词）与匹配状态 `ErlBinMatchState`。OTP 27（PR `#7828`，2023 年 11 月合入）全面重写位串子系统。OTP 29.2 的 `erl_term.h`（第 108–143 行）仅保留三个位串 Boxed Header 子标签 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)：

```c
/* erts/emulator/beam/erl_term.h (OTP 29.2) */
#define _BITSTRING_TAG_MASK     (~(0x1 << _TAG_PRIMARY_SIZE) & _TAG_HEADER_MASK)
#define HEAP_BITS_SUBTAG        __MAKE_SUBTAG(0x8) /* 1000: ErlHeapBits */
#define SUB_BITS_SUBTAG         __MAKE_SUBTAG(0x9) /* 1001: ErlSubBits  */
#define BIN_REF_SUBTAG          __MAKE_SUBTAG(0xA) /* 1010: BinRef (内部句柄) */
```

`HEAP_BITS_SUBTAG`（`0b1000`）与 `SUB_BITS_SUBTAG`（`0b1001`）仅差 1 bit，单次掩码即可判断用户可见位串；`BIN_REF_SUBTAG`（`0b1010`）被排除在外，永不直接暴露给 Erlang 代码，所有堆外位串 Eterm 均经 `ErlSubBits.orig` 间接指向 `BinRef`。四个核心 C 结构体的 64-bit 精确字段如下：

```c
typedef struct erl_heap_bits { /* erl_bits.h:150, 2+ceil(B/8) words */
    Eterm thing_word;          /* _TAG_HEADER_HEAP_BITS (0x8) */
    Uint size;                 /* bit length <= 512 */
    Eterm data[1];
} ErlHeapBits;

typedef struct bin_ref {       /* erl_bits.h:135, 3 words */
    Eterm thing_word;          /* _TAG_HEADER_BIN_REF (0xA) */
    Binary *val;               /* off-heap Binary */
    struct erl_off_heap_header *next;
} BinRef;

typedef struct erl_sub_bits {  /* erl_bits.h:60, 5 words */
    Eterm thing_word;          /* _TAG_HEADER_SUB_BITS (0x9) */
    UWord base_flags;          /* base ptr | 2-bit flags */
    Uint start, end;           /* bit offsets (size = end - start) */
    Eterm orig;                /* BinRef; ErlHeapBits iff match ctx */
} ErlSubBits;

struct binary_internals {      /* erl_binary.h:54, header = 32 B */
    UWord flags;               /* MAGIC|DRV|WRITABLE|ACTIVE_WRITER */
    UWord apparent_size;       /* used when WRITABLE or MAGIC */
    erts_refc_t refc;          /* atomic refcount */
};
typedef struct binary {
    struct binary_internals intern;
    SWord orig_size;           /* allocated bytes */
    char orig_bytes[1];        /* 8-byte aligned */
} Binary;
```

![位串物理剖面：64 B 以内内联、以上共享堆外块](assets/02-binaries-subbin-refc-bitstrings/fig-02.svg)

这次统一伴随一项直观代价与两项架构回报：

- **堆上多占 2 词（Issue `#8141`）**：OTP 26.2.2 中 `1 + erts_debug:flat_size(<<1:(65*8)>>)` 为 7 词（1 词句柄 + 6 词 `ProcBin`），OTP 27–29.2 升至 9 词（1 词 + 5 词 `ErlSubBits` + 3 词 `BinRef`，多 16 B）。
- **统一视图与 GC 感知**：Refc Binary、Sub-binary、Match Context 与可写块全部收敛至 `ErlSubBits`，求长只需 `sb->end - sb->start`，跨函数返回匹配尾部免异构转换，也为 GC 感知切片区间留出接口。

全局 `Binary` 还经 `ErtsBinary` 联合体兼容 Port Driver（`BIN_FLAG_DRV`，经 `ERTS_ALC_T_DRV_BINARY` 分配，非 `DEBUG`/ASan 构建尾部附 7 字节 `CHICKEN_PAD` 防旧驱动越界读）与 `ErtsMagicBinary`（`BIN_FLAG_MAGIC`，带 `destructor` 回调与 `refn[3]`，支撑 NIF Resource 与 `binary:compile_pattern/1`）。`binary.c` 的 `erts_init_binary()` 在启动期静态断言 `orig_bytes` 8 字节对齐 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/binary.c)。

### 1.3 `ErlSubBits.base_flags` 低 2 bit 复用与未对齐基址补偿

`ErlSubBits` 复用 `base_flags` 低 2 bit（`erl_bits.h:84–126`）编码四态：

- **`00`（普通只读，`erl_sub_bits_is_normal`）**：`MUTABLE = 0, VOLATILE = 0`，直接用 `base_flags` 加 `start >> 3` 寻址。
- **`01`（Match Context，`ERL_SUB_BITS_FLAGS_MATCH_CONTEXT`）**：`MUTABLE = 1, VOLATILE = 0`，原地推进 `sb->start`；唯一允许 `sb->orig` 指向 `ErlHeapBits` 的形态，GC 搬移时由 `erl_sub_bits_update_moved()` 刷新基址。
- **`11`（活跃可写，`ERL_SUB_BITS_FLAGS_WRITABLE`）**：`MUTABLE = 1, VOLATILE = 1`，进程独占（`refc == 1`），支持尾部原地 `realloc`；`VOLATILE` 禁读路径缓存基址。
- **`10`（曾可写快照）**：`MUTABLE = 0, VOLATILE = 1`。`erts_bs_append_checked()` 续写前先清旧句柄 `MUTABLE` 位防旧别名再写 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.c)；观测旧变量时 `ERTS_GET_BITSTRING_REF` 沿 `br->val->orig_bytes` 取新址，底层已只读则顺手刷回 `00`。

`ERTS_GET_BITSTRING_REF` 只读不钉死，而 `ERTS_PIN_BITSTRING`（用于 `erts_bs_start_match_3()` 与暴露稳定字节指针）调 `erts_pin_writable_binary()` 钉死可写块。面对 NIF Resource 传入非 4 字节对齐基址，`erl_sub_bits_init()` 按 `adjustment = (UWord)base & 3` 向下对齐并把 `start`/`end` 前推 `adjustment * 8` 比特，因此 `ERTS_GET_BITSTRING` 返回的 `Base` 必须叠加 `Offset` 才指向载荷。

![四类位串角色在词开销、拷贝与 GC 路径各有取舍](assets/02-binaries-subbin-refc-bitstrings/fig-03.svg)

### 1.4 跨进程发送、ETS 写入与字面量边界

执行 `PidB ! Bin` 或 `ets:insert(Tab, {Key, Bin})` 时，`copy.c`（第 812–865 行）按载体分流 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/copy.c)：

1. **`ErlHeapBits`（`<= 64 B`）**：逐词深拷贝到目标堆或 ETS，零原子指令。
2. **`ErlSubBits` → `BinRef`（`> 64 B` 或大切片）**：在目标侧预留 8 词句柄，先调 `erts_pin_writable_binary()` 清可写标志（富余 `>= 8 B` 缩回 `apparent_size`），再 `erts_refc_inc(..., 2)` 原子加一，复制句柄并把新 `BinRef` 头插进目标 `off_heap->first`，按 `ERTS_BR_OVERHEAD` 累加 `orig_size / sizeof(Eterm)` 词到虚拟堆。
3. **Match Context**：若 `orig` 指向 `ErlHeapBits`，按有效位区间新造 `ErlHeapBits`，绝不传出 Match Context。
4. **模块字面量与 `persistent_term`**：常量大二进制驻留字面量区，发送时跳过拷贝与 `refc` 原子操作，模块卸载或 `persistent_term` 更新时才回收。

ETS 表项独立于进程堆并直接持有一份 `refc`：只要 ETS 留着指向 1 MiB `Binary` 的 128 B 切片，哪怕创建与解析进程全部退出，整块 1 MiB 仍永驻 `binary_alloc`。

---

## 第 2 章 · Sub-binary 切片视图、64 B 隐性复制边界与 `binary:copy/1` 源码解剖

### 2.1 `erts_build_sub_bitstring()` 的 64 B 切分边界

老教程常一刀切宣称「所有模式匹配或 `binary:part/3` 切片都会钉死母块」。查实 OTP 29.2 的 `erl_bits.c`（第 2635–2670 行），运行时在 64 字节（512 bits）处划出了清晰的隐性复制边界：

```c
/* erts/emulator/beam/erl_bits.c:2635 (OTP 29.2) */
Eterm erts_build_sub_bitstring(Eterm **hp, Eterm br_flags, const BinRef *br,
                               const byte *base, Uint offset, Uint size)
{
    if (size <= ERL_ONHEAP_BITS_LIMIT) {
        Eterm result = HEAP_BITSTRING(*hp, base, offset, size);
        *hp += heap_bits_size(size);
        return result;
    } else {
        ErlSubBits *sb = (ErlSubBits*)*hp;
        UWord flags = ((br->val)->intern.flags & BIN_FLAG_WRITABLE)
                      ? ERL_SUB_BITS_FLAG_VOLATILE : 0;
        erl_sub_bits_init(sb, flags, ((Eterm)br) | br_flags, base, offset, size);
        *hp += ERL_SUB_BITS_SIZE;
        return make_bitstring(sb);
    }
}
```

为此，编译器与 BeamAsm JIT 在已知位宽时调用 `erts_extracted_bitstring_size(size)` 精准预留堆空间，未知位宽时按 `BUILD_SUB_BITSTRING_HEAP_NEED = MAX(5, 10) = 10` 词保守预留 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_bs.cpp)。从 1 MiB（含 32 B 头共 1,048,608 B）母块切出不同长度并独立留存的真实内存放大倍数如下：

| 切片长度 | OTP 29.2 载体 | 堆上/句柄 | 钉死堆外 | 总内存放大倍数 |
|---|---|---|---|---|
| 16 B | `ErlHeapBits`（自动脱钩） | 32 B（4 词） | 0 B | 2.0x |
| 32 B | `ErlHeapBits`（自动脱钩） | 48 B（6 词） | 0 B | 1.5x |
| 64 B | `ErlHeapBits`（自动脱钩） | 80 B（10 词） | 0 B | 1.2x（精确 1.25x） |
| 65 B | `ErlSubBits`→`BinRef`（钉死） | 64 B（8 词） | 1,048,608 B | 16,133.4x |
| 128 B | `ErlSubBits`→`BinRef`（钉死） | 64 B（8 词） | 1,048,608 B | 8,192.8x |
| 256 B | `ErlSubBits`→`BinRef`（钉死） | 64 B（8 词） | 1,048,608 B | 4,096.4x |
| 1,024 B | `ErlSubBits`→`BinRef`（钉死） | 64 B（8 词） | 1,048,608 B | 1,024.1x |

从 64 B 跨到 65 B，净载荷只多 1 字节，总内存放大倍数便从 1.25 倍陡跳至 16,133.4 倍。凡经 `binary:part/2,3`、`binary:split/2,3` 与模式匹配提取的 `<= 64 B` 短键（UUID、SHA-256、短 Token）自动安全内联，而 `>= 65 B` 的长 URL、MQTT Topic、JWT 或 JSON 摘要一旦写入 ETS 或长寿状态，便会把整块母 `Binary` 锁死在 `binary_alloc` 中 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_binary.c)。

### 2.2 Sub-binary 钉死母块与 `binary:referenced_byte_size/1`

Sub-binary 钉死在监控上呈现三重误导：`byte_size(Key)` 与 `ets:info(Tab, memory)` 看起来都很小；短寿解析进程早已退出；唯有 `erlang:memory(binary)` 独占数 GiB，且若滞留点在 ETS 表，进程级工具 `recon:bin_leak/1` 查不到任何目标。

![单条 128 B 切片即可跨进程钉死整块大二进制](assets/02-binaries-subbin-refc-bitstrings/fig-04.svg)

标准库 `binary:referenced_byte_size/1`（`erl_bif_binary.c:2508–2534`）提供了直接探针 [[18]](https://www.erlang.org/doc/apps/stdlib/binary.html)：它通过 `ERTS_GET_BITSTRING_REF` 取出底层 `BinRef`，非空时直接返回 `(br->val)->orig_size`，否则返回 `BYTE_SIZE(size)`。对抽样条目计算比值：

$$
R = \frac{\text{binary:referenced\_byte\_size}(B)}{\max(1,\; \text{byte\_size}(B))}
$$

独立二进制的 $`R \approx 1`$；长期留存字段若出现 $`R \ge 4`$ 乃至上千，即可确认命中 Sub-binary 钉死。

### 2.3 `binary:copy/1,2` 与 BIF Trapping 协作让出

在留存边界调用 `binary:copy/1` 可分配独立新块切断父引用。`erl_bif_binary.c`（第 2377–2506 行）中的 `do_binary_copy()` 采用 BIF Trapping 保护抢占：

- **归约扣费**：`BITSTRING_COPY_LOOP_FACTOR = ERTS_CACHE_LINE_SIZE * 8`（64 B 缓存行下 512 bits/red，即 64 B/red）。
- **让出上限**：按 `CONTEXT_REDS = 4000` [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)，单片最多拷贝 256,000 B（250.00 KiB）；未完则 `ERTS_BIF_YIELD3(&binary_copy_trap_export, ...)` 保存位偏移让出，下次由 `binary_copy_trap()` 续拷。
- **让出次数**：128 B 仅耗 2.0 归约（0.05% 时间片，零让出）；1 MiB 为 4 次；16 MiB 为 65 次；64 MiB 为 262 次。函数同时校验尾比特为 0 与重复计数不溢出。

与之区分，`erl_bits.h:41` 的 `ERL_BITS_PER_REDUCTION = 8192`（1 KiB/red，单片 4,000 KiB）用于追加 `realloc` 内部拷贝；源码实测 4.2 GHz Intel i7 未对齐拷 4,000 KiB 约 5 ms，字节对齐仅约四分之一。

### 2.4 非字节对齐切片的隐形拷贝成本

`<<Flag:3, Body/binary>>` 切出的 `Body` 满足 `is_binary/1` 但 `sb->start & 7 != 0`。传入 `crypto`、`re`、`zlib` 或 NIF 时，`erl_bits.h:605–635` 的 `erts_get_aligned_binary_bytes_extra()` 检测到 `BIT_OFFSET(offset) != 0`，被迫从 `temp_alloc` 临时分配对齐缓冲并 `erts_copy_bits_fwd()` 移位拷贝。高频原生调用前宜在入口调一次 `binary:copy/1` 对齐复用。

---

## 第 3 章 · MSO 堆外清单、虚拟堆 `virtual_heap` 与 Refc Binary 回收时序

### 3.1 为什么私有堆「看不见」堆外大二进制

无论底层共享 `Binary` 是 1 KiB 还是 100 MiB，它在进程私有堆上永远只占 8 词（64 B）。若 GC 只盯私有堆剩余空间，一个仅转发大媒体块、很少构造本地项的长寿进程可能累积数 GiB 堆外垃圾而不触发一次 GC。ERTS 为此叠加两套机制：

1. **MSO 链表**：每个新建或迁入进程的 `BinRef` 头插进 `p->off_heap.first`（可写二进制挂入 `p->wrt_bins`），与 NIF 魔术资源 `ErtsMRefThing` 及跨节点 `ExternalThing` 共用同一链表头布局（`erts_init_gc()` 静态断言偏移一致） [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)。
2. **虚拟堆计费**：挂入 `BinRef` 时，经 `ERTS_BR_OVERHEAD`（`erl_bits.h:346`）与 `erts_wrap_refc_bitstring()`（`erl_bits.c:2706`）将底层实际分配容量折算为词数计入 `p->off_heap.overhead`：

$$
\Delta \text{overhead}_{\text{words}} = \left\lfloor \frac{\text{bin->orig\_size}}{\text{sizeof(Eterm)}} \right\rfloor
$$

计费按实际分配的 `bin->orig_size` 而非切片长度，以便让虚拟堆感知「小切片钉大块」的真实压力；可写二进制追加变长时，`update_wb_overhead()`（`erl_bits.c:1657`）按 `BinRef` 所在年代分别向 `MSO(p).overhead` 或 `p->bin_old_vheap` 增量补计。

### 3.2 `BIN_VH_MIN_SIZE` 的真实默认门槛：46,422 词

`erl_gc.h:132` 将 `(Proc)->off_heap.overhead > (Proc)->bin_vheap_sz` 列为触发 GC 的直接或条件 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.h)。尽管 `erl_vm.h:67` 定义字面常量 `VH_DEFAULT_SIZE = 32768`，但 `erl_init.c:280` 启动时执行 `BIN_VH_MIN_SIZE = erts_next_heap_size(BIN_VH_MIN_SIZE, 0)` [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)，将其向上对齐至 `erl_gc.c:265` 的 Fibonacci+1 堆尺码表（前 17 档：`12, 38, 51, 90, 142, 233, 376, 610, 987, 1598, 2586, 4185, 6772, 10958, 17731, 28690, 46422`）。

因此新建进程的 `bin_vheap_sz` 与 `bin_old_vheap_sz` 真实默认值均为 46,422 词（64-bit 下 371,376 B，约 362.67 KiB），可通过 `+hmbs` 或 `process_flag(min_bin_vheap_size, Words)` 调整 [[19]](https://www.erlang.org/doc/apps/erts/erlang.html)[[20]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)。默认门槛下触发首次 Minor GC 的累计分配次数如下：

| 单个 `Binary.orig_size` | 每次 `ERTS_BR_OVERHEAD` | 触发首次 GC 次数 | 累计堆外载荷 |
|---|---|---|---|
| 65 B | 8 词（`65 // 8`） | 5,803 次 | 368.35 KiB |
| 100 B | 12 词（`100 // 8`） | 3,869 次 | 377.83 KiB |
| 1,024 B（1 KiB） | 128 词 | 363 次 | 363.00 KiB |
| 65,536 B（64 KiB） | 8,192 词 | 6 次 | 384.00 KiB |
| 1,048,576 B（1 MiB） | 131,072 词 | 1 次（当场越界） | 1,024.00 KiB |

### 3.3 Minor GC、老年代晋升与 Fullsweep 触发链

`erl_gc.c` 中的 `sweep_off_heap(Process *p, int fullsweep)`（第 3004–3298 行）在 Cheney 复制搬移后清扫 MSO 链表：

1. **存活节点重链与分代计费**：`IS_MOVED_BOXED(ptr->thing_word)` 为真即重链到新址；年轻代计入 `bin_vheap`，刚晋升进 `OLD_HEAP` 则计入 `p->bin_old_vheap`。
2. **垃圾节点原子释放**：未搬移的年轻代 `BinRef` 立即 `erts_bin_release()` 原子减 `refc`，归零即 `erts_bin_free()` 归还 `binary_alloc` 并摘链。
3. **老年代早停（`erl_gc.c:3087–3094`）**：Minor GC（`fullsweep == 0`）遇到首个 `OLD_HEAP` 节点立即 `break`。因头插令老年代自然聚于链尾，Minor GC 绝不扫描它们。

![两代 GC 回收时序：老年代滞留推迟堆外引用释放](assets/02-binaries-subbin-refc-bitstrings/fig-05.svg)

大二进制熬过两次 Minor GC 晋升老年代后，即便下一毫秒丢弃引用，后续 Minor GC 仍视而不见，直到 `fullsweep_after`（默认 65,535 次）、老年代物理堆满，或撞破 `erl_gc.c:1494` 的 `p->bin_old_vheap >= p->bin_old_vheap_sz` 才升级 Fullsweep。

每次 GC 结束，`next_vheap_size()`（`erl_gc.c:2923–2967`）按 75% / 25% 迟滞带更新阈值：

- **存活率 `> 75%`（`vheap / 3 > vheap_sz / 4`）**：按 1.618 倍循环扩张至存活率回落 75% 内。46,422 词在 76%（35,280 词）存活时扩至 75,110 词（586.80 KiB）；常驻 1 MiB（131,072 词）跳至 196,630 词（1,536.17 KiB）。
- **存活率 25%–75%**：阈值不变；**`< 25%`**：右移减半（不低于 `p->min_vheap_size`）。

高峰期 `bin_old_vheap_sz` 推高到上百 MiB 后，回落期易使长寿进程长期保留死引用。短寿进程隔离大负载或空闲调 OTP 28+ `erlang:hibernate/0` 强制 Fullsweep 可直接收敛。此外，跨核高频转发同一热门 `Binary` 会引发 `refc` 缓存行争用，只读大配置改放 `persistent_term` 可彻底绕开原子计数。

### 3.4 可写二进制专属 `wrt_bins` 链表与三档惰性收缩

可写二进制单独挂入 `p->wrt_bins`。即便 Minor GC，`sweep_off_heap()`（`erl_gc.c:3159–3288`）也全量扫描 `wrt_bins`：已钉死（`intern.flags == 0`）的迁回常规 MSO；未钉死的按 `BIN_FLAG_ACTIVE_WRITER` 与非活跃候选数分档缩容（可省 `>= 8 B` 时 `erts_bin_realloc()`）：有活跃写者时全部非活跃块压至 0% 富余；无活跃写者时候选 `<= 1`（`ERTS_INACT_WR_PB_LEAVE_MUCH_LIMIT`）留 20%、2–10（`ERTS_INACT_WR_PB_LEAVE_LIMIT`）留 10%、`> 10` 压回 0%。

![可写二进制生命周期：独占原地追加到共享前自动钉死](assets/02-binaries-subbin-refc-bitstrings/fig-06.svg)

### 3.5 `max_heap_size` 熔断护栏与 `include_shared_binaries`

默认 `max_heap_size` 只统计私有堆与栈，拦不住 64 B 句柄背后挂着数 GiB 堆外内存的进程。OTP 在 `erl_gc.c:3738` 与 `erl_init.c:1608` 提供 `include_shared_binaries`（CLI `+hmaxib true`），把 `p->bin_old_vheap + p->off_heap.overhead` 纳入单进程熔断上限：

```c
/* erts/emulator/beam/erl_gc.c:3738 (OTP 29.2) */
static int has_reached_max_heap_size(Process *p, Uint total_heap_size)
{
    Uint used = total_heap_size;
    if (MAX_HEAP_SIZE_FLAGS_GET(p) & MAX_HEAP_SIZE_INCLUDE_OH_BINS) {
        used += p->bin_old_vheap + p->off_heap.overhead;
    }
    return (used > MAX_HEAP_SIZE_GET(p));
}
```

多进程共享同一 `Binary` 时各方都会按 `orig_size / 8` 分别计费，对不可信外部报文解析的短寿进程而言，这种保守口径正好充当拦截解压炸弹与 Sub-binary 放大攻击的硬熔断墙。

---

## 第 4 章 · 位串构造、原地追加与 BeamAsm JIT 优化（OTP 24–29.2）

### 4.1 尾部追加的摊销 $`O(N)`$ 秘密与退化条件

循环拼接 `Acc1 = <<Acc0/binary, Chunk/binary>>` 若每轮整块复制，10,000 次 1 KiB 追加（净产 9.77 MiB）会拷贝 47.69 GiB、写放大 5,000.5 倍。ERTS 在 `erl_bits.c` 的 `erts_bs_append_checked()`（第 1725–1925 行）中把独占尾部追加优化为摊销 $`O(N)`$，并用驻留在每调度器辅助寄存器区的 `ErlBitsState`（`ERL_BITS_EBS_FROM_REG` 常量偏移直取）零分配传递写游标：

1. **首次初始化**：非可写输入走 `not_writable` 分支，按 `MAX(GROW_PROC_BIN_SIZE(bytes), 256)` 分配新 `Binary`，置 `BIN_FLAG_WRITABLE | BIN_FLAG_ACTIVE_WRITER` 并挂入 `p->wrt_bins`。
2. **命中可写快路径**：校验 `erl_sub_bits_is_writable(sb)` 与 `BIN_FLAG_WRITABLE` 后，先调 `erl_sub_bits_clear_writable(sb)` 废止旧句柄的写权限，容量足够则直接尾写并造 5 词新 `ErlSubBits`，不足则按两段曲线 `erts_bin_realloc()` 并按 `position / ERL_BITS_PER_REDUCTION` 扣费：

```c
/* <= 16 MiB 翻倍，> 16 MiB 增 20% (erl_bits.c:72) */
#define GROW_PROC_BIN_SIZE(size) \
    (((size) > (1ull << 24)) ? 1.2*(size) : 2*(size))
```

实测算例复算显示：10,000 × 1 KiB（9.77 MiB）仅触发 13 次 `realloc`、重拷贝 15.97 MiB、总写放大 2.64 倍，较朴素 $`O(N^2)`$ 缩减拷贝量 1,897.3 倍；65,536 × 1 KiB（64 MiB）仅 18 次 `realloc`、终态容量 66.36 MiB（富余 3.7%）、写放大 4.18 倍。

但三类写法会令优化静默退化：头插 `<<Chunk/binary, Acc/binary>>`；循环内留旧 `Acc` 别名或发给其他进程；以及仅用于 Socket/文件 I/O 却强行平铺（保持 `iolist` 交 `writev` 可零 `realloc`）。

![二进制构造、切片留存与大负载解析的工程选型决策树](assets/02-binaries-subbin-refc-bitstrings/fig-07.svg)

### 4.2 OTP 26–29.2 编译器别名分析与 `private_append`

通用 `append` 每轮仍需查可写性并新造 5 词 `ErlSubBits`。OTP 26 引入全模块别名分析（`beam_ssa_alias.erl`）与破坏性更新遍（`beam_ssa_destructive_update.erl`） [[16]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_destructive_update.erl)[[22]](https://www.erlang.org/blog/otp-26-highlights/)：只要静态证明累加器来自 `bs_writable_binary`、未逃逸且旧值不再读取，即改写为 `private_append`，运行期经 `erts_bs_private_append_checked()`（`erl_bits.c:1928–2018`）直接原地更新 `sb->end = new_position`。若 Call Tracing 拷贝参数导致 `BIN_FLAG_WRITABLE` 消失，函数自动新分配 `Binary` 与 `BinRef` 并 `sys_memcpy` 降级，守住不可变语义。

### 4.3 Match Context 跨函数复用与 `+bin_opt_info`

读路径零分配依赖 `lib/compiler/src/beam_ssa_bsm.erl` [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_bsm.erl)。对尾递归解析：

```erlang
sum_u32(<<X:32/little, Rest/binary>>, Acc) ->
    sum_u32(Rest, Acc + X);
sum_u32(<<>>, Acc) ->
    Acc.
```

`beam_ssa_bsm.erl` 跑 6 道全模块子遍（`combine_matches` → `accept_context_args` → `combine_matches` → `allow_context_passthrough` → `skip_outgoing_tail_extraction` → `annotate_context_parameters`），跨递归复用同一 Match Context（`base_flags = 01`）原地递增 `sb->start`，消除扫 1 MiB 原先产生的 262,144 组短命垃圾。原变量逃逸、元组包装 `{ok, Rest}`、兜底子句前置或跨模块调用都会打断复用；`erlc +bin_opt_info` 可逐行核验。

### 4.4 BeamAsm JIT 位语法加速：从 OTP 26 固定段到 OTP 29 小端逆序累加

OTP 26 在 BeamAsm 中把连续固定大端段合入 64-bit 寄存器，令 `base64` 提速 3–4 倍。OTP 29 合入 PR `#10126`（2025 年 11 月），在 `jit/beam_jit_bs.cpp` 补齐小端多段优化 [[24]](https://github.com/erlang/otp/pull/10126)：

1. **构造路径小端逆序累加（`beam_jit_bsc_combine_segments`，`beam_jit_bs.cpp:106–253`）**：同端固定整数段合计 `<= 64 bits` 时，大端按序移位合入寄存器；小端在除末段外前序累计位宽为 8 倍数（`combinedSize % 8 == 0`）时，用 `std::make_reverse_iterator(end)` 逆序折叠再单条 64-bit 写落内存：

```text
原始小端构造：<<A:16/little, B:32/little, C:16/little>>
  ↓ beam_jit_bsc_combine_segments (OTP 29 PR #10126)
  Acc0 = C                        % 高地址段先入累加器 (ACCUMULATE_FIRST)
  Acc1 = (Acc0 bsl 32) bor B      % 中间段移位拼接   (ACCUMULATE)
  Acc  = (Acc1 bsl 16) bor A      % 低地址段压入低位 (ACCUMULATE)
  <<Acc:64/little>>               % 单条 64-bit STORE 一次写内存
```

2. **匹配窗口融合与硬件指令（`beam_jit_opt_bsm_segments` + `instr_bs.cpp`）**：匹配侧聚合单条 `TEST_HEAP`，将相邻合计 `<= 64 bits` 的 `GET_INTEGER`/`GET_BITSTRING`/`EQ`/`SKIP` 融合成单次 `READ` + 寄存器 `EXTRACT`/`DROP`。落到 `jit/x86/instr_bs.cpp`（第 2855–2960 行）与 `jit/arm/instr_bs.cpp` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_bs.cpp)[[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/instr_bs.cpp)：x86-64 对齐小端 16/32-bit 直接发射 `movzx`/`mov`/`movsxd` 零字节序翻转；大端优先 `movbe` 否则 `mov + xchg/bswap`；未对齐单次宽加载 + `shl/shr` 提取并打上 Small Integer 标签；C 回退侧以 `((val) ^ sign_bit) - sign_bit` 无分支符号扩展。

![OTP 29 小端 JIT：寄存器逆序累加与匹配融合](assets/02-binaries-subbin-refc-bitstrings/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：堆外滞留、驱动层盲区与虚拟堆计费回退

### 5.1 【公开事故】Heroku Logplex（2013）：长寿缓冲进程滞留十万级陈旧 Refc Binary 与 `recon` 的诞生

- **组织与系统**：Heroku 分布式日志路由平台 Logplex（Erlang 实现，承接全平台应用日志流聚合与排空）。
- **现象与实测数据**：2013 年 11 月，Fred Hebert 在 Heroku 工程博客披露 Logplex 生产节点持续涨内存并崩溃的排障过程 [[25]](https://www.heroku.com/blog/logplex-down-the-rabbit-hole/)。崩溃转储里既无邮箱积压进程，也无私有堆异常膨胀进程；但间隔 20 分钟两次执行 `erlang:memory()` 显示，`binary` 一项从 2.79 GB（`2.7855 GiB`）单边升至 3.21 GB，占去绝大部分增量。
- **机制根因**：对全节点进程执行「采集 `process_info(Pid, binary)` 计数 → 强制 `garbage_collect(Pid)` → 再采求差」后，部分进程单次 GC 即甩出超过 100,000 条陈旧 Refc Binary 引用，大批进程滞留 10,000 条以上（样本中靠前 PID 单次释放 15,908 至 18,184 条）。这些 PID 全是长寿的 buffer 与 drain 进程：高频转发超过 64 B 的日志帧但本地堆分配极少，导致引用晋升老年代后长期不触发 Fullsweep。随后还暴露出第二层问题：OS 视角分配的内存近乎 VM 内部报告的两倍，长寿二进制把 `binary_alloc` 载体钉成稀疏空壳而无法归还 OS [[30]](https://www.erlang-in-anger.com/)。
- **处置与遗产**：这次排障直接催生开源诊断库 `recon`（含 `recon:bin_leak/1` 与 `recon_alloc:fragmentation/1`），并通过空闲 `hibernate`、短寿工作进程隔离大负载与缩短缓冲滞留期形成《Erlang in Anger》经典治理范式。

### 5.2 【公开事故】Apache CouchDB / Erlang/OTP（2022–2023，`#5876` & `#7834` / PR `#7915`）：分布网大消息分片泄漏与 `recon:bin_leak/1` 盲区

- **组织与系统**：Apache CouchDB 分布式数据库生产集群（核心维护者 Nick Vatamaniuc 向 `erlang/otp` 提交的两起连环 Issue `#5876` 与 `#7834`）。
- **现象与盲区**：
  - **2022 年 4 月（`#5876`）**：从 OTP 20 升级至 OTP 23 后，多台节点 `binary` 内存随流量波峰及内部 `rexi.buffered`（`erlang:send(..., [noconnect, nosuspend])` 缓冲）同步攀升 [[26]](https://github.com/erlang/otp/issues/5876)。运行 `recon:bin_leak(5)` 强扫全节点 GC 后 `binary` 内存毫无下降，`recon:proc_count(binary_memory, 10)` 也无差异。直到 `gdb` 抓 core 意外令节点超时断连，泄漏的 `binary` 内存瞬间清零；`instrument:allocations()` 暴露 `tcp_inet` 驱动 `drv_binary` 桶堆积了 15,830 块。
  - **2023 年 11 月（`#7834` / PR `#7915`）**：在 OTP 24 与 OTP 25 集群跨节点传输文件 I/O 数据遇进程提前退出时，`tcp_inet` 驱动层再爆二进制泄漏，`instrument:allocations()` 单桶堆积 794,203 块，且断开分布网连接亦无法释放 [[27]](https://github.com/erlang/otp/issues/7834)。
- **机制根因**：两起故障均触发自 OTP 22 引入的分布网 64 KiB 大消息分片协议。`#5876`（影响 OTP 22–24）系发送进程在分片中途收到退出信号被中止，接收连接无限保留残缺分片的 `drv_binary` 直至断连（于 OTP 23.3.4.14 等版本修复）；`#7834` 系超 64 KiB 分片消息发往已撤销的进程 Alias（或超 64 KiB 退出原因 `'DOWN'` 指向 creation 不匹配节点）时接收端漏释放引用（OTP 26 下甚至可致崩溃），由 Rickard Green 经 PR `#7915`（`OTP-18885`）修复于 OTP 24.3.4.15、25.3.2.8 与 26.2。
- **教训**：ETS、`tcp_inet` 驱动、NIF Resource 与分布网重组表都可脱离进程 MSO 直接持有 `refc`。一旦 `binary` 只涨不降而 `recon:bin_leak/1` 毫无斩获，应立即切入 `instrument:allocations()` 下钻模块与分配器分桶 [[21]](https://www.erlang.org/doc/apps/runtime_tools/instrument.html)。

### 5.3 【公开事故】RabbitMQ / Erlang/OTP（2024，`#8229` & `#8141`）：OTP 27 位串重构引发 100 B 消息吞吐从 90k 降至 55k msgs/s

- **组织与系统**：RabbitMQ 工程团队（Michał Kuratczyk、Loïc Hoguin）与 Erlang/OTP 核心团队（John Högberg）在 OTP 27.0-rc1 预发布压测中的联合定位（`#8229` 与 `#8141`）。
- **现象与实测数据**：2024 年 3 月，RabbitMQ 在 OTP 27.0-rc1 基准套件中测得约 40% 吞吐回退，Git 二分精准指向 PR `#7828` 单个 commit（`49024e83a2` vs `24ef4cbaed`） [[28]](https://github.com/erlang/otp/issues/8229)。在纯内存端到端转发用例（`perf-test -x 2 -y 2 -qa x-queue-version=2 -c 1000 -u q -ad false -f persistent -s 100`，100 B 消息）中，吞吐从约 90k msgs/s 降至约 55k msgs/s（降幅 38.9%），`msacc` 测得 fullsweep GC 占比从不足 1% 升至近 8%。
- **机制根因**：John Högberg 排除了 `#8141` 的 2 词句柄增量（7 词 → 9 词）为主因 [[29]](https://github.com/erlang/otp/issues/8141)，挖出两层根因：一是 `term_to_iovec` + `iolist_to_iovec` + `pwrite_nif` 落盘路径中 `<= 64 B` 堆外块合并失效，放大垃圾与 Dirty I/O 切换；二是更深层的虚拟堆计费反转——PR `#7828` 之前，`inet_drv` 产出大缓冲切出的 100 B 小消息在虚拟堆（`vheap`）上被严重低估，阴差阳错延缓了 GC；修复漏计后 100 B 流迅速顶穿默认 `bin_vheap_sz`（46,422 词），在高存活率时高频触发 Fullsweep 拉垮吞吐。
- **处置与启示**：验证中调高 `min_bin_vheap_size` 即可恢复吞吐；随后 OTP 修复 `iovec` 并收敛 `inet_drv` 大缓冲引用，RabbitMQ 同步适配并于 2024 年底正式支持 OTP 27。在高频流转 65 B–512 B Refc Binary 的中间件中，`+hmbs` / `min_bin_vheap_size` 与 `min_heap_size` 同属一等调优旋钮。

### 5.4 【示意】1 MiB 日志帧提取 128 B 键驻留 ETS：8,192 倍放大与 `binary:copy/1` 收益算例

以下为按机制构造的示意场景，数字为算例（全部数值可由 `calc/02.py` 精确复算）。

假设某日志网关每秒接收 1 MiB（1,048,576 B）JSON 聚合帧，短寿解析进程切出 128 B 路由键写入保留最近 10,000 条记录的 ETS 去重表：

- **方案 A（直接留存 128 B Sub-binary）**：128 B 越过 64 B 边界，`erts_build_sub_bitstring()` 构造 `ErlSubBits` 指向 1 MiB 母块 `BinRef`；`ets:insert` 经 `copy.c` 递增母块 `refc` [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/copy.c)。解析进程退出后 10,000 块 1 MiB 母块全部保持 `refc = 1`。净载荷仅 1.22 MiB（1,280,000 B），实际每条占 `1,048,576 + 32 + 64 = 1,048,672 B`，10,000 条总占 10,000.92 MiB（9.77 GiB），放大 8,192.75 倍（原始载荷比 8,192.0 倍），且 `recon:bin_leak/1` 对 ETS 失效。
- **方案 B（入表前调 `binary:copy(Key)`）**：独立分配 128 B 新 Refc Binary（32 B 头 + 128 B 载荷 + 64 B 句柄 = 224 B/条），1 MiB 母块随解析进程退出归零释放 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_binary.c)。总内存压至 2.14 MiB，节省 99.98%；按 512 bits/red 计，单次仅耗 2.0 归约（时间片的 0.05%）。
- **方案 C（将键压缩或哈希至 `<= 64 B`）**：自动内联为 10 词（80 B）`ErlHeapBits`，无需人工 `binary:copy/1`，10,000 条仅占 0.76 MiB 且 `binary_alloc` 严格为 0 B。

| 方案 | 单条占用 | 10,000 条总内存 | 堆外 `binary_alloc` | 相对净载荷放大 | 相对方案 A 节省 | 单条拷贝代价 |
|---|---|---|---|---|---|---|
| A：128 B 直接留存 Sub-binary | 1,048,672 B | 10,000.92 MiB（9.77 GiB） | 9.77 GiB | 8,192.75x | 基线（0%） | 0 red |
| B：128 B 调 `binary:copy/1` | 224 B | 2.14 MiB | 1.53 MiB | 1.75x | 99.98% | 2.0 reds（0.05% 时间片） |
| C：键缩短至 64 B 自动内联 | 80 B（10 词） | 0.76 MiB | 0 B | 0.62x（自身 1.25x） | 99.99% | 隐式 64 B 内联拷贝 |

![四类线上二进制异常的症状、工具盲区与处置路径对照](assets/02-binaries-subbin-refc-bitstrings/fig-09.svg)

---

## 第 6 章 · Runbook：Binary 堆外内存治理与生产排雷 12 项核查清单

本清单适用于 OTP 27–29.2 生产节点基线审计与线上 `binary` 内存应急排查。

- [ ] **查全局 `binary` 占比与斜率**：间隔 5–10 分钟跑 `erlang:memory()` 采 `total`/`binary`/`processes`/`ets`。阈值：`binary / total > 40%` 且平稳流量期单调攀升即异常，先分流进程滞留、ETS 钉死与驱动泄漏。
- [ ] **用 `recon:bin_leak/1` 筛查长寿进程滞留**：单台灰度节点执行 `recon:bin_leak(10)`（触发全节点 GC，高负载节点先单机试跑）。阈值：单进程一次 GC 甩出 `> 1,000` 条引用即命中老年代滞留，用 `process_info(Pid, [registered_name, current_function, initial_call])` 定位后改短寿隔离或 `erlang:hibernate/0`。
- [ ] **核查单进程去重堆外字节和**：跑 `recon:proc_count(binary_memory, 10)` 或按 `process_info(Pid, binary)` 去重 `BinId` 求和。阈值：非缓存进程稳态持 `> 50 MiB` 或 `> 5,000` 条引用即核查 `State` 是否留存原报文。
- [ ] **`recon:bin_leak/1` 失明时切 `instrument:allocations()`**：核查 `tcp_inet`/`ssl`/`zlib` 的 `drv_binary`/`binary` 对数桶。阈值：驱动单桶持续增长且 `> 10,000` 块而进程侧平稳时，核验已含 PR `#7915`（OTP 24.3.4.15/25.3.2.8/26.2+）并排跨节点 `nosuspend` 大消息分片。
- [ ] **抽样 ETS 与常驻状态查 Sub-binary 钉死**：计算 `Ratio = binary:referenced_byte_size(B) / max(1, byte_size(B))`。阈值：长期留存字段满足 `byte_size(B) > 64` 且 `Ratio >= 4` 时，写入前调 `binary:copy/1` 或压缩键长至 `<= 64 B`。
- [ ] **核查 `binary_alloc` 载体利用率**：跑 `recon_alloc:memory(usage, current)` 与 `recon_alloc:fragmentation(current)`。阈值：OS RSS 远超 `erlang:memory(total)` 且载体利用率 `< 50%` 时，按分配器策略调 `+MBas`（`aobf`/`ageffcbf`）与 `+MBsbct`。
- [ ] **为热路径解析模块开 `+bin_opt_info` CI 门禁**：跑 `erlc +bin_opt_info`。阈值：核心循环存在预期外 `NOT OPTIMIZED` 即阻断合入，消除参数逃逸、元组透传与前置兜底子句。
- [ ] **审计拼接循环消除 $`O(N^2)`$ 退化**：检索头插 `<<..., Acc/binary>>` 与保留旧 `Acc` 别名。处置：I/O 写出保持 `iolist` 交内核 `writev`；确需连续 Binary 则保持单变量独占尾部追加命中 `private_append`。
- [ ] **升级 OTP 27+ 前后用 `msacc` 排小包虚拟堆抖动**：跑 `msacc:start(5000), msacc:print()` 与 `process_info(Pid, garbage_collection)`。阈值：高频转发 65 B–512 B 消息若 `gc > 5%` 且吞吐回退，逐档上调 `+hmbs`（如 46,422 → 75,113 → 121,536 / 318,187 词）复测。
- [ ] **为不可信输入解析进程开 `include_shared_binaries` 熔断**：在外部上传、JSON/压缩解析短寿进程配 `max_heap_size` 含 `include_shared_binaries => true`（或 `+hmaxib true`）。阈值：按单请求可接受堆外载荷（如 64 MiB = 8,388,608 词）设限。
- [ ] **核查送入 `crypto`/`re`/`zlib` 与 NIF 的切片字节对齐性**：确认起始位偏移为 8 的倍数，避开 `erts_get_aligned_binary_bytes_extra()` 的 `temp_alloc` 移位拷贝；高频非对齐切片入口处调一次 `binary:copy/1` 后复用。
- [ ] **按 OTP 29 小端 JIT 规则组织协议编解码**：将相邻固定宽小端整数字段（除末段外为 8-bit 倍数且组内 `<= 64 bits`）写在同个位语法表达式内，充分命中 PR `#10126` 单寄存器逆序累加与窗口融合。

---

## 延伸阅读

- **本书相邻篇目**：[ERL-01](./01-eterm-tagging-box-atoms.md)（Boxed Header 与 64-bit Eterm 词模型）、[ERL-03](./03-tuples-lists-maps-records.md)（复合结构词开销与复制成本）、[ERL-04](./04-process-pcb-heap-stack-mailbox.md)（`hibernate/0` 瘦身与老年代清理）、[ERL-08](./08-beamasm-jit-x86-arm64.md)（BeamAsm JIT 寄存器分配与融合）、[ERL-12](./12-per-process-gc-generational-mso.md)（Cheney 复制 GC 与 MSO 全貌）、[ERL-13](./13-erts-alloc-carriers-fragmentation.md)（`binary_alloc` 载体碎片治理）、[ERL-14](./14-ets-concurrency-tables-decentralized.md)（ETS 独立存储与 Refc Binary 所有权）。
- **兄弟书横向对照**：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（`[]byte` 切片钉死与三色 GC）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（`Bytes`/`Arc<[u8]>` 零拷贝切片）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（`bytes`/`memoryview` 缓冲协议）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言堆外内存与分配器碎片治理）。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_bits.h` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_binary.h` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_binary.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_binary.h)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_term.h` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_bits.c` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.c)

[5] Erlang/OTP Team. `erts/emulator/beam/erl_bif_binary.c` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_binary.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_binary.c)

[6] Erlang/OTP Team. `erts/emulator/beam/binary.c` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/binary.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/binary.c)

[7] Erlang/OTP Team. `erts/emulator/beam/copy.c` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/copy.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/copy.c)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_gc.h` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.h)

[9] Erlang/OTP Team. `erts/emulator/beam/erl_gc.c` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)

[10] Erlang/OTP Team. `erts/emulator/beam/erl_vm.h` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)

[11] Erlang/OTP Team. `erts/emulator/beam/erl_init.c` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)

[12] Erlang/OTP Team. `erts/emulator/beam/jit/beam_jit_bs.cpp` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_bs.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_bs.cpp)

[13] Erlang/OTP Team. `erts/emulator/beam/jit/x86/instr_bs.cpp` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_bs.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_bs.cpp)

[14] Erlang/OTP Team. `erts/emulator/beam/jit/arm/instr_bs.cpp` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/instr_bs.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/instr_bs.cpp)

[15] Erlang/OTP Team. `lib/compiler/src/beam_ssa_bsm.erl` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_bsm.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_bsm.erl)

[16] Erlang/OTP Team. `lib/compiler/src/beam_ssa_destructive_update.erl` — Erlang/OTP 29.2 Source Tree (2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_destructive_update.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_destructive_update.erl)

[17] Erlang/OTP Documentation. Constructing and Matching Binaries — Efficiency Guide v29.2 (2026) [https://www.erlang.org/doc/system/binaryhandling.html](https://www.erlang.org/doc/system/binaryhandling.html)

[18] Erlang/OTP Documentation. `binary` Module Reference — OTP 29.2 (stdlib 8.1.3) (2026) [https://www.erlang.org/doc/apps/stdlib/binary.html](https://www.erlang.org/doc/apps/stdlib/binary.html)

[19] Erlang/OTP Documentation. `erlang` BIF Reference — OTP 29.2 (erts 17.1.3) (2026) [https://www.erlang.org/doc/apps/erts/erlang.html](https://www.erlang.org/doc/apps/erts/erlang.html)

[20] Erlang/OTP Documentation. `erl` Command-Line Reference — OTP 29.2 (erts 17.1.3) (2026) [https://www.erlang.org/doc/apps/erts/erl_cmd.html](https://www.erlang.org/doc/apps/erts/erl_cmd.html)

[21] Erlang/OTP Documentation. `instrument` Module Reference — OTP 29.2 (runtime_tools) (2026) [https://www.erlang.org/doc/apps/runtime_tools/instrument.html](https://www.erlang.org/doc/apps/runtime_tools/instrument.html)

[22] Björn Gustavsson (Erlang/OTP Team). Erlang/OTP 26 Highlights (2023) [https://www.erlang.org/blog/otp-26-highlights/](https://www.erlang.org/blog/otp-26-highlights/)

[23] John Högberg (Erlang/OTP). Pull Request #7828: `erts: Refactor bitstring (binary) handling` (2023) [https://github.com/erlang/otp/pull/7828](https://github.com/erlang/otp/pull/7828)

[24] Björn Gustavsson (Erlang/OTP). Pull Request #10126: `Optimize binary syntax for little-endian segments` (2025) [https://github.com/erlang/otp/pull/10126](https://github.com/erlang/otp/pull/10126)

[25] Fred Hebert (Heroku). Troubleshooting Down the Logplex Rabbit Hole (2013) [https://www.heroku.com/blog/logplex-down-the-rabbit-hole/](https://www.heroku.com/blog/logplex-down-the-rabbit-hole/)

[26] Nick Vatamaniuc (Apache CouchDB). Erlang/OTP Issue #5876: `Binary memory leak in drv_binary associated with the dist port` (2022) [https://github.com/erlang/otp/issues/5876](https://github.com/erlang/otp/issues/5876)

[27] Nick Vatamaniuc (Apache CouchDB). Erlang/OTP Issue #7834: `Dist binary memory leak in tcp_inet in Erlang OTP 24 and 25` (2023) [https://github.com/erlang/otp/issues/7834](https://github.com/erlang/otp/issues/7834)

[28] Michał Kuratczyk (RabbitMQ). Erlang/OTP Issue #8229: `Performance drop on OTP 27.0-rc1 (caused by bitstring refactor)` (2024) [https://github.com/erlang/otp/issues/8229](https://github.com/erlang/otp/issues/8229)

[29] Michael Truog (`okeuday`). Erlang/OTP Issue #8141: `27.0-rc1 refc binaries consume 2 extra words` (2024) [https://github.com/erlang/otp/issues/8141](https://github.com/erlang/otp/issues/8141)

[30] Fred Hebert. Stuff Goes Bad: Erlang in Anger (2016) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

---

上一篇：[ERL-01｜值、进程与邮箱｜Eterm 位标记、立即数、Boxed 堆对象与全局 Atom 表](./01-eterm-tagging-box-atoms.md) · [目录](./README.md) · 下一篇：[ERL-03｜值、进程与邮箱｜Tuple、List、Map（Flatmap/HAMT）与 OTP 29 Native Records](./03-tuples-lists-maps-records.md)
