# ERL-21｜分布式集群与生产诊断｜Mnesia 事务锁、Distributed pg / global 与分区脑裂治理

> **一句话**：Mnesia 用悲观 Wait-Die 锁与两阶段提交为全连接集群提供嵌入事务，却在网络分区下因缺少任期与日志截断而拒绝自愈；OTP 23–29 将临时成员发现拆给无锁最终一致的 `pg` / `data_publisher`，将非传递分区交由 `global` 主动切割，工业界则把强一致元数据全面迁往 Raft / Khepri。
>
> 🎯 **这篇文档解决什么问题**：按 Erlang/OTP 29.2 一手源码逐层拆解 Mnesia 三类副本与 DETS 2 GiB（$`2^{31}\text{ B}`$）硬顶、`mnesia_locker` 私有锁表与 Wait-Die 重试放大、`mnesia_tm` 轻重 2PC 协议、`mnesia_monitor` 双向宕机与 `inconsistent_database` 不可自愈机理、`global` 全网锁与 OTP 25 `prevent_overlapping_partitions` 泛洪、OTP 23–29 `pg` 演进为 `data_publisher`，以及 RabbitMQ 4.3 移除 Mnesia 切换 Khepri（Ra/Raft）的实践，用于治理脑裂丢数、锁风暴与滚动重启雪崩。
>
> 使用方式：可顺读建立从单机持久化、事务锁到跨节点一致性与脑裂治理的完整模型，也可直接按末节 Runbook 排查线上异常与规划迁移。源码核对于 Erlang/OTP 29.2（`mnesia 4.28`、`kernel 11.0.5`、`stdlib 8.1.3`），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（DETS 2 GiB 硬顶在伙伴对齐下过半即触壁）**：`disc_only_copies` 底层依赖 DETS 32 阶伙伴分配器（`dets_utils.erl` 中 `?MAXBUD = 32`、上限 $`2^{31} = 2,147,483,648\text{ B}`$），末尾固定预留 `?MAXFREELISTS = 50,000,000` B 存放空闲链表，可用空间实为 1.953 GiB [[9]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/dets_utils.erl)[[16]](https://www.erlang.org/doc/apps/stdlib/dets.html)。扣除约 8% 哈希槽与 2 的幂次对齐损耗后，520 B 记录补齐至 1,024 B 块（内部浪费 49.22%），仅存 1,884,457 条（逻辑载荷 0.913 GiB，名义容量的 45.6%）即报 `{no_more_space_on_file, Filename}`。
- **结论 2（Wait-Die 重试放大与全副本写锁令跨区事务慢百倍）**：`mnesia_locker` 比较 `#tid{counter, pid}` 迫使新事务遇冲突立刻以 `#cyclic{}` 中止并按 `mnesia_lib:random_time/2` 二次退避重试 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia.hrl)[[2]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_locker.erl)[[8]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_lib.erl)。$`K = 8`$ 并发写同键最坏触发 28 次重启（4.50x 放大），7 轮平均退避 576.0 ms；3 副本跨 AZ（2.0 ms RTT、1.5 ms fsync）下，`sym_trans` 耗时 6.05 ms（`async_dirty` 的 121x），`sync_asym_trans` 达 13.05 ms（261x） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_tm.erl)。
- **结论 3（Mnesia 分区绝不自愈，推动 RabbitMQ 4.3 全面切换 Khepri）**：`mnesia_monitor` 在重连后双向检查 `has_mnesia_down`；只要分区两侧各自记录对方宕机，便上报 `{inconsistent_database, running_partitioned_network, Node}` 并停止自动合并 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_monitor.erl)[[15]](https://www.erlang.org/doc/apps/mnesia/mnesia_chap7.html)。因缺少 Raft 任期与日志截断，RabbitMQ 在 2014 年 Jepsen 5 节点测试中永久丢失 1,312 / 3,747 条确认写（35.01%） [[27]](https://aphyr.com/posts/315-jepsen-rabbitmq)；RabbitMQ 4.3.0 彻底移除 Mnesia，改由基于 Ra（Raft）的 Khepri 担任唯一元数据存储 [[28]](https://www.rabbitmq.com/docs/metadata-store)[[29]](https://www.rabbitmq.com/docs/partitions)。
- **结论 4（OTP 25 `prevent_overlapping_partitions` 补齐满连通不变量，却带来 $`O(k \cdot N^3)`$ 节点骤停泛洪）**：为防止非传递部分分区损坏 `global` 与 Mnesia，OTP 25（PR `#5611`）默认主动切断报告丢链的节点 [[10]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global.erl)[[21]](https://github.com/erlang/otp/pull/5611)。单条断链即触发 $`2(N-2)N = O(N^2)`$ 条控制消息，单节点骤停跃升至 $`O(N^3)`$，60 节点骤停 10 节点时 `lost_connection` 泛洪达 1,200,500 条（$`k(N-k)(N-k-1)^2`$），引发 `#6214` / `#6470` 的 `:global.sync` 挂死与 OOM 及 EMQX `#11593` 滚动重启分裂 [[22]](https://github.com/erlang/otp/issues/6214)[[23]](https://github.com/erlang/otp/issues/6470)[[30]](https://github.com/emqx/emqx/issues/11593)。
- **结论 5（OTP 23–29 `pg` 借 `data_publisher` 甩掉全局锁，升级需核验空组清理）**：OTP 23 新 `pg` 取消 `pg2` 全局锁与空组，仅允许本地进程入组并按 Scope 隔离覆盖网 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/pg.erl)[[20]](https://github.com/erlang/otp/pull/2524)；单次入组仅发 $`M - 1`$ 条异步增量，远端宕机本地清理且 0 广播。OTP 29.0 将其通用化为 `data_publisher` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/data_publisher.erl)[[24]](https://github.com/erlang/otp/pull/10426)，但在 29.0 初期因远端更新漏调 `ets:delete/2` 出现幽灵空组回归（`#11360`，由 `#11361` 修复） [[25]](https://github.com/erlang/otp/issues/11360)[[26]](https://github.com/erlang/otp/pull/11361)。

从四维视角看，本篇在结构上解剖 `#cstruct`、四张私有锁 ETS、DETS 32 阶伙伴块与 `data_publisher` 覆盖网；在时序上追踪 Wait-Die 抢锁与轻重 2PC、防重叠分区泛洪与 `pg` 增量收敛；在成本上量化 DETS 对齐损耗、热键重试放大、2PC 跨区 RTT 与 `global` 对 `pg` 的规模消息比；在演进上串联 1996 年电信机框 Mnesia 到 OTP 29 `data_publisher` 与 RabbitMQ 4.3 全 Raft 化的转型主线。

![分布状态四代演进：从全网强锁到分层一致性](assets/21-mnesia-pg-global-consistency/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `disc_only_copies` 不到 1 GiB 逻辑数据即撞顶？ | `ram/disc/disc_only`、`dc_dump_limit = 4`、DETS 伙伴分配 | `mnesia:table_info/2`、`dets:info/2` |
| 第 2 章 | 高并发事务为何反复重启？跨机房写为何慢百倍？ | 私有锁 ETS、Wait-Die `#cyclic` 退避、轻重 2PC | `mnesia:system_info(held_locks)`、`lock_queue` |
| 第 3 章 | 升 OTP 25 为何触发断连分裂？`pg` 如何解耦锁？ | `global` 锁、`prevent_overlapping_partitions`、`pg`/`data_publisher` | `global:info/0`、`pg:which_groups/1` |
| 第 4 章 | Mnesia 分区后为何绝不自愈？RabbitMQ 为何换引擎？ | 双向 `has_mnesia_down`、`majority` 局限、Khepri/Ra | `mnesia:system_info(running_db_nodes)` |
| 第 5 章 | 脑裂丢数、60 节点泛洪 OOM 与幽灵空组如何触发？ | Jepsen、OTP `#6214/#6470` + EMQX `#11593`、`#11360` + 算例 | `mnesia:subscribe/1`、`logger` 告警 |
| 第 6 章 | 上线前与脑裂现场按什么阈值止损与平滑迁移？ | 12 项量化核查、优雅退群与安全重载清单 | `global:disconnect/0`、`mnesia:set_master_nodes/1` |

---

## 第 1 章 · Mnesia 存储引擎与持久化管线：三种副本类型、日志转储与 DETS 2 GiB 硬天花板

### 1.1 `#cstruct` 元数据与三种副本类型的底层落地

Mnesia 源自 1996 年爱立信 AXD 301 电信交换机，用于在 BEAM 内嵌免序列化的分布式事务库 [[14]](https://www.erlang.org/doc/apps/mnesia/mnesia.html)。表元数据定义于 `mnesia.hrl` 的 `#cstruct` 记录，经特殊表 `schema` 在全集群复制：

```erlang
%% lib/mnesia/src/mnesia.hrl:85-103 (OTP 29.2, 节选核心字段)
-record(cstruct, {name, type = set,
                  ram_copies = [], disc_copies = [], disc_only_copies = [],
                  external_copies = [], majority = false,
                  local_content = false, attributes = [key, val],
                  frag_properties = [], cookie = ?unique_cookie}).
```

同一张表可在不同节点配置三类副本，底层引擎决定了各自的吞吐与容量边界：

- **`ram_copies`（纯内存 ETS）**：仅驻留本地 `ets`，无磁盘文件；读写对齐内存 ETS，重启后由 `mnesia_loader` 从他节点整表拉取，全集群掉电即清空。
- **`disc_copies`（ETS + `disk_log`）**：热数据全驻本地 `ets`，读操作零磁盘 I/O；已提交事务顺序追加 `LATEST.LOG`，再由 `mnesia_dumper` 归档至增量日志 `Tab.DCL` 或全量快照 `Tab.DCD`。容量受节点 RAM 约束而非 DETS 2 GiB 文件顶，代价是数 GiB 大表冷启动回放需数分钟。
- **`disc_only_copies`（纯磁盘 DETS `.DAT`）**：本地无常驻 ETS，读写直穿 `dets` 管理的 `Tab.DAT` 哈希文件。它省内存，却受限于反序列化开销与单文件 32-bit 偏移 2 GiB 硬顶。特殊表 `schema` 虽落盘为 `schema.DAT`，但仅存数十 KiB 元数据。

![四类存储副本对照：内存、落盘与 2 GiB 硬顶](assets/21-mnesia-pg-global-consistency/fig-02.svg)

### 1.2 `LATEST.LOG`、`PREVIOUS.LOG` 与 `mnesia_dumper` 写盘触发阈值

生产日志中频繁出现的 `Mnesia is overloaded: {dump_log, write_threshold}` 源于 `disc_copies` 的两级落盘管线。事务提交时 `mnesia_log:log/1`（异步）或 `mnesia_log:slog/1`（同步）向 `LATEST.LOG` 追加 `#commit` 记录 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_log.erl)；`mnesia_controller` 按 `mnesia_monitor.erl:718-745` 的两项默认阈值调度后台转储 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_controller.erl)：

- **写次数阈值 `dump_log_write_threshold = 1000`**：`LATEST.LOG` 每累计 1,000 条提交即触发 `async_dump_log(write_threshold)`。
- **时间阈值 `dump_log_time_threshold = 180,000 ms`（3 分钟）**：写入稀疏时每 3 分钟定时轮换一次日志。

转储启动后，`LATEST.LOG` 原子更名为 `PREVIOUS.LOG`，由单工作进程 `mnesia_dumper` 消费落盘 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_dumper.erl)。针对每张 `disc_copies` 表，`needs_dump_ets/1`（`mnesia_dumper.erl:1174-1193`）判定文件比值：

```erlang
%% lib/mnesia/src/mnesia_dumper.erl:1187-1192 (OTP 29.2)
Mul = case ?catch_val(dc_dump_limit) of
          {'EXIT', _} -> ?DumpToEtsMultiplier; % 4
          Val -> Val
      end,
DcdInfo#file_info.size =< (DclInfo#file_info.size * Mul)
```

满足 $`\text{size}(\text{Tab.DCD}) \le \text{size}(\text{Tab.DCL}) \times \text{dc\_dump\_limit}`$（默认 4）时，转储器放弃追加 `.DCL`，改调 `mnesia_log:ets2dcd(Tab)` 将整张内存 ETS 重写进 `Tab.DCD` 并清空旧 `.DCL`。该策略把冷启动重放压在表体积 25% 以内，却会在数百 MiB 热更新表上引发周期性整表写盘抖动；一旦下一轮 1,000 次写入先于上次转储到达，`mnesia_controller` 即报过载，需调大 `dump_log_write_threshold` 并启用 `dump_log_load_regulation = true` 对齐磁盘吞吐。

### 1.3 DETS 32 阶伙伴分配器与 2 GiB 硬天花板拆解

`disc_only_copies` 的 2 GiB 物理硬顶写在 `lib/stdlib/src/dets_utils.erl:470-577`：

```erlang
%% lib/stdlib/src/dets_utils.erl:470-471 & 572-576 (OTP 29.2)
-define(MAXBUD, 32).             % 2 GB is maximum file size
-define(MAXFREELISTS, 50000000). % Bytes reserved for the free lists (at end).

{ok, Addr} when Addr + ?POW(Pos0-1) > ?POW(?MAXBUD-1)-?MAXFREELISTS ->
    throw({error, {no_more_space_on_file, Head#head.filename}});
```

三层损耗令真实可用容量远低于名义 2 GiB：其一，`?POW(?MAXBUD - 1)` 锁定文件偏移上限为 $`2^{31} = 2,147,483,648\text{ B}`$（2.000 GiB）；其二，尾部硬性预留 `?MAXFREELISTS = 50,000,000` B（47.68 MiB）存放空闲链表，余下数据与槽表上限仅 2,097,483,648 B（1.953 GiB）；其三，Knuth 伙伴分配器把每条记录（ETF 载荷加约 16 B 集合头）向上对齐至 $`2^k`$ 字节块，再扣除约 8% 线性哈希段表开销（净余 1,929,684,956 B）。复算脚本给出各载荷下的理论撞顶容量：

| 单条 ETF 载荷 | 加 16 B 头部 | 伙伴块大小 | 块内浪费占比 | 理论最大记录数 | 撞墙时逻辑数据量（占 2 GiB） |
|---|---|---|---|---|---|
| 200 B | 216 B | 256 B | 21.88% | 7,537,831 条 | 1,437.7 MiB（70.2%） |
| 520 B | 536 B | 1,024 B | 49.22% | 1,884,457 条 | 934.5 MiB（45.6%） |
| 1,040 B | 1,056 B | 2,048 B | 49.22% | 942,228 条 | 934.5 MiB（45.6%） |
| 2,100 B | 2,116 B | 4,096 B | 48.73% | 471,114 条 | 943.5 MiB（46.1%） |

520 B 与 1,040 B 载荷刚好跨过 512 B / 1,024 B 对齐门槛，近半磁盘沦为空洞，逻辑数据刚过 0.913 GiB 即触壁。因 DETS 写缓存（默认滞留 3,000 ms 或 14,000 B）与 Mnesia 异步转储解耦，临近上限时前台 `mnesia:transaction/1` 仍可能先写 `LATEST.LOG` 并返回 `{atomic, ok}`，待后台丢写或重启修复时才抛出 `{no_more_space_on_file, Filename}` 令整个 Mnesia 无法启动。

![写盘日志转储与 DETS 伙伴分配：2 GiB 硬顶剖面](assets/21-mnesia-pg-global-consistency/fig-03.svg)

---

## 第 2 章 · `mnesia_locker` 悲观锁与 `mnesia_tm` 两阶段提交：Wait-Die 防死锁、轻重 2PC 与延迟成本

### 2.1 四张私有锁 ETS 表与读写锁的拓扑不对称

每节点单进程 `mnesia_locker` 在 `mnesia_locker.erl:87-94` 创建 4 张 `private` ETS 表串行受理全部本地与远端锁请求：

```text
mnesia_locker 私有 ETS 结构（每节点单进程串行受理）
├─ mnesia_held_locks   (ordered_set) : {{Oid, Lock, Tid}}             — 当前已授予的全部读/写/表锁
├─ mnesia_tid_locks    (ordered_set) : {{Tid, Oid, Op | {queued, Op}}} — 按 Tid 反查锁集合，用于批量释放
├─ mnesia_sticky_locks (set)         : {Tab, Node}                    — 表级粘滞锁归属节点
└─ mnesia_lock_queue   (bag, keypos2): #queue{oid, tid, op, pid, lucky} — 按 Oid 排队的等待事务
```

读锁与写锁的网络成本极不对称：读锁 `rlock/3` 仅向 `{Tab, where_to_read}` 指向的 1 个节点（优先本机）加锁，本地对象走 `lookup_in_client` 免二次拷贝；写锁 `wlock/3` / `rwlock/3` 则对 `{Tab, where_to_wlock}` 全部活跃副本加锁，其中 `get_wlocks_on_nodes/5`（`mnesia_locker.erl:883-895`）按「本地（0 RTT） → 排序后首个远端节点（同步等待 1 RTT） → 其余远端节点并行扇出（1 RTT）」两步拿锁防交叉死锁：

```erlang
%% lib/mnesia/src/mnesia_locker.erl:883-895 (OTP 29.2)
get_wlocks_on_nodes([Node | Tail], Orig, Store, Request, Oid) ->
    {?MODULE, Node} ! Request,
    ?ets_insert(Store, {nodes, Node}),
    receive_wlocks([Node], undefined, Store, Oid),
    case node() of
        Node -> get_wlocks_on_nodes(Tail, Orig, Store, Request, Oid);
        _ ->
            get_wlocks_on_nodes(Tail, Store, Request),
            receive_wlocks(Tail, Orig, Store, Oid)
    end;
get_wlocks_on_nodes([], Orig, _Store, _Request, _Oid) ->
    Orig.
```

因此 3 副本集群单次写锁固定消耗 2 个远端 RTT。若某表几乎仅由单节点写入，`mnesia:s_write/1` 粘滞写锁（`sticky_write`）可将锁留在本地，但异地并发写会经 `{switch, StickyNode, Req}` 触发 `unstick` 全表锁切换，反而放大往返。

### 2.2 Wait-Die 死锁预防、`#cyclic{}` 重试放大与第 10 轮序号同步

为绕开分布式死锁环检测，`mnesia_locker` 采用非抢占式 Wait-Die：每个事务持有 `#tid{counter, pid}`（`counter` 居首以便元组序比较）。锁冲突时 `allowed_to_be_queued(WaitForTid, Tid)`（`mnesia_locker.erl:429-437`）直接比较 `WaitForTid > Tid`：老事务（`Tid < WaitForTid`）入 `mnesia_lock_queue` 等待且释放时按 `Tid` 降序唤醒；新事务（`Tid > WaitForTid`）当场收到 `{not_granted, #cyclic{}}`，释放已有锁并进入 `mnesia_tm:restart/9` 保留原 `Tid` 重试。若目标键已有写锁排队，新读锁同样被拦截以防写饥饿（`mnesia_locker.erl:392-404`）。

每次重启按 `mnesia_lib:random_time(Retries, _)`（`mnesia_lib.erl:990-996`）计算退避毫秒数：

$$
D(r) = r^2 + U\left(1,\ \left\lfloor 500 \cdot \left(1 - \frac{50}{r^2 + 50}\right) \right\rfloor \right)\quad (\text{ms})
$$

若重试达第 10 轮（`Factor0 == 10`，`mnesia_tm.erl:964-971`），协调者向所有 `db_nodes` 广播 `{sync_trans_serial, Tid}` 拉齐全网计数器，防本机序号超前而反复被淘汰。复算脚本给出退避曲线：

| 重试轮次 $`r`$ | 固定底噪 $`r^2`$ | 随机上界 `MaxIntv` | 单次休眠区间（均值） | 累积平均退避（1..$`r`$） |
|---|---|---|---|---|
| 1 | 1 ms | 9 ms | 2–10 ms（6.0 ms） | 6.0 ms |
| 2 | 4 ms | 37 ms | 5–41 ms（23.0 ms） | 29.0 ms |
| 3 | 9 ms | 76 ms | 10–85 ms（47.5 ms） | 76.5 ms |
| 5 | 25 ms | 166 ms | 26–191 ms（108.5 ms） | 262.0 ms |
| 8 | 64 ms | 280 ms | 65–344 ms（204.5 ms） | 780.5 ms |
| 10 | 100 ms | 333 ms | 101–433 ms（267.0 ms） | 1,283.5 ms |

$`K`$ 个并发写抢占同一热键时，全波次串行化最坏触发 $`K(K+1)/2`$ 次尝试与 $`K(K-1)/2`$ 次 `#cyclic{}` 中止：$`K = 4`$ 放大 2.50x（6 次重启），$`K = 8`$ 放大 4.50x（28 次），$`K = 16`$ 放大 8.50x（120 次），$`K = 32`$ 放大 16.50x（496 次）。事务体内的发消息或外部 RPC 都会随重启重复执行；先 `mnesia:read/1` 后 `mnesia:write/1` 极易撞锁升级，改用 `mnesia:wread/1` 直接持写锁可消去此类重启。

### 2.3 `mnesia_tm` 轻重两阶段提交协议与跨节点 RTT 成本对照

事务体返回后，`lib/mnesia/src/mnesia_tm.erl:1174-1785` 依表副本对称性、是否涉及 `schema` 与同步级别选择 5 条提交协议与 2 条脏写路径 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_tm.erl)：

- **`read_only`**：仅向涉锁节点 `rpc:abcast` 发 `{Tid, simple_commit}` 放锁，零落盘、零等待 RTT。
- **`sym_trans` / `sync_sym_trans`（对称副本轻量 2PC）**：所涉全部表在各节点存储类型一致且无 `schema` 变更时启用。阶段 1 发 `ask_commit` 收全员 `vote_yes`（1 RTT）；阶段 2 `sym_trans` 异步广播 `do_commit` 后本地写 OS 页缓存返回，`sync_sym_trans` 则经 `mnesia_log:slog/1` 执行 `disk_log:sync` 并等待远端确认（多 1 RTT 与 1 次 `fsync`）。
- **`asym_trans` / `sync_asym_trans`（非对称 / Schema 重型 2PC）**：任一表跨节点副本类型不同、开启 `majority = true` 或改 `schema` 时自动降级（`mnesia_tm.erl:1544-1717`）。流程拉长为三轮同步：`ask_commit`（记 `presume_abort` → `vote_yes`）→ `pre_commit`（记 `unclear` 至 `DECISION_TAB.LOG` → `acc_pre_commit`）→ `committed`（落 `committed` 生效，`sync_asym_trans` 再等 `schema_commit` 回执）。
- **`async_dirty` / `sync_dirty`**：彻底绕过 `mnesia_locker` 与 2PC，`async_dirty` 本地写完即返（0 远端 RTT），`sync_dirty` 等待远端落本地副本（1 RTT），以放弃隔离性与原子性换吞吐。

![锁冲突与重型 2PC 时序：新事务让路与三轮落盘](assets/21-mnesia-pg-global-consistency/fig-04.svg)

以 3 副本表（1 本地 + 2 远端）、本地内存写 0.05 ms、单次 `fsync` 1.5 ms 复算三种网络延迟下的端到端耗时：

| 写协议 | 远端串行 RTT | 同步 `fsync` | 同机房 LAN（0.5 ms） | 跨 AZ（2.0 ms） | 跨地域 WAN（25.0 ms） |
|---|---|---|---|---|---|
| `async_dirty` | 0 RTT | 0 | 0.05 ms（1.0x） | 0.05 ms（1.0x） | 0.05 ms（1.0x） |
| `sync_dirty` | 1 RTT | 0 | 0.55 ms（11.0x） | 2.05 ms（41.0x） | 25.05 ms（501.0x） |
| `sym_trans` | 3 RTT | 0 | 1.55 ms（31.0x） | 6.05 ms（121.0x） | 75.05 ms（1,501.0x） |
| `sync_sym_trans` | 4 RTT | 1 | 3.55 ms（71.0x） | 9.55 ms（191.0x） | 101.55 ms（2,031.0x） |
| `asym_trans` | 4 RTT | 0 | 2.05 ms（41.0x） | 8.05 ms（161.0x） | 100.05 ms（2,001.0x） |
| `sync_asym_trans` | 5 RTT | 2 | 5.55 ms（111.0x） | 13.05 ms（261.0x） | 128.05 ms（2,561.0x） |

仅把某表一个节点的副本从 `disc_copies` 改为 `ram_copies`，就会令全集群事务静默降级为 `asym_trans` 多花 1 RTT；而跨 25 ms WAN 复制同步事务时单次耗时突破 100 ms，持锁时间拉长 20 倍以上，极易与 Wait-Die 热键冲突共振引发超时雪崩。

---

## 第 3 章 · `global` 强一致注册表、全连接防重叠分区与 OTP 23–29 新 `pg` / `data_publisher`

### 3.1 `global_name_server` 全局锁协议、冲突消解与 `global_group` 切分边界

`kernel` 内置的两套跨节点命名机制代表了强一致与最终一致的分水岭 [[10]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global.erl)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/pg.erl)。`global` 由每节点 `global_name_server` 维护 7 张 `protected` ETS 表（`global_locks`、`global_names`、`global_names_ext`、`global_pid_names`、`global_pid_ids`、`global_lost_connections`、`global_node_resources`，见 `global.erl:810-818`）。因 `global_names` 启用 `{read_concurrency, true}`，`global:whereis_name/1` 可零网络直读本地 ETS；但每次注册或注销都要执行全网同步锁（`global.erl:1730-1796`）：

1. 先向 `the_boss(Nodes) -> lists:max(Nodes)`（节点名字典序最大者）申请锁，防止多节点并发抢锁活锁；
2. 随后向全集群 `[node() | Known]` 执行 `gen_server:multi_call` 加锁；任一节点拒锁即全量 `del_lock` 回滚，并按 `random_sleep/1`（`global.erl:3216-3229`）从 250 ms 逐轮翻倍退避至 500、1,000、2,000、4,000 ms，第 6 轮起封顶 8,000 ms；
3. 持锁后广播名表更新、建立跨节点 PID 监视器，再全网释放锁。单次无冲突 `global:register_name/2` 在 $`N`$ 节点上消耗 $`6N - 4`$ 条控制消息（10 节点 56 条，60 节点 356 条，100 节点 596 条）。分区愈合交换名表遇同名冲突时，默认回调 `random_exit_name/3` 会随机强杀其中一个进程（`exit(Pid, kill)`） [[17]](https://www.erlang.org/doc/apps/kernel/global.html)。

面对 30–50 节点以上规模，`lib/kernel/src/global_group.erl` 允许静态划分子命名空间（`-kernel global_groups [...]`），把全连接同步收敛在单子组 $`G`$ 个节点内 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global_group.erl)；但它要求全网静态配置严格一致，且孤立节点仍连通外组时可能返回过期视图，在弹性容器场景下落地门槛较高。

### 3.2 OTP 25 `prevent_overlapping_partitions`：堵住非传递分区漏洞与 $`O(k \cdot N^2)`$ 泛洪代价

OTP 24 及之前，`global` 与 Mnesia 均默认底层网络要么满连通、要么彻底割裂。一旦出现「A-B 通、B-C 通、A-C 断」的非传递重叠分区，B 会向 A 与 C 交叉传递不同锁和名表变更，导致即便 A-C 链路日后恢复，`global` 内部状态仍永久不一致。

2022 年 PR `#5611` 引入 `prevent_overlapping_partitions`（`?pop_vsn = 7`，OTP 25 起默认开启），核心位于 `global.erl:1007-1050` 与 `1470-1565`：

```erlang
%% lib/kernel/src/global.erl:1470-1545 (OTP 29.2, 节选核心裁决路径)
handle_info({lost_connection, NodeA, XCreationA, OpIdA, NodeB} = Msg,
            #state{conf = #conf{connect_all = true, prevent_over_part = true}} = S0) ->
    LcKey = {NodeA, NodeB},
    S1 = case get_lost_connection_info(LcKey) of
             {XCreationA, OpId, _Tmr} when OpIdA =< OpId -> S0;
             {_, _, Tmr} ->
                 gns_volatile_multicast(Msg, NodeA, ?pop_vsn, true, S0),
                 save_lost_connection_info(LcKey, XCreationA, OpIdA, Tmr),
                 RmNode = case node() == NodeB of false -> NodeB; true -> NodeA end,
                 gns_volatile_send(RmNode, {remove_connection, node()}),
                 handle_nodedown(RmNode, S0, NDType)
         end,
    {noreply, S1}.
```

节点 A 探测到与 B 断连后，经 `gns_volatile_multicast`（`[noconnect]`）向其余已知节点泛洪 `{lost_connection, NodeA, XCreationA, OpIdA, NodeB}`（去重缓存留存 1 小时）；首次收到的旁观节点先二次全网转发以防漏收，再向 `NodeB` 发 `{remove_connection, node()}` 并将其踢出本地视图。因单链中断时 A 与 B 双向均发报，所有旁观节点最终把 A、B 两端同时踢出主子群，以多断连接换取剩余节点严格满连通。

![防重叠分区切割拓扑：丢链泛洪拆出满连通子群](assets/21-mnesia-pg-global-consistency/fig-05.svg)

这套强硬切割机制带来了平方至立方级的规模放大：单条链路断开触发 $`2(N - 2)N = O(N^2)`$ 条控制消息；1 个节点突发骤停令其余 $`N - 1`$ 节点齐报并互转，消息量增至 $`(N - 1)[(N - 2) + (N - 2)\max(N - 3, 0)] = O(N^3)`$；若 $`k`$ 个节点同时未优雅退群地重启，按 $`k(N - k)(N - k - 1)^2`$ 计，泛洪规模呈 $`O(k \cdot N^3)`$ 膨胀（按固定比例重启时达 $`O(N^4)`$）。OTP 25.1 同步提供的 `global:disconnect/0`（`global.erl:715-764`）可在节点下线前主动通知对端安全清理而不触发 `lost_connection` 广播 [[17]](https://www.erlang.org/doc/apps/kernel/global.html)。

### 3.3 从 `pg2` 到 OTP 23 `pg` 与 OTP 29 `data_publisher`：无锁最终一致覆盖网

旧版 `pg2` 依托 `global:trans` 全局锁维护成员组、支持远端入组与空组，不仅在高频变动下锁死全集群，还在分区合并时引发已删空组复活。OTP 23（PR `#2524`，Maxim Fedorov）推出无锁新 `pg` 并在 OTP 24 移除 `pg2`；OTP 29.0（PR `#10426`）更将其分布式复制内核抽象为通用行为模块 `data_publisher`，`pg` 作为其 `version() -> 1` 回调实现。五项设计使其天然适应百节点规模：

- **仅本地入组与本地监视**：`pg:ensure_local/1`（`pg.erl:662-674`）拒绝远端 PID 入组。本机 Scope 进程只监视本地成员，节点间只维持 1 条 Scope 级 `{'DOWN', peer}` 监视链，消除跨节点成员监视风暴。
- **消灭空组**：空组与不存在组等价，省去 `create/1` 与 `delete/1`，从定义消除分区合并空组复活。
- **多 Scope 覆盖网隔离**：每个 Scope 对应独立 `gen_server` 与 `{read_concurrency, true}` ETS（存 `{Group, AllPids, LocalPids}`），仅在启动同名 Scope 的 $`M`$ 个节点间同步 [[18]](https://www.erlang.org/doc/apps/kernel/pg.html)。
- **增量异步广播 + 差量自收敛**：`data_publisher:do_update/2`（`data_publisher.erl:330-334`）更新本地 ETS 后，向同 Scope 的 $`M - 1`$ 对端以 `[noconnect]` 异步发送 `{update, self(), Update}`（不用 `nosuspend` 防缓冲区满丢更新），零锁零回执。远端节点宕机时，存活节点本地收到 `{'DOWN', peer}` 直接调 `pg:data_diff(LocalState, #{})` 清理成员，网络广播为 0 条；重连时 `nodeup` 触发 `discover` 与 `local_data` 差量对齐，实现强最终一致。
- **事件订阅与滚动版本转译**：OTP 25.1 新增 `pg:monitor_scope/1` / `pg:monitor/2` 推送成员变更事件；OTP 29.0 通过 `translate_update/3` 与 `translate_local_data/3`（`pg.erl:565-635`）自动向 OTP 27/28 旧节点转译 v0 格式，支持零停机滚动升级 [[19]](https://www.erlang.org/doc/apps/kernel/data_publisher.html)。

下表由复算脚本对比不同集群规模下 `global` 与 `pg` 的控制消息量级：

| 集群规模 $`N`$ | 1 次 `global` 注册 | OTP 25 单链断连泛洪 | OTP 25 单节点骤停泛洪 | 1 次 `pg` 入组（全网） | 1 次 `pg` 入组（10 节点 Scope） |
|---|---|---|---|---|---|
| 3 节点 | 14 条 | 6 条 | 2 条 | 2 条 | 2 条 |
| 10 节点 | 56 条 | 160 条 | 576 条 | 9 条 | 9 条 |
| 30 节点 | 176 条 | 1,680 条 | 22,736 条 | 29 条 | 9 条 |
| 60 节点 | 356 条 | 6,960 条 | 198,476 条 | 59 条 | 9 条 |
| 100 节点 | 596 条 | 19,600 条 | 950,796 条 | 99 条 | 9 条 |

![注册与进程组四方案对照：锁范围、一致语义与拐点](assets/21-mnesia-pg-global-consistency/fig-06.svg)

---

## 第 4 章 · 分区脑裂机理与架构演进：为什么 Mnesia 绝不自愈，以及 RabbitMQ 转向 Khepri / Ra

### 4.1 `mnesia_monitor` 双向宕机判定与 `inconsistent_database` 不可自愈机理

只要网络分区持续超过 `net_ticktime`（默认 60 s，详参相邻篇 ERL-20），两侧节点分别记录对端 `mnesia_down` 并继续接受本地写；链路恢复后，Mnesia 永远不会自动合并分叉数据。判定逻辑位于 `mnesia_monitor.erl:825-857`：

```erlang
%% lib/mnesia/src/mnesia_monitor.erl:825-857 (OTP 29.2, 节选)
detect_inconcistency(Nodes, Context) ->
    Downs = [N || N <- Nodes, mnesia_recover:has_mnesia_down(N)],
    {Replies, _} = rpc:multicall(Downs, ?MODULE, has_remote_mnesia_down, [node()]),
    report_inconsistency(Replies, Context, ok).

has_remote_mnesia_down(Node) ->
    case {mnesia_recover:has_mnesia_down(Node), mnesia_recover:get_master_nodes(schema)} of
        {true, []} -> {true, node()};
        _          -> {false, node()}
    end.
```

收到 `nodeup` 后，`check_mnesia_down/2` 经 RPC 核验对端是否同样记过本机宕机且未设 `schema` 主节点；双向为真即广播 `{inconsistent_database, running_partitioned_network, Node}` 并保持视图分裂。其无法自愈的根因有二：

- **缺少任期与线性日志索引**：无主对等 2PC 只对「当下活跃集合」提交，分区两侧将对方移出 `where_to_write` 后各自演进历史，重连时缺乏 Raft Term/Index 裁决合法主线。
- **`majority = true` 仅作写前检查而非共识**：`mnesia_locker:check_majority/2`（`mnesia_locker.erl:700-716`）要求活跃副本过半否则返回 `{aborted, {no_majority, Tab}}`。但它令所有写降级为更慢的 `asym_trans`，防不住超时窗口前的脏写，且恢复后少数派仍因双向记宕机而报 `inconsistent_database`，仍需人工停止弱侧、调 `mnesia:set_master_nodes/1` 重启重载或 `mnesia:force_load_table/1`（以丢弃一侧为代价）。

![Mnesia 分区脑裂状态机：双向记宕机锁死自动愈合](assets/21-mnesia-pg-global-consistency/fig-07.svg)

### 4.2 工业界的三条突围路线：RabbitMQ 迁往 Khepri / Ra 与 EMQX 分层复制

面对公有云网络分区的常态化，BEAM 生态分化出三条务实架构路径：

1. **RabbitMQ：彻底移除 Mnesia，全栈迁往基于 Ra（Raft）的 Khepri**
   RabbitMQ 在 Mnesia 时代堆叠的 `pause_minority`、`pause_if_all_down` 与 `autoheal` 均以重启输家并整库覆盖为手段，既易在重载期拖垮内存与 CPU，也无法消除检测窗口内的确认写丢失。团队随后用纯 Erlang 实现 Raft 引擎 Ra，并在 Ra 之上构建树状持久化元数据状态机 Khepri：所有拓扑、用户、权限与策略变更经唯一 Leader 序列化写入顺序 WAL，凑齐 $`\lfloor N/2 \rfloor + 1`$ 多数派即提交；少数派在分区期自动拒写防脑裂，重连后按 Raft 日志索引增量追平，无需重启或抹盘。Khepri 于 RabbitMQ 4.0 生产可用、4.2 成为默认，并在 RabbitMQ 4.3.0 彻底移除 Mnesia 与全部 Mnesia 时代分区处理策略，使元数据、Quorum Queues 与 Streams 统一运行在 Raft 多数派语义之上 [[28]](https://www.rabbitmq.com/docs/metadata-store)[[29]](https://www.rabbitmq.com/docs/partitions)。
2. **EMQX：Core / Replicant 读写分层（Mria / RLOG）**
   将集群拆为 3–5 台承担强一致写入的 Core 节点与可水平扩至数十台的无状态接入 Replicant 节点，通过异步流式复制日志（RLOG）向 Replicant 推送路由表只读副本，避开全集群 `mnesia_locker` 写锁与 `global` 满连通风暴。
3. **状态彻底拆层**：临时成员路由与订阅交由无锁自愈的 `pg` / `data_publisher`；百兆级强一致控制面用 Ra / Khepri；GB–TB 级增长业务直接外置 PostgreSQL、FoundationDB 或 TiKV，让 BEAM 专注高并发调度与容错。

### 4.3 分布式状态组件工程选型决策树

选型顺序可浓缩为三道闸门：仅在进程存活期有效且接受短暂最终一致的成员发现，直接用 `pg` / `data_publisher`；强一致持久化若超百兆或需复杂查询，外置专业数据库；百兆内控制面元数据在云上分区环境选 Ra / Khepri，仅在节点不超过 5 台、受控低抖动局域网且具备脑裂裁决演练时保留 Mnesia `disc_copies`，并避免增长型表使用 `disc_only_copies`。

![分布状态组件选型树：先判一致语义与容量再定引擎](assets/21-mnesia-pg-global-consistency/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：Mnesia 分区丢数、`global` 断连风暴与 `pg` 幽灵空组

以下三起公开事故均取自一手测试报告与 Erlang/OTP、EMQX 官方 Issue，覆盖 Mnesia 脑裂丢数、`global` 防重叠分区泛洪与 OTP 29 `pg` 迁移回归；末节以明确声明的示意算例量化 10 节点跨区集群的锁放大、DETS 撞顶与控制面风暴。

### 5.1 【公开事故】Jepsen / RabbitMQ 网络分区脑裂、35.0% 确认消息丢失与移除 Mnesia 迁移 Khepri（2014–2026）

- **现象与一手证据**：2014 年 6 月，Kyle Kingsbury（Aphyr）发布《Jepsen: RabbitMQ》实测报告 [[27]](https://aphyr.com/posts/315-jepsen-rabbitmq)。5 节点集群（`rabbit@n1`–`n5`）启用 `pause_minority` 与镜像队列，每 60 秒随机对半切割网络、持续 60 秒后修复，全程 360 秒。日志录得 Mnesia 脑裂告警：

```text
=ERROR REPORT==== 10-Apr-2014::13:16:45 ===
Mnesia(rabbit@n1): ** ERROR ** mnesia_event got {inconsistent_database, running_partitioned_network, rabbit@n3}
```

校验显示：3,747 次入队尝试中，2,358 条成功出队，24 条重复投递，28 条不确定写恢复，1,312 条已向客户端确认的消息永久丢失（35.01%）。

- **机制根因**：`pause_minority` 依赖 `net_ticktime` 与 Mnesia 监控回调感知失联，超时窗口期内少数派持续确认写入；分区恢复后因 Mnesia 缺少 Raft 任期与安全截断，不论 `pause_minority` 还是 `autoheal` 均靠抹除输家侧并全量覆盖恢复，令窗口期已确认数据永久消失。
- **修复与演进**：短期改为检测少数派后立刻强断客户端 TCP 缩短窗口，长期则以 Ra/Raft 打造 Quorum Queues 与 Khepri，直至 RabbitMQ 4.3.0 彻底移除 Mnesia 与 Mnesia 时代全部分区策略 [[28]](https://www.rabbitmq.com/docs/metadata-store)[[29]](https://www.rabbitmq.com/docs/partitions)。

### 5.2 【公开事故】EMQX 与 60+ 节点集群升级 OTP 25 遇 `global` `prevent_overlapping_partitions` 分裂与泛洪（`emqx/emqx#11593` 及 `erlang/otp#6214` / `#6470`，2022–2023，与 ERL-20 5.3 跨篇呼应）

- **现象与一手证据**：2023 年 9 月 `emqx/emqx#11593` 报告 EMQX 5.2.0 在 Kubernetes 上以 2 分钟间隔逐一重启 3 节点集群，因底层升级 OTP 25 刷出 `in order to prevent overlapping partitions` 告警并陷入持久分裂 [[30]](https://github.com/emqx/emqx/issues/11593)。更大规模下，`erlang/otp#6214` / `#6470`（60+ 节点升 OTP 25 / 25.1 后并发滚动部署 10–15 节点触发断连与 OOM，且曾因漏写 `-kernel` 致开关静默失效）[[22]](https://github.com/erlang/otp/issues/6214)[[23]](https://github.com/erlang/otp/issues/6470) 已在 [ERL-20 第 5.3 节](./20-distribution-protocol-epmd-net-tick.md)拆解 `+zdbbl` 缓冲派生层；本节聚焦 `global` 控制面二次转发泛洪与集群拓扑分裂。
- **机制根因**：`global.erl:1470-1545` 在断连时执行全网 `lost_connection` 二次转发泛洪。OTP 维护者 Rickard Green 在 `#6470` 证实断连控制消息量随节点数急剧膨胀；60 节点骤停 10 节点即产生 1,200,500 条泛洪消息，挤爆分布缓冲区与进程堆。
- **修复与启示**：EMQX 自 5.2.1（PR `#11595`）起默认写入 `-kernel prevent_overlapping_partitions false` 交由上层 Mria/Ekka 治理；依赖 `global` 或 Mnesia 的集群则保持防护并在停机前调 `global:disconnect/0`，单批重启压至 1–2 节点。

### 5.3 【公开事故】Erlang/OTP 29.0 `pg` 迁至 `data_publisher` 回归幽灵空组泄漏与 ETS 膨胀（`erlang/otp#11360` / PR `#11361`，2026）

- **现象与一手证据**：2026 年 7 月，`erlang/otp#11360` 报告 OTP 29.0（Kernel 11.0）回归：4 节点集群中远端节点退出或其最后成员离开动态进程组后，其余节点调 `pg:get_members/2` 返回 `[]`，`pg:which_groups/1` 却永久列出空组名，令依赖 `which_groups/1` 的服务注册表持续积攒幽灵条目并引发 ETS 慢性泄漏 [[25]](https://github.com/erlang/otp/issues/11360)[[26]](https://github.com/erlang/otp/pull/11361)。
- **机制根因**：OTP 29.0（PR `#10426`）把 `pg` 迁至 `data_publisher` 时，`pg.erl` 本地更新子句在清空后调 `ets:delete(Scope, Group)`，远端更新子句却漏掉判空分支直接写回 `{Group, [], Local}`。PR `#11361` 补齐删行逻辑（现见 OTP 29.2 `pg.erl:518-531`）：

```erlang
%% lib/kernel/src/pg.erl:518-531 (OTP 29.2，含 PR #11361 修复后)
update_global_view_and_notify(Node, [{Group, Add, Remove} | Tail], Subscriptions, {Scope, Monitors}) ->
    case ets:lookup(Scope, Group) of
        [{_Group, All, Local}] ->
            case Add ++ (All -- Remove) of
                [] -> ets:delete(Scope, Group);
                NewAll -> ets:insert(Scope, {Group, NewAll, Local})
            end;
        _ -> ets:insert(Scope, {Group, Add, []})
    end,
    _ = notify(Group, Add, Remove, Subscriptions),
    update_global_view_and_notify(Node, Tail, Subscriptions, {Scope, Monitors}).
```

- **修复与启示**：PR `#11361` 于 2026 年 8 月合入 Kernel 11.0.4（OTP 29.1/29.2）并补 `empty_group_by_remote_leave` 回归测试。升级 OTP 29 时直接采用 Kernel 11.0.4+ 并校验 `pg` ETS 行数与 `which_groups/1` 一致。

### 5.4 【示意】10 节点跨机房集群的 Wait-Die 锁重试放大、DETS 2 GiB 撞顶与 `global` vs `pg` 同步风暴算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，全部数值由复算脚本按 OTP 29.2 公式生成）。

- **场景设定**：10 节点跨 2 个可用区（每区 5 台），跨 AZ RTT 为 2.5 ms，本地操作 0.05 ms，`fsync` 1.5 ms；业务混用 Mnesia 3 副本表、`disc_only_copies` 会话表、`global` 与 `pg`。
- **热键 Wait-Die 放大**：3 副本跨 AZ 下，单次无冲突 `sym_trans` 为 7.55 ms，`sync_sym_trans` 为 11.55 ms，`sync_asym_trans` 为 15.55 ms。8 并发请求同刻写同一计数键时，Wait-Die 串行化最坏触发 36 次尝试与 28 次 `#cyclic{}` 中止（4.50x 放大）；队尾事务经历 7 轮退避，仅 `random_time/2` 平均休眠即达 576.0 ms，叠加 8 轮提交后尾延迟升至约 668.4 ms（单次写的 57.9 倍）。
- **DETS 提前撞顶**：平均 520 B 载荷的会话表经 16 B 头部补齐至 1,024 B 伙伴块（浪费 49.22%），扣除 50,000,000 B `MAXFREELISTS` 与 8% 哈希槽后净空间 1,929,684,956 B 仅存 1,884,457 条记录，逻辑数据仅达 0.913 GiB（名义 2 GiB 的 45.6%）即触发 `{no_more_space_on_file, Filename}`。
- **滚动重启控制面对比**：未调 `global:disconnect/0` 直接同时重启 3 节点时，存活 7 节点因防重叠分区泛洪 756 条消息（单链抖动 160 条）；同一脚本套用到 60 节点同时重启 10 节点时，泛洪量跃升至 1,200,500 条。而同拓扑下的 `pg` / `data_publisher` 在 3 节点骤停时仅由存活节点本地 `{'DOWN', peer}` 触发 `data_diff/2` 清理，跨节点广播为 0 条，重连后按 `discover` / `local_data` 增量对齐。

![十节点集群故障对照：丢链泛洪风暴与局部增量收敛](assets/21-mnesia-pg-global-consistency/fig-09.svg)

---

## 第 6 章 · Runbook：分布式一致层巡检、脑裂止损与平滑迁移清单

- [ ] **订阅 Mnesia 系统事件并接入即时告警**：在常驻守护进程注册 `mnesia:subscribe(system)`，捕获 `{inconsistent_database, Context, Node}` 与 `{mnesia_overload, Details}`；命中任意 1 条 `inconsistent_database` 即定级 P1 并冻结自动发布，在未确认权威侧前暂缓重启节点。
- [ ] **巡检全集群 Mnesia 活跃节点视图一致性**：在各节点并发读取 `mnesia:system_info(running_db_nodes)` 与 `db_nodes`；预期全网返回一致集合。若多台节点返回互不包含的子集，确认已处活跃脑裂态，立即按业务主线或外部仲裁锁定唯一主分区。
- [ ] **监控 `disc_only_copies` 文件大小并设 1.2 GiB 迁移红线**：定时采集 `dets:info(Tab, file_size)` 与 `no_objects`；单文件超 1.2 GiB（约可用上限 61%）即预警，在达 1.6 GiB 前完成分片或迁移至 `disc_copies` / 外部数据库，避开 1.953 GiB 硬壁与静默丢写。
- [ ] **核查 `mnesia_locker` 锁持有与排队积压**：每 30 秒采样 `length(mnesia:system_info(held_locks))`、`length(mnesia:system_info(lock_queue))` 及 `transaction_restarts` 增速；`lock_queue` 持续大于 50 或重启率（`restarts / commits`）超 15% 时，排查热键读写锁升级（改 `read` 为 `wread`）、长事务外部 RPC 与全表锁。
- [ ] **校准 `mnesia_dumper` 落盘阈值防 `mnesia_overload`**：核查 `dump_log_write_threshold`（默认 1,000）与 `dc_dump_limit`（默认 4）；高频写 `disc_copies` 集群频报 `{dump_log, write_threshold}` 时，调大阈值至 10,000–50,000 并开启 `dump_log_load_regulation = true`，同步监控 `.DCL` / `.DCD` 体积比防整表重写抖动。
- [ ] **审计所有 Mnesia 表的副本对称性与 `majority` 标记**：遍历 `mnesia:system_info(tables)` 检查各节点副本类型分布；性能敏感事务表保持全副本存储类型对称以走 `sym_trans`，核心元数据表启用 `{majority, true}` 拦截少数派写，并预留 `asym_trans` 多出的 1 RTT 延迟预算。
- [ ] **定期演练脑裂人工裁决与安全重载 SOP**：演练标准恢复流程——先停少数派节点 Mnesia，在权威节点执行 `mnesia:set_master_nodes([MasterNode])`，再重启少数派节点（备份后清旧表强制重拉），对齐后将 `master_nodes` 恢复为 `[]`；避免未评估分叉即批量执行 `mnesia:force_load_table/1`。
- [ ] **核验 `prevent_overlapping_partitions` 实际生效值**：通过 `application:get_env(kernel, prevent_overlapping_partitions)` 确认生效配置（防漏写 `-kernel` 被忽略）；依赖 `global` 或 Mnesia 的集群保持 `true`，超 50 节点且由独立共识层管理成员的集群在压测后全网统一配 `-kernel prevent_overlapping_partitions false`。
- [ ] **将 `global:disconnect/0` 写入容器 `PreStop` 优雅下线钩子**：开启防重叠分区的集群在滚动发布与 Pod `PreStop` 中先调 `global:disconnect/0`，并限制单批重启不超过 1–2 个节点（间隔 ≥2 倍 `net_setuptime`），消除大规模重启触发的 $`O(k \cdot N^3)`$ `lost_connection` 泛洪。
- [ ] **用 `pg` 多 Scope 替换遗留 `global` 高频动态注册**：审计 `global:registered_names()` 规模与写频率；注册数超 1,000 或写速率超 50 次/秒的动态会话与路由迁往按业务切分的 `pg` Scope，并以 `pg:monitor_scope/1` 替代定时轮询。
- [ ] **核验 OTP 29 集群 `kernel` 版本防 `#11360` 幽灵空组**：执行 `application:get_key(kernel, vsn)`；处于 OTP 29.0（Kernel 11.0.0–11.0.3）的节点升级至含 PR `#11361` 的 Kernel 11.0.4+（OTP 29.1/29.2），并巡检 `ets:info(Scope, size)` 与 `length(pg:which_groups(Scope))` 差值确认零空组残留。
- [ ] **制定 Mnesia 向 Ra / Khepri 或外部库迁移的灰度验收基线**：跨 AZ、超 5 节点或发生过脑裂的控制面参考 RabbitMQ 4.0 → 4.3 路径迁移——以 3 或 5 奇数节点部署 Ra/Khepri，校验多数派写与磁盘 `fsync` 延迟，通过 90 秒断网与骤停故障注入验收自动追平后再切流下线 Mnesia。

---

## 延伸阅读

- 本书相邻篇：[ERL-14 ETS 并发存储引擎](./14-ets-concurrency-tables-decentralized.md)、[ERL-16 Link、Monitor 与 Exit 信号](./16-links-monitors-exit-signals.md)、[ERL-18 监督树与容错边界](./18-supervision-trees-let-it-crash.md)、[ERL-20 Erlang Distribution、EPMD 与全连接瓶颈](./20-distribution-protocol-epmd-net-tick.md)、[ERL-22 无侵入生产追踪与 Crash Dump](./22-tracing-recon-crash-dumps-observer.md)。
- 兄弟书参考：[分布式算法演进录](https://zyaochen.github.io/distributed-algorithms/)（2PC、Raft 多数派、分区模型与成员协议演进）、[SRE-Data](https://zyaochen.github.io/sre-data/)（分布式存储复制、脑裂治理与容量规划）、[SRE-Control](https://zyaochen.github.io/sre-control/)（过载保护与反馈控制）。

---

## 参考文献

[1] Erlang/OTP Team. `lib/mnesia/src/mnesia.hrl` — `#tid`, `#cstruct`, `#commit`, `#decision` & `#cyclic` Records (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia.hrl](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia.hrl)

[2] Erlang/OTP Team. `lib/mnesia/src/mnesia_locker.erl` — Lock ETS Tables, Wait-Die `allowed_to_be_queued` & `get_wlocks_on_nodes` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_locker.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_locker.erl)

[3] Erlang/OTP Team. `lib/mnesia/src/mnesia_tm.erl` — `multi_commit` Protocols, `dirty` Path & Transaction Restart (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_tm.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_tm.erl)

[4] Erlang/OTP Team. `lib/mnesia/src/mnesia_log.erl` — `LATEST.LOG`, `PREVIOUS.LOG`, `DECISION_TAB.LOG` & DCD/DCL Logging (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_log.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_log.erl)

[5] Erlang/OTP Team. `lib/mnesia/src/mnesia_dumper.erl` — `needs_dump_ets` & `dc_dump_limit` DCL/DCD Compaction (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_dumper.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_dumper.erl)

[6] Erlang/OTP Team. `lib/mnesia/src/mnesia_controller.erl` — Log Dump Scheduling, `force_load_table/1` & `merge_schema/0` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_controller.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_controller.erl)

[7] Erlang/OTP Team. `lib/mnesia/src/mnesia_monitor.erl` — `default_env` Thresholds & `detect_partitioned_network` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_monitor.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_monitor.erl)

[8] Erlang/OTP Team. `lib/mnesia/src/mnesia_lib.erl` — `random_time/2` Wait-Die Restart Backoff Formula (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_lib.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/mnesia/src/mnesia_lib.erl)

[9] Erlang/OTP Team. `lib/stdlib/src/dets_utils.erl` — `MAXBUD = 32`, `MAXFREELISTS = 50000000` & Buddy Allocator Limit (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/dets_utils.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/dets_utils.erl)

[10] Erlang/OTP Team. `lib/kernel/src/global.erl` — Global Locks, `the_boss`, `prevent_overlapping_partitions` & `disconnect/0` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global.erl)

[11] Erlang/OTP Team. `lib/kernel/src/global_group.erl` — Static Namespace Partitioning for `global` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global_group.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global_group.erl)

[12] Maxim Fedorov & Erlang/OTP Team. `lib/kernel/src/pg.erl` — Eventually Consistent Scoped Process Groups on `data_publisher` (OTP 29.2, 2020–2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/pg.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/pg.erl)

[13] Zeyu Zhang & Erlang/OTP Team. `lib/kernel/src/data_publisher.erl` — Generalized Eventually Consistent Replicated Data Behavior (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/data_publisher.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/data_publisher.erl)

[14] Erlang/OTP Team. `mnesia` Application API Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/mnesia/mnesia.html](https://www.erlang.org/doc/apps/mnesia/mnesia.html)

[15] Erlang/OTP Team. Mnesia System Information — Recovery from Network Partitions & Dumping Logs (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/mnesia/mnesia_chap7.html](https://www.erlang.org/doc/apps/mnesia/mnesia_chap7.html)

[16] Erlang/OTP Team. `dets` Disk-Based Term Storage Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/stdlib/dets.html](https://www.erlang.org/doc/apps/stdlib/dets.html)

[17] Erlang/OTP Team. `global` Name Registration & Locking Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/kernel/global.html](https://www.erlang.org/doc/apps/kernel/global.html)

[18] Erlang/OTP Team. `pg` Distributed Named Process Groups Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/kernel/pg.html](https://www.erlang.org/doc/apps/kernel/pg.html)

[19] Erlang/OTP Team. `data_publisher` Behavior Reference (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/kernel/data_publisher.html](https://www.erlang.org/doc/apps/kernel/data_publisher.html)

[20] Maxim Fedorov / Erlang/OTP PR #2524. `pg`: distributed named process groups replacing `pg2` (2020) [https://github.com/erlang/otp/pull/2524](https://github.com/erlang/otp/pull/2524)

[21] Rickard Green / Erlang/OTP PR #5611. Prevent `global` inconsistency by preventing overlapping partitions (2022) [https://github.com/erlang/otp/pull/5611](https://github.com/erlang/otp/pull/5611)

[22] Erlang/OTP Issue #6214. `prevent_overlapping_partitions` disconnect storms in 60+ node clusters (2022) [https://github.com/erlang/otp/issues/6214](https://github.com/erlang/otp/issues/6214)

[23] Erlang/OTP Issue #6470. `prevent_overlapping_partitions` in larger clusters — `:global.sync` hang & OOM during rollout (2022) [https://github.com/erlang/otp/issues/6470](https://github.com/erlang/otp/issues/6470)

[24] Erlang/OTP PR #10426. Introduce `data_publisher` behavior generalizing `pg` (2025–2026) [https://github.com/erlang/otp/pull/10426](https://github.com/erlang/otp/pull/10426)

[25] Erlang/OTP Issue #11360. `pg` leaves phantom empty groups visible in `which_groups/1` after remote member removal (2026) [https://github.com/erlang/otp/issues/11360](https://github.com/erlang/otp/issues/11360)

[26] Erlang/OTP PR #11361. `kernel`: Fix `pg` not deleting empty remote groups (2026) [https://github.com/erlang/otp/pull/11361](https://github.com/erlang/otp/pull/11361)

[27] Kyle Kingsbury (Aphyr). Jepsen: RabbitMQ — Network Partitions, Mnesia Split-Brain & Acknowledged Write Loss (2014) [https://aphyr.com/posts/315-jepsen-rabbitmq](https://aphyr.com/posts/315-jepsen-rabbitmq)

[28] RabbitMQ Team. Metadata Store — Khepri Replacing Mnesia as Sole Supported Store in RabbitMQ 4.3 (2025–2026) [https://www.rabbitmq.com/docs/metadata-store](https://www.rabbitmq.com/docs/metadata-store)

[29] RabbitMQ Team. Clustering and Network Partitions — Removal of Mnesia & Legacy Partition Strategies in 4.3.0 (2025–2026) [https://www.rabbitmq.com/docs/partitions](https://www.rabbitmq.com/docs/partitions)

[30] EMQX Issue #11593. Restarting nodes in 3-node Kubernetes cluster leads to cluster split under OTP 25 `prevent_overlapping_partitions` (2023–2024) [https://github.com/emqx/emqx/issues/11593](https://github.com/emqx/emqx/issues/11593)

---

上一篇：[ERL-20｜分布式集群与生产诊断｜Erlang Distribution 协议、EPMD、net_ticktime 与全连接网状瓶颈](./20-distribution-protocol-epmd-net-tick.md) · [目录](./README.md) · 下一篇：[ERL-22｜分布式集群与生产诊断｜无侵入生产追踪（Trace Sessions）、msacc、Crash Dump 与在线诊断](./22-tracing-recon-crash-dumps-observer.md)
