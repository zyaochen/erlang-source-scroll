# ERL-15｜并发存储与内存回收｜persistent_term、字面量区全局 GC 与 atomics/counters 无锁原语

> **一句话**：`persistent_term` 借 1 GiB 虚拟字面量区与双轮 Thread Progress 屏障将跨进程大对象读压到零锁零拷贝，代价是非立即数替换触发 `erts_literal_area_collector` 扫全节点堆；`atomics` 与缓存行分片 `counters` 用 Magic Binary 承接高频可变 64-bit 整数，补齐并发共享的另一半拼图。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的 `persistent_term` 开放寻址表与字面量池、`erts_literal_area_collector` 全节点两段式回收、`atomics` 强序 64-bit 原子数组与 `counters` 缓存行分片矩阵逐层拆到源码行级，帮助排查「热改配置引发全节点延迟毛刺与私堆膨胀」「`literal_alloc` 触碰 1 GiB 上限硬崩」「高频计数器多核停滞或魔术引用早释」三类线上问题。
>
> 使用方式：可顺读建立从字面量区间、双轮屏障发布到缓存行分片的完整模型，也可直接对照末节 Runbook 排查线上隐患。源码路径核对于 Erlang/OTP 29.2（ERTS 17.x），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（1 GiB 虚拟字面量区撑起零拷贝读）**：64-bit Unix 上 `literal_alloc` 默认预留 1 GiB 虚拟区间（`+MIscs 1024`） [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)[[21]](https://www.erlang.org/doc/apps/erts/erts_alloc.html)。`persistent_term:get/1` 无锁无屏障直返字面量指针，GC 与消息发送凭 `erts_is_literal()` 两次比较跳过深拷贝 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)[[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h)[[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/GarbageCollection.md)。每秒 10 万次读 64 KiB 配置时，`persistent_term` 堆分配 0 B/s，ETS 深拷贝高达 6,250.0 MiB/s。
- **结论 2（双轮 Thread Progress 屏障换取零读屏障）**：`put/2` 与 `erase/1` 串行抢写权，先等第一轮 Thread Progress 让全核可见新 `ErtsLiteralArea` 再原子切指针，再等第二轮纪元才送旧对象进 `delete_queue` [[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ThreadProgress.md)。OTP 22 引入 `fast_update_index` 原地更新，OTP 28.4 新增 `put_new/2` 防误覆写 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/persistent_term.erl)。
- **结论 3（非立即数替换触发全节点扫描与双并发全扫）**：`delete_tuple()` 仅判 `is_immed(tuple_val(term)[2])`：原子与小整数直接释放，复杂值推给 `erts_literal_area_collector` 经 `processes_iterator/0` 扫全节点（在途上限 `+zosrl` 默认 `2 * schedulers`），命中进程按 `MAX_GC_OUTSTND = 2` 排队 Fullsweep [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_literal_area_collector.erl)[[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)。50 万进程节点替换 128 KiB 复杂值（10% 持有）耗时 15.00 s，私堆净增 6.10 GiB。
- **结论 4（`atomics` 与 `counters` 互补）**：两者宿主于 Magic Binary 随引用 GC [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_atomics.c)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_counters.c)。`atomics` 8 B/槽且全屏障强序支持 CAS，64 核争单槽约 10.00 M ops/s；`counters [write_concurrency]` 每 8 槽配 `erts_no_schedulers + 1` 条 64 B 独立缓存行，64 核下 1–8 槽同占 4,168 B，`add/3` 理论达 2,560.0 M ops/s，`get/2` 跨 65 行约 1.30 us 且弱序 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/counters.erl)。
- **结论 5（线上事故集中于重复写与引用周期）**：EMQX 5.10.3 启动期 996 次重写 `persistent_term` 致超时，去重后中位启动由 932.5 ms 降至 9.4 ms [[25]](https://github.com/emqx/emqx/issues/20477)；OTP 亦曾出现魔术引用早释（`#5271`/`#7444`）与跨字面量区 Sub-binary 释放后读取（`#12432`） [[27]](https://github.com/erlang/otp/issues/5271)[[29]](https://github.com/erlang/otp/issues/7444)[[30]](https://github.com/erlang/otp/issues/12432)。

从四维视角看，本篇解剖 1 GiB 虚拟字面量区、`HashTable`、`AtomicsRef` 与 `CountersRef` 布局；追踪双轮 Thread Progress 发布与全节点字面量回收时序；量化零拷贝读、50 万进程 GC 风暴与 64 核计数器成本；回溯从 `fastglobal` 到 OTP 29.2 的演进。

![BEAM 共享原语演进：从动态模块到无锁分片](assets/15-persistent-term-atomics-literals/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 ETS 读要拷贝而 `persistent_term` 零拷贝？ | `literal_alloc` 1 GiB 区间、`erts_is_literal()`、`HashTable` | `persistent_term:info/0`、`erlang:memory/1` |
| 第 2 章 | `put/2` 与 `erase/1` 为何慢且阻塞 `info/0`？ | `update_table_permission_mtx`、双轮 TP、`fast_update_index` | `persistent_term:put_new/2`、`recon_trace` |
| 第 3 章 | 改一次复杂配置为何让 50 万进程卡顿数秒？ | `erts_literal_area_collector`、`+zosrl`、`MAX_GC_OUTSTND = 2` | `erlang:processes_iterator/0`、`msacc` |
| 第 4 章 | 64 核高频统计该用 `atomics` 还是 `counters`？ | `AtomicsRef` 全屏障、`CountersRef` 64 B 缓存行矩阵 | `atomics:info/1`、`counters:info/1` |
| 第 5 章 | 真实线上如何因字面量与魔术引用翻车？ | EMQX `#20477`、OTP `#5271`/`#7444`、`#12432` + 50 万连接算例 | `erlang:system_monitor/2`（`long_gc`） |
| 第 6 章 | 上线前与排障时按哪些阈值守住红线？ | 12 项量化核查与架构解耦清单 | `persistent_term:info/0`、`recon_alloc` |

---

## 第 1 章 · 字面量区内存布局与 `persistent_term` 零拷贝读取

### 1.1 从动态编译模块到 `persistent_term`：为什么 ETS 读绕不开深拷贝

在 Share-Nothing 模型下，进程读 ETS 或收消息时需把非 Refc Binary、非字面量对象深拷贝到私有堆。即便 ETS 开启 `{read_concurrency, true}` 消除了表锁，每秒 10 万次读 64 KiB 路由表仍会向年轻代灌注 6,250.0 MiB/s 短期垃圾。

OTP 21.2 前社区常以动态编译模块绕过拷贝（如 Discord 2017 年开源的 `fastglobal` [[22]](https://github.com/discord/fastglobal)），借 `.beam` `LitT` 常量池直返指针。但动态模块有三条硬伤：写入需完整编译并争全局代码锁；Current/Old 双槽连写两次即触发 `code:purge/1` 强杀滞留进程；模块名永久占 Atom 表。OTP 21.2（2018 年 12 月）由此将字面量池升级为一等原语 `persistent_term`，并同期推出 `atomics` 与 `counters` 补齐可变整数短板 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/persistent_term.erl)[[18]](https://www.erlang.org/doc/apps/erts/persistent_term.html)。

### 1.2 三类字面量池、`literal_alloc` 1 GiB 虚拟超级载体与 `erts_is_literal()`

OTP 29.2 以 `ErtsLiteralArea`（`global.h:946–957`）统一承载可回收字面量：64-bit 下头部占 16 B（`off_heap` 链表指针 + `end` 指针），柔性数组 `start[]` 存扁平词，释放时由 `erts_release_literal_area()`（`beam_load.c:684–717`）逐一递减 `off_heap` 内 Refc/Magic Binary 与外部引用计数 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c)[[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/global.h)。

三类消费者共享 `literal_alloc`（全局单实例、不可禁用、禁线程私有化、`aobf` 策略、主载体 `mmbcs = 1 MiB`）：

1. **全局永生常量区（`erl_global_literals.c`）**：存 VM 永不释放常量（空元组、OS 版本、导出闭包、Atom 位串） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c)。受 `global_literal_lock` 保护，初始 `GLOBAL_LITERAL_INITIAL_SIZE = 1 << 16`（512 KiB），按 `heap_size + GLOBAL_LITERAL_EXPAND_SIZE`（追加 512 词）指针碰撞扩容，永不进回收器。
2. **模块常量池（`beam_load.c` / `jit/asm_load.c`）**：每模块 `LitT` 独占一块，热升级 Purge 后送入回收队列（见相邻篇 ERL-19）。
3. **`persistent_term` 条目区（`erl_bif_persistent.c`）**：每个 `{Key, Value}` 独占一块精确大小的 `ErtsLiteralArea` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)。

GC 与拷贝靠 `erts_is_literal()`（`global.h:1572–1588`、`erl_alloc.h:336–352`、`erl_term.h:55–67`）跳过字面量，分三条平台路线 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h)[[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)[[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/GarbageCollection.md)：

- **64-bit Unix**：`erts_literal_mmapper` 预留 1 GiB 连续未提交虚拟区（`ERTS_LITERAL_VIRTUAL_AREA_SIZE = 1024 MiB`，可由 `+MIscs <MB>` 调整），未触碰页不占 RSS，`erts_is_literal()` 退化为一次 `ErtsInArea(ptr, erts_literals_start, erts_literals_size)` 范围比较 [[21]](https://www.erlang.org/doc/apps/erts/erts_alloc.html)。
- **64-bit Windows 与 DEBUG**：启用指针第 2 位 `TAG_LITERAL_PTR = 0x4` [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)，由 `erts_set_literal_tag()` 打标，判定仅测 `tptr & 0x4`。
- **32-bit 平台**：按需映射 256 KiB 对齐块，以 512 词位图 `erts_literal_vspace_map` 判定。

1 GiB 虚拟空间是硬上限，超限即中止并报 `literal_alloc: Cannot allocate N bytes of memory (of type "literal")` [[23]](https://github.com/erlang/otp/issues/7542)；`erlang/otp#7542` 解释默认值源于 OpenBSD 等系统的虚拟映射限制，大容量需在启动前配 `+MIscs 2048` 等参数，运行期不可扩容 [[18]](https://www.erlang.org/doc/apps/erts/persistent_term.html)。

![字面量超级载体与哈希表：指针范围判定零拷贝读](assets/15-persistent-term-atomics-literals/fig-02.svg)

### 1.3 `HashTable` 开放寻址线性探测与 `get/1,2` 无锁快路径

`erl_bif_persistent.c` 用全局原子指针 `the_hash_table` 指向一张开放寻址线性探测哈希表：`INITIAL_SIZE = 8`、`LOAD_FACTOR = 50`（插入前负载达 50% 则 `MUST_GROW` 翻倍；删除后负载不高于 25% 且 `allocated > 8` 则 `MUST_SHRINK` 减半），桶内放指向 `ErtsLiteralArea->start[0]` 的 2-元组 `{Key, Value}`，空桶为 `NIL` 且无墓碑 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)。

```c
/* erts/emulator/beam/erl_bif_persistent.c:358-372 & 1005-1023 (OTP 29.2) */
static ERTS_INLINE Eterm persistent_term_get(Eterm key)
{
    HashTable* hash_table = (HashTable *) erts_atomic_read_nob(&the_hash_table);
    Eterm bucket;
    (void)lookup(hash_table, key, &bucket);
    if (is_boxed(bucket)) {
        ASSERT(is_tuple_arity(bucket, 2));
        return tuple_val(bucket)[2];
    }
    return THE_NON_VALUE;
}
```

热读路径零锁、零引用计数、甚至读取表指针和桶槽都用无内存屏障的 `erts_atomic_read_nob()`，命中直接返回 `tuple_val(bucket)[2]`。注意一条关键封装：`get/1,2` 只暴露值槽，外层 2-元组与 `Key` 从不交给 Erlang 进程；连 `get/0` 在 `do_get_all()`（`erl_bif_persistent.c:892`）里也把 `Key` 用 `copy_struct()` 深拷贝到调用者堆上再拼元组返回。

按 64-bit 平台（8 B/词）、每秒 10 万次读取、64 KiB 年轻代基线，由复算脚本对比 `persistent_term:get/1` 与 `ets:lookup/2` 的堆分配开销：

| 配置对象大小（词数） | `persistent_term:get/1` 堆拷贝 | `ets:lookup/2` 堆分配速率（10 万读/秒） | ETS 读引发 Minor GC 估算（64 KiB 年轻代） | 工程含义 |
|---|---|---|---|---|
| 1 KiB（128 词） | 0 词（0 B/s） | 97.7 MiB/s | 1,562 次/秒 | 小对象差距温和，高频写仍选 ETS |
| 16 KiB（2,048 词） | 0 词（0 B/s） | 1,562.5 MiB/s | 25,000 次/秒 | ETS 拷贝开始消耗可观内存带宽 |
| 64 KiB（8,192 词） | 0 词（0 B/s） | 6,250.0 MiB/s | 100,000 次/秒 | 每秒产生逾 6 GiB 短期堆垃圾 |
| 256 KiB（32,768 词） | 0 词（0 B/s） | 25,000.0 MiB/s | 400,000 次/秒 | ETS 读迅速打满带宽与 GC CPU |

16 KiB 以上的高并发只读结构（路由表、Schema、证书包）存入 `persistent_term` 可消除每秒数 GiB 堆垃圾；但进程拿到的是字面量区裸指针，一旦该键后续被替换，仍攥着指针的进程就会成为全局扫描里的拷贝目标。

---

## 第 2 章 · `persistent_term` 写入、双轮 Thread Progress 屏障与 `put_new/2` 演进

### 2.1 `update_table_permission_mtx` 串行写锁与「唤醒整群」陷阱

全节点同一时刻仅一进程持有写权限（`erl_bif_persistent.c:198–200` `update_table_permission_mtx` + `updater_process`），竞争失败则挂入 `update_queue` 并 `erts_suspend()` 让出调度器 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)：

- **`get/0` 与 `info/0` 也抢写权限**：为在分片 Trap 遍历期间保一致视图，两者同样争写锁（借带析构函数的 `TrapData` Magic Binary 防中途被杀死锁），高频调 `info/0` 会与 `put/2` 互相阻塞。
- **「唤醒整群（Thundering Herd）」**：`release_update_permission()`（`erl_bif_persistent.c:1353–1363`）一次性 `erts_resume()` 唤醒全部等待进程（源码注 `Unleash the entire herd`），$`K`$ 个并发写者会放大为 $`O(K^2)`$ 次无谓调度与队列分配。

### 2.2 负载因子 50% 扩容、无墓碑双拷贝删除与 `fast_update_index` 原地快写

OTP 22.1+ 引入 `fast_update_index` 后，OTP 29.2 写路径分五条分支 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)：

1. **同值 `EQ` 幂等短路**：`EQ(ctx->term, old_term)` 相等直接释锁返 `ok`，零分配、零屏障、零 GC。
2. **`put_new/2` 防误覆写（OTP 28.4）**：键已存在且值不同则抛 `badarg` [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/persistent_term.erl)，堵死并发初始化重复覆写。
3. **原地快写（未 `MUST_GROW`）**：设 `info.copy_literals = 1` 经 `copy_shared_perform()` 将 `{Key, Value}` 写入新 `ErtsLiteralArea`，记入 `fast_update_index`/`fast_update_term` 免复制哈希表。
4. **倍增扩容与可让出 `copy_table()`**：命中 `MUST_GROW` 时倍增重哈希，`ITERATIONS_PER_RED = 32` 桶扣 1 归约，超时暂存上下文于带析构函数的 Magic Binary 并 `BIF_TRAP`（中途被杀由析构函数清场释锁）。
5. **无墓碑删除双拷贝**：线性探测无墓碑，`erase/1` 仅在 `!MUST_SHRINK` 且下一槽为 `NIL`（`is_erasable()`）时原地置空；否则先拷 `tmp_table`（`ERTS_ALC_T_PERSISTENT_TERM_TMP`）抹槽再重哈希进 `new_table`，单次碰撞删除遍历达 `3 * allocated` 槽。

复算脚本按 `erl_bif_persistent.c` 精确参数给出各规模表容量与 Trap 归约消耗：

| 已有条目数 `n` | 哈希表槽位数 `allocated` | 实际负载率 | 表本体内存 | 扩容重哈希迭代数（归约 / 时间片） | 碰撞删除双拷贝归约数 |
|---|---|---|---|---|---|
| 100 | 256 | 39.06% | 2.10 KiB | 384 次（12 归约 / 0.00 片） | 24 归约 |
| 1,000 | 2,048 | 48.83% | 16.10 KiB | 3,072 次（96 归约 / 0.02 片） | 192 归约 |
| 10,000 | 32,768 | 30.52% | 256.10 KiB | 49,152 次（1,536 归约 / 0.38 片） | 3,072 归约 |
| 50,000 | 131,072 | 38.15% | 1,024.10 KiB | 196,608 次（6,144 归约 / 1.54 片） | 12,288 归约 |

可见 `persistent_term` 面向「少量大表」而非「海量碎键」：5 万键时仅表本体就超 1 MiB、一次碰撞删除耗去逾 3 个完整时间片；把同类只读映射聚合成单键大 Map，既压缩表体积又减少屏障轮次。

### 2.3 双轮 Thread Progress 屏障：零读屏障为何在 ARM64 上也不读撕裂

`persistent_term_get()` 使用无屏障 `erts_atomic_read_nob()` 却能在弱内存序架构（如 ARM64）上避免读到半初始化字面量，全靠 `erl_bif_persistent.c:773–780` 与 `table_updater()`（`erl_bif_persistent.c:1173–1235`）的两轮 Thread Progress 纪元协议 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)[[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ThreadProgress.md)：

1. **第一轮屏障（发布前可见性同步）**：写进程构造完新 `ErtsLiteralArea`（及可能的 `new_table`）后，不立即写指针，而是调用 `erts_schedule_thr_prgr_later_op(table_updater, ...)` 并 `suspend_updater()` 挂起自己。待全部托管线程（所有普通调度器、Aux 与 I/O 线程）均经过一次带全屏障的安全点推进全局纪元后，Aux 线程回调 `table_updater()`。此时新字面量区字节在全部核缓存中已全局可见，`table_updater()` 原子写入 `set_bucket()` 或 `the_hash_table` 并调用 `release_update_permission(1)` 放行写进程与等待队列。任意核上的 `get/1` 无需读屏障即可读到一致对象，且连续多次写入保持全局顺序可见。
2. **第二轮屏障（释放前宽限期）**：切换指针瞬间，他核上在途 `get/1` 可能仍持有旧表或旧桶指针。`table_updater()` 将 `DeleteOp`（`DELETE_OP_TUPLE` 或 `DELETE_OP_TABLE`）按 FIFO 追加入 `delete_queue`，再调度 `erts_schedule_thr_prgr_later_cleanup_op(scheduled_deleter, ...)`。待第二轮 Thread Progress 纪元完成，所有旧读者已安全退出 BIF，`scheduled_deleter()` 才经 `list_to_delete()` 按提交顺序摘出到期项，释放旧表并调用 `delete_tuple()`。

![双轮线程进度屏障：无读锁发布与安全延迟回收](assets/15-persistent-term-atomics-literals/fig-03.svg)

这也打破了一项常见误解：即便存入的值只是单字原子、免于全局扫描，每一次非幂等 `put/2` 仍需抢单写锁并挂起等待一轮全局 Thread Progress（亚毫秒至数毫秒），把写吞吐自然封顶在每秒数千次；高频可变状态应直接交给 `atomics` 或 `counters`。

---

## 第 3 章 · `erts_literal_area_collector`：非立即数更新如何引爆全节点字面量扫描与 GC 风暴

### 3.1 `delete_tuple()` 的分水岭：`is_immed(tuple_val(term)[2])` 裁定生死

第二轮 Thread Progress 后，`scheduled_deleter()` 调用 `delete_tuple()`（`erl_bif_persistent.c:1292–1305`）分流旧字面量区：若 `is_immed(tuple_val(term)[2])` 为真（Atom、60-bit 小整数、本地 PID/Port、`[]`），进程堆上不存在指向该区的裸指针且 `Key` 与外层 2-元组从未暴露，`erts_release_literal_area()` 当场释放内存并清理键内 `off_heap` 引用，零扫描、零全局 GC（哪怕键是复杂元组） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)[[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c)。反之，任意 Tuple、非空 List、Map、Binary、Float、Bignum、Reference（含 `atomics`/`counters` 句柄）或 Fun 均走 `erts_queue_release_literals(NULL, area)`（`beam_bif_load.c:2341–2373`），挂入全局 FIFO 链表并向系统进程 `erts_literal_area_collector` 投递 `copy_literals` 消息 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)。

### 3.2 `erts_literal_area_collector` 状态机、迭代扫描与双层流控

`erts_literal_area_collector`（`erts_literal_area_collector.erl`）以系统进程常驻（崩溃即停机），空闲 60,000 ms 自动休眠，收到 `copy_literals` 后串行逐区推进（一次仅清 1 块区域，循环写 20 键即扫全节点 20 遍） [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_literal_area_collector.erl)：

1. **切区与屏障（`release_area_switch/0`）**：`beam_bif_load.c:1794–1955` 摘出队头区域原子发布至 `erts_copy_literal_area__`，过一轮 Thread Progress 让全节点拷贝路径（`copy.c:105`）停止将该区指针作为字面量传播。
2. **第一层流控：惰性迭代派发 `init`（`+zosrl`）**：OTP 28（PR `#9182`）将 `processes/0` 换为 `processes_iterator/0` 消除大列表分配 [[24]](https://github.com/erlang/otp/pull/9182)，按 `OReqLim`（默认 `2 * erts_no_schedulers`）滑动派发防信号洪泛。
3. **第二层流控：`MAX_GC_OUTSTND = 2` 双并发全扫限流**：回复 `need_gc`/`check_gc` 的进程受上限 2 限流，超额压入 `NeedGC` 栈排队，保护节点却把大量命中进程收窄成 2 路串行通道。
4. **块计数器归位释放**：全进程回复 `ok` 后翻转每核双槽 `block_ix`，等旧槽 `rla_bc` 计数归 1 才释放 `ErtsLiteralArea` 并拉取下一区域。

![字面量回收器状态机：迭代扫描与双并发全扫限流](assets/15-persistent-term-atomics-literals/fig-04.svg)

### 3.3 进程侧两段式响应：`handle_cla()`、`erts_garbage_collect_literals()` 与 `max_heap_size` 强杀边界

目标进程收到 `init` 后进入 `handle_cla()`（`erl_proc_sig_queue.c:8128–8343`） [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)：先扫排在该信号前的未读消息与堆片段，命中则现建 `new_message_buffer` 拷贝剥离（大邮箱插 `yield_marker` 切片）；再按 `ERTS_CLA_SCAN_WORDS_PER_RED = 512` 词/归约估算全堆词数 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/global.h)，超 4000 归约（约 15.6 MiB）直返 `check_gc`，否则线性扫描栈、年轻代、老年代、进程字典、`mbuf` 与 `arg_reg`，未命中返 `ok`，命中返 `need_gc`。

获得 2 并发槽后进入 `erts_garbage_collect_literals()`（`erl_gc.c:1144–1403`） [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)：先置 `F_NEED_FULLSWEEP` 强制 Fullsweep 清旧老年代（超大堆置 `F_DIRTY_CLA` 卸载至 Dirty CPU）；接着用 `new_heap_size + erts_next_heap_size(lit_size, 0)`（按整块字面量区大小而非局部子字段）校验 `max_heap_size`，超限直接 `erts_set_self_exiting(p, am_killed)` 批量强杀；通过后分配新老年代与等大 `temp_lit` 临时区做 `sys_memcpy` 供 Cheney GC 写 `MOVED` 标记，将存活子图搬入新老年代并递增迁出 `off_heap` 引用计数拼入 `MSO(p)`，休眠进程最后调用 `garbage_collect_hibernate(p, 0)` 重新压缩。

![非立即数替换时序：十万进程扫描与双并发全扫排队](assets/15-persistent-term-atomics-literals/fig-05.svg)

### 3.4 10 万与 50 万进程节点的全量扫描、拷贝与 GC 风暴算例

按 OTP 29.2 精确常数（`ERTS_CLA_SCAN_WORDS_PER_RED = 512`、`OSRL = 2 * schedulers`、`MAX_GC_OUTSTND = 2`），设连接进程平均总堆 2,048 词（16 KiB，单进程扫 4 归约），单回收器编排吞吐 200,000 进程/秒（5 us/进程），每命中进程 Fullsweep 加 128 KiB `temp_lit` 拷贝耗时 0.50 ms，复算脚本给出替换单个 128 KiB（16,384 词）复杂值的全节点代价：

| 节点规模与核数（`+zosrl`） | 持有旧引用比例（进程数） | 全量扫描词数与带宽 | 扫描总归约与编排耗时 | 2 并发 Fullsweep 耗时 | 单次替换总耗时 | 进程私有堆净增 RAM |
|---|---|---|---|---|---|---|
| 10 万进程 / 32 核（64） | 1.0%（1,000） | 204.8 M 词（1.53 GiB） | 400,000 归约 / 0.50 s | 0.25 s | 0.75 s | 0.12 GiB |
| 10 万进程 / 32 核（64） | 10.0%（10,000） | 204.8 M 词（1.53 GiB） | 400,000 归约 / 0.50 s | 2.50 s | 3.00 s | 1.22 GiB |
| 50 万进程 / 64 核（128） | 5.0%（25,000） | 1,024.0 M 词（7.63 GiB） | 2,000,000 归约 / 2.50 s | 6.25 s | 8.75 s | 3.05 GiB |
| 50 万进程 / 64 核（128） | 10.0%（50,000） | 1,024.0 M 词（7.63 GiB） | 2,000,000 归约 / 2.50 s | 12.50 s | 15.00 s | 6.10 GiB |

三条工程规则由此直接落地：热路径随用随 `get/1` 不存入长寿 State（把持有率压近 0% 可免去 6.10 GiB 拷贝与 12.50 s 排队）；高频热开关降格为原子或小整数走 `is_immed()` 快释；关联复杂配置打包单键一次替换，避免 N 轮全节点扫描。

---

## 第 4 章 · `atomics` 64-bit 原子数组与 `counters` 缓存行分片无锁原语

### 4.1 Magic Binary 宿主、自动 GC 生命周期与 60-bit 装箱边界

高频可变计数面临 64 核并发写入，单 `gen_server` 易堵邮箱，ETS 同热键仍争单桶锁，`persistent_term` 卡在单写锁与 Thread Progress。OTP 21.2 推出的 `atomics` 与 `counters` 共享四项基础设计 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_atomics.c)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_counters.c)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/atomics.erl)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/counters.erl)：

- **Magic Binary 宿主**：由 `erts_create_magic_binary_x(..., ERTS_ALC_T_ATOMICS, 0)` 分配堆外定长数组并挂入 `MSO(BIF_P)`，不绑属主进程，全节点引用归零自动 GC。
- **1-based 索引无锁校验**：下标 1..`Size`，仅校验 `is_internal_magic_ref()` 与 `--ix < len`。
- **静默 64-bit 补码回绕**：初值 0，溢出错位直接硬件回绕，不抛异常、不升格 Bignum。
- **60-bit 小整数装箱边界（`IS_SSMALL`）**：`bld_atomic()` / `bld_counter()` 在有符号 `[-2^59, 2^59 - 1]` 内返零分配立即数 `make_small(val)`，超限才经 `HAlloc()` 装箱 2 词 Bignum。

### 4.2 `atomics`：紧凑 8 字节布局、全屏障强序与伪共享隐患

`atomics` 面向顺序一致性、无符号 64-bit 或 CAS 场景 [[19]](https://www.erlang.org/doc/apps/erts/atomics.html)。`AtomicsRef`（`erl_bif_atomics.c:42–47`）头 16 B 后接紧凑 `cnt * 8` B 数组，`put`/`get`/`add`/`add_get`/`exchange`/`compare_exchange` 全部调用全内存屏障 `_mb` 变体保证严格顺序一致性；`compare_exchange/4` 失配返现值免二次读 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_atomics.c)。按默认 64 B 缓存行（`ASSUMED_CACHE_LINE_SIZE = 64` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h)），8 个相邻槽挤在同一缓存行易引发 MESI 伪共享乒乓；既要 CAS 又防伪共享时按步长 8 取槽（索引 1、9、17…）隔离。

### 4.3 `counters` 双模式解剖：每调度器缓存行矩阵与 `put/3` 的反直觉代价

`counters:new(Size, Opts)`（`counters.erl:100–111`）在 `[]`/`[atomics]` 下复用有符号 `atomics`；`[write_concurrency]` 分配 `CountersRef` 缓存行矩阵（`erl_bif_counters.c:50–236`），定义 `ATOMICS_PER_COUNTER = erts_no_schedulers + 1`、`ATOMICS_PER_CACHE_LINE = 8`，槽位映射到 `ui = (ix / 8) * (N + 1) + sched_ix`、`vi = ix % 8` [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_counters.c)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/counters.erl)[[20]](https://www.erlang.org/doc/apps/erts/counters.html)：

1. **按核切行 + 每 8 逻辑槽共享行**：`sched_ix = 1..N` 归各普通核独占（零伪共享），`sched_ix = 0` 为基准槽；同核写同组 8 槽命中同一 L1 缓存行且内存分摊为八分之一。
2. **`add/3` 绕过硬件原子 RMW**：仅由单普通调度器写入独占行（`ASSERT(!ERTS_SCHEDULER_IS_DIRTY(esdp))`），用无屏障 `read_nob` + `set_nob` 省掉 `LOCK XADD`，常驻本核 L1 缓存。
3. **`get/2` 跨行求和弱序**：步长 64 B 扫 `N + 1` 行累加，无快照锁，并发多键读可观测先后倒置，但永不丢增量。
4. **`put/3` 反直觉慢路径**：不可改他核行，先扫 `1..N` 行求和为 `acc` 再把 `val - acc` 写入 0 号基准槽，代价高于 `get/2` 且并发 `put/3` 互相覆写 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/counters.erl)。

![原子数组与分片计数器：紧凑八字节与缓存行矩阵](assets/15-persistent-term-atomics-literals/fig-06.svg)

### 4.4 内存占用、64 核吞吐量化对照与全局共享原语选型

按 64-bit 非调试构建公式（`AtomicsRef` `16 + 8 * cnt` B、`CountersRef` `8 + (scheds + 1) * ceil(cnt / 8) * 64` B）精确核算：

| 逻辑计数器数 `cnt` | `atomics` 字节数 | 8 核 `counters(wc)`（缓存行数 / 倍数） | 32 核 `counters(wc)`（缓存行数 / 倍数） | 64 核 `counters(wc)`（缓存行数 / 倍数） |
|---|---|---|---|---|
| 1 | 24 B | 584 B（9 行 / 24.33x） | 2,120 B（33 行 / 88.33x） | 4,168 B（65 行 / 173.67x） |
| 8 | 80 B | 584 B（9 行 / 7.30x） | 2,120 B（33 行 / 26.50x） | 4,168 B（65 行 / 52.10x） |
| 64 | 528 B | 4,616 B（72 行 / 8.74x） | 16,904 B（264 行 / 32.02x） | 33,288 B（520 行 / 63.05x） |
| 1,024 | 8,208 B | 73,736 B（1,152 行 / 8.98x） | 270,344 B（4,224 行 / 32.94x） | 532,488 B（8,320 行 / 64.87x） |

64 核下 1 至 8 个分片计数器占用完全相同的 4,168 B，将同类指标按 8 的倍数打包进单组 `counters_ref()` 并经 `persistent_term:put_new/2` 发布，可省去 8 倍空间与额外句柄查找。再按硬件缓存行争用模型（本地无屏障 BIF 25 ns = 40.0 M ops/s；同槽 `LOCK XADD` 1/8/32/64 核分别 30/65/85/100 ns；`get/2` 每跨核行 20 ns）对照吞吐：

| 并发核心数 | `atomics` 同槽 `add/3` 吞吐 | `counters(wc)` 同槽 `add/3` 吞吐 | 分片写吞吐倍比 | `counters(wc)` 单次 `get/2` 耗时 |
|---|---|---|---|---|
| 1 核 | 33.33 M ops/s | 40.0 M ops/s | 1.2x | 0.04 us（2 行） |
| 8 核 | 15.38 M ops/s | 320.0 M ops/s | 20.8x | 0.18 us（9 行） |
| 32 核 | 11.76 M ops/s | 1,280.0 M ops/s | 108.8x | 0.66 us（33 行） |
| 64 核 | 10.00 M ops/s | 2,560.0 M ops/s | 256.0x | 1.30 us（65 行） |

超 8 核后 `atomics` 单槽吞吐因跨核缓存行乒乓倒退至 10.00 M ops/s，而 `counters [write_concurrency]` 线性扩展至 2,560.0 M ops/s（256.0 倍），低频拉取一次仅 1.30 us。结合横向矩阵与决策树即可完成全局共享原语分流：

![四类共享原语横向对比：读写拷贝、内存与一致性](assets/15-persistent-term-atomics-literals/fig-07.svg)

![全局状态选型树：按读写比、数据类型与容忍度分流](assets/15-persistent-term-atomics-literals/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：高频写风暴、魔术引用早释与跨字面量区悬空指针

以下三起公开事故核自一手 GitHub Issue 与 Erlang/OTP 修复 PR，分别覆盖启动期重复改写、魔术引用早释与跨字面量区释放后读取；末节给出明确声明的示意算例。

### 5.1 【公开事故】EMQX 5.10.3 启动期重复改写 `persistent_term` 引发 996 次全局重写与启动超时（`emqx/emqx#20477`，2026）

- **现象与一手证据**：2026 年 12 月 `emqx/emqx#20477` 报告，一台生产单节点 EMQX Enterprise 5.10.3（OTP 27 / ERTS 15.2.7.1，8 逻辑 CPU / 约 30 GiB RAM）连续三次重启失败 [[25]](https://github.com/emqx/emqx/issues/20477)。监听器开启后，`emqx_bridge_app:start/2` 同步调用本地 `resource_metrics` 进程创建 Kafka Producer 指标触发 5 秒 `gen_server:call` 超时，致整节点中止退出：

```text
failed_to_start_app, app: emqx_bridge
{timeout,{gen_server,call,
    [resource_metrics,
     {create_metrics,
      <<"action:kafka_producer:<action>:connector:kafka_producer:<connector>">>,
      [...],[matched]}]}}
```

故障前 6 天配置导出包含 99 个 Kafka Producer 动作、896 个 Kafka Consumer 源与 144 条规则。

- **机制根因与实测**：连接器启动已初始化通道指标，但 `emqx_bridge_v2:load_bridges/1` 并发加载集成时仍逐个向单 `resource_metrics` 进程发 `create_metrics/1`，导致 `{emqx_metrics_worker, resource_metrics}` 这一复杂 `persistent_term` 映射被反复重写 996 次，每次均等待 Thread Progress 并把旧区推进全节点字面量扫描。8 调度器实验室对照（100 Producer 动作 + 896 Consumer 源 + 144 规则，4 轮交替采样）将路径改为 `emqx_resource:ensure_metrics/1` 后结果如下 [[25]](https://github.com/emqx/emqx/issues/20477)：

| 实测指标 | 原 `create_metrics/1` 路径 | 修复后 `ensure_metrics/1` 路径 | 改善幅度 |
|---|---|---|---|
| 启动期资源指标键写入次数 | 996 次 | 0 次 | 减少 100% |
| `emqx_bridge_app:start/2` 中位耗时 | 932.5 ms | 9.4 ms | 提速 99.2 倍 |
| 节点就绪中位时间 | 5.49 s | 4.85 s | 缩短 0.64 s |

2026 年 9 月 EMQX 曾提出 `emqx/emqx#18865`（未合入关闭），拟将限流组注册与桶写入合并为单次 `persistent_term` 写以消除二次覆写引发的全局字面量扫描 [[26]](https://github.com/emqx/emqx/pull/18865)；最终合入的 `#18809` 改以创建时写入两个独立新键（新键插入不触发字面量 GC）化解该问题。启动与注册路径聚合单写、配合 OTP 28.4 `put_new/2` 判重，可从源头堵住重复重写风暴。

### 5.2 【公开事故】Erlang/OTP 共享拷贝与压缩 ETS 漏计魔术引用致 `atomics`/`counters` 提前回收（`erlang/otp#5271` & `#7444`，2021–2023）

- **现象与一手证据**：2021 年 `erlang/otp#5271` 报告在 OTP 24.0–24.1 中，监督树初始化期间将 `atomics:new/2` 存入 `persistent_term` 后引用竟提前失效报 `badarg` [[27]](https://github.com/erlang/otp/issues/5271)。Sverker Eriksson 在修复 PR `#5273` 中给出四行复现 [[28]](https://github.com/erlang/otp/pull/5273)：

```erlang
MRef = atomics:new(10, []),
persistent_term:put(key, {MRef, MRef}),
%% 创建进程 GC 回收局部 MRef 后
{BrokenMRef, BrokenMRef} = persistent_term:get(key).
```

2023 年 `erlang/otp#7444` 再次在 ERTS 13.2.2 复现同源缺陷：把 `counters:new(2, [])` 存入 `[set, compressed]` ETS 表后，取出的句柄调用 `counters:info/1` 即抛 `bad argument (invalid atomics reference)` [[29]](https://github.com/erlang/otp/issues/7444)。

- **根因与修复**：`#5271` 源于 `erl_bif_persistent.c:757` 调用的 `copy_shared_perform()` 对同一 Magic Reference 在源 term 中出现多次时复用拷贝却漏增 `ErtsMagicBinary` 引用计数，导致创建者 GC 后底层内存提前释放（PR `#5273` 于 OTP 24.2 修复并补 `erts_debug:copy_shared/2` 回归测试 [[28]](https://github.com/erlang/otp/pull/5273)）；`#7444` 源于压缩 ETS 序列化路径同样漏计魔术引用（PR `#7458` 于 OTP 24.3.4 / 25.3.2 / 26.1 修复）。大版本升级前应对「`persistent_term`/压缩 ETS 存共享魔术引用 + 创建者 GC」做冒烟验证。

### 5.3 【公开事故】Erlang/OTP `persistent_term:put/2` 存入跨字面量区 Sub-binary 触发释放后读取（`erlang/otp#12432`，2026）

- **现象与一手证据**：2026 年 12 月 16 日 `erlang/otp#12432` 披露，当持久项 A 存有 4,096 B Refc Binary，进程用 `binary:part(persistent_term:get(A), ...)` 切出 Sub-binary 存入持久项 B，待擦除/替换 A（或该 Sub-binary 切自被 `code:purge/1` 的模块常量池）后，读 `persistent_term:get(B)` 会返回已被释放复用的脏内存；存入前调用 `binary:copy/1` 的 20 轮对照全部完好 [[30]](https://github.com/erlang/otp/issues/12432)。
- **根因与修复**：`put_common()` 虽置 `info.copy_literals = 1` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)，但 `copy_shared_perform()` 在处理指向另一字面量区 Refc Binary 的 Sub-binary 时漏走 `BIN_REF_SUBTAG` 引用计数递增分支，使 B 持有 A 底层 `Binary` 视图却未计引用。A 释放时 `erts_release_literal_area()` 归零释放缓冲区，B 沦为释放后读取（Use-After-Free）。John Högberg 于 2026 年 12 月 18 日通过 PR `#12434` 修复该边界缺陷 [[30]](https://github.com/erlang/otp/issues/12432)。在旧版 OTP 上，将外部切片 Sub-binary 写入 `persistent_term` 前显式 `binary:copy/1` 既规避该缺陷，也防小切片长期钉死大父二进制。

### 5.4 【示意】64 核 50 万长连接网关每 10 秒刷新 128 KiB 路由表引爆字面量 GC 积压与分片计数器治理算例

以下为按机制构造的示意场景，数字为算例（不含真实企业，全部数值由复算脚本按 OTP 29.2 参数生成）。

- **场景设定**：64 核、500,000 长连接网关，连接平均总堆 2,048 词（16 KiB，4 归约/扫描），`+zosrl = 128`。路由协程每 10 s `persistent_term:put(routes, Map)` 刷新 128 KiB Map，5.0% 连接（25,000 个）将路由缓存于 State；同时每秒 2,000,000 消息各更新 4 个协议计数（8,000,000 写/秒）。
- **刷新占空比与无界积压**：每 10 s 刷新扫描 1,024.0 M 词（7.63 GiB）、2,000,000 归约，回收器编排耗时 2.50 s；25,000 命中连接受 `MAX_GC_OUTSTND = 2` 排队（0.50 ms/进程）耗时 6.25 s 且私堆净增 3.05 GiB；单次总耗时 8.75 s，占满 10 s 周期的 87.5%。若拆成 4 个独立键每 10 s 逐一写入，单轮串行拉长至 35.0 s，回收队列每分钟净增 17.14 块滞留 128 KiB 字面量区；1 GiB `+MIscs` 仅能装 8,192 块，持续积压叠加私堆扩张终致 `literal_alloc` 硬崩或 OOM。
- **三分架构解耦**：10 s 动态路由迁入分键 `{read_concurrency, true}` ETS 表，切断每 10 s 全量扫描与 3.05 GiB 拷贝；维护开关留 `persistent_term` 仅存原子走 `is_immed()` 快释；4 个协议计数打包进单组 `counters:new(8, [write_concurrency])`（仅占 4,168 B，对比 4 槽 `atomics` 的 48 B 仅多 4 KiB），经 `put_new/2` 一次发布。8,000,000 写/秒仅占 64 核 2,560.0 M ops/s 上限的 0.31%，每秒 4 次 `get/2` 合计仅 5.20 us。

![字面量更新爆炸半径：五十万连接全扫与计数解耦](assets/15-persistent-term-atomics-literals/fig-09.svg)

---

## 第 6 章 · Runbook：`persistent_term`、字面量区与无锁计数器生产治理清单

- [ ] **巡检 `persistent_term` 条目数与内存水位**：定期采集 `persistent_term:info()` 读取 `count` 与 `memory`。稳态保持 `count < 2,000`（表本体低于 64 KiB）且 `memory` 低于 `+MIscs`（默认 1,024 MiB）的 50%；持续增长优先查动态拼键泄漏或回收队列积压。
- [ ] **监控 `erts_literal_area_collector` 活跃度与邮箱深度**：经 `erlang:processes_iterator/0` 定位初始调用为 `erts_literal_area_collector:start/0` 的系统进程，采样 `status`、`message_queue_len` 与 `reductions`。稳态应为 `message_queue_len == 0` 且休眠/等待；若 `reductions` 持续飙高或邮箱大于 2，排查高频复杂 `put/2` 或反复 `code:purge/1`。
- [ ] **拦截稳态期非立即数 `put/2` 与 `erase/1`**：在诊断窗口用 `recon_trace:calls({persistent_term, put, 2}, 100)` 与 `erase/1` 采样 5 分钟。稳态期每分钟超过 1 次非立即数写入即迁往 ETS 或改为原子/小整数；并发初始化统一改用 OTP 28.4 `put_new/2` 或单进程串行写入。
- [ ] **审计长寿进程是否缓存可变 `persistent_term` 返回值**：评审 `gen_server`、`gen_statem` 与连接进程 State，确保对可能更新的键坚持「随用随 `get/1`、不入 State、不塞长邮箱」，将全局扫描时的持有命中率压近 0%。
- [ ] **核查 `max_heap_size` 与巨型 `persistent_term` 叠加杀进程边界**：清查配置了 `max_heap_size` 的工作进程是否读取逼近或超其限额的 `persistent_term`。`erl_gc.c` 按整块字面量区尺寸预检并直接强杀命中进程；超大只读表需承诺永不替换或改分键 ETS。
- [ ] **评估 `+MIscs` 虚拟超级载体容量与 `literal_alloc` 使用率**：通过 `erlang:system_info({allocator, literal_alloc})` 或 `recon_alloc:usage(literal_alloc)` 检查占比。模块常量加 `persistent_term`（含双倍更新过渡期）超 512 MiB 时提前在 `vm.args` 设 `+MIscs 2048` 或更高，并确认容器 `ulimit -v` 为 `unlimited`。
- [ ] **批量配置合并单键与低峰发布护栏**：同步发布的关联配置封装为单个版本化 Map 或 Tuple 经 1 次 `put/2` 原子切换，杜绝循环写触发 N 轮全节点扫描；10 万+ 进程节点在业务低谷变更并观察 30 秒 `long_gc` 与调度器利用率。
- [ ] **写入 Sub-binary 前显式 `binary:copy/1` 脱钩**：将网络包、解析缓冲或另一 `persistent_term` 切片存入 `persistent_term` 前统一执行 `binary:copy/1`，规避未含 `#12434` 修复版本的跨区释放后读取，同时避免小切片钉死大父 Refc Binary。
- [ ] **按 8 槽打包合并 `counters [write_concurrency]` 并固化句柄**：审计全部 `counters:new/2`，把同模块高频指标按 8 的倍数合并进单组 `counters_ref()`（64 核上 1–8 槽同占 4,168 B），启动期经 `persistent_term:put_new/2` 发布供全节点零拷贝复用。
- [ ] **排查 `counters:put/3` 误用与 `atomics` 伪共享热点**：高频直接覆写或强序读改回 `atomics`；多核高频并发写不同索引的 `atomics` 热数组排查相邻槽挤占同 64 B 缓存行的伪共享，必要时按步长 8 间隔分槽并用 `perf c2c`/`msacc` 验证。
- [ ] **核对 60-bit 小整数装箱边界与 64-bit 回绕语义**：读密集型 `atomics`/`counters` 数值尽量留在 `[-2^59, 2^59 - 1]` 维持零堆分配立即数返回；长期单调累加逼近 `2^63 - 1` 的指标在采集端按模 64-bit 差值处理或用无符号 `atomics`。
- [ ] **审慎调整 `+zosrl` 与大版本升级魔术引用冒烟测试**：仅在 10 万+ 进程节点实证扫描过慢且核余量充足时微调 `+zosrl`（默认 `2 * schedulers`），防信号洪泛抬升尾延迟；升级 OTP 前必跑「`persistent_term`/压缩 ETS 存共享 `atomics`/`counters` 句柄 + 创建者 GC」用例防 `#5271`/`#7444` 类回归。

---

## 延伸阅读

- 本书相邻篇：[ERL-01 Eterm 位标记与全局 Atom 表](./01-eterm-tagging-box-atoms.md)、[ERL-02 Binary 四种表示与 Refc 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)、[ERL-12 每进程分代复制 GC 与 MSO](./12-per-process-gc-generational-mso.md)、[ERL-13 erts_alloc 分配器与载体迁移](./13-erts-alloc-carriers-fragmentation.md)、[ERL-14 ETS 并发存储引擎与去中心化计数](./14-ets-concurrency-tables-decentralized.md)、[ERL-19 热代码升级、Purge 与模块字面量清理](./19-code-loading-hot-upgrade-purge.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（`sync.Map`、`atomic` 与无锁读路径）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（`ArcSwap`、`Ordering` 内存序与缓存行填充）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（永生对象与无 GIL 引用计数）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（线上运行时内存与 GC 治理）。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_bif_persistent.c` — Open-Addressing HashTable, Double Thread Progress & `delete_tuple` (OTP 29.2, 2018–2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_persistent.c)

[2] Erlang/OTP Team. `erts/preloaded/src/persistent_term.erl` — `persistent_term` API, `put_new/2` & Best Practices (OTP 29.2, 2018–2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/persistent_term.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/persistent_term.erl)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_global_literals.c` — Global Constant Literal Bump Allocator (OTP 29.2, 2020–2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c)

[4] Erlang/OTP Team. `erts/preloaded/src/erts_literal_area_collector.erl` — System Collector Process, `MAX_GC_OUTSTND = 2` & `processes_iterator/0` (OTP 29.2, 2016–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_literal_area_collector.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_literal_area_collector.erl)

[5] Erlang/OTP Team. `erts/emulator/beam/beam_bif_load.c` — `erts_check_copy_literals_gc_need`, `release_area_switch` & `erts_queue_release_literals` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)

[6] Erlang/OTP Team. `erts/emulator/beam/beam_load.c` — `erts_release_literal_area` Off-Heap Cleanup (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_gc.c` — `erts_garbage_collect_literals`, `temp_lit` Copy & `max_heap_size` Check (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_proc_sig_queue.c` — `handle_cla` Mailbox Literal Scan & Copy (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)

[9] Erlang/OTP Team. `erts/emulator/beam/erl_bif_atomics.c` — `AtomicsRef`, Full Barriers & `IS_SSMALL` Boxing (OTP 29.2, 2018–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_atomics.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_atomics.c)

[10] Erlang/OTP Team. `erts/emulator/beam/erl_bif_counters.c` — `CountersRef` Cache-Line Sharded Matrix Implementation (OTP 29.2, 2018–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_counters.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_counters.c)

[11] Erlang/OTP Team. `erts/preloaded/src/atomics.erl` — `atomics` Module Semantics & 64-bit Wrap-Around (OTP 29.2, 2018–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/atomics.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/atomics.erl)

[12] Erlang/OTP Team. `erts/preloaded/src/counters.erl` — `counters` Dual-Mode API & `put/3` Cost Note (OTP 29.2, 2018–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/counters.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/counters.erl)

[13] Erlang/OTP Team. `erts/emulator/beam/erl_alloc.h` — `ERTS_CACHE_LINE_SIZE` & `erts_is_in_literal_range` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h)

[14] Erlang/OTP Team. `erts/emulator/beam/erl_term.h` — `TAG_LITERAL_PTR` & Immediate Tagging (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)

[15] Erlang/OTP Team. `erts/emulator/beam/global.h` — `ErtsLiteralArea` & `ERTS_CLA_SCAN_WORDS_PER_RED = 512` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/global.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/global.h)

[16] Lukas Larsson / Erlang/OTP Team. Erlang Garbage Collector — Literals Super Carrier & Tagging (OTP 29.2, 2016–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/GarbageCollection.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/GarbageCollection.md)

[17] Rickard Green / Erlang/OTP Team. Thread Progress — Global Epoch Reclamation (OTP 29.2, 2013–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ThreadProgress.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/ThreadProgress.md)

[18] Erlang/OTP Team. `persistent_term` Module Reference Documentation (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/persistent_term.html](https://www.erlang.org/doc/apps/erts/persistent_term.html)

[19] Erlang/OTP Team. `atomics` Module Reference Documentation (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/atomics.html](https://www.erlang.org/doc/apps/erts/atomics.html)

[20] Erlang/OTP Team. `counters` Module Reference Documentation (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/counters.html](https://www.erlang.org/doc/apps/erts/counters.html)

[21] Erlang/OTP Team. `erts_alloc` — `literal_alloc` & `+MIscs` Super Carrier Size Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erts_alloc.html](https://www.erlang.org/doc/apps/erts/erts_alloc.html)

[22] Discord. `fastglobal` — Fast No-Copy Globals for Elixir & Erlang via Dynamic Modules (2017) [https://github.com/discord/fastglobal](https://github.com/discord/fastglobal)

[23] Erlang/OTP Issue #7542. `literal_alloc` super carrier size defaults to a fairly low number (`+MIscs 1024`) (2023) [https://github.com/erlang/otp/issues/7542](https://github.com/erlang/otp/issues/7542)

[24] Erlang/OTP PR #9182. `erts`: Use `processes_iterator/0, processes_next/1` in system collectors (2024–2025) [https://github.com/erlang/otp/pull/9182](https://github.com/erlang/otp/pull/9182)

[25] EMQX Issue #20477. EMQX 5.10.3 can fail to start while `emqx_bridge` re-creates metrics for existing Kafka channels (2026) [https://github.com/emqx/emqx/issues/20477](https://github.com/emqx/emqx/issues/20477)

[26] EMQX PR #18865. `refactor(limiter)`: register a group and its buckets in one `persistent_term` write (2026) [https://github.com/emqx/emqx/pull/18865](https://github.com/emqx/emqx/pull/18865)

[27] Erlang/OTP Issue #5271. `atomics` reference becomes invalid if kept in `persistent_term` (2021) [https://github.com/erlang/otp/issues/5271](https://github.com/erlang/otp/issues/5271)

[28] Sverker Eriksson / Erlang/OTP PR #5273. Fix share-preserve-copy of shared magic ref (`copy_shared_perform`, OTP 24.2) (2021) [https://github.com/erlang/otp/pull/5273](https://github.com/erlang/otp/pull/5273)

[29] Erlang/OTP Issue #7444. Storing an `atomics` / `counters` value in a compressed ETS table allows premature GC (2023) [https://github.com/erlang/otp/issues/7444](https://github.com/erlang/otp/issues/7444)

[30] Erlang/OTP Issue #12432. `persistent_term:put/2` stores a sub-binary of a literal binary without a reference to it (fixed in PR #12434) (2026) [https://github.com/erlang/otp/issues/12432](https://github.com/erlang/otp/issues/12432)

---

上一篇：[ERL-14｜并发存储与内存回收｜ETS 并发存储引擎：哈希/有序树、write_concurrency 与去中心化计数](./14-ets-concurrency-tables-decentralized.md) · [目录](./README.md) · 下一篇：[ERL-16｜OTP 容错与热代码演化｜Link、Monitor、Exit 信号传播与 trap_exit 语义不变量](./16-links-monitors-exit-signals.md)
