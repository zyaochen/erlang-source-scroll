# ERL-10｜调度、抢占与外部边界｜Port、NIF、Dirty Scheduler 隔离与 enif_consume_timeslice

> **一句话**：BEAM 按「可否抢占」与「可否带崩节点」将原生代码划进四层边界——亚毫秒热点走普通 NIF、可控长计算借 `enif_consume_timeslice` 与 `enif_schedule_nif` 协作切片、不可切片长阻塞迁入 Dirty 调度池、不可信原生库隔离到 External Port 或 C Node——跨层错放会在 4000 归约软实时防线或进程故障域上撕开缺口。
>
> 🎯 **这篇文档解决什么问题**：沿 Erlang/OTP 29.2 源码拆解 NIF 调用与协作跳板（`erl_nif.c`、`erl_nfunc_sched.h/.c`）、Dirty CPU/I/O 非托管线程池与影子进程移交（`beam_common.c`、`erl_process.c`）、NIF Resource 的 Magic Binary 计数与 Aux Work 延迟析构、Port 半锁双队列与 8 KiB / 4 KiB 滞回背压（`erl_port.h`、`erl_port_task.c`、`io.c`、`PortSignals.md`），给出六种外部扩展方案的定量选型模型与线上排雷 Runbook。
>
> 使用方式：可顺读建立从 1 ms 软实时红线到六种外部扩展方案的完整模型，也可直接对照末节 Runbook 审查原生扩展与排查线上阻塞。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（1 ms 红线由 M/G/1 排队二阶矩决定）**：普通 NIF 运行在托管调度器线程上，绕过 4000 归约检查且停滞全局 Thread Progress 纪元 [[18]](https://www.erlang.org/doc/apps/erts/erl_nif.html)。单核 2,000 req/s 的 0.2 ms 短请求流中混入 1% 的 20 ms 同步 NIF，均值排队等待从 0.067 ms 放大至 19.802 ms（297.0 倍），单次阻塞 40 个短请求。
- **结论 2（协作切片按 40 归约每百分点扣费且在 Dirty 核失效）**：`enif_consume_timeslice` 在 `erl_nif.c` 中精确扣减 `((CONTEXT_REDS + 99) / 100) * percent`（即 40 乘以 `percent`），配合 `enif_schedule_nif` 借 `ErtsNativeFunc` 跳板让出 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif.c)[[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nfunc_sched.c)。50 ms 任务按 250 us 切片仅付 0.59% 跳板开销；但该函数在 Dirty 调度器上恒返回 0（空操作）。
- **结论 3（Dirty 池靠影子进程放主锁，但共用全局队列与 320 KiB 栈）**：Dirty CPU（`+SDcpu` 默认等于核数）与 Dirty I/O（`+SDio` 默认 10）为非托管线程，各享单条全局队列 `ERTS_DIRTY_CPU_RUNQ`/`IO_RUNQ`，执行前借 `dirty_shadow_process` 释放 `MAIN` 锁并在结束后经 `dirty_nif_finalizer` 回归普通核 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nfunc_sched.h)[[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。但 `prim_file_nif.c` 与用户 `DirtyIo` NIF 共享同一队列，慢 RPC 占满会冻结全节点文件日志 [[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_file_nif.c)[[27]](https://github.com/emqx/emqx/issues/19342)；且脏线程默认栈仅 40 千词（320 KiB），比普通核 128 千词（1,024 KiB）小 3.2 倍 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)[[30]](https://github.com/erlang/otp/issues/4959)。
- **结论 4（NIF Resource 经 Aux 延迟析构，Port 走半锁双队列）**：NIF Resource 底层是堆外 Magic Binary，引用归零后经 Aux Work 跑 `dtor`，非调度线程触发会集中落到 1 号核。Port 采用无争用直跑 + 争用半锁双队列与 8192 B / 4096 B（2:1）滞回背压，单次上核从 1000 归约起步，连跑 13 次标准 I/O 回调即让出 [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port.h)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port_task.h)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port_task.c)[[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/PortSignals.md)。
- **结论 5（内存安全不等于调度安全，不可信库隔离到进程外）**：Rustler 消除 C 内存越界并拦截 panic，Discord 借此将百万元素 `SortedSet` 最坏插入压至 3.68 us [[22]](https://github.com/rusterlium/rustler)[[23]](https://discord.com/blog/using-rust-to-scale-elixir-for-11-million-concurrent-users)。但 Rust NIF 仍受 1 ms 与 Dirty I/O 池约束；高危 C/C++ 库或无界网络 SDK 分别落到 External Port / C Node 或独立异步线程池 + `enif_send`。

从四维视角看，本篇在结构上拆解 `ErlNifFunc` / `ErtsNativeFunc` 跳板、影子进程、Magic Binary 与 `struct _erl_drv_port`；在时序上跟踪长 NIF 阻塞、协作切片、Dirty 双次移交与 Port 半锁流转；在成本上量化 M/G/1 放大、切片开销、Erlang-C 排队与 64 B–1 MiB 拷贝曲线；在演进上梳理 BEAM 从 External Port / C Node、Linked-in Driver、R13B NIF 到 OTP 20–29.2 Dirty 池与 `ERL_NIF_OPT_DELAY_HALT` 的四代取舍。

![BEAM 外部扩展四代演进：从管线隔离到脏调度分层](assets/10-dirty-schedulers-nifs-ports/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | >1 ms 的 NIF 如何摧毁尾延迟？如何协作切片？ | 1 ms 红线、`enif_consume_timeslice`、`enif_schedule_nif` | `erlang:system_monitor/2`（`long_schedule`） |
| 第 2 章 | Dirty 池为何饿死日志或崩栈？停机为何 core dump？ | 非托管线程、影子进程、全局 Dirty 队列、`+sssdio`、`DELAY_HALT` | `scheduler:utilization/1`、`msacc:print/1` |
| 第 3 章 | Resource 析构为何卡 1 号核？Port 背压怎么生效？ | Magic Binary、Aux Work 析构、半锁双队列、`busy_port_queue` | `erlang:port_info/2`、`recon:port_types/0` |
| 第 4 章 | Port、NIF、Dirty NIF、Rustler 与 C Node 如何选型？ | 零拷贝 vs 管道拷贝曲线、Rustler 边界、外部线程池 + `enif_send` | `erlang:statistics(run_queue_lengths_all)` |
| 第 5 章 | NIF 死锁、脏池耗尽与超时竞态如何酿成事故？ | OTP `#8971`、EMQX `#19342`、Exqlite `#218` + 16 核算例 | `gdb` / `perf` / `recon:proc_count/2` |
| 第 6 章 | 引入原生扩展上线前与故障中按什么阈值逐项排雷？ | 12 项量化审查阈值与隔离改造清单 | `recon` / `msacc` / `erl_crash.dump` |

---

## 第 1 章 · 普通调度器上的 NIF 红线、1 ms 软实时阈值与协作切片

### 1.1 原生代码如何绕过 4000 归约并动摇软实时边界

BeamAsm JIT 在每个 Erlang 函数入口与返回内联两条指令递减 `FCALLS`，把单次上核窗口压在 4000 归约（常规业务约 200 us）。NIF（Native Implemented Function）自 R13B 引入，旨在以接近内置 BIF 的开销调用 C/Rust 原生代码并零拷贝读取 Refc Binary。OTP 29.2 在 `erl_nif.h:67-68` 定义 `ERL_NIF_MAJOR_VERSION = 2`、`ERL_NIF_MINOR_VERSION = 18`，每个动态库借 `ErlNifEntry`（含 `load`/`reload`/`upgrade`/`unload`、`vm_variant`、`min_erts` 与 `sizeof_ErlNifResourceTypeInit` 校验）导出 `ErlNifFunc` 数组（`name`、`arity`、`fptr`、`flags`） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif.h)。

调用 `erlang:load_nif/2` 时，`erl_nif.c:4896-4940` 经 `beamasm_emit_call_nif()` 把目标 MFA 入口替换为原生跳转 stub。当 `flags == 0` 时，普通调度器直接执行 `(*fptr)(&env, argc, argv)`，此时三道防线同时暂时失效：
- **归约抢占失效**：原生机器码不含 `dec FCALLS` 安全点，无法被 BEAM 抢占，也无法响应 `exit(Pid, kill)` 中断。
- **Thread Progress 纪元停滞**：普通调度器是托管线程，负责高频汇报进度供全节点延迟释放旧代码表、旧迁移路径与中止端口任务；单核卡死会推迟全节点回收。
- **负载压缩唤醒失真**：默认 `+scl true` 依赖活跃核产出 `wakeup_other_reds` 唤醒休眠核；活跃核停产归约会让休眠核持续沉睡。

地址空间层面，动态库与 `beam.smp` 共享同一进程空间，空指针解引用、越界写、双释放或未捕获 C++ 异常会直接触发 `SIGSEGV`/`SIGABRT`，跳过全部 OTP 监督树终止整节点。

### 1.2 1 ms 红线背后的 M/G/1 排队二阶矩爆炸

官方 `erl_nif` 文档建议普通 NIF 在 1 ms 内返回 [[18]](https://www.erlang.org/doc/apps/erts/erl_nif.html)。这一阈值对应排队论中的 Pollaczek-Khinchine 拐点。设单条普通调度器上短交互请求以速率 $`\lambda`$ 泊松到达，每次耗尽 1 个 4000 归约时间片（50 ns/red 下 $`S_{\text{short}} = 0.20\text{ ms}`$），流中混入比例 $`p`$ 的不可抢占长 NIF（时长 $`T_{\text{nif}}`$），服务时间的一阶与二阶矩及均值等待为：

$$
E[S] = (1 - p) S_{\text{short}} + p T_{\text{nif}}, \qquad
E[S^2] = (1 - p) S_{\text{short}}^2 + p T_{\text{nif}}^2, \qquad
E[W_q] = \frac{\lambda \, E[S^2]}{2 (1 - \lambda E[S])}
$$

复算脚本对单核 $`\lambda = 2{,}000\text{ req/s}`$（基线 $`\rho = 0.400`$）、仅 $`p = 1\%`$ 命中普通 NIF 的定量结果如下：

| 普通 NIF 耗时 | 均值服务 $`E[S]`$ | 利用率 $`\rho`$ | 二阶矩 $`E[S^2]`$ | 均值等待 $`E[W_q]`$ | 放大倍数 | 单次积压短请求 |
|---|---|---|---|---|---|---|
| 0 ms（基线） | 0.200 ms | 0.400 | 0.0400 ms² | 0.067 ms | 1.0x | 0 |
| 0.5 ms | 0.203 ms | 0.406 | 0.0421 ms² | 0.071 ms | 1.1x | 1 |
| 1.0 ms | 0.208 ms | 0.416 | 0.0496 ms² | 0.085 ms | 1.3x | 2 |
| 5.0 ms | 0.248 ms | 0.496 | 0.2896 ms² | 0.575 ms | 8.6x | 10 |
| 10.0 ms | 0.298 ms | 0.596 | 1.0396 ms² | 2.573 ms | 38.6x | 20 |
| 20.0 ms | 0.398 ms | 0.796 | 4.0396 ms² | 19.802 ms | 297.0x | 40 |

1.0 ms 恰好是拐点：低于 1 ms 时均值等待仅放大 1.3 倍（0.085 ms）；越过 10 ms 跃至 38.6 倍（2.573 ms）；到 20 ms 冲上 297.0 倍（19.802 ms），单次阻塞锁死 40 个短请求。核定普通 NIF 合规与否的判据为最坏 P99.9 合法输入低于 1 ms，而非均值。

![普通调度器运行长 NIF 会阻塞整核并放大尾延迟](assets/10-dirty-schedulers-nifs-ports/fig-02.svg)

### 1.3 `enif_consume_timeslice` 源码剖析与百分比换算

对源码可控且可按块切分的 CPU 算法，OTP 自 R16（NIF ABI 2.4）提供 `enif_consume_timeslice(env, percent)` 主动申报消耗比例 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif_api_funcs.h)。`erl_nif.c:3341-3360` 完整实现如下 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif.c)：

```c
/* erts/emulator/beam/erl_nif.c:3341-3360 (OTP 29.2) */
int enif_consume_timeslice(ErlNifEnv* env, int percent)
{
    Process *proc;
    Sint reds;
    int sched;

    execution_state(env, &proc, &sched);
    if (sched < 0)
        return 0; /* no-op on dirty scheduler */

    ASSERT(is_proc_bound(env) && percent >= 1 && percent <= 100);
    if (percent < 1) percent = 1;
    else if (percent > 100) percent = 100;

    reds = ((CONTEXT_REDS+99) / 100) * percent;
    BUMP_REDS(proc, reds);
    return ERTS_BIF_REDS_LEFT(proc) == 0;
}
```

三项源码语义直接决定正确性：第一，`execution_state()` 对 Dirty CPU/I/O 返回负编号 `sched < 0`，函数为空操作恒返回 0，若将依赖返回 `1` 让出的循环搬至 Dirty 核将不再切片；第二，`CONTEXT_REDS = 4000` 下 `((4000 + 99) / 100) = 40` 归约/百分点，传入 1%、5%、10%、25%、50%、100% 分别扣减 40、200、400、1000、2000、4000 归约（100、20、10、4、2、1 次耗尽满片）；第三，`BUMP_REDS` 仅扣费并借返回值提示预算耗尽，若 C 代码忽略返回值 `1` 继续循环，调度器仍无法强行切出。

### 1.4 `enif_schedule_nif` 与 `ErtsNativeFunc` 跳板协作让出

当 `enif_consume_timeslice()` 返回 `1` 时，原生代码将迭代游标（优先放进 NIF Resource 避免重复构大结构）交由 `enif_schedule_nif(env, name, 0, next_fp, argc, next_argv)` 并直接返回其结果。底层依托 `erl_nfunc_sched.h/.c` 的 `ErtsNativeFunc` 跳板完成透明让出与续跑 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nfunc_sched.h)[[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nfunc_sched.c)：首片切片时 `erts_nfunc_schedule()` 存档原始 `mfa`/`pc`/`current`/`argv`，递增 `dynlib_refc` 防让出期间模块 purge 卸载动态库，并调 `ERTS_VBUMP_ALL_REDS(c_p)` 虚拟清零预算；接着把续跑 `next_argv` 写入 X 寄存器，将 `trampoline.dfunc` 设为 `execute_nif`、`nep->func` 设为 `next_fp`，置 `freason = TRAP` 与 `c_p->i = &nep->trampoline.call_bif_nif` 返回 `THE_NON_VALUE`；等待重上核期间若触发 GC，`erts_setup_nfunc_rootset()` 自动将 `nep->argv` 纳入根集；再次上核后 `execute_nif()` 调用 `next_fp`，终片完成由 `nfunc_restore()` 恢复 `c_p->current` 并释放 `dynlib_refc`，异常则置 `EXF_RESTORE_NFUNC` 还原原始调用栈。

![协作切片 NIF 在归约耗尽时通过跳板保存上下文让出](assets/10-dirty-schedulers-nifs-ports/fig-03.svg)

以 50 ms CPU 任务、单次跳板切换 1.5 us 复算，切片摊销极低：

| 切片目标粒度 | 50 ms 任务切片数 | 累计跳板切换开销 | 切换开销占比 | 软实时尾延迟保护 |
|---|---|---|---|---|
| 100 us | 500 片 | 748.5 us | 1.47% | 极佳（低于常规 200 us 满片） |
| 250 us | 200 片 | 298.5 us | 0.59% | 优良（贴近 4000 归约时间片） |
| 500 us | 100 片 | 148.5 us | 0.30% | 良好（稳定低于 1 ms 红线） |
| 1000 us | 50 片 | 73.5 us | 0.15% | 临界（触碰 1 ms 上限） |

CouchDB 生态广泛使用的 JSON 解析库 `davisp/jiffy` 即采取此策略 [[24]](https://github.com/davisp/jiffy)：它有意避开 Dirty CPU 池以防与大堆 GC 和加密争锁，改用可调 `{bytes_per_red, N}` 在普通调度器协作让出。在 250–500 us 粒度下，仅付 0.30%–0.59% 开销即可兼得零跨线程移交与完整软实时抢占。

---

## 第 2 章 · Dirty CPU 与 Dirty I/O 隔离池：非托管线程边界、影子进程与排队陷阱

### 2.1 非托管线程边界与两条全局共享 Dirty Run Queue

对无法切片的黑盒同步库（OpenSSL 大参数 PBKDF2/RSA、SQLite 盘读、RocksDB 压缩、闭源 SDK），OTP 20 起默认启用的 Dirty Schedulers 提供两条独立非托管线程池：
- **Dirty CPU 调度器（`ERL_NIF_DIRTY_JOB_CPU_BOUND`）**：`erl_init.c:865-866` 默认总数与在线数等于普通调度器数，可通过 `+SDcpu n1:n2` 或 `+SDPcpu p1:p2` 调整，硬上限 `ERTS_MAX_NO_OF_DIRTY_CPU_SCHEDULERS = 1024` 且不超过普通调度器数 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)[[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)。
- **Dirty I/O 调度器（`ERL_NIF_DIRTY_JOB_IO_BOUND`）**：`erl_init.c:867` 默认固定 10 条，可通过 `+SDio n` 在 `[1, 1024]` 内调整 [[21]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)。

`erl_process.c:8809-8904` 的 `sched_dirty_cpu_thread_func()` 与 `sched_dirty_io_thread_func()` 均在入口调用 `erts_thr_progress_register_unmanaged_thread(&callbacks)`（第 8834、8884 行） [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。归入非托管集意味着长阻塞在 C/内核态时绝不阻滞 Thread Progress 纪元推进。在队列拓扑上，`erl_process.h:1865-1866` 仅为两类脏池各分配一条全局共享 Run Queue：`ERTS_DIRTY_CPU_RUNQ` 与 `ERTS_DIRTY_IO_RUNQ`。毫秒级重任务共用单锁争用极小且天然均衡；若把数微秒级高频短调用误标为 Dirty，所有线程集中撞击单条全局队列锁并叠加跨线程唤醒，吞吐反而退化。

![三类调度器与托管线程边界隔离长阻塞与全局纪元](assets/10-dirty-schedulers-nifs-ports/fig-04.svg)

### 2.2 `erts_call_dirty_nif`、影子进程与终结器回归

Dirty 移交分静态与动态两路：静态标记在加载期（`erl_nif.c:4909-4926`）把普通入口替换为 `static_schedule_dirty_cpu_nif`/`io_nif`，原子置位 `ERTS_PSFLG_DIRTY_CPU_PROC`/`IO_PROC` 并切往对应全局脏队列；动态路由则在普通 NIF 内先判输入大小，大输入再调 `enif_schedule_nif(..., ERL_NIF_DIRTY_JOB_CPU_BOUND, ...)`（亦可借 `enif_thread_type()` 探测当前线程类型）。Dirty 线程经 `erts_dirty_process_main()`（`beam_common.c:61-285`）调用 `erts_call_dirty_nif()`（`erl_nif.c:426-543`） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_common.c)：

```c
/* erts/emulator/beam/erl_nif.c:451-540 核心移交骨架 (OTP 29.2) */
erts_pre_nif(&env, c_p, nep->m, NULL);
env.proc = erts_make_dirty_shadow_proc(esdp, c_p); /* 缓存堆指针至影子进程 */
erts_atomic32_read_band_mb(&c_p->state,
                           ~(ERTS_PSFLG_DIRTY_CPU_PROC | ERTS_PSFLG_DIRTY_IO_PROC));
esdp->current_nif = &env;

erts_proc_unlock(c_p, ERTS_PROC_LOCK_MAIN);        /* 释放真实进程 MAIN 锁 */
result = (*dirty_nif)(&env, codemfa->arity, argv); /* 无主锁运行原生代码 */
erts_proc_lock(c_p, ERTS_PROC_LOCK_MAIN);          /* 返回后重拿 MAIN 锁 */

esdp->current_nif = NULL;
exiting = ERTS_PROC_IS_EXITING(c_p);
if (!exiting) {
    if (env.exception_thrown)
        schedule(&env, dirty_nif_exception, NULL, ...);
    else if (is_value(result))
        schedule(&env, dirty_nif_finalizer, NULL, ...); /* 回归普通调度器 */
}
full_flush_env(&env); /* -> erts_flush_dirty_shadow_proc() 合并 htop/mbuf/off_heap */
```

三项核心不变量支撑了这套无阻塞协议：第一，每条 Dirty 线程预配带 `ERTS_STC_FLG_SHADOW_PROC` 的影子进程，进入 NIF 前 `erts_cache_dirty_shadow_proc()` 快照真实堆边界并释放 `c_p` 的 `MAIN` 锁，使外部普通核仍可非阻塞收发信号与查 `process_info`，执行期间超额分配挂入 `sproc->mbuf`（不在脏线程现场 GC），返回重拿锁后由 `erts_flush_dirty_shadow_proc()` 原子合并 `htop`/`mbuf`/`off_heap`；第二，`erts_dirty_process_main()` 不含完整 BEAM 指令循环，返回或抛异常时分别经 `dirty_nif_finalizer`/`dirty_nif_exception` 送回普通核执行 `nfunc_restore()`；第三，外部发送 `exit(Pid, kill)` 仅置 `ERTS_PSFLG_EXITING`，无法强行中断在途的 `(*dirty_nif)`，挂起、外部 GC 与 `multi_scheduling` 阻塞均需等待其返回。

![Dirty NIF 借影子进程释放主锁并经终结器回归普通核](assets/10-dirty-schedulers-nifs-ports/fig-05.svg)

### 2.3 Dirty CPU 与 Dirty I/O 截然不同的归约计费公式

`beam_common.c:97-171` 对两类脏池采取不同归约结算：Dirty I/O（`start_time < 0`）无论阻塞多久固定计 `esdp->virtual_reds + 1`（1 归约），避免把等待磁盘的进程误报为 CPU 热点；Dirty CPU（`start_time >= 0`）采集单调时钟差交由 `erts_time2reds()`（`erl_process.h:2970-2981`）按 `time *= (CONTEXT_REDS - 1) / 1000 + 1` 换算。源码第 2978 行的旧注释仍停留在 `CONTEXT_REDS = 2000` 时代的「每微秒 2 归约」，但 OTP 29.2 中 `CONTEXT_REDS = 4000`，实际为 4 归约/微秒——1 ms 精确折算 4000 归约（1 个满片）。因此 Dirty CPU 热点可被 `recon:proc_count(reductions, 10)` 直接捕获，而占满 Dirty I/O 的阻塞进程归约几乎静止，需靠 `recon:proc_count(current_function, 20)` 与 `scheduler:utilization/1` 定位。

### 2.4 共享全局队列排队、320 KiB 栈边界与 `DELAY_HALT` 停机护栏

线上使用 Dirty 池高频触及三道隐藏边界：

1. **Dirty CPU 与普通核的物理 CPU 争抢**：默认 `+SDcpu` 等于逻辑核数，满载时 OS 面临 2 倍核数的就绪线程。用 Erlang-C（M/M/c）模型复算 16 核节点（320 req/s × 20 ms，$`a = 6.40\text{ Erlangs}`$）：

| `+SDcpu` 线程数 | 池利用率 $`\rho`$ | 排队概率 $`P(\text{wait})`$ | 均值排队等待 $`E[W_q]`$ | 均值总耗时 $`E[T]`$ | 普通核余量 |
|---|---|---|---|---|---|
| 7 | 0.914 | 75.7% | 25.24 ms | 45.24 ms | 预留 ≥9 核 |
| 8 | 0.800 | 45.8% | 5.72 ms | 25.72 ms | 预留 8 核 |
| 12 | 0.533 | 3.5% | 0.12 ms | 20.12 ms | 峰值最多占 75% |
| 16（默认） | 0.400 | 0.1% | 0.00 ms | 20.00 ms | 突发可打满全机 |

混合节点将 `+SDcpu` 压在核数的 50%–75%（如 16 核配 8–12），既控住重计算排队，又给普通核留出确定算力带。

2. **Dirty I/O 全局队列被慢 RPC 耗尽拖垮全节点文件 I/O**：`prim_file_nif.c:179-195` 中 OTP 标准文件操作全部注册在 `ERL_NIF_DIRTY_JOB_IO_BOUND` [[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_file_nif.c)。默认 `+SDio 10` 下，设日常文件日志负载 600 ops/s × 2 ms（$`a_{\text{file}} = 1.20\text{ Erlangs}`$），当慢外部 RPC 占死 $`k`$ 条槽位时，剩余 $`c_{\text{eff}} = 10 - k`$ 槽位的文件排队迅速失稳：

| 挂死槽位数 $`k`$ | 剩余槽位 $`c_{\text{eff}}`$ | 文件利用率 $`\rho_{\text{eff}}`$ | 文件排队概率 | 均值文件等待 $`E[W_{q,\text{file}}]`$ |
|---|---|---|---|---|
| 0 | 10 | 0.12 | 0.0% | 0.00 ms |
| 6 | 4 | 0.30 | 3.7% | 0.03 ms |
| 8 | 2 | 0.60 | 45.0% | 1.12 ms |
| 9 | 1 | 1.20 | 100.0% | 队列发散（失稳） |
| 10 | 0 | 无穷大 | 100.0% | 全节点文件与日志冻结 |

3. **320 KiB 默认脏线程栈与停机 `atexit` Core Dump**：`erl_init.c:71-73` 中普通核默认栈 128 千词（1,024 KiB），而 Dirty CPU 与 Dirty I/O 仅 40 千词（320 KiB，小 3.2 倍）。2021 年 Elixir Nx / XLA 对接 CUDA/cuDNN 8+ 的 `erlang/otp#4959` 在普通核正常、切 Dirty 后即于 `libcuda.so.1` 发生 `SIGSEGV`，最终经 `+sssdio 1024`（8 MiB）消除栈溢出 [[30]](https://github.com/erlang/otp/issues/4959)。脏线程默认忙等阈值在 `erl_process.c:5809-5810` 为 `short`，容器环境宜配 `+sbwtdcpu none +sbwtdio none`。停机侧，2021 年 `erlang/otp#5325` 暴露 `erlang:halt()` 触发 C++ `atexit` 销毁单例撞上在途 Dirty NIF 引发 core dump [[29]](https://github.com/erlang/otp/issues/5325)；OTP 26（PR `#6370`）令 `{flush, false}` 跳过 `atexit`，并新增 `enif_set_option()`（`erl_nif.c:5496-5559`）提供 `ERL_NIF_OPT_DELAY_HALT`（借 `BLOCK`/`HALTING`/`WAITING` 原子状态机等待在途调用安全返回再停机，`erl_nif.c:470-497`）、`ERL_NIF_OPT_ON_HALT` 与 `ERL_NIF_OPT_ON_UNLOAD_THREAD`。

---

## 第 3 章 · NIF Resource 生命周期与 Port 信号引擎：Magic Binary、Aux 析构与半锁背压

### 3.1 NIF Resource 内存布局：Magic Binary、引用计数与 MSO 绑定

跨调用持有原生句柄（数据库连接、索引、自动机）不可暴露裸指针，ERTS 通过 NIF Resource 将原生块纳入每进程 GC 管理。`erl_nif.h:221-227` 的 `ErlNifResourceTypeInit` 支持四类回调：`dtor`（引用归零析构）、`stop`（`enif_select` 摘除 fd 后关闭）、`down`（`enif_monitor_process` 监控进程退出）与 `dyncall`（跨 NIF 模块经 `enif_dynamic_resource_call()` 类型安全调用）。

查阅 `erl_nif.c:3121-3223`，`enif_alloc_resource(type, data_sz)` 在 `binary_alloc` 上分配带 `NIF_RESOURCE_DTOR` 的堆外 Magic Binary（若注册 `down` 回调则在对齐尾部追加 `ErtsResourceMonitors`），置 `bin->intern.refc = 1` 且 `type->refc` 增 1。所有权遵循三条内存不变量：
- **「1 → 2 → 1」引用计数交接**：`enif_alloc_resource` 令 `refc = 1`（C 侧持有）；`enif_make_resource` 在进程堆建 Magic Ref 并挂入 `MSO(env->proc)` 令 `refc = 2`；C 代码随即调 `enif_release_resource` 降回 1。漏调会导致资源与 `ErlNifResourceType` 永久泄漏。
- **零拷贝只读 Binary 视图**：`enif_make_resource_binary(env, obj, data, size)` 递增同一 Magic Binary 的 `refc` 并包裹 Refc Bitstring 视图（`erts_wrap_refc_bitstring`）；只要衍生 Binary 或 Sub-binary 存活，底层资源便不会析构。
- **外部线程显式护持**：交付后台 OS 线程前调 `enif_keep_resource`，结束后配对 `enif_release_resource`，防止 Erlang 侧提前 GC 触发野指针。

### 3.2 两步延迟析构与 1 号调度器 Aux Work 隐形瓶颈

引用归零时，ERTS 不在可能正持锁的 GC 现场直接跑用户 `dtor`，而是由 `erl_nif.c:2961-2972` 的 `nif_resource_dtor_prologue()` 两步延迟派发：读取 `sched_id = erts_get_scheduler_id()`，若为 `0` 则回落为 `sched_id = 1`，调用 `erts_schedule_misc_aux_work(sched_id, run_resource_dtor, bin)` 并返回 `0`（由 `run_resource_dtor` 末尾再调用 `erts_magic_binary_free`）。

该设计带来两项生产特征：第一，`erts_get_scheduler_id()` 在 Dirty 线程与自建 OS 线程上均返回 `0`，所有非普通核触发的释放都会汇聚到 1 号普通调度器的 Aux Work 队列；第二，`run_resource_dtor()`（第 2974–3030 行）在无进程绑定环境（`pre_nif_noproc`）下同步执行 `type->fn.dtor`，不可让出也不可切脏池——若 `dtor` 执行 `fsync`、重 C++ 容器销毁或等锁，就会钉死 1 号核并制造周期毛刺。稳妥做法是保持 `dtor` 微秒级轻量，重关闭通过 `enif_send` 异步交给专门清理进程在 Dirty I/O 池完成。

若资源挂有 `enif_monitor_process`，`run_resource_dtor()` 先置 `dying` 拆监控树，待 `rmon_refc` 归零后再次进入析构，彻底隔离 `down` 与 `dtor` 并发踩内存。热升级期间新模块以 `ERL_NIF_RT_TAKEOVER` 接管旧类型（`erl_nif.c:2734-2871`）；第 4966 行注释明确警示 `upgrade` 回调执行的 `erts_thr_progress_block()` 不阻停在途 Dirty NIF，需确保结构前向兼容。

![NIF Resource 依托 Magic Binary 计数并在 Aux 延迟析构](assets/10-dirty-schedulers-nifs-ports/fig-06.svg)

### 3.3 Port 控制块、驱动锁与半锁双任务队列

Port 在语义上与 Erlang 进程对称（支持 `link`/`monitor` 与异步信号），区别在于执行 C 驱动回调（`ErlDrvEntry`）或托管外部 OS 进程 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_driver.h)。OTP 29.2 `erl_port.h:41, 146-179` 默认上限 `ERTS_DEFAULT_MAX_PORTS = (1 << 16) = 65536`（可由 `+Q` 调整），控制块 `struct _erl_drv_port` 维护 `sched`、`lock`、`run_queue`、`connected`、`ioq`、`drv_ptr`、`os_pid`、`suspended`、32-bit 原子 `state` 与 `reds`。

Port 多核吞吐由两项设计决定：第一，未声明 `ERL_DRV_FLAG_USE_PORT_LOCKING` 的驱动共享一把 `driver_lock` 彼此互锁，开启该标志（`erl_driver.h:107`、`io.c:342-350`）后各端口置位 `ERTS_PORT_SFLG_PORT_SPECIFIC_LOCK` 持有独立锁实现跨核真并行 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/io.c)；第二，`PortSignals.md` 采用「半锁双队列 + 条件直跑」——发送方先无锁查 `prt->state` 与准备载荷，无积压、非阻塞 `trylock` 成功且未开 `+spp true`（`io.c:90` 默认 `0`）时就地执行保住最低延迟，否则短持任务锁排入公开队列（Public Task Queue）并立刻返回；端口上核时整批搬入无锁私有队列（Private Task Queue）顺序消费，待取消的 I/O 任务原子标为 `ERTS_PT_STATE_ABORTED` 在出队时跳过（`erl_port_task.c:1746-1752`） [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/PortSignals.md)。8 调度器 i7 基准测得单进程与 I/O 争用提速 5%–15%。

### 3.4 Port 归约配额、8 KiB / 4 KiB 滞回背压与 External Port 管线

`erl_port_task.c:1734-1865` 与 `erl_port.h:362-381` 对端口执行施加 4000 归约时间片上限：每次上核从 `ERTS_PORT_REDS_EXECUTE`（1000）起步，每次回调累加操作归约（`INPUT`/`OUTPUT`/`CMD_OUTPUTV`/`CONTROL` 为 40，`CALL`/`TERMINATE` 为 80）与虚拟回调计数 `ERTS_PORT_CALLBACK_VREDS`（200）。以 `ready_input` 为例，每回调计 240 归约，连跑 13 次即达 `1000 + 13 * 240 = 4120 >= 4000` 强制让出；单次回调超时亦上报 `long_schedule`。

背压层面，除驱动主动 `set_busy_port(port, 1)` 将 `command` 及同发送方后续依赖信号转入按发件人索引的 Busy Queue 并挂起发送方外，`erl_port_task.h:96-97` 设 `busy_port_queue` 默认 8192 B 高水位 / 4096 B 低水位（2:1 滞回）防未上核洪泛。调用 `erlang:port_command(Port, Data, [nosuspend])` 可在触及 busy 时立刻返回 `false` 供上层降级。

![Port 半锁双队列与高低水位背压防止信号洪泛锁死](assets/10-dirty-schedulers-nifs-ports/fig-07.svg)

对于 External Port（`open_port({spawn_executable, Path}, Opts)`），`sys_drivers.c` 中的 `spawn_driver` 通过常驻轻量辅助进程 `erl_child_setup` 隔离 `fork()`，避免在多线程大堆的 `beam.smp` 内直接 `fork()` 触发页表停顿与锁死锁 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/unix/sys_drivers.c)[[19]](https://www.erlang.org/doc/system/c_port.html)。`spawn_driver` 在 C 层原生支持 `{packet, 1|2|4}` 长度封帧（`dd->pbuf[4]` 拼半包）与 `exit_status` 退出码。关闭 Port 或 BEAM 终止时 ERTS 仅关闭管道触发子进程 `stdin` EOF 而不发 `SIGKILL`，外部程序需监听 EOF 自退出或由轻量包装器清理进程组以防孤儿残留。

---

## 第 4 章 · 外部扩展全景选型：Port Driver、External Port、NIF、Rustler 与 C Node

### 4.1 跨边界延迟与拷贝成本曲线

五类跨边界路径的开销由「固定切换延迟 + 载荷拷贝/编解码斜率」构成：Normal NIF 借 `enif_inspect_binary` 零拷贝直读（约 0.08 us）；Dirty NIF 零拷贝但付双向线程移交与影子进程锁成本（约 3.50 us）；Linked-in Port Driver 经端口锁与 `ErlIOVec`（约 `1.20 + 0.05 us/KiB`）；External Port 走两次管道系统调用、OS 切换与双向内核拷贝（约 `12.0 + 0.25 us/KiB`）；C Node 经 `erl_interface` 作为隐藏 Erlang 分布节点走环回 TCP 与 ETF 编解码（约 `35.0 + 0.60 us/KiB`） [[20]](https://www.erlang.org/doc/system/cnode.html)。复算脚本给出 64 B 到 1 MiB 往返估算（不含业务耗时）：

| 载荷大小 | Normal NIF | Dirty NIF | Linked-in Port Driver | External Port (Pipe) | C Node (Loopback ETF) |
|---|---|---|---|---|---|
| 64 B | 0.08 us | 3.50 us | 1.20 us | 12.02 us | 35.04 us |
| 1 KiB | 0.08 us | 3.50 us | 1.25 us | 12.25 us | 35.60 us |
| 8 KiB | 0.08 us | 3.50 us | 1.60 us | 14.00 us | 39.80 us |
| 64 KiB | 0.08 us | 3.50 us | 4.40 us | 28.00 us | 73.40 us |
| 1 MiB | 0.08 us | 3.50 us | 52.40 us | 268.00 us | 649.40 us |

拐点直观清晰：业务单次耗时 ≥ 20 ms 时（如 50 ms 转码/OCR 1 MiB 文件），External Port 的 268 us 拷贝仅占 0.53%（C Node 649 us 仅占 1.28%），换来彻底的 OS 故障域隔离与跨机扩展；而高频（数万次/秒）微秒级计算或大块只读二进制扫描则依赖 NIF 零拷贝才能释放吞吐。

### 4.2 Rustler 的真实安全边界：内存安全与调度协作分离

Rustler（`rusterlium/rustler`）借 Rust 编译期所有权把进程内 NIF 的内存安全性提到新高度 [[22]](https://github.com/rusterlium/rustler)：`ResourceArc<T>` 自动配对 `enif_alloc`/`keep`/`release_resource`，`Binary<'a>` 借用检查绑定 `Env<'a>` 杜绝悬垂指针，过程宏用 `std::panic::catch_unwind` 将 Rust panic 安全转为 Erlang 异常，并以 `#[rustler::nif(schedule = "DirtyCpu"|"DirtyIo")]` 声明脏调度。

Discord 2019 年工程复盘展示了 Rustler 的典型甜蜜点 [[23]](https://discord.com/blog/using-rust-to-scale-elixir-for-11-million-concurrent-users)：在支撑 1,100 万并发用户的大频道成员列表中，纯 Elixir `OrderedSet` 在约 25 万成员时写入最坏耗时达 640 us；团队以 Rustler 实现可变分桶 `SortedSet`（每桶默认 500 元素），把 100 万元素插入压至 0.61–3.68 us，远低于 1 ms 红线，无需切片与 Dirty 移交即可常驻普通核。

但两条盲区同样刚性：Rust 内存安全不替代调度协作——未标 Dirty 的长计算仍钉死普通核，在 `DirtyIo` 内调用 Tokio `block_on()` 仍可打满共享 Dirty I/O 池 [[27]](https://github.com/emqx/emqx/issues/19342)；且若 `Cargo.toml` 误配 `panic = "abort"` 或内部经 `unsafe` FFI 调用有缺陷的 C/C++ 库，崩溃依然带走整个 BEAM VM。

### 4.3 独立原生异步线程池 + `enif_send` 与 `enif_select` 的分工

对于高频且涉及外部网络阻塞的原生 SDK，存在两条不占用共享 Dirty I/O 池的无阻塞路径：能获取裸 fd/socket 时，用 `enif_select()` 接入 ERTS 的 `erts_poll`（epoll/kqueue）事件循环（详析见相邻篇 ERL-11）；底层自带独立运行时（如 Tokio / C++ Asio）而不暴露 fd 时，采用「薄普通 NIF + 有界外部异步线程池 + `enif_send`」：

```text
Erlang 调用进程 -> 薄普通 NIF (< 5 us: enif_alloc_env + enif_make_copy 投递有界队列，立即返回 ok)
                -> 独立外部异步线程池 (带硬 RPC 超时执行网络 I/O，脱离 BEAM Dirty I/O 池)
                -> enif_send(NULL, &caller_pid, msg_env, {Ref, Result}) + enif_free_env(msg_env)
```

外部队列设硬上限并在满载时立即返回 `{error, overloaded}` 实施背压；传递 Resource 前调用 `enif_keep_resource` 并在完成或取消时配对 `enif_release_resource`，同时确保 `dtor` 保持轻量以防 1 号核 Aux Work 堆积。

### 4.4 六种方案横向对照矩阵与工程选型决策树

![六种外部扩展方案在延迟、拷贝与故障隔离上的硬权衡](assets/10-dirty-schedulers-nifs-ports/fig-08.svg)

架构评审按「故障域隔离红线 → P99.9 耗时 1 ms 阈值 → 计算密集 vs 外部阻塞」三步逐级定型：

![按耗时、内存安全与阻塞属性逐级锁定外部扩展形态](assets/10-dirty-schedulers-nifs-ports/fig-09.svg)

现代 OTP 29.2 中，NIF 已集齐零拷贝、Resource、Dirty 隔离与 `enif_select`，新项目除维护历史遗留驱动外已少写 Linked-in Port Driver，而是按决策树直接落位到 Rustler/C NIF 或 External Port / C Node。

---

## 第 5 章 · 典型故障与公开事故：锁死普通核、耗尽脏 I/O 池与不可中断 NIF 竞态

### 5.1 【公开事故】Erlang/OTP `crypto` NIF 早返回漏锁致普通调度器死锁（`#8971` / PR `#8979`，2024）

2024 年 10 月，生产用户升级至 OTP 26.2.5.4（`crypto-5.4.2.2`，Ubuntu 24.04 + OpenSSL 3.0.13）后接连发生节点假活：`erlang/otp#8971` 报告 10 worker 的 TLS/WebSocket 应用在建连阶段反复卡死、TCP 全部异常且节点无响应 [[25]](https://github.com/erlang/otp/issues/8971)；同期 `#8961` 报告无 CPU 限额容器有 10%–30% 在启动阶段无限挂死。

对 `beam.smp` 挂载 `gdb` 抓取全线程栈显示，普通调度器 `erts_sched_5` 永久阻塞在 `futex_wait` → `___pthread_mutex_lock` → `erl_drv_mutex_lock` → `curve_algorithms`。根因落在 OTP 26.2.5.4 修改的 `lib/crypto/c_src/algorithms.c` 中 `get_curve_cnt()` 函数（PR `#8979` 修复前） [[26]](https://github.com/erlang/otp/pull/8979)：

```c
/* OTP 26.2.5.4 缺陷路径（lib/crypto/c_src/algorithms.c） */
enif_mutex_lock(mtx_init_curve_types);
if (1 == fips) {
    if (algo_curve_fips_cnt >= 0) return algo_curve_fips_cnt; /* 早返回漏解锁 */
    algo_curve_fips_cnt = init_curves(env, 1);
    cnt = algo_curve_fips_cnt;
} else {
    if (algo_curve_cnt >= 0) return algo_curve_cnt;           /* 早返回漏解锁 */
    algo_curve_cnt = init_curves(env, 0);
    cnt = algo_curve_cnt;
}
enif_mutex_unlock(mtx_init_curve_types);
```

首个并发调用 `crypto:supports(curves)` 的进程完成初始化并解锁后，紧随进入的第二个进程命中早返回分支，带着已持有的互斥锁直接返回 Erlang；此后每个调用该函数的普通调度器 OS 线程都永久睡死在 `futex_wait` 上，4000 归约抢占与 Thread Progress 同步瘫痪。2024 年 11 月 1 日 OTP 26.2.5.5（PR `#8979`）删除早返回分支统一在末尾解锁修复。该事故说明普通核上的轻量 NIF 只要存在一次漏解锁，就会把单函数 bug 放大为整条调度器线程永久失能，C 侧持锁宜采用单出口模式，或由 Rust RAII 守卫在编译期保证释放。

### 5.2 【公开事故】EMQX 6.1.4 Rust `DirtyIo` NIF 阻塞占满共享 Dirty I/O 池（`#19342`，2026）

2026 年 9 月 30 日，`emqx/emqx#19342` 披露了一起共享 Dirty I/O 池饥饿故障 [[27]](https://github.com/emqx/emqx/issues/19342)。在一台运行 EMQX 6.1.4 与 OTP 28（`erts-16.3`，`[ds:2:2:4]`，即 4 条 Dirty I/O 线程）的节点上，下游 Datalayers 数据库疑似不可用期间，`recon:proc_count(message_queue_len, 26)` 快照捕获到 8 个 `datalayers_sock` 进程全部卡在 `datalayers_nif:execute_prepare/3` 或 `execute/2`。

源码追查揭示了两层叠加因素：Datalayers 连接器默认 `pool_size = 8`，其 Rustler 适配器 `datalayers-adapter-erl 0.1.4` 在 `DirtyIo` NIF 中调用 Tokio `RT.block_on()` 阻塞等待 Arrow Flight SQL future，仅设 5 s 建连超时却对已建立连接上的单次 RPC 未设截止期，且 Erlang 侧同步调用用 `infinity` 超时；同期 GreptimeDB Rust NIF（`0.1.12`）同样在 `DirtyIo` 内调用 `runtime.block_on()`，且连接池尺寸直接等于节点的 Dirty I/O 线程数。依照原文口径，快照未附带 crash dump 因此不能单凭快照断定直接 VM 崩溃，但架构传导清晰无误：OTP 标准文件读写 NIF（`prim_file_nif.c`）共用同一条 `ERTS_DIRTY_IO_RUNQ` [[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_file_nif.c)，慢数据库占满全部 4 条槽位即连带拖死全节点文件与日志 I/O。issue 提出的治本方向是将网络 future 迁出 BEAM Dirty I/O 池、在独立异步运行时执行并设硬 RPC 超时后回投消息。

### 5.3 【公开事故】Exqlite 查询超时触发 Dirty NIF 并发关闭 `SIGSEGV`（PR `#218` / `#190`，2022）

2022 年，Elixir SQLite 驱动 `elixir-sqlite/exqlite` 多次收到生产与 Nerves 嵌入式设备报告（`#190` 等）：昂贵查询超过 `DBConnection` 1,000 ms（1 s）检出超时时，设备直接重启、本地复现出 `beam.smp` 段错误退出 [[28]](https://github.com/elixir-sqlite/exqlite/pull/218)。维护者经 `timeout_segfault_test.exs`（1 s 超时、写 1,000 行、5,000 异步任务）稳定复现，PR `#218` 还原了竞态时序：

```text
T0: 客户端进程调用 exqlite_prepare Dirty NIF (sqlite3_prepare_v3)
T1: 磁盘繁忙耗时超过 DBConnection 1000 ms 超时
T2: 连接管理进程收到超时触发 disconnect，在另一条 Dirty 线程调 exqlite_close (sqlite3_close_v2)
T3: 已在途的 exqlite_prepare 无法被 BEAM 超时中断 -> 双线程并发操作同一 sqlite3* -> SQLITE_MISUSE / SIGSEGV
```

PR `#218` 用互斥锁串行化保护原生连接句柄消除了该段错误（后续 v0.43.0 又在关闭前加入调用 `sqlite3_interrupt` 的 `cancel/1`）。该事故印证：Erlang 的超时与 `exit(Pid, kill)` 绝不中断已在 Dirty 线程运行的原生函数，凡多进程或连接池共享的原生句柄都需在 C/Rust 侧用互斥锁或状态机严格隔离操作与关闭。

### 5.4 【示意】16 核高并发网关混跑普通长 NIF 与未隔离 Dirty I/O 的尾延迟与排队算例

以下为按机制构造的示意场景，数字为算例（由 `calc/10.py` 确定性仿真与解析公式复算，固定种子 `20261220`）。

设一台 16 核边缘网关运行 OTP 29.2，默认 16 条普通调度器、16 条 Dirty CPU 与 10 条 Dirty I/O（`+SDio 10`）。节点承受 40,000 req/s（每普通核 2,500 req/s），其中 99.5% 为 0.20 ms 短路由请求，0.5%（全节点 200 req/s）为误放普通核的 15.0 ms 同步压缩 NIF；后台文件与审计日志占 500 ops/s × 2.0 ms（$`a_{\text{file}} = 1.00\text{ Erlang}`$），某插件又将 15 req/s × 600 ms 的远端对象存储同步查询（$`a_{\text{rpc}} = 9.00\text{ Erlangs}`$）塞入共享 Dirty I/O 池。

改造前，普通核利用率仅 0.6850，但 15.0 ms 普通 NIF 将 Pollaczek-Khinchine 均值等待推到 4.622 ms，120,000 次到达离散事件仿真（DES）显示短请求排队 P50 为 0.171 ms、P95 达 18.890 ms、P99 恶化至 28.286 ms、P99.9 达 36.618 ms；同时 Dirty I/O 池总负载 10.0 Erlangs 撞上 `+SDio 10` 饱和线（$`\rho = 1.00`$），日志落盘发散卡死。

实施两项改造——压缩 NIF 迁至 Dirty CPU 并收紧 `+SDcpu 8`（$`a = 3.0\text{ Erlangs}`$，利用率 0.375，排队概率 1.29%，均值等待 0.039 ms），慢远端存储迁至独立外部异步线程池 + `enif_send`（Dirty I/O 仅服务本地日志，利用率 0.100，排队概率 0.000011%）——全盘量化前后对照如下：

| 观测维度 | 改造前（15 ms 普通 NIF + 慢 RPC 进 Dirty I/O） | 改造后（`+SDcpu 8` + 外部异步池 + `enif_send`） | 量化变化 |
|---|---|---|---|
| 普通核利用率 $`\rho`$ | 0.6850 | 0.5000 | 下降 18.50 个百分点 |
| 短请求均值等待（DES） | 3.986 ms | 0.099 ms | 降低 40.3x |
| 短请求 P95 排队等待 | 18.890 ms | 0.406 ms | 降低 46.5x |
| 短请求 P99 排队等待 | 28.286 ms | 0.647 ms | 降低 43.7x |
| 短请求 P99.9 排队等待 | 36.618 ms | 0.971 ms | 降低 37.7x |
| 压缩任务 Dirty CPU 排队 | （混在普通核） | 0.039 ms（$`\rho = 0.375`$） | 独立隔离 |
| Dirty I/O 共享池利用率 | 1.00（饱和发散） | 0.100（零排队） | 恢复稳态 |

---

## 第 6 章 · Runbook：外部扩展上线前审查与线上调度阻塞排查清单

- [ ] **普通 NIF 最坏耗时红线压测**：用边界大输入压测所有 `flags == 0` 的普通 NIF 并开启 `erlang:system_monitor(self(), [{long_schedule, 10}])`；P99.9 超过 1 ms 或出现 `long_schedule` 即改用 `enif_consume_timeslice` + `enif_schedule_nif`（250–500 us 切片）或迁入 Dirty 池。
- [ ] **核查 `enif_consume_timeslice` 未误用于 Dirty 核**：检索同时含 `ERL_NIF_DIRTY_JOB_` 与 `enif_consume_timeslice` 的源码，确认 Dirty NIF 不依赖其返回值（恒为 0）退出循环，需分段让出时改为单调时钟或固定步数计数。
- [ ] **分池观测三类调度器利用率与 Dirty 队列积压**：采样 `scheduler:utilization(1)` 与 `erlang:statistics(run_queue_lengths_all)` 末尾两项；若 `dirty_io` 持续 > 70% 或末尾队列持续 > 0，立即排查慢外部 RPC 占池与本地文件日志延迟。
- [ ] **收敛 `+SDcpu` 配额并关闭容器三类忙等**：重计算混合节点将 `+SDcpu` 设为核数 50%–75%（如 16 核设 8–12）为普通核留余量；CFS 容器限额下统一配 `+sbwt none +sbwtdcpu none +sbwtdio none`。
- [ ] **排查 1 号核异常偏高与 Resource 重析构**：执行 `msacc:start(1000), msacc:print()` 检查各核 `aux` 占比；若仅 1 号核 `aux` > 15% 且远超其余核，排查 Dirty/外部线程释放的 Resource `dtor`，将重关闭改由 `enif_send` 异步交清理进程。
- [ ] **审计 Resource 引用计数与并发关闭锁**：确认每处 `enif_alloc_resource` + `enif_make_resource` 后均配对 `enif_release_resource`（监控 `erlang:memory(binary)` 增长）；多进程共享的原生句柄在原生层用互斥锁串行化业务调用与 `close`，防超时竞态 `SIGSEGV`。
- [ ] **核定 Dirty 线程栈大小防范深栈段错误**：Dirty NIF 链接 GPU、图形或深递归 C++ 库时，检查 `+sssdcpu` / `+sssdio`（默认仅 40 千词 = 320 KiB，较普通核 1 MiB 小 3.2 倍），按压测峰值上调至 `256`–`1024` 千词。
- [ ] **为含全局状态的 C/C++ Dirty NIF 注册停机护栏**：含 `atexit` 单例的 C++ 库在 `load`/`upgrade` 调用 `enif_set_option(env, ERL_NIF_OPT_DELAY_HALT)` 与 `ERL_NIF_OPT_ON_HALT` 并配 `-zhft`，防滚发重启触发 core dump。
- [ ] **审查 C 互斥锁单出口与 Rustler 发布配置**：检查所有 `enif_mutex_lock` 路径无早返回漏解锁；确认 Rustler `Cargo.toml` 未开启 `panic = "abort"` 且 `DirtyIo` 中无无界网络 `block_on()`。
- [ ] **监控 Port 水位、驱动锁粒度与 `busy_port_queue`**：核查 `erlang:system_info(port_count)` / `port_limit`（默认 65,536，超 70% 用 `recon:port_types/0` 查泄漏）；确认自定义驱动开启 `ERL_DRV_FLAG_USE_PORT_LOCKING`，并通过 `erlang:port_info(Port, queue_size)` 监测 8 KiB 高水位挂起。
- [ ] **核查 External Port 封帧与孤儿进程清理**：确认所有 `spawn_executable` 均带 `exit_status` 与 `{packet, 4}`，外部子进程在 `stdin` EOF 后 1 s 内退出或由包装器清理进程组，定期巡检宿主机残留孤儿进程。
- [ ] **固化原生卡死现场取证步骤**：遇到节点假活先执行 `recon:proc_count(current_function, 20)` 锁定原生滞留进程，再用 `gdb -batch -ex "thread apply all bt" -p <PID>` 导出全部 `erts_sched_*` 线程 C 栈排查 `futex_wait` / 阻塞 syscall，必要时发 `SIGUSR1` 生成 `erl_crash.dump`。

---

## 延伸阅读

- **本书相邻篇**：
  - [ERL-09｜调度、抢占与外部边界｜软实时调度器、4000 Reductions 抢占与 Run Queue 负载均衡](./09-scheduler-reductions-preemption.md)
  - [ERL-11｜调度、抢占与外部边界｜分层时间轮、BIF Trapping 让出与 enif_select / socket I/O](./11-timers-bif-trapping-sys-io.md)
  - [ERL-02｜值、进程与邮箱｜Binary 四种内部表示、Sub-binary 视图与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)
  - [ERL-12｜并发存储与内存回收｜每进程分代复制 GC、Fullsweep 触发与 MSO 堆外清单](./12-per-process-gc-generational-mso.md)
  - [ERL-22｜分布式集群与生产诊断｜无侵入生产追踪（Trace Sessions）、msacc、Crash Dump 与在线诊断](./22-tracing-recon-crash-dumps-observer.md)
- **兄弟书对照**：
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（深入理解 Rustler 依赖的所有权、借用检查与 `unsafe` FFI 边界）
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（对照 Go GMP 调度器处理 cgo 与阻塞系统调用时的 `entersyscall` 与 `sysmon` 剥离机制）
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（对照 CPython C 扩展释放 GIL 与 PEP 703 自由线程下的原生内存安全权衡）
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言线上运行时线程池隔离、信号取证与容器配额治理实践）

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_nif.h` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_nif_api_funcs.h` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif_api_funcs.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif_api_funcs.h)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_nif.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nif.c)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_nfunc_sched.h` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nfunc_sched.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nfunc_sched.h)

[5] Erlang/OTP Team. `erts/emulator/beam/erl_nfunc_sched.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nfunc_sched.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_nfunc_sched.c)

[6] Erlang/OTP Team. `erts/emulator/beam/beam_common.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_common.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_common.c)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_process.h` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_process.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)

[9] Erlang/OTP Team. `erts/emulator/beam/erl_init.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)

[10] Erlang/OTP Team. `erts/emulator/beam/erl_port.h` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port.h)

[11] Erlang/OTP Team. `erts/emulator/beam/erl_port_task.h` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port_task.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port_task.h)

[12] Erlang/OTP Team. `erts/emulator/beam/erl_port_task.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port_task.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_port_task.c)

[13] Erlang/OTP Team. `erts/emulator/beam/io.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/io.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/io.c)

[14] Erlang/OTP Team. `erts/emulator/beam/erl_driver.h` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_driver.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_driver.h)

[15] Erlang/OTP Team. `erts/emulator/sys/unix/sys_drivers.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/unix/sys_drivers.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/unix/sys_drivers.c)

[16] Erlang/OTP Team. ERTS Internal Documentation: `PortSignals.md` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/PortSignals.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/PortSignals.md)

[17] Erlang/OTP Team. `erts/emulator/nifs/common/prim_file_nif.c` (OTP-29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_file_nif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_file_nif.c)

[18] Erlang/OTP Team. `erl_nif` C Reference Manual (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_nif.html](https://www.erlang.org/doc/apps/erts/erl_nif.html)

[19] Erlang/OTP Team. Interoperability Tutorial — Ports (`c_port`) (OTP 29.2, 2026) [https://www.erlang.org/doc/system/c_port.html](https://www.erlang.org/doc/system/c_port.html)

[20] Erlang/OTP Team. Interoperability Tutorial — C Nodes (`cnode`) (OTP 29.2, 2026) [https://www.erlang.org/doc/system/cnode.html](https://www.erlang.org/doc/system/cnode.html)

[21] Erlang/OTP Team. `erl` Emulator Command-Line Flags Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_cmd.html](https://www.erlang.org/doc/apps/erts/erl_cmd.html)

[22] Rustler Maintainers. Rustler — Safe Rust bridge for creating Erlang NIF functions (2016–2026) [https://github.com/rusterlium/rustler](https://github.com/rusterlium/rustler)

[23] Matt Nowack (Discord). Using Rust to Scale Elixir for 11 Million Concurrent Users (2019) [https://discord.com/blog/using-rust-to-scale-elixir-for-11-million-concurrent-users](https://discord.com/blog/using-rust-to-scale-elixir-for-11-million-concurrent-users)

[24] Paul Davis. `jiffy` — JSON NIFs for Erlang with Cooperative Yielding (2011–2026) [https://github.com/davisp/jiffy](https://github.com/davisp/jiffy)

[25] Erlang/OTP Issue #8971. Scheduler blocked in a `crypto` NIF (2024) [https://github.com/erlang/otp/issues/8971](https://github.com/erlang/otp/issues/8971)

[26] Sverker Eriksson / Erlang/OTP PR #8979. Fix deadlock race in `crypto:supports(curves)` (2024) [https://github.com/erlang/otp/pull/8979](https://github.com/erlang/otp/pull/8979)

[27] EMQX Issue #19342. Blocking database NIF calls can starve EMQX Dirty I/O schedulers (2026) [https://github.com/emqx/emqx/issues/19342](https://github.com/emqx/emqx/issues/19342)

[28] Exqlite PR #218 (and Issue #190). Fix segfault when database connections timeout (2022) [https://github.com/elixir-sqlite/exqlite/pull/218](https://github.com/elixir-sqlite/exqlite/pull/218)

[29] Erlang/OTP Issue #5325 (and PR #6370). `erts` halt may crash the emulator when dirty NIFs are still running (2021–2022) [https://github.com/erlang/otp/issues/5325](https://github.com/erlang/otp/issues/5325)

[30] Erlang/OTP Issue #4959. Segmentation Fault in interaction between cuDNN and Dirty NIF (2021) [https://github.com/erlang/otp/issues/4959](https://github.com/erlang/otp/issues/4959)

---

上一篇：[ERL-09｜调度、抢占与外部边界｜软实时调度器、4000 Reductions 抢占与 Run Queue 负载均衡](./09-scheduler-reductions-preemption.md) · [目录](./README.md) · 下一篇：[ERL-11｜调度、抢占与外部边界｜分层时间轮、BIF Trapping 让出与 enif_select / socket I/O](./11-timers-bif-trapping-sys-io.md)
