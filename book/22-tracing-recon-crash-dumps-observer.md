# ERL-22｜分布式集群与生产诊断｜无侵入生产追踪（Trace Sessions）、msacc、Crash Dump 与在线诊断

> **一句话**：BEAM 以每函数 8/12 字节 BeamAsm 入口跳板、双代无阻塞 `GenericBp` 与 OTP 27–29 强弱引用多会话 `ErtsTraceSession` 实现零重启在线插桩，配以每线程 `msacc` 微状态统计、OTP 29 `LayeredWriter` 混合加密转储与 `recon_trace` 令牌桶限流，将「线上观测」纳入与调度器同级的资源边界控制。
>
> 🎯 **这篇文档解决什么问题**：从 OTP 29.2 源码行级拆解 BeamAsm 断点跳板与 W^X 双映射热改写、四轮 Thread Progress 无阻塞装卸、Match Spec 受限虚拟机与 Return Trace 栈帧增长、`ErtsTraceSession` 多会话隔离与 `trace:system/3`、`msacc` 7 态与 15 态零锁统计、`erl_crash.dump` 分层写入与 RSA/ML-KEM 混合加密，以及 `recon`/`etop`/`sys:get_status`/`observer_cli` 排障边界，解决「追踪反杀生产节点」「`top` 高企找不到 CPU 去向」「大节点崩溃写盘超时或明文泄露」三类线上诊断难题。
>
> 使用方式：可顺读建立从函数入口机器码到事后加密转储的完整观测模型，也可直接按末节 Runbook 清单执行生产排障与参数基线核查。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（8/12 B 入口跳板与四轮无阻塞切换）**：BeamAsm 在每函数入口预留 `BEAM_ASM_FUNC_PROLOGUE_SIZE` 跳板（x86-64 为 8 B，ARM64 为 12 B），50,000 函数仅占 390.6 / 585.9 KiB；启停经 W^X 可写镜像改写单字节，借双代 `GenericBp` 与四轮 Thread Progress 热装卸，OTP 29 PR `#10207` 同步消除了 `call_time`/`call_memory` 采样停顿。
- **结论 2（OTP 27–29 多会话隔离与强句柄自动回收）**：旧版 `erlang:trace/3` 共用全局 `erts_trace_session_0` 易致工具互踩；OTP 27 `ErtsTraceSession` 以挂有 `tracer_session_destructor` 的 Magic Binary 做强句柄，GC 回收后经 Aux 作业沿 `ALIVE -> CLEARING -> DEAD` 自清断点，OTP 28 `trace:system/3` 将系统事件监控并入多会话。
- **结论 3（无限制 `dbg` 秒级打爆邮箱，限流是硬前提）**：热点 200k calls/s + `return_trace`（2 KiB/条）在默认 TTY（5k msg/s）下以 771.48 MiB/s 净堆积，5.31 s 即耗尽 4 GiB 余量；全进程开 `send`/`receive` 更会引发自放大风暴。`recon_trace` 设 `{10, 100}`（100 msg/s，1 KiB/条下 100.0 KiB/s）可将净堆积速率比仅 `call` 裸 `dbg`（195k msg/s）压低 1,950 倍、比 `call + return_trace`（395k msg/s）压低 3,950 倍并随 Shell 断连自动清场。
- **结论 4（`msacc` 七态零锁拆解真实 CPU 归属）**：`erl_msacc.c` 为托管线程在 TSD 无锁累加计数，200k 次/秒切换按 15 ns 仅耗 0.300% CPU；在同为 OS `top` 80.0% 忙碌（`realtime` 墙钟口径）的 16 核节点上，直接区分健康计算（`emulator` 占墙钟 68.0% / 活跃比 85.0%）、忙等虚高（`busy_wait` 52.0%）、GC 颠簸（54.0%）与 ETS/Aux 争用（48.0%）。
- **结论 5（Crash Dump 时空双界与 OTP 29 混合加密）**：16 GiB 节点全量转储膨胀至 34.41 GiB（50 MiB/s 写 704.6 s），线上须配 `ERL_CRASH_DUMP_SECONDS` 与 `ERL_CRASH_DUMP_BYTES`。OTP 29（PR `#10993`）支持 `--enable-encrypted-crash-dumps` 与 `ERL_CRASH_DUMP_PUBLIC_KEY`，启动期以 RSA（≥2048 bit）或 ML-KEM 预封装 AES-256-CBC 密钥并擦除明文，崩溃以 `ENC0` 头部加 128 B 流式密文落盘。

作为全书收官篇，本篇从结构解剖 BeamAsm 8/12 B 跳板、`GenericBp` 双代链、`ErtsTraceSession` Magic Binary、`ErtsMsAcc` 每线程数组与 OTP 29 `ENC0`/`LayeredWriter`；从时序追踪四轮切版、强句柄 GC 异步拆迁与 `sys_thr_suspend()` 崩溃冻结；从成本量化 Return Trace 压栈、高频 `dbg` 邮箱 OOM 与转储写盘耗时；从演进串联 R15 停机装断点到 OTP 29 非阻塞剖析与加密转储的四代跨越。

![生产观测四代演进：全局单追踪到多会话与加密转储](assets/22-tracing-recon-crash-dumps-observer/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 不重启如何零开销拦截任意函数调用？ | BeamAsm 8/12 B 跳板、W^X 双映射、双代 `GenericBp`、Match Spec VM | `trace:function/4`、`dbg:fun2ms/1` |
| 第 2 章 | 多工具并跑为何互踩？忘停追踪如何自愈？ | `ErtsTraceSession` 强弱句柄、Magic Binary 析构、`trace:system/3` | `trace:session_create/3`、`trace:session_info/1` |
| 第 3 章 | `top` 跑满 80% 却找不到业务热点怎么查？ | `ErtsMsAcc` TSD 无锁计数、7 态 vs 15 态、`runtime`/`realtime` 口径 | `msacc:start/1`、`msacc:print/2` |
| 第 4 章 | 转储如何防拖慢重启与泄密？诊断红线在哪？ | `LayeredWriter`、`BYTES`/`SECONDS`、`ENC0` 混合加密、`recon_trace` | `crashdump:pem_decrypt/2`、`crashdump_viewer` |
| 第 5 章 | 观测工具自身为何反向击穿生产节点？ | RabbitMQ `tprof` `#8835`、双会话 UAF `#11623`、`dbg` 风暴 `#6265` + 算例 | `erlang:system_info/1`、`recon:proc_count/2` |
| 第 6 章 | 发版与故障排查按哪些量化阈值设防？ | 12 项可验收诊断与转储基线清单 | `trace` / `msacc` / `recon` / `observer_cli` |

---

## 第 1 章 · BeamAsm 零开销断点槽位、Match Spec 微型字节码与无阻塞双代切换

### 1.1 函数入口跳板与 W^X 双映射单字节热改写

多数语言的生产级方法插桩要么依赖重启挂载 Agent 改写字节码，要么借内核 uprobes 陷入中断引入微秒级损耗。BEAM 把动态追踪做成运行时一等能力：经典解释器直接把函数首指令覆写为 `op_i_generic_breakpoint`；进入 OTP 24 BeamAsm 原生 JIT 后，函数体变为变长 x86-64 或定长 ARM64 机器码，无法在并发执行中任意覆写多字节指令边界。

OTP 29.2 在 `erts/emulator/beam/jit/beam_asm.h` 于每个已编译函数入口预埋定长跳板（Prologue）——x86-64 占 `BEAM_ASM_FUNC_PROLOGUE_SIZE = 8` 字节，AArch64 占 12 字节 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_asm.h)：

```text
x86-64 函数入口跳板（8 字节，jit/beam_asm.h:149-225）
  0x00: 0xEB 0x06       short jmp +6   ; 默认越过调用槽直达 0x08 正文
  0x02: 0x90            nop            ; 对齐占位
  0x03: 0xE8 <rel32>    call i_breakpoint_trampoline_shared
  0x08: <函数体首条指令>

激活断点（erts_asm_bp_enable）：单字节覆写 rw_code[1] = 0x01 -> jmp +1 落入 0x03 call
ARM64（12 字节）：单字覆写 rw_code[0] 由 0x14000002 (B +8) 改为 0x14000001 (B +4) 落入 BL
```

50,000 个已加载函数的入口跳板合计仅占 390.6 KiB（x86-64）或 585.9 KiB（ARM64）。未开启追踪时，CPU 分支预测器几乎零损耗跳过 `short jmp +6`，不碰任何断点元数据。一旦激活，控制流进入全模块共享的 `emit_i_breakpoint_trampoline_shared()`（`jit/x86/beam_asm_module.cpp:157–206`） [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm_module.cpp)：

```cpp
/* erts/emulator/beam/jit/x86/beam_asm_module.cpp:157-206 (OTP 29.2 节选) */
void BeamGlobalAssembler::emit_i_breakpoint_trampoline_shared() {
    constexpr ssize_t flag_offset =
            sizeof(ErtsCodeInfo) + BEAM_ASM_FUNC_PROLOGUE_SIZE -
            offsetof(ErtsCodeInfo, u.metadata.breakpoint_flag);
    a.mov(RET, x86::qword_ptr(x86::rsp));
    a.movzx(RETd, x86::byte_ptr(RET, -flag_offset));
    a.cmp(RETd, imm(ERTS_ASM_BP_FLAG_BP_NIF_CALL_NIF_EARLY));
    a.short_().je(bp_and_nif);
    a.cmp(RETd, imm(ERTS_ASM_BP_FLAG_CALL_NIF_EARLY));
    a.short_().je(nif_only);
    a.cmp(RETd, imm(ERTS_ASM_BP_FLAG_BP));
    a.short_().je(bp_only);
    a.ret();
}
```

共享片段从栈顶取返回地址（即 `0x08`），减去编译期常量 `flag_offset` 读取 `ErtsCodeInfo.u.metadata.breakpoint_flag` 四态枚举：`NONE`（`0`）直接 `ret`；`CALL_NIF_EARLY`（`1`）跳入 NIF 入口；`BP`（`2`）调 `generic_bp_local` 进入 `erts_generic_breakpoint()` 后 `ret` 回函数体；`BP_NIF_CALL_NIF_EARLY`（`3`）先调断点再顺序跌落 NIF 入口，使原生 C/Rust NIF 同样支持无侵入追踪。

为兼容 W^X（Write XOR Execute）页保护，BeamAsm 将同一物理代码页双映射为可执行视图与可写视图：改写断点前调用 `erts_unseal_module(&modp->curr)`，借 `erts_writable_code_ptr()` 拿到可写指针修改标志与跳板，随后 `erts_seal_module()` 重新封锁 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)。对于仅拦截远程调用的 `global` 追踪，BeamAsm 不再在 Export 数据区执行蹦床，而是把 Export 指针装入 `RET` 寄存器跳入共享导出分发片段。OTP 28–29 在 `beam_asm_module.cpp` 另增 `emit_i_line_breakpoint_trampoline()` 支撑行级调试，仅在行断点插桩模式加载时生效。

![BeamAsm 断点跳板：单字节热改写零拷贝启停](assets/22-tracing-recon-crash-dumps-observer/fig-02.svg)

### 1.2 双代 `GenericBp` 与四轮 Thread Progress 无阻塞切版

OTP R15 及以前调用 `erlang:trace_pattern/3` 会将全节点拉入单线程停机模式，在多核大节点上造成几十毫秒卡顿 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/Tracing.md)。自 OTP R16 起，ERTS 在不复制模块机器码的前提下，把断点元数据拆为 `0`/`1` 双代并由原子下标 `erts_active_bp_index` 切换（`beam_bp.h:75–94`） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bp.h)：

```c
/* erts/emulator/beam/beam_bp.h:75-94 (OTP 29.2) */
typedef struct GenericBpData {
    Uint flags;                 /* 10-bit ERTS_BPF_* 掩码 (0x3FF) */
    Binary* local_ms;           /* local / global Match Spec */
    Binary* meta_ms;            /* meta 追踪 Match Spec */
    BpMetaTracer* meta_tracer;  /* 原子 meta tracer */
    BpCount* count;             /* call_count 原子计数 */
    BpTimemTrace* time;         /* call_time 每调度器 PID 哈希表 */
    BpTimemTrace* memory;       /* call_memory 每调度器 PID 哈希表 */
} GenericBpData;

typedef struct GenericBp {
    BeamInstr orig_instr;
    GenericBpData data[ERTS_NUM_BP_IX]; /* 0 与 1 双代槽位 */
    ErtsTraceSession *session;          /* OTP 27+ 会话归属 */
    struct GenericBp *next;             /* 同函数多会话单链表 */
    struct GenericBp *next_to_free;
    struct GenericBp *to_insert;
} GenericBp;
```

`erts_active_bp_ix()` 读当前活跃代，`erts_staging_bp_ix()` 以 `^ 1` 定位筹备代；`flags` 的 10 个位（`ERTS_BPF_ALL = 0x3FF`）涵盖 `LOCAL_TRACE`、`META_TRACE`、`COUNT`/`COUNT_ACTIVE`、`DEBUG`、`TIME_TRACE`/`TIME_TRACE_ACTIVE`、`GLOBAL_TRACE` 与 `MEM_TRACE`/`MEM_TRACE_ACTIVE` [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bp.c)。一次涵盖新增、更新与移除的无阻塞 `trace:function/4` 依次跨越四轮 Thread Progress 屏障：

1. **抢占代码修改许可并填 staging 代**：`erts_try_seize_code_mod_permission()` 与热代码加载互斥；新建 `GenericBp` 时将当前活跃代置全零禁用，新规则写入 staging 代并挂入 `ErtsCodeInfo->gen_bp`。
2. **第 1 轮屏障 → 写入口跳板 → 第 2 轮屏障**：首轮保证新结构对全核可见，随后激活跳板（未切换前命中仅读到禁用的旧活跃代），次轮使新跳板全局生效。
3. **原子翻转 `erts_active_bp_index` → 第 3 轮屏障**：单次翻转令全部规则同步生效，第 3 轮等待仍在读取旧活跃代的线程退出临界区。
4. **恢复停用跳板 → 第 4 轮屏障 → Consolidate 与释放**：撤销已禁用函数跳板，第 4 轮确认无滞留解引用后，将新活跃代同步镜像到新 staging 代并释放废弃节点，最后释放许可。

当进程命中断点进入 `erts_generic_breakpoint()`（`beam_bp.c:993–1014`）时，先检测 `!ERTS_IS_PROC_SENSITIVE(c_p)`：标注 `process_flag(sensitive, true)` 的凭据进程直接跳过整条链表，防止秘密参数外泄。其余进程逐个遍历 `info->gen_bp` 调用 `do_session_breakpoint()`，校验会话存活后按活跃代标志派发。

性能剖析方面，`call_time` 与 `call_memory` 通过每调度器分片数组 `BpTimemTrace` 规避多核锁争用（普通调度器按 `esdp->no - 1` 免锁直写，Dirty 调度器共用尾槽加 `erts_dirty_bp_ix_mtx`）。OTP 28 及之前，调用 `trace:info(S, MFA, call_time)` 汇总各核哈希表会短暂暂停全部调度器；OTP 29 PR `#10207` 复用双代机制，采样期间先切入一组临时哈希表接管并发写入，待 Thread Progress 过关后安全遍历退居 staging 代的真实表，再切回并合并临时增量，彻底移除了采样阶段的全局调度停顿 [[26]](https://github.com/erlang/otp/pull/10207)。

![无阻塞断点装卸：四轮线程进度消除全局停顿](assets/22-tracing-recon-crash-dumps-observer/fig-03.svg)

### 1.3 Match Spec 受限字节码虚拟机与 Return Trace 栈帧陷阱

若每次命中断点都深拷贝参数发往 Tracer 进程过滤，高频路径会迅速失控。BEAM 把过滤前移到被追踪进程所在调度器，由 `erts/emulator/beam/erl_db_util.c` 中的受限字节码虚拟机 `db_prog_match()` 直接对寄存器参数求值（与 ETS `select/2` 共用引擎，仅按编译模式区分动作集） [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.c)[[21]](https://www.erlang.org/doc/apps/erts/match_spec.html)。

该虚拟机拒绝用户函数、循环递归与变量位串切分，只开放无副作用 Guard BIF 与受控动作，换来三项硬保障：无回跳指令确保执行耗时与指令数呈线性；`dbg:fun2ms/1` 生成的规则经 `matchPushT` 等指令原地筛选，不命中零堆分配 [[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/dbg.erl)；`{silent, true/false}` 动作允许先静默挂载宽断点，直到错误入口命中才瞬间打开整条调用链输出。过深嵌套的 Match Spec 编译会消耗调度器 C 栈并可能报 `system_limit`。

线上使用 `return_trace` 与 `caller` 时需认清两项底层语义：

1. **Return Trace 破坏尾递归并持续压栈**：函数出口无独立断点，ERTS 在入口往被追踪进程的 Erlang 栈压入伪返回帧并将返回地址改写为 `BeamIsReturnTrace`。OTP 29.2 `erl_vm.h:324–326` 定义 `BEAM_RETURN_TRACE_FRAME_SZ = 3` 词、`BEAM_RETURN_CALL_ACC_TRACE_FRAME_SZ = 3` 词、`BEAM_RETURN_TO_TRACE_FRAME_SZ = 1` 词；加上 1 词 `CP_SIZE`（默认 `ERTS_FRAME_LAYOUT_RA`），每帧占 32 B 与 16 B。若对永不返回的 `gen_server` 尾递归主循环误开 `{return_trace}`，1,000 次迭代多占 31.2 KiB、10,000 次多占 312.5 KiB、100,000 次多占 3.05 MiB，最终引爆进程栈或触发 `max_heap_size` 强杀。
2. **`caller` 只反映「将返回到哪里」**：断点装在被调函数，ERTS 只能由 `fixup_cp_before_trace()` 扫描栈顶第一个非追踪续体反推调用者。若中间经多跳尾调用（`foo/0 -> lots/0 -> 'of'/0 -> indirections/0 -> bar/1`），中间帧已消除，`caller` 始终报告最外层非尾调用者 `foo/0`。

---

## 第 2 章 · OTP 27–29 Trace Sessions 多会话隔离、强弱引用回收与 `sys_msg_dispatcher`

### 2.1 旧时代全局单会话 `erts_trace_session_0` 的生产冲突

OTP 27 之前，每个 BEAM 节点仅有一套全局追踪状态：任意进程同一时刻只允许一个 Tracer，全节点只有一份 `trace_pattern` 与 `erlang:system_monitor/2` 接收者。生产环境中常驻 APM 探针开启监控后，值班工程师执行默认 `etop:start()`（`tracing = on`）或 `dbg:tracer()` 会直接覆写 APM 规则或遭遇 `{error, already_traced}`；更常见的是 SSH 断连忘记调用 `ctp()`，留下僵尸断点常驻消耗每笔调用 [[20]](https://github.com/erlang/otp/blob/OTP-29.2/lib/observer/src/etop.erl)。

### 2.2 `ErtsTraceSession` 结构体与强弱引用自动回收机制

OTP 27.0（`OTP-18980`）新增 `kernel` 下的 `trace` 模块，将追踪状态抽象为动态隔离的 `struct ErtsTraceSession`（`erl_trace.h:96–130`）；旧版 `erlang:trace/3` 保留为操作静态全局实例 `erts_trace_session_0` [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_trace.h)[[16]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/trace.erl)：

```c
/* erts/emulator/beam/erl_trace.h:96-130 (OTP 29.2) */
typedef struct ErtsTraceSession {
    struct ErtsTraceSession* next;
    struct ErtsTraceSession* prev;
    erts_atomic_t state;             /* ALIVE / CLEARING / DEAD */
    ErtsTracer tracer;               /* 本会话独占 Tracer (Pid/Port/Module) */
    Eterm name_atom;                 /* 会话名称 */
    Eterm weak_id;                   /* 弱句柄 ID */
    erts_atomic32_t trace_control_word;
    ErtsTracingEvent send_tracing[ERTS_NUM_BP_IX];
    ErtsTracingEvent receive_tracing[ERTS_NUM_BP_IX];
    int on_load_trace_pattern_is_on;
    /* ... new_procs / new_ports 规则 ... */
    struct system_monitor_session {  /* OTP 28 trace:system/3 独立系统监控 */
        Eterm receiver;
        Uint limits[ERTS_SYSMON_LIMIT_CNT];
        Sint long_msgq_off;
        struct erts_system_monitor_flags_t flags;
    } system_monitor;
} ErtsTraceSession;
```

生命周期依靠强弱引用解耦（`erl_bif_trace.c:1188–1382`） [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_trace.c)：

1. **强句柄保活**：`trace:session_create(Name, Tracer, [])` 经 `erts_create_magic_binary_x(..., tracer_session_destructor, ...)` 分配 Magic Binary 承载会话结构体，返回 `{MagicRef, {Name, WeakId}}`（`ERTS_TRACE_SESSION_WEAK_REF_SZ = 3` 词）。
2. **弱句柄只观不保活**：`trace:session_info(all)` 仅返回 `{Name, WeakId}`，不增引用计数，外部巡检不会延长他人会话寿命，应急时也可用弱句柄调用 `trace:session_destroy/1` 强清。
3. **显式销毁与 GC 自动拆迁**：调用 `session_destroy/1` 获代码修改许可后，CAS 将 `state` 由 `ALIVE` 置为 `CLEARING`，摘除全局链表、清除全部断点并调度 `smp_bp_finisher` 代码屏障，完成后转 `DEAD` 返回 `true`。若远程 Shell 断线丢弃强句柄，GC 回收最后一个 `MagicRef` 时触发 `tracer_session_destructor()`：因 GC 线程无 Erlang 进程上下文无法挂起等锁，析构函数通过 `erts_schedule_misc_aux_work()` 投递 `trace_session_destroy_aux` 异步拆迁并返回 `0`，待状态落至 `DEAD` 且引用归零后由 `free_session()` 释放内存。

`dbg` 在 OTP 27+ 同步提供 `dbg:session_create/1` 与 `dbg:session/2`（`dbg:stop_clear/0` 已废弃）。注意 `trace` 模块仅操作本地节点，跨节点追踪仍经 `dbg:n/1` 或 `ttb` 中继。

![追踪会话三态机：强句柄回收自动清理僵尸断点](assets/22-tracing-recon-crash-dumps-observer/fig-04.svg)

### 2.3 OTP 28 `trace:system/3` 与迟滞双阈值监控

OTP 28.0（PR `#8660` / `OTP-19271`）将系统事件监控并入多会话边界，新增 `trace:system(Session, Event, Value)`。常驻监控会话可长挂 `{long_gc, 200}` 与 `{long_schedule, 100}`，值班会话可并行叠加 `{long_schedule, 20}` 与 `{large_heap, 5_000_000}` 互不覆盖。

其中 `long_message_queue` 的 `{Disable, Enable}`（`0 <= Disable < Enable`）采用迟滞双阈值：邮箱达 `Enable` 发一次 `true` 后静默，直到跌破 `Disable` 才发 `false`，避免临界抖动刷屏。需注意两处边界：被 `max_heap_size` 强杀的进程在 GC 结束前终止，不产生 `large_heap` 消息；接收系统监控的 Tracer 进程自身宜保持极小堆与非阻塞消费，防止自身 GC 触发自投递正反馈。

### 2.4 追踪事件投递路径与无限制 `dbg` 邮箱 OOM 量化模型

被多会话追踪的进程经 `p->common.tracee.first_ref` 链表向各会话独立路由，三类消费端吞吐与风险差异分明：

1. **进程型 Tracer（默认 `dbg:tracer()`）**：事件构造 off-heap 片段异步入箱。系统监控与错误日志经 `erl_trace.c:2658–2734` 独立托管线程 `sys_msg_dispatcher_func()` 中转——生产者持 `smq_mtx` $`O(1)`$ 追加至 `sys_message_queue`，分发线程整链摘入 `local_sys_message_queue` 解锁派发并在下轮释放与 `erts_deref_trace_session()` [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_trace.c)。进程邮箱本身无发送侧背压，超速即无界增长。
2. **Trace Port（`dbg:trace_port/2`）**：借 C 驱动绕过 Erlang 邮箱流式写循环回绕文件或发 TCP。`dbg.erl:1302–1322` 中文件回绕默认单片 128 KiB × 8 片（1 MiB 封顶），`ip` 端口默认 `Qsiz = 200` 队列上限，超限丢包保活节点。
3. **`erl_tracer` 原生 NIF（`{TracerModule, TracerState}`）**：在被追踪进程所在调度器同步调用 C 回调 `enabled/3` 与 `trace/5`，零消息拷贝完成原地采样或环形缓冲落盘，回调自身需保持微秒级无阻塞。

![多会话追踪隔离边界：按会话分流防工具互相踩踏](assets/22-tracing-recon-crash-dumps-observer/fig-05.svg)

设热点函数事件速率 $`R_{\text{in}}`$、单条消息均重 $`S_{\text{msg}}`$、默认 TTY 处理器消费速率 $`R_{\text{out}} = 5{,}000\text{ msg/s}`$、内存余量 $`M_{\text{headroom}}`$：

$$
t_{\text{OOM}} = \frac{M_{\text{headroom}}}{(R_{\text{in}} - R_{\text{out}}) \cdot S_{\text{msg}}} \qquad (R_{\text{in}} > R_{\text{out}})
$$

由复算脚本得出 4 GiB 余量下的 OOM 倒计时与 `recon_trace` 对照：

| 追踪策略 | 产生速率 $`R_{\text{in}}`$ | 净堆积速率 $`R_{\text{net}}`$ | 单条消息大小 | 内存净增速 | 4 GiB 余量耗尽时间 / 上限 |
|---|---|---|---|---|---|
| 裸 `dbg`（仅 `call`） | 200,000 msg/s | 195,000 msg/s | 1 KiB | 190.43 MiB/s | 21.51 s 触发 OOM |
| 裸 `dbg`（`call` + `return_trace`） | 400,000 msg/s | 395,000 msg/s | 1 KiB | 385.74 MiB/s | 10.62 s 触发 OOM |
| 裸 `dbg`（`call` + `return_trace` 大参） | 400,000 msg/s | 395,000 msg/s | 2 KiB | 771.48 MiB/s | 5.31 s 触发 OOM |
| `recon_trace` 绝对计数 `Max = 100` | 封顶 100 条 | 越限即撤断点 | 1 KiB | — | 硬上限 100.0 KiB（0.098 MiB） |
| `recon_trace` 速率限流 `{10, 100}` | 封顶 100 msg/s | 0（可实时消费） | 1 KiB | 100.0 KiB/s | 比裸 `dbg` 低 1,950 倍 |

对全进程开收发追踪（`dbg:p(processes, [s, r])`）更危险：终端每打印 1 条即向 `group_leader` 触发 $`k \ge 3`$ 条次生收发事件，5 跳膨胀至 243 条、10 跳 59,049 条、15 跳 14,348,907 条，毫秒级酿成雪崩或死锁。

---

## 第 3 章 · `msacc` 微状态统计：每线程无锁计数、7 态 vs 15 态扩展与 CPU 归因

### 3.1 `ErtsMsAcc` 每线程架构与零锁读改写

面对「Linux `top` 跑满 800%–1,200% 而业务吞吐持平」，OTP 19.0 引入的微状态统计 `msacc`（`erl_msacc.h` / `erl_msacc.c`）把每条 ERTS 线程（`scheduler`、`dirty_cpu_scheduler`、`dirty_io_scheduler`、`aux`、`poll`、`async`）的墙钟时间划分为互斥完备的状态桶 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_msacc.h)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_msacc.c)：

```c
/* erts/emulator/beam/erl_msacc.h:145-160 (OTP 29.2) */
struct erl_msacc_t_ {
    int unmanaged;                 /* 0=托管线程(无锁), 1=非托管线程(持 mtx) */
    erts_mtx_t mtx;
    ErtsMsAcc *next;
    erts_tid_t tid;
    Eterm id;
    char *type;
    ErtsSysPerfCounter perf_counter; /* 进入当前状态的高精度时间戳 */
    Uint state;                      /* 当前微状态索引 */
    ErtsMsAccPerfCntr counters[];    /* 各状态累计 perf_counter 柔性数组 */
};
```

低开销源于三层设计：第一，全局冷开关 `erts_msacc_enabled` 标 `ERTS_WRITE_UNLIKELY`，开启后宏 `ERTS_MSACC_PUSH_STATE()` 一次查 TSD（`erts_msacc_key`）并把指针缓存在局部寄存器供后续 `_CACHED` 切换复用；第二，托管线程只写自身实例，启停、清零与采集（`erts_msacc_request()`）经 `erts_schedule_multi_misc_aux_work()` 异步广播由各线程自行回传 Flatmap 快照，零全局自旋锁，非托管线程（Dirty/Async）则由独立 `msacc->mtx` 保护并在采集时即时补算当前态差值；第三，单次切换仅一次 `rdtsc` 级读数与 64-bit 累加，按 15 ns/次估算，单核每秒 50,000 / 200,000 / 500,000 次切换分别仅耗 0.075% / 0.300% / 0.750% CPU。

### 3.2 默认 7 态与编译期 15 态扩展的取舍边界

`erl_msacc.h:60–135` 将状态集在编译期一分为二：

- **默认构建（`ERTS_MSACC_STATE_COUNT = 7`）**：仅保留 `aux`、`check_io`、`emulator`、`gc`、`other`、`port`、`sleep` 7 个粗粒度状态。
- **扩展构建（`--enable-microstate-accounting-extra-states`，`ERTS_ENABLE_MSACC == 2`，`ERTS_MSACC_STATIC_STATE_COUNT = 15`）**：增拆 `alloc`、`bif`、`busy_wait`、`ets`（`erts_msacc_set_bif_state()` 专判 `mod == am_ets`）、`gc_full`、`nif`、`send`、`timers` 8 项高频状态，另预留 `ERTS_MSACC_EXTENDED_BIFS` 按单个 BIF 建桶。

源码注释明确不将 15 态设为默认：`alloc`、`send`、`ets` 等位于极高频内层路径，每次判断 `erts_msacc_enabled` 即便在关闭态也有常驻分支损耗。常规生产采用 7 态发行版，疑难压测实验室按需编 15 态镜像。

### 3.3 `realtime` vs `runtime` 口径与四类典型 CPU 画像归因

`msacc:start(3000), msacc:print().` 支持两类归一口径 [[18]](https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/msacc.erl)：默认 `realtime` 以总墙钟时间（含 `sleep`）为分母，乘以报告头部的 `Average thread real-time` 即得微秒绝对耗时；`runtime` 剔除 `sleep` 后以活跃时间为分母，直接衡量有效算力比；`msacc:to_file/1` 与 `from_file/1` 支持离线留档对比。

在 16 核、OS `top` 均显示 80.0% 忙碌（`sleep = 20.0%`）的节点上，四类典型画像立判高下：

- **画像 A（健康业务计算）**：`emulator` 68.0%（活跃有效比 85.0%）、`gc` 4.0%、`check_io` 3.0%、`aux` 2.0%、`port` 2.0%、`other` 1.0%，无明显运行时内耗，需优化算法或扩容。
- **画像 B（容器忙等虚高）**：默认 `+sbwt medium` 在 15 态下露出 `busy_wait` 52.0%、`emulator` 仅 16.0%（有效比 20.0%），容器配额下关闭三类忙等（`+sbwt none +sbwtdcpu none +sbwtdio none`）即可消除空转（见 ERL-09）。
- **画像 C（GC 颠簸风暴）**：`emulator` 降至 22.0%（有效比 27.5%），`gc`（26.0%）+ `gc_full`（22.0%）+ `alloc`（6.0%）占去 54.0% 墙钟时间（活跃比 67.5%），配合 `trace:system/3` 挂 `long_gc`/`large_heap` 追大堆进程（见 ERL-12/ERL-04）。
- **画像 D（ETS 锁争用与 Aux 积压）**：`ets` 30.0%、`aux` 18.0%、`check_io` 8.0%、`emulator` 仅 18.0%（有效比 22.5%），指向热 ETS 锁争用或跨核延迟释放堆积，开启 `write_concurrency: auto` 与 `decentralized_counters`（见 ERL-14/ERL-15）。

![微状态统计七态与十五态对照：零锁采样精准归因](assets/22-tracing-recon-crash-dumps-observer/fig-06.svg)

---

## 第 4 章 · `erl_crash.dump` 写入机制、OTP 29 混合加密与线上诊断安全护栏

### 4.1 致命现场冻结、`ERTS_IS_CRASH_DUMPING` 与 `=erl_crash_dump:0.5` 十段写入

遭遇 `erts_alloc` 内存耗尽、Atom/进程表打满、`init` 退出或 `SIGUSR1` 时，BEAM 进入 `erl_crash_dump_v()`（`erl_crash_dump.c:391–698`）抢在进程结束前落盘 `erl_crash.dump` [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_crash_dump.c)[[22]](https://www.erlang.org/doc/apps/erts/crash_dump.html)。为在濒死态规避死锁、二次 `SIGSEGV` 与分配失败，源码严格执行三步防护：

1. **单写者冻结与免锁标志**：首步 `erts_thr_progress_fatal_error_block()` 令托管线程停在安全点，置位 `erts_writing_erl_crash_dump = 1` 与线程 TSD；`break.c`、`atom.c`、`erl_db_hash.c` 等路径凭 `!ERTS_IS_CRASH_DUMPING` 跳过内部互斥锁，防持锁崩溃线程致死锁 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/break.c)。
2. **先调 `malloc` 类 libc，再挂起调度器**：先用 `erts_alloc_fnf()` 申请 64 KiB 显式缓冲（失败回退无缓冲 `erts_write_fd`）并完成 `fdopen()`/`setvbuf()`/`ctime()` 输出 `=erl_crash_dump:0.5\n`，随后才 `sys_thr_suspend()` 暂停各调度器抓栈，杜绝被挂起调度器持有系统 `malloc` 锁引发死锁。
3. **异常兜底与 60 s 等待封顶**：栈扫描包在 `ERTS_SYS_TRY_CATCH` 中防半更新栈指针触发 `SIGSEGV`；恢复调度器后 `erts_thr_progress_fatal_error_wait(60000)` 最多等 60 s。随后 `erts_deep_process_dump()` 自动跳过 `EXITING` 与非当前崩溃者的 `GC` 中进程 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dump.c)。

写入顺序刻意将高价值摘要置顶、大体积明细殿后：

```text
=erl_crash_dump:0.5 十段写入顺序（erl_crash_dump.c:566-693）
  1. 死因头部     : 时间戳、Slogan、System version、Taints(NIF)、Atoms 数、Calling Thread
  2. 调度器快照   : 普通 / Dirty CPU / Dirty IO 调度器与 RunQ
  3. 系统总览     : =memory 与各 erts_alloc 载体分配统计
  4. 进程与端口   : =proc 元数据、分布网挂起进程、Port 列表
  5. 存储与分布网 : ETS 表、BIF 定时器、节点连接
  6. 代码与闭包   : =loaded_modules、Fun 条目
  7. 深度堆栈     : =proc_stack / =proc_heap（十六进制词展开）
  8. 常量与二进制 : persistent_terms、literals、binaries（Base64 编码）
  9. 全局原子表   : =atoms
 10. 完整结束标记 : =end（缺失即代表中途被截断）
```

这一顺序意味着即使按字节上限截断，只要覆盖第 1–4 段，死因 Slogan、内存分类与 Top 嫌疑进程清单仍已完整落盘。

### 4.2 写盘时空边界：`ERL_CRASH_DUMP_SECONDS`、`ERL_CRASH_DUMP_BYTES` 与 OOM Killer 盲区

按每进程元数据 1.2 KiB、堆十六进制 2.5 倍、ETS 2.2 倍、Refc Binary Base64 4/3 倍展开，由复算脚本计算不同规模节点全量写盘成本：

| 节点规模 | 逻辑内存拆解（堆 / ETS / Binary） | 预计转储体积 | 50 MiB/s（云盘） | 200 MiB/s（NVMe） | 500 MiB/s（本地盘） |
|---|---|---|---|---|---|
| 小型（10k 进程，0.5 GiB） | 0.25 / 0.15 / 0.10 GiB | 1.10 GiB | 22.5 s | 5.6 s | 2.3 s |
| 中型（100k 进程，4 GiB） | 1.80 / 1.20 / 1.00 GiB | 8.59 GiB | 175.9 s | 44.0 s | 17.6 s |
| 大型（500k 进程，16 GiB） | 7.00 / 5.00 / 4.00 GiB | 34.41 GiB | 704.6 s | 176.2 s | 70.5 s |
| 超大（1M 进程，32 GiB） | 14.00 / 10.00 / 8.00 GiB | 68.81 GiB | 1,409.3 s | 352.3 s | 140.9 s |

ERTS 以三组环境变量框定边界：`ERL_CRASH_DUMP` 指向独立可写日志卷；`ERL_CRASH_DUMP_SECONDS` 设 `0` 跳过、`-1` 不限时、正数 `S` 设闹钟超时强退——需特别注意未设该变量且启用 `heart` 端口时默认等价于 `0`（不写转储直接重启）；`ERL_CRASH_DUMP_BYTES` 经最外层 `LayeredWriter` 拦截，越限即追加 `\n=abort:CRASH DUMP SIZE LIMIT REACHED\n` 并调 `erts_exit_epilogue(0)` 退出。此外，Linux OOM Killer 发送不可捕获的 `SIGKILL` 会直接终结 `beam.smp`，不会留下任何 `erl_crash.dump`。

### 4.3 OTP 29 混合加密转储（`--enable-encrypted-crash-dumps`）

明文转储可能暴露会话令牌、订单数据与 TLS 缓冲，导致合规业务被迫关掉转储。OTP 29（PR `#10993` / `OTP-20085`）在 `erl_crash_dump.c` 原生引入「启动期预封装 + 崩溃期流式加密」混合密码体系 [[27]](https://github.com/erlang/otp/pull/10993)：

```c
/* erts/emulator/beam/erl_crash_dump.c:274-324 (OTP 29.2 节选) */
/* 启动期预构建 ENC0 头部：4 B Magic + 16 B IV + 2 B LE secret_size + secret */
cde_header_length = 4 + AES_256_CBC_IV_SIZE + (2 + secret_size);
sys_memcpy(out, "ENC0", 4);               out += 4;
sys_memcpy(out, iv, AES_256_CBC_IV_SIZE); out += AES_256_CBC_IV_SIZE;
out[0] = (secret_size >> 0) & 0xFFu;
out[1] = (secret_size >> 8) & 0xFFu;      out += 2;
sys_memcpy(out, secret, secret_size);

/* 崩溃写盘期零堆分配 128 B 栈缓冲流式 AES-256-CBC 加密 */
while (processed < len) {
    unsigned char cipher_buffer[128 + AES_256_CBC_BLOCK_SIZE];
    int chunk_size = MIN(len - processed, 128);
    EVP_EncryptUpdate(cde_ctx, cipher_buffer, &cipher_length,
                      (unsigned char*)&buf[processed], chunk_size);
    inner->to(inner->to_arg, (char*)cipher_buffer, cipher_length);
    processed += chunk_size;
}
```

三项设计保障了生产可用性：第一，启动期 Fail-Fast 公钥校验，`erl_crash_dump_init()` 早于 `erts_alloc` 读取 `ERL_CRASH_DUMP_PUBLIC_KEY`，缺公钥、RSA 弱于 2048 bit（`< 256` B）或误放私钥（`OSSL_STORE_INFO_PKEY`）均直接 `exit(1)` 拒启；第二，RSA 与抗量子 ML-KEM 双路线，支持 RSA（≥2048 bit，`RSASVE` KEM）与 OpenSSL 3.5+ 的 `ML-KEM-512/768/1024`，启动期 `EVP_PKEY_encapsulate()` 生成一次性 256-bit AES 密钥并配 16 B 随机 IV 初始化 `cde_ctx`，随后立即 `OPENSSL_cleanse()` 擦除明文对称密钥；第三，`ENC0` 头部与三层 `LayeredWriter`，头部尺寸对 RSA-2048 为 278 B、RSA-4096 为 534 B、ML-KEM-768 为 1,110 B、ML-KEM-1024 为 1,590 B，落盘时原样先写 `cde_header`，正文依次经 `crash_dump_limited_write`（字节限额）→ `crash_dump_encrypted_write`（128 B 栈缓冲流加密）→ 64 KiB `FILE*` 写盘，结束时 `EVP_EncryptFinal` 刷出末块。

![崩溃转储分层写入与加密头：启动预封装密钥防失败](assets/22-tracing-recon-crash-dumps-observer/fig-07.svg)

加密文件拉回离线环境后，用 OTP 29 新增 `crashdump` 模块（`crashdump:pem_decrypt/2`）持离线私钥解密还原 [[23]](https://www.erlang.org/doc/apps/tools/crashdump.html)，再交 `crashdump_viewer` 剖析。`crashdump_viewer.erl` 以 1,000 B 分块扫描 `=` 标签构建 ETS 索引表（`cdv_dump_index_table` 与整数地址键的 `cdv_binary_index_table`），点选进程时再 `file:pread` 按需解析，避免数 GiB 文件撑爆分析机内存 [[19]](https://github.com/erlang/otp/blob/OTP-29.2/lib/observer/src/crashdump_viewer.erl)。

### 4.4 `recon`/`recon_trace`、`sys:get_status`、`etop` 与 `observer_cli` 线上安全护栏

线上活节点排障，每类工具都有清晰边界：

- **`recon` 与 `recon_trace`**：四层护栏防追踪炸机 [[30]](https://github.com/ferd/recon)——拦截过于宽泛的危险通配、强制传入绝对计数 `Max` 或速率窗口 `{Max, Millis}` 越限自动撤断点、轻量计数 Tracer 与慢速 Formatter 进程解耦防背压阻塞熔断、远程 Shell 与 Tracer `link` 联动断线清场。配合 `recon:proc_count/2`、`recon:bin_leak/1` 与 `recon_alloc:fragmentation/1` 可秒级定位 Top 嫌疑进程与载体碎片。
- **`etop` 与 `observer_cli`**：`etop` 默认 `tracing = on` 且按 `runtime` 排序，重负载下直接启动会带来全节点调度追踪开销并争抢旧版 `session_0`；线上固定传 `[{tracing, off}, {sort, reductions}]` 或换用零追踪终端面板 `observer_cli`。
- **`sys:get_status/1` 与大状态截断**：系统消息在拥堵邮箱中会排队至 5,000 ms 超时，且大状态深拷贝与格式化可能瞬间放大内存（如 RabbitMQ PR `#14523` 专门通过 `format_state/1` 截断队列状态与 `log.error_logger_format_depth` 防崩溃格式化引发 OOM）；大型 `gen_server` 均宜实现 `format_status/1` 仅返计数摘要。
- **`system_information:to_file/1`**：提报上游缺陷前一键导出版本、应用、模块与环境完整快照。

![在线诊断选型决策树：按症状分层收口防拖垮节点](assets/22-tracing-recon-crash-dumps-observer/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：追踪自杀、会话竞态与诊断失控

诊断代码同样运行在 BEAM 并发内核中，一旦触碰并发边界或自放大回路，观测动作本身就会反向击穿线上节点。以下拆解三起一手公开事故与一组 64 核节点算例。

### 5.1 【公开事故】RabbitMQ 节点执行 `tprof` `call_memory` 触发十年陈年哈希重置缺陷硬崩（`erlang/otp#8835` / `#8897`，2024）

- **现象与一手证据**：2024 年 9 月 20 日，RabbitMQ 工程师在 `erlang/otp#8835` 报告：对运行中的 RabbitMQ（OTP 27.1）执行内存剖析采集 `ra_log_wal` 的 5 秒 `call_memory` 样本 [[24]](https://github.com/erlang/otp/issues/8835)：

```erlang
tprof:start(#{type => call_memory}),
tprof:set_pattern('_', '_', '_'),
tprof:enable_trace(whereis(ra_log_wal)),
timer:sleep(5000),
Sample = tprof:collect().
```

命令提交后 `beam.smp` 瞬间异常退出，留下 `Floating point exception (core dumped)` 核心转储。

- **根因定位**：Sverker Eriksson 查明这是自 OTP R16 潜伏逾十年的 `beam_bp.c` 内核缺陷（`OTP-19269`） [[25]](https://github.com/erlang/otp/pull/8897)。旧版 `BpDataCallTrace` 持有独立堆分配的 `bp_trace_hash_t *hash` 指针；对正被其他调度器并发调用的函数重置 `call_time`/`call_memory` 计数时，重置路径破坏或释放了正在参与哈希取模的桶表结构，引发除零（`SIGFPE`）或非法访存崩溃。
- **修复与启示**：PR `#8897`（合入 OTP 25.3.2.15 / 26.2.5.4 / 27.1.2）将 `hash[1]` 内联进引用计数结构体并按双代重建实例，随后 OTP 29 PR `#10207` 演进为全非阻塞分片表 `BpTimemTrace`。生产上对 `tprof`/`eprof` 同样宜收窄单模块范围、先灰度验证，避免盲目 `set_pattern('_', '_', '_')`。

### 5.2 【公开事故】双 Trace Session 并发追踪 `garbage_collection` 触发释放后使用崩溃（`erlang/otp#11623`，2026）

- **现象与一手证据**：2026 年 9 月 11 日，PR `#11623`（`OTP-20385`）披露波及 OTP 27、28、29 三个主版本的 Trace Sessions 致命缺陷：两个独立会话同时对同一进程开启 `garbage_collection` 追踪，首次 GC 即令整个 BEAM 崩溃 [[28]](https://github.com/erlang/otp/pull/11623)：

```erlang
Ss = [begin
          T = spawn(fun() -> receive after infinity -> ok end end),
          S = trace:session_create(probe, T, []),
          1 = trace:process(S, self(), true, [garbage_collection]),
          S
      end || _ <- [1, 2]],
erlang:garbage_collect().
```

- **根因定位**：对照 `erl_trace.c:1438–1475` 的 `trace_gc()`，OTP 27.0 将单会话改造为遍历 `first_ref` 链表时，保留了在循环体内分配临时堆 `o_hp` 构造 GC 列表 `msg` 并在循环末尾即刻 `erts_free(ERTS_ALC_T_TMP, o_hp)` 的旧写法。第二条会话步入时见 `msg` 非空直接复用悬空指针拷贝发送，瞬间触发 Use-After-Free 段错误。
- **修复与启示**：PR `#11623`（2026 年 10 月 14 日合入 OTP 29.1.2 / 28.5.0.8 / 27.3.4.19）将 `o_hp` 移至循环外统一释放。当线上并跑常驻 APM 与临时排障 Session 时，升级补丁前先在预发环境演练双会话叠加，可提前拦住同类内核竞态。

### 5.3 【公开事故】全进程 `dbg:p(processes, [s, r])` 与 Observer 全选收发引爆自放大风暴与死锁（`erlang/otp#6265`，2022）

- **现象与一手证据**：2022 年 8 月 31 日，`erlang/otp#6265` 记录了两条常见自毁操作 [[29]](https://github.com/erlang/otp/issues/6265)：其一，在 `observer:start()` 的「Trace overview」点击「Add all」并勾选 `send`/`receive` 启动追踪，Observer 随即崩溃或死锁；其二，执行 `dbg:tracer(), dbg:p(processes, [s, r]).` 后，默认 TTY 处理器每打印一条记录都触发新的 I/O 收发消息，引发 $`N \to N^2`$ 无限自放大循环。
- **根因与工程启示**：OTP 维护者确认 `processes`/`all` 涵盖控制台 `group_leader` 与 `wx` 图形进程，把追踪输出送回被追踪 I/O 通道必然形成正反馈振荡或死锁。线上对收发追踪统一锁定单 PID、配 `trace:send/3` / `trace:recv/3` Match Spec，输出指向 `dbg:trace_port(file, ...)` 回绕文件或限流自定义 Tracer。

### 5.4 【示意】64 核高频路由节点无限制 `dbg` 打爆邮箱与 Crash Dump 超时截断算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，全部数值由复算脚本按 OTP 29.2 参数生成）。

- **场景设定**：64 核网关路由节点配 32 GiB 容器内存，稳态 RSS 为 24.0 GiB（400,000 进程、ETS 与 TLS 缓冲），剩余安全余量 8.0 GiB；热点 `router:dispatch/3` 吞吐 250,000 calls/s。远程 Shell 无限制执行 `dbg:p(all, c)` 与 `dbg:tpl(router, dispatch, 3, [{'_', [], [{return_trace}]}])`。
- **11.28 秒打爆内存**：`call` + `return_from` 合计产生 500,000 msg/s × 1.5 KiB（1,536 B）= 732.42 MiB/s；默认 TTY 处理器仅消费 4,000 msg/s（5.86 MiB/s），净堆积 496,000 msg/s（726.56 MiB/s），$`8{,}192 / 726.56 = 11.28\text{ s}`$ 即耗尽 8.0 GiB 余量。
- **Crash Dump 写盘超时陷阱**：若由 `erts_alloc` 率先触发转储，24 GiB 按 1.85 倍文本/Base64 膨胀达 44.40 GiB，150 MiB/s 存储卷需写 303.1 s（5.05 分钟）；在 `ERL_CRASH_DUMP_SECONDS=30` 下仅落盘 4.39 GiB（9.90%），于深堆与 `=atoms`/`=end` 前被强行截断。
- **安全基线对照**：改用 `recon_trace:calls({router, dispatch, MatchSpec}, {20, 100})`（上限 200 msg/s = 0.29 MiB/s），流量比裸 `dbg` 净堆积压低 2,480 倍且越限自动撤断点；同时预设 `ERL_CRASH_DUMP_BYTES=536870912`（512 MiB）与 `ERL_CRASH_DUMP_SECONDS=15`，512 MiB 前段摘要在 150 MiB/s 盘上 3.41 s 即完成落盘并带 `=abort` 退出，兼顾取证与秒级恢复。

![无限制追踪与限流对照：秒级打爆邮箱对比安全熔断](assets/22-tracing-recon-crash-dumps-observer/fig-09.svg)

---

## 第 6 章 · Runbook：生产无侵入追踪、微状态分析与 Crash Dump 治理清单

- [ ] **拒绝生产裸用旧版 `erlang:trace/3` 或无限制 `dbg`**：统一经 `recon_trace:calls/2,3` 设上限（如 50 或 `{10, 100}`），或以 OTP 27+ `trace:session_create/3` 建独立命名会话，防与 APM 争抢 `erts_trace_session_0`。
- [ ] **不对 `all`/`processes` 裸开 `send`/`receive` 指向 TTY**：收发追踪锁定单 PID 并挂 `trace:send/3` / `trace:recv/3` Match Spec；高吞吐采样改用 `dbg:trace_port(file, {Path, wrap, ".trc", 10485760, 5})` 或 `erl_tracer` NIF。
- [ ] **排查前先核查活跃会话与断点残留**：连入节点先跑 `trace:session_info(all)` 核对活跃会话与归属，及时清理过期会话。
- [ ] **不对永不返回的主循环开启 `return_trace`/`exception_trace`**：排查 `gen_server` 主循环或深递归时移除 `{return_trace}`，防每调用压入 32 B 伪返回帧撑爆栈。
- [ ] **核验追踪内核补丁版本**：运行 `tprof` 或多套 `garbage_collection` 会话的集群，核对 OTP 含 PR `#8897`（27.1.2+）、PR `#11623`（29.1.2+）与 PR `#10207`。
- [ ] **用 `msacc` 3–5 秒窗口拆解未知高 CPU**：`top` 超 70% 而吞吐未升时运行 `msacc:start(3000), msacc:print(), msacc:stop().`；`gc` 超 20% 查大堆，`aux` 超 10% 查延迟释放与热 ETS，15 态 `busy_wait` 超 25% 则关三类 `+sbwt`。
- [ ] **系统监控迁移至 `trace:system/3` 并设迟滞双阈值**：常驻配 `{long_gc, 200}`、`{long_schedule, 100}`、`{large_heap, 5000000}`、`busy_port`、`busy_dist_port` 与 `{long_message_queue, {1000, 10000}}`（`Disable <= 0.1 * Enable`），接收进程不做同步写盘。
- [ ] **规范 `etop`、`observer_cli` 与 `sys:get_status/1` 用法**：`etop` 固定加 `[{tracing, off}, {sort, reductions}]` 或改用 `observer_cli`；调 `sys:get_status(Pid, 2000)` 前查邮箱（> 10,000）与内存（> 50 MiB），无 `format_status/1` 时改用 `recon:info/1`。
- [ ] **统一固化 `ERL_CRASH_DUMP` 三件套参数**：`vm.args` 显式指向独立卷 `ERL_CRASH_DUMP`、配 `ERL_CRASH_DUMP_BYTES`（256–512 MiB）与 `ERL_CRASH_DUMP_SECONDS`（15–30 s），开 `heart` 时核对未遗漏秒数。
- [ ] **敏感业务评估 OTP 29 混合加密 Crash Dump**：采用 `--enable-encrypted-crash-dumps` 与 `ERL_CRASH_DUMP_PUBLIC_KEY`（≥2048 bit RSA 或 ML-KEM 公钥，私钥离线存 KMS），事后经 `crashdump:pem_decrypt/2` 解密交 `crashdump_viewer`。
- [ ] **区分 Linux OOM Killer 无转储与 `erts_alloc` 转储**：重启后缺转储文件先查 `dmesg -T | grep -i oom` 与 `/sys/fs/cgroup/memory.events` 的 `oom_kill`，结合 `recon_alloc` 与 `max_heap_size` 提前收口。
- [ ] **对凭据进程显式设置 `sensitive` 标志**：密钥与令牌进程在 `init/1` 调 `process_flag(sensitive, true)`，确保 `erts_generic_breakpoint()` 自动跳过且堆栈不经追踪或 `process_info` 外泄。

---

## 延伸阅读

- 本书相邻篇：[ERL-08 BeamAsm 原生 JIT](./08-beamasm-jit-x86-arm64.md)、[ERL-09 软实时调度器与 Run Queue](./09-scheduler-reductions-preemption.md)、[ERL-12 每进程分代复制 GC](./12-per-process-gc-generational-mso.md)、[ERL-13 `erts_alloc` 与内存碎片](./13-erts-alloc-carriers-fragmentation.md)、[ERL-19 热代码升级与双版本代码表](./19-code-loading-hot-upgrade-purge.md)、[ERL-21 Mnesia、pg / global 与分区治理](./21-mnesia-pg-global-consistency.md)。
- 跨语言兄弟书：[SRE-Observability](https://zyaochen.github.io/sre-observability/)、[SRE-Debugging-Labs](https://zyaochen.github.io/sre-debugging-labs/)、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)、[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)。

---

## 参考文献

[1] Erlang/OTP. `jit/beam_asm.h` — `BEAM_ASM_FUNC_PROLOGUE_SIZE` & `erts_asm_bp_enable` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_asm.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_asm.h)

[2] Erlang/OTP. `jit/x86/beam_asm_module.cpp` — `emit_i_breakpoint_trampoline_shared` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm_module.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm_module.cpp)

[3] Erlang/OTP. `beam_bp.h` — `GenericBp`, `BpTimemTrace` & `erts_active_bp_ix` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bp.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bp.h)

[4] Erlang/OTP. `beam_bp.c` — `erts_generic_breakpoint` & Return Trace Frames (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bp.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bp.c)

[5] Erlang/OTP. `erl_trace.h` — `ErtsTraceSession` & `system_monitor_session` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_trace.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_trace.h)

[6] Erlang/OTP. `erl_trace.c` — `sys_msg_dispatcher_func` & `trace_gc` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_trace.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_trace.c)

[7] Erlang/OTP. `erl_bif_trace.c` — `trace_session_create` & `tracer_session_destructor` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_trace.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_trace.c)

[8] Erlang/OTP. `erl_db_util.c` — `db_prog_match` Match Spec VM (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.c)

[9] Erlang/OTP. `erl_msacc.h` — 7 States vs 15 States & `erl_msacc_t_` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_msacc.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_msacc.h)

[10] Erlang/OTP. `erl_msacc.c` — Per-Thread Microstate Accounting (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_msacc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_msacc.c)

[11] Erlang/OTP. `erl_crash_dump.c` — `LayeredWriter` & `ENC0` Encryption (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_crash_dump.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_crash_dump.c)

[12] Erlang/OTP. `break.c` — Crash Dump Sections & Lock Bypass (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/break.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/break.c)

[13] Erlang/OTP. `erl_process_dump.c` — `erts_deep_process_dump` & Base64 Binaries (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dump.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dump.c)

[14] Erlang/OTP. `internal_doc/Tracing.md` — Non-Blocking Breakpoint Staging (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/Tracing.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/Tracing.md)

[15] Erlang/OTP. `internal_doc/BeamAsm.md` — BeamAsm Tracing Prologue & W^X (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)

[16] Erlang/OTP. `lib/kernel/src/trace.erl` — Trace Sessions & `trace:system/3` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/trace.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/trace.erl)

[17] Erlang/OTP. `lib/runtime_tools/src/dbg.erl` — `dbg` Sessions & Wrap Ports (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/dbg.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/dbg.erl)

[18] Erlang/OTP. `lib/runtime_tools/src/msacc.erl` — `realtime` vs `runtime` API (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/msacc.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/msacc.erl)

[19] Erlang/OTP. `lib/observer/src/crashdump_viewer.erl` — ETS Index & `file:pread` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/lib/observer/src/crashdump_viewer.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/observer/src/crashdump_viewer.erl)

[20] Erlang/OTP. `lib/observer/src/etop.erl` — Erlang Top `tracing` Config (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/lib/observer/src/etop.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/observer/src/etop.erl)

[21] Erlang/OTP. Match Specifications in Erlang — ERTS Guide (OTP 29.2) [https://www.erlang.org/doc/apps/erts/match_spec.html](https://www.erlang.org/doc/apps/erts/match_spec.html)

[22] Erlang/OTP. How to Interpret the Erlang Crash Dumps — ERTS Guide (OTP 29.2) [https://www.erlang.org/doc/apps/erts/crash_dump.html](https://www.erlang.org/doc/apps/erts/crash_dump.html)

[23] Erlang/OTP. `crashdump` Module — Decrypting Encrypted Crash Dumps (OTP 29.2) [https://www.erlang.org/doc/apps/tools/crashdump.html](https://www.erlang.org/doc/apps/tools/crashdump.html)

[24] Erlang/OTP Issue #8835. 27.1 crash running `tprof` on live RabbitMQ (2024) [https://github.com/erlang/otp/issues/8835](https://github.com/erlang/otp/issues/8835)

[25] Sverker Eriksson / OTP PR #8897. Fix `call_time`/`call_memory` reset crash (2024) [https://github.com/erlang/otp/pull/8897](https://github.com/erlang/otp/pull/8897)

[26] Sverker Eriksson / OTP PR #10207. Non-blocking `trace:info` `call_time`/`call_memory` (2025) [https://github.com/erlang/otp/pull/10207](https://github.com/erlang/otp/pull/10207)

[27] John Högberg / OTP PR #10993. Encrypted crash dumps (`OTP-20085`, 2026) [https://github.com/erlang/otp/pull/10993](https://github.com/erlang/otp/pull/10993)

[28] Erlang/OTP PR #11623. Fix `trace_gc()` UAF with multiple sessions (`OTP-20385`, 2026) [https://github.com/erlang/otp/pull/11623](https://github.com/erlang/otp/pull/11623)

[29] Erlang/OTP Issue #6265. Tracing `send`/`receive` on all processes in `dbg`/Observer (2022) [https://github.com/erlang/otp/issues/6265](https://github.com/erlang/otp/issues/6265)

[30] Fred Hebert. `ferd/recon` & `recon_trace` — Production-Safe Diagnostics (2013–2026) [https://github.com/ferd/recon](https://github.com/ferd/recon)

---

上一篇：[ERL-21｜分布式集群与生产诊断｜Mnesia 事务锁、Distributed pg / global 与分区脑裂治理](./21-mnesia-pg-global-consistency.md) · [目录](./README.md)
