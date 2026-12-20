# ERL-05｜值、进程与邮箱｜异步信号队列、选择性接收优化与 EEP 76 优先消息

> **一句话**：BEAM 把所有进程间通信统一为保序异步信号，用「外/中/内」三段队列解耦收发锁、用 64 槽哈希缓冲与 `off_heap` 隔断高扇入争用与 GC 扫队、用 `beam_ssa_recv` 标记将选择性接收从 $`O(N)`$ 压到 $`O(1)`$，并在 OTP 28/29 通过 EEP 76 优先消息打通长邮箱下的亚毫秒控制面通道。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的三段式进程信号队列（`sig_inq` / `sig_qs.cont` / `sig_qs.first`）、64 槽并发外队列缓冲（`ErtsSignalInQueueBufferArray`）、`message_queue_data` 的 `on_heap`/`off_heap` 切换与 GC 交互、编译器跨函数 `recv_marker` 优化（`beam_ssa_recv.erl`）及 EEP 76 优先消息双标记机制（`pq_end`/`pq_cont`）拆解到源码行级，帮助定位「长邮箱触发 GC 死亡螺旋」「多对一汇聚写锁拥堵」「未优化选择性接收吃干单核」「高积压下流控与退出信号饿死」四类线上故障。
>
> 使用方式：可顺读建立从消息发送、三段队列流转、接收匹配到优先插队的完整模型，也可对照末节 Runbook 排查线上邮箱异常。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（三段式队列解耦收发锁与控制信号）**：OTP 29.2 将消息、退出、监控、链接与 `process_info` 等 21 类操作统一封装为 `ErtsSignal`，经外队列 `sig_inq`（`MSGQ` 锁）→ 中队列 `sig_qs.cont`（`MAIN` 锁）→ 内队列 `sig_qs.first`（`receive` 唯一视图）流转 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h)[[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)。非消息跳链 `nmsigs` 与单轮 100 归约偏好上限（占 4000 归约时间片 2.5%）令控制信号直达处理，无需逐条遍历普通消息 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)。
- **结论 2（`off_heap` 兼得零 GC 扫队与 64 槽缓冲）**：OTP 29.2 默认仍为 `SPO_ON_HEAP_MSGQ`（`on_heap`） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。积压 100,000 条 256 B 消息（25.60 MB）时，`on_heap` 单次 Minor GC 扫队约 16.00 ms，`off_heap` 则完全跳过 `sig_qs`（0.00 ms） [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)。且仅 `off_heap` 下外锁争用超 50 次才安装 64 槽缓冲，32 核基准 16 发送者测得 520x 接收吞吐 [[21]](https://www.erlang.org/blog/parallel-signal-sending-optimization/)[[24]](https://github.com/erlang/otp/pull/5020)。
- **结论 3（`recv_marker` 压扫描至 $`O(1)`$，受 8 槽约束）**：未优化选择性接收每跳过一条消息由 `loop_rec_end` 扣 1 归约 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_msg.cpp)，逆序收 10,000 条应答需扫 49,995,000 次（2.500 s）。`beam_ssa_recv` 插桩四条标记指令并支持 `gen:send_request/3` 跨函数传播 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl)[[25]](https://github.com/erlang/otp/pull/6739)，但每进程仅 8 槽，超限按 LRU 覆写退回线性扫描。
- **结论 4（EEP 76 靠自愿授信与双标记实现亚毫秒插队）**：OTP 28/29.2 的 EEP 76 要求接收方通过 `alias([priority])`、`monitor/3` 或 `link/2` 主动授信，在单条内队列内以 `pq_end` 与 `pq_cont` 划出队头优先区 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)[[16]](https://www.erlang.org/eeps/eep-0076)。在 20,000 msg/s 下对 100,000 条积压，紧急通知延迟从 5,000.00 ms 压至 0.05 ms（100,000x），且兼容 `recv_marker` [[26]](https://github.com/erlang/otp/pull/9269)。
- **结论 5（线上事故多发于隐式放大链）**：分布网延迟解码叠加 `on_heap` 曾致 100k → 4k msg/s 的 25 倍 GC 减速 [[27]](https://github.com/erlang/otp/issues/6012)；旧 `gen_tcp:send` 迫使 RabbitMQ、`epgsql`、`emqtt` 绕调 `port_command` 致 OTP 26 连接失效 [[28]](https://github.com/erlang/otp/issues/7130)；`on_heap` 切 `off_heap` 过渡期漏拉外队列曾触发 `SIGSEGV` [[29]](https://github.com/erlang/otp/issues/5933)[[30]](https://github.com/erlang/otp/pull/5934)。

![BEAM 邮箱四代演进：从单锁收发到优先插队](assets/05-signals-mailbox-priority-receive/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 进程间收发为何不死锁？高扇入为何卡锁？ | 外/中/内三段队列、`nmsigs` 跳链、64 槽哈希缓冲 | `process_info(Pid, message_queue_len)` |
| 第 2 章 | 邮箱一长为何拖垮 GC？两种模式如何切换？ | `erts_try_alloc_message_on_heap`、64 词/归约、Thread Progress | `process_flag(message_queue_data, off_heap)` |
| 第 3 章 | 选择性接收为何烧核？怎样验证编译器已优化？ | `loop_rec`/`save`、`beam_ssa_recv` 4 指令、8 槽 LRU | `erlc +recv_opt_info`、`prim_inet`/`gen` |
| 第 4 章 | 十万积压下如何让降载与退出信号亚毫秒送达？ | EEP 76 `alias([priority])`、`pq_end`/`pq_cont` | `process_info(Pid, priority_messages)` |
| 第 5 章 | 堆内 GC、选择性接收绕道与切换崩溃如何发生？ | OTP `#6012`、RabbitMQ `#7130`、OTP `#5933` + 15 万算例 | `system_monitor`（`long_message_queue`） |
| 第 6 章 | 上线前与故障中按什么量化阈值逐项治理？ | 12 项巡检、背压双阈值与灰度验证基线 | `recon` / `msacc` / `+recv_opt_info` / `+hmqd` |

---

## 第 1 章 · 异步信号统一抽象与三段式信号队列：保序、解耦与 64 槽并发缓冲

### 1.1 为什么 BEAM 把消息、退出与监控统一抽象为异步信号

Erlang 进程与 Port 间不共享可变内存，所有跨实体交互统一抽象为异步信号 [[17]](https://www.erlang.org/doc/system/ref_man_processes.html)。除普通消息（`Pid ! Msg`）外，`link`/`unlink`、`monitor`/`DOWN`、`exit`、修改 Group Leader、`is_process_alive/1`、`process_info/2`、挂起恢复、Trace、邮箱迁移（`ADJ_MSGQ`）与 `spawn_request` 回复均编码为信号入队 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h)。统一抽象旨在无死锁地守住成对发送保序（Pairwise Signal Ordering）：A 先发 S1 再发 S2 给 B，B 观测顺序必为 S1 先于 S2；不同发送者间不保序 [[22]](https://github.com/happi/theBeamBook)。早年 SMP 同步锁双进程处理 `link`/`monitor` 易引发锁序死锁，OTP 21–24 全面异步化后彻底消除。

OTP 29.2 在 `erl_proc_sig_queue.h:152–196` 与 `erl_message.h:248–288` 以联合体 `ErtsSignal` 覆盖 21 种操作码（`ERTS_SIG_Q_OP_EXIT = 0` 至 `ERTS_SIG_Q_OP_NIF_SELECT = 20`），复用 Eterm 头字标记区分三类节点 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)：

```c
/* erts/emulator/beam/erl_proc_sig_queue.h & erl_message.h (OTP 29.2) */
#define ERTS_SIGNAL_COMMON_FIELDS__     \
    struct erl_mesg *next;              \
    union { struct erl_mesg **next; void *attachment; } specific; \
    Eterm tag
typedef struct { ERTS_SIGNAL_COMMON_FIELDS__; Sint mlenoffs; } ErtsNonMsgSignal;
typedef union { ErtsSignalCommon common; ErtsNonMsgSignal nm_sig; ErtsMessageRef msg; } ErtsSignal;
```

- **本地普通消息**（`ERTS_SIG_IS_INTERNAL_MSG`）：`common.tag` 即 `m[0]`，满足 `!is_header(tag)`。
- **未解码分布网消息**（`ERTS_SIG_IS_EXTERNAL_MSG`）：`common.tag == THE_NON_VALUE`，载荷暂留 `ErtsDistExternal` 延迟解码。
- **非消息控制信号**（`ERTS_SIG_IS_NON_MSG`）：借用 `_TAG_HEADER_EXTERNAL_PID`，高位 arity 槽按 `OP`（8 bit）、`TYPE`（8 bit）与 `XTRA`（优先/别名扩展位）编码。

### 1.2 外、中、内三段队列的锁边界与跳链加速

为隔开发送写入与接收扫描/GC 的锁争用，OTP 29.2 在 `struct process`（`erl_process.h:1107, 1167–1169`）将信号队列拆作三段 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)：

```c
/* erts/emulator/beam/erl_message.h:380-405 (OTP 29.2) */
typedef struct {
    ErtsMessage *first, **last, **save;  /* 内队列头、尾与 receive 游标 */
    Sint mq_len;                         /* 内队列长度 */
    ErtsMessage *cont, **cont_last;      /* 中队列头尾：待处理混合信号 */
    ErtsMsgQNMSigs nmsigs;               /* 非消息跳链 */
    Sint mlenoffs;                       /* 末非消息后的普通消息数 */
    ErtsRecvMarkerBlock *recv_mrk_blk;
    Uint32 flags;                        /* FS_OFF_HEAP_MSGQ / FS_PRIO_MQ / FS_SET_SAVE_INFO_* */
} ErtsSignalPrivQueues;
```

1. **外队列（`p->sig_inq`）**：受 `ERTS_PROC_LOCK_MSGQ` 保护，供任意线程经 `LINK_MESSAGE`（`erl_message.h:475–488`）投递并置位 `ERTS_PSFLG_MSG_SIG_IN_Q`，滞留信号对 `receive` 不可见。
2. **中队列（`p->sig_qs.cont`）**：受进程私有 `ERTS_PROC_LOCK_MAIN` 保护。接收方调 `erts_proc_sig_fetch()` 短锁 `MSGQ` 以 $`O(1)`$ 指针拼接移走外队列即解锁；若外队列无非消息信号、中队列为空且未开接收追踪（`erl_proc_sig_queue.c:1370–1385`），直接并入内队列并累加 `mq_len += mlenoffs` [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)。
3. **内队列（`p->sig_qs.first`）**：受 `MAIN` 锁保护，仅存已收消息与 `ErtsRecvMarker`，不混入未处理控制信号。

![三段式信号队列剖面：外中内隔离解耦收发锁](assets/05-signals-mailbox-priority-receive/fig-02.svg)

外/中队列并行维护主链 `next` 与非消息跳链 `nmsigs`，每个非消息节点以 `mlenoffs` 记录紧排其前的普通消息数。即便两控制信号相隔 50,000 条普通消息，`erts_proc_sig_handle_incoming()` 仍沿跳链 $`O(1)`$ 直达并累加 `mq_len += nmsig->mlenoffs`（`erl_proc_sig_queue.c:6333`），触发 `long_message_queue` 检查而无需扫队。

### 1.3 信号处理预算与防饥饿：`ERTS_SIG_HANDLE_REDS_MAX_PREFERED`

调度派发或 `receive` 触底拉新均受单轮偏好预算 `ERTS_SIG_HANDLE_REDS_MAX_PREFERED = CONTEXT_REDS / 40 = 100` 归约（占 4000 归约时间片 2.5%）约束，防控制信号饿死业务推进。在 `erts_proc_sig_receive_helper()`（`erl_proc_sig_queue.c:7768–7868`）内：

```text
erts_proc_sig_receive_helper(c_p, fcalls, ...)
├─ 中队列空 -> 扣 4 归约，锁 MSGQ 调 erts_proc_sig_fetch()
│  ├─ 快路径新消息直入内队列 -> 解锁 MSGQ 立即返回
│  └─ 仍无信号 -> 保持锁 MSGQ 返回 NULL，交 wait_locked 原子休眠防漏唤醒
└─ 中队列非空 -> 按 100 归约偏好预算调 erts_proc_sig_handle_incoming()
   ├─ 遇 EXITING 清 F_DELAY_GC 终止；遇 SUSPENDED 或余片 <= 0 让出调度器
   └─ 内队列已有消息 -> 立即返回供 receive 匹配
```

若进程阻塞在 Dirty NIF 期间由 Dirty 信号线程代办控制信号，切回普通调度器时经 `erts_proc_sig_do_wait_dirty_handle_signals__()`（`erl_proc_sig_queue.c:9627–9678`）等待 `FS_HANDLING_SIGS` 清除，避免双线程并发改写 `sig_qs`。

### 1.4 64 槽外队列并发缓冲：`ErtsSignalInQueueBufferArray` 的自适配设计

多核发送者并发压向同一汇聚进程时，会集中撞在目标唯一的 `MSGQ` 锁上。OTP 25（PR `#5020`，Kjell Winblad）引入按需安装的 64 槽外队列缓冲数组 [[21]](https://www.erlang.org/blog/parallel-signal-sending-optimization/)[[24]](https://github.com/erlang/otp/pull/5020)：

1. **按发送者哈希落槽保序**：利用成对保序仅约束同发送者，`erts_proc_sig_queue_try_enqueue_to_buffer()`（`erl_proc_sig_queue.c:10261–10380`）计算 `slot = erts_internal_hash(from) % 64`。64 个槽位各自缓存行对齐并配独立 `slot->b.lock`，消除伪共享。
2. **64-bit 原子位图 `nonempty_slots` 批扫**：64 槽对齐单个 64-bit 原子字。空槽入队置位对应 bit；接收方排空时一次 `erts_atomic64_xchg_mb(&buffers->nonempty_slots, 0)` 取走非空掩码，仅锁非空槽拼接至 `sig_inq`（`erl_proc_sig_queue.c:10532–10562`）；首条 0→非 0 写入同步检查 `MSGQ` 唤醒，堵住休眠漏唤醒窗口。
3. **争用超 50 安装、低于 1.5x/轮滞回卸载**：`erts_proc_sig_queue_lock()`（`erl_proc_sig_queue.c:10240–10248`）借 `trylock` 失败加 1、成功减 1 维护 `sig_inq_contention_counter`。仅当进程启用 `ERTS_PSFLG_OFF_HEAP_MSGQ` 且计数器大于 50（`CONTENTION_INSTALL_LIMIT`）时分配 64 槽数组；此后每 8192 次排空核对入队数，低于 12288（不足 1.5 次/轮）即卸载并经 Thread Progress 延迟释放，配 `dirty_refc` 护航 Dirty 调度器。

![64 槽外队列缓冲拓扑：按发送者哈希保序消争用](assets/05-signals-mailbox-priority-receive/fig-03.svg)

按均匀哈希复算（见 `calc/05.py`），并发发送者数 $`K`$ 对应的期望活跃槽位 $`E[\text{occupied}] = 64 \cdot (1 - (63/64)^K)`$ 如下：

| 并发发送者数 $`K`$ | 期望占用槽位（/64） | 每活跃槽发送者数 | 零冲突概率 | 争用特征 |
|---|---|---|---|---|
| 4 | 3.91 | 1.02 | 90.89% | 几乎零锁冲突 |
| 8 | 7.58 | 1.06 | 63.40% | 锁争用近似消除 |
| 16 | 14.26 | 1.12 | 12.90% | 官方 32 核基准测得 520x 接收吞吐 [[21]](https://www.erlang.org/blog/parallel-signal-sending-optimization/) |
| 24 | 20.14 | 1.19 | 0.70% | 高扇入保持近线性扩展 |
| 32 | 25.33 | 1.26 | 0.01% | 局部排队温和，批排空收益高 |
| 64 | 40.64 | 1.57 | 0.00% | 64 槽仍保持低冲突 |
| 128 | 55.47 | 2.31 | 0.00% | 逼近单进程消费上限，宜业务分片 |

16 发送者接收吞吐达 520x 的机理在于：写锁消除抬高入队速率，使每次 `erts_proc_sig_fetch()` 批量拉取的消息数成百倍放大，摊薄单条加锁与唤醒开销；其硬前置条件正是启用 `message_queue_data = off_heap`。

---

## 第 2 章 · `on_heap` 与 `off_heap` 邮箱内存模型：拷贝扣费、GC 扫队成本与两阶段切换

### 2.1 发送方的三条内存分配路径与 64 词/归约拷贝扣费

跨进程消息发送需将 Term 深拷贝到接收方内存（大于 64 B 的 Refc Binary 仅增引用计数并拷贝 `ErlSubBits` + `BinRef` 壳，字面量区共享只读指针，详见相邻篇 ERL-01 与 ERL-02）。`erts_send_message()`（`erl_message.c:698–887`）根据发送关系与接收方标志分流至一条特例与三条分配路径 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.c)：

- **自发自收免拷贝**：当 `receiver == sender` 且未开 `ERTS_PSFLG_OFF_HEAP_MSGQ`（无顺序追踪）时，`erl_message.c:824–833` 仅分配 0 词外壳并置 `msize = 0`，原指针直接入队；开启 `off_heap` 后自发自收仍需拷贝至独立堆外块以守住「堆外邮箱零主堆指针」不变量。
- **`on_heap` 主堆直写（OTP 29.2 默认）**：`erl_process.c:132` 将默认值设为 `SPO_ON_HEAP_MSGQ` [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。`erts_try_alloc_message_on_heap()`（`erl_message.c:622–691`）先非阻塞 `trylock` 接收方 `MAIN` 锁；成功且主堆余量 `HEAP_LIMIT(pp) - HEAP_TOP(pp) > sz` 时直接推进 `HEAP_TOP` 写入接收方年轻代主堆，仅挂轻量 `ErtsMessageRef`（`attached = NULL`）。
- **`on_heap` 退化堆片段**：若接收方忙碌（`trylock` 失败）或主堆不足，发送方不死等锁，改调 `new_message_buffer(sz)` 分配独立 `ErlHeapFragment`，留待接收方下次 GC 搬入主堆。
- **`off_heap` 合并堆外块**：接收方置位 `ERTS_PSFLG_OFF_HEAP_MSGQ` 时，发送方绝不触碰接收方 `MAIN` 锁，直接调用 `erts_alloc_message(sz, hpp)`（`erl_message.h:573–596`）从 `ERTS_ALC_T_MSG` 一次分配合并块并置 `attached = ERTS_MSG_COMBINED_HFRAG`。

```c
/* erts/emulator/beam/erl_message.c:881-886 (OTP 29.2) */
if (msize > ERTS_MSG_COPY_WORDS_PER_REDUCTION) {
    Uint reds = msize / ERTS_MSG_COPY_WORDS_PER_REDUCTION;
    if (reds > CONTEXT_REDS)
        reds = CONTEXT_REDS;
    BUMP_REDS(sender, (int) reds);
}
```

非调试构建定义 `ERTS_MSG_COPY_WORDS_PER_REDUCTION = 64`（`erl_message.h:35`）：拷贝超 64 词即按 `msize / 64` 扣减发送方归约，封顶 4000。64-bit 平台上发送 256,000 词（2,048,000 B，约 1.95 MiB）非二进制大 Term 即一次打光整片预算并让出调度器，防止单次大拷贝锁死同核软实时响应。

### 2.2 `on_heap` 为何会在长邮箱下触发 GC 死亡螺旋

短邮箱场景下，`on_heap` 让消费端在 `erts_save_message_in_proc()`（`erl_message.c:965–999`）直接释放空壳、省去堆外分配与挂链，因此 OTP 官方保持 `on_heap` 为默认 [[18]](https://www.erlang.org/doc/system/eff_guide_processes.html)。然而查看 `erl_gc.c` 第 455、978、995、1174、2717 与 3503 行，所有 GC 入口都守着同一条门禁 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)：

```c
/* erts/emulator/beam/erl_gc.c:455-459 (OTP 29.2) */
if (p->sig_qs.flags & (FS_ON_HEAP_MSGQ|FS_OFF_HEAP_MSGQ_CHNG)) {
    erts_proc_lock(p, ERTS_PROC_LOCK_MSGQ);
    erts_proc_sig_fetch(p);
    erts_proc_unlock(p, ERTS_PROC_LOCK_MSGQ);
}
```

在 `on_heap` 下，待消费消息可能落在年轻代主堆或散落堆片段，Cheney 复制 GC 搬移主堆存活对象前，只能加 `MSGQ` 锁拉空外队列并借 `ERTS_FOREACH_SIG_PRIVQS` 把全部待消费消息纳入根集扫描。而在 `off_heap` 稳态下，GC 彻底跳过 `sig_qs`；仅当单条消息被 `receive` 匹配并经 `beam_jit_remove_message()` 调 `erts_save_message_in_proc()` 时，其 `hfrag` 才挂入 `p->msg_frag` 与 MSO 清单 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.cpp)。

![堆内与堆外邮箱对比：拷贝成本与回收停顿取舍](assets/05-signals-mailbox-priority-receive/fig-04.svg)

以均长 32 词（256 B）、GC 扫描 5.0 ns/词计（见 `calc/05.py`），不同积压深度 $`N`$ 的单次 GC 扫队对比如下：

| 邮箱积压条数 $`N`$ | 积压词数（字节容量） | `on_heap` 单次 GC 扫队耗时 | `off_heap` 单次 GC 扫队耗时 | 线上行为表现 |
|---|---|---|---|---|
| 100 | 3,200 词（0.03 MB） | 0.016 ms | 0.000 ms | `on_heap` 堆内快路径更省分配 |
| 1,000 | 32,000 词（0.26 MB） | 0.160 ms | 0.000 ms | 差异初现，高频 GC 略有毛刺 |
| 10,000 | 320,000 词（2.56 MB） | 1.600 ms | 0.000 ms | `on_heap` 单次停顿步入毫秒级 |
| 100,000 | 3,200,000 词（25.60 MB） | 16.000 ms | 0.000 ms | 消费速率下滑，进入正向积压循环 |
| 1,000,000 | 32,000,000 词（256.00 MB） | 160.000 ms | 0.000 ms | 陷入 GC 死亡螺旋，直逼节点 OOM |

当 `on_heap` 积压到数万条、单次 GC 扫队耗时飙升至十余毫秒时，进程有效消费速率跌破入队速率，形成正反馈失控；《Erlang in Anger》将此类无界邮箱积压与 GC 雪崩列为线上 OOM 的头号杀手 [[23]](https://www.erlang-in-anger.com/)。若再叠加分布网消息的延迟解码（消费循环高频触发 Minor GC），退化尤为剧烈（如 `#6012` 吞吐跌至 1/25） [[27]](https://github.com/erlang/otp/issues/6012)。

### 2.3 动态切换 `message_queue_data` 的两阶段状态机与 Thread Progress 屏障

除启动参数 `+hmqd off_heap`（`erl_init.c:1571–1585`）与 `spawn_opt` 静态指定外，进程可调用 `erlang:process_flag(message_queue_data, off_heap | on_heap)` 运行期切换 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)[[19]](https://www.erlang.org/doc/apps/erts/erlang.html)[[20]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)。`erts_change_message_queue_management()`（`erl_message.c:1022–1135`）强制将 `on_heap → off_heap` 拆作两阶段提交 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.c)：

1. **阶段一（原子公告 + Thread Progress 屏障）**：置 `sig_qs.flags |= FS_OFF_HEAP_MSGQ | FS_OFF_HEAP_MSGQ_CHNG` 并原子置位 `ERTS_PSFLG_OFF_HEAP_MSGQ`，随即通过 `erts_schedule_thr_prgr_later_op(change_off_heap_msgq, ...)` 等待全部托管线程跨过当前全局纪元，确保所有并发发送者均已观测到 `off_heap` 状态。
2. **阶段二（发送 `ADJ_MSGQ` 迁出旧消息）**：纪元跨越后，回调向进程发送 `ERTS_SIG_Q_OP_ADJ_MSGQ` 信号；接收方调用 `erts_move_messages_off_heap()` 把队列中残存的堆内消息逐条拷贝到堆外块，随后才清除 `FS_OFF_HEAP_MSGQ_CHNG` 放开 GC 跳过队列。
3. **反向回切（同步卸载 64 槽缓冲）**：从 `off_heap` 切回 `on_heap` 时，在持有 `MSGQ` 锁期间调用 `erts_proc_sig_queue_flush_and_deinstall_buffers()` 排空并卸载 64 槽缓冲数组再翻转标志，确保 `on_heap` 状态下缓冲永无残留。

![堆内切堆外状态机：线程进度屏障护航零漏扫](assets/05-signals-mailbox-priority-receive/fig-05.svg)

由于切往 `off_heap` 的搬移代价与当前积压量成正比，且过渡期存在并发窗口（见 `#5933` 段错误事故），实践上宜在 `spawn_opt` 或 `init/1` 队列为空时一次性设定，避免运行期来回震荡切换 [[29]](https://github.com/erlang/otp/issues/5933)[[30]](https://github.com/erlang/otp/pull/5934)。

---

## 第 3 章 · 选择性接收的机器执行与编译器 `recv_marker` 零扫描优化

### 3.1 `loop_rec` / `save` 二级指针与未优化扫描的 $`O(N^2)`$ 陷阱

Erlang `receive` 支持按模式与守卫选择性匹配消息，未匹配者按原到达序留待后续处理 [[17]](https://www.erlang.org/doc/system/ref_man_processes.html)[[22]](https://github.com/happi/theBeamBook)。在 BeamAsm x86-64 JIT（`jit/x86/instr_msg.cpp:104–278`）中，一条 `receive` 编译为四条指令环 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_msg.cpp)：

```cpp
/* erts/emulator/beam/jit/x86/instr_msg.cpp (OTP 29.2 关键片段) */
// i_loop_rec_shared: 两条指令解引用 *c_p->sig_qs.save
a.mov(ARG1, x86::qword_ptr(c_p, offsetof(Process, sig_qs.save)));
a.mov(ARG1, x86::qword_ptr(ARG1));
// 未解码分布网消息 (tag == THE_NON_VALUE) 扣 10 归约并现场解码
a.sub(FCALLS, imm(10));
runtime_call<ErtsMessage *(*)(Process *, ErtsMessage *), beam_jit_decode_dist>();
// loop_rec_end: 游标前移并扣 1 归约跳回循环头
runtime_call<void (*)(Process *), erts_msgq_set_save_next>();
a.dec(FCALLS);
a.jmp(resolve_beam_label(Dest));
```

- **`i_loop_rec`**：置 `F_DELAY_GC` 防匹配中途移动堆指针，检查 `FCALLS <= 0`；解引用 `*sig_qs.save`，为空则调 `erts_proc_sig_receive_helper()` 拉新消息或锁住 `MSGQ` 跳往 `wait_locked` 休眠；若为分布网外部消息则扣 10 归约现场解码至进程堆，再置入 `X[0]` 匹配。
- **`loop_rec_end`**（失配）：调 `erts_msgq_set_save_next()` 推进 `save` 并执行 `dec(FCALLS)` 扣 1 归约回跳。
- **`remove_message`**（命中）：调 `beam_jit_remove_message()`（`jit/beam_jit_common.cpp:1083–1188`）摘除节点、递减 `mq_len`、将 `save` 复位回队头 `&sig_qs.first`、取消定时器、调 `erts_save_message_in_proc()` 并清 `F_DELAY_GC`；若需尽快回收则留 5 归约触发 GC [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.cpp)。

每跳过一条无关消息即扣 1 归约且命中后复位队头，使固定积压 $`B`$ 下的单次选择性接收退化为 $`O(B)`$，而逆序匹配 $`N`$ 条并发应答（如按发起顺序逐个 `receive {Ref_i, Val}`）的总跳过次数攀升至二次方：

$$
S_{\text{reverse}}(N) = \sum_{i=1}^{N} (N - i) = \frac{N(N - 1)}{2}
$$

按 50 ns/条与 4000 归约/片复算（见 `calc/05.py`）：

| 场景参数 | 单次/累计跳过数 | 消耗时间片数 | 纯扫描 CPU 耗时 | `recv_marker` 优化后 |
|---|---|---|---|---|
| 固定积压 $`B = 1{,}000`$（单次） | 1,000 | 0.25 片 | 0.05 ms | 0（$`O(1)`$ 直跳） |
| 固定积压 $`B = 10{,}000`$（单次） | 10,000 | 2.50 片 | 0.50 ms | 0（$`O(1)`$ 直跳） |
| 固定积压 $`B = 100{,}000`$（单次） | 100,000 | 25.00 片 | 5.00 ms | 0（$`O(1)`$ 直跳） |
| 固定积压 $`B = 500{,}000`$（单次） | 500,000 | 125.00 片 | 25.00 ms | 0（$`O(1)`$ 直跳） |
| 逆序收集 $`N = 1{,}000`$（累计） | 499,500 | 124.9 片 | 0.025 s | 视 8 槽容量而定 |
| 逆序收集 $`N = 10{,}000`$（累计） | 49,995,000 | 12,498.8 片 | 2.500 s | 超 8 槽退化，改集合接收 |
| 逆序收集 $`N = 100{,}000`$（累计） | 4,999,950,000 | 1,249,987.5 片 | 249.998 s | 超 8 槽退化，改集合接收 |

### 3.2 `beam_ssa_recv` 编译器遍与四条 `recv_marker_*` 指令协同

对「创建唯一 `Ref` → 发请求 → `receive` 等含 `Ref` 回复」模式，凡在 `Ref` 诞生前已躺入邮箱的消息绝不可能包含该 `Ref` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl)[[18]](https://www.erlang.org/doc/system/eff_guide_processes.html)。OTP 24 重写了模块级 SSA 优化遍 `beam_ssa_recv.erl`，OTP 26（PR `#6739`）更扩展到跨函数返回引用（如 `gen:send_request/3` + `gen:wait_response/2`） [[25]](https://github.com/erlang/otp/pull/6739)。

查看 `beam_ssa_recv.erl:358–417`，OTP 29.2 识别五类引用来源（`make_ref/0`、`monitor/2..3`、`alias/0..1`、`spawn_monitor/1..4` 返回元组 `{Pid, Ref}` 的第 2 元素即 SSA 0-based 索引 1、`spawn_request/1..5`），并覆盖 `demonitor(MRef, [flush])`。当 `receive` 全部子句匹配同一可达 `Ref` 时，编译器织入四条指令（`jit/x86/instr_msg.cpp:35–80`）：

```text
1. M = recv_marker_reserve()      % erts_msgq_recv_marker_insert: 拉外队，非空则队尾插标记
2. Ref = erlang:monitor(...)      % 创建唯一引用 Ref
3. recv_marker_bind(M, Ref)       % erts_msgq_recv_marker_bind: 绑定键为 Ref
   Pid ! {self(), Ref, Req}
4. recv_marker_use(Ref)           % erts_msgq_recv_marker_set_save: save 直跳 &mark->next
   receive
       {Ref, Reply} -> recv_marker_clear(Ref), Reply;
       {'DOWN', Ref, _, _, R} -> recv_marker_clear(Ref), exit(R)
   end
```

将 `reserve` 与 `bind` 拆成两步是为了封堵并发竞态（`beam_ssa_recv.erl:64–67`）：若在 `monitor/2` 后插标记，对端瞬崩可能使 `'DOWN'` 先落于标记前，导致 `use` 错跳挂死；而 `use`/`clear` 对未绑定值无害空操作，使公共 `await(Tag)` 可兼容带/不带标记的调用方。

![选择性接收优化时序：四条指令将扫描压至常数](assets/05-signals-mailbox-priority-receive/fig-06.svg)

标准库中，`lib/stdlib/src/gen.erl:251–281` 的 `gen:do_call/4` 组合 `erlang:monitor(process, Process, [{alias, demonitor}])` 与全分支匹配 `Mref`，兼得超时丢弃迟到回复与 $`O(1)`$ 零扫描 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl)；OTP 26+ 的 `erts/preloaded/src/prim_inet.erl:587–624` 亦在 `{inet_reply, S, Status, Mref}` 与 `{'DOWN', Mref, ...}` 全分支绑定 `Mref`，终结了 `gen_tcp:send/2` 长邮箱扫队 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/prim_inet.erl)。

### 3.3 8 槽 `ErtsRecvMarkerBlock` 的 LRU 淘汰、自清理与四大失效边界

运行时按需分配 `ErtsRecvMarkerBlock`（`erl_message.h:322–332`），固定含 `ERTS_RECV_MARKER_BLOCK_SIZE = 8` 槽；队列为空时 `reserve` 返回 `am_undefined` 零分配略过。两套淘汰机制维持队列整洁（`erl_proc_sig_queue.c:4150–4240, 4441`）：

- **8 槽满载 LRU 覆写**：分配第 9 个标记时，`recv_marker_reuse()` 优先回收失效槽，全活跃则复用最久未分配槽（`used_ix`）；被挤掉的旧 `Ref` 后续静默退回 $`O(N)`$ 扫描。
- **跨过 4 次自动摘链与队头即删**：扫描越过标记累加 `markp->pass`，超 `ERTS_RECV_MARKER_PASS_MAX = 4` 或漂移至队头即由 `msgq_pass_recv_markers()` 自动摘除，防止异常路径泄漏标记。

编译加 `erlc +recv_opt_info`（`beam_ssa_recv.erl:955–966`）可排查四大失效边界：

| 失效模式 | 典型写法 | `+recv_opt_info` 诊断 | 根因与改法 |
|---|---|---|---|
| 混入非 `Ref` 分支 | `receive {Ref, V} -> V; stop -> ok end` | `NOT OPTIMIZED` | `stop` 可能早于 `Ref` 到达；改单分支或 EEP 76 |
| 跨模块传递 `Ref` | `ModA` 调 `make_ref/0` 传给 `ModB:await(Ref)` | `ModB` 报 `NOT OPTIMIZED` | SSA 仅分析单模块；由 `ModB` 内建或走 `gen:send_request` |
| 并发超 8 个引用 | 批量发 100 个请求后按序逐个等 | 编译 `OPTIMIZED`，运行 92 槽被顶 | 超 8 槽上限；改用 `gen_server:wait_response(ReqIdCol, ...)` |
| `Ref` 经容器丢失 | 存入 Map/ETS/进程字典后再取出匹配 | `NOT OPTIMIZED` | 仅跟踪直传变量与 `spawn_monitor` 槽 1；保持参数直传 |

---

## 第 4 章 · EEP 76 优先消息（OTP 28–29.2）：自愿授信、双标记插队与防饿死设计

### 4.1 为什么 `recv_marker` 解决不了「长邮箱过载通知」与「退出信号饿死」

当 `logger`、`gen_server` 汇聚器或 `trap_exit` 工作者积压 100,000 条普通消息时，OTP 27 `{monitor, Pid, long_message_queue, true}` 过载通知或上级退出消息陷入两难：排在 FIFO 队尾在 20,000 msg/s 下需等 5.00 s；改用无 `Ref` 的 `receive {urgent, Cmd} -> ... after 0 -> ok end` 轮询，单次空扫 100,000 条耗 5.00 ms，很快退化为 $`O(N^2)`$ 灾难 [[16]](https://www.erlang.org/eeps/eep-0076)。Rickard Green 提出的 EEP 76 优先消息（OTP 28.0 PR `#9269`，延续至 OTP 29.2）正是为此而设 [[26]](https://github.com/erlang/otp/pull/9269)。

### 4.2 接收方自愿授信（Opt-In）的三大原语与安全边界

EEP 76 坚持接收方自愿开放（Opt-In）原则：未经显式授信，发送方无法插队 [[16]](https://www.erlang.org/eeps/eep-0076)。OTP 29.2 在 `erts/emulator/beam/bif.c` 提供三类入口 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)[[19]](https://www.erlang.org/doc/apps/erts/erlang.html)：

1. **优先别名**：接收方调 `PrioAlias = erlang:alias([priority])`（`bif.c:5862–5904`）置 `ERTS_ML_FLG_PRIO_ALIAS`，仅分发给受信任控制面，随时可 `unalias/1` 吊销。发送方须双向匹配——同时持有优先别名并调 `erlang:send(PrioAlias, Msg, [priority])`（`bif.c:2718–2738`）或 `erlang:exit(PrioAlias, Reason, [priority])`（`bif.c:1721–1765`，在 `trap_exit` 下转优先 `'EXIT'` 消息）才会插队；普通 `!` 发送仍按普通消息排队。
2. **优先监控**：`erlang:monitor(process, Target, [priority])`（`bif.c:702–756, 978`）置 `ERTS_ML_FLG_PRIO_ML`，触发 `'DOWN'` 自动插队。
3. **优先链接**：`erlang:link(Target, [priority])`（`bif.c:675–699, 404`）仅为己方开启断链 `'EXIT'` 消息优先排队，不影响对端。

所有优先信号在外/中队列仍沿非消息跳链严格保序，仅改变落入内队列时的插入点；未启用的普通进程不分配 `ErtsPrioQInfo`，零额外开销。运维可用 `erlang:process_info(Pid, priority_messages)`（`erl_bif_info.c:2321–2323`）实时查验 `FS_PRIO_MQ` 状态 [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_info.c)。

### 4.3 单队列双标记（`PRIO_Q_END` / `PRIO_Q_CONT`）与 `recv_marker` 的协同源码

EEP 76 复用 `ErtsRecvMarker` 在单条内队列内嵌入两个内部标记（`erl_message.h:302–303`、`erl_proc_sig_queue.c:8970–9488`）：

- **`PRIO_Q_END`（`pq_end`）**：划分队头优先区与普通区的界碑。首条优先消息到达时在 `&sig_qs.first` 插 `pq_end` 并置 `FS_PRIO_MQ_END_MARK`，所有优先消息按到达序追加在 `pq_end` 紧前方；优先区消费完毕且 `save` 回到队头时自动摘除 `pq_end`。
- **`PRIO_Q_CONT`（`pq_cont`）**：保护普通区中段扫描。若进程扫到普通区第 $`k`$ 条时突来优先消息，`insert_prepared_prio_msg_attached()`（`erl_proc_sig_queue.c:9436–9456`）在当前 `save` 处插 `pq_cont` 并暂存 `saved_save_info`，把 `save` 折返队头优先区（置 `FS_PRIO_MQ_SAVE`）；扫到 `pq_end` 未命中时，`msgq_pass_recv_markers_prioq_end()`（`erl_proc_sig_queue.c:4513–4525`）瞬移回 `pq_cont->prev_next` 并拆除 `pq_cont`，无缝续扫第 $`k + 1`$ 条普通消息。

![优先消息双标记剖面：插队普通消息不破坏保序](assets/05-signals-mailbox-priority-receive/fig-07.svg)

与 `recv_marker` 的协同同样零冲突：插入优先消息时，若存在活跃标记，`prio_queue_check_recv_marks()`（`erl_proc_sig_queue.c:9139–9356`）仅遍历新到的这一条优先消息本身（不碰普通积压），核对是否含槽位内某个 `Ref`。未命中则 `mark->in_prioq` 保持 0，`recv_marker_use` 照旧跳过优先区直奔标记后；命中（如优先 `'DOWN'`）则置 `in_prioq = 1`，先扫队头优先区、到 `pq_end` 未命中再直跳标记后，依然跨过全部普通积压。

### 4.4 排队延迟对比与邮箱治理选型树

在消费速率 $`\mu = 20{,}000\text{ msg/s}`$（0.05 ms/条）下复算不同普通积压 $`B`$ 与优先区先到数 $`P`$ 的延迟（见 `calc/05.py`）：

| 普通积压 $`B`$ | FIFO 队尾延迟 | 优先消息（$`P = 0`$） | 缩短倍数 | 优先消息（$`P = 5`$） | 优先消息（$`P = 20`$） |
|---|---|---|---|---|---|
| 1,000 | 50.00 ms | 0.05 ms | 1,000x | 0.30 ms | 1.05 ms |
| 10,000 | 500.00 ms | 0.05 ms | 10,000x | 0.30 ms | 1.05 ms |
| 50,000 | 2,500.00 ms | 0.05 ms | 50,000x | 0.30 ms | 1.05 ms |
| 100,000 | 5,000.00 ms | 0.05 ms | 100,000x | 0.30 ms | 1.05 ms |
| 500,000 | 25,000.00 ms | 0.05 ms | 500,000x | 0.30 ms | 1.05 ms |

优先通道的亚毫秒收益依赖 $`P`$ 保持个位数；一旦向业务流量泛发 `priority` 别名，优先区会退化为新瓶颈。

![邮箱与信号治理选型树：按积压与紧急度定策略](assets/05-signals-mailbox-priority-receive/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：堆内 GC 死亡螺旋、选择性接收绕道与切换段错误

以下三起公开事故均取自 Erlang/OTP 官方 Issue、PR 与 RabbitMQ/`epgsql`/`emqtt` 一手记录；末节以明确声明的示意算例串联对比三代治理方案。

### 5.1 【公开事故】Erlang/OTP 分布网大二进制积压触发 `on_heap` 邮箱 GC 25 倍减速与 OOM（`erlang/otp#6012`，2022）

- **现象与一手证据**：2022 年 5 月 `erlang/otp#6012` 报告，OTP 24/25 上正常可达 100,000 msg/s 的 `gen_server`/`gen_statem` 接收循环，当积压 1,000,000 条来自远端节点的 256 B 二进制消息（256 MB 邮箱）时，吞吐跌至 4,000 msg/s（1/25）并常致 OOM；而本地同等消息却能快速消化 [[27]](https://github.com/erlang/otp/issues/6012)。GDB 堆栈锁定邮箱搬移路径：

```text
#0  move_msg_to_heap (mp=0x7f2fff8930b8, c_p=0x7f30cdaf6ba8) at beam/erl_proc_sig_queue.c:7315
#1  erts_proc_sig_move_msgs_to_heap (c_p=0x7f30cdaf6ba8) at beam/erl_proc_sig_queue.c:7339
#2  move_msgs_to_heap (c_p=0x7f30cdaf6ba8) at beam/erl_gc.c:1438
#3  minor_collection (ygen_usage=5873756, need=5782338, ...) at beam/erl_gc.c:1438
```

- **机制根因**：Rickard Green 指出，自 R13 起分布网消息载荷延迟到接收方首次 `receive` 匹配时才在进程堆上解码（`beam_jit_decode_dist()`）。本地积压消息首轮 GC 晋升老年代后很少再触发年轻代 GC；而远端积压在逐条解码中高频分配年轻代触发 Minor GC，叠加默认 `on_heap` 迫使每次 GC 扫描整条百万邮箱（估算单次 160.00 ms），陷入不可自愈的死亡螺旋 [[27]](https://github.com/erlang/otp/issues/6012)。
- **修复与启示**：对承接远端流量或易积压的进程显式配置 `{message_queue_data, off_heap}`，将未消费邮箱移出 GC 根集。

### 5.2 【公开事故】RabbitMQ / `epgsql` / `emqtt` 为躲 `gen_tcp:send` 选择性接收扫描绕调 `port_command` 致 OTP 26 连接失效（`erlang/otp#7130`，2023）

- **现象与一手证据**：2023 年 4 月 `erlang/otp#7130` 报告，RabbitMQ 在 OTP 26.0-rc2 上无法处理任何客户端连接 [[28]](https://github.com/erlang/otp/issues/7130)。起因在于 OTP 26 前 `gen_tcp:send/2` 经 `prim_inet` 同步等待 `{inet_reply, Sock, Status}`，不含新 `Ref` 导致长邮箱下每次发送扫描全队；RabbitMQ（`rabbit_writer.erl`）、EMQ `emqtt` 与 `epgsql` 因此长期绕过 `gen_tcp:send/2` 直调 `erlang:port_command/2` 异步消费 `{inet_reply, ...}`。
- **机制根因**：OTP 26 通过 commit `f17f8024a4` 将监控引用 `Mref` 传入端口并在 `prim_inet:send/4` 全分支匹配 `{inet_reply, S, Status, Mref}` 与 `{'DOWN', Mref, ...}`，终于为 `gen_tcp:send/2` 启用了 $`O(1)`$ `recv_marker` 优化 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/prim_inet.erl)；但这一内部协议升级打破了绕道直调者的三元组假设。
- **修复与启示**：经 `#7130` 确认后，RabbitMQ 借助 `persistent_term` 在 OTP 26+ 切回官方 `gen_tcp:send/2`，`epgsql` 亦同步回归标准接口 [[28]](https://github.com/erlang/otp/issues/7130)。OTP 26–29.2 应优先用 `+recv_opt_info` 验证官方原语，淘汰脆弱的内部协议绕道。

### 5.3 【公开事故】`on_heap` 切 `off_heap` 窗口期漏扫外部信号队列触发 ERTS 段错误（`erlang/otp#5933` / PR `#5934`，2022）

- **现象与一手证据**：2022 年 4 月 `erlang/otp#5933` 报告，纯 Erlang 应用在 OTP 24.3.3 反复触发 `SIGSEGV`（`sweep(src_size=0, src=0x0, ..., type=ErtsSweepNewHeap)`），仅删去 `process_flag(message_queue_data, off_heap)` 才恢复稳定 [[29]](https://github.com/erlang/otp/issues/5933)。
- **机制根因**：Lukas Larsson 用 `rr` 复现并在 PR `#5934` 查明：进程调用 `process_flag(..., off_heap)` 进入 `FS_OFF_HEAP_MSGQ_CHNG` 过渡期、等待 Thread Progress 纪元结束前，外队列 `sig_inq` 中仍可能躺着此前按 `on_heap` 写入主堆的旧消息；旧版 GC 漏检 `FS_OFF_HEAP_MSGQ_CHNG` 未拉外队列入根集，搬移主堆后留下悬空指针致 `sweep` 崩溃 [[30]](https://github.com/erlang/otp/pull/5934)。
- **修复与启示**：PR `#5934` 补齐 `FS_ON_HEAP_MSGQ | FS_OFF_HEAP_MSGQ_CHNG` 守卫（现位于 OTP 29.2 `erl_gc.c:455` 等 6 处） [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)；业务侧应在进程诞生时静态定型 `off_heap`，避免运行期动态切换。

### 5.4 【示意】24 发送者 15 万消息脉冲下三代邮箱治理方案的量化对照算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，全部数值由 `calc/05.py` 按 OTP 29.2 常数复算）。

- **场景设定**：单汇聚进程承接 24 个发送者合计 35,000 msg/s（均长 32 词 = 256 B），因下游抖动 10 秒消费速率降至 20,000 msg/s（0.05 ms/条），净积压 15,000 msg/s，10 秒末积压 150,000 条（38.4 MB）。
- **方案 A（`on_heap` + 无优化选择性接收轮询 + FIFO 降载）**：单次 Minor GC 扫 4,800,000 词耗时 24.00 ms；若每秒 100 次无 `Ref` `after 0` 轮询控制消息，单次扫 150,000 条耗 37.5 时间片（7.50 ms），每秒空烧 750.0 ms（占单核 75.0%）；FIFO 降载指令沉底需排 7,500.0 ms（7.50 s）。
- **方案 B（静态 `off_heap` + `recv_marker` + FIFO 降载）**：GC 扫队降为 0.00 ms；24 发送者激活 64 槽缓冲期望占 20.14 槽（1.19 发送者/槽）；绑定 `Ref` 的选择性接收降为 0.0005 ms（$`O(1)`$）；但普通 FIFO 降载指令仍需排 7.50 s。
- **方案 C（方案 B + EEP 76 `alias([priority])` + `{long_message_queue, {10000, 50000}}`）**：积压跨过 50,000 阈值（第 3.33 秒）即通过优先别名发降载指令，送达延迟从 50k 处 FIFO 的 2,500.0 ms（或 150k 处的 7,500.0 ms）压至 0.05 ms（提速 50,000x–150,000x），瞬时止住积压曲线。

![十五万积压三方案时序：从死亡螺旋到亚毫秒插队](assets/05-signals-mailbox-priority-receive/fig-09.svg)

---

## 第 6 章 · Runbook：线上邮箱积压、选择性接收与优先消息治理清单

- [ ] **全局排摸邮箱深度 Top-N 进程**：用 `recon:proc_count(message_queue_len, 10)` 或增量遍历 `erlang:processes_iterator/0` 采样 `message_queue_len` 与 `message_queue_data`（避开百万进程调 `processes/0`） [[23]](https://www.erlang-in-anger.com/)。稳态保持低于 100；单进程持续超 1,000 预警，超 10,000 启动背压处置。
- [ ] **核查高扇入与高积压进程的 `message_queue_data`**：对路由、日志、连接 writer、跨节点消费者检查 `process_info(Pid, message_queue_data)`。凡超 4 个并发发送者或峰值积压可超 1,000 条者，在 `spawn_opt` 或 `init/1` 静态设 `off_heap`；高吞吐代理评估 `vm.args` 加 `+hmqd off_heap` 并对比基线 [[20]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)。
- [ ] **审计杜绝运行期动态反复切换 `message_queue_data`**：确保业务或治理代码不按队列长度在 `on_heap`/`off_heap` 间反复切换，避免整队迁移与 Thread Progress 停顿抖动。
- [ ] **将 `+recv_opt_info` 纳入核心模块 CI 核验**：对含 `receive` 的连接、RPC 与状态机模块跑 `ERL_COMPILER_OPTIONS=recv_opt_info`，消除热路径 `NOT OPTIMIZED` 告警。
- [ ] **限制并发待匹配引用不超过 8 槽 `recv_marker` 上限**：排查批量发 `gen_server:send_request/2` 后按序等待的逻辑；在途引用超 8 个时改用 `gen_server:wait_response(ReqIdCol, Timeout)` 集合接收，防 LRU 覆写退回 $`O(N)`$。
- [ ] **检查大消息发送触发 64 词/归约扣费让出**：审计跨进程发送超 64 KiB（8,192 词）乃至近 1.95 MiB（256,000 词打光整片）的非二进制 Term；大只读数据改用 Refc Binary 或 ETS/`persistent_term`（见 ERL-14/ERL-15）。
- [ ] **排查跨节点大二进制延迟解码 GC 压力**：分布网单消费者出现 `msacc` `gc` 占比超 25% 且吞吐滑坡（`#6012` 特征）时，先确认已开 `off_heap`，仍吃满单核则按哈希分片拆分消费进程池。
- [ ] **清理 OTP 26+ 遗留的 `port_command` 绕道代码**：升级 OTP 26–29.2 前检索 `erlang:port_command/2` 直调及手写三元组 `{inet_reply, S, Status}`（`#7130` 特征），迁回 `gen_tcp:send/2` 或 `socket` API 并启用 `{active, N}` 流控。
- [ ] **部署 `long_message_queue` 滞回系统监控**：通过 `erlang:system_monitor(MonPid, [{long_message_queue, {Disable, Enable}}])` 配双阈值（如 `{1000, 10000}` 或 `{10000, 50000}`）防单点抖动，且确保 `MonPid` 开启 `off_heap` 与非阻塞处理。
- [ ] **为过载敏感服务启用 EEP 76 优先控制通道并严控授信**：在 OTP 28/29.2 为日志器、限流器、核心监督者配 `alias([priority])` 与 `monitor/3` `[priority]`，用 `process_info(Pid, priority_messages)` 核验并定期审计持有者清单，隔绝业务流量。
- [ ] **给优先通道加边沿触发与速率上限**：向优先别名发 `[priority]` 通知时仅在状态翻转时触发或限频，将优先区积压 $`P`$ 压在个位数内，防队头二次拥堵。
- [ ] **固化邮箱改造的脉冲压测与 24 小时灰度基线**：任何 `+hmqd`、`off_heap`、选择性接收或优先降载改动，均先在预发注入 2x 峰值扇入（含 10 万级积压），核验 `message_queue_len`、`msacc` `gc` 占比、控制面 P99 与内存曲线无回归再滚动发布。

---

## 延伸阅读

- 本书相邻篇：[ERL-02 Binary 与堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)、[ERL-04 PCB、共享栈堆与 hibernate/0](./04-process-pcb-heap-stack-mailbox.md)、[ERL-06 编译器管线与 BEAM SSA](./06-compiler-pipeline-core-ssa.md)、[ERL-09 软实时调度器与 4000 归约抢占](./09-scheduler-reductions-preemption.md)、[ERL-12 每进程分代复制 GC](./12-per-process-gc-generational-mso.md)、[ERL-16 Link、Monitor 与 Exit 信号传播](./16-links-monitors-exit-signals.md)、[ERL-17 gen_server 内核与邮箱背压](./17-gen-server-statem-backpressure.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Channel 环形缓冲与 `sudog`）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（无锁 MPSC 通道）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（多解释器通道同步）、[SRE-Control](https://zyaochen.github.io/sre-control/)（排队论与过载降载）与 [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（运行时内存与尾延迟治理）。

---

## 参考文献

[1] Erlang/OTP. `erl_proc_sig_queue.h` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h)

[2] Erlang/OTP. `erl_proc_sig_queue.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)

[3] Erlang/OTP. `erl_message.h` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)

[4] Erlang/OTP. `erl_message.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.c)

[5] Erlang/OTP. `erl_process.h` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)

[6] Erlang/OTP. `erl_process.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)

[7] Erlang/OTP. `erl_gc.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)

[8] Erlang/OTP. `erl_init.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)

[9] Erlang/OTP. `bif.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)

[10] Erlang/OTP. `erl_bif_info.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_info.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_info.c)

[11] Erlang/OTP. `jit/x86/instr_msg.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_msg.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_msg.cpp)

[12] Erlang/OTP. `jit/beam_jit_common.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.cpp)

[13] Erlang/OTP. `beam_ssa_recv.erl` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl)

[14] Erlang/OTP. `gen.erl` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl)

[15] Erlang/OTP. `prim_inet.erl` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/prim_inet.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/prim_inet.erl)

[16] Rickard Green. EEP 76: Priority Messages (2025) [https://www.erlang.org/eeps/eep-0076](https://www.erlang.org/eeps/eep-0076)

[17] Erlang/OTP. Processes Reference Manual (OTP 29.2) [https://www.erlang.org/doc/system/ref_man_processes.html](https://www.erlang.org/doc/system/ref_man_processes.html)

[18] Erlang/OTP. Processes Efficiency Guide (OTP 29.2) [https://www.erlang.org/doc/system/eff_guide_processes.html](https://www.erlang.org/doc/system/eff_guide_processes.html)

[19] Erlang/OTP. `erlang` BIF Reference (OTP 29.2) [https://www.erlang.org/doc/apps/erts/erlang.html](https://www.erlang.org/doc/apps/erts/erlang.html)

[20] Erlang/OTP. `erl` Emulator Flags Reference (OTP 29.2) [https://www.erlang.org/doc/apps/erts/erl_cmd.html](https://www.erlang.org/doc/apps/erts/erl_cmd.html)

[21] Kjell Winblad. The Many-to-One Parallel Signal Sending Optimization (2021) [https://www.erlang.org/blog/parallel-signal-sending-optimization/](https://www.erlang.org/blog/parallel-signal-sending-optimization/)

[22] Erik Stenman. The BEAM Book [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

[23] Fred Hebert. Stuff Goes Bad: Erlang in Anger [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[24] Kjell Winblad. Erlang/OTP PR #5020: Parallel `off_heap` signal buffers (2021) [https://github.com/erlang/otp/pull/5020](https://github.com/erlang/otp/pull/5020)

[25] John Högberg. Erlang/OTP PR #6739: Optimize `gen:send_request/3` + `wait_response/2` (2023) [https://github.com/erlang/otp/pull/6739](https://github.com/erlang/otp/pull/6739)

[26] Rickard Green. Erlang/OTP PR #9269: EEP 76 Priority Messages (2025) [https://github.com/erlang/otp/pull/9269](https://github.com/erlang/otp/pull/9269)

[27] Erlang/OTP Issue #6012: GC slowdown on large distributed binary mailbox (2022) [https://github.com/erlang/otp/issues/6012](https://github.com/erlang/otp/issues/6012)

[28] Erlang/OTP Issue #7130: OTP 26 `port_command` breaking RabbitMQ/`emqtt`/`epgsql` (2023) [https://github.com/erlang/otp/issues/7130](https://github.com/erlang/otp/issues/7130)

[29] Erlang/OTP Issue #5933: Segfault switching `message_queue_data` to `off_heap` (2022) [https://github.com/erlang/otp/issues/5933](https://github.com/erlang/otp/issues/5933)

[30] Lukas Larsson. Erlang/OTP PR #5934: Fix GC signal fetch during `mqd` change (2022) [https://github.com/erlang/otp/pull/5934](https://github.com/erlang/otp/pull/5934)

---

上一篇：[ERL-04｜值、进程与邮箱｜进程控制块 PCB、共享栈堆与 hibernate/0 瘦身](./04-process-pcb-heap-stack-mailbox.md) · [目录](./README.md) · 下一篇：[ERL-06｜编译与 BeamAsm JIT｜编译器管线：Erlang AST、Core Erlang、BEAM SSA 与别名分析](./06-compiler-pipeline-core-ssa.md)
