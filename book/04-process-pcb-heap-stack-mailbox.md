# ERL-04｜值、进程与邮箱｜进程控制块 PCB、共享栈堆布局与 hibernate/0 瘦身

> **一句话**：BEAM 把进程控制块压进 94 词固定结构、把调用栈与年轻代堆放进同一块 233 词连续内存相向生长，再借 OTP 28 的 `erlang:hibernate/0` 保留栈瘦身与 `processes_iterator/0` 零锁分批遍历，在单节点百万并发长连接下守住每进程千字节级底噪与毫秒级巡检成本。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的 `struct process` 热区布局、栈堆共享红区与 `mbuf` 碎片、Process Dictionary 线性哈希、斐波那契两段堆阶梯与 25%–75% 缩容滞回、`hibernate/0` 与 `hibernate/3` 底层精切重分配，以及 `ErtsPTab` 缓存行交错分布与 `processes_iterator/0` 逐层拆到源码行级，帮助排查「空闲连接内存不降」「开启 `hibernate_after` 仍触发内存告警」「大节点巡检进程表导致卡顿或 OOM」三类线上顽疾。
>
> 使用方式：可顺读建立从单进程 327 词初始剖面到百万连接进程表治理的完整模型，也可直接对照末节 Runbook 排查线上进程内存与休眠异常。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（327 词底噪与相向栈堆）**：64-bit 空闲进程 `process_info(Pid, memory)` 为 327 词（2,616 B），含 94 词（752 B）`struct process` PCB 与 `H_DEFAULT_SIZE = 233` 词（1,864 B）堆栈共享块 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)[[15]](https://www.erlang.org/doc/system/eff_guide_processes.html)；堆向上、栈向下相向生长并留 `S_REDZONE` 红区，退出整块回收。
- **结论 2（斐波那契阶梯与 25% 滞回）**：`erl_gc.c` 前 23 级按 `heap_sizes[i-1] + heap_sizes[i-2] + 1`（1.618x）增至 833,026 词，第 23 级起改 20% [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)；`adjust_after_fullsweep()` 仅在占用低于 25% 时缩容，46,422 词堆回落至 12,000 词（25.85%）后长期不缩。
- **结论 3（`hibernate/0` 多 120 B/连接却保栈）**：OTP 28 `erlang:hibernate/0`（PR `#9406`）编译为指令 `i_hibernate`，经 `temp_alloc` 临时汇集再精切重分配并释放老年代，避开 `realloc` 碎片 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)[[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_common.c)[[22]](https://github.com/erlang/otp/pull/9406)。按 600 词活堆与 16 词栈测算，100 万连接占 5.40 GiB（较活跃年轻代 20.05 GiB 降 73.1%，较双代 51.23 GiB 降 89.5%），仅比弃栈 `hibernate/3`（5.29 GiB）多 114.44 MiB（+2.11%）。
- **结论 4（百万默认上限与 250x 遍历瘦身）**：OTP 27（PR `#7388`）将默认 `+P` 由 262,144 升至 1,048,576，静态表由 4.00 MiB 增至 16.00 MiB [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)[[20]](https://github.com/erlang/otp/pull/7388)。百万活进程下 `processes/0` 需 1,049 次写锁与 15.26 MiB 链表（峰值 22.89 MiB）；OTP 28 `processes_iterator/0` + `processes_next/1`（PR `#9129`）零锁分批扫描，单批上限 8,003 词（62.52 KiB），缩减 249.9 倍 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.c)[[21]](https://github.com/erlang/otp/pull/9129)。
- **结论 5（线上休眠失效的三条真实路径）**：大堆（`>= 131,072` 词）转 Dirty GC Hibernate 时并发信号竞态丢唤醒（CouchDB `#10651`） [[23]](https://github.com/erlang/otp/issues/10651)；`tls_sender` 漏传 `hibernate_after` 令 RabbitMQ 滞留高水位告警（`#6373`） [[25]](https://github.com/erlang/otp/issues/6373)；`emit_stats` 与 30 s 保活定时器撞期惊醒令 EMQX 166,666 条 TLS 连接休眠率跌至 14%、RSS 涨向 12,238 MiB（`emqx#19850`） [[27]](https://github.com/emqx/emqx/pull/19850)。

全文按四维展开：结构拆解 `struct process` 热区、相向栈堆、`ProcDict` 与 `ErtsPTab`；时序追踪建进程、`hibernate/0` 搬迁与双遍历；成本复算 327 词基线、堆阶梯、百万连接与遍历尖峰；演进串联 R11B 32K 锁表、R16B 无锁表、OTP 27 百万上限至 OTP 28–29.2 保留栈休眠与无锁迭代。

![BEAM 进程模型四代演进：无锁表与保留栈休眠](assets/04-process-pcb-heap-stack-mailbox/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 单进程初始占多少内存？`proc_lib` 隐性开销何来？ | `struct process`、233 词栈堆、`S_REDZONE`、`ProcDict` | `erlang:process_info(Pid, memory)` |
| 第 2 章 | 峰值过后进程堆为何不缩容？ | `heap_sizes[]` 阶梯、25%–75% 滞回、`max_heap_size` | `erlang:process_info(Pid, garbage_collection)` |
| 第 3 章 | `hibernate/0` 与 `hibernate/3` 差多少？如何避碎片？ | `i_hibernate`、`temp_alloc` 精切、`F_DIRTY_GC_HIBERNATE` | `recon:proc_count(memory, 20)` |
| 第 4 章 | 百万进程节点调 `processes/0` 为何卡顿或 OOM？ | `ErtsPTab` 缓存行交错、倒置读写锁、`processes_iterator/0` | `erlang:system_info(process_count)` |
| 第 5 章 | 脏休眠卡死、TLS 告警不退与定时惊醒如何发生？ | CouchDB `#10651`、RabbitMQ `#6373`、EMQX `#19850`/`#16746` | `erlang:process_info(Pid, [status, total_heap_size])` |
| 第 6 章 | 上线前与排障中按什么量化阈值逐项核查？ | 12 项量化核查与安全巡检基线 | `recon` / `recon_alloc` / `memsup` |

---

## 第 1 章 · 进程控制块 PCB、共享栈堆布局与进程外围挂件

### 1.1 327 词初始剖面、`erl_create_process` 与分配器分层

BEAM 在用户态实现 Share-Nothing 私有堆进程，避开 OS 线程的内核控制块与兆字节栈 [[18]](https://github.com/happi/theBeamBook)[[29]](https://www.erlang-factory.com/conference/SFBay2012/speakers/RickReed)。64-bit 新建空闲进程 `process_info(Pid, memory)` 为 2,616 B（327 词） [[15]](https://www.erlang.org/doc/system/eff_guide_processes.html)，按生命周期分属四类分配器（`erl_alloc.types`）：

```text
单进程 327 词（2,616 B，64-bit）初始组成与分配器归属（OTP 29.2）
├─ struct process PCB      94 词（  752 B）  → fix_alloc   (ERTS_ALC_T_PROC)
├─ 初始堆 + 栈共享区       233 词（1,864 B）  → eheap_alloc (ERTS_ALC_T_HEAP)
├─ 进程字典 / 溢出参数     按需（88 B 起）    → std_alloc   (ERTS_ALC_T_PROC_DICT / ARG_REG)
└─ 节点级进程表槽位         16 B / 槽         → ll_alloc    (ERTS_ALC_T_PROC_TABLE)
```

`erl_create_process()`（`erl_process.c:12437–12653`）完成五步初始化 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)：校验 MFA 并继承父运行队列；调 `alloc_process()` 从 `fix_alloc` 取 PCB 并在 `erts_proc` 原子抢槽（满表报 `Too many processes` / `system_limit`）；按 `copy_shared_calculate()` 算得参数体积加 `S_RESERVED` 后与 `min_heap_size`（默认 `H_DEFAULT_SIZE = 233`）取大并经 `erts_next_heap_size()` 对齐；向 `eheap_alloc` 申请 `[heap, hend)`，置 `htop = high_water = heap`、`old_heap = NULL`、`stop = hend - CP_SIZE` 并埋入 `make_cp(beam_normal_exit)`（`FP_RA` 模式下连写帧指针 `NULL`）；将 `arg_reg` 指向内联 `def_arg_reg[6]`，装填 MFA 与参数后解锁入队。

### 1.2 `struct process` 热区布局：ARM64 `STP` 对齐、`def_arg_reg[6]` 与 `ErtsPSD` 懒分配

`struct process`（`erl_process.h:1043–1205`）按访问频次排布，服务 BeamAsm 编码与缓存命中 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)：

```c
/* erts/emulator/beam/erl_process.h:1043-1174 (OTP 29.2 摘录) */
struct process {
    ErtsPTabElementCommon common; /* 置首：PID、refc、timer、links、monitors */
    Eterm *htop, *stop;           /* BeamAsm 热区：紧邻以适配 disp8 与 ARM64 STP/LDP */
    Uint freason; Eterm fvalue;
    Sint32 fcalls; Uint32 flags;  /* 归约计数 / F_HIBERNATED 等标志 */
    Eterm *arg_reg, def_arg_reg[6];         /* 内联 6 词 X 寄存器暂存区 */
    Eterm *heap, *hend, *abandoned_heap;
    Uint heap_sz, min_heap_size, min_vheap_size, max_heap_size;
    ErtsCodePtr i; Sint catches, return_trace_frames;
    /* ... sig_qs, dictionary(NULL), high_water, old_heap(NULL), off_heap ... */
    ErlHeapFragment *mbuf, *live_hf_end; Uint mbuf_sz;
    erts_atomic_t psd;                      /* ErtsPSD 懒分配槽，默认 NULL */
    Uint64 bin_vheap_sz, bin_old_vheap_sz, bin_old_vheap;
    erts_atomic32_t state, xstate;
    ErtsSignalInQueue sig_inq; erts_proc_lock_t lock;
    ErtsSchedulerData *scheduler_data; erts_atomic_t run_queue;
};
```

PCB 压稳在 94 词（752 B）依托三项取舍：`htop`/`stop` 与 `freason`/`fvalue` 成对置顶供 ARM64 BeamAsm 用单条 `STP`/`LDP` 批量读写；`def_arg_reg[6]` 覆盖常规换出（`arity <= 6`）免调 `std_alloc`，溢出 `arg_reg` 在 `erts_hibernate()` 时归还 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_common.c)；`dictionary`、`old_heap`、`mbuf` 与 `psd`（`ErtsPSD` 懒槽，存 `saved_calls`、延迟 GC 队列、NIF 陷阱等）默认全 `NULL`，`max_heap_size` 低 3 bit 打包 `KILL`/`LOG`/`INCLUDE_OH_BINS` 标志 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)。

![单进程 327 词初始剖面：PCB 热区与相向栈堆](assets/04-process-pcb-heap-stack-mailbox/fig-02.svg)

### 1.3 单块相向栈堆：`CP_SIZE`、`S_REDZONE` 红区与 `mbuf` 碎片退化

年轻代堆自低址向上指针碰撞（`htop += sz`），调用栈自高址向下压入 Y 寄存器帧与返回地址 `CP`，共享中间空白。因 BeamAsm 原生栈 `call`/`ret` 直接压返回地址，为防栈踩堆 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)，`erl_vm.h:106–117` 定义 `S_REDZONE = CP_SIZE * 3`、`S_RESERVED = CP_SIZE + S_REDZONE`：默认仅返回地址（`RA`，`CP_SIZE = 1`）占 3/4 词（32 B），帧指针模式（`FP_RA`，`CP_SIZE = 2`，供 `perf` 回溯）占 6/8 词（64 B）。

`HEAP_LIMIT(p) = MAX(htop, stop - S_REDZONE)` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)。Erlang 侧缺空间即在安全点 GC；C 侧 BIF 或跨核写消息不便挪堆时，`HAllocX()` 经 `erts_heap_alloc()` 申请外挂 `ErlHeapFragment` 链入 `p->mbuf` 并累加 `p->mbuf_sz`，多余词由 `HRelease()` 退回 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)。安全点检出 `(stop - htop) < (Sint)p->mbuf_sz` 即 GC 合并碎片；若处 `F_DISABLE_GC` 则暂将原主堆移入 `p->abandoned_heap`，待安全点由 `erts_deallocate_young_generation()` 回收 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)。

### 1.4 Off-heap MSO、Process Dictionary 线性哈希与 `erts_process_memory` 口径

- **堆外清单 `p->off_heap`（MSO）**：串起堆上所有超过 64 B 的 `BinRef`、Magic Ref（`ErtsMRefThing`）与跨节点 `ExternalThing`（其中 `BinRef` 与 Magic Ref 累加 `overhead`）；当 `overhead > bin_vheap_sz` 强制 GC 递减死对象引用计数，防 `binary_alloc` 泄漏（见 ERL-02、ERL-12）。
- **进程字典 `p->dictionary`（`ProcDict`）**：位于 `erl_process_dict.c`，桶数组经 `std_alloc` 落在堆外，默认 8 槽位（`erts_pd_initial_size = 8`，`+hpds` 可调），首次写入即分配 `PD_SZ2BYTES(8) = 88` B（11 词） [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dict.c)。三处细节影响线上：① `proc_lib.erl:313–315` 启动 OTP 行为进程时自动写入 `$ancestors` 与 `$initial_call`，令固定底座升至 `94 + 11 = 105` 词（840 B） [[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)；② `pd_hash_put()`（`erl_process_dict.c:666–668`）覆写已有键且新值为立即数时直接 `tp[2] = value` 原地赋值，零分配且守住老年代指针不变量；③ 增删经 `grow()`（每次裂 1–15 桶）与 `shrink()`（每次并 30% 槽位）渐进扩缩。

![每进程隔离内存域与堆外挂件：共享不可变数据边界](assets/04-process-pcb-heap-stack-mailbox/fig-03.svg)

排查时需严分 `process_info/2` 与 `erlang:memory/1` 口径（《Erlang in Anger》亦提醒区分私有堆、堆外二进制与分配器载体 [[19]](https://www.erlang-in-anger.com/)；源码见 `erl_bif_info.c:1983–2071` 与 `erl_process_dump.c:117–197` [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dump.c)）：

| 指标 | 单位 | 计入项（OTP 29.2 源码） | 未计入项（常见盲区） |
|---|---|---|---|
| `stack_size` / `heap_size` | 词 | `hend - stop` / 年轻代共享块 `p->heap_sz` | 老年代、`mbuf`、PCB、字典 |
| `total_heap_size` | 词 | `heap_sz` + 老年代 + `mbuf_sz` +（`on_heap` 消息） | PCB、`ProcDict`、`off_heap` 邮箱、Refc Binary |
| `memory` | 字节 | PCB + 各代堆/`mbuf` + 内队列消息 + `links`/`monitors` + 溢出 `arg_reg` + `ErtsPSD` + `ProcDict` | Refc Binary（归 `binary`）、进程表（归 `system`）、载体空洞 |
| `erlang:memory(processes)` | 字节 | 进程族分配器向 OS 申请的全部载体字节（含空洞） | `binary_alloc`、`ets_alloc` |

查询 `memory` 会遍历内队列并按 `mq_len / 4` 扣归约，高频轮询积压数十万消息的进程会拖慢采集端。

---

## 第 2 章 · 斐波那契堆增长阶梯、缩容滞回与 `max_heap_size` 进程级熔断

### 2.1 `heap_sizes[]` 两段式阶梯：23 级斐波那契 +1 与 20% 缓增

`erts_init_gc()`（`erl_gc.c:265–291`）预填全局只读阶梯 `heap_sizes[]`，前 23 级按斐波那契 +1 提速、第 23 级起改 20% 缓增 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)：

```c
/* erts/emulator/beam/erl_gc.c:265-291 (OTP 29.2) */
heap_sizes[0] = 12; heap_sizes[1] = 38;
for (i = 2; i < 23; i++)
    heap_sizes[i] = heap_sizes[i - 1] + heap_sizes[i - 2] + 1; /* +1 为块头 */
for (i = 23; i < ALENGTH(heap_sizes); i++) { /* 64-bit 上限 (1ULL<<53)/8 */
    heap_sizes[i] = heap_sizes[i - 1] + heap_sizes[i - 1] / 5;
    if ((heap_sizes[i] < 0) || heap_sizes[i] > max_heap_size) { i--; break; }
}
```

64-bit 共 138 档（32-bit 最多 59 档），`erts_next_heap_size(size, offset)` 二分取不小于 `size` 的档位。关键档位如下：

| 下标 `i` | 词数 `heap_sizes[i]` | 64-bit 字节 | 倍率 | 源码常量或线上对应 |
|---|---|---|---|---|
| 0 / 1 | 12 / 38 | 96 B / 304 B | 3.167x | 最小合法档 / 递推第二项 |
| 5 | 233 | 1,864 B（1.82 KiB） | 1.641x | `H_DEFAULT_SIZE` 默认初始堆 |
| 6 / 10 | 376 / 2,586 | 2.94 / 20.20 KiB | 1.618x | 首扩档 / 活跃连接年轻代 |
| 12 | 6,772 | 54,176 B（52.91 KiB） | 1.618x | TLS 握手与中等报文峰值 |
| 16 | 46,422 | 371,376 B（362.67 KiB） | 1.618x | `BIN_VH_MIN_SIZE = erts_next_heap_size(32768, 0)` |
| 17 / 19 | 75,113 / 196,650 | 586.82 KiB / 1.50 MiB | 1.618x | CouchDB `#10651` 堆 / 越过 131,072 词转脏核 |
| 22 / 23 | 833,026 / 999,631 | 6.36 / 7.63 MiB | 1.200x | 阶段 1 终点 / 阶段 2 切换 20% 起点 |

下标 16 解释了默认 `min_bin_vheap_size` 为何恒为 46,422：`erl_vm.h:67` 声明 `VH_DEFAULT_SIZE = 32768`，启动时在 `erl_init.c:280` 对齐至 `heap_sizes[16]` [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)。前 23 级 1.618x（近似 $`\varphi`$）比 2x 省空间，第 23 级切 1.20x 则避开了斐波那契 `fib(35) → fib(36)` 单步由 14 兆词跳至 24 兆词的过量预留 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)。

### 2.2 `adjust_after_fullsweep()` 25%–75% 滞回带与峰值黏滞

突发过后 `erlang:memory(processes)` 悬停高位，根因在 `adjust_after_fullsweep()`（`erl_gc.c:2070–2106`） [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)：

```c
/* erts/emulator/beam/erl_gc.c:2080-2104 (OTP 29.2) */
need_after = (HEAP_TOP(p) - HEAP_START(p)) + need + stack_size + S_RESERVED;
if (HEAP_SIZE(p) < need_after) grow_new_heap(p, next_heap_size(p, need_after, 0), objv, nobj);
else if (3 * HEAP_SIZE(p) < 4 * need_after) FLAGS(p) |= F_HEAP_GROW; /* > 75% 延迟扩档 */
else if (4 * need_after < HEAP_SIZE(p) && HEAP_SIZE(p) > H_MIN_SIZE) { /* < 25% 才缩容 */
    wanted = 2 * need_after;
    sz = wanted < p->min_heap_size ? p->min_heap_size : next_heap_size(p, wanted, 0);
    if (sz < HEAP_SIZE(p)) shrink_new_heap(p, sz, objv, nobj);
}
```

这条 25%–75% 滞回带防边界抖动，却造成峰值黏滞：46,422 词堆仅在 `need_after <= 11,605` 词（< 25.0%）时才缩容；稳态停在 12,000 词（25.85%）时剩余 34,422 词空白永不归还（超过 34,817 词即 > 75% 挂 `F_HEAP_GROW`），叠加默认 `fullsweep_after = 65535`，低频连接数日难缩。反观短命工作进程：瞬时构造 6,000 词中间结构的请求若由 233 词起步，会连穿 `376 → 610 → 987 → 1,598 → 2,586 → 4,185 → 6,772` 共 7 轮扩堆复制；借 `spawn_opt/4` 局部设 `{min_heap_size, 6772}` 则 0 轮扩堆并在退出时整块归还 [[15]](https://www.erlang.org/doc/system/eff_guide_processes.html)。

![斐波那契堆阶梯与缩容滞回带：低于 25% 才收缩](assets/04-process-pcb-heap-stack-mailbox/fig-04.svg)

### 2.3 `+hms` / `+hmbs` / `+hmax` 进程级熔断与堆外大二进制盲区

全局 `+hms`（233）与 `+hmbs`（32,768 → 46,422）宜保默认，以免抬高百万连接底座 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。`+hmax`（`max_heap_size`）配 `+hmaxk`（`true`）、`+hmaxel`（`true`）与 `+hmaxib`（`false`），由 `has_reached_max_heap_size()`（`erl_gc.c:3738–3746`）判界 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)：

```c
/* erts/emulator/beam/erl_gc.c:3738-3746 (OTP 29.2) */
static int has_reached_max_heap_size(Process *p, Uint total_heap_size) {
    Uint used = total_heap_size;
    if (MAX_HEAP_SIZE_FLAGS_GET(p) & MAX_HEAP_SIZE_INCLUDE_OH_BINS)
        used += p->bin_old_vheap + p->off_heap.overhead;
    return (used > MAX_HEAP_SIZE_GET(p));
}
```

越界时 `reached_max_heap_size()` 借 `ERTS_ALC_T_TMP` 临时堆写下含 `GC Info` 与 `Stacktrace` 的日志，随即投递不可捕获的 `kill` 信号把单进程失控隔离在节点 OOM 之前。需注意默认 `include_shared_binaries = false` 不计入 `bin_old_vheap + off_heap.overhead`，公网大报文解析进程显式开启 `include_shared_binaries => true` 方能兜住 Refc Binary 穿透。

---

## 第 3 章 · `erlang:hibernate/0` 保留栈瘦身、`hibernate/3` 弃栈重启与百万并发内存算例

### 3.1 `erts_hibernate()` 与 `garbage_collect_hibernate()`：绕道 `temp_alloc` 精切避碎片

`hibernate/3` 与 OTP 28 `hibernate/0` 在 C 层均进入 `erts_hibernate()`（`beam_common.c:1568–1602`） [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_common.c)：先在 `arity <= 6` 时归还溢出 `arg_reg`，持 `MSGQ | STATUS` 锁检查 `erts_proc_sig_fetch()`，邮箱非空直接切出，为空才解锁执行 `erts_garbage_collect_hibernate()` 并二次加锁复检，仍空则清除 `ERTS_PSFLG_ACTIVE` 沉睡并置 `F_HIBERNATE_SCHED`。

`garbage_collect_hibernate()`（`erl_gc.c:1012–1134`）靠四步完成精切 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)：

1. **大堆转 Dirty CPU 调度器**：入口置 `F_HIBERNATED`；扫描量达到 `ERTS_POTENTIALLY_LONG_GC_HSIZE`（`131,072` 词 = 1.00 MiB）时改置 `F_DIRTY_GC_HIBERNATE`，经 `erl_process.c:11181–11194` 交脏调度器执行，免卡同核短任务 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。
2. **全扫入 `temp_alloc` 临时汇集堆**：从 `temp_alloc`（`ERTS_ALC_T_TMP_HEAP`）申请 `collection_heap`，经 `full_sweep_heaps()` 紧缩拷贝年轻代、老年代与 `mbuf` 存活对象，释放老年代并清理死 MSO，得精确存活词数 $`L`$。
3. **全新申请 `final_heap` 整块搬迁（避原地 `realloc` 碎片）**：按 `final_size = L + S_RESERVED + stack_size`（可低于 `min_heap_size`）向 `eheap_alloc` 新申请 `final_heap`，拷贝活堆与原栈，释放旧年轻代与 `collection_heap` 并用 `offset_heap()`/`offset_rootset()` 重定位指针。此举源自 ERTS 5.6.1（`OTP-7187`）教训：原地 `realloc` 缩块会把 Carrier 撕满空洞，新申请小块则让旧大块整体归还 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)。
4. **防后置 GC 破坏与首包回弹**：`erts_gc_after_bif_call_lhf()` 遇 `F_HIBERNATE_SCHED` 跳过常规 GC；字面量 GC 扫过后也会补调 `garbage_collect_hibernate()` 维持紧凑态。新消息唤醒后（`erl_proc_sig_queue.c:7152`），因剩余空间为 0，首次分配即经常规 GC 回弹至 `>= min_heap_size` 并清 `F_HIBERNATED`。

![保留栈休眠瘦身时序：临时汇集堆与精切重分配避碎片](assets/04-process-pcb-heap-stack-mailbox/fig-05.svg)

### 3.2 OTP 28 `erlang:hibernate/0` vs `hibernate/3`：原生 `i_hibernate` 指令与异常链取舍

传统 `hibernate_3()`（`bif.c:1366–1428`）直接将 `stop` 复位至 `hend - CP_SIZE` 并清零 `return_trace_frames` 与 `catches`，强迫调用方提供导出的 `M:F/A` 入口 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)；`proc_lib` 进程裸调它会丢掉外层异常捕获器，因而只能走 `proc_lib:hibernate/3` [[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)。

OTP 28.0（PR `#9406` / `OTP-19503`）新增 `erlang:hibernate/0`，在 `ops.tab` 中编译为虚拟指令 `i_hibernate`（`erlang.erl:3523` 留存根） [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erlang.erl)[[22]](https://github.com/erlang/otp/pull/9406)。BeamAsm `emit_i_hibernate()`（`jit/x86/instr_trace.cpp:254–279`）直调 `erts_hibernate(c_p, x_regs, 0)`，原样保留栈帧与 `catch` 链，清 `F_HIBERNATE_SCHED`、置 `x(0) = ok` 后经 `dispatch_return` 切出，唤醒即返回原处。OTP 28+ `gen_server.erl:2337–2346` 已直接改用它 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl)：

```erlang
%% lib/stdlib/src/gen_server.erl:2337-2346 (OTP 29.2)
loop_hibernate(ServerData, State, Timer, Debug) ->
    erlang:hibernate(),
    loop_wakeup(ServerData, State, Timer, Debug).
```

因调用栈保留在 `final_heap` 中，应在顶层浅栈循环触发 `hibernate/0`；另跨版本统计休眠率宜综合 `status == waiting`、`heap_size` 与 `current_function`（OTP 28 曾修 `#9509` 的 `current_function` 展示差异）。

### 3.3 百万并发长连接内存对比：WhatsApp、Discord、EMQX 实测与四模式复算

三家系统的公开实测印证了低底座与休眠瘦身的协同价值：WhatsApp（2012）在 24 核 96–100 GB RAM 的 FreeBSD 节点上以 Erlang 承载 200 万并发 TCP 连接（峰值 280 万、571,000 packets/s） [[29]](https://www.erlang-factory.com/conference/SFBay2012/speakers/RickReed)；Discord（2017）单节点常驻 500,000 个在线 `GenServer` 会话进程支撑近 500 万并发用户，并用常量模块 `FastGlobal` 消除共享数据向私有堆复制 [[30]](https://discord.com/blog/how-discord-scaled-elixir-to-5-000-000-concurrent-users)；EMQX（2026）在 v6（PR `#19092`）将 `mqtt.hibernate_after` 默认设为 5 秒，并在 `#19850` 线上 166,666 条 TLS 连接（抽样 20,000 连接统计休眠率）中测得单连接存活状态 4.8 KiB、活跃占 23.5 KiB、休眠压回 6.1 KiB [[27]](https://github.com/emqx/emqx/pull/19850)。

对 1,000,000 个 `gen_server` 连接建模：存活状态 $`L = 600`$ 词（4,800 B），固定底座 `94 + 11 = 105` 词（840 B），红区 `S_RESERVED = 4` 词，`hibernate/0` 留 16 词栈，`hibernate/3` 留 1 词哨兵：

$$
M_{\text{total}} = N \cdot 8 \cdot \left(W_{\text{PCB}} + W_{\text{dict}} + W_{\text{heap+stack}}\right)
$$

| 进程驻留模式 | 堆 + 栈词数 | 单进程总词数（字节 / KiB） | 100 万连接总内存 | 相对 `hibernate/0` |
|---|---|---|---|---|
| 活跃（年轻代 2,586 + 老年代 4,185 词） | 6,771 词 | 6,876 词（55,008 B / 53.72 KiB） | 51.23 GiB | 9.48x |
| 活跃（仅年轻代 `heap_sizes[10]`） | 2,586 词 | 2,691 词（21,528 B / 21.02 KiB） | 20.05 GiB | 3.71x |
| `erlang:hibernate/0`（保留 16 词栈） | 620 词 | 725 词（5,800 B / 5.66 KiB） | 5.40 GiB | 1.00x（基线） |
| `erlang:hibernate/3`（弃栈留 1 词哨兵） | 605 词 | 710 词（5,680 B / 5.55 KiB） | 5.29 GiB | 0.98x（省 114.44 MiB） |

![百万并发连接内存对照：未休眠与两类休眠原语取舍](assets/04-process-pcb-heap-stack-mailbox/fig-06.svg)

`hibernate/0` 较活跃年轻代省 73.1%、较双代省 89.5%，仅比 `hibernate/3` 多 114.44 MiB（120 B/连接，+2.11%）即保住完整调用栈与异常链。

---

## 第 4 章 · 无锁进程表 `ErtsPTab`、`processes/0` 倒置读写锁与 OTP 28 `processes_iterator/0`

### 4.1 从 32,768 到 1,048,576：默认 `+P` 跃迁、缓存行交错与 Thread Progress

全局进程表 `erts_proc`（`ErtsPTab`，`erl_ptab.h:144–169`）将 PID 映射到 PCB [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.h)。默认 `+P` 历经 R16A 前 32,768、R16A–OTP 26 的 262,144，至 OTP 27.0（PR `#7388` / `OTP-18699`）升至 `1,048,576`（$`2^{20}`$），合法范围 `1,024` 至 `134,217,727`（$`2^{27}-1`$，向上取 2 的幂） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)[[16]](https://www.erlang.org/doc/system/system_limits.html)[[20]](https://github.com/erlang/otp/pull/7388)。

`erts_ptab_init_table()`（`erl_ptab.c:359–464`）从 `ll_alloc` 申请等长 `tab` 与 `free_id_data` 两张原子数组（16 B/槽）：262,144 槽占 4.00 MiB，默认 1,048,576 槽占 16.00 MiB（+12.00 MiB），$`2^{27}`$ 槽占 2.00 GiB [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.c)。R16B 无锁重构（`PTables.md`）确立三项硬件级优化 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/PTables.md)：① 查找仅做原子读 + acquire 屏障，进程退出经 Thread Progress 确认所有线程离开安全点再释放 PCB，8 核 Intel i7 测得 `is_process_alive/1` 提速 20,000%–23,000%、并发 `spawn`/退出提速 150%–200%；② `erts_ptab_data2pix()`（`erl_ptab.h:301–309`）用位重排把相邻序号打散到不同 64 B 缓存行（序号 0/1/2 落入索引 0/8/16）消除多核伪共享，且内部 PID 直接存 `pix` 零查表开销 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.h)；③ `list`/`vola`/`r` 三段分置独立缓存行，表使用率超 85% 时空槽探测退化，生产 `+P` 宜留 30% 以上余量。

### 4.2 `processes/0` 倒置读写锁快照 vs `processes_iterator/0` 零锁分批迭代

`erlang:processes/0`（`erts_ptab_list()`，`erl_ptab.c:746–1085`）为保一致性快照采用「倒置读写锁」：高频 `spawn`/退出持读锁（`rlock`，每线程独立缓存行），`processes/0` 却按 `1,000` 槽位分块反复申请排他写锁（`rwlock`），四阶段扫完并在调用者堆上一次性构造全量 PID 链表（2 词/PID）加临时收集数组（1 词/PID） [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.c)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/PTables.md)。

OTP 28.0（PR `#9129` / `OTP-19369`）引入 `erlang:processes_iterator/0` 与 `erlang:processes_next/1`（`erts_ptab_processes_next()`，`erl_ptab.c:1473–1540`），移除写锁与巨型列表 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.c)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erlang.erl)[[21]](https://github.com/erlang/otp/pull/9129)：

```c
/* erts/emulator/beam/erl_ptab.c:1470-1539 (OTP 29.2 精简) */
#define ERTS_PTAB_REDS_MULTIPLIER 25
Eterm erts_ptab_processes_next(Process *c_p, ErtsPTab *ptab, Uint first) {
    int max_pids = MAX(ERTS_BIF_REDS_LEFT(c_p), 1); /* 满片上限 4,000 PID */
    Sint limit = MIN(ptab->r.o.max, first + max_pids * ERTS_PTAB_REDS_MULTIPLIER);
    if (first == 0)          ETHR_MEMBAR(ETHR_LoadLoad | ETHR_StoreLoad);
    else if (first == limit) { ETHR_MEMBAR(ETHR_LoadLoad | ETHR_LoadStore); return am_none; }
    hp = HAlloc(c_p, 3 + max_pids * 2); /* 零锁扫描，余词 HRelease 归还 */
    for (i = first; i < limit && num_pids < max_pids; i++) {
        ErtsPTabElementCommon *el = ptab_pix2el(ptab, i);
        if (el) { hp[0] = el->id; hp[1] = make_list(hp + 2); hp += 2; num_pids++; }
    }
    /* 封尾打包 {i, List}、HRelease、BUMP_REDS((i-first)/25 + 1) */
}
```

OTP 29.2 内部 `erts_code_purger`、`erts_literal_area_collector` 与 `init` 均已切换至该迭代器。默认 1,048,576 槽位表上双路径复算对比如下：

| 活进程数 $`N`$ | `processes/0` 链表 | 含临时数组峰值 | 排他写锁 | `processes_next/1` 单批上限 | 链表缩减 |
|---|---|---|---|---|---|
| 10,000 | 0.15 MiB | 0.23 MiB | 1,049 次 | 62.52 KiB（0 锁） | 2.5x |
| 100,000 | 1.53 MiB | 2.29 MiB | 1,049 次 | 62.52 KiB（0 锁） | 25.0x |
| 500,000 | 7.63 MiB | 11.44 MiB | 1,049 次 | 62.52 KiB（0 锁） | 125.0x |
| 1,000,000 | 15.26 MiB | 22.89 MiB | 1,049 次 | 62.52 KiB（0 锁） | 249.9x |

![进程表遍历双路径时序：倒置读写锁快照对无锁分批迭代](assets/04-process-pcb-heap-stack-mailbox/fig-07.svg)

起止两道内存屏障保证「遍历前已存在且持续存活至 `none` 的进程必被返回」，中途生灭的进程可出现可遗漏 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erlang.erl)，对监控与排障足以替代 `processes/0`。

### 4.3 进程内存治理与遍历选型边界

短命或高频进程跳过休眠、按需局部设 `min_heap_size`；十万至百万空闲长连接在 OTP 28+ 选 `erlang:hibernate/0` 配 5 秒左右 `hibernate_after`（旧版用 `proc_lib:hibernate/3`）并合并保活定时器。避开两类误区：勿以压低 `fullsweep_after` 替代休眠（EMQX `#19850` 设 `ERL_FULLSWEEP_AFTER=20` 反而录得 51 MiB/h 增长，高于对照组 33 MiB/h，因常规 Fullsweep 仍受 25% 滞回带限制） [[27]](https://github.com/emqx/emqx/pull/19850)；生产巡检用 `processes_iterator/0` 并关闭 `memsup` 全表遍历。

![进程内存治理选型树：先判活跃度再定休眠与遍历](assets/04-process-pcb-heap-stack-mailbox/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：脏休眠唤醒丢失、TLS 遗漏休眠与定时撞期叠加全表巡检

### 5.1 【公开事故】Apache CouchDB / Erlang/OTP 大堆进程 Dirty GC Hibernate 唤醒丢失致 `gen_server` 永久卡死（`erlang/otp#10651` / PR `#10696`，2026）

- **现象与一手证据**：2026 年 2 月，Apache CouchDB 维护者 Nick Vatamaniuc（`@nickva`）在生产集群（OTP 27.3.4.6，Intel / Debian Bullseye）报告：`couch_work_queue`（`gen_server`）在邮箱已有 `$gen_call` 请求时永久卡在休眠等待态，直至人工发来新调用或 `sys:get_state/1` 才苏醒 [[23]](https://github.com/erlang/otp/issues/10651)。现场 `process_info/1` 快照还原了完整机制：

```text
[{current_function, {erlang, hibernate, 3}},
 {status, waiting},
 {message_queue_len, 1},          % 邮箱已含 {'$gen_call', ..., {dequeue, all}}
 {total_heap_size, 196662},       % >= 131,072 词 (ERTS_POTENTIALLY_LONG_GC_HSIZE)
 {heap_size, 75113},              % 年轻代 heap_sizes[17]，老年代约 121,536 词
 {stack_size, 1},                 % hibernate/3 清栈后仅留 1 词哨兵
 {garbage_collection, [{min_bin_vheap_size, 46422}, {min_heap_size, 233},
                       {fullsweep_after, 65535}, {minor_gcs, 215}]}]
```

- **根因与修复**：`total_heap_size = 196,662` 词越过 `ERTS_POTENTIALLY_LONG_GC_HSIZE = 131,072` 词阈值，转交 Dirty CPU 调度器执行 `F_DIRTY_GC_HIBERNATE`。Rickard Green 在 PR `#10696`（`OTP-19983`）确认：自 OTP 27.0 起，脏休眠过渡期间并发到达「非消息信号 + 普通消息信号」时存在竞态，导致唤醒丢失 [[24]](https://github.com/erlang/otp/pull/10696)。修复于 2026 年 2 月合入 OTP 27.3.4.8（`erts-15.2.7.6`）、28.3.2（`erts-16.2.1`）与 29.2；受影响集群可用巡检探测 `status == waiting` 且 `message_queue_len >= 1` 并安排升级。

### 5.2 【公开事故】RabbitMQ / Erlang/OTP `ssl` 的 `hibernate_after` 遗漏 `tls_sender` 进程致集群卡死在内存高水位告警（`erlang/otp#6373` / RabbitMQ `#5346`，2022）

- **现象与一手证据**：2022 年 7 月，RabbitMQ 用户在 Discussion `#5346` 报告：AMQPS（TLS）集群经大消息突发触发内存高水位告警并阻断发布者，队列排空后内存仍不回落，直至手工全节点 GC 或断连才恢复 [[26]](https://github.com/rabbitmq/rabbitmq-server/discussions/5346)。
- **根因与修复**：`ssl_options` 配了 `{hibernate_after, Timeout}`，但 OTP `ssl` 仅将其传给接收进程 `ssl_gen_statem` 而漏传给发送进程 `tls_sender`（`erlang/otp#6373`） [[25]](https://github.com/erlang/otp/issues/6373)，致闲置 `tls_sender` 长期攥住 Refc Binary。OTP 经 PR `#6480`（`OTP-18314`，OTP 25.2 / `ssl-10.8.6`）补齐。

### 5.3 【公开事故】EMQX 百万级连接定时竞态破坏休眠触发内存告警与 `memsup` 全表遍历拖垮监控接口（`emqx/emqx#19850` / `#16746`，2026）

- **现象与一手证据**：2026 年 11 月，EMQX 在 3 节点 5.10.5 集群（166,666 条 TLS 连接/节点，约 36 msg/conn/h）排查 `high_system_memory_usage` 告警（`emqx/emqx#19850`） [[27]](https://github.com/emqx/emqx/pull/19850)：`memory(processes)` 达 7,903 MiB、OS RSS 达 10,005 MiB（未改对照组以 32 MiB/h 涨至 12,238 MiB），抽样 20,000 连接仅 14%–17% 休眠，均值 32,142 B（活态 `emqx_connection` 23.5 KiB，存活状态仅 4.8 KiB）。同年 2 月的 `emqx#16746` 则显示 `/api/v5/prometheus/stats` 调 `memsup:get_system_memory_data()` 在 `memsup_system_only = false` 下扫全进程表拖垮接口 [[17]](https://www.erlang.org/doc/apps/os_mon/memsup.html)[[28]](https://github.com/emqx/emqx/pull/16746)（OTP 文档此前的错误推荐值至 2025 年 11 月 `otp#10330` 才纠正）。
- **根因与实测修复**：`emit_stats` 与 `mqtt.idle_timeout` 撞期重置休眠倒计时，且休眠未取消 30 s `keepalive_check_interval` 采样定时器（相对 300 s 保活周期每轮强醒 15 次）。PR `#19850` 将休眠超时设为 `idle_timeout / 2`（3–15 s）并合并保活采样为单次截止期定时器，热加载至 166,666 条在线 TLS 连接（0 断连）后：休眠率由 14% 升至 69%，均值由 32,142 B 降至 10,798 B，`memory(processes)` 由 7,903 MiB 降至 4,363 MiB，OS RSS 由 10,005 MiB 降至 6,335 MiB，1 分钟内清警 [[27]](https://github.com/emqx/emqx/pull/19850)；PR `#16746` 默认设 `-os_mon memsup_system_only true` 摘除全表扫描 [[28]](https://github.com/emqx/emqx/pull/16746)。

### 5.4 【示意】50 万长连接网关遭遇定时器撞期与 `processes/0` 周期巡检的 OOM 算例

以下为按机制构造的示意场景，数字为算例（不含真实企业，由复算脚本按 OTP 29.2 常数生成）。16 GiB 节点（默认 `+P 1048576`）承载 500,000 个 `gen_server` 连接（存活 500 词、底座 105 词）：休眠态（`hibernate/0`，16 词栈 + 4 词红区）625 词 = 5,000 B；活跃年轻代（2,586 词）2,691 词 = 21,528 B；活跃双代（2,586 + 4,185 词）6,876 词 = 55,008 B。

| 运行阶段 | 进程状态分布（合计 500,000 连接） | 进程总内存 | 占 16 GiB 比 | 相对基线 |
|---|---|---|---|---|
| 健康基线 | 90% 休眠 / 10% 活跃年轻代 | 3.10 GiB | 19.4% | 1.00x |
| 定时撞期阶段 A | 15% 休眠 / 85% 活跃年轻代 | 8.87 GiB | 55.4% | 2.86x |
| 定时撞期阶段 B | 15% 休眠 / 25% 年轻代 / 60% 双代 | 18.22 GiB | 113.9%（OOM） | 5.88x |

10 s 统计定时器与 `hibernate_after = 10 s` 撞期令休眠率由 90% 跌至 15%，先跳至 8.87 GiB，晋升老年代后升至 18.22 GiB 击穿 16 GiB 触发 OOM Killer。若每分钟再调 `processes/0` 巡检 500,000 进程，单次施加 1,049 次写锁并构造 7.63 MiB 链表（叠加临时数组与 Cheney GC 双空间峰值 19.07 MiB）；切换 `processes_iterator/0` + `processes_next/1` 后写锁归零、单批上限锁定 62.52 KiB。

![大堆脏休眠唤醒竞态与定时器撞期失灵状态机](assets/04-process-pcb-heap-stack-mailbox/fig-09.svg)

---

## 第 6 章 · Runbook：线上进程内存、休眠健康与进程表巡检清单

- [ ] **核验 `+P` 进程表上限与使用率**：查询 `erlang:system_info(process_limit)` 与 `process_count`（OTP 27–29.2 默认 1,048,576，静态表占 16.00 MiB）；使用率超 70% 预警、超 85% 扩容或调高 `+P`，避免满表抛出 `Too many processes`（`system_limit`）及高满载下无锁插槽碰撞退化。
- [ ] **用 `processes_iterator/0` 替换全节点 `processes/0`**：审计业务、探针与运维脚本中的 `erlang:processes()`；活进程数超 50,000 的节点全部迁移至 `erlang:processes_iterator/0` + `processes_next/1`，将单批巡检堆占用压在 62.52 KiB 内并消除 1,049 次表级写锁。
- [ ] **关闭 `os_mon` `memsup` 全进程遍历**：检查 `application:get_env(os_mon, memsup_system_only)`；高并发节点显式配置 `-os_mon memsup_system_only true`，防止周期全表扫描拖慢 Prometheus 或节点监控接口（对照 EMQX `#16746`）。
- [ ] **抽样核查长连接真实休眠比例**：用 `processes_iterator/0` 抽样 1,000–10,000 个连接进程，交叉核对 `status == waiting`、`current_function` 与 `heap_size` 分布；空闲占比超 70% 的业务若实测休眠率低于 50%（如 EMQX 修复前 14%），排查内部定时器是否与 `hibernate_after` 撞期。
- [ ] **对齐 `hibernate_after` 与保活/统计定时器**：审查连接主循环全部 `send_after`/`timer` 周期；令 `hibernate_after`（默认 5 秒起步）短于空闲超时，并在休眠前把高频保活采样合并为单次截止期定时器，防止每 30 秒唤醒扩堆。
- [ ] **排查多进程连接模型的伴生进程遗漏**：对单连接伴生进程族（如 `ssl_gen_statem` 与 `tls_sender`）分别采样 `process_info(Pid, [heap_size, total_heap_size, binary])`；若接收侧已休眠而发送侧持续高堆或挂着 Refc Binary，确认已含 `#6480` 修复并补齐伴生进程休眠参数。
- [ ] **识别受影响版本的脏休眠唤醒丢失风险**：检查 `erlang:system_info(otp_release)` 与 `erts` 版本；运行在 OTP 27.0–27.3.4.7 或 28.0–28.3.1 的集群，用迭代器巡检 `status == waiting`、`message_queue_len >= 1` 且 `total_heap_size >= 131072` 的休眠滞留进程（`#10651` 特征），并安排升级至含 PR `#10696` 的版本（27.3.4.8 / 28.3.2 / 29.2）。
- [ ] **区分「真内存泄漏」与「25% 缩容滞回」**：用 `recon:proc_count(total_heap_size, 20)` 锁定 Top 20 大堆进程，对比单个目标手工执行 `erlang:garbage_collect(Pid)` 前后差值；若降幅超 60% 属滞回黏滞或老年代未清，评估启用 `hibernate/0`；若不回落再查 `dictionary`、`messages` 与存活状态。
- [ ] **审计 Process Dictionary 膨胀**：对大堆长寿进程执行 `length(element(2, process_info(Pid, dictionary)))`；除 `$ancestors` 与 `$initial_call` 外，单进程字典键数控制在 100 以内且不存大体积缓存，超标即迁往 ETS 或显式状态并在清理时调 `erase/1` 触发 `shrink()`。
- [ ] **为边界解析进程加装 `max_heap_size` 熔断**：对处理不可信大报文的进程配置 `process_flag(max_heap_size, #{size => Limit, kill => true, error_logger => true, include_shared_binaries => true})`（按正常峰值 3–5 倍设词数上限），堵住 Refc Binary 绕过熔断的缺口。
- [ ] **按进程画像分治 `+hms` 与 `fullsweep_after`**：全局 `+hms` 保持默认 233 词守住百万连接底噪；仅对已验证高频小堆 GC 的短命工作进程经 `spawn_opt/4` 局部提高 `min_heap_size`（如 2,586 词）；避免调低全局 `fullsweep_after` 替代休眠，以免重演 EMQX 实测的 51 MiB/h 反向膨胀。
- [ ] **跟踪 `eheap_alloc` 载体利用率与碎片**：在灰度调整 `hibernate_after` 前后，用 `recon_alloc:fragmentation(current)` 对比 `eheap_alloc` 的 `mbcs` 利用率与 `sbcs` 计数；利用率低于 65% 且 RSS 与 `erlang:memory(total)` 剪刀差扩大时，结合分配器策略调整 Carrier 迁移参数并保留原配置 1 分钟内回滚。

---

## 延伸阅读

- 本书相邻篇：[ERL-02 Binary 四种表示与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)、[ERL-03 Tuple、List、Map 与 Native Records](./03-tuples-lists-maps-records.md)、[ERL-05 异步信号队列、选择性接收优化与 EEP 76 优先消息](./05-signals-mailbox-priority-receive.md)、[ERL-09 软实时调度器与 4000 Reductions 抢占](./09-scheduler-reductions-preemption.md)、[ERL-12 每进程分代复制 GC 与 MSO 堆外清单](./12-per-process-gc-generational-mso.md)、[ERL-13 erts_alloc 分配器家族与内存碎片治理](./13-erts-alloc-carriers-fragmentation.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Goroutine 2 KiB 可扩容连续栈与共享堆 GC）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（无栈 `async` 状态机与零堆分配协程）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（PyThreadState 与 mimalloc 分段分配）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言运行时内存碎片与 OOM 治理）。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_process.h` — `struct process` & `ERTS_DEFAULT_MAX_PROCESSES` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_process.c` — `alloc_process`, `erl_create_process` & Dirty Hibernate (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_vm.h` — `H_DEFAULT_SIZE`, `VH_DEFAULT_SIZE`, `S_REDZONE` & `HAlloc` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_gc.c` — `heap_sizes[]`, `garbage_collect_hibernate` & `adjust_after_fullsweep` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)

[5] Erlang/OTP Team. `erts/emulator/beam/erl_process_dict.c` — `ProcDict` Linear Hashing & In-Place Update (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dict.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dict.c)

[6] Erlang/OTP Team. `erts/emulator/beam/erl_ptab.h` — `ErtsPTab`, `ERTS_PTAB_MAX_SIZE` & `erts_ptab_data2pix` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.h)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_ptab.c` — `erts_ptab_init_table`, `erts_ptab_list` & `erts_ptab_processes_next` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ptab.c)

[8] Erlang/OTP Team. `erts/emulator/beam/bif.c` — `hibernate_3`, `processes_0` & `erts_internal_processes_next_1` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)

[9] Erlang/OTP Team. `erts/emulator/beam/beam_common.c` — `erts_hibernate` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_common.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_common.c)

[10] Erlang/OTP Team. `erts/emulator/beam/erl_process_dump.c` — `erts_process_memory` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dump.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process_dump.c)

[11] Rickard Green / Erlang/OTP Team. Process and Port Tables (`PTables.md`) (OTP 29.2, 2013–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/PTables.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/PTables.md)

[12] Erlang/OTP Team. `erts/preloaded/src/erlang.erl` — `hibernate/0,3` & `processes_iterator/0` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erlang.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erlang.erl)

[13] Erlang/OTP Team. `lib/stdlib/src/gen_server.erl` — `loop_hibernate/4` Calling `erlang:hibernate/0` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl)

[14] Erlang/OTP Team. `lib/stdlib/src/proc_lib.erl` — `init_p` Dictionary Keys & `proc_lib:hibernate/3` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)

[15] Erlang/OTP Team. Efficiency Guide — Processes (OTP 29.2, 2026) [https://www.erlang.org/doc/system/eff_guide_processes.html](https://www.erlang.org/doc/system/eff_guide_processes.html)

[16] Erlang/OTP Team. System Limits — Processes (OTP 29.2, 2026) [https://www.erlang.org/doc/system/system_limits.html](https://www.erlang.org/doc/system/system_limits.html)

[17] Erlang/OTP Team. `memsup` (`os_mon`) Reference — `memsup_system_only` (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/os_mon/memsup.html](https://www.erlang.org/doc/apps/os_mon/memsup.html)

[18] Erik Stenman. The BEAM Book — Processes and Memory Model (2017–2025) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

[19] Fred Hebert. Stuff Goes Bad: Erlang in Anger (2014–2024) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[20] Erlang/OTP PR #7388. `ft: increase default process limit` (OTP 27.0, 2023–2024) [https://github.com/erlang/otp/pull/7388](https://github.com/erlang/otp/pull/7388)

[21] Erlang/OTP PR #9129. `erts: Add BIFs processes_iterator/0 and processes_next/1` (OTP 28.0, 2024–2025) [https://github.com/erlang/otp/pull/9129](https://github.com/erlang/otp/pull/9129)

[22] John Högberg / Erlang/OTP PR #9406. `erts: Introduce hibernate/0 and simplify hibernate/3` (OTP 28.0, 2025) [https://github.com/erlang/otp/pull/9406](https://github.com/erlang/otp/pull/9406)

[23] Nick Vatamaniuc (Apache CouchDB) / Erlang/OTP Issue #10651. Message doesn't wake `gen_server` from hibernation (2026) [https://github.com/erlang/otp/issues/10651](https://github.com/erlang/otp/issues/10651)

[24] Rickard Green / Erlang/OTP PR #10696. Fix missed wakeup of hibernating process (`OTP-19983`, 2026) [https://github.com/erlang/otp/pull/10696](https://github.com/erlang/otp/pull/10696)

[25] Erlang/OTP Issue #6373. SSL option `hibernate_after` does not affect `tls_sender` processes (`OTP-18314`, 2022) [https://github.com/erlang/otp/issues/6373](https://github.com/erlang/otp/issues/6373)

[26] RabbitMQ Server Discussion #5346. Idle `tls_sender` processes holding binary memory after AMQPS burst (2022) [https://github.com/rabbitmq/rabbitmq-server/discussions/5346](https://github.com/rabbitmq/rabbitmq-server/discussions/5346)

[27] EMQX PR #19850. `perf: hibernate idle MQTT connections` (2026) [https://github.com/emqx/emqx/pull/19850](https://github.com/emqx/emqx/pull/19850)

[28] EMQX PR #16746. `perf: reduce memsup process scan overhead` (2026) [https://github.com/emqx/emqx/pull/16746](https://github.com/emqx/emqx/pull/16746)

[29] Rick Reed (WhatsApp). Scaling to Millions of Simultaneous Connections (Erlang Factory, 2012) [https://www.erlang-factory.com/conference/SFBay2012/speakers/RickReed](https://www.erlang-factory.com/conference/SFBay2012/speakers/RickReed)

[30] Stanislav Vishnevskiy (Discord). How Discord Scaled Elixir to 5,000,000 Concurrent Users (2017) [https://discord.com/blog/how-discord-scaled-elixir-to-5-000-000-concurrent-users](https://discord.com/blog/how-discord-scaled-elixir-to-5-000-000-concurrent-users)

---

上一篇：[ERL-03｜值、进程与邮箱｜Tuple、List、Map（Flatmap/HAMT）与 OTP 29 Native Records](./03-tuples-lists-maps-records.md) · [目录](./README.md) · 下一篇：[ERL-05｜值、进程与邮箱｜异步信号队列、选择性接收优化与 EEP 76 优先消息](./05-signals-mailbox-priority-receive.md)
