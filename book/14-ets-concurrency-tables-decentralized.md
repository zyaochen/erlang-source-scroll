# ERL-14｜并发存储与内存回收｜ETS 并发存储引擎：哈希/有序树、write_concurrency 与去中心化计数

> **一句话**：ETS 以独立堆外空间与边界拷贝守住每进程无停顿 GC 的隔离红线，再通过分段线性哈希、自适应 64–8,192 动态锁数组、CA-Tree 路由分裂与每调度器分片计数 `ErtsFlxCtr`，把共享可变状态的锁争用和缓存行乒乓拆解至多核可扩展粒度。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的 ETS 存储引擎解剖到 C 结构体、位掩码、锁状态机与复算脚本层级，定量回答大对象与模块字面量的精确拷贝边界、`write_concurrency: auto` 的 +100/-1 锁伸缩律、CA-Tree 有序树的 +250/-1/-500 冲突自适应、以及 `read_concurrency` 与 `decentralized_counters` 的高核收益与反噬条件。源码核对于 OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（独立堆外与精确拷贝边界）**：ETS 节点由 `ets_alloc` 分配为独立 `DbTerm` 连续块，游离于进程堆外以保全每进程 Cheney GC 的无全局停顿不变量 [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.h)[[24]](https://github.com/happi/theBeamBook)。写入调用 `size_object(Term)`（`litopt = NULL`），仅立即数与 `ERTS_GLOBAL_LIT_EMPTY_TUPLE`（`{}`）零拷贝；模块字面量因 ETS 不参与模块 Purge 扫描仍会完整复制到表内 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.c)[[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/copy.c)。唯独超过 64 B（`ERL_ONHEAP_BINARY_LIMIT`）的 Refc Binary 只拷贝 `ERL_REFC_BITS_SIZE = 8` 词（64 B）并递增原子引用计数，64 KiB 载荷复制量压缩 744.7 倍 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)。
- **结论 2（双层锁与 `write_concurrency: auto` 动态锁桶）**：开启细粒度写并发后，外层表锁升级为读偏向锁，单记录写入（`LCK_WRITE_REC`）对外层仅取读锁，再按 `hval & (nlocks - 1)` 争抢内层桶锁 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.c)。OTP 25 引入的 `{write_concurrency, auto}`（PR `#5208`）把哈希锁数从固定 64 扩展为 64–8,192 动态伸缩 [[26]](https://github.com/erlang/otp/pull/5208)。64 核并发写入均匀键时，碰撞率从固定 64 锁的 62.92% 压至 4,096 锁的 1.53%（降 41.2 倍）。
- **结论 3（`ordered_set` 借 CA-Tree 突破单锁与静态栈天花板）**：未开写并发的 `ordered_set` 为单读写锁 AVL 树且并发读争抢 `is_stack_busy` [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree.h)[[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree.c)。OTP 22 起，`ordered_set` 配 `{write_concurrency, true | auto}` 自动启用 `DbTableCATree`：路由层无锁下行，叶子 `BaseNode` 按 +250/-1 与 1/512 概率 -500 重力自动分裂合并（上限 16 层、65,536 锁），旧节点交 Thread Progress 延迟释放；双核 4 进程插入 1,000 万项耗时 1.67 s，较旧版 6.38 s 提速 3.83 倍 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_catree.c)[[21]](https://www.erlang.org/blog/the-new-scalable-ets-ordered_set/)。
- **结论 4（去中心化计数 `ErtsFlxCtr` 的吞吐红利与快照税）**：`{decentralized_counters, true}`（`auto` 与 `ordered_set + true` 默认开启）按 64 B 缓存行分片记录项数与内存，消除 64 核增删的单行乒乓 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_flxctr.h)[[22]](https://www.erlang.org/blog/scalable-ets-counters/)。代价是单表固定占 $`16 + 64 \times (G + 2)`$ B（64 核默认 `+dcg 64` 占 4,240 B，万表 40.44 MiB），且 `ets:info(T, size | memory)` 需 CAS 换表并经 `BIF_TRAP` 等待 Thread Progress 纪元汇总 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_flxctr.c)。
- **结论 5（读偏向锁的交替陷阱与共享 CPU 停顿）**：`{read_concurrency, true}` 按 Reader Group（上限 64）分配 64 B 读者计数行，读突发下消除缓存行竞争，但写锁需遍历全部读者组 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/include/internal/ethr_mutex.h)[[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/ets.erl)。2026 年 `erlang/otp#12364` 在 4 vCPU 共享宿主上复现混合读写 ETS 表开启读偏向锁后，`+S 32:4` 吞吐由 2.62 亿次跌至 130 万–190 万次并出现十余秒级停顿 [[30]](https://github.com/erlang/otp/issues/12364)。

全篇从结构（`DbTerm`、分段桶、CA-Tree、读者组、`ErtsFlxCtr`）、时序（单桶分裂、`safe_fixtable` 伪删除、双数组快照、`heir` 移交）、成本（拷贝带宽、锁碰撞、内存护栏）与演进（R11B 至 OTP 29.2 四代架构）四维展开。

![ETS 并发演进：从单表锁到自适应锁与分片计数](assets/14-ets-concurrency-tables-decentralized/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 大对象放 ETS 为何耗 CPU？属主崩溃如何保表？ | `DbTerm` 扁平拷贝、Refc Binary 8 词、`heir` | `ets:info/2`、`ets:give_away/3` |
| 第 2 章 | 哈希扩缩容为何无停顿？`auto` 何时增减锁？ | `FIRST_SEGSZ=256`、`pseudo_deleted`、`lck_stat` | `ets:info(T, fixed)`、`lcnt` |
| 第 3 章 | `ordered_set` 凭什么突破多核写瓶颈？ | `DbTableCATree`、+250/-1/-500 重力、延迟释放 | `msacc`、`ets:info/2` |
| 第 4 章 | 读偏向锁与分片计数何时反噬吞吐或内存？ | `FREQUENT_READ`、`ErtsFlxCtr` 快照、`+dcg`/`+zebwt` | `recon`、`erlang:system_info` |
| 第 5 章 | 拷贝放大、GC 越界与自旋停顿如何酿成事故？ | Discord (2017)、OTP `#7683/#7712`、`#12364` | `lcnt:conflicts/1`、`msacc` |
| 第 6 章 | 生产如何按量化红线审计 ETS 并发与内存？ | 12 项覆盖拷贝、锁桶、计数税与所有权的核查清单 | `ets:all/0`、`recon_alloc` |

---

## 第 1 章 · ETS 独立堆外空间、拷贝隔离与所有权迁移

### 1.1 为什么 ETS 游离于进程堆之外

BEAM 用 Share-Nothing 换来每进程独立 Cheney 复制 GC（见 ERL-12），但高频共享状态若塞进单个 `gen_server` 会在邮箱串行；若允许进程直指同一可变堆块，任一进程 GC 写入转发标记就会踩坏全局数据。ETS 的解法是由专用分配器 `ets_alloc`（见 ERL-13）管理独立堆外空间，`union db_table`（`erl_db.h:90-97`）统一承载 `DbTableCommon`、`DbTableHash`、`DbTableTree` 与 `DbTableCATree` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.h)。`DbTableCommon`（`erl_db_util.h:317-354`）集中存放 `refc`、`fix_count`、外层 `rwlock`、`fixlock`、`owner`、`heir`、`heir_started_interval`、虚函数表 `meth` 与内置 2 槽 `ErtsFlxCtr counters`（0 号项数 `nitems`、1 号字节 `mem`）。

这套隔离依赖「跨边界深拷贝不变量」：写入把项图复制到 `ets_alloc`，读出再复制到调用进程堆，表与进程堆互不持有可变裸指针 [[18]](https://www.erlang.org/doc/apps/stdlib/ets.html)[[20]](https://www.erlang.org/doc/system/commoncaveats.html)。一旦某路径漏拷，进程 GC 的转发标记就会污染表内存（见 5.2 节）；且因为 ETS 不受 GC 回收，忘清理过期键的表会持续吞噬节点内存，是《Erlang in Anger》警示的高发泄漏源 [[25]](https://www.erlang-in-anger.com/)。

### 1.2 `DbTerm` 内存剖面、精确拷贝边界与原地更新快路径

每条 ETS 记录封装在 `DbTerm`（`erl_db_util.h:68-82`）：2 词头部（`first_oh` 堆外对象链与总词数 `size`）紧接扁平 `Eterm tpl[]`。64-bit 平台上，`HashDbTerm` 前置 `next` 与 `hvalue:63/pseudo_deleted:1` 共 4 词（32 B）固定头；`TreeDbTerm` 前置 `left`、`right`、`balance` 共 5 词（40 B）固定头 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.h)[[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree.h)。

写入路径 `db_store_term()`（`erl_db_util.c:3559-3623`）逐元素计算 `size_object()`（目数 ≤ 8 复用栈数组 `elem_sizes_dflt[8]`），一次性向 `ets_alloc` 申请连续块（覆盖旧记录若等长则原地复用），将顶层元组头放在 `tpl[0..arity]` 后按元素下标顺序紧排子项图 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.c)。扁平排布带来两项读优化：

1. **整条读走 `copy_shallow()` 线性重定位**：`db_copy_object_from_ets()` 无需递归遍历，直接沿连续词数组扫描复制并对盒装/列表指针加固定字节偏移 `offs = (hp - tp) * sizeof(Eterm)`（`copy.c:1936-2014`） [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/copy.c)。
2. **单字段读 `ets:lookup_element/3` 走 $`O(1)`$ 指针减法**：`db_element_size()`（`erl_db_util.c:3806-3836`）只需用下一非零长元素起点减当前起点即得精确词数，跳过全图求长且只拷贝目标字段。

```c
/* erts/emulator/beam/copy.c:1946-1992 (OTP 29.2, copy_shallow_x 摘录) */
const Sint offs = (hp - tp) * sizeof(Eterm);
while (sz--) {
    Eterm val = *tp++;
    if (primary_tag(val) == TAG_PRIMARY_IMMED1) *hp++ = val;
    else if (primary_tag(val) == TAG_PRIMARY_LIST || primary_tag(val) == TAG_PRIMARY_BOXED)
        *hp++ = (val == ERTS_GLOBAL_LIT_EMPTY_TUPLE) ? val : byte_offset_ptr(val, offs);
    else if ((val & _TAG_HEADER_MASK) == BIN_REF_SUBTAG) {
        BinRef *br = (BinRef*)(&tp[-1]);
        erts_refc_inc(&(br->val)->intern.refc, 2); /* 仅原子递增引用，二进制载荷不动 */
        ERTS_BR_OVERHEAD(off_heap, br);
    }
}
```

核对 OTP 29.2 源码可澄清工程界高频误解——哪些项进出 ETS 真正免拷贝：

- **立即数与全局空元组 `{}` 零拷贝**：`is_zero_sized(x)`（`erl_term.h:190`）覆盖小整数、Atom、本地 PID/Port、`[]` 与 `ERTS_GLOBAL_LIT_EMPTY_TUPLE`，词数为 0，原值直通。
- **模块字面量依然完整深拷贝**：跨进程发消息调用 `copy_struct_litopt(..., &litarea)` 跳过常驻字面量，但 `db_store_term()` 调用 `size_object(Term)`（`litopt == NULL`）且 `erl_db_util.c:3818` 断言 `ASSERT(!erts_is_literal(elem, start_ptr))`。因为 `code:purge/1` 的字面量回收器不扫描全节点 ETS 表，若留字面量指针，模块卸载后会残存野指针。
- **Refc Binary（大于 64 B）免拷贝载荷，但复制 8 词视图**：小于等于 `ERL_ONHEAP_BINARY_LIMIT`（64 B）的二进制整块拷贝为 `ErlHeapBits`；大于 64 B 时载荷驻留 `binary_alloc`，项图内仅占 `ERL_REFC_BITS_SIZE = BinRef (3) + ErlSubBits (5) = 8` 词（64 B） [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)。进出表时仅原子加引用计数并挂入 `first_oh` 或进程 `MSO(p)`，但长寿读进程若长期不触发 Fullsweep 会滞留 `BinRef` 拖延二进制回收（见 ERL-02、ERL-12）。

![DbTerm 布局：普通项深拷贝而大二进制仅增引用](assets/14-ets-concurrency-tables-decentralized/fig-02.svg)

按 64-bit 平台及 180 ns 基础查表 + 1.6 ns/词项图复制复算（`calc/14.py`）：

| 记录形态 `{Key, Value}` | 单次读写复制 | `HashDbTerm` | `TreeDbTerm` | 估算单读耗时 | 载荷/复制比 |
|---|---:|---:|---:|---:|---:|
| 小立即数 `{int, int}` | 3 词（24 B） | 56 B | 64 B | 185 ns | 1.0x |
| 64 B Heap Binary | 13 词（104 B） | 136 B | 144 B | 201 ns | 1.0x |
| 1 KiB Refc Binary | 11 词（88 B） | 120 B | 128 B | 198 ns | 11.6x |
| 64 KiB Refc Binary | 11 词（88 B） | 120 B | 128 B | 198 ns | 744.7x |
| 500 项嵌套结构（1,500 词） | 1,500 词（12,000 B） | 12,032 B | 12,040 B | 2,580 ns | 1.0x |
| 4,000 词哈希环（32 KiB） | 4,000 词（32,000 B） | 32,032 B | 32,040 B | 6,580 ns | 1.0x |

ETS 同时内建两类特殊读写路径：其一，`ets:update_element/3,4` 与 `ets:update_counter/3,4` 经 `db_do_update_element()`（`erl_db_util.c:3278-3366`）对立即数直接原地改写 `tpl[position] = newval`，对等长自包含盒装项（`POS_BIG`/`NEG_BIG`/`FLOAT`/`HEAP_BITS`）走 `sys_memcpy` 原地覆写，仅尺寸变化或含嵌套项才触发 `DB_MUST_RESIZE` 重分配；其二，`compressed`（或 `+ec`）在 `db_store_term_comp()` 中将非键非立即数字段按紧凑外部格式存至尾部以省内存，代价是每次读出经 `erts_decode_ext_ets()` 解码、扫描与原地更新成本上升。

### 1.3 权限模型、命名表上限、`heir` 与所有权迁移协议

`ets:new/2` 默认 `[set, protected, {keypos, 1}, {heir, none}, {write_concurrency, false}, {read_concurrency, false}, {decentralized_counters, false}]`。`private` 仅属主可访问且在 `erl_db.c:2717, 2743, 2764` 自动屏蔽细粒度锁与读偏向锁；`protected` 属主写、全节点读；`public` 全节点可读写。OTP 29.2 已无表总数硬顶，`+e` / `ERL_MAX_ETS_TABLES`（默认 `DB_DEF_MAX_TABS = 8192`）仅决定命名表哈希索引 `meta_name_tab` 的桶数组大小（`erl_db.c:4789-4815`） [[19]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)。

表生命周期锚定于属主进程 `owner`。为避免业务 Worker 崩溃带走百万级表数据，可将表托管给无状态 Keeper 进程并绑定 `heir`：属主退出进入 `erts_db_process_exiting()`（`erl_db.c:5039-5104`）后，调用 `give_away_to_heir()`（`erl_db.c:4870-4938`）先 `TRY_LOCK` 继承人进程以避锁序死锁，并核验 `to_proc->common.u.alive.started_interval == tb->common.heir_started_interval`——防止旧 `heir` 死后 PID 槽被新进程复用导致表误寄；校验通过即过户属主并投递 `{'ETS-TRANSFER', Tid, FromPid, HeirData}`（二元组 `{heir, Pid}` 时 `heir_data == THE_NON_VALUE` 不发消息） [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.c)。若无存活继承人，ERTS 置 `DB_DELETE` 摘除命名索引并在 `FREE_OWNED_TABLE` 阶段按归约预算分批释放（哈希表约每 `DELETE_RECORD_LIMIT = 10000` 项让出调度器），避免毁表卡死调度核。

```erlang
%% Table Keeper: 与 Worker 崩溃域隔离的极简托管模式
init([TabName, Opts]) ->
    {ok, #{tab => ets:new(TabName, [{heir, self(), reclaim} | Opts])}}.
handle_call({claim, Worker}, _From, #{tab := Tab} = S) ->
    true = ets:give_away(Tab, Worker, handed_to_worker),
    {reply, {ok, Tab}, S}.
handle_info({'ETS-TRANSFER', Tab, _DeadWorker, reclaim}, S) ->
    {noreply, S#{tab => Tab}}.
```

![ETS 所有权与 heir 移交：属主退出不丢失表数据](assets/14-ets-concurrency-tables-decentralized/fig-03.svg)

---

## 第 2 章 · 线性动态哈希表、`safe_fixtable` 伪删除与 `write_concurrency: auto` 动态锁桶

### 2.1 `DbTableHash` 线性动态哈希：零全局停顿的渐进分裂

`set`、`bag`、`duplicate_bag` 共用分段线性哈希引擎 `DbTableHash`（`erl_db_hash.c`） [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.c)。为兼顾万张小表的紧凑内存与百万项大表的零全表重哈希停顿，桶数组采用非对称二级分段：首段 `seg[0]` 固定 `FIRST_SEGSZ = 256` 槽（2.0 KiB），后续扩展段 `seg[1..K]` 固定 `EXT_SEGSZ = 2048` 槽（16.0 KiB），槽号转段号仅需 `((i + 1792) >> 11)`；旧段索引表 `segtab` 经 Thread Progress 延迟释放。查表通过双原子参数 `szm`（2 的幂掩码）与 `nactive`（已激活槽数）定位：`ix = hval & szm`，若 `ix >= nactive` 则退回低掩码 `ix &= szm >> 1`（Atom 键直接复用 Atom 表预计算哈希 `hvalue >> 1`）。

```c
/* erts/emulator/beam/erl_db_hash.c:207-218 & 3692-3746 (OTP 29.2) */
static ERTS_INLINE Uint hash_to_ix(DbTableHash* tb, HashValue hval) {
    Uint mask = DB_USING_FINE_LOCKING(tb) ? erts_atomic_read_acqb(&tb->szm)
                                          : erts_atomic_read_nob(&tb->szm);
    Uint ix = hval & mask;
    return (ix >= erts_atomic_read_nob(&tb->nactive)) ? (ix & (mask >> 1)) : ix;
}
/* grow() 单桶分裂：from_ix 与 to_ix 模 nlocks 同槽，无需外层表写锁 */
lck = WLOCK_HASH(tb, from_ix);
ERTS_ASSERT(lck == GET_LOCK_MAYBE(tb, to_ix));
if (IS_FIXED(tb)) { WUNLOCK_HASH(lck); goto abort; }
erts_atomic_set_nob(&tb->nactive, ++nactive);
if (from_ix == 0) erts_atomic_set_relb(&tb->szm, szm);
```

当估算项数越过 `GROW_LIMIT(nactive) = nactive * 1` 时，`grow()` 最多连续分裂 `loop_limit = 5` 个桶，并用尾指针翻转避免连续留桶节点的 `next` 改写；`shrink()` 互为镜像，清空顶部扩展段后即归还 `ets_alloc`。因为 `db_create_hash()` 守住 `(szm + 1) % nlocks == 0` 且 `nlocks <= nactive`，分裂源桶 `from_ix` 与目标桶 `to_ix` 必然映射至同一把分段锁——分裂时其余 `nlocks - 1` 把锁零阻塞放行。需注意 `bag` 同键插入需沿链执行 $`O(k)`$ 去重 `db_eq()`，单键挂数千副本时退化为 CPU 热点，此时宜改用 `duplicate_bag` 或 `{Key, SubKey}` 复合键 `set`。

按 `calc/14.py` 复算，10,000 项占 5 个扩展段（10,496 槽、82.0 KiB 桶指针）；100,000 项占 49 段（786.0 KiB）；1,000,000 项占 489 段（1,001,728 槽、7,826.0 KiB）。

### 2.2 双层锁协作、`safe_fixtable` 伪删除与批量插入锁边界

细粒度并发采用双层锁（`erl_db.c:706-715, 2793`）：建表时外层 `tb->common.rwlock` 在 `DB_FINE_LOCKED | DB_FREQ_READ` 任一置位时即初始化为读偏向锁。单键读（`LCK_READ`）与单记录写（`LCK_WRITE_REC`：`insert` 单元组、`update_counter`、`update_element`、`delete/2`、`take/2`）对外层均仅取读锁，再抢内层桶锁；唯有 `ets:delete/1`、`ets:give_away/3`、调整锁数组及多对象列表插入获取外层排他 `LCK_WRITE` 并置 `is_thread_safe = true`。

1. **多对象列表 `ets:insert(Tab, List)` 触发全表串行**：为履行「整列表原子可见」契约且不阻塞调度器，OTP 用 Yielding C Fun 重写了 `ets_insert_2_list()`（`erl_db.c:1790-2327`）：无锁预拷贝全部记录为 `DbTerm` 链后持表写锁写入，时间片耗尽即置 `DB_BUSY` 挂入 `continuation_ctx` 由后续访问者协助推进。高并发热表上高频调用大列表 `insert/2` 会把 `write_concurrency` 打回表级串行。
2. **`safe_fixtable` 冻结伸缩与 1-bit 伪删除**：跨调用遍历（`first`/`next`/`select/3`）期间调用 `ets:safe_fixtable(Tab, true)` 会递增 `fix_count` 并在 `fixing_procs` 登记进程：第一，`grow()`、`shrink()` 与 `db_hash_adapt_number_of_locks()` 见到 `IS_FIXED(tb)` 立即放弃搬桶或改锁数，使 `next_slot()` 能按 `ix += nlocks` 在单把锁内批量扫完同锁桶；第二，删除某键最后副本时不摘节点，仅置 `HashDbTerm.pseudo_deleted = 1` 并用 CAS 将槽位压入无锁 `tb->fixdel` 链表，待 `fix_count` 归零（或固定进程退出触发 `proc_cleanup_fixed_table()`）再由 `db_unfix_table_hash()` 统一清扫。长期忘记解固或跨定时器悬挂 `select/3` 游标会导致伪删除堆积与桶链失控。

![线性动态哈希分段布局与动态锁桶位掩码映射](assets/14-ets-concurrency-tables-decentralized/fig-04.svg)

### 2.3 `write_concurrency: auto` 动态锁数组与 Cochran 缩容护栏

OTP 25 之前，`{write_concurrency, true}` 仅配固定 `DB_HASH_LOCK_CNT = 64` 把分段锁（编译期最高 256） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.h)。均匀哈希下 $`W`$ 个并发写者到达 $`L`$ 把锁的碰撞概率为：

$$
p_{\text{hit}}(W, L) = 1 - \left(\frac{L - 1}{L}\right)^{W - 1}
$$

由 `calc/14.py` 展开各核数碰撞率：

| 并发写线程数 $`W`$ | 固定 $`L = 64`$ | $`L = 256`$ | $`L = 1024`$ | $`L = 4096`$ | $`L = 8192`$ |
|---:|---:|---:|---:|---:|---:|
| 8 核 | 10.44% | 2.70% | 0.68% | 0.17% | 0.09% |
| 16 核 | 21.04% | 5.70% | 1.45% | 0.37% | 0.18% |
| 32 核 | 38.63% | 11.43% | 2.98% | 0.75% | 0.38% |
| 64 核 | 62.92% | 21.85% | 5.97% | 1.53% | 0.77% |
| 128 核 | 86.47% | 39.17% | 11.67% | 3.05% | 1.54% |

OTP 25 的 `{write_concurrency, auto}`（PR `#5208`）按真实冲突在 64–8,192 间按 2 的幂次动态伸缩缓存行对齐的 `DbTableHashFineLockSlot` 数组 [[23]](https://www.erlang.org/blog/My-OTP-25-highlights/)[[26]](https://github.com/erlang/otp/pull/5208)：`WLOCK_HASH_GET_LCK_AND_CTR()` 先 `tryrwlock`，撞锁（`EBUSY`）则 `lck_stat += 100`，破 `LCK_AUTO_GROW_LIMIT = 1000`（11 次纯冲突，平衡冲突率 $`1/101 = 0.99\%`$）即标 `STATUS_GROW`；无冲突则 `lck_stat -= 1`，低于 -10,000,000 才标 `STATUS_SHRINK` 防抖动。退出内层锁后 `db_hash_adapt_number_of_locks()`（`erl_db_hash.c:297-401`）在表写锁下安全重建锁数组，并执行两道护栏：要求 `nactive >= 2 * nlocks` 才倍增，且新锁数超 `LCK_AUTO_MAX_LOCKS_FREQ_READ_RW_LOCKS`（128）时自动将内层读偏向锁降回普通 rwlock，防止 8,192 锁配 64 读者组吞掉 32.00 MiB 元数据。

此外，开启 `decentralized_counters` 后扩缩容无法低开销读精确全表项数，哈希表仅在前 `NLOCKS_WITH_ITEM_COUNTERS = 64` 槽维护局部原子 `nitems` 并乘 64 抽样估算；`calc_shrink_limit()`（`erl_db_hash.c:3367-3421`）依 Cochran 公式（95% 置信度、0.1 误差需 96.04 样本取整 100）规定 `nslots >= 100 * 64 = 6,400` 且满 3 段后才允许缩容 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.c)。

![自动写并发锁数组在冲突与空闲间倍增和减半](assets/14-ets-concurrency-tables-decentralized/fig-05.svg)

---

## 第 3 章 · `ordered_set` 从全局锁 AVL 树到 CA-Tree 动态分裂合并路由锁

### 3.1 默认 `DbTableTree` AVL 树与单锁静态栈瓶颈

`ordered_set` 按 Erlang 项全序组织数据（注意键比较按 `==` 将整数 `1` 与浮点 `1.0` 视为同键），支持 $`O(\log N)`$ 查找、首尾访问及前缀范围扫描 [[18]](https://www.erlang.org/doc/apps/stdlib/ets.html)。未开写并发（或 `private`）时后端为单表锁非递归 AVL 树 `DbTableTree`（`erl_db_tree.c`），利用 AVL 高度上界 $`h(n) \le 1.4404 \log_2(n + 2) - 0.328`$ 将遍历栈固定为 `STACK_NEED = 50`（32-bit）或 90（64-bit，覆盖超 $`2^{61}`$ 节点） [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree_util.h)。

表头内嵌的 `static_stack` 可加速单进程连续 `ets:next/2`，但多核并发时 `DbTableTree` 撞上两道墙：其一，整表仅一把写锁串行所有更新；其二，`get_any_stack()`（`erl_db_tree.c:97-111`）用 `erts_atomic_xchg_acqb` 争抢单一 `is_stack_busy`，抢不到则退化为每次遍历临时分配释放 736 B 动态栈 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree.c)。

### 3.2 CA-Tree（`DbTableCATree`）三层并发结构与无锁下行

OTP 22 起，`ordered_set` 配合 `{write_concurrency, true | auto}`（非 `private`）自动切换为冲突自适应搜索树 `DbTableCATree`（`erl_db_catree.h` / `erl_db_catree.c`） [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_catree.h)[[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_catree.c)。在 OTP 29.2 中 `true` 与 `auto` 共用同一 CA-Tree 实现。其放弃「每元素一锁」，改分三层：顶层 `DbTableCATreeRouteNode` 仅存切分键 `DbRouteKey` 与原子左右指针，下行完全无锁（内部 `mtx` 仅合并时自底向上加锁）；中层 `DbTableCATreeBaseNode` 为自适应同步边界，持读写锁 `lock`、冲突统计 `lock_statistics`、`is_valid` 与延迟释放钩子 `free_item`；底层为经典串行 `TreeDbTerm` AVL 子树。

```c
/* erts/emulator/beam/erl_db_catree.c:971-1023 (OTP 29.2, 摘录) */
static ERTS_INLINE DbTableCATreeNode*
find_wlock_valid_base_node(DbTableCATree* tb, Eterm key, FindBaseNode* fbn) {
    for (;;) {
        DbTableCATreeNode* n = GET_ROOT_ACQB(tb);
        while (!n->is_base_node)
            n = (cmp_key_route(key, n) < 0) ? GET_LEFT_ACQB(n) : GET_RIGHT_ACQB(n);
        wlock_base_node(n);       /* 先 tryrwlock 计统计，遇 EBUSY 阻塞 */
        if (n->u.base.is_valid) return n;
        wunlock_base_node(n);     /* 并发分裂/合并致旧叶子失效，回根重试 */
    }
}
```

因为无锁下行线程可能正握着被并发摘除的旧节点指针，CA-Tree 经 `erts_schedule_db_free()` 将旧路由与基准节点挂入 Thread Progress 队列，待全部调度器越过安全点纪元后才真正释放内存与销毁锁。

### 3.3 动态分裂、Knuth AVL 合并与精确冲突参数

CA-Tree 依据真实争用在路由深度 0–16 间自动呼吸，`erl_db_catree.c:253-262` 的控制常量如下：

| 常量宏（`erl_db_catree.c`） | 数值 | 作用机制 |
|---|---:|---|
| `LOCK_FAILURE_CONTRIBUTION` | +250 | 读/写 `trylock` 返回 `EBUSY` 时累加至 `lock_statistics` |
| `LOCK_SUCCESS_CONTRIBUTION` | -1 | 写 `tryrwlock` 一次无冲突成功时递减 |
| `LOCK_GRAVITY_CONTRIBUTION` | -500 | 读解锁随机重力探测命中任意 `BaseNode` 时施以强衰减 |
| `LOCK_GRAVITY_PATTERN` | `0xFF800000` | 32-bit 随机数高 9 位全 0（概率 1/512 = 0.1953%）触发 |
| `HIGH / LOW_CONTENTION_LIMIT` | +1,000 / -1,000 | 越 +1,000 且高度 < 16 触发分裂；低于 -1,000（或空）触发合并 |
| `MAX_ROUTE_NODE_LAYER_HEIGHT` | 16 | 封顶 $`2^{16} = 65{,}536`$ 个基准锁与 65,535 个路由节点 |
| `LOW / HIGH_NO_CONTRIBUTION_LIMIT` | ±20,000 | 饱和夹紧边界，避免历史极值造成收缩滞后 |

由 `calc/14.py` 验算控制律：忽略低概率重力时平衡冲突率仅 $`1/251 = 0.398\%`$，连续 5 次锁冲突（+1,250）即在 `wunlock_adapt_base_node()` 触发 `split_catree()`：把底层 AVL 根摘作切分键重插右子树，包入两个新 `BaseNode` 与一个新 `RouteNode` 经 Release 屏障原子挂接，再标旧节点失效（若子树元素 < 2 则跳过分裂并清零，防单键热点空转）。为避免「曾热后冷」区间残存僵尸锁，每次读解锁 `runlock_base_node()` 以 1/512 概率随机走到任意 `BaseNode` 扣 -500 重力，3 次命中（-1,500）且邻居 `try_wlock` 空闲即在 `join_catree()` 中按自底向上锁序锁住父/祖父路由，调用 Knuth TAOCP 第 3 卷第 474 页的 $`O(\log N)`$ `join_trees()` 拼合双 AVL 子树。

![CA-Tree 冲突分裂与延迟回收的并发锁协调时序](assets/14-ets-concurrency-tables-decentralized/fig-06.svg)

### 3.4 CA-Tree 的实测收益、单线程回退与弱遍历语义

在 Kjell Winblad 公布的 OTP 22 官方基准中（Intel Core i7-7500U 双核，并发插入 1,000 万互不相交键） [[21]](https://www.erlang.org/blog/the-new-scalable-ets-ordered_set/)：

| 并发进程数 | 旧单锁 AVL (`wc: false`) | 新 CA-Tree (`wc: true`) | CA-Tree 相对旧版 |
|---:|---:|---:|---:|
| 1 进程 | 3.352 s | 3.832 s | 慢 14.3%（路由层 + 无静态栈） |
| 2 进程 | 3.962 s（退化 1.18x） | 2.109 s（提速 1.82x） | 快 1.88x |
| 4 进程 | 6.382 s（退化 1.90x） | 1.665 s（提速 2.30x） | 快 3.83x |

64 硬件线程服务器上极端并发负载可达 100 倍以上提速 [[21]](https://www.erlang.org/blog/the-new-scalable-ets-ordered_set/)，但有三项边界需留意：第一，单进程高频 `ets:next/2` 顺序扫描宜关闭 `write_concurrency` 以复用 `DbTableTree` 静态栈；第二，并发写期间 `first`/`next` 借 `CATreeRootIterator` 跨基准锁遍历，极罕见交错下可能返回仅在操作窗口存在但非某瞬时严格极值的键；第三，`db_match_compile()` 仅对 Match Head 绑定的有序键前缀（如 `{{tenant_a, '$1'}, '$2'}`）裁剪子树，若用全自由变量 `'$1'` 配 Guard 比较则退化为全表扫描 [[20]](https://www.erlang.org/doc/system/commoncaveats.html)。

---

## 第 4 章 · `read_concurrency` 读偏向锁、`decentralized_counters` 与并发选型成本模型

### 4.1 `read_concurrency`（`ETHR_RWMUTEX_TYPE_FREQUENT_READ`）原理与双刃剑

普通读写锁把全部读者计数挤在单个原子字上，64 核纯读仍会在单条缓存行上反复 MESI 失效。`{read_concurrency, true}` 将锁切换为 `ETHR_RWMUTEX_TYPE_FREQUENT_READ`（`ethr_mutex.h:280-329`），按 CPU 拓扑划出最多 `ERTS_MAX_READER_GROUPS = 64` 个读者组（可用 `+rg` 调低），每把锁分配独立 `ethr_rwmtx_readers_array__` 数组且每组独占 64 B 缓存行 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/include/internal/ethr_mutex.h)。纯读突发时各核只改本组缓存行，吞吐近似线性扩展；但写者加锁需遍历并排空全部读者组，解锁后读者又需跨核同步状态。因此文档明确限定该选项仅适合「读远多于写」或「大段纯读与大段纯写交替分离」的负载，高频逐条读写交替反而严重劣化 [[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/ets.erl)。

在 64 读者组（4,096 B/锁）下，单表 1 锁占 4.0 KiB、64 锁占 256.0 KiB、128 锁占 512.0 KiB（0.50 MiB），若不封顶 1,024 锁将占 4.00 MiB、8,192 锁占 32.00 MiB——这正是 2.3 节 `auto` 在 128 锁处自动剥离 `FREQUENT_READ` 的根本原因。

### 4.2 `decentralized_counters`（`ErtsFlxCtr`）：分片写入与双数组快照

即使锁桶扩到数千把，增删记录仍要更新表头 `nitems` 与 `mem` 两个计数；高核下集中式原子字会立刻成为瓶颈 [[22]](https://www.erlang.org/blog/scalable-ets-counters/)。OTP 22/23 引入 `ErtsFlxCtr`（`erl_flxctr.h` / `erl_flxctr.c`），在 `ets_new_2` 中默认对 `{write_concurrency, auto}` 与 `ordered_set + true` 开启，对 `set/bag + true` 默认关闭（可显式开启），对 `wc: false` 或 `private` 无效。

开启后每张表分配 $`G + 1`$ 个 64 B 缓存行对齐槽位（$`G`$ 默认取 `min(schedulers, ERTS_MAX_FLXCTR_GROUPS = 256)`，可用 `+dcg` 调低），槽 `1..G` 归各调度器组无屏障就地累加，槽 0 存历史基数 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_flxctr.h)。当 `ets:info(T, size | memory)` 需要精确值时，`erts_flxctr_snapshot()`（`erl_flxctr.c:268-335`）执行双数组换表快照 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_flxctr.c)：

```c
/* erts/emulator/beam/erl_flxctr.c:285-324 (OTP 29.2, 摘录) */
new_array = create_decentralized_ctr_array(alloc_type, c->nr_of_counters);
if ((Sint)array != erts_atomic_cmpxchg_mb(&c->u.counters_ptr, (Sint)new_array, (Sint)array)) {
    suspend_until_thr_prg(p); FLXCTR_FREE(alloc_type, new_array->block_start);
    return (ErtsFlxCtrSnapshotResult){.type = ERTS_FLXCTR_TRY_AGAIN_AFTER_TRAP};
}
erts_suspend(p, ERTS_PROC_LOCK_MAIN, NULL);
ERTS_VBUMP_ALL_REDS(p);
erts_schedule_thr_prgr_later_op(thr_prg_wake_up_and_count, state_bin, &info->later_op);
```

CAS 切走 `counters_ptr` 后新写入直落 `new_array`；调用进程释放表锁并挂起等待 Thread Progress 安全点，待所有线程不再写旧数组后，回调 `thr_prg_wake_up_and_count()` 汇总旧数组 `0..G` 槽、加回 `new_array[0]`、释放旧数组并唤醒原进程。频繁轮询 `ets:info(T, size | memory)` 会造成挂起延迟飙升与连续数组分配碎片。

![去中心化计数快照：原子换表并等待线程进度汇总](assets/14-ets-concurrency-tables-decentralized/fig-07.svg)

按 `calc/14.py` 复算单表计数内存税（$`16 + 64 \times (G + 1) + 64`$ B，尾部 64 B 用于手动缓存行对齐）与 64 核吞吐模型（`t_local = 220 ns`，集中原子写基值 35 ns + 12 ns/核弹跳）：

| `+dcg` 分组数 $`G`$ | 单表 `ErtsFlxCtr` 字节 | 1,000 张表 | 10,000 张表 |
|---:|---:|---:|---:|
| 16 | 1,168 B（1.14 KiB） | 1.11 MiB | 11.14 MiB |
| 32 | 2,192 B（2.14 KiB） | 2.09 MiB | 20.90 MiB |
| 64（64 核默认） | 4,240 B（4.14 KiB） | 4.04 MiB | 40.44 MiB |
| 128 | 8,336 B（8.14 KiB） | 7.95 MiB | 79.50 MiB |
| 256（上限） | 16,528 B（16.14 KiB） | 15.76 MiB | 157.62 MiB |

| 并发核数 $`C`$ | 集中式计数 | 去中心化 + 固定 64 锁 | 去中心化 + `auto`（4,096 锁） | `auto` 相对集中式 |
|---:|---:|---:|---:|---:|
| 1 核 | 3.92 Mops/s | 4.55 Mops/s | 4.55 Mops/s | 1.16x |
| 16 核 | 4.65 Mops/s | 61.24 Mops/s | 72.51 Mops/s | 15.59x |
| 32 核 | 2.46 Mops/s | 104.83 Mops/s | 144.58 Mops/s | 58.84x |
| 64 核 | 1.26 Mops/s | 162.75 Mops/s | 287.37 Mops/s | 227.31x |

### 4.3 `+zebwt` 锁自旋调控与共享存储选型矩阵

OTP 29.2 通过 `+zebwt`（`erl_init.c:2400-2421`、`erl_db.c:4737-4777`）控制 ETS 锁自旋次数：`none = 0`、`very_short = 100`、`short = min(200 + 50N, 1000)`、`medium = -1`（默认）、`long = min(2000 + 100N, 15000)`、`very_long = min(15000 + 500N, 32767)`、`extremely_long = 32767` [[19]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)。在超卖容器或混布宿主机上，把 `+zebwt` 降至 `none` 或 `very_short` 可防止等锁调度器空转饿死被 OS 抢占的持锁核。横向看，纯只读大结构应交 `persistent_term` 零拷贝共享（见 ERL-15），固定槽位 64-bit 标量则可用 `atomics`/`counters` 彻底省去表锁与元数据（EMQX 2026 年 PR `#19256` 用 `atomics` 替代每条 TLS 连接的 socket 选项 ETS 表，单连接省约 3 KB）。

![ETS 并发选项与无锁原语的读写锁及内存权衡对比](assets/14-ets-concurrency-tables-decentralized/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：深拷贝放大、GC 越界污染与读写锁自旋停顿

### 5.1 【公开事故】Discord 500 万并发用户：ETS 哈希环深拷贝致 7 us 单读与 17.5 s 累计耗时（2017）

- **现象与证据**：2017 年 7 月，Discord 工程团队在 500 万并发用户架构复盘中披露：把一致性哈希环从单进程 C Port 迁入 ETS 后，虽消除了邮箱排队，但实测单次 ETS 读取仍需约 7 us，系统在哈希环查询上累计消耗 17.5 秒 CPU [[27]](https://discord.com/blog/how-discord-scaled-elixir-to-5-000-000-concurrent-users)。
- **根因与对照**：一致性哈希环包含大量虚拟节点映射（对应 1.2 节 4,000 词 / 32 KiB 量级），每次 `ets:lookup/2` 都要向调用进程堆 `HAlloc` 并深拷贝全图，拉高内存带宽与 Minor GC 压力。Discord 随后改用 `mochiglobal`（模块字面量零拷贝，即后来的 `persistent_term` 范式）化解该瓶颈；同时在同一系统里，其高并发限流组件 `Semaphore` 恰恰依托 ETS `{write_concurrency, true}` 配合 `ets:update_counter/4` 原地改写立即数实现极速并发 [[27]](https://discord.com/blog/how-discord-scaled-elixir-to-5-000-000-concurrent-users)。一反一正界定了 ETS 拷贝边界。

### 5.2 【公开事故】Erlang/OTP ETS `matchspec` Map 漏拷非立即数致 GC 破坏表内存与随机 `SIGSEGV`（`erlang/otp#7683` / PR `#7712`，2023）

- **现象与证据**：2023 年 9 月，`erlang/otp#7683` 报告重度 ETS 数据导入任务在 OTP 24、25、26 上频繁发生随机 `SIGSEGV` 段错误，崩溃栈多落在 GC 阶段 [[28]](https://github.com/erlang/otp/issues/7683)。
- **根因与修复**：2023 年 10 月合入的 PR `#7712`（*Fix ets match map copy bug*）指出，当 Match Spec 返回体构造 Map 且其中键或值为绑定变量（如 `'$1'`、`'$_'`）并指向非立即数项时，匹配引擎漏掉了把该项从 `DbTerm` 拷贝到调用进程堆的步骤（兼有栈深度估算缺陷） [[29]](https://github.com/erlang/otp/pull/7712)。进程私有堆因此握住指向 `ets_alloc` 的裸指针；随后每进程 Cheney GC 触发时，直接把转发标记（Move Marker）写进 ETS 共享表节点，静默破坏表数据并引发后续随机 `SIGSEGV`。PR `#7712` 补全跨堆拷贝后根治，从反面印证了边界拷贝是每进程无停顿 GC 的安全生命线。

### 5.3 【公开事故】Erlang/OTP 共享 CPU 上 ETS 读偏向锁与写并发交替自旋致分钟级停顿（`erlang/otp#12364`，2026）

- **现象与证据**：2026 年 12 月，`erlang/otp#12364` 在 OTP 29.1.3（Linux 6.18–7.3）上复现：4-CPU cpuset 混布构建任务时 `rebar3` 挂死超 10 分钟、`timer:sleep(1000)` 卡顿 60–90 s；最小复现证实单张 `[public, set, {write_concurrency, true}, {read_concurrency, true}]` 表上 32 进程交替执行 `insert` 与 `lookup` 稳定复现同等停顿，而同等并发消息收发组 `msg` 完全正常 [[30]](https://github.com/erlang/otp/issues/12364)：

| 环境与模式 | OS 忙循环干扰 | 启动参数 | 实测吞吐与进展 |
|---|---:|---|---|
| 4 CPU Ryzen 5800X，20 s | 0（空闲） | `+S 4:4` / `+S 1:1` | 1.39–1.40 亿 / 1.15–1.17 亿 ops |
| 4 CPU Ryzen 5800X，20 s | 8 个 | `+S 4:4` | 仅 2–3 次心跳、间隔 17 s，100 s 超时强杀 |
| 4 CPU Ryzen 5800X，20 s | 8 个 | `+S 1:1` | 3,250 万–3,490 万 ops，24 s 正常跑完 |
| 4 vCPU QEMU，30 s（ETS） | 0 / 16 个 | `+S 32:4` | 2.62 亿 → 130 万–190 万 ops（暴跌 >99.3%） |
| 4 vCPU QEMU，30 s（ETS / `msg`） | 16 个 | `+S 1:1` / `+S 32:4` | ETS `+S 1:1` 达 4,300 万；`msg` 达 3,200 万 |

- **根因与治理**：逐条读写交替撞中 `read_concurrency: true`（`FREQUENT_READ`）最劣区间，写锁需遍历全部读者组并延长临界区；叠加宿主机 CPU 争用后，持锁线程被 OS 抢占，其余调度器在 `ethr_rwmutex` 上自旋并 `sched_yield` 空耗 VM 剩余 CPU 配额，令持锁核难获重调度（常规 `+sbwt none` 无法关掉锁自旋）。治理路径为：读写交替热表关闭 `read_concurrency` 改用 `write_concurrency: auto`，混布容器调低 `+zebwt none` 并用 `+S` 对齐真实独占核数。

### 5.4 【示意】64 核高频会话网关：深拷贝、固定锁桶与分片计数内存税综合算例

以下为按机制构造的示意场景，数字由 `calc/14.py` 复算，不含真实企业。

- **场景与三处误配**：64 核网关承接 400,000 reads/s 与 120,000 writes/s（共 520,000 ops/s）。初版三处误配：其一，会话记录为 800 词（6,400 B）嵌套 Map，跨堆拷贝带宽达 3,173.8 MiB/s（3.10 GiB/s）；其二，热表设 `{write_concurrency, true}, {read_concurrency, true}`（`set + true` 默认关闭分片计数），64 锁桶碰撞率高达 62.92% 且叠加集中计数与读偏向切锁劣化；其三，为 8,000 租户各建一张 `auto` 小表，在 `+dcg 64` 下单表 `ErtsFlxCtr` 占 4,240 B，空载即耗 32.35 MiB，且每秒轮询 `ets:info(T, size)` 引发持续快照挂起。
- **收敛方案**：把只读配置迁往 `persistent_term`、热计数用 `update_counter`、4 KiB 扩展载荷存为 Refc Binary，单次复制由 800 词降至 11 词（88 B），全节点拷贝带宽压到 43.6 MiB/s（降 72.73 倍）；热表改 `{write_concurrency, auto}, {read_concurrency, false}`，64 核写碰撞率由 62.92% 降至 4,096 锁的 1.53%（降 41.2 倍）；收拢租户小表或调 `+dcg 16`（1,168 B/表），8,000 表计数内存由 32.35 MiB 降至 8.91 MiB（省 23.44 MiB，降 72.5%）。线上可用只读元数据筛选高风险表（避免批量调用 `size`/`memory` 触发快照）：

```erlang
%% 只读筛选固定滞留表与高风险并发组合（不触发 ErtsFlxCtr 快照）
[{T, ets:info(T, type), ets:info(T, write_concurrency),
  ets:info(T, read_concurrency), ets:info(T, fixed), ets:info(T, heir)}
 || T <- ets:all(),
    ets:info(T, fixed) =:= true orelse
    (ets:info(T, read_concurrency) =:= true andalso ets:info(T, write_concurrency) =/= false)].
```

![高并发共享状态存储与 ETS 并发参数选型决策树](assets/14-ets-concurrency-tables-decentralized/fig-09.svg)

---

## 第 6 章 · Runbook：ETS 并发治理、内存审计与参数排查清单

- [ ] **盘点全节点表数、内存 Top 10 与命名表桶规模**：采样 `erlang:memory(ets)`、`ets_count` 与 `ets_limit`（默认 8,192）；对照《Erlang in Anger》排查未设 TTL 清理的泄漏表 [[25]](https://www.erlang-in-anger.com/)。命名表逼近 `ets_limit` 80% 时用 `+e` 扩 `meta_name_tab` 桶；上万张每连接标量小表评估合表或换 `atomics`。
- [ ] **审计大对象拷贝带宽与 `lookup_element` 替代率**：对 QPS 超 10,000/s 的热表抽样 `erts_debug:flat_size(Obj)`；单条超 256 词（2 KiB）时，只读结构迁 `persistent_term`、大二进制保 > 64 B 进 Refc Binary、单字段读取改用 `ets:lookup_element/3`。
- [ ] **排查 `write_concurrency` 并向 `auto` 迁移**：凡并发写核数超 4 的 `public` 哈希表，若仍停在 `false` 或 `true`（未开分片计数），灰度切换为 `{write_concurrency, auto}` 获取 64–8,192 动态锁与分片计数。
- [ ] **核查 `read_concurrency: true` 是否误用于交替热表**：筛出 `read_concurrency == true` 且写占比 > 5%、读写逐条交替的表，压测关闭后对比 P99 与 `lcnt`；共享 CPU 容器遇 `#12364` 类停顿则关闭并配 `+zebwt none`（或 `very_short`）。
- [ ] **限制 `ets:info(T, size | memory)` 频率防快照风暴**：全仓检索 `ets:info/1,2`；去中心化表监控周期放宽至 ≥ 30–60 s，热路径容量判断改用独立 `counters` 近似计数，杜绝每请求触发 Thread Progress 挂起。
- [ ] **用 `lcnt` 定位 `db_tab` / `db_hash_slot` / `catree` 热点**：在受控窗口执行 `lcnt:conflicts([{sort, time}, {max_locks, 20}])`；`db_tab` 外层写锁高则查大列表 `ets:insert/2` 或 `delete_all_objects/1`；`db_hash_slot` 高则迁 `auto` 或打散热点键。
- [ ] **巡检 `safe_fixtable` 滞留与伪删除堆积**：遍历检查 `ets:info(T, fixed)` 与 `safe_fixed_monotonic_time`；单表连续固定超 60 s 且存在删除时，立即追查 `fixing_procs` 进程是否漏调解固或长期缓存 `select/3` 游标。
- [ ] **核对 `ordered_set` 并发与遍历模式**：多进程并发写有序表确认开启 `write_concurrency: true | auto` 激活 CA-Tree；单进程高频 `ets:next/2` 顺序扫描则保留 `false` 复用静态栈，并核实未将 `1` 与 `1.0` 当作异键。
- [ ] **核验关键业务表的 `heir` 与 Keeper 隔离**：检查核心表 `owner` 与 `heir`，将属主托管给极简无状态 Keeper 或绑定 `{heir, KeeperPid, Data}`，演练强杀 Worker 验证 `'ETS-TRANSFER'` 与 `give_away/3` 无丢数。
- [ ] **治理 `ErtsFlxCtr` 内存税与 `ets_alloc` 载体碎片**：64–256 核大机存在数千去中心化表时，按 $`16 + 64 \times (G + 2)`$ B 核算开销并评估 `+dcg 16` 或 `+dcg 32`（64 核降至 16 组省 72.5%），同步按 ERL-13 检查 `ets_alloc` 载体利用率是否低于 60%。
- [ ] **拦截热路径全表扫描与超大结果集**：清理高频 `tab2list/1`、`match_object/2` 及未绑定前缀键的 `select/2`；改用分块 `ets:select/3`（chunk 500–2,000）或二级索引表控制归约与拷贝峰值。
- [ ] **变更前后固化四维金丝雀基线**：改动并发选项或 `+dcg`/`+rg`/`+zebwt` 前后记录 24 h `erlang:memory(ets)`、`ets_alloc` 利用率、读写 P99/P999 与 `msacc` 中 `bif`/`gc` 占比，保留快速回滚开关。

---

## 延伸阅读

- 本书相邻篇：[ERL-02 Binary 与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)、[ERL-09 软实时调度器与负载均衡](./09-scheduler-reductions-preemption.md)、[ERL-11 分层时间轮与 BIF Trapping](./11-timers-bif-trapping-sys-io.md)、[ERL-12 每进程分代复制 GC 与 MSO](./12-per-process-gc-generational-mso.md)、[ERL-13 `erts_alloc` 分配器与载体碎片治理](./13-erts-alloc-carriers-fragmentation.md)、[ERL-15 `persistent_term`、字面量区全局 GC 与 `atomics`/`counters`](./15-persistent-term-atomics-literals.md)、[ERL-21 Mnesia 事务锁与分区脑裂](./21-mnesia-pg-global-consistency.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_db.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_db.c` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db.c)

[3] Erlang/OTP Team. `erts/emulator/beam/erl_db_hash.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.h)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_db_hash.c` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_hash.c)

[5] Erlang/OTP Team. `erts/emulator/beam/erl_db_tree.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree.h)

[6] Erlang/OTP Team. `erts/emulator/beam/erl_db_tree.c` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree.c)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_db_tree_util.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree_util.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_tree_util.h)

[8] Kjell Winblad / Erlang/OTP Team. `erts/emulator/beam/erl_db_catree.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_catree.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_catree.h)

[9] Kjell Winblad / Erlang/OTP Team. `erts/emulator/beam/erl_db_catree.c` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_catree.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_catree.c)

[10] Erlang/OTP Team. `erts/emulator/beam/erl_db_util.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.h)

[11] Erlang/OTP Team. `erts/emulator/beam/erl_db_util.c` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_db_util.c)

[12] Kjell Winblad / Erlang/OTP Team. `erts/emulator/beam/erl_flxctr.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_flxctr.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_flxctr.h)

[13] Kjell Winblad / Erlang/OTP Team. `erts/emulator/beam/erl_flxctr.c` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_flxctr.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_flxctr.c)

[14] Erlang/OTP Team. `erts/emulator/beam/copy.c` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/copy.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/copy.c)

[15] Erlang/OTP Team. `erts/emulator/beam/erl_bits.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)

[16] Erlang/OTP Team. `erts/include/internal/ethr_mutex.h` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/include/internal/ethr_mutex.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/include/internal/ethr_mutex.h)

[17] Erlang/OTP Team. `lib/stdlib/src/ets.erl` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/ets.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/ets.erl)

[18] Erlang/OTP Team. `ets` Module Reference Manual (OTP 29.2, stdlib 8.1.3, 2026) [https://www.erlang.org/doc/apps/stdlib/ets.html](https://www.erlang.org/doc/apps/stdlib/ets.html)

[19] Erlang/OTP Team. `erl` Emulator Command-Line Flags Reference (`+e`, `+ec`, `+dcg`, `+rg`, `+zebwt`) (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_cmd.html](https://www.erlang.org/doc/apps/erts/erl_cmd.html)

[20] Erlang/OTP Team. Efficiency Guide — Common Caveats (ETS Copy Semantics) (OTP 29.2, 2026) [https://www.erlang.org/doc/system/commoncaveats.html](https://www.erlang.org/doc/system/commoncaveats.html)

[21] Kjell Winblad. The New Scalable ETS `ordered_set` — Erlang/OTP Official Blog (2020) [https://www.erlang.org/blog/the-new-scalable-ets-ordered_set/](https://www.erlang.org/blog/the-new-scalable-ets-ordered_set/)

[22] Kjell Winblad. Decentralized ETS Counters for Better Scalability — Erlang/OTP Official Blog (2021) [https://www.erlang.org/blog/scalable-ets-counters/](https://www.erlang.org/blog/scalable-ets-counters/)

[23] Erlang/OTP Team. My OTP 25 Highlights — Adaptive `write_concurrency` for ETS Tables (2022) [https://www.erlang.org/blog/My-OTP-25-highlights/](https://www.erlang.org/blog/My-OTP-25-highlights/)

[24] Erik Stenman. The BEAM Book — ETS Architecture & Copying Semantics (2017–2025) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

[25] Fred Hebert. Stuff Goes Bad: Erlang in Anger — ETS Diagnostics & Memory Management (2014–2024) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[26] Kjell Winblad / Erlang/OTP PR #5208. ETS Optimizations: Configurable and Automatically Adjustable Number of Locks for `set`, `bag`, and `duplicate_bag` (2021) [https://github.com/erlang/otp/pull/5208](https://github.com/erlang/otp/pull/5208)

[27] Discord Engineering. How Discord Scaled Elixir to 5,000,000 Concurrent Users (2017) [https://discord.com/blog/how-discord-scaled-elixir-to-5-000-000-concurrent-users](https://discord.com/blog/how-discord-scaled-elixir-to-5-000-000-concurrent-users)

[28] Erlang/OTP Issue #7683. BEAM crashes with segmentation fault during ETS-heavy import workload (2023) [https://github.com/erlang/otp/issues/7683](https://github.com/erlang/otp/issues/7683)

[29] Erlang/OTP PR #7712. Fix ets match map copy bug (2023) [https://github.com/erlang/otp/pull/7712](https://github.com/erlang/otp/pull/7712)

[30] Erlang/OTP Issue #12364. Schedulers contending on the atom table or an ETS table lock stall for minutes when other processes share their CPUs (2026) [https://github.com/erlang/otp/issues/12364](https://github.com/erlang/otp/issues/12364)

---

上一篇：[ERL-13｜并发存储与内存回收｜erts_alloc 分配器家族、Carrier 迁移策略与内存碎片治理](./13-erts-alloc-carriers-fragmentation.md) · [目录](./README.md) · 下一篇：[ERL-15｜并发存储与内存回收｜persistent_term、字面量区全局 GC 与 atomics/counters 无锁原语](./15-persistent-term-atomics-literals.md)
