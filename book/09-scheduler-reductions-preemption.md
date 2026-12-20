# ERL-09｜调度、抢占与外部边界｜软实时调度器、4000 Reductions 抢占与 Run Queue 负载均衡

> **一句话**：BEAM 用每函数调用两指令递减 4000 归约（Reduction）替代硬件时钟中断，配合每核缓存行对齐 Run Queue、32-bit 原子状态机与无锁迁移路径，在百万轻量进程并发下守住亚毫秒级软实时抢占上界。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的 M:N 调度器骨架、BeamAsm 寄存器归约计数、四级优先级防饥饿机制、`check_balance()` 整数算术均衡、工作窃取与休眠自旋参数（`+sbwt`/`+swt`/`+sbt`/`+scl`/`+sub`/`+sfwi`/`+IOs`）逐层拆到源码行级，帮助排查「`top` CPU 偏高而真实负载很低」「高优先级进程饿死普通请求」「容器配额下 CFS 冻结或单核退化」三类线上顽疾。
>
> 使用方式：可顺读建立从单进程时间片到全节点跨核均衡的完整模型，也可直接对照末节 Runbook 排查线上调度器异常。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（4000 归约抢占替代时钟中断）**：OTP 29.2 在 `erl_vm.h` 将单次时间片固定为 `CONTEXT_REDS = 4000` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)。BeamAsm JIT 把剩余归约常驻在硬件寄存器（x86-64 `r14d`、ARM64 `w22`），函数入口与返回仅需两条原生指令递减检测。按 50 ns/red 估算，满片约 200 us，1.0 us 用户态切换占比仅 0.50%。
- **结论 2（严格抢占与 8:1 共享轮转）**：每核运行队列用 3 条物理链表承载 4 级优先级：`max` 与 `high` 各自独立，凭 `qmask & -qmask` 严格抢占低级队列且无优先级继承；`low` 与 `normal` 共用 `prio[PRIORITY_NORMAL]` 链表，入队置 `schedule_count = RESCHEDULE_LOW`（8），到达队头递减并回插队尾 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)。1 个 `normal` 与 1 个 `low` 混跑时，单进程时间片占比严格为 88.89% 对 11.11%（8.00x）。
- **结论 3（周期均衡 + 被动窃取双轨协作）**：每累计 8,000,000 归约（`2000 * CONTEXT_REDS`），单个调度器执行 `check_balance()` 计算可用度 `avail` 与迁移上限 `migration_limit`，写入新块原子发布到 `erts_migration_paths`，旧块由 Thread Progress 延迟回收，零全局读锁 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ProcessManagementOptimizations.md)。队列变空时，`try_steal_task()` 按「非活跃 → 活跃 → 争用重试」顺序批量窃取一半进程（封顶 100 个）。
- **结论 4（忙等自旋是容器 CFS 限额的首要调优项）**：默认 `+sbwt medium` 让空闲普通调度器自旋 10,000 轮再休眠。StressGrid 在 AWS `c5.9xlarge` 上用 `msacc` 测得调度器 56% 时间耗在 `busy_wait`、仅 12% 在 `emulator` [[27]](https://stressgrid.com/blog/beam_cpu_usage/)；RabbitMQ 官方与 EMQX 5.8.8（PR `#15539`）均默认关闭三类忙等（`+sbwt none +sbwtdcpu none +sbwtdio none`） [[28]](https://www.rabbitmq.com/docs/runtime)[[29]](https://github.com/emqx/emqx/pull/15539)。
- **结论 5（调度器崩塌与容器退化源于反馈环断裂）**：默认负载压缩 `+scl true` 依赖活跃核产出 `wakeup_other_reds` 跨过 `+swt` 阈值唤醒休眠核 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)；长耗时 NIF/BIF 阻塞活跃核会令休眠核沉睡不醒 [[22]](https://github.com/slfritchie/nifwait)。而在容器侧，cgroup `cpu_quota` 误判会把 `schedulers_online` 压至 1，迫使多核节点退化为单核串行 [[25]](https://github.com/erlang/otp/issues/8450)。

从四维视角看，本篇在结构上解剖 `ErtsAlignedRunQueue`、`ErtsMigrationPaths` 与 32-bit `p->state` 原子位图；在时序上追踪 4000 归约时间片切换与空闲核自旋、休眠、跨核唤醒链条；在成本上量化切换摊销、消息拷贝扣费、`normal`/`low` 配额比与高优挤占下的尾延迟放大；在演进上回溯 BEAM 从单线程解释器、R11B 单全局锁 SMP、R13B 每核队列到 R16B–OTP 29.2 无锁路径、Dirty 隔离与容器配额感知的四代变迁。

![BEAM 调度器四代演进：从单核协作到每核无锁均衡](assets/09-scheduler-reductions-preemption/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 百万进程如何映射到 OS 线程且不撞锁？ | `ErtsAlignedRunQueue`、32-bit `p->state` 延迟剔除、`proxy_p` | `erlang:system_info(schedulers_online)` |
| 第 2 章 | BEAM 凭什么不用时钟中断也能控住尾延迟？ | `CONTEXT_REDS = 4000`、BeamAsm `FCALLS`、`virtual_reds` | `erlang:process_info(Pid, reductions)` |
| 第 3 章 | 高优先级为何饿死普通请求？队列如何跨核搬运？ | `RESCHEDULE_LOW = 8`、`check_balance()`、`try_steal_task()` | `erlang:statistics(run_queue_lengths_all)` |
| 第 4 章 | `top` CPU 偏高而负载低为何发生？容器怎么配参数？ | `+sbwt` 自旋、`+swt` 唤醒计数、`+sbt` CPU 拓扑绑定 | `scheduler:utilization/1`、`msacc:print/1` |
| 第 5 章 | 调度器崩塌、内联轮询饥饿与配额退化如何发生？ | Basho Riak、RabbitMQ `#4759`、Docker `#8450` + 16 核算例 | `erlang:system_monitor/2`（`long_schedule`） |
| 第 6 章 | 上线前与故障中按什么阈值逐项排雷？ | 12 项量化核查与灰度回滚基线 | `recon` / `scheduler` / `msacc` / `cpu.stat` |

---

## 第 1 章 · M:N 调度器骨架与进程状态机：从 `struct process` 到 32-bit 原子位标志

### 1.1 软实时目标、M:N 线程模型与托管线程边界

BEAM 对「软实时（Soft Real-Time）」的工程目标在于：在数十万至数百万并发进程同场运行时，避免任何计算密集任务长期霸占 CPU，让就绪的短交互进程（心跳、信令、RPC 应答）都能在可预期的时间窗口内获得执行权，区别于微秒级硬实时截止期 [[20]](https://github.com/happi/theBeamBook)。OS 内核线程因栈开销与内核态切换成本难以支撑百万实体，BEAM 因此采用 M:N 用户态调度模型：将 $`M`$ 个轻量级 Erlang 进程（最小堆栈初始仅 `H_DEFAULT_SIZE = 233` 词）多路复用到 $`N`$ 个 OS 级普通调度器线程上。

在 OTP 29.2 中，普通调度器、Dirty CPU 与 Dirty I/O 调度器的理论上限均为 `ERTS_MAX_NO_OF_SCHEDULERS = 1024`。启动时 ERTS 读取宿主机逻辑核数与容器 cgroup `cpu_quota`，取较小值作为 `schedulers_online`，可通过 `+S Schedulers:SchedulersOnline` 与 `+SP` 显式覆写 [[17]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)。

```text
ERTS 线程边界（OTP 29.2, erts_thr_progress_init）
├─ Managed Threads（托管，推进 Thread Progress 全局纪元）
│  ├─ Normal Schedulers [1..N]  默认 min(逻辑核数, cpu_quota), 上限 1024
│  ├─ Aux Work Threads          延迟释放、定时器清理、迁移路径回收
│  ├─ Sys Msg Dispatcher        系统监控与 trace 消息分发
│  └─ I/O Poll Threads (+IOt)   epoll / kqueue 内核事件轮询
└─ Unmanaged Threads（非托管，允许长阻塞，不阻挡全局纪元）
   ├─ Dirty CPU Schedulers (+SDcpu, 默认 N, 上限 1024)
   ├─ Dirty I/O Schedulers (+SDio,  默认 10, 上限 1024)
   └─ Async Thread Pool    (+A,     旧版驱动异步线程池)
```

`erl_init.c` 中的 `erts_thr_progress_init()` 划定了「托管线程」与「非托管线程」边界。托管线程保证高频回到安全点调用 `erts_thr_progress_update()` 报告进度，使 ERTS 无需使用容易引发缓存行乒乓的引用计数，即可确认所有托管线程何时放手旧版只读数据结构（如旧版 `ErtsMigrationPaths` 与代码表） [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ThreadProgress.md)。Dirty 调度器与异步线程池可能长阻塞在 C 调用中，故归入非托管集以防拖死全节点延迟回收。

### 1.2 缓存行对齐的 `ErtsRunQueue` 与热区字段布局

R11B（2006 年）初代 SMP 所有调度器共用一把全局 Run Queue 锁，8 核以上很快遭遇锁争用瓶颈；R13B（2009 年）拆分为每调度器独占 `ErtsRunQueue` [[20]](https://github.com/happi/theBeamBook)。OTP 29.2 将数组元素包装为 `ErtsAlignedRunQueue`，按 `ERTS_ALC_CACHE_LINE_ALIGN_SIZE(sizeof(ErtsRunQueue))` 对齐缓存行消除伪共享，并把跨核窃取热字段集中在结构体头部（`erl_process.h:472–518`）：

```c
/* erts/emulator/beam/erl_process.h (OTP 29.2) */
struct ErtsRunQueue_ {
    erts_mtx_t mtx;
    erts_atomic32_t flags;

    struct {
        ErtsRunQueueInfo prio_info[ERTS_NO_PROC_PRIO_LEVELS]; /* 4 级统计 */
        /* low 与 normal 共用同一物理队列 prio[PRIORITY_NORMAL] */
        ErtsRunPrioQueue prio[ERTS_NO_PROC_PRIO_LEVELS - 1];  /* 3 条链表 */
        Uint context_switches;
        Uint reductions;
    } procs;

    erts_aint32_t max_len;
    erts_atomic32_t len;
    /* 以上热字段供跨核 work stealing 高频读取，集中排布提升缓存局部性 */

    int ix;
    ErtsSchedulerSleepList sleepers;
    ErtsSchedulerData *scheduler;
    int waiting, woken, check_balance_reds;
    int full_reds_history_sum;
    int full_reds_history[ERTS_FULL_REDS_HISTORY_SIZE]; /* 7 槽位历史 */
    int out_of_work_count, wakeup_other, wakeup_other_reds;
    /* ... misc / ports / sched_util ... */
};
```

与之呼应，`struct process`（`erl_process.h:1050–1175`）把 BeamAsm JIT 热字段置顶：`htop`、`stop`、`freason`、`fvalue`、`fcalls`（剩余归约数，32-bit 有符号整数）、`flags` 紧密排布；随后为 `schedule_count`、`arity`、`def_arg_reg[6]`（其中 `def_arg_reg[5]` 暂存切入预算 `REDS_IN`）、`i`（程序计数器）、`reds`、`next`（单链表后继指针）、`state`（32-bit 原子状态字）、`scheduler_data` 与 `run_queue`（最低位 `ERTS_RUNQ_BOUND_FLAG` 标记队列绑定）。

### 1.3 32-bit 原子状态机 `p->state`：延迟剔除与代理进程 `proxy_p`

早期 SMP 将进程状态分散在 5 个 32-bit 字段和 1 个指针字段里，统一受 `status` 锁保护；唤醒或跨核迁移需同时持有进程锁与双队列锁，空闲核扎堆窃取时锁争用严重 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ProcessManagementOptimizations.md)。OTP 将所有调度决策状态压进单个 32-bit 原子字 `p->state`（`erl_process.h:1231–1311`）：

- **低 6 位（3 组 2-bit 优先级）**：`ACT_PRIO`（当前生效优先级，可因系统任务临时抬升）、`USR_PRIO`（用户设定优先级）与 `PRQ_PRIO`（实际所在队列优先级）。
- **第 6–9 位（4-bit 队列掩码）**：`ERTS_PSFLG_IN_PRQ_MAX`/`HIGH`/`NORMAL`/`LOW`，标记进程正位于哪些优先级队列。
- **第 10–20 位（核心标志）**：`FREE`、`EXITING`、`MSG_SIG_IN_Q`、`ACTIVE`、`IN_RUNQ`、`RUNNING`、`SUSPENDED`、`GC`（第 10–17 位）及 `SYS_TASKS`、`NMSG_SIG_IN_Q`、`ACTIVE_SYS`（第 18–20 位）。

![进程原子状态流转：延迟剔除与代理槽消除双锁争用](assets/09-scheduler-reductions-preemption/fig-02.svg)

这套状态机带来两项关键取舍：

1. **放弃无锁队列，保留「每队列一锁 + 延迟剔除（Lazy Unlink）」**：OTP 团队实测完全无锁（lock-free）Run Queue 性能反而弱于每队列一锁，但保留了无锁原型逼出的延迟剔除策略。挂起已在队列中的进程时，不再锁队列摘链，仅原子置位 `ERTS_PSFLG_SUSPENDED`；待 `erts_schedule()` 出队做 CAS 检查（`erl_process.c:10068–10175`）时，若 `run_process` 为假则直接丢弃跳过，若期间已恢复则直接运行。此举省去了双向链表前驱指针，结合无锁迁移路径后在 Intel i7 八调度器 `chameneosredux` 基准中提速 25%–35% [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ProcessManagementOptimizations.md)。
2. **用轻量代理 `proxy_p` 承接入队后升优先级**：当 `normal` 队列中的进程（已置 `IN_RUNQ`）被提升到 `high` 或收到高优系统任务时，ERTS 不去摘除旧链表节点，而是分配带 `ERTS_PSFLG_PROXY` 标志、指向 `real_proc` 的代理节点排入高优队列。高优队列先出队并 CAS 抢得 `RUNNING`，执行完毕调 `free_proxy_proc()` 释放代理；后续 `normal` 队列遇到真 PCB 时若无需运行则顺手跳过。

![每核运行队列四级槽位：低优进程与普通队列共享轮转](assets/09-scheduler-reductions-preemption/fig-03.svg)

---

## 第 2 章 · 4000 Reductions 抢占引擎：BeamAsm 寄存器计数、虚拟归约与成本模型

### 2.1 为什么用归约计数替代硬件时钟中断

主流运行时的协程抢占主要分三条路径：纯协作式让出（如 Rust async，遗漏 `.await` 即阻塞工作线程）、基于 OS 信号的异步抢占（如 Go 1.14+ `SIGURG`，需维护异步栈安全点表），以及 BEAM 沿用至今的指令流内联归约计数（Reduction-based Preemption）。

在 BEAM 中，每次调度上核的进程领到固定预算 `CONTEXT_REDS = 4000`（`erl_vm.h:53`） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)。一次函数调用、尾递归跳转、返回或轻量 BIF 约消耗 1 归约。放弃时钟中断换来三项硬收益：

- **天然对齐安全点**：检测点只落在函数入口、返回与 BIF 边界，存活寄存器数 `arity` 精确已知，每进程 GC 与热代码切版可无缝接入。
- **确定性热点归因**：同一纯函数输入消费的归约数恒定，线上通过 `erlang:process_info(Pid, reductions)` 即可按增速锁定 CPU 热点进程 [[18]](https://www.erlang.org/doc/apps/erts/erlang.html)[[21]](https://www.erlang-in-anger.com/)。
- **两指令零访存快路径**：BeamAsm JIT 把 `FCALLS` 锁死在专用寄存器——x86-64 为 `r14d`（`jit/x86/beam_asm.hpp:127`），ARM64 为 `w22`（`jit/arm/beam_asm.hpp:87`） [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp)[[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp)。

在函数入口 `emit_i_test_yield()`（`jit/x86/instr_common.cpp:3236–3237`）与返回 `emit_dispatch_return()`（`jit/x86/instr_call.cpp:70–71`）中，x86-64 后端各仅生成两条指令 [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_common.cpp)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_call.cpp)：

```cpp
/* erts/emulator/beam/jit/x86/instr_common.cpp (OTP 29.2) */
a.dec(FCALLS);
a.long_().jle(resolve_fragment(ga->get_i_test_yield_shared()));

/* erts/emulator/beam/jit/x86/instr_call.cpp (OTP 29.2) */
a.dec(FCALLS);
a.jl(resolve_fragment(ga->get_dispatch_return()));
```

ARM64 对应 `subs w22, w22, #1` 与 `b.le`/`b.mi`。在 3,999 次不跳转的常规路径上，分支预测准确率达 $`3999 / 4000 = 99.975\%`$。`instr_call.cpp:68` 注释说明该检测有意保留在模块代码内联而非抽到共享片段，以免在 `dialyzer` 等调用密集负载上引入性能回退 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_call.cpp)。

### 2.2 一次 4000 归约时间片的完整生命周期

当 `FCALLS` 归零或转负时，控制流沿固定接力链返回 `erts_schedule()`：

1. **保存恢复点**：`emit_i_test_yield_shared()` 由返回地址反推 `ErtsCodeMFA`，将 `p->current`、`p->arity` 与 `p->i` 写入 PCB，跳入 `context_switch_simplified_local`（`jit/x86/process_main.cpp:140–205`） [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/process_main.cpp)。
2. **结算本片归约并换出寄存器**：读取 `p->def_arg_reg[5]` 暂存的 `REDS_IN`，计算 `reds_used = REDS_IN - FCALLS`，调用 `copy_out_registers()` 把存活的 `arity` 个 X 寄存器保存回 PCB（`arity <= 6` 直接落在内联 `def_arg_reg`）。
3. **成本下限修正**：回到 `erts_schedule(NULL, p, calls)`（`erl_process.c:9678–9688`），计算真实归约 `actual_reds = calls - esdp->virtual_reds`；若 `reds < ERTS_PROC_MIN_CONTEXT_SWITCH_REDS_COST`（`CONTEXT_REDS / 10 = 400`），则把用于负载均衡计费的 `reds` 抬升至 400 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。这样即便进程刚跑 20 个归约就因 `receive` 让出，其真实切换与锁成本仍会反映在 `check_balance_reds` 与队列算力统计中。
4. **回队与派发**：`schedule_out_process()` 清除 `RUNNING` 位，入队前无锁探测跨核迁出，回插队尾；调度器顺次处理定时器、周期均衡、Aux Work 与 Port 任务后，出队下一个进程赋 `p->fcalls = reds` 切入执行。

![4000 归约抢占时序：两指令递减触发寄存器换出入队](assets/09-scheduler-reductions-preemption/fig-04.svg)

### 2.3 非函数调用扣费与 `virtual_reds` 的隔离设计

为防大消息拷贝、信号风暴或 GC 绕过函数调用计数锁死单核，OTP 29.2 在核心运行时路径同步嵌入归约扣减：

- **消息发送深拷贝**（`erl_message.h:35`、`erl_message.c:881–886`）：非调试构建定义 `ERTS_MSG_COPY_WORDS_PER_REDUCTION = 64`。拷贝超过 64 词的消息按 `msize / 64` 扣减发送方归约，单次封顶 `CONTEXT_REDS`（4000） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)[[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.c)。64-bit 平台上（8 B/词），发送 256,000 词（2,048,000 字节，约 1.95 MiB）非堆外消息即一次打光整片预算。
- **信号入队预算封顶**（`erl_proc_sig_queue.h:284`、`erl_process.c:10343`）：活跃进程上核前处理外信号队列的偏好上限为 `ERTS_SIG_HANDLE_REDS_MAX_PREFERED = CONTEXT_REDS / 40 = 100` 归约（占时间片 2.5%），防止密集入站信号饿死进程自身代码推进 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h)。
- **GC 与 BIF Trapping**：进程触发 GC 时 `erl_gc.c` 按拷贝词数扣减归约；长耗时 BIF（`lists:reverse/2`、`term_to_binary/1` 等）按批扣费并在耗尽时调用 `BUMP_ALL_REDS` 保存游标让出（详见相邻篇 ERL-11）。
- **虚拟归约 `esdp->virtual_reds`**：需要强制进程立刻让出（如背压惩罚或信号处理让出）时，运行时调用 `ERTS_VBUMP_REDS` 扣光 `fcalls` 并把差额记入 `virtual_reds`；`erts_schedule()` 结算 `actual_reds = calls - esdp->virtual_reds` 时剔除这段虚拟扣费，避免虚增进程归约或误导 `check_balance()` 高估该核真实吞吐。

### 2.4 时间片时长与切换开销的量化模型

单次 4000 归约时间片对应的墙钟时长取决于代码的每归约耗时 $`t_{\text{red}}`$。设单次用户态上下文切换耗时 $`t_{\text{ctx}} = 1.0\ \mu\text{s}`$，切换摊销占比为：

$$
\eta_{\text{switch}} = \frac{t_{\text{ctx}}}{R \cdot t_{\text{red}} + t_{\text{ctx}}}
$$

由复算脚本计算不同负载形态下的满片时长与切换开销对照如下：

| 单归约耗时 | 4000 归约满片时长 | 满片切换占比（1.0 us/次） | 400 归约早让出切换占比 | 典型负载形态 |
|---|---|---|---|---|
| 10 ns/red | 40.0 us | 2.44% | 20.00% | 极紧纯计算尾递归循环 |
| 50 ns/red | 200.0 us | 0.50% | 4.76% | 常规网关 / RPC / 路由服务 |
| 100 ns/red | 400.0 us | 0.25% | 2.44% | 含 ETS 读写与编解码业务 |
| 250 ns/red | 1000.0 us（1.0 ms） | 0.10% | 0.99% | 重分配与高频 Minor GC 业务 |

在 50 ns/red 的典型业务下，4000 归约恰将满片定格在 200.0 us、切换开销压到 0.50%。若单核排着 25 个长计算请求（各需 12,000 归约 = 600 us），新到达队尾的短交互请求只需等待 $`25 \times 200\ \mu\text{s} = 5.00\text{ ms}`$ 即可首次上核，相比无抢占 FIFO 的 15.00 ms 缩短为三分之一。而若进程每 400 归约便提前阻塞，10 ns/red 负载下切换占比跳升至 20.00%，印证了 `ERTS_PROC_MIN_CONTEXT_SWITCH_REDS_COST = 400` 计费下限的合理性。

---

## 第 3 章 · 四级优先级队列、Run Queue 负载均衡与工作窃取

### 3.1 `max` / `high` / `normal` / `low` 五维位图与 8:1 共享轮转

每条 `ErtsRunQueue` 的 `flags` 最低 5 bit 构成就绪位图：`MAX_BIT`（0）、`HIGH_BIT`（1）、`NORMAL_BIT`（2）、`LOW_BIT`（3）与 `PORT_BIT`（4）。在 `erts_schedule()` 选进程前（`erl_process.c:9984–10024`），若 `PORT_BIT` 置位会先执行一次 `erts_port_task_execute()`，随后按位图最低位筛选进程 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)：

```c
/* erts/emulator/beam/erl_process.c:9998-10024 (OTP 29.2) */
flags = ERTS_RUNQ_FLGS_GET_NOB(rq);
qmask = (int) (flags & ERTS_RUNQ_FLGS_PROCS_QMASK);
qbit = qmask & -qmask; /* 最低有效位: MAX(0) < HIGH(1) < NORMAL(2) < LOW(3) */
switch (qbit) {
case MAX_BIT:    prio_q = PRIORITY_MAX; break;
case HIGH_BIT:   prio_q = PRIORITY_HIGH; break;
case NORMAL_BIT:
case LOW_BIT:
    prio_q = PRIORITY_NORMAL;
    if (check_requeue_process(rq, PRIORITY_NORMAL))
        goto pick_next_process;
    break;
}
p = dequeue_process(rq, prio_q, &state);
```

该实现确立了两条线上高频踩坑的语义：

- **`max` 与 `high` 绝对抢占且无优先级继承**：只要本核 `prio[PRIORITY_MAX]` 或 `prio[PRIORITY_HIGH]` 非空，`normal`/`low` 队列不会分到任何一轮时间片。官方文档声明 `max` 仅供 ERTS 内部使用 [[18]](https://www.erlang.org/doc/apps/erts/erlang.html)。由于 BEAM 不提供优先级继承，当 `high` 进程同步 `gen_server:call` 等待 `normal` 进程、而同核又挤满其他 `high` 进程时，就会陷入优先级反转。
- **`low` 与 `normal` 共用物理队列，精确 8:1 防饥饿**：`enqueue_process()`（`erl_process.c:3962–3970`）把 `low` 进程插进 `prio[PRIORITY_NORMAL]` 并置 `p->schedule_count = RESCHEDULE_LOW`（8）；每次抵达队头，`check_requeue_process()` 检查 `--p->schedule_count > 0 && p != rpq->last`，为真即转入队尾重新挑选。结果是每个 `low` 进程轮转 7 次后在第 8 轮必定执行，而队列仅剩它自己时立即执行、零空转。

按 `erl_process.c` 逻辑逐轮模拟稳态配额（见复算脚本）：

| 队列组合（`normal`, `low`） | `normal` 总占比（单进程） | `low` 总占比（单进程） | 单进程时间片比 | 说明 |
|---|---|---|---|---|
| （1, 1） | 88.89%（88.89%） | 11.11%（11.11%） | 8.00x | `low` 稳态保底 1/9 算力 |
| （4, 4） | 88.89%（22.22%） | 11.11%（2.78%） | 8.00x | 总比值保持 8:1 |
| （8, 2） | 96.97%（12.12%） | 3.03%（1.52%） | 8.00x | 满足 $`8 N_{\text{norm}} / (8 N_{\text{norm}} + N_{\text{low}})`$ |
| （0, 1） | 0.00%（—） | 100.00%（100.00%） | — | `p != rpq->last` 为假，0 次重排直接跑 |
| （0, 2） | 0.00%（—） | 100.00%（50.00%） | — | 双 `low` 均分，每次运行前仍各转 7 次 |

### 3.2 周期负载均衡 `check_balance()`：从 `avail` 衰减到无锁迁移路径

跨核均衡由 `check_balance()`（`erl_process.c:4894–5473`）按归约节拍驱动。每条队列倒计时 `check_balance_reds` 初值为半周期 `ERTS_RUNQ_CALL_CHECK_BALANCE_REDS = 4,000,000`，整周期为 `ERTS_RUNQ_CHECK_BALANCE_REDS_PER_SCHED = 2000 * CONTEXT_REDS = 8,000,000` 归约（50 ns/red 下约 400.0 ms）。首个归零的核用原子交换 `balance_info.checking_balance` 拿到唯一执行权：

- **半周期快照（`halftime == 1`）**：遍历各队列，对当前 `waiting` 的核置 `ERTS_RUNQ_FLG_HALFTIME_OUT_OF_WORK` 标记并重置倒计时 4,000,000 返回，用以识别持续缺活的调度器。
- **整周期重算（`halftime == 0`）**：
  1. **采集与高优扣除 `avail`**：逐核短暂加锁读取 5 个优先级（4 进程优先级 + Port）的 `max_len`、`reds` 及 7 槽位历史归约和（加上本次样本右移 `ERTS_FULL_REDS_HISTORY_AVG_SHFT = 3` 求 8 窗口平滑算力均值 `full_reds`）。对未缺活的满载核，从进程总归约 `procreds` 中逐级减去更高优先级（`max`/`high`）消耗 `xreds`，计算低级队列可用度：

$$
\text{avail}_{q,p} = \left\lfloor \frac{100 \cdot (\text{procreds}_q - \text{xreds}_{q,p})}{\text{procreds}_q} \right\rfloor
$$

  若 `procreds == xreds` 则 `avail = 0`（随后触发强制撤离 `ERTS_RUNQ_FLG_EVACUATE`）；随后再乘以 `full_reds * full_scheds / full_scheds_reds` 做跨核相对算力归一化。
  2. **加权均值与迁移上限**：按整数向上取整算出期望队列长度 `avg_max_len = (100 * sum_max_len - 1) / sum_avail + 1`，再求各核上限 `migration_limit = (avg_max_len * avail - 1) / 100 + 1`（`erl_process.c:5190–5212`）。
  3. **排序配对与无锁发布**：按超载差值 `len_diff = max_len - migration_limit` 调用 `qsort()` 升序排列，头尾两两配对置 `EMIGRATE`（迁出）与 `IMMIGRATE`（迁入）；新路径写入预分配池（`ERTS_PRE_ALLOCED_MPATHS = 8`）的空闲 `ErtsMigrationPaths` 块并原子替换全局指针 `erts_migration_paths`，旧块经 `retire_mpaths()` 交由 Thread Progress 在所有托管线程推进纪元后安全复用。

以 4 核（S0–S3）满载 8,000,000 归约算例验证该整数算术：若 S0 被 `high` 吃掉 6,000,000 归约、`normal` 仅跑 2,000,000 归约且 `max_len = 24`，S1 `normal` `max_len = 20`，S2 与 S3 各 `max_len = 4`。则 4 核 `normal` 可用度分别为 25、100、100、100（`sum_avail = 325`、`sum_max_len = 52`），`avg_max_len = 16`。S0 的 `migration_limit` 被压低至 4（`diff = +20`），S1 为 16（`diff = +4`），S2 与 S3 为 16（`diff = -12`）；最终配对出 `S0 -> S2`（上限 4/16）与 `S1 -> S3`（上限 16/16）。

### 3.3 三条迁移通道、工作窃取与三种均衡策略（`+scl` / `+sub`）

迁移路径生效后，三条通道协同拉平跨核负载：

- **主动迁出（Emigration）**：入队前先无锁调用 `erts_check_emigration_need()`（`erl_process.h:2486–2549`）。若触发 `EVACUATE`、`INACTIVE` 或本核 `len > limit.here` 且对端 `other_len < limit.other`，直接原子改挂进程并仅锁目标队列插入。
- **主动迁入（Immigration）**：`erts_schedule()` 顶部发现本核置有 `IMMIGRATE` 时调用 `immigrate()` 主动从配对重核拉取进程。
- **被动工作窃取（Work Stealing）**：队列变空时立即调用 `try_steal_task()`（`erl_process.c:4640–4715`）：先扫 `INACTIVE` 队列抽干残留，再环形扫活跃队列；探测目标锁使用非阻塞 `erts_mtx_trylock()`，遇 `EBUSY` 先压入 `contended_runqueues` 末尾重试。命中目标后，`try_steal_task_from_victim()` 批量窃取 `min((len + 1) / 2, 100)` 个进程——长度 24 窃 12 个（1 个立跑 + 11 个入队），长度 87 窃 44 个，超 200 封顶 100 个控制持锁时长。

![负载均衡与工作窃取双轨：无锁路径配对加按半窃取兜底](assets/09-scheduler-reductions-preemption/fig-05.svg)

全局分配哲学上，OTP 29.2 提供三种模式（`erl_init.c:803`、`erl_process.c:5068–5151`）：

- **负载压缩（`+scl true`，默认）**：未全核半满时按 `active = (scheds_reds - 1) / 8_000_000 + 1` 估算所需活跃核数，配 90% 滞回保护防抖动，把多余核标为 `INACTIVE` 并将任务迁往 `qix % active`，借此提升中低负载下的缓存局部性与节能效果。
- **均匀打散（`+scl false`）**：所有在线调度器保持 `active` 分摊队列，减少突发唤醒延迟，适合独占物理核的低延迟场景。
- **利用率均衡（`+sub true`，默认关闭，启用时自动关闭 `+scl`）**：未全满时用单调时钟统计的 ppm 利用率（长窗 `10 s` 算全局均值、短窗 `1 s` 判入队迁出，忽略 `5000 ppm` 即 0.5% 内微差）取代队列长度。当进程计算耗时悬殊（短队列满载而长队列轻量）时，该模式能更准确地搬运热点。

![四级优先级与三种均衡策略对照：吞吐与尾延迟的取舍](assets/09-scheduler-reductions-preemption/fig-06.svg)

---

## 第 4 章 · 调度器休眠、忙等自旋（`+sbwt`）、唤醒阈值（`+swt`）与 CPU 拓扑绑定（`+sbt`）

### 4.1 `scheduler_wait()` 三段式休眠与 `+sbwt` 忙等自旋

队列变空且窃取无果时，调度器进入 `scheduler_wait()`（`erl_process.c:3452–3609`）。为避免高频请求下反复触发微秒级内核休眠唤醒，它走三段式路径：

1. **排空辅助工作与定时器**：先处理 `ssi->aux_work` 与已到期时间轮事件。
2. **用户态自旋 `sched_spin_wait()`**（`erl_process.c:3065–3084`）：循环读取原子 `ssi->flags` 并执行 `ERTS_SPIN_BODY`，每 `ERTS_SCHED_SPIN_UNTIL_YIELD = 100` 轮调一次 `erts_thr_yield()` 让出 OS 线程。
3. **转入内核阻塞**：自旋耗尽仍无工作，接管系统 I/O 的核标 `POLL_SLEEPING` 阻塞在 `erts_check_io()`，其余核标 `TSE_SLEEPING` 阻塞在 `erts_tse_twait()` 等待 `ssi_wake()` 或定时器到期。

`erts_early_init_scheduling()`（`erl_process.c:5796–5811`）为普通调度器默认配 `+sbwt medium`，Dirty CPU/IO 默认配 `short`。六档自旋参数精确值如下：

| `+sbwt` 档位 | `sys_sched` 系数 | `tse` 自旋总轮次 | `erts_thr_yield()` 次数 | `aux_work` 自旋轮次 | 默认归属 |
|---|---|---|---|---|---|
| `none` | 0 | 0 | 0 | 0 | RabbitMQ / EMQX / 容器推荐 |
| `very_short` | 5 | 5,000 | 50 | 0 | 低延迟与省电折中 |
| `short` | 10 | 10,000 | 100 | 0 | Dirty CPU / Dirty I/O 默认 |
| `medium` | 10 | 10,000 | 100 | 10,000 | 普通调度器默认 |
| `long` | 20 | 20,000 | 200 | 20,000 | 独占裸机超低唤醒抖动 |
| `very_long` | 40 | 40,000 | 400 | 40,000 | 极端独占基准测试 |

### 4.2 `+swt` 唤醒积压计数器与 `+sfwi` 强制唤醒看门狗

深度休眠的核无法主动窃取，依赖活跃核在 `erts_schedule()` 中调用 `wakeup_other_check()`（`erl_process.c:5610–5642`）戳醒。若本核除待跑进程外还有 `left_len = rq->len - 1 >= 1` 个排队任务，则累加：

$$
\text{wakeup\_other} \leftarrow \text{wakeup\_other} + \text{left\_len} \cdot \text{wo\_reds} + 400
$$

当 `wakeup_other > limit` 时调用 `wake_scheduler_on_empty_runq()` 唤醒休眠核并清零；若 `left_len < 1` 则按档位位移衰减归零。按每片 `wo_reds = 4000`、50 ns/red（200 us/片）计算的五档 `+swt` 唤醒延迟如下：

| `+swt` 档位 | `limit` 阈值（归约） | `left_len = 1` 唤醒满片数（耗时） | `left_len = 4` 唤醒满片数（耗时） |
|---|---|---|---|
| `very_low` | 400 | 1 片（0.20 ms） | 1 片（0.20 ms） |
| `low` | 4,000 | 1 片（0.20 ms） | 1 片（0.20 ms） |
| `medium`（默认） | 40,000 | 10 片（2.00 ms） | 3 片（0.60 ms） |
| `high` | 200,000 | 46 片（9.20 ms） | 13 片（2.60 ms） |
| `very_high` | 800,000 | 182 片（36.40 ms） | 49 片（9.80 ms） |

一旦唯一活跃核陷入长耗时同步 NIF/BIF 且汇报归约极少，`wakeup_other_check()` 既少有机会运行也难以跨过 40,000 门槛，其余休眠核便长睡不醒。OTP R16B01 引入的 `+sfwi <ms>`（默认 0 关闭）通过后台 `runq_supervisor` 线程（`erl_process.c:5760–5792`）按固定周期强醒非空队列对应的空闲核，作为遗留阻塞 NIF 场景的兜底看门狗。

![调度器休眠与唤醒时序：万轮自旋遇配额冻结与看门狗](assets/09-scheduler-reductions-preemption/fig-07.svg)

### 4.3 容器 CFS 限额下的忙等代价与共享 CPU 锁自旋陷阱

在容器或共享 CPU 宿主机上，默认 10,000 轮忙等的收益被配额损耗反噬。2019 年 StressGrid 在 AWS `c5.9xlarge`（36 vCPU）上压测 100k 并发 Cowboy 连接时，通过 `msacc` 持续采样 10 分钟测得：poll 线程 78% 空闲、19% 在 `check_io`；而调度器线程仅有 12% 时间在 `emulator` 执行业务代码，高达 56% 时间消耗在 `busy_wait` 自旋中 [[19]](https://www.erlang.org/doc/apps/runtime_tools/msacc.html)[[27]](https://stressgrid.com/blog/beam_cpu_usage/)。关闭三类忙等（`+sbwt none +sbwtdcpu none +sbwtdio none`）后，OS 上报 CPU 占用立即回落且 Cowboy 延迟无明显恶化。

在设置了 `resources.limits.cpu` 的 Linux CFS 容器中，每 100 ms 周期的配额会被空闲调度器的忙等迅速烧穿，内核随后冻结整个容器全部线程直至下一周期，在监控上表现为 `cpu.stat` 的 `nr_throttled` 攀升与数十毫秒 P99 毛刺。RabbitMQ 官方运行调优指南与 EMQX 5.8.8（2025 年 PR `#15539`）因此均默认写入 `+sbwt none +sbwtdcpu none +sbwtdio none` [[28]](https://www.rabbitmq.com/docs/runtime)[[29]](https://github.com/emqx/emqx/pull/15539)。

同时需要分清 `+sbwt none` 的边界。2026 年 12 月的 `erlang/otp#12364` 报告了 OTP 29.1.3 在共享 4 核 `cpuset`（与 Rust/Go/Kotlin 构建混布）上的停顿现象：当多个调度器争抢 Atom 表（`list_to_atom/1`）或共享 ETS 读写锁时，连仅执行 `timer:sleep(1000)` 的进程也会停顿 60–90 秒，`rebar3` 在 CI 卡死 10 分钟以上 [[30]](https://github.com/erlang/otp/issues/12364)。gdb 显示全部 4 个调度器卡在 `rwmutex_freqread_rlock` / `ethr_rwmutex_rwlock` 的 `ethr_event_swait`/`sched_yield` 自旋里，设置 `+sbwt none` 无效，收敛为 `+S 1:1` 才恢复每秒推进。可见 `+sbwt none` 仅消除空闲等活自旋，混布宿主机上的锁自旋饥饿还需通过减少共享锁争用与对齐真实独占核数来治理。

### 4.4 CPU 拓扑感知与 `+sbt` 绑定策略边界

在多路 NUMA 物理机上，OS 跨 Socket 迁移调度器线程会导致 L1/L2 缓存失热与本地分配堆远端访存。OTP 在 `erl_cpu_topology.c` 中提供 9 种 `+sbt`（软绑定 `+stbt`）模式 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_cpu_topology.c)：

- **`u`（`unbound`，OTP 29.2 默认）**：不绑定，由 OS 自由调度。
- **`db`（`default_bind`）**：源码宏 `ERTS_CPU_BIND_DEFAULT_BIND`（`erl_cpu_topology.c:82–83`）映射为 `tnnps`（`thread_no_node_processor_spread`），优先留在同一 NUMA 节点内先摊满物理核再启用超线程，平衡本地内存与超线程争用。
- **`s` / `ps`**：跨 NUMA 与物理核最大打散；`ns` 紧贴相邻核利于 L2/L3 共享；`ts` / `nnts` / `nnps` 按是否跨 NUMA 与避开超线程组合（RabbitMQ 文档示例 `+stbt nnts`）。

绑核前提是独占物理核且拓扑探测准确；在超卖虚机或 Kubernetes 共享宿主机上强行绑核会阻止 OS 避开热点物理核，反而加重局部 Run Queue 堆积。

![生产调度参数选型树：先判宿主独占再定忙等与绑核](assets/09-scheduler-reductions-preemption/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：调度器崩塌、内联轮询饥饿与容器配额退化

以下三起公开事故均取自一手复现与 Erlang/OTP 官方 Issue，覆盖休眠唤醒失效、内联 I/O 轮询饥饿与容器配额退化；末节以明确声明的示意算例量化高优先级滥用与 `check_balance()` 重平衡轨迹。

### 5.1 【公开事故】Basho / Riak 调度器崩塌与 Run Queue 极端失衡（2012–2013）

- **现象与一手证据**：2012 年 10 月至 2013 年 5 月，Basho 工程师 Scott Lystig Fritchie 在生产 Riak / Riak CS 集群及 8 核 AWS 实例（OTP R15B01 / R16B）观察到调度器停滞在约 200% CPU、配 `+swt very_low` 亦不唤醒，手动切换一次 `schedulers_online` 后利用率才回升到约 760%。随后与 Joseph Blomstedt 发布复现仓库 `slfritchie/nifwait`（`md5` 分支，仅调用 OTP 标准 `crypto` MD5 NIF） [[22]](https://github.com/slfritchie/nifwait)，在 16 核机器上录得持续极端偏斜的 Run Queue 快照：

```text
{18,44,9}  {unbalanced,87.0} {0,0,0,0,0,0,0,0,0,0,0,0,0,87,3,0}
{18,44,10} {unbalanced,81.0} {0,0,0,0,0,0,0,0,0,0,0,0,0,81,1,0}
{18,44,13} {unbalanced,68.0} {0,0,0,0,0,0,0,0,0,0,0,0,0,68,4,0}
```

DTrace 证实调度器崩塌期间真实执行 `MD5_Update()` 的核心数与 `scheduler_wall_time` 活跃核数一致，其余核长时间休眠。

- **机制根因**：默认 `+scl true` 将空闲核压入休眠后，活跃核被长耗时、低归约汇报的 `crypto:md5_update/2` NIF 或 `erlang:external_size/1` BIF 占据，迟迟无法凑够 `wakeup_other_reds` 跨越 `+swt` 阈值去戳醒休眠核；且旧版窃取单次取走任务过少，无法快速抹平 14 号队列的 87 个积压。
- **修复与演进**：直接催生 R16B01 的 `+sfwi` 看门狗（Basho 回移植并推荐 Riak 配 `+sfwi 500` 与 `+scl false`）、OTP 17.0 的 BIF Trapping（`term_to_binary` 等重 BIF 按归约让出）与 Dirty Schedulers，以及后续「按半批量窃取（上限 100）」优化（87 队列可一次窃走 44 个）。

### 5.2 【公开事故】RabbitMQ 集群在 OTP 21.2+ 调度器线程内联轮询致吞吐折半（`erlang/otp#4759`，2021–2022）

- **现象与一手证据**：2021 年 4 月 `erlang/otp#4759` 报告，在 4 台 AWS `c5d.9xlarge`（36 核 / 72 GB / NVMe SSD）的 RabbitMQ 3.7.9 集群上（10 生产者 / 10 消费者 / 10 队列，5 KB 消息经分布网转发两次），从 OTP 21.0.5 升级到 OTP 21.2+（实测 21.3.8.22）后，集群吞吐跌至约一半；节点 CPU 使用率远低于基线，消息延迟却反而上升 [[23]](https://github.com/erlang/otp/issues/4759)。
- **机制根因**：OTP 21.2 重构 Kernel Poll 后，把 `{active, true}` 的 socket 移入由普通调度器线程直接轮询的 pollset。正如 OTP 29.2 `erts_schedule()`（`erl_process.c:9946–9961`）所示：

```c
/* erts/emulator/beam/erl_process.c:9946-9961 (OTP 29.2) */
} else if (is_normal_sched &&
           fcalls > (2 * context_reds) &&
           prepare_for_sys_schedule(esdp)) {
    erts_runq_unlock(rq);
    erts_check_io(esdp->ssi->psi, ERTS_POLL_NO_TIMEOUT, false);
    /* ... bump timers ... */
}
```

所有普通调度器共享的全局原子计数 `function_calls` 需先累积超过 `2 * CONTEXT_REDS`（8,000 归约）才触发一次 `erts_check_io()`。在收发平衡的高频消息转发负载下，可读事件未能被即时拉出，形成「事件滞留 → 调度器缺活 → CPU 反降而延迟走高 → 吞吐折半」的工作饥饿。

- **修复与启示**：关闭调度器轮询后吞吐恢复基线；2022 年 4 月 PR `#5809`（合入 OTP 25）新增 `+IOs false` 开关（默认 `true`），允许高吞吐网络服务将读事件轮询交回专用 poll 线程 [[24]](https://github.com/erlang/otp/pull/5809)。

### 5.3 【公开事故】Docker/Kubernetes cgroup CPU Quota 误判致 `schedulers_online` 跌至 1（`erlang/otp#8450`，2024）

- **现象与一手证据**：2024 年 5 月 `erlang/otp#8450` 报告，Docker / Kubernetes 容器以 `--cpus=2` 运行在 8 核宿主机上，OTP 26.2.3 正常启动为 `[smp:8:2]`（`cpu_quota = 2`），但升级到 OTP 25.3.2.11 或 26.2.4 后打印：

```text
Erlang/OTP 26 [erts-14.2.4] [source] [64-bit] [smp:8:1] [ds:8:1:10] [async-threads:1] [jit]
1> erlang:system_info(cpu_quota).
1
2> erlang:system_info(schedulers_online).
1
```

原本获批 2 核配额的容器被迫退化为单普通调度器 + 单 Dirty CPU 调度器串行执行，直接引发生产故障 [[25]](https://github.com/erlang/otp/issues/8450)。

- **根因与修复**：OTP 维护者 Lukas Larsson 确认这是此前修复 cgroup quota 的 PR `#8259` 引入的回归，该问题已在 Issue 提出前经 PR `#8380` 合入并在 OTP 25.3.2.12 与 26.2.5 中修复（验证恢复 `[smp:8:2]`） [[26]](https://github.com/erlang/otp/pull/8380)。这提醒容器化部署应在启动自检中显式断言 `schedulers_online` 与预期核数一致，必要时以 `+S N:N` 显式锁定。

### 5.4 【示意】16 核节点高优先级滥用与 Run Queue 失衡的尾延迟算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，全部数值由复算脚本按 `erl_process.c` 整数算术生成）。

- **场景设定**：16 核、16 个在线调度器（S0–S15）的网关节点，单归约耗时 50 ns（满片 4000 归约 = 200 us），稳态运行 400 个 `normal` 短请求进程（每请求 2,000 归约 = 100 us）。
- **均衡基线**：每核 25 个进程，队尾短请求最坏等待 $`24 \times 100\ \mu\text{s} = 2.40\text{ ms}`$，平均等待 1.20 ms。
- **故障注入与重平衡前尖刺（400.0 ms 窗口）**：S0 与 S1 上混入 `high` 优先级日志压缩进程，各吃掉本核 80% 算力（6,400,000 / 8,000,000 归约）；同时局部突发把 64 个 `normal` 进程压到 S0 与 S1（S2–S13 各 19 个，S14–S15 各 22 个，合计 400 个）。在下一个 8,000,000 归约均衡窗口（400.0 ms）到来前，S0 的 `normal` 进程仅分到 20% 墙钟时间（每 2,000 归约请求等效步进拉长至 500 us，每 4,000 归约满片拉长至 1.00 ms），导致第 64 个请求的排队尾延迟升至：
  - 2,000 归约短请求：$`63 \times 500\ \mu\text{s} = 31.50\text{ ms}`$（基线 2.40 ms 的 13.12 倍）；
  - 4,000 归约满片请求：$`63 \times 1.00\text{ ms} = 63.00\text{ ms}`$。
- **`check_balance()` 收敛结果**：窗口满后，S0/S1 `avail = 20`、S2–S15 `avail = 100`（`sum_avail = 1440`），`avg_max_len = (100 * 400 - 1) // 1440 + 1 = 28`。S0/S1 迁移上限被压到 6（`diff = +58`），S2–S15 上限 28（`diff = -9` / `-6`），超限的 58 个进程随即迁出；稳态下 S0/S1 尾延迟回落至 $`5 \times 500\ \mu\text{s} = 2.50\text{ ms}`$，S2–S15 队列最多 28、尾延迟 $`27 \times 100\ \mu\text{s} = 2.70\text{ ms}`$。

![四核失衡与重平衡两帧对照：高优挤占压缩低优配额](assets/09-scheduler-reductions-preemption/fig-09.svg)

这组算例标明了负载均衡的能力边界：`check_balance()` 可凭 `avail` 衰减疏散被高优挤占的普通进程，但无法抹掉重平衡周期内长达数百毫秒的瞬时尖刺，也救不了高优进程数超过核数的全局饥饿。

---

## 第 6 章 · Runbook：线上调度器健康检查与参数治理清单

- [ ] **核验在线调度器数与容器 CPU Quota 一致**：执行 `erlang:system_info(schedulers)`、`schedulers_online` 与 `cpu_quota` 检查；预期 `schedulers_online == min(logical_processors_available, cpu_quota)`。出现 `#8450` 类似偏差（如配 2 核却在线 1 核）时，升级已含 `#8380` 的 OTP 补丁或以 `+S N:N` 显式锁定。
- [ ] **用 `scheduler:utilization/1` 替代 `top` 评估真实负载**：执行 `scheduler:utilization(5)` 读取 `{weighted, Util, Percent}` 与单核利用率 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/scheduler.erl)。`weighted` 持续高于 70% 进入扩容预警，高于 85% 排队延迟陡增；若 `top` 高企而 `weighted` 低于 30%，优先排查忙等自旋或外部 NIF。
- [ ] **开启 `msacc` 拆分 `emulator` 与 `busy_wait` 占比**：执行 `msacc:start(3000), msacc:print(), msacc:stop().`；容器或共享核上调度器 `busy_wait` 占比超过 25%（如 StressGrid 测出的 56%）时，启用 `+sbwt none +sbwtdcpu none +sbwtdio none`。
- [ ] **巡检每核 Run Queue 深度与跨核偏斜度**：每 10 秒采样 `erlang:statistics(run_queue_lengths_all)`（避免高负载下调用原子汇总的 `statistics(run_queue)`）。正常单核均值低于 2、总和低于 `2 * schedulers_online`；若持续单核超 20 而其余核为 0，排查进程绑核、单点热 `gen_server` 或阻塞调用。
- [ ] **审计全节点非 `normal` 优先级进程**：增量遍历 `erlang:processes_iterator/0` 筛出 `priority =/= normal` 的进程。业务侧 `max` 进程数保持 0，`high` 进程仅保留极短耗时系统守护且单核归约占比低于 10%，超标即降回 `normal`。
- [ ] **核查 Linux 容器 CFS 限流计数**：读取 `/sys/fs/cgroup/cpu.stat` 的 `nr_throttled` 与 `throttled_usec`。若 `nr_throttled` 每分钟增长超 5 次或受限时间占比超 1%，核实三类忙等已关闭并评估放宽过紧的 `limits.cpu`。
- [ ] **评估负载压缩 `+scl` 与利用率均衡 `+sub`**：观察 `scheduler:utilization(5)` 单核方差；独占裸机若活跃核超 75% 且空闲核休眠引发 2–5 ms 唤醒尖刺，试点 `+scl false` 或 `+swt low`；若各核队列相近但利用率差超 20 个百分点，试点 `+sub true` 对比 15 分钟 P99。
- [ ] **核对 CPU 拓扑与 `+sbt` 绑定边界**：检查 `erlang:system_info(cpu_topology)` 与 `scheduler_bindings`。容器与共享宿主机保持 `+sbt u`；仅在独占多路 NUMA 裸机且拓扑层级完整时灰度 `+stbt db`（`tnnps`），并用 `perf stat` 验证跨 NUMA 访存下降。
- [ ] **临时挂载 `long_schedule` 捕获阻塞元凶**：诊断窗口开启 `erlang:system_monitor(Pid, [{long_schedule, 50}])`（避免在回调进程里同步写盘）。单次占用超过 50 ms 即定位对应 MFA/Port；属同步 NIF 的改迁 Dirty Scheduler 或切片（见 ERL-10），应急过渡期再评估 `+sfwi 500`。
- [ ] **高网络吞吐集群排查调度器内联 I/O 轮询**：若出现「吞吐下滑、延迟升高、CPU 反常偏低」的 `#4759` 特征，查看 `msacc` 中 `check_io` 占比并在压测环境对照 `+IOs true` 与 `+IOs false +IOt 4` 吞吐与 P99 后灰度放量。
- [ ] **识别共享宿主机读写锁自旋饥饿**：混布环境若出现 `timer:sleep(1000)` 停顿数十秒（`#12364` 模式），抓取全线程堆栈确认是否多核齐卡 `ethr_rwmutex_*`/`erts_atom_put`；短期用 `+S` 将调度器收敛到独占核数，长期消除热点 `list_to_atom/1` 并为热 ETS 开启 `write_concurrency: auto` 与 `decentralized_counters`。
- [ ] **固化调度参数变更的四维基线与回滚方案**：调整任何 `+S`/`+sbwt`/`+swt`/`+sbt`/`+scl`/`+sub`/`+IOs` 前，在金丝雀节点记录 24 小时基线（`scheduler:utilization` P50/P99、`run_queue_lengths_all` 峰值、业务 P99/P999、`nr_throttled`）；完整高峰周期无劣化再分批滚动，保留原 `vm.args` 支持 1 分钟内回滚。

---

## 延伸阅读

- 本书相邻篇：[ERL-04 PCB 与栈堆](./04-process-pcb-heap-stack-mailbox.md)、[ERL-05 信号双队列与优先消息](./05-signals-mailbox-priority-receive.md)、[ERL-08 BeamAsm 原生 JIT](./08-beamasm-jit-x86-arm64.md)、[ERL-10 NIF 与 Dirty Scheduler 隔离](./10-dirty-schedulers-nifs-ports.md)、[ERL-11 分层时间轮与 BIF Trapping](./11-timers-bif-trapping-sys-io.md)、[ERL-22 生产追踪与 msacc](./22-tracing-recon-crash-dumps-observer.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（GMP 与 `SIGURG` 抢占）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（无栈 `async` 与工作窃取）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（无 GIL 演进）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-Control](https://zyaochen.github.io/sre-control/)（容器 CFS 治理与过载保护）。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_vm.h` — `CONTEXT_REDS = 4000` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_process.h` — `ErtsRunQueue`, `struct process` & `ERTS_PSFLG_*` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_process.c` — `erts_schedule`, `check_balance`, `try_steal_task` & `scheduler_wait` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_cpu_topology.c` — CPU Topology & `+sbt` Bind Orders (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_cpu_topology.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_cpu_topology.c)

[5] Erlang/OTP Team. `erts/emulator/beam/erl_init.c` — Scheduler Flag Parsing & `erts_thr_progress_init` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)

[6] Erlang/OTP Team. `erts/emulator/beam/erl_message.h` — `ERTS_MSG_COPY_WORDS_PER_REDUCTION` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_message.c` — Message Copy Reduction Accounting (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.c)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_proc_sig_queue.h` — `ERTS_SIG_HANDLE_REDS_MAX_PREFERED` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h)

[9] Erlang/OTP Team. `erts/emulator/beam/jit/x86/beam_asm.hpp` — x86-64 `FCALLS = r14d` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp)

[10] Erlang/OTP Team. `erts/emulator/beam/jit/x86/instr_common.cpp` — `emit_i_test_yield` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_common.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_common.cpp)

[11] Erlang/OTP Team. `erts/emulator/beam/jit/x86/instr_call.cpp` — `emit_dispatch_return` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_call.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_call.cpp)

[12] Erlang/OTP Team. `erts/emulator/beam/jit/x86/process_main.cpp` — Context Switch & `copy_out_registers` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/process_main.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/process_main.cpp)

[13] Erlang/OTP Team. `erts/emulator/beam/jit/arm/beam_asm.hpp` — ARM64 `FCALLS = w22` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp)

[14] Rickard Green / Erlang/OTP Team. Process Management Optimizations (OTP 29.2, 2013–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ProcessManagementOptimizations.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ProcessManagementOptimizations.md)

[15] Rickard Green / Erlang/OTP Team. Thread Progress (OTP 29.2, 2013–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ThreadProgress.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ThreadProgress.md)

[16] Erlang/OTP Team. `lib/runtime_tools/src/scheduler.erl` — Scheduler Utilization API (OTP 29.2, 2018–2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/scheduler.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/scheduler.erl)

[17] Erlang/OTP Team. `erl` Emulator Command-Line Flags Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_cmd.html](https://www.erlang.org/doc/apps/erts/erl_cmd.html)

[18] Erlang/OTP Team. `erlang` Module BIF Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erlang.html](https://www.erlang.org/doc/apps/erts/erlang.html)

[19] Erlang/OTP Team. `msacc` Microstate Accounting Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/runtime_tools/msacc.html](https://www.erlang.org/doc/apps/runtime_tools/msacc.html)

[20] Erik Stenman. The BEAM Book — Scheduling, Task Stealing and Migration (2017–2025) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

[21] Fred Hebert. Stuff Goes Bad: Erlang in Anger (2014–2024) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[22] Scott Lystig Fritchie (Basho). `nifwait` (`md5` branch) — Scheduler Collapse Reproducer (2013) [https://github.com/slfritchie/nifwait](https://github.com/slfritchie/nifwait)

[23] Erlang/OTP Issue #4759. Scheduler poll causes performance degradation in RabbitMQ clusters (2021–2022) [https://github.com/erlang/otp/issues/4759](https://github.com/erlang/otp/issues/4759)

[24] Sverker Eriksson / Erlang/OTP PR #5809. Add option `+IOs` to disable scheduler thread polling (2022) [https://github.com/erlang/otp/pull/5809](https://github.com/erlang/otp/pull/5809)

[25] Erlang/OTP Issue #8450. CPU Quotas and Online Schedulers Regression in Docker Containers (2024) [https://github.com/erlang/otp/issues/8450](https://github.com/erlang/otp/issues/8450)

[26] Erlang/OTP PR #8380. Fix cgroup CPU quota calculation regression in OTP 25.3.2.12 / 26.2.5 (2024) [https://github.com/erlang/otp/pull/8380](https://github.com/erlang/otp/pull/8380)

[27] StressGrid. The Curious Case of BEAM CPU Usage (2019) [https://stressgrid.com/blog/beam_cpu_usage/](https://stressgrid.com/blog/beam_cpu_usage/)

[28] RabbitMQ Team. Runtime Tuning — Scheduling, Busy Waiting and CPU Binding (2025–2026) [https://www.rabbitmq.com/docs/runtime](https://www.rabbitmq.com/docs/runtime)

[29] EMQX PR #15539. perf: tune some default VM args — disable scheduler busy waiting (2025) [https://github.com/emqx/emqx/pull/15539](https://github.com/emqx/emqx/pull/15539)

[30] Erlang/OTP Issue #12364. Schedulers contending on atom/ETS rwlock stall on shared CPUs (2026) [https://github.com/erlang/otp/issues/12364](https://github.com/erlang/otp/issues/12364)

---

上一篇：[ERL-08｜编译与 BeamAsm JIT｜BeamAsm 原生 JIT：从解释器到 AsmJit 模板编译（OTP 24–29）](./08-beamasm-jit-x86-arm64.md) · [目录](./README.md) · 下一篇：[ERL-10｜调度、抢占与外部边界｜Port、NIF、Dirty Scheduler 隔离与 enif_consume_timeslice](./10-dirty-schedulers-nifs-ports.md)
