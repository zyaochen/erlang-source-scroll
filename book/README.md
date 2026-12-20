# ERL-00｜索引｜Erlang 源码长卷：地图、篇目与阅读路径

> **一句话**：从 64 位 Eterm 位标记、进程堆栈与双队列邮箱一路讲到 BEAM SSA 编译器、BeamAsm 原生 JIT、4000 Reductions 抢占调度器、Dirty NIF、每进程分代 GC、erts_alloc 载体迁移、ETS/persistent_term、OTP 容错监督树、双版本热升级与分布式诊断，把 Erlang/BEAM 的 22 个核心机制域对齐到 Erlang/OTP 29.2 一手源码与真实公开事故。
>
> 🎯 **这本书解决什么问题**：写过 Erlang 或 Elixir、在线上踩过 Atom 表打满 / Refc Binary 堆外泄漏 / 邮箱积压选择性接收雪崩 / NIF 调度器崩塌 / `erts_alloc` 碎片 OOM / ETS 锁争用 / `persistent_term` 全局停顿 / `gen_server:call` 超时 / 监督树熔断 / 热更 Purge 杀进程 / Full Mesh 心跳抖动或 Mnesia 脑裂的工程师；想知道一行行为背后在 `erts/emulator/beam/` 与 `lib/` 里对应哪段 C 或 Erlang 代码、为什么这样设计、历史上又改过什么。
>
> 使用方式：先看本篇主旨与三种阅读路线，按需直达 6 大阶段 22 篇目，或从文末「按具体问题速查表」定位正在排查的线上问题。文中公开资料核对于 2026 年 12 月。

## 主旨与边界

Erlang 走过四十年，支撑其从电信交换机走到即时通讯、物联网消息队列与高可用软实时基础设施的，从来不是某项奇技淫巧，而是 BEAM/ERTS 如何在共享同一物理机的数百万 Actor 之间，靠隔离堆、4000 Reductions 抢占、有序异步信号、每进程 GC、双版本代码表与监督树把尾延迟和爆炸半径锁死在单进程边界内。全书按「机制 → 源码 → 演进」三步串起一条完整源码长卷：

- **机制**：每个抽象在语言、ERTS 与 OTP 层的精确语义、不变量和常见陷阱，配最小反例与可复算的词/字节/时延算例。
- **源码**：直接锚定 **Erlang/OTP 29.2** 一手源码（tag `OTP-29.2`，commit `4a11817e5a`，ERTS `17.1.3`，2026-12-09 发布）的 `erts/emulator/beam/`、`erts/emulator/beam/jit/`、`erts/emulator/internal_doc/`、`erts/preloaded/src/`、`erts/epmd/src/` 与 `lib/{compiler,stdlib,kernel,mnesia,runtime_tools,observer}/src/` 真实文件路径、结构体字段和常量。
- **演进**：从 JAM 与经典解释器到 SMP、Dirty Scheduler、BeamAsm x86-64/ARM64 JIT 与 OTP 24–29.2 的替换史，结合 66 起公开工程事故与 CVE/Issue 复盘标出真实边界。

全书建立在三份公开源码与运维导读的主线之上，重写并补齐 OTP 24–29.2 的一手演进：

- Erik Stenman《The BEAM Book》（经典 ERTS 架构、标签、进程、内存与调度器脉络）
- Fred Hebert《Erlang in Anger》（生产级故障模式、背压与在线诊断实战）
- Erlang/OTP 官方 ERTS Internal Docs 与 System Documentation（<https://www.erlang.org/doc/>）

全书规模：22 篇正文 + 1 篇总览索引、199 张手绘 SVG（每篇 9 张 + 本篇总览 1 张）、66 起公开事故、22 份纯标准库可复算 Python 算例脚本、656 条一手引用。全书已按篇完成独立事实核查与 53 项源码回填。

与兄弟书的分工（按需跳转，不重复展开）：

- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 GMP 调度器、Green Tea GC 与运行时源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、async/Pin 与并发内存序源码长卷。
- [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：CPython 3.15.3 对象模型、PEP 659/703 无 GIL 与 mimalloc 源码长卷。
- [分布式算法演进录](https://zyaochen.github.io/distributed-algorithms/)：共识、分区、成员协议与工业实现。
- [SRE-Control](https://zyaochen.github.io/sre-control/)：过载保护、熔断限流与反馈控制环。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上进程运行时治理。

## 阅读路线（三种入口）

1. **想搞清 BEAM 进程为什么轻、代码怎么跑、调度和抢占为什么能保住尾延迟**：按顺序读 [ERL-01](./01-eterm-tagging-box-atoms.md) → [ERL-02](./02-binaries-subbin-refc-bitstrings.md) → [ERL-04](./04-process-pcb-heap-stack-mailbox.md) → [ERL-05](./05-signals-mailbox-priority-receive.md) → [ERL-07](./07-beam-isa-loader-registers.md) → [ERL-08](./08-beamasm-jit-x86-arm64.md) → [ERL-09](./09-scheduler-reductions-preemption.md)。
2. **线上遇到 RSS 暴涨、Refc Binary 泄漏、NIF 堵调度器、ETS 争用或 `persistent_term` 抖动**：读 [ERL-02](./02-binaries-subbin-refc-bitstrings.md) → [ERL-10](./10-dirty-schedulers-nifs-ports.md) → [ERL-11](./11-timers-bif-trapping-sys-io.md) → [ERL-12](./12-per-process-gc-generational-mso.md) → [ERL-13](./13-erts-alloc-carriers-fragmentation.md) → [ERL-14](./14-ets-concurrency-tables-decentralized.md) → [ERL-15](./15-persistent-term-atomics-literals.md)。
3. **设计高可用 OTP 服务、排查 `gen_server` 雪崩、热更强杀、跨节点分区脑裂与线上诊断**：读 [ERL-16](./16-links-monitors-exit-signals.md) → [ERL-17](./17-gen-server-statem-backpressure.md) → [ERL-18](./18-supervision-trees-let-it-crash.md) → [ERL-19](./19-code-loading-hot-upgrade-purge.md) → [ERL-20](./20-distribution-protocol-epmd-net-tick.md) → [ERL-21](./21-mnesia-pg-global-consistency.md) → [ERL-22](./22-tracing-recon-crash-dumps-observer.md)。

## 6 大阶段 22 篇目

| 阶段 | 篇目 |
|---|---|
| 值、进程与邮箱 | [ERL-01 Eterm 位标记、立即数、Boxed 堆对象与全局 Atom 表](./01-eterm-tagging-box-atoms.md)；[ERL-02 Binary 四种内部表示、Sub-binary 视图与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)；[ERL-03 Tuple、List、Map（Flatmap/HAMT）与 OTP 29 Native Records](./03-tuples-lists-maps-records.md)；[ERL-04 进程控制块 PCB、共享栈堆布局与 hibernate/0 瘦身](./04-process-pcb-heap-stack-mailbox.md)；[ERL-05 异步信号队列、选择性接收优化与 EEP 76 优先消息](./05-signals-mailbox-priority-receive.md) |
| 编译与 BeamAsm JIT | [ERL-06 编译器管线：Erlang AST、Core Erlang、BEAM SSA 与别名分析](./06-compiler-pipeline-core-ssa.md)；[ERL-07 BEAM 寄存器虚拟机、X/Y/F 寄存器与模块加载器](./07-beam-isa-loader-registers.md)；[ERL-08 BeamAsm 原生 JIT：从解释器到 AsmJit 模板编译（OTP 24–29）](./08-beamasm-jit-x86-arm64.md) |
| 调度、抢占与外部边界 | [ERL-09 软实时调度器、4000 Reductions 抢占与 Run Queue 负载均衡](./09-scheduler-reductions-preemption.md)；[ERL-10 Port、NIF、Dirty Scheduler 隔离与 enif_consume_timeslice](./10-dirty-schedulers-nifs-ports.md)；[ERL-11 分层时间轮、BIF Trapping 让出与 enif_select / socket I/O](./11-timers-bif-trapping-sys-io.md) |
| 并发存储与内存回收 | [ERL-12 每进程分代复制 GC、Fullsweep 触发与 MSO 堆外清单](./12-per-process-gc-generational-mso.md)；[ERL-13 erts_alloc 分配器家族、Carrier 迁移策略与内存碎片治理](./13-erts-alloc-carriers-fragmentation.md)；[ERL-14 ETS 并发存储引擎：哈希/有序树、write_concurrency 与去中心化计数](./14-ets-concurrency-tables-decentralized.md)；[ERL-15 persistent_term、字面量区全局 GC 与 atomics/counters 无锁原语](./15-persistent-term-atomics-literals.md) |
| OTP 容错与热代码演化 | [ERL-16 Link、Monitor、Exit 信号传播与 trap_exit 语义不变量](./16-links-monitors-exit-signals.md)；[ERL-17 gen_server / gen_statem 内核、同步调用超时与邮箱背压](./17-gen-server-statem-backpressure.md)；[ERL-18 监督树重启策略、强度熔断与 OTP Application 生命周期](./18-supervision-trees-let-it-crash.md)；[ERL-19 双版本代码表、热代码升级、Purge 杀进程与模块字面量清理](./19-code-loading-hot-upgrade-purge.md) |
| 分布式集群与生产诊断 | [ERL-20 Erlang Distribution 协议、EPMD、net_ticktime 与全连接网状瓶颈](./20-distribution-protocol-epmd-net-tick.md)；[ERL-21 Mnesia 事务锁、Distributed pg / global 与分区脑裂治理](./21-mnesia-pg-global-consistency.md)；[ERL-22 无侵入生产追踪（Trace Sessions）、msacc、Crash Dump 与在线诊断](./22-tracing-recon-crash-dumps-observer.md) |

## 4 个核心维度（全书统一用词）

- **结构**：值、进程、代码表与载体在 C 层怎么排布——64 位 Eterm 低位标签、Boxed 堆头、Refc Binary/MSO、Flatmap/16 路 HAMT、共享栈堆、BeamAsm 寄存器映射与 `erts_alloc` Carrier。
- **时序**：一次 4000 Reductions 抢占、一次信号入队与选择性接收、一次 Dirty NIF 切换、一次每进程复制 GC、一次退出信号传播或一次两阶段代码切换的状态迁移。
- **成本**：开销从哪儿来——每项词/字节占用、消息深拷贝 vs Refc Binary 零拷贝、ETS 拷贝与读写锁争用、`persistent_term` 全局扫描、Full Mesh $`O(N^2)`$ 心跳与 Mnesia 2PC，全部配可复算算例。
- **演进**：哪个 OTP 版本与 EEP 改的、为什么改、新方案引入了什么新边界，配演进图与公开事故复盘。

![BEAM 六代跃迁：从单核解释器走到原生 JIT 与现代 OTP 29](assets/00-index/fig-01.svg)

## 按具体问题速查（线上踩坑时该翻哪一篇）

| 你遇到的问题 | 直达篇目 |
|---|---|
| Atom 表打满致整机中止、Refc Binary 堆外滞留 OOM、大 Map/List 更新慢或想用 OTP 29 Native Records？ | [ERL-01](./01-eterm-tagging-box-atoms.md)、[ERL-02](./02-binaries-subbin-refc-bitstrings.md)、[ERL-03](./03-tuples-lists-maps-records.md) |
| 百万长连接怎么靠 `hibernate/0` 瘦身、邮箱积压拖垮选择性接收、控面指令如何用 EEP 76 优先消息插队？ | [ERL-04](./04-process-pcb-heap-stack-mailbox.md)、[ERL-05](./05-signals-mailbox-priority-receive.md) |
| 编译器 SSA 别名分析为什么能消除拷贝、`beam_load` 两阶段无锁加载与 BeamAsm JIT 怎么出原生码？ | [ERL-06](./06-compiler-pipeline-core-ssa.md)、[ERL-07](./07-beam-isa-loader-registers.md)、[ERL-08](./08-beamasm-jit-x86-arm64.md) |
| cgroup 误判核数、NIF 引发调度器崩塌、Dirty 池互相饿死、定时器取消挂死或 `socket` 子二进制放大 OOM？ | [ERL-09](./09-scheduler-reductions-preemption.md)、[ERL-10](./10-dirty-schedulers-nifs-ports.md)、[ERL-11](./11-timers-bif-trapping-sys-io.md) |
| 单进程大堆 Fullsweep 触发 Dirty GC、`max_heap_size` 提前杀进程、`erts_alloc` 载体碎片使 RSS 远超 `erlang:memory/0`？ | [ERL-12](./12-per-process-gc-generational-mso.md)、[ERL-13](./13-erts-alloc-carriers-fragmentation.md) |
| ETS 高并发读写锁打架、模块字面量进 ETS 为什么仍拷贝、`persistent_term:put` 引发全节点 GC 停顿？ | [ERL-14](./14-ets-concurrency-tables-decentralized.md)、[ERL-15](./15-persistent-term-atomics-literals.md) |
| `link`/`monitor` 时序竞态、`gen_server:call` 超时级联雪崩、监督树 `intensity/period` 熔断或热更 Purge 强杀进程？ | [ERL-16](./16-links-monitors-exit-signals.md)、[ERL-17](./17-gen-server-statem-backpressure.md)、[ERL-18](./18-supervision-trees-let-it-crash.md)、[ERL-19](./19-code-loading-hot-upgrade-purge.md) |
| EPMD 断连、`+zdbbl` 挂起发送方、60+ 节点 Full Mesh 瓶颈、Mnesia 分区脑裂、`pg`/`global` 与 Trace Sessions / 加密 Crash Dump 诊断？ | [ERL-20](./20-distribution-protocol-epmd-net-tick.md)、[ERL-21](./21-mnesia-pg-global-consistency.md)、[ERL-22](./22-tracing-recon-crash-dumps-observer.md) |

## 单位与口径

- 时间：`ns` / `µs` / `ms` / `s`，单表与算例口径统一。
- 容量：`B` / `KiB` / `MiB` / `GiB`，二进制单位用大写 `i`（默认 64 位架构、1 词 = 8 B 口径；涉及 32 位位图或外部复盘原单位如 KB 时显式注明）。
- 默认源码基线为 Erlang/OTP 29.2（2026-12-09 发布，tag `OTP-29.2`，commit `4a11817e5a`，ERTS `17.1.3`）；讨论历史版本与已修复缺陷时均标注精确 OTP 版本号、EEP 或 GitHub Issue/PR 编号。

## 致谢与延伸阅读

- Erik Stenman《The BEAM Book》、Fred Hebert《Erlang in Anger》以及 Erlang/OTP 官方 ERTS Internal Docs 构成了本书的架构地图；
- Erlang/OTP 核心团队、RabbitMQ、EMQX、Discord、WhatsApp、Apache CouchDB、Klarna、Basho/Riak、Heroku 与 Elixir 社区的公开源码、EEP 与事故复盘提供了大量一手工程证据。

相关兄弟书：

- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 运行时、GMP 调度器、Green Tea GC 与工具链源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、async/Pin 与编译器源码长卷。
- [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：CPython 3.15.3 对象模型、PEP 659/703 无 GIL 与 mimalloc 源码长卷。
- [分布式算法演进录](https://zyaochen.github.io/distributed-algorithms/)：共识、分区、成员协议与工业实现。
- [SRE-Control](https://zyaochen.github.io/sre-control/)：过载保护、熔断限流与反馈控制环。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上运行时治理与排障清单。

---

上一篇：无（本篇为总览） · [目录](./README.md) · 下一篇：[ERL-01｜值、进程与邮箱｜Eterm 位标记、立即数、Boxed 堆对象与全局 Atom 表](./01-eterm-tagging-box-atoms.md)
