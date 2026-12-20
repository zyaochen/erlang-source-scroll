# ERL-13｜并发存储与内存回收｜erts_alloc 分配器家族、Carrier 迁移策略与内存碎片治理

> **一句话**：ERTS 用 10 类按生命周期分仓的 `alloc_util` 专用分配器替代通用 `malloc`，借助 64 位 16 KiB 超对齐单字块头、每调度器无锁实例、双缓存行延迟释放队列与无锁载体迁移池，在百万进程高并发分配下兼顾零锁扩展与外部碎片收敛。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的 `erts_alloc` 家族源码、`Block_t` 位域、`sbct`/`mbcgs` 分流、六类策略（`af`/`gf`/`bf`/`aobf`/`aoff*`/`ageff*`）、跨核延迟释放（DDQ）、无锁载体迁移、Super Carrier（`+MMscs`）及 `madvise` 空页回收拆解到源码行级，定位「OS RSS 远超 `erlang:memory(total)` 却无真泄漏」「孤立缩 `lmbcs` 反致 OOM」「载体迁移反致 RSS 走高」三类线上问题。
>
> 使用方式：顺读掌握从 8 字节块头到跨核载体迁移的完整链路，或直奔末节 Runbook 配合 `recon_alloc`、`instrument` 排障。源码核对于 Erlang/OTP 29.2（ERTS 17.x），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（按寿命分仓 + 每调度器无锁实例）**：OTP 29.2 在 `erl_alloc.types` 声明 12 个分配器标识符，线上默认启用 10 类 `alloc_util` 专用分配器。除纯线程私有的 `temp_alloc` 与全局独占的 `literal_alloc` 外，其余 8 类均以线程偏好模式为 $`N`$ 个调度器各建 1 个无锁实例加 1 个加锁 0 号兜底实例；跨核释放投入无锁 DDQ 邮箱，在 8 调度器 `ehb` 基准中提速 25%–45%。
- **结论 2（64 位 16 KiB 超对齐压薄块头，`sbct` 与 `lmbcs` 需联动）**：64 位架构 `ERTS_MMAP_SUPERALIGNED_BITS = 14`（16 KiB），已分配 MBC 块头 `bhdr` 单字打包 23 位超对齐偏移与 37 位尺寸，省去 `Carrier_t *` 指针（每百万活块省 7.63 MiB），最大覆盖 128 GiB 载体。默认 `sbct = 512 KiB`、4+ 核默认 `lmbcs = 5 MiB`；若孤立压低 `+MElmbcs 512` 却不降 `sbct`，260 KiB 块每载体仅装 1 块，利用率跌至 50.8%。
- **结论 3（`aoffcbf` 为默认主力，`ageffcbf` 抑波峰 RSS，迁移并非总省内存）**：仅双层红黑树家族（`aoff*`/`ageff*`）支持 $`O(\log C)`$ 载体迁移；OTP 29.2 默认把启用 `acul` 的 8 类分配器切入 `aoffcbf`（`eheap` 45%、`ll` 85%、其余 60%）。RabbitMQ 3.7.6+ 采用 `+MBas ageffcbf +MHas ageffcbf +MBlmbcs 512 +MHlmbcs 512 +MMmcs 30` 压低峰值内存；EMQX 6.3 在 OTP 28 均衡 TLS 负载下测得 `eheap` 迁移反增约 59 KiB/连 RSS，加 `+MHacul 0` 后由 262 KB 降至 183 KB。
- **结论 4（独立载体池回滚与 `+Mumadtn` 页回收纠偏）**：OTP 22 合并全局载体池引发长短寿块混放碎片，OTP 22.3.4.11/23.1.1（`OTP-16856`）补 `+M<S>cp`，OTP 24（`OTP-16898`）恢复按类独立建池。OTP 22 引入 `+M<S>acful` 用 `MADV_FREE` 懒标记空闲页；OTP 28.1（PR `#10113` / `OTP-19739`）加 `+Mumadtn true` 改走 `MADV_DONTNEED`，使 Linux 容器 RSS 即时回落。
- **结论 5（`erlang:memory(total)` 漏算碎片，排障需三源交叉）**：`erlang:memory/0` 仅计活块字节而不计载体空洞，RabbitMQ `#1223` 曾因此漏报高水位遭内核 OOM Kill。线上需联动比对 OS RSS、`recon_alloc:memory(allocated)`、`fragmentation(current)` 与 OTP 21+ 无侵入 `instrument:carriers/0` 空闲块直方图。

从四维视角看：结构上剖解 10 类分配器、64 位 `Block_t.bhdr` 位域、双层红黑树与 Super Carrier `sa`/`sua`；时序上追踪跨核 DDQ、Thread Progress 与载体迁移状态机；成本上量化 16 KiB 超对齐、`sbct`/`lmbcs` 错配利用率、防抖滞回与波峰泊松清空概率；演进上梳理 R9C 至 OTP 29.2 五代分配器变迁。

![erts_alloc 演进：从全局锁到无锁载体迁移](assets/13-erts-alloc-carriers-fragmentation/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何不用 `malloc`？10 类分配器怎么分仓与分片？ | `erl_alloc.types`、每核实例、`fix_alloc`、`adjust_tpref` | `erlang:system_info(allocator)` |
| 第 2 章 | 8 字节头怎么反算载体？策略与 `sbct` 为何互咬？ | 16 KiB 超对齐、MBCS/SBCS、`mbcgs=10`、六类策略 | `recon_alloc:average_block_sizes/1` |
| 第 3 章 | 跨核释放如何零锁？空壳载体如何迁移并还页？ | 两缓存行 DDQ、无锁环池、`pooled_tree`、`acul`/`acful`/`+Mumadtn` | `erlang:system_info({allocator, A})` |
| 第 4 章 | 何时开 Super Carrier？如何辨别碎片与真泄漏？ | `mseg_alloc` 段缓存、`+MMscs`、`recon_alloc` + `instrument` | `instrument:carriers/0`、`recon_alloc` |
| 第 5 章 | RabbitMQ、`#9521` 与 EMQX 碎片故障如何发生？ | 水位盲区、`lmbcs`/`sbct` 错配、`eheap` 迁移放大 + 8 核算例 | `recon_alloc:fragmentation/1` |
| 第 6 章 | 上线前与故障中按什么阈值逐项排雷？ | 12 项核查清单与灰度回滚基线 | `recon_alloc` / `instrument` / `vm.args` |

---

## 第 1 章 · `erts_alloc` 分配器家族与线程分片架构：为什么不用单一 `malloc`

### 1.1 通用堆分配器在 BEAM 下的三道硬伤

C 标准库 `malloc`（如 `glibc ptmalloc`）直接服务百万轻量进程与高频跨核消息传递时，会撞上三道硬伤 [[23]](https://github.com/happi/theBeamBook)：

- **生命周期混杂放大外部碎片**：ERTS 同时承载微秒级临时栈缓冲（`temp_alloc`）、毫秒级进程年轻代堆（`eheap_alloc`）、秒至分钟级 Refc Binary（`binary_alloc`）与常驻节点的 Atom/代码元数据（`ll_alloc`）。混放同一堆区时，几百字节长寿元数据落入大段短寿页中间即可永久钉死整段连续空间，阻止 `munmap` 退回内核。
- **多核锁争用与缓存行抖动**：R11B SMP 初期每类分配器仅一把全局锁，8 核以上扩展停滞；即便采用多 Arena，「核 A 分配、核 B 释放」的消息与 Binary 流转仍反复碰撞跨核锁。
- **语义归因盲区**：通用 `malloc` 只见字节长度、不知块归属进程堆、ETS 还是驱动，线上 RSS 膨胀后难以定位子系统 [[22]](https://www.erlang-in-anger.com/)。

ERTS 因此构建三层内存栈：上层按寿命与语义切分专用分配器，中层由 `alloc_util`（`erl_alloc_util.c`）统一管理载体、适配树与跨核流转，底层经 `mseg_alloc`（`mmap` 段缓存）或 `sys_alloc`（系统 `malloc`）批发大块内存 [[18]](https://www.erlang.org/doc/apps/erts/erts_alloc.html)。

```text
ERTS 三层内存分配栈（OTP 29.2）
├─ 上层：erts_alloc(ErtsAlcType_t type, Uint size) 按类型静态路由
│  ├─ 8 类可迁移线程偏好分配器：eheap / binary / ets / sl / std / fix / driver / ll
│  ├─ 2 类禁迁移特例：          temp_alloc（线程私有 af）/ literal_alloc（全局 1 GiB aobf）
│  └─ 直通与测试：              sys_alloc（原生 malloc）/ test_alloc（默认关）
├─ 中层：alloc_util 通用载体引擎（erl_alloc_util.c）
│  ├─ 分流：size >= sbct -> SBCS（单块载体）；size < sbct -> MBCS（多块载体）
│  ├─ 策略：af / gf / bf / aobf / aoff* / ageff*
│  └─ 跨核：DDQ 延迟释放邮箱 + Carrier Pool 无锁迁移环
└─ 底层：OS 段缓存与地址映射
   ├─ mseg_alloc（erl_mseg.c）：每调度器 2^k 段缓存，减少 mmap/munmap
   ├─ erts_mmap（erl_mmap.c）：原生 mmap 或 Super Carrier（+MMscs）自管 sa/sua
   └─ sys_alloc：小载体或超限时的回退通道（+Musac）
```

`erl_alloc.h:248–260` 将 `erts_alloc()` 定义为静态内联函数：宏 `ERTS_ALC_T2A(type)` 经位运算直接索引 `erts_allctrs[]` 函数表，并在 `msacc` 开启时切入 `ERTS_MSACC_STATE_ALLOC` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h)。源码明确约束：以类型 `X` 分配的块在重分配和释放时只能传完全相同的 `X`，避免路由到错误分配器破坏元数据。

### 1.2 `erl_alloc.types` 全景：10+ 类专用分配器与出厂真相

`erl_alloc.types` 声明了 12 个分配器与 6 个内存类别（`process_data`、`atom_data`、`code_data`、`ets_data`、`binary_data`、`system_data`） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.types)。结合 `erl_alloc.c:220–603`，OTP 29.2 非 `SMALL_MEMORY` 构建下各分配器的真实出厂默认值如下 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.c)[[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc_util.h)：

| 分配器名 | 前缀 | 典型承载对象（`erl_alloc.types`） | 实例模式 | 生效默认策略 | `mmbcs`（单核基值） | `sbct` | `acul` | `atags` |
|---|---|---|---|---|---|---|---|---|
| `eheap_alloc` | `+MH` | 进程堆、老年代堆、堆碎片、消息体 | 线程偏好（N+1） | `aoffcbf`（原 `gf`） | 512 KiB | 512 KiB | 45% | 关 |
| `binary_alloc` | `+MB` | Refc Binary（> 64 B）、`drv_binary` | 线程偏好（N+1） | `aoffcbf`（原 `bf`） | 128 KiB | 512 KiB | 60% | 开 |
| `ets_alloc` | `+ME` | ETS 表、哈希段、`db_term`、去中心化计数 | 线程偏好（N+1） | `aoffcbf`（原 `bf`） | 128 KiB（0 号无主） | 512 KiB | 60% | 关 |
| `sl_alloc` | `+MS` | 定时器请求、BIF trap 状态、端口任务 | 线程偏好（N+1） | `aoffcbf`（原 `gf`） | 128 KiB | 512 KiB | 60% | 关 |
| `std_alloc` | `+MD` | 进程字典、注册表、分发缓存等常规块 | 线程偏好（N+1） | `aoffcbf`（原 `bf`） | 128 KiB | 512 KiB | 60% | 关 |
| `fix_alloc` | `+MF` | 15 类高频定长结构（`Process`/Link/Monitor/定时器） | 线程偏好（N+1） | `aoffcbf`（原 `aobf`） | 128 KiB | 512 KiB | 60% | 关 |
| `driver_alloc` | `+MR` | Port、驱动命令缓冲、`enif_alloc` | 线程偏好（N+1） | `aoffcbf`（原 `bf`） | 128 KiB | 512 KiB | 60% | 开 |
| `ll_alloc` | `+ML` | Atom 文本、模块条目、进程表、时间轮、RunQ | 线程偏好（N+1） | `aoffcbf`（原 `aobf`） | 2 MiB | 无穷大 | 85% | 关 |
| `temp_alloc` | `+MT` | 返回 Erlang 代码前即释的临时堆与 `estack` | 线程私有（N+1） | `af`（A Fit） | 128 KiB | 512 KiB | 0% | 关 |
| `literal_alloc` | `+MI` | 模块字面量与 `persistent_term` | 单全局加锁 | `aobf` | 1 MiB | 无穷大 | 0% | 关 |
| `sys_alloc` | `+MY` | 底层 OS `malloc`、`info_dsbuf` | 直通 OS | OS 原生 | — | — | — | — |

五处源码细节经常被二手资料误读：

1. **8 类分配器最终统一运行在 `aoffcbf`**：`set_default_*` 虽先给 `eheap` 赋 `gf`、给 `binary`/`ets` 赋 `bf`、给 `ll` 赋 `aobf` 且置 `thr_spec = 0`，但随后的 `adjust_carrier_migration_support()`（`erl_alloc.c:584–599`）凡见 `acul != 0` 即强制将 `thr_spec = -1` 并将不支持迁移的策略统一升级为 `aoffcbf`。仅当命令行显式传 `+M<S>acul 0` 或 `+M<S>as aobf` 时才关闭迁移。
2. **`fix_alloc` 内置 15 类定长自由链**：`erl_alloc.c:621–650` 为 `Process`、`ErtsMonitorDataHeap`、`ErtsILink`、`ErtsMessageRef`、`ErtsRecvMarkerBlock`、各类定时器与信号缓冲注册独立 `ErtsAlcFixList_t` 单链表，释放时先挂链供 $`O(1)`$ 复用，仅在周期缩容 `erts_alloc_fix_alloc_shrink()` 时批量还回底层 MBC，且禁用 `realloc`。
3. **`temp_alloc` 唯一允许 `af` 与纯 `thr_spec`**：不跨线程传递、无 DDQ 邮箱，`refuse_af_strategy()`（`erl_alloc.c:733–745`）阻止其余分配器误用 `af`。
4. **`literal_alloc` 独占 1 GiB 虚拟区间**：64 位平台通过 `erts_literal_mmapper` 预留 `ERTS_LITERAL_VIRTUAL_AREA_SIZE = 1 GiB`（`+MIscs`），让 GC 经 `erts_is_in_literal_range()` 一次比较跳过字面量，超限未扩容即触发 OOM；`INFO_DSBUF` 则直通 `sys_alloc` 防诊断死锁。
5. **`binary_alloc` 与 `driver_alloc` 默认开 `atags`**：支持线上零重启调用 `instrument:allocations/0` 按 NIF/驱动归因，其余分配器默认关 `atags` 以省元数据，排障可加 `+M<S>atags true`（BeamAsm JIT 下支持实验值 `code`）。

### 1.3 每调度器实例化、`+Mdai` 与 `adjust_tpref` 缩放

`erts_alloc_init()`（`erl_alloc.c:606–849`）解析完参数后（支持 `+Mea min|max|r9c|r10b|r11b` 调试预设及 `+Mlpm all` 调用 `mlockall` 锁定物理内存），为每类线程偏好分配器创建 $`N + 1`$ 个缓存行对齐实例（`ErtsAllocatorState_t`）：`1..N` 绑定普通调度器零锁运行，`0` 号加锁兜底非调度线程与 Dirty 调度器；若 Dirty CPU NIF 高频分配导致 0 号锁争用，可用 `+Mdai <n>|max` 为 Dirty 调度器增配专用实例。

![十类专用分配器按寿命分池：每核无锁加全局零号兜底](assets/13-erts-alloc-carriers-fragmentation/fig-02.svg)

为防高核数机器主载体与初始载体过胖，`adjust_tpref()`（`erl_alloc.c:495–513`）对未经命令行显式覆写的默认参数按核数自动折算：

```c
/* erts/emulator/beam/erl_alloc.c:495-513 (OTP 29.2) */
if (ip->thr_spec) {
    ip->thr_spec = no_sched + no_dirty_inst;
    ip->thr_spec *= -1; /* thread preferred */
    if (ip->default_.mmbcs) ip->init.util.mmbcs /= ERTS_MIN(4, no_sched);
    if (ip->default_.lmbcs) ip->init.util.lmbcs /= ERTS_MIN(2, no_sched);
    if (ip->default_.smbcs) ip->init.util.smbcs /= ERTS_MIN(4, no_sched);
}
```

因此在 4 核及以上服务器上，出厂实际默认值为 `smbcs = 256 KiB`、`lmbcs = 5 MiB`、`eheap` `mmbcs = 128 KiB`、其余常规 `mmbcs = 32 KiB`。一旦命令行显式指定对应参数，缩放立即取消。

---

## 第 2 章 · 两级载体模型、64 位超对齐块头与六类分配策略

### 2.1 MBCS vs SBCS 分流、`realloc` 搬迁阈值与动态 `sbct`

`alloc_util` 将底层批发的大块连续内存称为「载体（Carrier）」，按请求字节与单块载体阈值 `sbct`（默认 `512 KiB`）一分为二 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc_util.h)[[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc_util.c)：

- **多块载体（MBCS，`size < sbct`）**：从当前实例空闲树切块分配；不足时先向载体池借调，再按 `get_next_mbc_size()` 申请新 MBC。除常驻 `main_carrier` 外，仅当 MBC 内全部活块清空、合并为唯一空闲块时才整块释放。
- **单块载体（SBCS，`size >= sbct`）**：为大对象单独向 `mseg_alloc`（受 `mmsbc = 256` 限制，超出回退 `sys_alloc`）申请专属载体，释放即立刻退回段缓存或 OS，免于被小活块连坐，代价是穿过段缓存或内核页表锁。

对象 `realloc` 时，五项阈值控制原地缩扩或跨载体搬迁：`ramv`（默认关闭）开启后每次重分配强制搬移以向低地址或老载体聚拢；`rmbcmt`（默认 50%）与 `rsbcmt`（默认 80%）分别控制 MBC 缩容搬迁和 SBC 缩容迁回 MBC；`asbcst`（约 4 MiB）与 `rsbcst`（默认 20%，`eheap` 50%，`sl` 80%，`temp` 90%）控制 SBC 缩容仍 `>= sbct` 时是否调用 `mseg_realloc` 归还尾部——未跨阈值时 SBC 保留原尺寸，在 `recon_alloc` 中体现为 `sbcs_usage < 1.0`。

`sbct` 还支持运行时不重启修改：`erlang:system_flag(erts_alloc, {Alloc, sbct, Bytes})` 经 `erts_alcu_try_set_dyn_param()`（`erl_alloc_util.c:6688–6697`）生效，源码以 `MIN_DYN_SBCT = 4000` 字节拦截过小值，防止打爆 SBC 数量。

### 2.2 64 位 `Block_t.bhdr` 位域、16 KiB 超对齐与 `sbct`/`lmbcs` 错配

`erts_free(type, ptr)` 拿到用户指针后的首要热路径，是 $`O(1)`$ 反查该块所属 `Carrier_t`。若每块额外存 8 字节 `Carrier_t *` 指针，百万活块即多耗 7.63 MiB。OTP 用超对齐（Super Alignment）加单字位域消除了该指针。虽然历史文档 `SuperCarrier.md` 仍写着「256 KiB 超对齐」，但 OTP 29.2 的 `erl_mmap.h:29–34` 在 64 位架构已将其收缩至 16 KiB（仅 32 位保留 256 KiB）：

```c
/* erts/emulator/sys/common/erl_mmap.h:29-34 & erl_alloc_util.h:330-437 (OTP 29.2) */
#if defined(ARCH_64)
#  define ERTS_MMAP_SUPERALIGNED_BITS (14)  /* 16 KiB */
#  define MBC_ABLK_OFFSET_BITS        23    /* 2^23 * 16 KiB = 128 GiB */
#else
#  define ERTS_MMAP_SUPERALIGNED_BITS (18)  /* 256 KiB */
#  define MBC_ABLK_OFFSET_BITS        8     /* 2^8  * 256 KiB = 64 MiB */
#endif
#define ABLK_TO_MBC(B) \
    ((Carrier_t *)((ERTS_SACRR_UNIT_FLOOR((UWord)(B)) - \
     ((((B)->bhdr & ~BLK_FLG_MASK) >> MBC_ABLK_OFFSET_SHIFT) \
      << ERTS_SACRR_UNIT_SHIFT))))
```

64 位已分配 MBC 块的 `bhdr`（仅 8 字节）逐位打包：bit 63 为 `ATAG` 来源标记；bit 40..62（23 bit）为超对齐偏移（最多 8,388,607 个 16 KiB 单元，覆盖 128 GiB 载体）；bit 3..39（37 bit，连同 8 B 对齐隐含低 3 位共 40 bit）编码最大 1,024 GiB 块长；bit 0..2 为 `THIS_FREE`、`PREV_FREE`、`LAST_BLK` 三标志（全 1 标识 SBC 块，`THIS_FREE | LAST_BLK` 兼作 DDQ 归巢载体哨兵头）。

```text
mbc_free(allctr, type, ptr, busy_pcrr_pp) 边界标签合并流（erl_alloc_util.c:2687-2810）
1. blk = UMEM2BLK(ptr); crr = ABLK_TO_MBC(blk);          // 单次掩码移位反算载体
2. 防抖计数 -= 10 并扣减载体活块统计
3. 若 PREV_FREE：读前一块尾部 FreeBlkFtr_t 摘树前向合并（池内弃页模式同步扩 discard 区间）
4. 若 !LAST_BLK 且后继块空闲：摘树后向合并并继承 LAST_BLK
5. 若合并后占满整个载体且非 main_carrier：属主直接销毁（异核则经 DDQ 寄回归巢）
6. 否则：写回 THIS_FREE 与尾部脚标、置后继 PREV_FREE、插回块树并调 check_abandon_carrier()
```

MBC 扩容由 `get_next_mbc_size()`（`erl_alloc_util.c:1187–1213`）按 `mbcgs = 10` 阶梯线性增长：

$$
S_{\text{next}}(cs) = \begin{cases}
S_{\text{lmbcs}}, & cs \ge \text{mbcgs} \\
\left\lfloor \dfrac{cs \cdot (S_{\text{lmbcs}} - S_{\text{smbcs}})}{\text{mbcgs}} \right\rfloor + S_{\text{smbcs}}, & 0 \le cs < \text{mbcgs}
\end{cases}
$$

复算脚本 `calc/13.py` 给出三组典型曲线：8 核默认（`smbcs=256 KiB, lmbcs=5,120 KiB`）前 10 个载体从 256 爬升至 4,633 KiB（累计 23.87 MiB）；单核默认（1 MiB → 10 MiB）前 10 个累计 50.50 MiB；RabbitMQ `+MBlmbcs 512` 前 10 个在 256–486 KiB 间步进（累计 3.62 MiB）。

但如果孤立压低 `lmbcs = 512 KiB` 却维持默认 `sbct = 512 KiB`，扣除约 16 KiB 载体头与对齐余量（可用约 496 KiB）后，各档块尺寸的装填率由 `calc/13.py` 精确暴露出打包陷阱：

| 业务块尺寸 | 错配方案（`lmbcs=512K, sbct=512K`） | 8 核默认（`lmbcs=5120K, sbct=512K`） | 联动降阈值（`lmbcs=512K, sbct=256K`） |
|---|---|---|---|
| 64 KiB | 7 块，87.5%（浪费 64 KiB/载体） | 79 块，98.8% | MBC-512（7 块，87.5%） |
| 160 KiB | 3 块，93.8%（浪费 32 KiB/载体） | 31 块，96.9% | MBC-512（3 块，93.8%） |
| 200 KiB | 2 块，78.1%（浪费 112 KiB/载体） | 25 块，97.7% | MBC-512（2 块，78.1%） |
| 260 KiB | 仅 1 块，50.8%（浪费 252 KiB/载体） | 19 块，96.5% | 切入 SBC（264 KiB，98.5%） |
| 320 KiB | 仅 1 块，62.5%（浪费 192 KiB/载体） | 15 块，93.8% | 切入 SBC（324 KiB，98.8%） |
| 480 KiB | 1 块，93.8%（浪费 32 KiB/载体） | 10 块，93.8% | 切入 SBC（484 KiB，99.2%） |

凡是落在 $`(0.5 \cdot \text{lmbcs},\ \text{sbct})`$ 区间的对象，每个 MBC 只能塞下唯一一块，剩余近半空间永久空转。收缩 `lmbcs` 前需校核块长分布，同步将 `sbct` 保持在 `lmbcs` 的四分之一至二分之一以内。

![64 位块头与载体剖面：超对齐压缩八字节开销](assets/13-erts-alloc-carriers-fragmentation/fig-03.svg)

### 2.3 六类分配策略源码剖析：分桶、单层树与双层红黑树

`alloc_util` 通过策略回调挂载 4 套 C 实现、组合出 10 个策略名（核心 6 类）：

1. **`af`（`erl_afit_alloc.c`）**：只看空闲链首块，不合即新开 MBC，严格 $`O(1)`$，仅限 `temp_alloc` [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_afit_alloc.c)。
2. **`gf`（`erl_goodfit_alloc.c`）**：四段分离空闲桶（步长 `1`/`16`/`96` 单元 + 顶段）加两级位图，单桶最大搜索深度默认 3，全操作 $`O(1)`$，省 CPU 但碎片高于最佳适配且不支持迁移 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_goodfit_alloc.c)。
3. **`bf` 与 `aobf`（`erl_bestfit_alloc.c`）**：实例级单棵全局红黑树 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bestfit_alloc.c)。`bf` 按尺寸排、同尺寸挂链表；`aobf` 按「（尺寸，地址）」双键排，紧致度最高（`literal_alloc` 专用）。因同一载体的空闲块散布全树，整载体摘除需 $`O(k \log N)`$ 删树，故均不支持迁移。
4. **双层红黑树家族（`erl_ao_firstfit_alloc.c`）**：为把整载体摘挂压到 $`O(\log C)`$，每个 `Allctr_t` 维护一棵外层载体树（`mbc_root`，每个载体仅占 1 节点 `AOFF_Carrier_t.rbt_node`，伪块头存该载体最大空闲块 `max_sz`），每个载体再自持一棵内层空闲块树（`AOFF_Carrier_t.root`） [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ao_firstfit_alloc.c)。查找时子树 `max_sz < req_sz` 直接剪枝；更新块时通过 `lower_max_size()` / `erts_aoff_larger_max_size()` 增量上推，仅在块树根 `max_sz` 变动时同步外层树。外层支持地址序（`aoff*`）与创建时间序（`ageff*`），内层支持首次适配、纯尺寸最佳适配（`cbf`）与地址序最佳适配（`caobf`）。

默认主力 `aoffcbf` 兼顾 $`O(\log C)`$ 迁移与同尺寸链表低旋转开销；`ageffcbf` 则破解了 ASLR 反复 `mmap` 后「低地址未必最老」的失效前提，按真实 `birth_time` 优先填满最老载体，让长寿块集中进最老载体，使波峰期新开的年轻载体退潮后更快整块清空。

![六类分配策略对照：速度、碎片与载体迁移的三难取舍](assets/13-erts-alloc-carriers-fragmentation/fig-04.svg)

---

## 第 3 章 · 跨核延迟释放（Delayed Dealloc）与无锁载体迁移（Carrier Migration）

### 3.1 跨核生产者-消费者与两缓存行无锁 DDQ 邮箱

Erlang 消息传递与工作窃取使「核 A 分配、核 B 释放」成为常态。为守住每个调度器 `Allctr_t` 永远由所属调度器独占修改的无锁不变量，核 B 通过 `ABLK_TO_MBC` 发现雇主为核 A 时，直接把待释放块自身载荷复用为 `ErtsAllctrDDBlock_t` 节点（零额外分配），投入核 A 的延迟释放队列 `ErtsAllctrDDQueue_t`（0 号加锁实例同样配备 DDQ，避免普通调度器阻塞在 0 号锁上） [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/DelayedDealloc.md)。

`ErtsAllctrDDQueue_t`（`erl_alloc_util.h:585–617`）严格隔离两条缓存行：

- **`tail` 缓存行（多核并发写）**：含占位哨兵 `marker`、队尾近似指针 `last` 及两枚非托管线程引用计数 `um_refc[2]` 与索引 `um_refc_ix`。多核 CAS 尾插冲突时随机前进或原地重试，将并发写入打散到队尾附近不同节点以压低原子争用。
- **`head` 缓存行（核 A 独占读写）**：含 `head.first` 与 `head.unref_end`。核 A 可无锁连续释放 `[head.first, head.unref_end)` 区间内的全部块；推进 `head.unref_end` 前，记录当前 `tail.last`，同时调 `erts_thr_progress_later()` 等待托管线程纪元越界并翻转 `um_refc_ix`（0 ↔ 1）等旧非托管计数归零——双计数器设计避免了持续进入的非托管线程把单一计数器永久撑在零以上。

![跨核延迟释放时序：无锁尾插与线程进度推进安全边界](assets/13-erts-alloc-carriers-fragmentation/fig-05.svg)

为保护软实时延迟，`handle_delayed_dealloc()`（`erl_alloc_util.c:73–74, 2073–2160`）限定每次内存操作内联捎带最多 2 块（`ERTS_ALCU_DD_OPS_LIM_LOW`），Aux Work 批量清扫每次最多 20 块（`ERTS_ALCU_DD_OPS_LIM_HIGH`），并在出队时借 `HOMECOMING_MBC_BLK_HDR` 哨兵头一并承接异核寄回的归巢载体。按 `calc/13.py` 算例：若单向跨核释放达 50,000 块/秒（1 KiB/块），健康核（5,000 次/秒 × 20）吞吐 100,000 块/秒零积压；一旦属主被同步 NIF 或长 BIF 拖慢至 1,000 次/秒 Aux 检查（20,000 块/秒），仅 10 秒即可积压 300,000 块（293.0 MiB）。

### 3.2 Carrier Migration 状态机：属主不变、雇主借调与无锁环池

波峰退去后负载向少数活跃核收拢时，空闲核攥着大量低利用率半空 MBC 无法归还 OS，活跃核却被迫继续新开载体。载体迁移通过拆分「属主（Owner，`orig_allctr`，终身不变，唯一负责销毁空载体并守住 NUMA 亲和）」与「雇主（Employer，`crr->allctr` 高位指针，池内恒为属主，异核借走后切换为异核并自动重路由释放）」解开这一死结 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CarrierMigration.md)。

`crr->allctr` 低 3 位打包 `IN_POOL`、`BUSY`（池内正执行释放，搜池直接跳过不阻塞）与 `HOMECOMING`（已寄回归巢防重复入队）。`abandon_carrier()`（`erl_alloc_util.c:3968–4001`）精确分流两条弃用路径：

```c
/* erts/emulator/beam/erl_alloc_util.c:3968-4001 (OTP 29.2) */
static void abandon_carrier(Allctr_t *allctr, Carrier_t *crr)
{
    erts_aint_t iallctr;
    STAT_MBC_CPOOL_ABANDON(allctr, crr);
    unlink_carrier(&allctr->mbc_list, crr);
    allctr->remove_mbc(allctr, crr);               /* O(log C) 摘除载体节点 */
    carrier_mem_discard_free_blocks(allctr, crr);  /* acful 开启时 madvise 弃页 */
    cpool_insert(allctr, crr);                     /* 沿 next 方向插入环池 */
    iallctr = erts_atomic_read_nob(&crr->allctr);
    if (allctr == crr->cpool.orig_allctr) {
        erts_atomic_set_wb(&crr->allctr, iallctr | ERTS_CRR_ALCTR_FLG_IN_POOL);
        poolify_my_carrier(allctr, crr);           /* 属主直接挂入 pooled_tree */
    } else {
        iallctr = ((erts_aint_t)crr->cpool.orig_allctr |
                   ERTS_CRR_ALCTR_FLG_HOMECOMING | ERTS_CRR_ALCTR_FLG_IN_POOL);
        if (!(erts_atomic_xchg_wb(&crr->allctr, iallctr)
              & ERTS_CRR_ALCTR_FLG_HOMECOMING))
            enqueue_homecoming(allctr, crr);       /* 异核经 DDQ 寄回归巢 */
    }
}
```

无锁载体池是带哨兵节点的双向循环链表：插入沿 `next` 且跳过首元，抓取沿 `prev` 且跳过首元，双向错峰并保护哨兵缓存行免受高频修改；`prev`/`next` 低 2 位存 `MOD_MRK`/`DEL_MRK`，严格按「先 `next` 后 `prev` 沿链序」置位杜绝死锁；离池载体绑定 `thr_prgr` 纪元，越界前禁止重入池或销毁。

![多块载体迁移状态机：属主不变与雇主借调的并发边界](assets/13-erts-alloc-carriers-fragmentation/fig-06.svg)

### 3.3 `acul` 防抖、`pooled_tree` 破除坏簇与 OTP 22→24 分池回滚

`check_abandon_carrier()`（`erl_alloc_util.c:2255–2300`）用七道串联门槛防抖震荡：启用 `acul > 0`；防抖计数器 `disable_abandon == 0`（每次 `alloc` 加 8 封顶 1000、`free` 减 10、`realloc` 净减 2——连分 125 次顶满后需 100 次纯释放或 500 对 1:1 读写才能放行）；实例与单载体利用率双双 `<= acul`（5 MiB MBC 下 `eheap` `<= 2,304 KiB`、`binary`/`ets` `<= 3,072 KiB`、`ll` `<= 4,352 KiB`）；池内数 `< acnl`（默认 1000）；非主载体；`thr_prgr` 纪元达成；最大空闲块 `>= acfml`（默认 0）。

`cpool_fetch()` 单次搜池上限 `ERTS_ALC_CPOOL_MAX_FETCH_INSPECT = 100` 个载体。OTP 17.4 前全核总从哨兵起搜，导致碎化小洞载体聚集在哨兵旁形成「坏簇（Bad Cluster）」，一旦簇长达 100 便令全部搜池失败并引爆内存；OTP 17.4 为每实例增设私有 `pooled_tree`，优先 $`O(\log k)`$ 领回本核亲建载体（异核借走则摘树标 `ERTS_MBC_WAS_TRAITOR`），放不下也拿本核池内载体作分散入口切入环池，彻底打散哨兵热点。线上可在 `erlang:system_info({allocator, Alloc})` 的 `mbcs_pool` 统计中核查 `fetch` 对 `fail_shared`/`skip_size`/`skip_busy`（`info_cpool()`，`erl_alloc_util.c:5060–5140`），若 `skip_size` 偏高可调大 `+M<S>acfml` 挡掉碎化载体进池。

载体池作用域还经历过一次著名回摆：OTP 22.0 将分池合并为全节点共享池，引发长寿块混入短寿载体造成严重碎片；OTP 22.3.4.11/23.1.1（`OTP-16856`）补加 `+M<S>cp`（`+Mucp :` 恢复分池），OTP 24.0（`OTP-16898`）正式回滚默认每类分配器独立建池并沿用至 OTP 29.2 [[19]](https://www.erlang.org/doc/apps/erts/notes.html)。

### 3.4 池内空页交还 OS：`acful`、`MADV_FREE` 与 OTP 28.1 `+Mumadtn`

载体只要留有 1 个小活块便无法 `munmap`。OTP 22.0（`OTP-15095`）引入 `+M<S>acful`（默认 0 关闭；传 `de` 时按 `acul - 20` 生效，即 `eheap` 25%、`ll` 65%、其余 40%）。当弃用或池内释放后载体利用率 `<= acful` 时，`carrier_mem_discard_free_blocks()`（`erl_alloc_util.c:2661–2684`）对至多 `MAX_BLOCKS_TO_DISCARD = 100` 个空闲块内完整对齐的 4 KiB 物理页调用 `madvise`。

`erl_mmap.c:37–42` 默认传 `MADV_FREE`（避免 `MADV_DONTNEED` 再次触页清零的性能代价） [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.c)，但 Linux 懒回收让容器监控的 RSS 迟迟不降。OTP 28.1（PR `#10113` / `OTP-19739`）新增 `+Mumadtn true` 切换为 `MADV_DONTNEED`，立刻解除页映射压低 RSS，供容器环境在缺页开销与低 RSS 间按需取舍 [[29]](https://github.com/erlang/otp/pull/10113)。

---

## 第 4 章 · `mseg_alloc` 段缓存、Super Carrier 与碎片可观测体系

### 4.1 `mseg_alloc` 每调度器段缓存与 `sys_alloc` 回退链

为减少 `mmap`/`munmap` 争抢内核 `mmap_lock` 与 TLB Shootdown，`erl_mseg.c` 为每调度器维护按 2 次幂分桶的段缓存（64 位用 `debruijn` 位运算 $`O(1)`$ 定位 16 KiB–2 GiB 桶，非 2 次幂段挂 `cache_unpowered_node`） [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mseg.c)。默认参数定义在 `erl_mseg.h:69–78` [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mseg.h)：单核缓存上限 `+MMmcs = 10`（硬上限 `MAX_CACHE_SIZE = 30`，RabbitMQ 缩载体时拉满至 30）；坏适配容忍 `+MMamcbf = 4 MiB` 与 `+MMrmcbf = 20%`；每 `+MMcci`（默认 1,000 ms）清扫冷缓存段。

若单类分配器 SBC 超过 `+M<S>mmsbc`（默认 256）或全局段数超 `+Mummc`，且 `+Musac true`（默认开启），载体将静默回退至 `sys_alloc`（原生 `malloc`，默认载体 `+Muycs = 1 MiB`），从此脱离 `mseg` 缓存与 `acful` 管控并受 `glibc` Arena 碎片牵连。

### 4.2 Super Carrier（`+MMscs`）：自实现 `mmap` 与相向生长分区

面对超多 VMA 导致内核 `mmap` 退化或需要启动预占物理内存的场景，OTP R16B03 在 `erl_mmap.c` 引入 Super Carrier（`+MMscs <MB>`）——一次性申请连续地址空间并用户态自实现 `mmap` [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/SuperCarrier.md)。为避免 16 KiB 超对齐的 MBC 与 4 KiB 页对齐的 SBC 混放制造对齐空洞，内部划分仿进程栈堆的相向双区：

- **相向双区布局**：`sa` 区（MBC）自低地址 `sa.bot` 向上生长，`sua` 区（SBC）自高地址 `sua.top` 向下生长。
- **独立描述符区与四棵红黑树**：空闲段元数据独立存放在 `ErtsFreeSegDesc` 区（默认 `+MMscrfsd = 65,536` 项 × 64 B = 4.00 MiB，按 4 KiB 棋盘格极端碎化至少 512.0 MiB `sua` 才会耗尽），`sa`/`sua` 各持按尺寸 `stree` 与按地址 `atree` 实现最佳适配与相邻合并。若描述符耗尽，按「OS 直申请 → `sua` → `sa` → 被释段自身」四级降级，后几级会反噬内部碎片。

![超级载体相向生长剖面：超对齐块与单块分离防空洞](assets/13-erts-alloc-carriers-fragmentation/fig-07.svg)

三项配套开关决定线上边界 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.h)：`+MMscrpm`（默认 `true`）启动即预留物理页（容器下易将 RSS 锁在峰值，设 `false` 仅占虚拟空间作替代 `mmap`）；`+MMsco`（默认 `true`）满载直接 OOM（设 `false` 溢出回退原生 `mmap`）；64 位 `literal_alloc` 即使未开主超级载体也默认启用 1 GiB 虚拟超级载体（`+MIscs 1024`），海量常量或 `persistent_term` 超限即触发致命崩溃（`erlang/otp#7542`） [[30]](https://github.com/erlang/otp/issues/7542)。

### 4.3 生产可观测三剑客与调优决策树

线上排障先建立三口径比对：同步读取 OS `VmRSS`、`recon_alloc:memory(allocated)`、`recon_alloc:memory(used)` 与 `erlang:memory(total)`：

- `VmRSS ≈ allocated ≈ used ≈ erlang:memory(total)`：属真活数据增长（进程堆、Refc Binary、ETS、邮箱），非分配器碎片。
- `VmRSS ≈ allocated >> used`：确诊 `erts_alloc` 载体碎片或低利用率滞留。
- `VmRSS >> allocated`：内存漏在 `erts_alloc` 之外（原生 NIF `malloc`、OpenSSL/Zlib/LevelDB 缓存或溢出的 `sys_alloc`）。

随后联动 `recon_alloc`（`allocated_types`、`fragmentation(current|max)`、`average_block_sizes/1`、`sbcs_to_mbcs/1`、`cache_hit_rates/0` 及 `snapshot_save/1` 离线留证；高频轻量采样可用 `erlang:system_info({allocator_sizes, Alloc})`） [[21]](https://github.com/ferd/recon/blob/master/src/recon_alloc.erl) 与 OTP 21+ 无侵入 `instrument` [[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/instrument.erl)[[20]](https://www.erlang.org/blog/memory-instrumentation-in-otp-21/)——后者吐出每载体 512 B 起步的 log2 空闲块直方图，一眼分辨「左侧满屏小碎洞（病态碎片）」与「右侧整块大空洞（波峰滞留）」：

```erlang
%% 筛出 binary_alloc 利用率低于 50% 的前 5 个载体及空闲块 log2 直方图
{ok, {_Start, _Unsc, Carriers}} =
    instrument:carriers(#{allocator_types => [binary_alloc],
                          histogram_start => 512, histogram_width => 12}),
Low = [{Sz, InPool, lists:sum([B || {_, _, B} <- Allocs]), Hist}
       || {binary_alloc, InPool, Sz, _, Allocs, Hist} <- Carriers,
          Sz > 0, lists:sum([B || {_, _, B} <- Allocs]) / Sz < 0.5],
lists:sublist(lists:reverse(lists:sort(Low)), 5).
```

调整 `+M` 参数守住四条约束：（1）缩 `lmbcs` 同步校核 `sbct` 避开 $`(0.5 \cdot \text{lmbcs},\ \text{sbct})`$ 死区；（2）缩 `lmbcs` 配套把 `+MMmcs` 提至 20–30 缓冲抖动；（3）切 `aobf`/`gf` 会静默清零 `acul`/`acful` 关闭迁移（`erl_alloc.c:1381–1384`）；（4）先治长寿进程 Fullsweep 与 `hibernate_after`（见 ERL-04、ERL-12），再动分配器。

![线上内存碎片治理决策树：先辨真泄漏再调载体与策略](assets/13-erts-alloc-carriers-fragmentation/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：碎片盲区、阈值错配与迁移放大

### 5.1 【公开事故】RabbitMQ 内存水位漏算载体碎片触发内核 OOM 与 `ageffcbf` 治理（2017–2018）

- **事故现象**：RabbitMQ 在 `rabbitmq/rabbitmq-server#1223`（2017 年 5 月）披露一类高频生产故障——`vm_memory_high_watermark` 内存告警未触发，发布端持续写入，BEAM 持续向内核申请载体直至触顶被 Linux OOM Killer 强杀 [[25]](https://github.com/rabbitmq/rabbitmq-server/issues/1223)。随后在 PR `#1604`（2018 年 5 月，v3.7.6）中重塑默认分配器参数 [[26]](https://github.com/rabbitmq/rabbitmq-server/pull/1604)。
- **源码根因**：旧版默认用 `erlang:memory/0` 算水位，漏算 `erts_alloc` 载体碎片、池内滞留与 `mseg_alloc` 缓存，致 OS RSS 远超水位而流控失灵；默认 `aoffcbf` 与 5 MiB `lmbcs` 在长短队列混跑下亦钉死大量半空载体。
- **处置与演进**：RabbitMQ 先将默认核算策略切换为 `rss`（3.6.13 起演进为直接汇总 `erts_alloc` 载体的 `allocated`，每秒采样一次），再经 PR `#1604` 固化 `RABBITMQ_DEFAULT_ALLOC_ARGS="+MBas ageffcbf +MHas ageffcbf +MBlmbcs 512 +MHlmbcs 512 +MMmcs 30"`，以小幅增加内存操作为代价压低峰值与中位数 RAM，沿用至今 [[24]](https://www.rabbitmq.com/docs/runtime)。

### 5.2 【公开事故】Erlang/OTP 孤立收缩 `+MElmbcs 512` 撞上默认 `sbct = 512 KiB` 引发 120 GiB 节点 OOM（2025）

- **事故现象**：2025 年 3 月，`erlang/otp#9521` 报告一台 48 核 Debian 重流量 ETS 缓存节点写入 `+MBlmbcs 512 +MHlmbcs 512 +MElmbcs 512` 后，`erlang:memory()` 稳在约 120 GiB，而 `beam.smp` RSS 无限上涨直至 OOM 崩溃；隔离排查确认正是 `+MElmbcs 512` 触发，移除后同硬件恢复稳定 [[27]](https://github.com/erlang/otp/issues/9521)。
- **源码根因**：ERTS 分配器作者 Rickard Green 指出，只将 `ets_alloc` 的 `lmbcs` 缩至 512 KiB 却未同步缩减默认 `sbct = 512 KiB` 时，256–511 KiB 的 ETS 哈希段或大记录仍被迫落入 512 KiB 小 MBC。按前文打包复算，每块 260–320 KiB 对象独占一个 512 KiB MBC、留下 192–252 KiB 不可复用死空洞（利用率跌至 50.8%–62.5%），在 120 GiB 规模下迅速吃光整机 RAM。
- **工程教训**：RabbitMQ 针对小消息的 `lmbcs 512` 模板不可直接套用于含大块的 `ets_alloc`；缩 `lmbcs` 需核对 `average_block_sizes` 与直方图并联动权衡 `sbct`。

### 5.3 【公开事故】EMQX 6.3 升级 OTP 28 触发 `eheap_alloc` 载体迁移放大致每连接多占 59 KiB RSS（2026）

- **事故现象**：2026 年 10 月，`emqx/emqx#19599`（合入 6.3.3 / 7.0.0）披露 6.3.2-rc.5 在 TLS 场景下平均内存比 5.8.11 高 17%–29%。对照定位到 OTP 28 运行时：同版 EMQX 5.8.11 在 OTP 28 上每条繁忙 TLS 1.3 连接比 OTP 26 多占约 59 KiB RSS，`erlang:memory/0` 活数据未涨，增量全部来自 `eheap_alloc` 驻留载体 [[28]](https://github.com/emqx/emqx/pull/19599)。
- **实测对照**：4 调度器 Docker 节点并排实测（摘自 PR `#19599`，原文单位 KB）显示关闭堆载体弃用（`+MHacul 0`）后 RSS 与 CPU 同步下降，而叠加 `+MBacul 0` 或 `+Mumadtn true` 未获额外收益：

| 压测场景（4 调度器节点） | 5.8.11 基线 | 6.3.2-rc.5 默认（`acul=45%`） | 6.3.2-rc.5 + `+MHacul 0` | 相对默认降幅 |
|---|---|---|---|---|
| 6,000 TLS 1.3 连接（1 KB QoS 1，2,500 msg/s）：RSS | 201 KB | 262 KB | 183 KB | -30.2%（降 79 KB/连） |
| 同上场景：cgroup CPU 消耗 | 1.58 cores | 1.56 cores | 1.49 cores | -4.5% |
| 6,000 TLS 1.2 连接（同负载）：RSS | 229 KB | 225 KB | 174 KB | -22.7% |
| 6,000 纯 TCP 连接（同负载）：RSS | 66 KB | 72 KB | 56 KB | -22.2% |
| 10,000 空闲 TLS 1.3 连接：RSS | 65 KB | 56 KB | 47 KB | -16.1% |

- **机制启示**：载体迁移擅长救治波峰后不对称萎缩，但在各核持续均衡的高并发代理负载下，默认 `eheap` `acul = 45%` 反令堆载体高频入池与跨核借调，推高驻留数与 CPU；稳态均衡网关灰度 `+MHacul 0` 可同降 RSS 与 CPU。

### 5.4 【示意】8 核节点波峰回落后大 MBC 钉死 3.00x 膨胀与四组调优收敛算例

以下为按机制构造的示意场景，数字为算例（复算见 `calc/13.py`）：8 调度器节点在批量推送波峰期每核持有 120 个 5 MiB MBC（共 960 个、4,800 MiB = 4.69 GiB，波峰活块 4,080 MiB，利用率 85.0%）。波峰退潮后负载收拢到 S0..S3，全节点剩余 1,600 MiB（1.56 GiB）活数据——含 400 MiB 长寿块（8,192 块 × 50 KiB 随机散布在波峰载体中）与 1,200 MiB 短寿块。按泊松清空概率 $`P(\text{empty}) = e^{-\lambda}`$（$`\lambda = N_{\text{long}} / N_{\text{carriers}}`$）对比四组配置：

- **基线（`lmbcs = 5 MiB`, `acul = 0`）**：均值 $`\lambda = 8.533`$ 长寿块/载体，清空概率仅 0.02%，960 载体无一销毁，驻留 4,800 MiB（4.69 GiB），利用率跌至 33.3%，放大 3.00x。
- **保持 5 MiB + `acul = 60%` + `acful = 40%` + `+Mumadtn true`**：空闲核 S4..S7 上 480 个池内载体经 `MADV_DONTNEED` 交还 1,632 MiB 空页（3.40 MiB/载体），RSS 降至 3,168 MiB（3.09 GiB），有效利用率 50.5%（1.98x），代价为再触页触发缺页清零。
- **联动缩载体（`lmbcs = 1 MiB`, `sbct = 256 KiB`，均匀分布）**：4,800 个 1 MiB 载体均值降为 $`\lambda = 1.707`$，清空率 18.15%，立即释放 871 载体，驻留 3,929 MiB（3.84 GiB），利用率 40.7%（2.46x）。
- **联动缩载体 + `ageffcbf` 年龄序聚集**：最老 2,000 载体吸收 92% 长寿块（7,537 块），年轻 2,800 载体仅落入 655 块（$`\lambda_{\text{young}} = 0.234`$），年轻载体清空率达 79.1%，一次释放 2,216 载体，驻留压至 2,584 MiB（2.52 GiB），利用率 61.9%，放大收敛至 1.61x。

![波峰回落后四组参数对照：缩载体加年龄序压低内存放大](assets/13-erts-alloc-carriers-fragmentation/fig-09.svg)

---

## 第 6 章 · Runbook：线上分配器健康检查与碎片治理清单

- [ ] **建立 OS RSS、载体分配与逻辑内存三口径基线**：每分钟采集 RSS、`recon_alloc:memory(allocated)` 与 `erlang:memory(total)`。稳态正常 `allocated / total` 为 1.05–1.35、`RSS / allocated` 为 1.00–1.20；前项超 1.50 判为 `erts_alloc` 碎片，后项超 1.30 查 NIF `malloc` 或 `glibc` 堆外泄漏。
- [ ] **定位头号载体大户与核间偏斜**：跑 `lists:reverse(lists:keysort(2, recon_alloc:memory(allocated_types))).` 与 `recon_alloc:fragmentation(current).`。单类占比超 40% 且多实例 `mbcs_usage < 0.60` 即锁定目标；仅个别核偏低而他核续涨时查 `acul` 是否被误关。
- [ ] **用 `instrument:carriers/0` 辨明碎洞与大空洞**：对目标分配器跑 `instrument:carriers(#{allocator_types => [Alloc], histogram_start => 512, histogram_width => 12})`。空闲块挤在左侧（< 8 KiB）属内部碎片；右侧留大空洞且 `InPool = true` 则优先治理大 `lmbcs` 滞留。
- [ ] **核查 `lmbcs` 与 `sbct` 比例防错配**：跑 `recon_alloc:average_block_sizes(current)` 与 `sbcs_to_mbcs(current)`，对照 `sbct`/`lmbcs`，保持 `lmbcs >= 4 * sbct` 或避开 $`(0.5 \cdot \text{lmbcs},\ \text{sbct})`$ 区间，防 `#9521` 式 50% 打包坍塌。
- [ ] **巡检 `mseg_alloc` 段缓存命中率**：跑 `recon_alloc:cache_hit_rates()`。稳态低于 0.80 且内核态 `sys` CPU 偏高（或缩 `lmbcs` 后抖动加剧）时，将 `+MMmcs` 由 10 提至 20–30（上限 30）。
- [ ] **核实跨类载体池隔离（防 OTP 22/23 遗留）**：查 `erlang:system_info({allocator, eheap_alloc})` 确认 `cp` 非 `@`。旧版 OTP 22/23 加 `+Mucp :` 恢复隔离，OTP 24+ 保持默认。
- [ ] **排查跨核单向生产-消费 DDQ 积压**：联动 `msacc:print/1`（`aux`/`alloc`）与 `scheduler:utilization/1`，识别单核因同步 NIF/长 BIF 拖慢 Aux Work 引发的 DDQ 积压，将阻塞任务迁至 Dirty 调度器。
- [ ] **波峰后难回收场景灰度 `ageffcbf` + 联动缩载体**：确诊长短寿混杂钉死大 MBC 时，金丝雀针对元凶分配器试点 `+M<S>as ageffcbf`，按均块 10 倍以上联动缩 `lmbcs`/`smbcs`/`sbct` 并配 `+MMmcs 30`，对比 24 小时峰值、谷值与 P99。
- [ ] **均衡高连接网关评估 `+MHacul 0`**：若为负载均衡的连接代理且 OTP 27/28+ 出现 `eheap_alloc` 载体驻留偏高与池内翻腾，参考 EMQX `#19599` 灰度对比默认与 `+MHacul 0` 的单连 RSS 与 CPU。
- [ ] **容器监控场景谨慎评估 `acful` + `+Mumadtn`**：若编排器按实时 RSS 驱逐且波峰后池内载体占比高，试点 `+M<S>acful de +Mumadtn true` 即时降 RSS，同时监控 `pgfault` 与延迟毛刺，缺页过重即回退。
- [ ] **审计 Super Carrier 与 `literal_alloc` 硬上限**：查 `erlang:system_info({allocator, erts_mmap})` 核对 `sa`/`sua` 与 `ErtsFreeSegDesc` 余量（默认 65,536）；`literal_alloc` 逼近 700 MiB（默认 1 GiB）时提前提至 `+MIscs 2048`/`4096` 防 `#7542` 崩溃。
- [ ] **固化单分配器灰度与动态 `sbct` 护栏**：避免未压测直接全局改 `+Mu*`；先改单一元凶分配器并留旧 `vm.args` 以便 1 分钟回滚；临时验证 `sbct` 可先调用 `erlang:system_flag(erts_alloc, {Alloc, sbct, Bytes})`（>= 4,000 B）无重启观测后再固化。

---

## 延伸阅读

- 本书相邻篇：[ERL-02 Binary 四种内部表示与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)、[ERL-04 进程控制块 PCB、共享栈堆布局与 hibernate/0 瘦身](./04-process-pcb-heap-stack-mailbox.md)、[ERL-12 每进程分代复制 GC、Fullsweep 触发与 MSO 堆外清单](./12-per-process-gc-generational-mso.md)、[ERL-14 ETS 并发存储引擎与去中心化计数](./14-ets-concurrency-tables-decentralized.md)、[ERL-15 persistent_term 与字面量区全局 GC](./15-persistent-term-atomics-literals.md)、[ERL-22 生产追踪、msacc 与在线诊断](./22-tracing-recon-crash-dumps-observer.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（`mcache`/`mcentral`/`mheap` 分级分配与 `madvise`）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（`pymalloc` 与无 GIL 时代 `mimalloc` 分片）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（全局分配器 trait 与零 GC 布局）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言容器 RSS 与 OOM 治理）。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_alloc.h` — `ErtsAlcStrat_t`, `ErtsThrAllocData` & Inline Allocator Dispatch (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_alloc.c` — Default Allocator Options, `adjust_carrier_migration_support` & `adjust_tpref` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.c)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_alloc.types` — Allocator, Class & Memory Type Declarations (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.types](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.types)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_alloc_util.h` — `Block_t`, `Carrier_t`, `ErtsAllctrDDQueue_t`, `Allctr_t` & Default Constants (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc_util.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc_util.h)

[5] Erlang/OTP Team. `erts/emulator/beam/erl_alloc_util.c` — MBC Growth, Carrier Abandonment, `cpool_fetch`, DDQ & `madvise` Discard (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc_util.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc_util.c)

[6] Erlang/OTP Team. `erts/emulator/beam/erl_bestfit_alloc.c` — Best-Fit & Address-Order Best-Fit Red-Black Tree Allocator (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bestfit_alloc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bestfit_alloc.c)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_goodfit_alloc.c` — Segregated Free-List Good-Fit Allocator (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_goodfit_alloc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_goodfit_alloc.c)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_afit_alloc.c` — A-Fit Fast Temporary Allocator (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_afit_alloc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_afit_alloc.c)

[9] Erlang/OTP Team. `erts/emulator/beam/erl_ao_firstfit_alloc.c` — Two-Level Red-Black Tree Carrier Migration Strategies (`aoff*` / `ageff*`) (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ao_firstfit_alloc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_ao_firstfit_alloc.c)

[10] Erlang/OTP Team. `erts/emulator/sys/common/erl_mseg.h` — `mseg_alloc` Default Segment Cache Options (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mseg.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mseg.h)

[11] Erlang/OTP Team. `erts/emulator/sys/common/erl_mseg.c` — Per-Scheduler Memory Segment Cache Implementation (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mseg.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mseg.c)

[12] Erlang/OTP Team. `erts/emulator/sys/common/erl_mmap.h` — Super-Alignment Bits, Super Carrier Defaults & Literal Virtual Area (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.h)

[13] Erlang/OTP Team. `erts/emulator/sys/common/erl_mmap.c` — Super Carrier `sa`/`sua` Implementation & `madvise` Discard Advice (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.c)

[14] Rickard Green / Sverker Eriksson. Carrier Migration — ERTS Internal Documentation (OTP 29.2, 2013–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CarrierMigration.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CarrierMigration.md)

[15] Sverker Eriksson / Erlang/OTP Team. Super Carrier — ERTS Internal Documentation (OTP 29.2, 2014–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/SuperCarrier.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/SuperCarrier.md)

[16] Rickard Green / Erlang/OTP Team. Delayed Dealloc — ERTS Internal Documentation (OTP 29.2, 2013–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/DelayedDealloc.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/DelayedDealloc.md)

[17] Erlang/OTP Team. `lib/runtime_tools/src/instrument.erl` — Live Carrier & Tagged Allocation Instrumentation (OTP 29.2, 2018–2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/instrument.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/runtime_tools/src/instrument.erl)

[18] Erlang/OTP Team. `erts_alloc` — Official ERTS Reference Documentation (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erts_alloc.html](https://www.erlang.org/doc/apps/erts/erts_alloc.html)

[19] Erlang/OTP Team. ERTS Release Notes — `OTP-15095`, `OTP-16856`, `OTP-16898` & `OTP-19739` (2019–2026) [https://www.erlang.org/doc/apps/erts/notes.html](https://www.erlang.org/doc/apps/erts/notes.html)

[20] John Högberg / Erlang/OTP Blog. Memory Instrumentation in OTP 21 (2018) [https://www.erlang.org/blog/memory-instrumentation-in-otp-21/](https://www.erlang.org/blog/memory-instrumentation-in-otp-21/)

[21] Fred Hebert & Lukas Larsson. `recon_alloc.erl` — Production Allocator Diagnostics (2014–2026) [https://github.com/ferd/recon/blob/master/src/recon_alloc.erl](https://github.com/ferd/recon/blob/master/src/recon_alloc.erl)

[22] Fred Hebert. Stuff Goes Bad: Erlang in Anger — Memory Fragmentation Diagnosis (2014–2024) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[23] Erik Stenman. The BEAM Book — ERTS Memory Allocators and Carrier Lifecycle (2017–2025) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

[24] RabbitMQ Team. Runtime Tuning — Memory Allocators and Carrier Sizing (2025–2026) [https://www.rabbitmq.com/docs/runtime](https://www.rabbitmq.com/docs/runtime)

[25] RabbitMQ Issue #1223. Alternative memory used by Erlang VM calculation strategy (2017) [https://github.com/rabbitmq/rabbitmq-server/issues/1223](https://github.com/rabbitmq/rabbitmq-server/issues/1223)

[26] RabbitMQ PR #1604. Use more optimal default memory allocators where available (`ageffcbf` / `lmbcs 512` / `mcs 30`) (2018) [https://github.com/rabbitmq/rabbitmq-server/pull/1604](https://github.com/rabbitmq/rabbitmq-server/pull/1604)

[27] Erlang/OTP Issue #9521. BEAM VM problems freeing memory with `+MElmbcs 512` without shrinking `sbct` (2025) [https://github.com/erlang/otp/issues/9521](https://github.com/erlang/otp/issues/9521)

[28] EMQX PR #19599. `perf(node)`: disable carrier migration (`+MHacul 0`) for the process heap allocator (2026) [https://github.com/emqx/emqx/pull/19599](https://github.com/emqx/emqx/pull/19599)

[29] Erlang/OTP PR #10113 (`OTP-19739`). Optional `MADV_DONTNEED` via `+Mumadtn` (2025) [https://github.com/erlang/otp/pull/10113](https://github.com/erlang/otp/pull/10113)

[30] Erlang/OTP Issue #7542. `literal_alloc` super carrier size defaults to 1 GiB (`+MIscs 1024`) (2023) [https://github.com/erlang/otp/issues/7542](https://github.com/erlang/otp/issues/7542)

---

上一篇：[ERL-12｜并发存储与内存回收｜每进程分代复制 GC、Fullsweep 触发与 MSO 堆外清单](./12-per-process-gc-generational-mso.md) · [目录](./README.md) · 下一篇：[ERL-14｜并发存储与内存回收｜ETS 并发存储引擎：哈希/有序树、write_concurrency 与去中心化计数](./14-ets-concurrency-tables-decentralized.md)
