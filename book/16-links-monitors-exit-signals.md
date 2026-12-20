# ERL-16｜OTP 容错与热代码演化｜Link、Monitor、Exit 信号传播与 trap_exit 语义不变量

> **一句话**：BEAM 把进程间故障感知收敛为点对点保序的异步信号协议，用双向红黑树与共享监控块消除跨进程加锁，以唯一撤链号与连接编号守住对称不变量，再借 `kill` 到 `killed` 改写与 Process Alias 截断级联崩溃和迟到回复污染。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的三段异步信号队列、`ErtsILink`/`ErtsELink`/`ErtsMonitorDataHeap` 64-bit 布局、OTP 23.3 引入并于 OTP 26 强制的新链接协议与 `NewLinking.tla`、`normal`/`kill`/`killed` 在 `trap_exit` 与 `exit/2,3`、`exit_signal/2,3` 下的完整真值表、EEP 53 Process Alias、EEP 76 优先信号以及跨节点 `noconnection` 隔离拆到源码行级，用于定位高扇出崩溃内存尖刺、`demonitor([flush])` 慢扫描、`trap_exit` 劫持同步建连与进程挂起停机卡死四类故障。
>
> 使用方式：可顺读建立从物理容器到分布式断连的完整模型，也可按末节 Runbook 逐项核查线上容错信号风险。源码核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（异步信号队列取代双进程主锁）**：OTP 29.2 将 `link`、`unlink`、`monitor`、`demonitor`、`exit` 与 `monitor_down` 全部建模为外/中/内三段队列传递的异步信号，进程仅持自身主锁操作本地容器：本地链接两端各持 56 B 的 `ErtsILink` 入 `ERTS_P_LINKS` 红黑树（一对 112 B）；本地监控由双端共享 144 B 的 `ErtsMonitorDataHeap`（`refc = 2`，每端 72 B），源端入 `ERTS_P_MONITORS` 红黑树，目标端入 `ERTS_P_LT_MONITORS` 双向循环链表以 $`O(1)`$ 摘链。
- **结论 2（新链接协议以 64-bit 撤链号守住对称不变量）**：OTP 23.3 引入并在 OTP 26 强制 `DFLAG_UNLINK_ID` 锁定的新链接协议，由撤链方分配非零 64-bit 撤链号写入 `unlinking`，在收到匹配 `UNLINK_ACK` 前屏蔽迟到 `LINK` 与旧 `EXIT_LINKED`；官方 `NewLinking.tla` 已在单进程 15 条信号、在途上限 10 条的状态空间下验证了收敛不变量 `ValidState`。
- **结论 3（`exit(Pid, kill)` 不可捕获且传播必改写为 `killed`）**：唯有来自 `exit/2,3` 或 `exit_signal/2,3`（`ERTS_SIG_Q_OP_EXIT`）且原因为 `kill` 的信号绕过 `F_TRAP_EXIT` 强杀目标，并在广播前将原因改写为 `killed` 止损；自调 `exit(kill)` 发出的 `OP_EXIT_LINKED` 可被 `trap_exit = true` 捕获。`exit(self(), normal)` 因历史兼容触发 `exit2_suicide` 自杀，而 `exit_signal(self(), normal)` 不触发自杀。
- **结论 4（高扇出崩溃的真正放大器是非立即数退出原因）**：100,000 个本地监控遭遇立即数退出（`normal`/`shutdown`/`killed`）时，发送侧复用目标节点分配 0 B，接收端总计 14.50 MiB（释旧块净增 +0.76 MiB）；若原因为 10 KiB 或 64 KiB 装箱元组，`send_gen_exit_signal()` 逐条深拷贝，瞬间放大至 994.11 MiB（68.58 倍）或 6.12 GiB（432.37 倍）。
- **结论 5（EEP 53 别名在中段拦截废消息，OTP 26 移除全局表）**：在 10,000 条积压邮箱上每秒触发 1,000 次退化 `demonitor(Ref, [flush])` 扫描即耗尽 1.00 核 CPU；`monitor/3` 搭配 `[{alias, demonitor}]` 在入邮箱前凭约 0.12 us 红黑树查表丢弃失活别名回复。OTP 24–25 旧版全局别名表曾在 IBM Cloudant 节点引发 35 GB `fix_alloc` 泄漏（`#6947`），OTP 26 强制 `DFLAG_V4_NC` 后彻底移除该全局表。

从结构、时序、成本与演进四个维度切入，本篇依次解剖 `ErtsMonLnkNode` 三合一联合体与三套容器、新链接协议的并发收敛与让出式退出、64-bit 字节与十万扇出放大成本，以及从 OTP 20 双锁到 OTP 29.2 内联别名与 EEP 76 优先信号的四代演进。

![进程容错信号四代演进：从双锁同步到有序异步别名](assets/16-links-monitors-exit-signals/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | Link 与 Monitor 如何存表，为何不再跨核死锁？ | `ErtsILink`/`ErtsMonitorDataHeap`、三段队列、`lt_monitors` | `erlang:process_info(Pid, links \| monitors \| monitored_by)` |
| 第 2 章 | 并发 `link`/`unlink` 如何消除半边链接？ | 64-bit 撤链号、`NewLinking.tla`、`DFLAG_UNLINK_ID` | `erlang:trace/3`（`procs` 事件） |
| 第 3 章 | `normal`/`kill`/`killed` 与 `trap_exit` 的精确边界？ | `handle_exit_signal()`、`exit_signal/2,3`、EEP 76 `priority` | `erlang:process_info(Pid, trap_exit)` |
| 第 4 章 | 迟到回复与节点断连如何不污染邮箱、不误杀新链？ | EEP 53 Alias、`flush_monitor_messages/3`、`connection_id` | `erlang:monitor/3`、`net_kernel:monitor_nodes/2` |
| 第 5 章 | 别名泄漏、漏 `'DOWN'`、`ssh` 劫持与十万扇出怎样发生？ | Cloudant `#6947`、`#5310`、`ssh #8223` + 扇出算例 | `instrument:carriers/1`、`recon:proc_count/2` |
| 第 6 章 | 上线前与故障中如何按阈值核查容错信号风险？ | 12 项量化核查与隔离基线 | `recon` / `erlang:system_monitor/2` |

---

## 第 1 章 · 容错信号的物理基座：三段异步队列、双向红黑树与共享监控块

### 1.1 为什么 BEAM 放弃双进程主锁，转向点对点保序异步信号

OTP 20 及更早版本的 ERTS 执行 `link/1` 与 `monitor/2` 时按 PID 排序同时锁住双方 `ERTS_PROC_LOCK_MAIN` 直接修改对端链表 [[30]](https://github.com/happi/theBeamBook)。在多核高扇出下，这带来三道瓶颈：数万进程并发监控枢纽进程引发跨核主锁争用；高扇出退出逐一锁表阻塞调度器线程；本地同步与跨节点异步分裂为两套状态机 [[16]](https://www.erlang.org/doc/system/ref_man_processes.html)。OTP 21 重构后的信号子系统在 OTP 29.2 中坚守两条约束：

1. **进程关系容器私有化**：`ERTS_P_LINKS(p)`、`ERTS_P_MONITORS(p)` 与 `ERTS_P_LT_MONITORS(p)` 挂在 `p->common.u.alive` 下，仅持自身 `ERTS_PROC_LOCK_MAIN` 读写，绝不锁对端主锁 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_monitor_link.h)[[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.h)。
2. **点对点严格保序**：只要 A 先发信号 $`S_1`$、后发 $`S_2`$（含普通消息、链接、监控、退出信号），在连接未断开的前提下，B 接收 $`S_1`$ 绝不晚于 $`S_2`$。

这套模型落在 `erl_proc_sig_queue.h:46-79` 定义的三段队列上 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h)：

```text
进程信号三段队列（OTP 29.2, erl_proc_sig_queue.h）
  [外部进程 / 端口 / 分布网] ── 仅持 ERTS_PROC_LOCK_MSGQ（高并发切分片缓冲）
            ▼
  Outer Queue  (p->sig_inq)     在途混合队列：普通消息 + 非消息信号
            ▼  目标上核或 receive 前批量拉取
  Middle Queue (p->sig_qs 尾部)  接收转化区：主链保序 + nmsigs 快链跳读
            ▼  erts_proc_sig_handle_incoming() 转化 EXIT/DOWN 或丢弃失活别名
  Inner Queue  (p->sig_qs 头部)  纯消息邮箱：供 receive 匹配
```

非消息信号以 `_TAG_HEADER_EXTERNAL_PID` 头部标签与普通消息区分，在同一词中打包 8-bit `Op`（`EXIT = 0`、`EXIT_LINKED = 1`、`MONITOR_DOWN = 2`、`MONITOR = 3`、`DEMONITOR = 4`、`LINK = 5`、`UNLINK = 6`、`ALTACT_MSG = 15`、`UNLINK_ACK = 17` 等 21 种）、8-bit `Type` 与 `Xtra`（顺序令牌、别名与 EEP 76 优先标志） [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)。32 B 的 `ErtsNonMsgSignal` 附带 `mlenoffs` 记录前方普通消息数，使中段 `nmsigs` 快链可一跳越过十万普通消息直达 `EXIT`/`MONITOR_DOWN` 且不破保序。

### 1.2 `ErtsMonLnkNode` 三合一联合体与 64-bit 字节剖面

为免在「表项」之外反复分配「控制报文」，`erl_monitor_link.h:534-558` 将三类角色叠进同一 48 B 侵入式节点 `ErtsMonLnkNode`：

```c
/* erts/emulator/beam/erl_monitor_link.h:534-558 (OTP 29.2) */
struct ErtsMonLnkNode__ {
    union {
        ErtsNonMsgSignal signal;    /* 32 B：在途信号队列节点 */
        ErtsMonLnkTreeNode tree;    /* 24 B：红黑树节点（parent 低位存颜色） */
        ErtsMonLnkListNode list;    /* 16 B：双向循环链表节点 */
    } node;
    union { Eterm item; void *ptr; } other; /*  8 B：对端 PID/Port/Node */
    Uint16 offset;                  /*  2 B：距主结构体首字节偏移 */
    Uint16 key_offset;              /*  2 B：距索引键 Eterm 偏移 */
    Uint32 flags;                   /*  4 B：5-bit 类型 + 2-bit 别名态 + 标志 */
};                                  /* 64-bit 精确占用 48 B（6 词） */
```

建监控时，源端一次申请 `ErtsMonitorDataHeap`（含 `origin` 与 `u.target`），将 `origin` 用 `node.tree` 入自身红黑树，直接把 `u.target` 切为 `node.signal` 发给目标；目标收到后原地改用 `node.list` 挂入 `lt_monitors` 双链；目标以立即数退出时再把 `u.target` 切回 `node.signal` 发回，全程零二次分配 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)。凭 `offset` 与 `key_offset`，同一套通用树/链算法即可统一驱动 10 种监控与 4 种链接类型。

按 64-bit 平台（8 B/词，小端 `ErtsORefThing = 3` 词、`ErtsPRefThing = 4` 词、`EXTERNAL_PID_HEAP_SIZE = 4` 词）核对核心结构体占用 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_monitor_link.c)[[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)：

| 结构体与用途 | 分配器标签 | 字节（词数） | 共享与计费说明 |
|---|---|---|---|
| `ErtsMonLnkNode`（基节点） | 内嵌 | 48 B（6 词） | `node` 32 B + `other` 8 B + 元数据 8 B |
| `ErtsILink`（本地 Link 单侧） | `ERTS_ALC_T_LINK` | 56 B（7 词） | `ErtsLink` 48 B + `Uint64 unlinking` 8 B（一对 112 B） |
| `ErtsELink`（远程 Link + 外部 PID） | `ERTS_ALC_T_LINK_EXT` | 160 B（20 词） | `proc`+`dist`+`refc`(104 B)+扩展(24 B)+外部 PID(32 B) |
| `ErtsMonitorData`（独立 Alias） | `ERTS_ALC_T_ALIAS` | 112 B（14 词） | `refc = 1`，复用 `u` 槽位内联 32 B `ErtsPRefThing` |
| `ErtsMonitorDataHeap`（本地 Monitor） | `ERTS_ALC_T_MONITOR` | 144 B（18 词） | `refc = 2`，双端共享，每侧均摊 72 B（9 词） |
| `ErtsMonitorDataTagHeap`（自定义 tag） | `ERTS_ALC_T_MONITOR_TAG` | 152 B（19 词） | 多 1 词存立即数 tag 或堆片段指针 |
| `ErtsMonitorDataExtended`（远程 Monitor） | `ERTS_ALC_T_MONITOR_EXT` | 192 B（24 词） | 3 词引用 + 4 词外部 PID（带 PID-Ref 别名 200 B） |

`erts_link_internal_create()` 实际申请 56 B，而 `erts_link_size()`（`erl_monitor_link.c:1594`）对本地链接只返回 48 B，少计 8 B `unlinking`；监控侧 `erts_monitor_size()` 则按 `size / refc` 精确分摊（双端存活各 72 B，单端余留 144 B）。

![核心内存剖面：本地双树与监控单块共享的字节布局](assets/16-links-monitors-exit-signals/fig-02.svg)

### 1.3 双向红黑树 vs 单向循环双链：三套容器的复杂度取舍

每条活跃进程在 `p->common.u.alive` 下维护三套容器：

- **`ERTS_P_LINKS(p)`（红黑树，键为对端 PID/Port）**：两进程间至多 1 条链，最坏树高 $`h \le 2\lfloor \log_2(N + 1) \rfloor`$（100 条不超过 12 步，10,000 条不超过 26 步，100,000 条最多 32 步）。
- **`ERTS_P_MONITORS(p)`（红黑树，键为 `Ref` 或节点名）**：统一收容源端监控、远程发起目标监控及全部独立 Alias，支持 $`O(\log N)`$ 随机定位。
- **`ERTS_P_LT_MONITORS(p)`（双向循环链表，仅存本地目标监控）**：源端 `demonitor(Ref)` 把从自身红黑树摘下的 `origin` 半块当作 `DEMONITOR` 信号发给目标；目标用 `ErtsMonitorData *mdp = erts_monitor_to_data(omon)`（`erl_proc_sig_queue.c:6590-6604`）固定偏移直取 `&mdp->u.target`，免查树 $`O(1)`$ 摘链并一次 `erts_monitor_release_both(mdp)` 释放 144 B；目标退出时顺序扫双链广播 `'DOWN'`，省去全部树旋转。

| 维度 | 本地 Link（`ERTS_P_LINKS`） | 本地 Monitor 源端（`ERTS_P_MONITORS`） | 本地 Monitor 目标端（`lt_monitors`） | 独立 Alias（`ERTS_P_MONITORS`） |
|---|---|---|---|---|
| 容器与键 | 红黑树（对端 PID/Port） | 红黑树（`Ref`） | 双向循环链表（无索引键） | 红黑树（4 词 PID-Ref） |
| 64-bit 占用 | 56 B/侧（一对 112 B） | 双端共享 144 B（各 72 B） | 双端共享 144 B（各 72 B） | 112 B（独享，`refc = 1`） |
| 建/撤复杂度 | $`O(\log N)`$ | $`O(\log N)`$ | 源端传兄弟指针，$`O(1)`$ 摘链 | $`O(\log K)`$ |

![本地链接与监控容器对比：红黑树双向表对循环双链](assets/16-links-monitors-exit-signals/fig-03.svg)

### 1.4 让出式退出清理 `erts_continue_exit_process()`

`erl_process.c:14234-14730` 将高扇出进程退出拆成受 `ERTS_BIF_REDS_LEFT(p)` 约束的 16 态可让出状态机（`enum continue_exit_phase`）[[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)，容错信号相关核心步骤依次为：(1) 前置取消 BIF 定时器、移交 ETS 并摘除进程表项；(2) `ERTS_CONTINUE_EXIT_LINKS` 跳过 `unlinking != 0` 节点向本地发 `OP_EXIT_LINKED`，远程非立即数暂存至 `pectxt.dist_links`；(3) `ERTS_CONTINUE_EXIT_MONITORS` 清理源端红黑树并释放独立 Alias；(4) `ERTS_CONTINUE_EXIT_LT_MONITORS` 顺序扫循环双链广播 `MONITOR_DOWN`，100,000 条本地监控按 1 归约/条切为 $`\lceil 100000 / 4000 \rceil = 25`$ 个时间片（50 ns/red 下约 5.00 ms）让出执行；(5) `ERTS_CONTINUE_EXIT_HANDLE_PROC_SIG` 调用 `erts_proc_sig_handle_exit()`（`erl_proc_sig_queue.c:7259-7454`）兜底退出窗口挤入的并发信号——新 `MONITOR`/`LINK` 回 `am_noproc`，新 `UNLINK` 依然严格回送 `UNLINK_ACK` 防对端卡死等待态；(6) `ERTS_CONTINUE_EXIT_DIST_SEND` 续传未完的分片分布发送（`dist_state`），随后由 `ERTS_CONTINUE_EXIT_DIST_LINKS`、`ERTS_CONTINUE_EXIT_DIST_MONITORS` 与 `ERTS_CONTINUE_EXIT_DIST_PEND_SPAWN_MONITORS` 分片发出暂存的非立即数跨节点退出与监控报文。

---

## 第 2 章 · OTP 23.3/24 新链接协议与 `NewLinking.tla`：消除并发竞态与半边链接

### 2.1 旧链接协议的半边链接竞态为何无法靠加锁修补

OTP 23.3 之前的两报文链接协议（`LINK` 与 `UNLINK`）在单端串行操作时表现正常，但只要双端并发交叉操作，就会永久撕裂双向对称不变量 [[17]](https://www.erlang.org/doc/apps/erts/erl_dist_protocol.html)：

```text
旧链接协议半边链接竞态（A、B 初始已链接）
  t1: A 调 unlink(B) -> A 立即删表（无链），发 UNLINK -> B
  t2: B 尚未收到 UNLINK，先调 unlink(A) 再立刻重调 link(A)
      -> B 最终有链，依次发出 UNLINK、LINK -> A
  t3: B 收到 A 的 UNLINK -> B 删表（B 终态：无链）
  t4: A 收到 B 的 UNLINK（忽略）与 LINK -> A 建表（A 终态：有链）
  终态：在途信号排空后，A 连着 B 而 B 未连 A —— 半边链接永久驻留
```

同样地，A 调 `unlink(B)` 刚返回而 B 恰好并发崩溃发出 `EXIT`，旧协议无法区分该 `EXIT` 属于已撤销旧链还是随后新建的链接。OTP 21 把本地链接异步化后，这套原本潜伏在跨节点网络延迟里的竞态直接暴露在单机多核之间。

### 2.2 新链接协议三报文状态机与官方 `NewLinking.tla` 证明

OTP 23.3（`OTP-17127`）推出三报文新链接协议，新增携带唯一标识的确认信号 `UNLINK_ACK` [[17]](https://www.erlang.org/doc/apps/erts/erl_dist_protocol.html)。分布协议在 `dist.h:55, 179-180` 与 `dist.c:1472-1495` 定义了协商位 `DFLAG_UNLINK_ID = 0x2000000` 及四元组控制报文 `DOP_UNLINK_ID = 35`、`DOP_UNLINK_ID_ACK = 36` [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.c)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h)。OTP 26 通过 PR `#6072`（`OTP-18140`）将 `DFLAG_UNLINK_ID` 升格为强制握手条件 [[23]](https://github.com/erlang/otp/pull/6072)。

每个进程维护单调递增、跳过 0 的 64-bit 撤链号生成器 `erts_proc_sig_new_unlink_id()`（`erl_proc_sig_queue.h:1908`），并在每个 `ErtsILink` / `ErtsELink` 中嵌入 `Uint64 unlinking` 字段：

- **撤链留占位符**：A 调用 `unlink(B)`（`bif.c:1231-1250`）命中 `ilnk->unlinking == 0` 的节点时，清掉优先链接标志 `unlink_clear_prio()`，写入新撤链号 `ilnk->unlinking = id` 并保留节点在树中，随后向 B 发送 `ERTS_SIG_Q_OP_UNLINK(id)` [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)。
- **对端一律回 ACK**：B 收到 `UNLINK(id)`（`erl_proc_sig_queue.c:6699-6726`）时，仅当本端节点存在且自身不处于等待确认态（`!ilnk->unlinking`）才删表，并无论是否删表均沿 FIFO 通道回送 `ERTS_SIG_Q_OP_UNLINK_ACK(id)`。
- **核对撤链号摘表**：A 收到 `UNLINK_ACK(id)`（`erl_proc_sig_queue.c:6758-6772`）时，严格校验 `ilnk->unlinking == sulnk->id` 相等才删表释放。

官方在 `erts/emulator/internal_doc/NewLinking.tla` 中用 TLA+ 形式化建模，并以 TLC 在 `next_send =< 15`、`Cardinality(msgs) =< 10` 的双进程状态空间下穷举验证了 `TypeOK` 与收敛不变量 `ValidState` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/NewLinking.tla)：

```text
(* erts/emulator/internal_doc/NewLinking.tla (OTP 29.2) 核心动作与收敛不变量 *)
Link(self) ==
  /\ procState[self].type = "unlinked"
  /\ msgs' = msgs \cup {MkMsg(self, "link", -1)}
  /\ procState' = [procState EXCEPT ![self].type = "linked",
                                    ![self].next_send = @ + 1,
                                    ![self].wait_unlink_ack = -1]
Unlink(self) ==
  /\ procState[self].type = "linked"
  /\ msgs' = msgs \cup {MkMsg(self, "unlink", -1)}
  /\ procState' = [procState EXCEPT ![self].type = "unlinked",
                                    ![self].next_send = @ + 1,
                                    ![self].wait_unlink_ack = procState[self].next_send]
RecvLink(self, msg) ==
  LET type == IF procState[self].wait_unlink_ack /= -1 THEN "unlinked" ELSE "linked"
  IN /\ msgs' = msgs \ {msg}
     /\ procState' = [procState EXCEPT ![self].type = type, ![self].next_recv = @ + 1]
RecvUnlink(self, msg) ==
  /\ msgs' = (msgs \ {msg}) \cup {MkMsg(self, "unlink_ack", procState[self].next_recv)}
  /\ procState' = [procState EXCEPT ![self].type = "unlinked",
                                    ![self].next_recv = @ + 1, ![self].next_send = @ + 1]
RecvUnlinkAck(self, msg) ==
  LET wack == IF procState[self].wait_unlink_ack = msg.ack THEN -1
              ELSE procState[self].wait_unlink_ack
  IN /\ msgs' = msgs \ {msg}
     /\ procState' = [procState EXCEPT ![self].next_recv = @ + 1, ![self].wait_unlink_ack = wack]
ValidState ==
  IF msgs /= {} THEN TRUE
  ELSE \A p \in PROCS : \A p2 \in PROCS : procState[p].type = procState[p2].type
```

![新链接协议状态机：用唯一撤链号消除并发半边链接](assets/16-links-monitors-exit-signals/fig-04.svg)

对照三种最棘手的并发交错，可见 C 实现与 TLA+ 规约严密对应：

1. **撤链遭遇并发 `LINK` 或旧 `EXIT_LINKED`**：A 置 `unlinking = 42` 后收到 B 提前发出的 `LINK`，`erl_proc_sig_queue.c:6641` 查树发现占位节点即丢弃新 `nlnk`；若抢先抵达的是 B 崩溃发出的旧 `EXIT_LINKED`，`handle_exit_signal()`（`erl_proc_sig_queue.c:4682`）见 `unlinking != 0` 直接销毁信号并删表，保证 `unlink(B)` 返回后不会再收到来自 B 的新断链退出信号 [[18]](https://www.erlang.org/doc/apps/erts/erlang.html)。
2. **双端同时发起 `unlink`**：A 设 `unlinking = 42`、B 设 `unlinking = 99`。互相收到对方的 `UNLINK` 时，因本端 `unlinking != 0` 均保留自身等待号并回送 ACK；待匹配 ACK 各自抵达后，两端同时删表收敛为无链。
3. **撤链未等 ACK 立刻重调 `link(B)`**：`bif.c:170-176` 见节点 `unlinking == 42` 时直接清零 `ilnk->unlinking = 0` 并发送新 `LINK`。按 FIFO 顺序，B 先收 `UNLINK(42)` 删表回 `UNLINK_ACK(42)`，再收新 `LINK` 建表；A 收到迟到 `UNLINK_ACK(42)` 时校验 `0 == 42` 为假安全忽略，两端收敛为活跃 `linked`。

![并发建链撤链时序：按序确认收敛两端视图至一致](assets/16-links-monitors-exit-signals/fig-05.svg)

### 2.3 历史角落：`link/1` 遇已死进程的同步 `noproc` 分支

`bif.c:162-163, 411-423` 为历史兼容保留了一条特殊分支：目标为已死本地进程且调用方未开启 `trap_exit` 时，`link/1` 同步抛出 `error:noproc`；而若目标在 `erts_proc_lookup(other)` 后并发死亡、或调用方开启 `trap_exit`、或目标是远端进程，则 `link/1` 返回 `true` 并异步投递 `OP_EXIT_LINKED(noproc)` 或 `noconnection`。因此父子原子建链应选用 `spawn_link/3`，确定性死亡通知应选用统一回报 `{'DOWN', Ref, process, Pid, noproc}` 的 `monitor/2`。

---

## 第 3 章 · `normal` / `kill` / `killed` 与 `trap_exit` 语义不变量

### 3.1 `handle_exit_signal()` 逐行解剖：三段分支确立完整真值表

理解退出语义首先要拆清进程内部栈展开的「异常（`exit/1`、`error/1`、`throw/1`）」与进程间传递的「退出信号（`OP_EXIT_LINKED` 断链广播或 `exit/2,3`、`exit_signal/2,3` 发出的 `OP_EXIT`）」。OTP 29.2 在 `erl_proc_sig_queue.c:4738-4771` 用三段分支穷尽接收端处理 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)：

```c
/* erts/emulator/beam/erl_proc_sig_queue.c:4738-4771 (OTP 29.2) */
if (!ignore) {
    if ((op != ERTS_SIG_Q_OP_EXIT || reason != am_kill)
        && (c_p->flags & F_TRAP_EXIT)) {
        /* 分支 A：捕获退出，转为 {'EXIT', From, Reason} 放入邮箱（优先链接走插队） */
        if (prio) {
            remove_nm_sig(c_p, sig, next_nm_sig);
            cnt += insert_prepared_prio_msg(c_p, tracing, sig,
                                            xsigd->message, token, next_nm_sig);
        } else {
            convert_prepared_sig_to_msg(c_p, tracing, sig,
                                        xsigd->message, token, next_nm_sig);
        }
        conv_msg = sig;
    }
    else if (reason == am_normal
             && !(xsigd->u.link.flags & ERTS_SIG_LNK_X_FLAG_NORMAL_KILLS)) {
        /* 分支 B：未捕获退出且为普通 normal 信号，静默忽略 */
        destroy = !0;
        ignore = !0;
    }
    else {
        /* 分支 C：终止目标；来自 exit/2 的 kill 改写为 killed 再广播 */
        save = !0;
        exit = !0;
        if (op == ERTS_SIG_Q_OP_EXIT && reason == am_kill)
            reason = am_killed;
    }
}
```

结合发送端 `send_exit_signal_bif()`（`bif.c:1750-1773`）与 `F_TRAP_EXIT = (1 << 22)`（`erl_process.h:1652`），可提炼五条硬不变量 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)：

1. **唯有 `OP_EXIT + kill` 穿透 `F_TRAP_EXIT`**：外部 `exit(Pid, kill)` / `exit_signal(Pid, kill)` 绕过分支 A 强杀目标；进程自调 `exit(kill)` 沿链发出的 `OP_EXIT_LINKED` 可被 `trap_exit = true` 捕获为 `{'EXIT', From, kill}`。
2. **`kill` 命中即改写为 `killed`**：分支 C 将强杀封死在第一跳，开启 `trap_exit` 的父监督者收到 `{'EXIT', Child, killed}` 按策略重启，避免穿透整棵监督树。
3. **`exit(self(), normal)` 自杀特例与 `exit_signal/2,3`**：`bif.c:1759-1772` 在 `exit/2,3` 发给 `self()` 且 `trap_exit = false` 时置 `exit2_suicide` 与 `NORMAL_KILLS` 并跳入 `await_exit_trap` 同步自终结；而 `exit_signal/2,3` 传入 `exit2 = 0`（`bif.c:1882-1890`），发给 `self()` 的 `normal` 静默忽略。
4. **`normal` 遇 `trap_exit = true` 仍转消息**：分支 A 未排除 `am_normal`，任何链接子进程正常退出都会投递 `{'EXIT', From, normal}`，主循环漏收便会积压孤儿消息或被同步库函数误收。
5. **优先链接回收推迟至插队之后**：`erl_proc_sig_queue.c:4803-4810` 将 `erts_proc_sig_prio_item_deleted()` 置于 `insert_prepared_prio_msg()` 之后，防止最后一个优先项提前释放导致刚转化的优先 `'EXIT'` 丧失插队元信息。

| 信号来源与 `Op` | 携带 `Reason` | 接收者 `trap_exit = false` | 接收者 `trap_exit = true` | 终止后向外传播原因 |
|---|---|---|---|---|
| 链接正常退出（`OP_EXIT_LINKED`） | `normal` | 静默忽略 | 邮箱收到 `{'EXIT', From, normal}` | — |
| 链接异常崩溃（`OP_EXIT_LINKED`） | 非 `normal` | 终止自身 | 邮箱收到 `{'EXIT', From, Reason}` | 原样传播 `Reason` |
| 链接自调 `exit(kill)`（`OP_EXIT_LINKED`） | `kill` | 终止自身 | 邮箱收到 `{'EXIT', From, kill}`（可捕获） | 原样传播 `kill` |
| 他人调 `exit(Pid, normal)`（`OP_EXIT`） | `normal` | 静默忽略 | 邮箱收到 `{'EXIT', From, normal}` | — |
| 自调 `exit(self(), normal)`（`OP_EXIT` + `NORMAL_KILLS`） | `normal` | `await_exit_trap` 终止自身 | 邮箱收到 `{'EXIT', Self, normal}` | 传播 `normal` |
| 自调 `exit_signal(self(), normal)`（`OP_EXIT`） | `normal` | 静默忽略，返回 `true` | 邮箱收到 `{'EXIT', Self, normal}` | — |
| 显式 `exit(Pid, Reason)`（`OP_EXIT`） | 非 `normal`/`kill` | 终止自身 | 邮箱收到 `{'EXIT', From, Reason}` | 原样传播 `Reason` |
| 显式 `exit(Pid, kill)` / `exit_signal(Pid, kill)`（`OP_EXIT`） | `kill` | 终止自身 | 无视 `trap_exit`，强制终止 | 改写为 `killed` 传播 |

![退出信号精确真值决策树：按来源原因与捕获位分流](assets/16-links-monitors-exit-signals/fig-06.svg)

### 3.2 `trap_exit` 遇挂起与长邮箱饥饿：从 `#4390` 到 EEP 76 优先信号

开启 `trap_exit = true` 把退出决定权交给进程的 `receive` 循环，随之引入两类排障高发场景：

- **分布缓冲挂起导致 `trap_exit` 停机僵持（`erlang/otp#4390`）**：当高频跨节点发送进程触碰 `dist_buf_busy_limit` 被挂起（`suspended`）时，未开启 `trap_exit` 的进程收到 `exit(Pid, shutdown)` 可在信号队列层直接终止；而 `trap_exit = true` 的进程把信号转成了邮箱元组却卡在发送挂起点进不了 `receive` [[29]](https://github.com/erlang/otp/issues/4390)。治理路径一是监督树为 `shutdown` 设有限超时到期升级为穿透一切挂起与捕获位的 `exit(Pid, kill)`，二是在自带流控的发送者启用 `process_flag(async_dist, true)`（`bif.c:2032-2044`）。
- **长邮箱饥饿与 OTP 28–29.2 EEP 76 优先容错信号**：当 `trap_exit` 进程邮箱积压数万条业务消息，传统 FIFO 邮箱会把监督关停或故障 `'DOWN'` 压到队尾。EEP 76 在 OTP 29.2 已贯通全部容错原语 [[20]](https://www.erlang.org/eeps/eep-0076.html)：`link(Pid, [priority])` 与 `monitor(process, Pid, [priority])` 置位 `ERTS_ML_FLG_PRIO_ML`，使转化的 `'EXIT'`/`'DOWN'` 经 `insert_prepared_prio_msg()` 排到所有普通消息之前；`alias([priority])` 置位 `ERTS_ML_FLG_PRIO_ALIAS`，配合 `exit(Alias, Reason, [priority])` 实行「接收方授权 + 发送方声明」双端校验（`erl_proc_sig_queue.c:4670, 6044`），避免外部随意插队饿死常规流量。

![强杀隔离与别名丢弃时序：防级联崩溃与零脏消息](assets/16-links-monitors-exit-signals/fig-07.svg)

---

## 第 4 章 · Process Alias（EEP 53）、`demonitor([flush])` 与跨节点 `noconnection`

### 4.1 迟到回复污染与 `ErtsPRefThing` 中段拦截

OTP 24 之前，客户端发起带超时的 `gen_server:call/3` 即使超时后调用 `demonitor(Mref, [flush])`，服务端仍握着客户端永久有效的 PID，超时后算完发来的 `{Mref, Reply}` 仍会写进邮箱 [[19]](https://www.erlang.org/eeps/eep-0053.html)。按每秒漏入 500 条 200 B 迟到回复测算，1 小时累积 1,800,000 条（343.32 MiB），24 小时膨胀至 43,200,000 条（8,239.75 MiB），持续拖慢 GC 与选择性接收。

EEP 53 引入 Process Alias：调用 `alias/0,1` 或带 `{alias, Mode}` 的 `monitor/3` 时，`erts_make_pid_ref(c_p)` 构造 4 词（32 B）的 `ErtsPRefThing`（`erl_term.h:796-925`）——以 `marker = 0xffffffff` 区别于 64-bit 对齐指针的 Magic Ref，以头部 arity 3 区别于 3 词普通引用 `ErtsORefThing`，并在第 4 词（`num[3..4]`）直接内嵌 64-bit 目标 PID。发往别名的消息经 `ERTS_SIG_Q_OP_ALTACT_MSG` 投递至外队列，目标在 `handle_altact_msg()`（`erl_proc_sig_queue.c:6030-6042`）查 `ERTS_P_MONITORS(c_p)` 红黑树（$`O(\log K)`$，约 0.12 us）：一旦别名已注销或处于 `SPAWN_PENDING`，直接在中段队列回收消息，永不落入内队列邮箱。

`monitor/3` 的三种别名模式（`bif.c:723-738`）各司其职：
- **`{alias, explicit_unalias}`**：`demonitor` 或 `'DOWN'` 后将节点转为 112 B 独立 Alias 留在树中，直到显式 `unalias/1`。
- **`{alias, demonitor}`**：`demonitor` 或 `'DOWN'` 同步撤表令别名失活。`gen:do_call/4`（`lib/stdlib/src/gen.erl:235-281`）对本地 `infinity` 超时保留零额外开销的普通 `monitor/2`，对有限超时或跨节点调用则改用 `monitor(process, Process, [{alias, demonitor}])` + 非正规列表标签 `[alias | Mref]` + `[noconnect]` 发送，超时后 `demonitor(Mref, [flush])` 并做一次 `after 0` 清空边界回复，彻底拦截后续迟到消息 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl)。
- **`{alias, reply_demonitor}`**：在 `handle_altact_msg()` 收到首条回复时一步完成「删红黑树 + 失活别名 + 向目标发 `DEMONITOR`」。

### 4.2 `demonitor(Ref, [flush])` 底层双轨与扫描代价量化

`bif.c:613-668` 与 `erts_internal.erl:532-555` 揭示了 `demonitor(Ref, [flush])` 的快慢双轨 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_internal.erl)：
- **快路径**：`demonitor()` 在本地红黑树命中并删掉活跃监控节点（且 `multi == am_false`）时直接返回 `true`，零邮箱扫描。
- **慢路径**：若 `'DOWN'` 已落进内队列使 `demonitor()` 返回 `am_false`，`bif.c:647` 经 `BIF_TRAP3` 跳入 `erts_internal:flush_monitor_messages/3` 执行 `receive {_, Ref, _, _, _} -> Res after 0 -> Res end`。

尽管 `erts_internal.erl:546-555` 借哑函数 `'@flush_monitor_messages_refopt'/0` 保留了 `recv_marker` 优化，但业务代码一旦把多个并发 `Mref` 存进 `State` map 使其逃逸，慢路径即退化为从邮箱头部到尾部的线性扫描。按每条比对 100 ns、每秒 1,000 次超时核算：

| 邮箱积压深度 $`M`$ | 退化 `demonitor([flush])` 单次扫描 | 每秒 1,000 次超时耗 CPU 核数 | Process Alias 中段丢弃 | 相对提速 |
|---|---|---|---|---|
| 100 条 | 10.00 us | 0.01 核 | 0.12 us | 83.3x |
| 1,000 条 | 100.00 us | 0.10 核 | 0.12 us | 833.3x |
| 10,000 条 | 1,000.00 us（1.00 ms） | 1.00 核 | 0.12 us | 8,333.3x |
| 100,000 条 | 10,000.00 us（10.00 ms） | 10.00 核 | 0.12 us | 83,333.3x |

长寿汇聚进程若把多路 `Mref` 存入 `State`，应直接调用无 `[flush]` 的 `demonitor/1`，在 `handle_info({'DOWN', Ref, ...})` 中按 `maps:take/2` 静默丢弃已超时引用，避开 $`O(M \cdot Q)`$ 扫描雪崩。

### 4.3 发送端零分配快路径与非立即数深拷贝放大

`erts_proc_sig_send_monitor_down()`（`erl_proc_sig_queue.c:2814-2894`）按 `is_immed(reason)` 切出两条内存代价相差百倍的路径：
- **立即数路径**：直接把目标端 `u.target` 节点的 `other.item` 覆写为 `reason` 并原地入队，发送侧分配 0 B；接收端 `convert_to_down_message()` 构造 off-heap 5 元组与 3 词引用共 `80 + 9 * 8 = 152 B`，同时释放 144 B 旧监控块，净增仅 8 B/监控。
- **非立即数路径**：回落到 `send_gen_exit_signal()`（`erl_proc_sig_queue.c:1627-1770`），为每条监控独立申请组合消息堆片段并深拷贝整棵 `reason`（`sizeof(ErtsMessage) - sizeof(Eterm) = 80 B`，`ErtsExitSignalData = 4` 词，5 元组 6 词，引用 3 词）：

$$
B_{\text{down}}(W_{\text{reason}}) = 80 + (4 + 3 + 6 + W_{\text{reason}}) \times 8 = 184 + 8 W_{\text{reason}}\ \text{B}
$$

而本地链接因双端 `ErtsILink` 独立，一律经 `send_gen_exit_signal()` 发出并释放自身 56 B 节点：立即数每条占 144 B，非立即数每条占 $`144 + 8 W_{\text{reason}}`$ B。

### 4.4 跨节点 `noconnection` 广播与 `connection_id` 旧代隔离

跨节点链接与监控的远端半块统一挂在 `DistEntry->mld`（`ErtsMonLnkDist`，`erl_monitor_link.h:560-572`）的 `links` 双链、`monitors` 双链与 `orig_name_monitors` 红黑树上，并绑定单调递增的 32-bit `connection_id`。节点断连时，`dist.c` 立即置 `mld->alive = 0`，由 `ErtsConMonLnkSeqCleanup` 按 6 个阶段可让出地清扫：对跨节点链接发带 `ERTS_SIG_LNK_X_FLAG_CONNECTION_LOST` 与旧 `connection_id` 的 `OP_EXIT_LINKED(noconnection)`；对本地源端监控调用零分配快路径投递 `am_noconnection`；对本地目标监控发 `DEMONITOR` 摘链。每次触发扣费 `ERTS_MON_LNK_FIRE_REDS = 40` 归约（`dist.c:302`），使 100,000 条跨节点监控平摊到 1,000 个时间片（50 ns/red 下约 200.00 ms）温和释放。

若网络闪断后迅速重建新连接（`conn_id = 8`）并重连远程进程，片刻后旧连接（`conn_id = 7`）后台清理才送达迟到的 `noconnection` 信号，`erl_proc_sig_queue.c:4693-4706` 直接比对 `xsigd->u.link.connection_id != elnk->dist->connection_id`，将旧代幽灵信号静默丢弃并完整保留新链接；`bif.c:1335` 同步用连接编号保护 `unlink` 不误发到新连接上，把跨代重连彻底归约回单连接语义。

![跨节点断连隔离环：按连接编号屏蔽旧代幽灵信号](assets/16-links-monitors-exit-signals/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：别名内存泄漏、监控漏 `'DOWN'`、`ssh` 劫持与十万扇出风暴

### 5.1 【公开事故】IBM Cloudant / Apache CouchDB 升级 OTP 24 后 Process Alias 泄漏 35 GB `fix_alloc`（`erlang/otp#6947`，2023）

- **现象**：2023 年 3 月，Apache CouchDB / IBM Cloudant 维护者 Nick Vatamaniuc 报告集群从 OTP 23 升至 OTP 24 后 `fix_alloc` 内存单调爬升，运行约一个月后部分生产节点泄漏高达 35 GB [[21]](https://github.com/erlang/otp/issues/6947)。在一台已泄漏逾 20 GB 的线上节点上，`recon_alloc:memory(allocated_types, current)` 录得 `fix_alloc = 24,744,067,072` 字节，按内部标签拆解其中 `nsched_pid_ref_entry` 单项即占 14,674 MB，超过 `proc`（1,981 MB）、`monitor`（461 MB）与 `link`（259 MB）之和的五倍。
- **根因与修复**：OTP 24–25 为兼容不支持版本 4 节点容器类型（`DFLAG_V4_NC`，即最多携带 5 个 32-bit 整数标识的扩展引用，在 64-bit 堆上为 4 词 `ErtsPRefThing`）的 OTP 23 节点，在 ERTS 维护了一张全局别名表（`nsched_pid_ref_entry`）；进程携带未注销的活跃别名退出时漏掉了清理该全局表项。次日合入 PR `#6953`（`OTP-18496`，OTP 24.3.4.10 / 25.3）修补退出清理路径，复现内存稳在 87–115 MB [[22]](https://github.com/erlang/otp/pull/6953)；随后 OTP 26 借 PR `#6072` 强制 `DFLAG_V4_NC` 与 PR `#6073`（`OTP-18141`）整张删掉全局别名表，将别名全部收归进程红黑树 `ERTS_P_MONITORS`，在架构上清零此类泄漏 [[24]](https://github.com/erlang/otp/pull/6073)。

### 5.2 【公开事故】OTP 24 `{alias, reply_demonitor}` 叠加 `demonitor([flush])` 泄漏 `'DOWN'` 与 VM 硬崩（`erlang/otp#5310`，2021）

- **现象**：2021 年 10 月，`erlang/otp#5310` 报告以 `monitor(process, Pid, [{alias, reply_demonitor}])` 建立监控并调用 `demonitor(MRef, [flush])` 后，后续 `receive` 仍收到本应被清空的 `{'DOWN', MRef, process, Pid, {shutdown, reason}}`；早期 OTP 24.1 上相同复现直接打印 `beam/bif.c:474:demonitor(): Internal error: Unexpected monitor type` 导致整个 BEAM 节点崩溃中止 [[25]](https://github.com/erlang/otp/issues/5310)。
- **根因与修复**：两处缺陷叠加触发：一是 `demonitor()` 误将 `reply_demonitor` 归入 `explicit_unalias` 分支，把 `MRef` 降级为独立 `ERTS_MON_TYPE_ALIAS` 留在树中（二次 `demonitor` 撞上 `bif.c:474` 断言硬崩）；二是目标进程以非立即数元组 `{shutdown, reason}` 退出走 `ERTS_SIG_Q_TYPE_GEN_EXIT` 时，源端查红黑树命中残留的独立 Alias 却未过滤类型，误将 `'DOWN'` 放行进邮箱。PR `#5230`（OTP 24.1.1）与 PR `#5313`（`OTP-17722`，OTP 24.1.3）修正了撤表分支并在 `erl_proc_sig_queue.c:6392` 补上 `ERTS_MON_TYPE_ALIAS` 守卫 [[26]](https://github.com/erlang/otp/pull/5313)。

### 5.3 【公开事故】OTP `ssh` 客户端遭调用者 `trap_exit` 残留 `{'EXIT', Pid, normal}` 劫持断连（`erlang/otp#8223`，2024）

- **现象**：2024 年 3 月，`erlang/otp#8223` 报告在 OTP 25 与 26.0.2 上，调用 `ssh:connect/3` 的进程一旦开启 `trap_exit = true` 且邮箱里碰巧遗留着一条任意无关链接进程的 `{'EXIT', _, normal}`，SSH 握手便直接中止失败，而 OTP 23.1 无此故障 [[27]](https://github.com/erlang/otp/issues/8223)。
- **根因与修复**：提交 `1963f95` 为处理服务端 `parallel_login` 在 `ssh_connection_handler:handshake/3` 的 `receive` 中加了宽泛的 `{'EXIT', ...}` 分支，但客户端建连在调用者进程上下文同步执行 `handshake/3`，抢先吞掉了调用者邮箱里无关的 `{'EXIT', OtherPid, normal}` 并误判握手终止。PR `#8854`（`OTP-19246`，`ssh 5.2.3`）移除了客户端对调用者邮箱 `'EXIT'` 的错误匹配 [[28]](https://github.com/erlang/otp/pull/8854)。这也印证了一项通用准则：开启 `trap_exit` 的进程不仅需完整消费 `normal` 退出消息，还应避免直接同步调用内部含无 `Ref` 裸 `receive` 的库函数。

### 5.4 【示意】十万监控高扇出枢纽进程崩溃与跨节点 `noconnection` 广播算例

以下为按机制构造的示意算例（不含真实企业，数值均按 OTP 29.2 64-bit 结构体与扣费常量精确复算）：单节点核心枢纽 `Hub` 被 100,000 个本地会话 `monitor`，并与 500 个本地工作进程 `link`，稳态容器总计仅占 13.73 MiB（监控）+ 54.69 KiB（链接）。

- **对照 A（立即数 `shutdown` 退出）**：100,000 条监控走 `is_immed` 快路径，发送侧分配 0 B，接收端转换 152 B/条合计 14.50 MiB（抵扣释放的 13.73 MiB 旧监控块，净增仅 +0.76 MiB）；500 条链接每条 144 B 合计 70.31 KiB；整体总占用 14.56 MiB，本地监控拆链分 25 个时间片让出完成（50 ns/red 下约 5.00 ms）。
- **对照 B（10 KiB / 64 KiB 装箱原因崩溃）**：`Hub` 携带 10 KiB（1,280 词）状态栈崩溃时，全部 100,000 条监控跌入 `send_gen_exit_signal()`，每条深拷贝 10,424 B，瞬间推高 994.11 MiB（加 500 条链接 4.95 MiB，总计 999.06 MiB，为立即数退出的 68.60 倍）；若原因膨胀至 64 KiB（8,192 词），单条达 65,720 B，100,000 条监控拉爆 6.12 GiB（432.37 倍），直接击穿中小规格节点内存水位。
- **对照 C（100,000 跨节点监控 `noconnection` 风暴）**：稳态占 18.31 MiB（192 B/项），对端节点失联时按 `ERTS_MON_LNK_FIRE_REDS = 40` 分 1,000 个时间片（约 200.00 ms）温和派发立即数 `am_noconnection`（发送侧 0 B 深拷贝），但 200.00 ms 内唤醒的十万会话若无退避抖动将触发业务重连风暴。

![十万监控崩溃广播对比：立即数零拷贝对深拷贝放大](assets/16-links-monitors-exit-signals/fig-09.svg)

---

## 第 6 章 · Runbook：线上 Link / Monitor / Exit 信号健康检查与治理清单

- [ ] **增量巡检高扇出 `monitored_by` 与 `links`**：用 `erlang:processes_iterator/0` 抽样读取 `links`、`monitors`、`monitored_by` 长度，单进程 `monitored_by > 10,000` 或 `links > 2,000` 列入高扇出清单并规划分片或外置状态。
- [ ] **审计全节点非监督者 `trap_exit = true` 进程**：增量筛出开启 `trap_exit` 的业务进程，核实主循环已消费 `{'EXIT', _, normal}` 与未知 `Pid`，避免孤儿消息积压或被同步库函数误收（`#8223` 模式）。
- [ ] **压缩高扇出进程的崩溃原因体积**：对 `monitored_by > 5,000` 的枢纽进程，将超 1 KiB 状态外置至 ETS 或子进程，在异常边界截断大 `Reason`（优先立即数退出），阻断 `send_gen_exit_signal` 百倍深拷贝尖刺。
- [ ] **核查同步调用是否全面启用 Process Alias**：将手工 `monitor` + `demonitor(Ref, [flush])` 迁至 `monitor(process, Pid, [{alias, demonitor}])` 或标准 `gen_server:call`；对存入 `State` 的逃逸 `Ref` 禁用盲目 `[flush]`，改由 `handle_info` 丢弃已超时 `'DOWN'`。
- [ ] **持续观测 `fix_alloc` 分配曲线**：定期采集 `recon_alloc:memory(allocated_types, current)` 与 `instrument:carriers(#{allocator_types => [fix_alloc]})`；若 `fix_alloc` 连续 24 小时上涨且超 RSS 15%，先核验节点版本为 OTP 26+（规避 `#6947`），再查 `demonitor`/`unalias` 漏调。
- [ ] **升级前核验 `DFLAG_UNLINK_ID` 与 `DFLAG_V4_NC` 兼容**：滚动升级至 OTP 26+ 前，确认全部互联节点运行 OTP 24+，并核查自研 C Node、`erl_interface`、`jinterface` 客户端支持 `DOP_UNLINK_ID`/`DOP_UNLINK_ID_ACK`。
- [ ] **按最小授权评估 EEP 76 优先容错信号**：OTP 28/29.2 中仅对邮箱偶发超 10,000 且关停延迟超 500 ms 的关键进程启用 `link(Pid, [priority])`、`monitor(process, Pid, [priority])` 或 `alias([priority])`，不向不可信调用方暴露优先别名。
- [ ] **排查 `dist_buf_busy_limit` 挂起叠加 `trap_exit` 停机僵持**：对停在 `status == suspended` 且 `trap_exit == true` 的进程（`#4390` 模式），在监督树配置有限 `shutdown` 超时（到期由 `supervisor` 升级 `exit(Pid, kill)`），或对可控发送者启用 `process_flag(async_dist, true)`。
- [ ] **审查 `exit/2`、`exit/1` 与 `exit_signal/2` 语义边界**：仅在强制终结卡死 `trap_exit` 进程时使用 `exit(Pid, kill)`（确认其父监督者开启 `trap_exit` 接住 `killed`），并用无自杀特例的 `exit_signal/2` 替代面向 `self()` 的 `exit/2`。
- [ ] **启用 `system_monitor` 与限流追踪**：配置 `erlang:system_monitor(Collector, [{long_message_queue, {1000, 5000}}])` 捕获邮箱拐点；排查高频建撤链时用 `recon_trace` 或设限的 `erlang:trace(Pid, true, [procs])`（上限不超过 100 条/秒）。
- [ ] **压测跨节点万级监控 `noconnection` 与退避**：单对节点间远程监控超 20,000 条时，预发实测 `net_kernel:disconnect/1` 清理窗口与重连峰值；收敛为每节点代理订阅 `net_kernel:monitor_nodes/2` 本地扇出，或增加随机退避抖动。
- [ ] **固化容错拓扑改造的 24 小时灰度基线**：变更 `trap_exit`、拆分高扇出监控或引入优先信号前，在金丝雀节点留存 24 小时 `fix_alloc`、邮箱 P99、最大 `monitored_by` 与断连恢复耗时基线，确认无劣化再滚动推广。

---

## 延伸阅读

- 本书相邻篇：[ERL-04 PCB 与栈堆](./04-process-pcb-heap-stack-mailbox.md)、[ERL-05 信号双队列与优先消息](./05-signals-mailbox-priority-receive.md)、[ERL-13 `erts_alloc` 与内存碎片](./13-erts-alloc-carriers-fragmentation.md)、[ERL-17 `gen_server`/`gen_statem` 内核与背压](./17-gen-server-statem-backpressure.md)、[ERL-18 监督树重启策略与强度熔断](./18-supervision-trees-let-it-crash.md)、[ERL-20 分布网协议与 `net_ticktime`](./20-distribution-protocol-epmd-net-tick.md)。
- 跨语言兄弟书：[分布式算法演进录](https://zyaochen.github.io/distributed-algorithms/)（TLA+/TLC 校验与故障检测）、[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（`context` 取消树对比）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（Drop 与任务取消）、[SRE-Control](https://zyaochen.github.io/sre-control/)（重连风暴限流）与 [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（运行时泄漏排查）。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_monitor_link.h` — `ErtsMonLnkNode`, `ErtsMonitorData`, `ErtsILink`, `ErtsELink` & `ErtsMonLnkDist` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_monitor_link.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_monitor_link.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_monitor_link.c` — `erts_monitor_create`, `erts_link_internal_create` & Memory Accounting (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_monitor_link.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_monitor_link.c)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_proc_sig_queue.h` — Signal Queues & `erts_proc_sig_new_unlink_id` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.h)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_proc_sig_queue.c` — `handle_exit_signal`, `handle_altact_msg` & `send_gen_exit_signal` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)

[5] Erlang/OTP Team. `erts/emulator/beam/bif.c` — `link/1,2`, `unlink/1`, `monitor/2,3`, `demonitor/1,2`, `exit/2,3` & `exit_signal/2,3` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)

[6] Erlang/OTP Team. `erts/emulator/beam/erl_process.c` — `erts_continue_exit_process` & Yielding Teardown (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_process.h` — `F_TRAP_EXIT` Process Flag Definition (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_ptab.h` — `ERTS_P_LINKS`, `ERTS_P_MONITORS` & `ERTS_P_LT_MONITORS` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.h)

[9] Erlang/OTP Team. `erts/emulator/beam/erl_term.h` — `ErtsORefThing`, `ErtsPRefThing` & `EXTERNAL_PID_HEAP_SIZE` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)

[10] Erlang/OTP Team. `erts/emulator/beam/erl_message.h` — `ErtsMessage`, `ErlHeapFragment` & `erts_alloc_message` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)

[11] Erlang/OTP Team. `erts/emulator/beam/dist.c` — `ERTS_MON_LNK_FIRE_REDS`, `monitor_connection_down` & `DOP_UNLINK_ID` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.c)

[12] Erlang/OTP Team. `erts/emulator/beam/dist.h` — `DFLAG_UNLINK_ID`, `DOP_UNLINK_ID` & `DOP_UNLINK_ID_ACK` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h)

[13] Rickard Green. `erts/emulator/internal_doc/NewLinking.tla` — Formal TLA+ Model of the New Link Protocol (OTP 29.2, 2021–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/NewLinking.tla](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/NewLinking.tla)

[14] Erlang/OTP Team. `erts/preloaded/src/erts_internal.erl` — `flush_monitor_messages/3` & Reference Opt (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_internal.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_internal.erl)

[15] Erlang/OTP Team. `lib/stdlib/src/gen.erl` — `do_call/4` Using Monitor Process Aliases (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl)

[16] Erlang/OTP Team. Erlang Reference Manual — Processes, Signals, Links, Monitors & Aliases (OTP 29.2, 2026) [https://www.erlang.org/doc/system/ref_man_processes.html](https://www.erlang.org/doc/system/ref_man_processes.html)

[17] Erlang/OTP Team. ERTS User's Guide — Distribution Protocol & New Link Protocol (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_dist_protocol.html](https://www.erlang.org/doc/apps/erts/erl_dist_protocol.html)

[18] Erlang/OTP Team. `erlang` Module BIF Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erlang.html](https://www.erlang.org/doc/apps/erts/erlang.html)

[19] Rickard Green. EEP 53: Process Aliases Preventing Late Replies Reaching Clients (OTP 24.0, 2020–2021) [https://www.erlang.org/eeps/eep-0053.html](https://www.erlang.org/eeps/eep-0053.html)

[20] Erlang/OTP Team. EEP 76: Priority Messages (OTP 28.0, 2024–2025) [https://www.erlang.org/eeps/eep-0076.html](https://www.erlang.org/eeps/eep-0076.html)

[21] Nick Vatamaniuc (IBM Cloudant / CouchDB). Erlang/OTP Issue #6947: `fix_alloc` memory leak (`nsched_pid_ref_entry`) (2023) [https://github.com/erlang/otp/issues/6947](https://github.com/erlang/otp/issues/6947)

[22] Rickard Green. Erlang/OTP PR #6953: Alias cleanup fix (`OTP-18496`, OTP 24.3.4.10 / 25.3) (2023) [https://github.com/erlang/otp/pull/6953](https://github.com/erlang/otp/pull/6953)

[23] Rickard Green. Erlang/OTP PR #6072: Mandatory distribution features in OTP 26 (`DFLAG_V4_NC` & `DFLAG_UNLINK_ID`) (2022) [https://github.com/erlang/otp/pull/6072](https://github.com/erlang/otp/pull/6072)

[24] Rickard Green. Erlang/OTP PR #6073: Process alias optimization removing global alias table in OTP 26 (`OTP-18141`) (2022) [https://github.com/erlang/otp/pull/6073](https://github.com/erlang/otp/pull/6073)

[25] Erlang/OTP Issue #5310. `erlang:demonitor(MRef, [flush])` unreliable with `{alias, reply_demonitor}` (2021) [https://github.com/erlang/otp/issues/5310](https://github.com/erlang/otp/issues/5310)

[26] Rickard Green. Erlang/OTP PR #5313: `erlang:demonitor()` fixes for `{alias, reply_demonitor}` (`OTP-17722`) (2021) [https://github.com/erlang/otp/pull/5313](https://github.com/erlang/otp/pull/5313)

[27] Erlang/OTP Issue #8223. Erlang's SSH client fails to connect on unrelated `{'EXIT', Pid, normal}` message (2024) [https://github.com/erlang/otp/issues/8223](https://github.com/erlang/otp/issues/8223)

[28] Erlang/OTP PR #8854. Fix `ssh_connection_handler` `'EXIT'` mailbox matching (`OTP-19246`, `ssh 5.2.3`) (2024) [https://github.com/erlang/otp/pull/8854](https://github.com/erlang/otp/pull/8854)

[29] Erlang/OTP Issue #4390 (`ERL-1403`). Suspended processes with `trap_exit == true` are unable to exit (2020–2023) [https://github.com/erlang/otp/issues/4390](https://github.com/erlang/otp/issues/4390)

[30] Erik Stenman. The BEAM Book — Processes, Signals, Links and Monitors (2017–2025) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

---

上一篇：[ERL-15｜并发存储与内存回收｜persistent_term、字面量区全局 GC 与 atomics/counters 无锁原语](./15-persistent-term-atomics-literals.md) · [目录](./README.md) · 下一篇：[ERL-17｜OTP 容错与热代码演化｜gen_server / gen_statem 内核、同步调用超时与邮箱背压](./17-gen-server-statem-backpressure.md)
