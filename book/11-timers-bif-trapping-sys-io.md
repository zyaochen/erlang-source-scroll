# ERL-11｜调度、抢占与外部边界｜分层时间轮、BIF Trapping 让出与 enif_select / socket I/O

> **一句话**：BEAM 以每调度器双层时间轮消除全局定时器锁，用手工 `BIF_TRAP` 与 YCF 自动协程把长耗时 C 函数切入 4000 归约时间片，再借 `erl_check_io` 多轮询线程与 `socket` NIF（`enif_select` + OTP 29 `recvmmsg`/`sendmmsg`）绕开 Port 中转，把软实时抢占边界守稳到系统调用边缘。
>
> 🎯 **这篇文档解决什么问题**：从 Erlang/OTP 29.2 一手源码出发，逐层拆解每核 Soon/Later 双层时间轮与跨核无锁取消、手工 `BIF_TRAP` 与 YCF 源码协程的切片步长及堆不变量、OTP 21+ `epoll`/`kqueue` 多轮询线程与调度器轮询集协同，以及 `socket` NIF 与 OTP 29 批量收发路径；帮助排查并治理「定时器同步风暴与 `timerfd` CPU 满载」「跨核同步取消挂死」「重 BIF 切片破堆」「高 PPS 网络系统调用与缓冲放大」四类线上故障。
>
> 使用方式：可顺读打通定时、BIF 让出与网络轮询三条软实时防线，也可直接查阅末节 Runbook 逐项核对参数与阈值。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（每核双层时间轮去全局锁并封顶单次触发）**：每条普通调度器独占一套 `ErtsTimerWheel`，含 1 个 `At-Once` 槽、16,384 个 1 ms `Soon` 槽（16.384 s）与 16,384 个 8,192 ms `Later` 槽（37.28 h），单轮占 263,344 B（257.17 KiB） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_time.h)[[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/time.c)。超 37.28 h 落入红黑树 `time_tree`；`erts_bump_timers()` 预算 10,000（回调扣 100），单轮至多触发 100 项即让出。
- **结论 2（短定时快池与跨核异步取消决定高并发成本）**：64-bit 平台下，1,000,000 个 `receive ... after` 占 68.66 MiB（72 B/个），立即数 `send_after/3` 占 144.96 MiB（152 B/个），包装 `start_timer/3` 占 236.51 MiB（248 B/个） [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_hl_timer.c)。低于 5,000 ms 的 BIF 定时走每核 100 槽预分配池；跨核取消宜加 `[{async, true}, {info, false}]` [[26]](https://github.com/erlang/otp/pull/4932)。
- **结论 3（`BIF_TRAP` 与 YCF 将 C 热点切入 4000 归约）**：长耗时 BIF 耗尽 `fcalls` 时写 `p->i = beam_bif_export_trap` 返回 `THE_NON_VALUE`，借 `MSO(p)` 魔术二进制存游标并在强杀时析构 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.h)。单满片覆盖 `lists:reverse/2` 160k–240k 节点、`re:run` 64k 次 PCRE2 循环、`binary_to_term` 500 KiB 与 `term_to_binary` 256 KiB 压缩块；复杂遍历由 YCF 自动让出 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/AutomaticYieldingOfCCode.md)。
- **结论 4（`ONESHOT` 与 `ERL_NIF_SELECT_STOP` 消除 FD 竞态）**：OTP 21+ 由独立 Poll 线程（默认 `+IOt 1`、`+IOp 1`，上限 1,024，单批 512 事件）配 `EPOLLONESHOT`/`EV_ONESHOT` 去惊群 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CheckIO.md)[[18]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_poll.c)。NIF 经 `enif_select` 单次订阅并在关前发 `ERL_NIF_SELECT_STOP`，仅在 `STOP_CALLED` 或延迟 `stop` 回调后 `close(fd)` [[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_check_io.c)[[25]](https://www.erlang.org/doc/apps/erts/erl_nif.html)。
- **结论 5（`socket` NIF 与 OTP 29 `recvmmsg`/`sendmmsg` 压降系统调用）**：`prim_socket_nif.c` 在当前普通核直发非阻塞 syscall，遇 `EAGAIN` 再挂 `enif_select` [[19]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_socket_nif.c)。OTP 29 新增批收发（上限 1,024 条，单 `heapPool` 预分配，逾 `ESOCK_MMSG_DIRTY_THRESHOLD = 64` 切 Dirty I/O） [[20]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/unix/unix_socket_syncio.c)[[29]](https://github.com/erlang/otp/pull/10564)；100,000 PPS 下 `vlen = 64` 留普通核可省 64x syscall 与 68.5% CPU。

从四维视角看，本篇在结构上解剖 `ErtsTimerWheel`、`ErtsHLTimerService`、魔术二进制、`ErtsDrvEventState` 与 `SocketTArrayInt`；在时序上追踪远轮迁移、跨核取消、BIF Trap 续跑及 `recvmmsg` 普通核与脏核分流；在成本上量化百万定时内存、重 BIF 切片上限、`recv_create_bin` 裁切与批量 syscall 折算；在演进上串联 OTP R16–29.2 四代演进。

![定时、让出与 I/O 演进：拆解全局锁与调用开销](assets/11-timers-bif-trapping-sys-io/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 百万定时为何不撞锁？同步风暴为何压满 `timerfd`？ | 双层时间轮、`ErtsHLTimerService`、无锁取消队、`+C multi_time_warp` | `erlang:system_info(time_warp_mode)` |
| 第 2 章 | 长列表、正则与编解码为何不卡死软实时调度？ | `BIF_TRAP`、`beam_bif_export_trap`、魔术二进制、YCF 协程 | `erlang:system_monitor/2`（`long_schedule`） |
| 第 3 章 | `epoll`/`kqueue` 多线程如何不惊群？关 FD 为何串号？ | `+IOt`/`+IOp`/`+IOs`、`ONESHOT`、`enif_select` 安全关停 | `msacc:print/1`（`check_io`） |
| 第 4 章 | `socket` NIF 为何省 Port 锁？OTP 29 批收发如何定拐点？ | `prim_socket_nif.c`、`recv_create_bin`、`ESOCK_MMSG_DIRTY_THRESHOLD = 64` | `socket:info/1`、`strace -c` |
| 第 5 章 | 跨核取消挂死、解码破堆与缓冲 OOM 如何发生？ | OTP `#4932`、`#11404`、`#6152` + 20 万连接网关算例 | `erl_crash.dump`、`recon` |
| 第 6 章 | 线上定时、BIF 抢占与系统 I/O 按什么阈值巡检？ | 12 项量化核查、阶梯压测基线与回滚方案 | `recon` / `msacc` / `perf` |

---

## 第 1 章 · 每调度器分层时间轮、单调时钟与高阶 BIF 定时器服务

### 1.1 每核 Soon / Later / At-Once 双层时间轮与 `scnt` 快速寻槽

OTP 18 之前，BEAM 全节点共用一张受全局互斥锁保护的单时间轮；多核高频创建或取消定时器时锁争用严重 [[24]](https://www.erlang.org/doc/apps/erts/time_correction.html)。OTP 18 将时间轮拆为每条普通调度器私有的 `ErtsTimerWheel`，所有插入、推进与同核取消均留在本地线程无锁完成。在 OTP 29.2 默认构建（非 `DEBUG`、非 `SMALL_MEMORY`）中，`erl_time.h` 与 `time.c` 以 `TIW_ITIME = 1 ms` 为基本滴答，将单轮划为三级槽区（共 32,769 槽）：

```c
/* erts/emulator/beam/erl_time.h & time.c (OTP 29.2) */
#define ERTS_TW_SOON_WHEEL_BITS       14 /* 16,384 槽 x 1 ms = 16.384 s */
#define ERTS_TW_LATER_WHEEL_BITS      14 /* 16,384 槽 x 8,192 ms = 37.28 h */
#define ERTS_TW_LATER_WHEEL_SLOT_SIZE ((ErtsMonotonicTime) (1 << 13)) /* 8,192 ms */
#define ERTS_TW_SCNT_BITS             9  /* 每 512 槽聚合 1 个区间计数 (64 组) */

struct ErtsTimerWheel_ {
    ErtsTWheelTimer *slots[1 + 16384 + 16384]; /* At-Once[-1] + Soon + Later */
    ErtsTWheelTimer **w;                       /* &slots[1] */
    Sint scnt[64], bump_scnt[64];              /* 区间计数及其推进快照 */
    ErtsMonotonicTime pos;                     /* 当前时间轮滴答位置 */
    Uint nto;
    struct { ErtsMonotonicTime min_tpos; Uint nto; } soon;
    struct { ErtsMonotonicTime min_tpos; int min_tpos_slot;
             ErtsMonotonicTime pos; Uint nto; } later;
    int yield_slot, yield_slots_left;
    ErtsTWheelTimer sentinel;                  /* 当前槽触发/让出哨兵链 */
};
```

这套结构靠四处几何设计压低时间与空间成本：
- **`At-Once` 槽（`w[-1]`，1 槽）**：到期位置 `timeout_pos <= tiw->pos` 直接挂入该双向循环链表，在最近一次推进立即触发。
- **`Soon` 近轮（16,384 槽，1 ms/槽）**：覆盖 `(pos, pos + 16384]`（16.384 s），插入与已知节点摘链均为严格 $`O(1)`$。
- **`Later` 远轮（16,384 槽，8,192 ms/槽）**：单槽宽度取近轮总宽的一半（$`2^{13} = 8192\text{ ms}`$），一圈总跨度 $`16384 \times 8192 = 134,217,728\text{ ms}`$（37 h 16 m 57.728 s，即 `ERTS_TIMER_WHEEL_MSEC`）。推进到 `pos + 8192 >= later.pos` 时批量迁入近轮（提前 8.192 s 至 16.384 s 降级），并把 `later.pos` 步进 8,192 ms。
- **64 组 `scnt[64]` 与睡眠封顶**：全部 32,768 轮槽按每 512 槽聚合成 64 组计数，休眠前寻槽跳过空块，近轮最坏仅细扫 2 组共 1,024 槽；远轮直接返首个非空区间的最早边界，对外睡眠封顶 `ERTS_CLKTCKS_WEEK`（1 周）防 32-bit `poll()` 溢出。

64-bit 平台上单套 `ErtsTimerWheel` 占 `32,769 * 8 + 2 * 64 * 8 + 168 = 263,344 B`（257.17 KiB）；16 核共占 4.02 MiB，64 核仅占 16.07 MiB（见 `calc/11.py`）。

![每调度器双层时间轮剖面：近轮一毫秒与远轮八秒分级](assets/11-timers-bif-trapping-sys-io/fig-02.svg)

### 1.2 `erts_bump_timers()` 预算让出、向上取整与 `+C multi_time_warp`

当万级连接心跳对齐到同一毫秒槽位时，`erts_bump_timers()`（`time.c:221–225, 783–915`）用固定预算制止单核卡死：每轮初始化 `ERTS_TWHEEL_BUMP_YIELD_LIMIT = 10,000`（调试版 500），扫 1 空槽扣 1（`COST_SLOT`）、远轮迁近轮 1 项扣 5（`COST_SLOT_MOVE`）、执行 1 次超时回调扣 100（`COST_TIMEOUT`）。推进前先把 `scnt` 复制到 `bump_scnt` 快照（隔离回调期间新插定时器），再将当前槽链表整体摘至 `tiw->sentinel`；预算归零时记下 `yield_slot` 与 `yield_slots_left` 退回 `erts_schedule()`，让就绪进程插空运行。据此核算，单次推进至多触发 100 个定时器回调、或迁移 2,000 项、或掠过 10,000 空槽；留在 `sentinel` 里的节点仍处双向循环链中，让出窗口内取消照样 $`O(1)`$ 摘链。

在到期精度上，Erlang 承诺定时器「绝不早于请求毫秒数触发」：`erl_hl_timer.c:670` 的 `get_timeout_pos(now, msec)` 对正超时先算 `ERTS_MONOTONIC_TO_CLKTCKS(now - 1)` 再加 `msec + 1` 做跨滴答向上取整，杜绝在 1 ms 滴答末尾设置 1 ms 定时结果 0.2 ms 后提前触发。

推进时间轮的时钟源为单调递增的 Erlang 单调时间（`erts_get_monotonic_time()`），与受 NTP 校准的墙钟 `os:system_time/0` 解耦 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_time_sup.c)。`erl_time_sup.c` 与 `erl_init.c` 提供三种 `+C` 时间跳变模式：

| `+C` 模式 | NTP 漂移处理方式 | 定时器物理节奏表现 | OTP 29.2 状态 |
|---|---|---|---|
| `no_time_warp` | 保持单调钟与系统时间差值恒定，仅以约 1% 速率缓慢拨快/拨慢单调钟 | NTP 大步校时后数小时内定时器节奏偏离 1% | 旧版兼容 |
| `single_time_warp` | 启动初期偏移为 `preliminary`，系统校时就绪后允许一次性跳变锁定 | 消除无 RTC 嵌入式设备启动后的长周期频偏 | 延迟校时场景 |
| `multi_time_warp` | 单调钟紧贴硬件源不扭曲频率，仅 `time_offset` 随 NTP 跳变 | 定时最准、跨核读钟无额外同步、支持 `monitor(time_offset, clock_service)` | OTP 26+ / 29.2 默认 |

### 1.3 `ErtsHLTimerService`：超长红黑树、5 秒短定时快池与跨核无锁取消队列

时间轮只负责到期触发 C 回调，引用索引 `TRef`、进程退出连带清理与跨核取消均由每调度器独占的 `ErtsHLTimerService`（`erl_hl_timer.h` / `erl_hl_timer.c`）承接 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_hl_timer.h)[[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_hl_timer.c)：

```text
ErtsHLTimerService（每普通调度器独占，按缓存行对齐）
├─ time_tree（红黑树）       存放超时 >= 37.28 h 的超长定时；同毫秒项挂 same_time 链
├─ service_timer（轮节点）   仅在时间轮占 1 槽，始终锚定 time_tree 最早到期节点
├─ btm_tree（红黑树）        按 TRef 96-bit 编号索引本核创建的全部活 BIF 定时器
├─ bif_timer_pre（预分配池） 每核 100 槽无锁快池，专供 < 5,000 ms 短 BIF 定时器
└─ canceled_queue（MPSC 队） tail 独立缓存行填充，接收远端核退回的已取消节点
```

创建、索引与取消遵循四条路径：
1. **37.28 h 阈值分流**：低于 `ERTS_TIMER_WHEEL_MSEC` 直接入本核双层轮；达到或超过一圈则挂 `srv->time_tree`（同毫秒项串成 `same_time` 链表），由唯一 `service_timer` 在轮中驱动，红黑树批量触发同样受 `ERTS_TMR_TIMEOUT_YIELD_LIMIT = 100` 封顶。
2. **5 秒短定时预分配池**：低于 `ERTS_BIF_TIMER_SHORT_TIME = 5000`（5 s）的 BIF 定时优先取每核 100 槽 `bif_timer_pre`（进程/端口定时走 100 槽 `tw_timer` 池），减轻分配器锁与碎片；池空或超 5 s 退回通用分配。
3. **`TRef` 编码调度器号与三层取消路由**：`setup_bif_timer()` 将创建核号编码进 `TRef` 线程字段（同步存 `roflgs` 低 11 位），`access_bif_timer()` 借 `erts_get_ref_numbers_thr_id(trefn)` 在 $`O(1)`$ 内定位归属核 `sid`：同核命中时直查本核 `btm_tree` 并 CAS 为 `CANCELED` 原地摘链；跨核自取消（`try_access_sched_remote_btm`）锁本进程 `bif_timers` 树 CAS 算余时直返，并把节点推入 `sid` 缓存行对齐的无锁 MPSC 队列 `canceled_queue`（归属核在 Aux Work 每轮最多排空 100 项，经 Thread Progress 回收）；跨核非自属访问则通过 `erts_schedule_misc_aux_work` 委托 `sid` 执行——传 `{async, true}` 立即返 `ok`，默认同步模式则在堆上分 `rref` 并 `ERTS_BIF_PREP_TRAP1(ret, erts_await_result, c_p, rref)` 挂起等回信（即 `PR #4932` 挂死温床）。
4. **OTP 29.0 进程暂停冻结语义**：`erlang:suspend_process/1` 触发 `erts_pause_bif_timers()`，按剩余毫秒冻结发往该 PID 的 BIF 定时至 `paused_bif_timers`，恢复后重新入轮。

![跨调度器定时器协作：本地红黑树与无锁取消队列分工](assets/11-timers-bif-trapping-sys-io/fig-03.svg)

### 1.4 百万定时器内存核算与 `stdlib` `timer` 模块 OTP 25 边界

在 64-bit LP64 平台上，逐字段核对结构尺寸得：`ErtsTWheelTimer = 48 B`、`ErtsTmrHead = 24 B`、`ErtsTWTimer = 72 B`、`ErtsHLTimer = 64 B`、`ErtsBifTimer = 152 B`（72 B 类型联合 + 80 B `btm` 双红黑树与消息指针）。1,000,000 个并发活跃定时器的净内存占用（不含 `erts_alloc` 块头，由 `calc/11.py` 验算）：

| 定时器形态 | 底层结构组成 | 单项净字节（64-bit） | 1,000,000 并发占用 | 特性与清理 |
|---|---|---|---|---|
| `receive ... after T` | `ErtsTWTimer`（24 B 头 + 48 B 轮节点） | 72 B | 68.66 MiB | 挂 `p->common.timer`，收到消息即原地摘除 |
| `erlang:send_after(T, Pid, atom)` | `ErtsBifTimer`（立即数免分 `ErlHeapFragment`） | 152 B | 144.96 MiB | 挂 `srv->btm_tree` 与 `proc->bif_timers` |
| `erlang:start_timer(T, Pid, atom)` | `ErtsBifTimer` 152 B + 片段 32 B + 元组 32 B + `Ref` 32 B | 248 B | 236.51 MiB | 自带 `Ref` 防过期幽灵消息，多占 96 B |

复杂消息项会额外在 `tmr->btm.bp` 挂接堆外片段，取消时立即释放。至于 `lib/stdlib/src/timer.erl`，OTP 25 之前几乎全走单 `gen_server` 进程 `timer_server` 易成全局瓶颈；OTP 25 重写后，面向本地进程的一次性 `timer:send_after` / `exit_after` / `kill_after` 直接透传至 `erlang:send_after/3` [[23]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/timer.erl)。但面向远程 PID、部分 `apply_after` 及周期性 `send_interval`（接收慢于周期会导致邮箱无界膨胀）仍不如业务进程自己维护单次 `erlang:send_after/3`（处理完再续设）配合异步取消。

---

## 第 2 章 · 长耗时 BIF 让出引擎：手工 `BIF_TRAP` 与 YCF 自动协程转换

### 2.1 `BIF_TRAP` 控制流接力、归约扣费与魔术二进制清理

BeamAsm 函数入口的两指令归约检查（见相邻篇 ERL-09）仅覆盖 Erlang 字节码。进入长耗时 C BIF（反转百万列表、正则回溯、大二进制编解码或 ETS 全表扫描）时，需按工作量扣减 `fcalls` 并在耗尽时借 `erts/emulator/beam/bif.h:319–480` 的 `BIF_TRAP0..4` 宏族让出 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.h)：

```c
/* erts/emulator/beam/bif.h (OTP 29.2, BEAMASM 路径) */
#define ERTS_BIF_PREP_TRAP(Export, Proc, Arity)        \
    do {                                               \
        (Proc)->i       = beam_bif_export_trap;        \
        (Proc)->arity   = (Arity);                     \
        (Proc)->freason = TRAP;                        \
        (Proc)->current = &(Export)->info.mfa;         \
    } while (0)

#define BIF_TRAP2(Trap_, p, A0, A1)                    \
    do {                                               \
        Eterm* reg = erts_proc_sched_data((p))->registers->x_reg_array.d; \
        ERTS_BIF_PREP_TRAP((Trap_), (p), 2);           \
        reg[0] = (A0); reg[1] = (A1);                  \
        return THE_NON_VALUE;                          \
    } while (0)
```

`BEAMASM` 模式下 `p->i` 指向共享 JIT 胶水 `beam_bif_export_trap`，续跑 MFA 存于 `p->current`。归约扣费区分三类宏：`BUMP_REDS(p, gc)` 扣真实归约并计入负载均衡算力；`BUMP_ALL_REDS(p)` 清零 `fcalls`；`ERTS_VBUMP_ALL_REDS(p)` 清零 `fcalls` 并把余额累入 `virtual_reds`（强制让出而不虚增真实吞吐）。

Trap 接力五步闭环：读 `ERTS_BIF_REDS_LEFT(p)` 算本片上限并扣归约 → 未完则把续跑参数（纯 Erlang 项或包装 C 状态的魔术二进制引用）装入 `x_reg_array.d[0..arity-1]` → 置 `p->freason = TRAP` 返回 `THE_NON_VALUE` → BeamAsm 保存存活 X 寄存器交还 `erts_schedule()` 回插队尾 → 下片切入直跳 `Export` 续跑。进程在排队间隙遭 `exit(Pid, kill)` 强杀时，挂于 `MSO(p)` 的魔术二进制会在销毁堆外链表时自动执行 `dtor`，释放 C 堆缓冲或第三方上下文。

![BIF_TRAP 让出时序：魔术二进制跨片续跑](assets/11-timers-bif-trapping-sys-io/fig-04.svg)

### 2.2 手工让出三梯度：`lists`、`re`、编解码与 `ets:select` 切片常数

1. **无状态自重入与自适应状态机（`erl_bif_lists.c`）** [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_lists.c)：`lists:reverse/2` 仅用 `(剩余 list, 已逆转 tail)` 表达进度，堆剩余超 8 词走 `onheap` 按 `60` 单元/归约（满片 240,000 节点），堆尽切 `alloc` 按 `40` 单元/归约（满片 160,000 节点），耗尽后直接 `BIF_TRAP2` 重入自身（2,000,000 元素分 9–13 片）。`erlang:'++'/2` 借魔术二进制存 `ErtsAppendContext`（32/60/40）；`erlang:'--'/2` 内置 7 阶段状态机，任一侧不超 16 线性扫描，双侧超 16 则将右表建红黑树多重集压复杂度至 $`O((M + N) \log N)`$。
2. **封存第三方 C 引擎（`erl_bif_re.c`）** [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_re.c)：OTP 定制 PCRE2 植入 `pcre2_get_loops_left()` 与重启快照。`re:run/2,3` 以 `LOOP_FACTOR = 16` 换算预算，单满片严格封顶 64,000 次循环；遇 `PCRE2_ERROR_LOOP_LIMIT` 时将 `RestartContext` 装入魔术二进制并 `BIF_TRAP3` 跳至 `re_match_trap_export`（1,000,000 次回溯切 16 片）。面向不可信正则仍宜传 `{match_limit, N}` 与 `{match_limit_recursion, M}` 止损。
3. **多阶段编解码与表扫描（`external.c`、`dist.h`、`erl_db*.c`）** [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.c)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.c)：`binary_to_term/1,2` 按 `B2T_BYTES_PER_REDUCTION = 128`（满片 500.0 KiB）与 `MEMCPY_FACTOR = 8` 推进 `B2TSize` → `B2TDecodeInit` → `B2TDecode*`（10 MiB 切 21 片）；`term_to_binary/1,2` 以 `LOOP_FACTOR = 32` 编码、用 YCF `erts_qsort_ycf_gen_*` 排大 Map 键，`[compressed]` 按 `262,144 B`（256 KiB）每块满片让出（10 MiB 切 40 块）；`ets:select` 在哈希表设 `MAX_SELECT_CHUNK_ITERATIONS = 1,000`、在 `ordered_set` 设 `CONTEXT_REDS * 10 = 40,000`，耗尽时释放表/桶锁并维持临时 `fixtable`，以 Continuation 跳往 `ets_select_trap_1`。

### 2.3 YCF 自动协程转换、`erts_ycf_trap_driver` 与三类工程陷阱

手工维护几十个阶段的状态机极易漏掉释放分支。OTP 的 Yielding C Fun（YCF，`erts/lib_src/yielding_c_fun/`）在编译期将标有 `YCF_CONSUME_REDS(1)` 的常规 C 函数转换为带堆帧结构体的协程三件套：`*_ycf_gen_yielding`、`*_ycf_gen_continue` 与 `*_ycf_gen_destroy` [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/AutomaticYieldingOfCCode.md)。OTP 29.2 已将 `ets:insert/2` / `insert_new/2`、`maps:from_keys/2` / `from_list/1` / `keys/1` / `values/1` 及 `erts_qsort` 交由 YCF 托管 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)，常规路径统一复用 `erts_ycf_trap_driver()`（`utils.c:3691–3820`） [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/utils.c)：

```c
/* erts/emulator/beam/utils.c:3733-3818 (OTP 29.2 骨架) */
long nr_of_reductions = DBG_RANDOM_REDS(iterations_per_red * ERTS_BIF_REDS_LEFT(p), (Uint)&p);
if (is_internal_magic_ref(bif_args[0]) &&
    ERTS_MAGIC_BIN_DESTRUCTOR(state_bin) == erts_ycf_trap_driver_dtor) {
    erts_set_gc_state(p, 1); /* 续跑前恢复 GC */
    ret = state_holder->ycf_continue(&nr_of_reductions, &state_holder->trap_state, NULL);
} else {
    ret = ycf_yielding_fun(&nr_of_reductions, &trap_state, ...);
}
BUMP_REDS(p, (init_reds - nr_of_reductions) / iterations_per_red);
if (trap_state == NULL) return ret;
erts_set_gc_state(p, 0); /* 挂起期间禁 GC 保护裸 Eterm 指针 */
return erts_ycf_trap_driver_trap_helper(p, bif_args, nr_of_arguments,
                                        state_mref, BIF_TRAP_EXPORT(export_entry_index));
```

使用 YCF 需严守三条底层边界：其一，禁跨让出点保留指向 C 栈变量的指针（恢复时可能被窃取至他核），需取地址的局部结构体须改由 `YCF_STACK_ALLOC()` 在 YCF 堆帧分配（如 `erl_map.c:504` 的 `ErtsHeapFactory`）并在调试版开启 YCF `-debug` 校验；其二，YCF 不运行 C 预处理器、不展开宏，隐藏在宏里的 `return` 或 `BIF_ERROR` 会绕过状态清理导致无限重入（见相邻篇 ERL-03 对 `#12383` 的拆解）；其三，挂起期间 GC 关闭保护裸 `Eterm`，函数内手工分配的堆外资源须写入 `YCF_SPECIAL_CODE_START(ON_DESTROY_STATE)` 确保强杀时由 `erts_ycf_trap_driver_dtor` 回收。

![长耗时 BIF 切片对照：手工让出与 YCF 协程](assets/11-timers-bif-trapping-sys-io/fig-05.svg)

---

## 第 3 章 · `erl_check_io` 与 `erl_poll`：多轮询线程、调度器轮询集与 `enif_select` 协议

### 3.1 内核轮询 `ONESHOT`、Fallback 轮询集与 `timerfd` 亚毫秒等待

外部 I/O 事件由分发层 `erl_check_io.c` 与多路复用层 `erl_poll.c` 送入运行时 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CheckIO.md)[[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_check_io.c)[[18]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_poll.c)。Unix 默认启用内核轮询（Linux `epoll`、macOS/BSD `kqueue`），任意调度器线程可并发调 `erts_poll_control()` 改监听集而不唤醒 Poll 线程；不支持内核轮询的 FD 落入 Aux 线程维护的 Fallback `poll`/`select` 集合。Windows 受 `WaitForMultipleObjects` 64 句柄上限约束，按峰值动态扩建线程池且永不收缩（1,000 峰值句柄常驻 16 线程）。

为消除多线程惊群，`erl_poll.c` 在 Linux 设 `EPOLLONESHOT`（line 773）、在 BSD/macOS 设 `EV_ONESHOT`（line 957），FD 就绪即自动撤防；单轮 `erts_poll_wait()` 至多取回 `ERTS_CHECK_IO_POLL_RES_LEN = 512` 事件，状态表持细粒度锁 `fd_mtx(fd)`。Linux 下 `erl_poll.c:533–585` 另挂 `CLOCK_MONOTONIC` 的 `timerfd` 实现亚毫秒唤醒（休眠前 `timerfd_settime()` 设点、唤醒后 `timerfd_clear()` 归零）。正常负载下该双调用开销极低，但高频微定时叠加低业务负载会放大内核态占比：2026 年 2 月 `erlang/otp#10681` 报告 30 余个帧同步游戏节点（33–44 ms `send_after`）中有 3 个节点锁死 100% CPU，VTune 显示 `timerfd_settime` 占 48.5%、`epoll_wait` 占 23.5%、`check_fd_events` 占 7.7%；同案 `strace` 还抓到已失联（`enotconn`）的 `fd=153` 未关闭导致 `epoll_wait` 持续报 `EPOLLERR|EPOLLHUP` 空转打满 CPU [[30]](https://github.com/erlang/otp/issues/10681)。

### 3.2 `+IOt` / `+IOp` / `+IOs` 调优权衡与 `+A` 历史退场

OTP 21 转为专职托管 Poll 线程并在 `erl_check_io.c:2403–2536` 暴露三组开关：
- **`+IOt <N>`（`+IOPt`）**：Poll 线程数，默认 1，上限 `1024`；`msacc` `check_io` 占比近 60%–70% 时按 2 → 4 → 8 阶梯调大。
- **`+IOp <M>`（`+IOPp`）**：内核 `ErtsPollSet` 数，默认 1，要求 `no_poll_threads >= no_pollsets`，按 `fd_hash(fd) % erts_no_pollsets` 分发；仅在 `perf` 见内核 `ep->mtx` 争用时调大。
- **`+IOs true | false`（默认 `true`）**：调度器轮询集，对高频 `{active, true}` 套接字与高频 `enif_select_read` FD 关 `ONESHOT`（水平触发）并由普通调度器空闲或每 `2 * CONTEXT_REDS` 顺手拉取，借 `erts_port_task_outstanding_io_tasks == 0` 防重复拉取、省高频 `epoll_ctl`。但如相邻篇 ERL-09 拆解的 RabbitMQ `#4759`，高并发转发下可能引发调度器饥饿，改 `+IOs false` 配 `+IOt` 即可恢复。

OTP 21 已将原生文件 I/O（`prim_file`）迁入 Dirty I/O（`+SDio`，默认 10 线程），旧参数 `+A`（默认 1）仅对调用遗留 `driver_async()` 的第三方 Port 驱动生效。

### 3.3 `enif_select` 单次触发与 `ERL_NIF_SELECT_STOP` 两阶段安全关停

不同于老式 Port `driver_select()` 的持久订阅，现代 NIF 使用的 `enif_select()` / `enif_select_x()`（`erl_check_io.c:1227–1535`）直接按单次触发设计，与内核 `ONESHOT` 一一契合 [[25]](https://www.erlang.org/doc/apps/erts/erl_nif.html)：非阻塞调用遇 `EAGAIN` 后注册 `READ | WRITE`（或 Linux/poll 下的 `ERROR` 与 `CUSTOM_MSG`），就绪即向目标进程投递消息并自动撤防；主动超时放弃则调 `ERL_NIF_SELECT_CANCEL`，返回值按位告知是否仍可能有迟到就绪消息在途。

最关键的安全底线是防「关后复用串号」：若工作线程在 Poll 线程尚未将旧 `fd = 42` 踢出轮询集前就直接 `close(42)`，新 `accept()` 复用的 `fd = 42` 便会误收旧连接事件。因此凡经 `enif_select` 注册过的 FD，NIF 不可直接 `close(fd)`，须走 `ERL_NIF_SELECT_STOP` 两阶段协议：
1. 若 `fd` 当前未挂 pollset 或可立即安全摘除，ERTS 当场同步调用资源 `stop` 回调执行 `close(fd)`，返回 `ERL_NIF_SELECT_STOP_CALLED`。
2. 若 `fd` 正处于用户态轮询集或由 Poll 线程处理，ERTS 标记待停并返回 `ERL_NIF_SELECT_STOP_SCHEDULED`，待 Poll 线程安全剔除后异步触发 `stop` 回调关描述符。

需留意从 Dirty I/O 线程触发快路径 `STOP_CALLED` 时，`stop` 回调会在不含普通业务进程 `c_p` 的回调环境中执行，因此 `stop` 回调只宜做纯底层描述符与 C 内存释放。

![enif_select 状态机：单次触发与安全关停](assets/11-timers-bif-trapping-sys-io/fig-06.svg)

---

## 第 4 章 · 现代 `socket` NIF、`inet_drv` 对照与 OTP 29 `recvmmsg` / `sendmmsg` 批量 I/O

### 4.1 绕开 Port 中转：`inet_drv` vs `prim_socket_nif.c` 与四种网络路径对照

传统 `gen_tcp` / `gen_udp` 构建在 Linked-in Port 驱动 `inet_drv.c` 之上，每连接占用 Port 表项、Port 互斥锁与输入队列，收发需在进程与 Port 间二次调度。OTP 22 引入并演进至 OTP 29 的现代 `socket` 模块（`socket.erl` + `prim_socket_nif.c` + `unix_socket_syncio.c`）全面绕开 Port [[19]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_socket_nif.c)[[22]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/socket.erl)：每个套接字仅是一个带独立 `readMtx`/`writeMtx` 细粒度锁的 `ESockDescriptor` NIF Resource；调用进程直接在当前普通调度器发起非阻塞系统调用，就绪数据零消息直返，仅遇 `EAGAIN` 时经 `enif_select` 返回 `{select, {select_info, Tag, SelectHandle}}`，唤醒后收到 `{'$socket', Socket, select, SelectHandle}` 再读。

| 网络 I/O 路径 | 底层载体 | 读就绪路径 | 写阻塞通知 | 适用边界 |
|---|---|---|---|---|
| `gen_tcp` / `gen_udp`（默认） | `inet_drv` Port | Poll → Port `ready_input` → 消息 | Port 队列 + `driver_select` | 成熟 `{active, N}` / `{packet, ...}` 常规 TCP/TLS |
| `gen_tcp`（`{inet_backend, socket}`） | 包装进程 + `socket` NIF | 状态机进程调 `socket:recv` 转发 | `enif_select` 投递状态机 | 兼容 `gen_tcp` API 复用新能力，多一层进程转发 |
| 直调 `socket:recv/send` | `prim_socket_nif.c` Resource | 普通核直调 `recv(2)` 零消息直返 | 遇 `EAGAIN` 挂 `enif_select` | 无 Port 锁、支持 `cmsg`/`SO_REUSEPORT`，极低延迟 |
| OTP 29 `recvmmsg` / `sendmmsg` | `prim_socket_nif.c` + `heapPool` | 单次 syscall 收发至多 1,024 条 | `<= 64` 留普通核，`> 64` 切脏核 | Linux/BSD 高 PPS UDP/QUIC/RTP 吞吐最优 |

### 4.2 接收缓冲生命周期：`recv_create_bin` 75% / 4 KiB 裁切与 `SocketTArrayInt`

调用 `socket:recv(Sock, 0)` 时无法预知到达字节数，NIF 按 `{otp, rcvbuf}`（Unix 默认 `ESOCK_RECV_BUFFER_SIZE_DEFAULT = 8192 B`）申请临时 `ErlNifBinary`。为根治 `#6152` 子二进制钉死大块缓冲的缺陷，OTP 29.2 在 `unix_socket_syncio.c:9835–9865` 用三段式 `recv_create_bin()` 平衡零拷贝与内存回收 [[20]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/unix/unix_socket_syncio.c)：

```c
/* erts/emulator/nifs/unix/unix_socket_syncio.c:9835-9865 (OTP 29.2) */
static BOOLEAN_T recv_create_bin(ErlNifBinary *bufP, size_t size, ErlNifBinary *binP)
{
    if (size >= bufP->size) {
        *binP = *bufP; bufP->data = NULL; return TRUE; /* 1. 读满：零拷贝直交 */
    } else if (size >= (bufP->size & ~4095) ||
               size >= (bufP->size >> 1) + (bufP->size >> 2)) {
        *binP = *bufP; bufP->data = NULL;
        return REALLOC_BIN(binP, size); /* 2. 余量 <4 KiB 或 >=75%：就地收缩 */
    } else {
        /* 3. 稀疏小包：分配精确大小新二进制拷贝并复用原缓冲 */
    }
}
```

对默认 8,192 B 缓冲而言，读满 8,192 B 走零拷贝，6,144–8,191 B 就地收缩，低于 6,144 B 拷贝成紧致小二进制并复用原缓冲，无论小包怎么长留都不会钉死整块接收缓冲。辅助路径上，`socket_tarray.c` 提供 `SocketTArrayInt` 动态数组，容量不足按 `max(2 * sz, 2 * needs)` 扩容，结束时经 `enif_make_list_from_array`（`MKLA`）一次性正序构造返回列表，避免反复逆序拼接 [[21]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/socket_tarray.c)。

### 4.3 OTP 29 `recvmmsg/6` 与 `sendmmsg/4`：单池分配、阈值 64 切脏核与十万 PPS 拐点

针对高 PPS UDP 负载（WebRTC/RTP、QUIC、DNS、遥测），OTP 29（`PR #10564`，2026 年 3 月）在 Linux 与 BSD 变体上落地 `socket:recvmmsg/6` 与 `socket:sendmmsg/4`（macOS/Windows 返 `{error, notsup}`） [[29]](https://github.com/erlang/otp/pull/10564)，由三条硬边界支撑：单批上限 `ESOCK_MMSG_MAX = 1024`（对齐 `UIO_MAXIOV`）；`essio_recvmmsg()`（`unix_socket_syncio.c:4156–4188`）单次 `MALLOC` 连续切出 7 段 `heapPool`（载荷/控制 `ErlNifBinary`、地址、`mmsghdr`、`iovec` 与原始字节区），仅对实际收到的 `readResult` 条调用 `recv_create_bin()` 并在 `MSG_TRUNC` 钳制长度；普通调度器批大小逾 `ESOCK_MMSG_DIRTY_THRESHOLD = 64`（`prim_socket_nif.c:516, 6726, 7510`）时自动调用 `enif_schedule_nif(..., ERL_NIF_DIRTY_JOB_IO_BOUND, ...)` 移交 Dirty I/O 核，不超 64 则留在普通核直跑。

![socket NIF 批收发时序：直读与超阈值切脏核](assets/11-timers-bif-trapping-sys-io/fig-07.svg)

以 100,000 PPS 数据报模型量化拐点（单次 syscall + NIF 进出 0.80 us，每包拷贝编码 0.35 us，切脏核移交 6.00 us，见 `calc/11.py`）：

| 批大小 `vlen` | 执行调度器 | 每秒 syscall 次数 | 调用降幅 | 估算 CPU（ms/s） | 相对单包降幅 |
|---|---|---|---|---|---|
| 1（单包 `recvmsg`） | Normal | 100,000 | 1.0x | 115.00 ms/s | 基线 |
| 16 | Normal | 6,250 | 16.0x | 40.00 ms/s | -65.2% |
| 32 | Normal | 3,125 | 32.0x | 37.50 ms/s | -67.4% |
| 64（阈值上沿） | Normal | 1,563 | 64.0x | 36.25 ms/s | -68.5% |
| 128（刚跨阈值） | Dirty I/O | 782 | 127.9x | 40.32 ms/s | -64.9% |
| 256 | Dirty I/O | 391 | 255.8x | 37.66 ms/s | -67.3% |
| 1,024（`ESOCK_MMSG_MAX`） | Dirty I/O | 98 | 1,020.4x | 35.67 ms/s | -69.0% |

拐点呈非单调性：`vlen = 64` 兼得 64x syscall 削减与零脏核移交（CPU 降 68.5%）；升至 128 因脏核移交反弹至 40.32 ms/s，需增至 512–1,024 才重新摊薄切换开销。

### 4.4 定时与网络 I/O 综合选型树

高并发本地定时落地 `erlang:send_after/3`（防过期消息用 `start_timer/3`），心跳加抖动，跨核取消传 `[{async, true}, {info, false}]`；Linux/BSD 高 PPS UDP 直用 `socket` 批收发（低延迟 `vlen <= 64`，极端突发 `256–1,024`）；常规 TCP/TLS 用 `gen_tcp`/`ssl`（可灰度 `{inet_backend, socket}`），按 `msacc` 调 `+IOt`/`+IOp` 并在遇饥饿时核验 `+IOs false`。

![定时与网络 I/O 选型树：按负载定接口与轮询](assets/11-timers-bif-trapping-sys-io/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：跨核取消挂死、解码让出破堆与套接字缓冲失控

以下三起公开事故全部核对于 Erlang/OTP 官方 Issue 与 PR 一手代码补丁；末节以明确声明的示意算例将三类机制放进同一 16 核 20 万连接网关量化收口。

### 5.1 【公开事故】Erlang/OTP 跨调度器同步 `cancel_timer/2` 遗漏回复致进程永久挂死（`PR #4932`，2021）

- **现象与一手证据**：2021 年 6 月，Erlang/OTP 合入 `PR #4932`（`OTP-17472`，覆盖 OTP 22.3.4.21、23.3.4.3 与 24.0.3） [[26]](https://github.com/erlang/otp/pull/4932)：进程调用 `erlang:cancel_timer(TRef, [{info, false}])`（默认 `{async, false}`），当 `TRef` 归属他核且目标非调用者自身时，调用进程永久挂死。
- **机制根因**：同步跨核取消会让调用侧分配 `rref` 并 `ERTS_BIF_PREP_TRAP1(..., erts_await_result, c_p, rref)` 挂起等回信；修复前归属核 `access_sched_local_btm()` 只判 `if (!info) return am_ok;`，漏掉 `async` 前提而跳过 `send_sync_info()`，令调用进程永久沉睡（单核与同核测试无法触发）。
- **修复与启示**：补丁收紧为 `if (async && !info)` 并回传 `{rref, ok}`，增补跨核用例 `cancel_timer_sync/1`。生产凡无需余时均应传 `[{async, true}, {info, false}]`。

### 5.2 【公开事故】Erlang/OTP `binary_to_term/1` 预分配后触发 BIF Trap 致堆外链表损坏崩溃（`#11404` / `PR #11425`，2026）

- **现象与一手证据**：2026 年 7 月，`erlang/otp#11404` 披露波及 OTP 26.2.5.15 至 29.0 全部版本的段错误事故 [[27]](https://github.com/erlang/otp/issues/11404)：30 个进程循环解码不足 200 B 的紧凑嵌套元组，在随机归约偏移下于 GC `sweep_off_heap` 崩溃。
- **机制根因**：`B2TDecodeInit` 原以 `ctx->b2ts.extsize > ctx->reds` 决定是否提前导出 `B2TContext`；跳过导出后开启 `erts_factory_proc_prealloc_init()` 锁住预分配堆区，但在极窄剩余归约窗口内解码仍耗尽预算并回退 `HAlloc()` 挂魔术二进制，破坏进程 `MSO` 链表致 GC 崩溃。
- **修复与启示**：2026 年 8 月 `PR #11425`（见 OTP 29.2 `external.c:2044–2055`）在不提前导出分支将预算拔高至 `INT_MAX / B2T_MEMCPY_FACTOR` 杜绝二次导出，并遍历 `1..CONTEXT_REDS` 全归约偏移回归测试。

### 5.3 【公开事故】Erlang/OTP `socket:recv/2` 子二进制滞留整块 `{otp, rcvbuf}` 引发 50 GB VSZ 耗尽与断言中止（`#6152` / `PR #7465`，2022–2023）

- **现象与一手证据**：2022 年 7 月，`erlang/otp#6152` 披露 OTP 25 `socket` NIF 将 `{socket, rcvbuf}` 与 `{otp, rcvbuf}` 同设 10 MiB 后，收 5,000 次 65 B 载荷（共 317.38 KiB）令虚拟内存冲向 50 GB（精确 48.83 GiB，放大 161,319 倍）；触限后 `ESOCK_ASSERT(ALLOC_BIN(...))` 直接产 C coredump 而非 `erl_crash.dump` [[28]](https://github.com/erlang/otp/issues/6152)。
- **机制根因**：旧版 `socket:recv(Sock, 0)` 按完整 `{otp, rcvbuf}` 分配堆外 `Refc Binary` 并直返 Sub-binary；超 64 B 的小包一旦被留存，整块 10 MiB 缓冲即被永久钉住。
- **修复与启示**：2023 年 7 月 `PR #7465` 改为收缩缓冲并演进为 OTP 29.2 的三段式 `recv_create_bin()`。线上需严格分离内核 `{socket, rcvbuf}` 与用户态 `{otp, rcvbuf}`。

### 5.4 【示意】16 核 20 万连接网关在定时器风暴、10 MiB 解码与 20 万 PPS UDP 下的量化收口算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，由 `calc/11.py` 按 OTP 29.2 常数复算）。

- **场景与内存基线**：16 核网关承载 200,000 条并发连接，每连接持 1 个 30 s `send_after` 心跳（立即数，落 `Later` 轮）与 1 个 3 s `start_timer` 超时（包装消息，落 `Soon` 轮并命中快池），叠加 10 MiB `binary_to_term/1` 解码（66.7 ms）与 200,000 PPS UDP 上报。16 个时间轮占 4.02 MiB、20 万心跳占 28.99 MiB、20 万超时占 47.30 MiB，总定时静态内存 80.31 MiB。
- **治理前叠加恶化**：200,000 心跳重连对齐同毫秒时，单核单槽涌入 12,500 项，被迫连续让出 125 轮 `erts_bump_timers()`；10 MiB 无切片解码基线独占 66.7 ms；200,000 PPS 单包 `recvmsg`（`vlen = 1`）每秒耗 200,000 次 syscall 与 230.00 ms/s CPU。
- **治理后量化收敛**：心跳加 ±5 s 随机抖动后，每核每毫秒降至 1.25 项零让出清空，批量取消改 `[{async, true}, {info, false}]`；`binary_to_term/1` 按 500.0 KiB/片切 21 片，连续占用缩短 21 倍至 3.18 ms 以内；启用 OTP 29 `recvmmsg/6`（`vlen = 64`）留普通核直跑，syscall 降至 3,125 次/秒（-64x），CPU 降至 72.50 ms/s（-68.5%）。

![二十万连接网关两帧对照：同步风暴与抖动批收发收敛](assets/11-timers-bif-trapping-sys-io/fig-09.svg)

---

## 第 6 章 · Runbook：定时器、BIF 抢占与系统 I/O 线上巡检清单

- [ ] **核对单调时钟与跳变模式**：查 `erlang:system_info(time_warp_mode)` 与 `time_correction`，确认 `multi_time_warp` 与 `true`；清查遗留 `+C no_time_warp`，防 NTP 校时引发长周期 1% 定时频偏。
- [ ] **抽样高频定时同毫秒聚集**：限流运行 `recon_trace:calls({erlang, send_after, '_'}, 500)`；若万级连接共享整数秒相位触发百轮 `erts_bump_timers()` 让出，立即在心跳与退避中加 ±10%–20% 随机抖动。
- [ ] **审计跨核取消与 `timer_server` 队列**：无需余时的 `cancel_timer` 统一改 `[{async, true}, {info, false}]`；采样 `timer_server` 邮箱深度，持续超 100 时把热点迁回原生 BIF 定时。
- [ ] **排查 `timerfd_settime` 与僵尸 FD 空转**：内核态 `sy` 异常偏高时抓 10 s `perf top`；若 `timerfd_settime` + `epoll_wait` 超 30%（参照 `#10681`），合并高频微定时并用 `strace -e epoll_wait` 清理持续报 `EPOLLERR|EPOLLHUP` 的失效连接。
- [ ] **挂载 `long_schedule` 捕捉阻塞点**：诊断期启 `erlang:system_monitor(Pid, [{long_schedule, 30}])`（异步落盘防反压）；超 30 ms 时按 MFA 排查未切片 NIF 或未设 `{match_limit, N}` / `{match_limit_recursion, M}` 的 `re:run/3`。
- [ ] **核查 OTP 版本规避破堆缺陷**：OTP 26.2.5.15–29.0 且高频调用 `binary_to_term/1` 的节点，优先滚动升级至含 `PR #11425`（`#11404`）的 OTP 29.1+ 或对应维护版。
- [ ] **用 `msacc` 评估 Poll 线程饱和度**：执行 `msacc:start(3000), msacc:print(), msacc:stop().`；`poll` 线程 `check_io` 持续超 60% 时按 2 → 4 → 8 增 `+IOt`，仅见内核 `ep->mtx` 争用再增 `+IOp`（保持 `+IOt >= +IOp`）。
- [ ] **压测核验 `+IOs` 内联轮询开关**：高并发代理或转发节点在压测基线对比 `+IOs true` 与 `+IOs false +IOt 4` 的吞吐、P99 与 `msacc` 占比，验证消除饥饿后再灰度固化。
- [ ] **清理旧版 `+A` 异步线程配置**：查 `erlang:system_info(thread_pool_size)`；确认无 `driver_async()` 遗留 Port 驱动后将 `+A` 归 1，文件与阻塞 I/O 并发度交由 `+SDio` 管理。
- [ ] **审计自研 NIF 的 `enif_select` 关停协议**：核查所有 `enif_select` NIF，确认无绕过 `ERL_NIF_SELECT_STOP` 直接 `close(fd)` 的路径，且 `stop` 回调仅做纯底层描述符与 C 资源释放。
- [ ] **核对 `socket` NIF 双缓冲分离配置**：按带宽时延积调内核 `{socket, rcvbuf}`，用户态 `{otp, rcvbuf}` 保持贴近单次读包尺寸（8 KiB–64 KiB），防小包额外拷贝或旧版内存放大。
- [ ] **阶梯压测校准 OTP 29 `recvmmsg` / `sendmmsg` 拐点**：高 PPS UDP 服务按 `vlen = 16 / 32 / 64 / 128 / 256 / 512` 压测，采集 `strace -c`、普通核与脏核利用率；低延迟卡 `vlen <= 64`，验证 `vlen >= 256` 净收益后再放量并留 1 分钟内回滚方案。

---

## 延伸阅读

- 本书相邻篇：[ERL-02 Binary 四种内部表示与 Refc 陷阱](./02-binaries-subbin-refc-bitstrings.md)、[ERL-03 Map 与 OTP 29 Native Records](./03-tuples-lists-maps-records.md)、[ERL-09 4000 归约抢占与 Run Queue 均衡](./09-scheduler-reductions-preemption.md)、[ERL-10 Port、NIF 与 Dirty Scheduler 隔离](./10-dirty-schedulers-nifs-ports.md)、[ERL-12 每进程分代复制 GC 与 MSO](./12-per-process-gc-generational-mso.md)、[ERL-22 生产追踪与 msacc 诊断](./22-tracing-recon-crash-dumps-observer.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Go `netpoll` 与四叉堆定时器）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（Tokio 分层时间轮与 `mio` / `epoll`）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（事件循环与无 GIL 并发边界）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（线上运行时系统调用与尾延迟治理）。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_time.h` — Two-Level Timer Wheel Bits, Spans & `ErtsTWheelTimer` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_time.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_time.h)

[2] Erlang/OTP Team. `erts/emulator/beam/time.c` — Per-Scheduler Soon/Later Timer Wheel & `erts_bump_timers` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/time.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/time.c)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_time_sup.c` — Monotonic Time, Time Correction & Time Warp Modes (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_time_sup.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_time_sup.c)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_hl_timer.h` — High-Level Timer Service Interface (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_hl_timer.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_hl_timer.h)

[5] Erlang/OTP Team. `erts/emulator/beam/erl_hl_timer.c` — BIF Timer Service, Pre-Allocation Slab & Lock-Free Canceled Queue (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_hl_timer.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_hl_timer.c)

[6] Erlang/OTP Team. `erts/emulator/beam/bif.h` — `BUMP_REDS`, `ERTS_VBUMP_ALL_REDS` & `BIF_TRAP0..4` Macros (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.h)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_bif_lists.c` — Yielding `lists:reverse/2`, `erlang:'++'/2` & `erlang:'--'/2` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_lists.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_lists.c)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_bif_re.c` — PCRE2 Loop Limit Slicing & `re_match_trap` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_re.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_re.c)

[9] Erlang/OTP Team. `erts/emulator/beam/external.c` — Trapping `binary_to_term`, `term_to_binary` & GH-11404 Fix (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c)

[10] Erlang/OTP Team. `erts/emulator/beam/dist.h` — `TERM_TO_BINARY_LOOP_FACTOR = 32` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h)

[11] Erlang/OTP Team. `erts/emulator/beam/erl_db.c` — `ets_select_trap_1` & Table Fixation Trapping (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.c)

[12] Erlang/OTP Team. `erts/emulator/beam/erl_db_hash.c` — `MAX_SELECT_CHUNK_ITERATIONS = 1000` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.c)

[13] Erlang/OTP Team. `erts/emulator/beam/utils.c` — `erts_ycf_trap_driver` & Destructor Cleanup (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/utils.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/utils.c)

[14] Erlang/OTP Team. `erts/emulator/beam/erl_map.c` — YCF-Transformed Map BIFs (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)

[15] Kjell Winblad / Erlang/OTP Team. Automatic Yielding of C Code (Yielding C Fun Internal Doc, OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/AutomaticYieldingOfCCode.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/AutomaticYieldingOfCCode.md)

[16] Lukas Larsson / Erlang/OTP Team. Checking for I/O Events (CheckIO Internal Doc, OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CheckIO.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CheckIO.md)

[17] Erlang/OTP Team. `erts/emulator/sys/common/erl_check_io.c` — Poll Threads (`+IOt`/`+IOp`/`+IOs`) & `enif_select_x` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_check_io.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_check_io.c)

[18] Erlang/OTP Team. `erts/emulator/sys/common/erl_poll.c` — `EPOLLONESHOT`, `EV_ONESHOT` & `timerfd` Sub-Millisecond Wait (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_poll.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_poll.c)

[19] Erlang/OTP Team. `erts/emulator/nifs/common/prim_socket_nif.c` — Socket NIF & `ESOCK_MMSG_DIRTY_THRESHOLD = 64` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_socket_nif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/prim_socket_nif.c)

[20] Erlang/OTP Team. `erts/emulator/nifs/unix/unix_socket_syncio.c` — `ESOCK_MMSG_MAX = 1024`, `heapPool` & `recv_create_bin` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/unix/unix_socket_syncio.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/unix/unix_socket_syncio.c)

[21] Erlang/OTP Team. `erts/emulator/nifs/common/socket_tarray.c` — `SocketTArrayInt` Dynamic Term Array (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/socket_tarray.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/nifs/common/socket_tarray.c)

[22] Erlang/OTP Team. `lib/kernel/src/socket.erl` — Modern `socket` API, `select_handle` & `recvmmsg`/`sendmmsg` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/socket.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/socket.erl)

[23] Erlang/OTP Team. `lib/stdlib/src/timer.erl` — OTP 25+ BIF-Backed `timer` Module (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/timer.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/timer.erl)

[24] Erlang/OTP Team. Time and Time Correction in Erlang — ERTS User's Guide (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/time_correction.html](https://www.erlang.org/doc/apps/erts/time_correction.html)

[25] Erlang/OTP Team. `erl_nif` Reference Manual — `enif_select` & `enif_schedule_nif` (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_nif.html](https://www.erlang.org/doc/apps/erts/erl_nif.html)

[26] Erlang/OTP PR #4932. Fix `erlang:cancel_timer(_, [{info, false}])` remote scheduler hang (`OTP-17472`, 2021) [https://github.com/erlang/otp/pull/4932](https://github.com/erlang/otp/pull/4932)

[27] Erlang/OTP Issue #11404. `binary_to_term/1` trap after `HeapFactory` preallocation corrupts off-heap list (`PR #11425`, 2026) [https://github.com/erlang/otp/issues/11404](https://github.com/erlang/otp/issues/11404)

[28] Erlang/OTP Issue #6152. Socket NIF `recv` buffer sub-binary OOM & `ESOCK_ASSERT` abort (`PR #7465`, 2022–2023) [https://github.com/erlang/otp/issues/6152](https://github.com/erlang/otp/issues/6152)

[29] Erlang/OTP PR #10564. Add `recvmmsg` and `sendmmsg` support for batch socket operations (OTP 29, 2026) [https://github.com/erlang/otp/pull/10564](https://github.com/erlang/otp/pull/10564)

[30] Erlang/OTP Issue #10681. High-frequency 33 ms `send_after` timers (`timerfd_settime` 48.5%) & unhandled `EPOLLERR|EPOLLHUP` spin (2026) [https://github.com/erlang/otp/issues/10681](https://github.com/erlang/otp/issues/10681)

---

上一篇：[ERL-10｜调度、抢占与外部边界｜Port、NIF、Dirty Scheduler 隔离与 enif_consume_timeslice](./10-dirty-schedulers-nifs-ports.md) · [目录](./README.md) · 下一篇：[ERL-12｜并发存储与内存回收｜每进程分代复制 GC、Fullsweep 触发与 MSO 堆外清单](./12-per-process-gc-generational-mso.md)
