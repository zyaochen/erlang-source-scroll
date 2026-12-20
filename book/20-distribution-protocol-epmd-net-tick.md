# ERL-20｜分布式集群与生产诊断｜Erlang Distribution 协议、EPMD、net_ticktime 与全连接网状瓶颈

> **一句话**：Erlang Distribution 用「EPMD 端口发现 + 单条 TCP 复用 + ETF 2048 槽 Atom Cache + 64 KiB 分布分片 + 四段式 `net_ticktime`」换来跨节点 `Pid ! Msg` 的位置透明，但在 60–100 节点以上，全连接网状的平方级心跳与 `global` 同步放大、默认 1 MiB 背压与单进程控制面构成扩展硬边界。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 分布协议栈从 EPMD（`epmd_srv.c`）、握手鉴权与同时建连仲裁（`dist_util.erl` / `inet_tcp_dist.erl`）、ETF 与 Atom Cache（`external.c`）、64 KiB 分片与红黑树重组（`dist.c`）、`+zdbbl` 挂起背压、`net_ticktime` / `net_tickintensity` 四段检测窗（`net_kernel.erl`）到全连接 $`O(N^2)`$ 瓶颈与去全网拓扑逐层拆到源码行级，助力排查「4369 暴露致 EPMD 崩溃」「大消息或 TLS 满队列引发 `net_tick_timeout` 假断连」「60+ 节点滚动发布 OOM 与 `busy_dist_port` 雪崩」三类线上故障。
>
> 源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（EPMD 单线程 `select()` 与端口 4369 风险）**：`epmd` 以单线程 `select()` 监听 TCP 4369，最大连接数在 `epmd.c:235` 被截断于 `FD_SETSIZE`（Linux 为 1024） [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd.c)。`CVE-2026-42792` 暴露旧版 `do_accept` 遇 `EMFILE`/`ENFILE` 直接退出，叠加 `systemd` 10 秒 5 次限速致 4369 永久下线 [[22]](https://github.com/erlang/otp/security/advisories/GHSA-h6f3-hx58-xhj6)；容器单 Pod 可用 `-start_epmd false -erl_epmd_port` 或自定义 `-epmd_module` 彻底去掉 EPMD [[20]](https://www.erlang.org/doc/apps/erts/alt_disco.html)。
- **结论 2（Atom Cache 2039 素数表与 64 KiB 分片化解队头阻塞）**：每条 `DistEntry` 维护 2048 槽双向 `ErtsAtomCache`（64 位占 32.0 KiB），按 `atom_val(atom) % 2039` 映射，单包限 255 条并在写端口前倒序回写 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c)。OTP 22 的 64 KiB 分片每续片仅增 18 字节头（0.0274% 开销），在 100 Mbps 链路将 64 MiB 大包对心跳的阻断从 5368.71 ms 压至 5.24 ms（1023.7 倍） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h)。
- **结论 3（`+zdbbl` 1 MiB 双水位背压与 `async_dist`）**：单连接出站队列达 `ERTS_DE_BUSY_LIMIT = 1 MiB`（`+zdbbl` 范围 1..2,097,151 KiB）即置 `ERTS_DE_QFLG_BUSY` 挂起普通发件方并报 `busy_dist_port` [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.c)。TCP Port 在 `qsize < limit` 唤醒，TLS 等进程控制器在 `qsize < limit / 2` 半水位唤醒；16 Mbps 慢链路盲设 128,000 KiB 会使排空耗时 65.5 s，反超默认 60 s 心跳。
- **结论 4（四段心跳 45–75 s 检测窗与 TLS 控制面锁死）**：默认 `net_ticktime = 60` s、`net_tickintensity = 4`（步长 15 s），因相位偏移实际检测窗为 $`[T(1 - 1/I),\, T(1 + 1/I)]`$ 即 45–75 s [[19]](https://www.erlang.org/doc/apps/kernel/kernel_app.html)。TLS 满队列时，`tls_sender` 卡在 `prim_inet:send/4`，既推迟 `nodedown` 10 s（`#12235`），又在同步 `disconnect_node/1` 时锁死 `net_kernel` 阻断全节点心跳（`#12266`） [[23]](https://github.com/erlang/otp/issues/12235)[[24]](https://github.com/erlang/otp/issues/12266)。
- **结论 5（全连接在 60–100 节点触顶，需分层或局部视图解耦）**：默认 `connect_all = true` 维护 $`N(N - 1)/2`$ 条连接（60 节点 1,770 条，100 节点 4,950 条），叠加 OTP 25 `prevent_overlapping_partitions` 后，100 节点 20% 并发发布触发 156,800 条组播 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global.erl)[[26]](https://github.com/erlang/otp/issues/6470)。超 60 节点宜转向 `-hidden`、`connect_all false`、`global_group`，或采用 Partisan HyParView 局部视图与并行 TCP（约 2,000 节点） [[27]](https://www.usenix.org/conference/atc19/presentation/meiklejohn)。

从四维视角看，本篇在结构上拆解 `epmd` 节点表、`DistEntry` 四态队列、`ErtsAtomCache` 2048 槽数组与 `dep->sequences` 红黑树；在时序上追踪端口发现、OTP 23 握手、64 KiB 分片交织与 45–75 s 检测窗；在成本上量化分片头占比、排空时长、多连接内存包络与 $`O(N^2)`$ / $`O(N^3)`$ 组播膨胀；在演进上梳理明文单帧、Atom Cache、分片、新版握手与 POP 到 `async_dist` 与去 EPMD 化的四代变迁。

![Erlang 分布协议四代演进：从明文单包到分片解耦](assets/20-distribution-protocol-epmd-net-tick/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 节点如何发现端口、验明身份并仲裁并发建连？如何去掉 EPMD？ | `epmd_srv.c` 4369、OTP 23 `'N'` 握手、`ok_simultaneous`、`-epmd_module` | `epmd -names`、`net_adm:ping/1` |
| 第 2 章 | 为什么发大二进制曾踢掉节点？OTP 22 后如何保住心跳？ | ETF 魔数 131、2039 素数 Atom Cache、64 KiB 分片、`HOPEFUL_DATA`、红黑树 | `erlang:system_info(dist_ctrl)` |
| 第 3 章 | 发送缓冲满会怎样？为什么 60 s 心跳 45 s 就断或 75 s 才断？ | `+zdbbl` 挂起与双唤醒水位、`send_tick/2` 状态机、`aux_ticker` 过渡期 | `erlang:system_monitor/2` |
| 第 4 章 | 集群为何在 60–100 节点抖动 OOM？超百节点如何解耦？ | Full Mesh $`O(N^2)`$、`global` POP 组播、`-hidden`、`connect_all false`、Partisan | `erlang:nodes(connected)`、`inet:getstat/2` |
| 第 5 章 | EPMD 宕机、TLS 心跳锁死与大集群断连风暴如何发生？ | `CVE-2026-42792`、`#12235`/`#12266`、`#6214`/`#6470` + 80 节点算例 | `net_kernel:monitor_nodes/2`、`log_missed_net_ticks` |
| 第 6 章 | 上线前与排障时按哪些量化阈值逐项收口？ | 12 项覆盖安全、缓冲、心跳与拓扑的量化检查项 | `recon` / `epmd` / `ss` / `sysmon` |

---

## 第 1 章 · EPMD 端口发现、TCP 握手与节点身份：从 `epmd_srv.c` 到 `dist_util.erl`

### 1.1 `erl_distribution` 监督骨架与双层节点表

以 `-sname` 或 `-name` 启动分布模式时，`kernel_sup` 拉起 `erl_distribution`（`net_sup`）。在 OTP 29.2 的 `lib/kernel/src/erl_distribution.erl:78–108` 中，`net_sup` 将协议子进程、发现客户端 `erl_epmd`（传 `-no_epmd` 跳过）、Cookie 进程 `auth` 与连接核心 `net_kernel` 纳入 `strategy => one_for_all`、`intensity => 0, period => 1` [[11]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/erl_distribution.erl)：任一成员崩溃一次即连带中止分布树，避免 Erlang 层连接表与 C 层通道状态割裂。

在 ERTS C 层，`erts/emulator/beam/erl_node_tables.h` 维护两张引用计数哈希表 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_node_tables.h)：

- **`erts_node_table`（键 `{Nodename, Creation}`）**：每项 `ErlNode` 标识远端节点的一次启动实例，所有跨节点 Pid、Port 与 Reference 均持有其 `refc`。归零后延迟 `+zdntgc` 秒（默认 `60` s，`erl_init.c:2382–2399`）回收，防短命 RPC 反复写锁抖动 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)。
- **`erts_dist_table`（键 `Nodename`）**：每项 `DistEntry` 代表到本地至某远端节点名的唯一通道，含四态 `state`（`IDLE`/`PENDING`/`CONNECTED`/`EXITING`）、`connection_id`、64 位 `dflags`、控制器句柄 `cid`、`qlock`、`qsize`、挂起链表 `suspended`、2048 槽 `ErtsAtomCache` 及分片重组红黑树 `sequences`。表项按可见性分入 `erts_visible_dist_entries` 与 `erts_hidden_dist_entries` 等四条双向链表，严格按 `dist_entry->rwmtx` → `erts_node_table_rwmtx` → `erts_dist_table_rwmtx` 加锁防死锁。

### 1.2 EPMD 端口注册协议、32 位创建号与 `FD_SETSIZE` 边界

默认模块 `erl_epmd`（`erl_epmd.erl:47`）面向每台宿主机的独立 C 守护进程 `epmd`（TCP 4369），承担同机多节点的「节点名 → 监听端口」登记与查询 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/erl_epmd.erl)[[17]](https://www.erlang.org/doc/apps/erts/erl_dist_protocol.html)。`erts/epmd/src/epmd.h` 定义了全套大端序二进制报文（前置 2 字节长度） [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd.h)：

```text
EPMD 二进制协议报文（TCP 4369，大端序，前置 Length:16）
├─ 注册：EPMD_ALIVE2_REQ ('x') -> EPMD_ALIVE2_X_RESP ('v', 32-bit creation, vsn>=6)
│                              -> EPMD_ALIVE2_RESP   ('y', 16-bit creation, vsn 5)
├─ 查询：EPMD_PORT2_REQ  ('z') -> EPMD_PORT2_RESP    ('w', Port + NodeType + Vsn + Name)
├─ 列举：EPMD_NAMES_REQ  ('n') -> EPMDPort:32 + ASCII "name <N> at port <P>\n"...
└─ 运维：DUMP ('d') / KILL ('k', 仅回环且无活节点) / STOP ('s', 需 relaxed_command_check)
```

三个源码细节决定了 EPMD 的行为边界（`epmd_int.h:248–328`、`epmd.c:235`、`epmd_srv.c:548–872`） [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd_int.h)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd_srv.c)：

1. **长连接即注册生命期与 32 位 `creation`**：节点仅能经回环（`s->local_peer`）发 `EPMD_ALIVE2_REQ`（带分布端口、`nodetype` 77 可见或 72 隐藏、`highvsn = 6` 与最长 1,020 字节 UTF-8 节点名）。`epmd` 置 `s->keep = EPMD_TRUE` 保持长连接；节点退出关 socket 后记录移入 `nodes.unreg`（上限 `MAX_UNREG_COUNT = 1000`）。同名重启再注册时，`bump_creation()` 递增 `cr_counter`（`highvsn >= 6` 返回 `4..(2^32 - 1)`，消除旧版 `1..3` 三次重启即回绕误投幽灵 Pid 的隐患）；`epmd` 重启后 `erl_epmd` 每 `RECONNECT_TIME = 2000` ms 自动补注册。
2. **单线程 `select()` 与 `FD_SETSIZE` 封顶**：`epmd` 单线程运行 `select()`，`epmd.c:235` 将 `g->max_conn` 截断在 `FD_SETSIZE`（Linux 为 1024），超出由 `epmd_srv.c:1150` 拒绝；非 `ALIVE` 连接每 `IDLE_TIMEOUT = 5` s 轮询，静默 `CLOSE_TIMEOUT = 60` s 才断开，恶意客户端每 30 s 发 1 字节即可持久占槽。
3. **`EMFILE` 漏洞修复**：OTP 29.0.4 前，`do_accept()` 遇 `EMFILE`/`ENFILE` 直接调 `epmd_cleanup_exit(g, 1)` 终止进程（`CVE-2026-42792`）。OTP 29.2 在 `epmd_srv.c:745–757` 已改为可恢复返回 `EPMD_FALSE`：

```c
/* erts/epmd/src/epmd_srv.c:745-757 (OTP 29.2) */
if (msgsock < 0) {
    dbg_perror(g,"error in accept");
    switch (errno) {
        case EAGAIN: case ECONNABORTED: case EINTR:
        case EMFILE: case ENFILE:
            return EPMD_FALSE;
        default:
            epmd_cleanup_exit(g,1);
    }
}
```

即便补丁止住了自杀，缺乏每源 IP 限流与 1024 槽上限仍决定了 4369 仅适合暴露给回环或受控私有网络。

### 1.3 OTP 23+ 64 位握手、同时建连仲裁与安全边界

拿到对端端口后，`inet_tcp_dist`（`inet_tcp_dist.erl:143, 495`）以 `[{active, false}, {packet, 2}]` 建连并由 `dist_util.erl` 握手（受默认 `net_setuptime = 7` s 守护） [[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/dist_util.erl)[[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/inet_tcp_dist.erl)。自 OTP 23（`DFLAG_HANDSHAKE_23`）起，握手改用 64 位标志的 `'N'` 报文（`dist_util.erl:692–735`）：

1. **名称与 64 位能力通告**：发起方发送 `<<$N, Flags:64, Creation:32, NameLen:16, NameBin/binary>>`，高 32 位携带 `DFLAG_SPAWN`、`DFLAG_NAME_ME`、`DFLAG_V4_NC`、`DFLAG_ALIAS`、`DFLAG_ALTACT_SIG`（EEP 76 优先消息）与 OTP 29 的 `DFLAG_NATIVE_RECORDS`（EEP 79 原生记录）。
2. **双边同时建连仲裁**：两节点同时互连时，`net_kernel.erl:1500–1543` 按节点名字典序裁决：若 `MyNode > Node` 且本侧已 `pending`，向入站回 `"nok"`（`nok_pending`）保留己方出站；若 `MyNode < Node`，中止己方旧出站 `OldOwner`，接纳入站并回 `"ok_simultaneous"` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/net_kernel.erl)。
3. **双向质询与切流**：接收方回发带 32 位 `ChallengeA` 的 `'N'` 报文；双方互验 `erlang:md5([atom_to_list(Cookie) | integer_to_list(Challenge)])`（`'r'` 与 `'a'`）。通过后 `dist_util:connection/1`（501–535 行）切 `{packet, 4}` → 调 `erlang:setnode(Node, Port, {Flags, Creation})` 激活 `DistEntry` → 向 `net_kernel` 登记 `sys_dist` 取回 `TickIntensity` → 开 `[{active, true}, {packet, 4}, {deliver, port}, binary]` 让入站 ETF 帧直通 C 层，最后入 `con_loop/2` 等待心跳。

![EPMD 发现与新版握手：64 位标志与摘要鉴权](assets/20-distribution-protocol-epmd-net-tick/fig-02.svg)

安全底线清晰：`gen_digest/2` 用 MD5 且 `gen_challenge/0`（`dist_util.erl:553–565`）由节点名哈希、时钟与统计值拼装而非 CSPRNG，握手后全程明文 TCP；一旦通过即具备全节点 `rpc:call` 与 `code:load_binary` 执行权。跨非信任网络需启用 `-proto_dist inet_tls` 双向证书加密 [[21]](https://www.erlang.org/doc/apps/ssl/ssl_distribution.html)。

### 1.4 云原生去 EPMD 化与自定义发现模块

Kubernetes 单 Pod 单 BEAM 场景不再需要同机多端口映射，OTP 提供三条免 EPMD 路径：

- **固定端口零代码模式**：启动加 `-start_epmd false -erl_epmd_port 4370`，`erl_epmd:port_please/3`（127–141 行）直返固定端口不查 4369，`register_node/3` 遇无 EPMD 返回 `{ok, -1}` 由 ERTS 生成随机 32 位创建号。
- **自定义 `-epmd_module Mod`**：通过 `-epmd_module` 或 `-kernel epmd_module` 二选一注入（`net_kernel.erl:2509–2531`），对接 K8s Headless Service DNS SRV、Consul 或 etcd；`address_please/3` 直接返回四元组 `{ok, IpAddr, Port, Version}`（`erl_epmd.erl:268`）可跳过 `port_please/3` 省一次往返。
- **无监听纯客户端（`-dist_listen false`）**：运维与采集节点不开监听也不注册 EPMD，且在 `net_kernel.erl:982–985` 自动强制 `hidden => true`。

---

## 第 2 章 · External Term Format、Atom Cache 与 64 KiB 分布分片：消除大消息队头阻塞

### 2.1 ETF 编码、2039 素数 Atom Cache 与倒序回写

跨节点消息序列化为 External Term Format（ETF），以 `VERSION_MAGIC = 131` 开头，后接类型标签（如 `'a'` 小整数、`'m'` 二进制、`'t'` Map、`'X'` `NEW_PID_EXT` 及 OTP 29 的 `'C'` `RECORD_EXT`，见 `external.h:33–84`） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.h)[[18]](https://www.erlang.org/doc/apps/erts/erl_ext_dist.html)。每帧包含控制项 `CtrlTerm`（以 `dist.h:142–183` 的 `enum dop` 打头，如 `DOP_SEND_SENDER = 22`、`DOP_ALIAS_SEND = 33`、`DOP_ALTACT_SIG_SEND = 37`）与可选负载 `MsgTerm`。

为免反复传输 `'$gen_call'`、记录名与模块名等高频 Atom，每条 `DistEntry` 维护独立的双向 `ErtsAtomCache`（`external.h:102–125`、`external.c:212–231`）：

```c
/* erts/emulator/beam/external.h:102-125 & external.c:212-231 (OTP 29.2) */
#define ERTS_ATOM_CACHE_SIZE 2048
#define ERTS_USE_ATOM_CACHE_SIZE 2039      /* 小于 2048 的最大素数 */
#define ERTS_MAX_INTERNAL_ATOM_CACHE_ENTRIES 255

typedef struct cache {
    Eterm in_arr[ERTS_ATOM_CACHE_SIZE];
    Eterm out_arr[ERTS_ATOM_CACHE_SIZE];
} ErtsAtomCache;

static ERTS_INLINE int atom2cix(Eterm atom) {
    return (int) (atom_val(atom) % ERTS_USE_ATOM_CACHE_SIZE);
}
```

这套编码流水线包含四项核心设计（`external.c:284–672`）：

1. **2048 物理槽与 2039 素数取模**：线格式槽位索引 `cix` 占 11 位（高 3 位打包在 4-bit 标志半字节，低 8 位单字节跟随）可寻址 2048 槽，发送端对素数 2039 取模以压低碰撞率。64 位平台上，每连接 `in_arr + out_arr` 常驻 $`2 \times 2048 \times 8\text{ B} = 32,768\text{ B}`$（32.0 KiB）。
2. **两阶段无锁编码**：发件进程先用线程本地 `ErtsAtomCacheMap` 为单消息中最多 255 个不同 Atom 分配单字节局部索引 `iix`，在 ETF 正文只写 2 字节 `'R' + iix`，帧头预留最坏空间暂存 `(cix, atom)`，避免编码全程锁住 `dep->cache`。
3. **写端口前倒序回写 `finalize`**：单线程化的 `erts_dist_command()`（`dist.c:4126`）按真实出队顺序调用 `erts_encode_ext_dist_header_finalize()`（`external.c:483–672`）比对 `out_arr[cix]`：命中仅回写 1 字节低位与标志高位 `0`；未命中则更新 `out_arr[cix]` 并倒退指针写入文本、长度（超 255 字节 UTF-8 Atom 置 `ERTS_DIST_HDR_LONG_ATOMS_FLG` 改 2 字节）与标志高位 `1`，前移 `iov[1].iov_base` 零拷贝拼装。
4. **严格保序与 `HOPEFUL_DATA`**：因双端逐帧差量同步缓存，`dist.h:135` 将 `DFLAG_DIST_STRICT_ORDER` 设为 `DFLAG_DIST_HDR_ATOM_CACHE`，无序传输需关闭 Atom Cache。若发送时连接尚在 `DE_PENDING` 握手期，`external.c:360–407` 以 17 字节 `HOPEFUL_DATA`（`'H'` + 64 位乐观标志 + 两枚 32 位索引）暂存，握手后再直发或经 `transcode_dist_obuf()` 透明转码。

![ETF 分布帧与分片布局：2039 素数表与倒数片号](assets/20-distribution-protocol-epmd-net-tick/fig-03.svg)

### 2.2 OTP 22+ 64 KiB 分布分片协议与六阶段发送状态机

OTP 22 之前，整条跨节点消息打包为单个 `{packet, 4}` TCP 帧。节点对之间仅有一条 TCP 连接，发送几十 MiB 快照会独占通道数秒，把心跳、`'DOWN'` 与轻量 RPC 全部堵在队尾，最终触发 `net_tick_timeout` 假断连。

OTP 22 引入 `DFLAG_FRAGMENTS` 分布分片，在 OTP 29.2 中由 `ERTS_DIST_FRAGMENT_SIZE = 64 * 1024` 与 18 字节分片头（`131 + 'E'/'F' + SeqId:64 + FragId:64`）固化（`dist.h:204–211`）：

```c
/* erts/emulator/beam/dist.h:204-211 (OTP 29.2) */
#ifdef DEBUG
#define ERTS_DIST_FRAGMENT_SIZE 1024
#else
#define ERTS_DIST_FRAGMENT_SIZE (64 * 1024)
#endif
#define ERTS_DIST_FRAGMENT_HEADER_SIZE (1 + 1 + 8 + 8) /* magic, tag, seq_id, frag_id */
```

`erts_dsig_send()`（`dist.c:3339–3785`）通过六阶段可中断（trapping）状态机驱动切分与交织：

1. **`INIT` → `MSG_SIZE`**：调用 `erts_encode_dist_ext_size()` 核算总长并按归约预算让出，总片数 `fragments = (total_size - 1) / 65536 + 1`（`external.c:726`）。
2. **`ALLOC` → `MSG_ENCODE`**：分配 `ErtsDistOutputBuf` 数组与 `ErlIOVec`，对堆外 Refc Binary 直接切片挂引用计数，零载荷拷贝。
3. **`FIN`**：首片写 `DIST_FRAG_HEADER`（`'E'`）与 `FragId = K` 及 Atom Cache 差量头；第 `2..K` 片仅前置 18 字节 `DIST_FRAG_CONT`（`'F'`），`FragId` 由 $`K - 1`$ 严格倒数至 `1`（`dist.c:3556–3579`）。
4. **`SEND`（协作交织让出）**：`dist.c:3625–3641` 入队循环每片扣减 10 归约，且一旦 `qsize + obsz` 逼近 `erts_dist_buf_busy_limit` 立即停手，置 `F_FRAGMENTED_SEND` 并返回 `ERTS_DSIG_SEND_CONTINUE` 让出调度器，小包与 4 字节心跳得以趁隙插队。

![64 KiB 分片交织让心跳绕过大消息队头阻塞](assets/20-distribution-protocol-epmd-net-tick/fig-04.svg)

### 2.3 接收侧红黑树重组与延迟解码

因多条大消息分片与小消息交错到达，`erts_net_message()`（`dist.c:2084–2183`）在每条 `DistEntry` 维护按 `seq_id` 索引的红黑树 `dep->sequences`（`dist_seq_rbt`）：

- **首片入树**：`erts_prepare_dist_ext()`（`external.c:981–1085`）按到达序更新 `dep->cache->in_arr` 并快照 `attab`；`dist.c:2114–2134` 分配兼作 `ErlHeapFragment` 的 `DistSeqNode`，置 `cnt = frag_id - 1` 挂入红黑树即刻返回，不阻塞后续小包。
- **续片验序与末片摘树**：收到 `DIST_FRAG_CONT` 查树挂接切片并严查 `seq->cnt == frag_id`（`dist.c:2157`），乱序即判 `data_error` 断连；末片 `frag_id == 1` 摘树复用 `seq->hfrag` 解码控制项，未解码的 `MsgTerm` 留到目标进程调度上核时在私有堆反序列化。异常断片清理缺陷曾引发 CouchDB 二进制泄漏（见相邻篇 ERL-02 对 `erlang/otp#7834` 的分析）。

### 2.4 分片交织的队头阻塞量化对照

按 `calc/20.py` 核算 1 MiB 至 64 MiB 负载在 100 Mbps（12.5 MB/s）与 1 Gbps（125 MB/s）链路上的队头阻塞压降：

| 消息负载 | 64 KiB 分片数 | 附加帧头字节（占比） | 100 Mbps 未分片 HOL | 100 Mbps 单片 HOL | 1 Gbps 未分片 HOL | 1 Gbps 单片 HOL | 压降倍数 |
|---|---|---|---|---|---|---|---|
| 1 MiB | 16 片 | 270 B（0.0257%） | 83.89 ms | 5.24 ms | 8.39 ms | 0.52 ms | 16.0x |
| 8 MiB | 128 片 | 2,286 B（0.0273%） | 671.09 ms | 5.24 ms | 67.11 ms | 0.52 ms | 128.0x |
| 16 MiB | 256 片 | 4,590 B（0.0274%） | 1342.18 ms | 5.24 ms | 134.22 ms | 0.52 ms | 255.9x |
| 64 MiB | 1,024 片 | 18,414 B（0.0274%） | 5368.71 ms | 5.24 ms | 536.87 ms | 0.52 ms | 1023.7x |

以不足 0.03% 的字节开销，64 KiB 分片把任意大包的单次物理占线时间钉死在 5.24 ms（100 Mbps）与 0.52 ms（1 Gbps）。但分片只能切碎单包，无法消除总发包速率持续超过链路或对端消费造成的队列积压。

---

## 第 3 章 · `dist_buf_busy_limit` 背压机制、`net_ticktime` 四段心跳与假断连机理

### 3.1 发送队列背压：`+zdbbl`、双恢复水位与 `async_dist`

为防慢对端撑爆发送端 RAM，每条 `DistEntry` 以 `dep->qsize` 统计待发字节，默认上限 `ERTS_DE_BUSY_LIMIT = 1,048,576` B（1 MiB，`dist.h:213`），经 `+zdbbl <KiB>` 可配 `1..2,097,151` KiB（`erl_init.c:2371–2380`）；该值是每连接动态上限而非启动预分配内存 [[25]](https://github.com/erlang/otp/issues/6214)。

`erts_dsig_send()`（`dist.c:3646–3775`）按两级门限驱动背压：

- **满水位挂起**：`qsize >= erts_dist_buf_busy_limit` 置 `ERTS_DE_QFLG_BUSY`，普通发送进程被 `erts_suspend()` 移出运行队列挂入 `dep->suspended`，并发出 `busy_dist_port` 监控事件。
- **双恢复水位**：传统 TCP Port 在 `erts_dist_command()`（`dist.c:4166–4179`）写完且 Port 非忙、满足 `qsize < limit` 即唤醒全部挂起进程；进程控制器（如 `-proto_dist inet_tls`）经 `dist_ctrl_get_data` 拉取数据（`dist.c:4715–4727`），要跌破半水位 `qsize < limit / 2` 才批量唤醒，避免满水位边缘高频抖动。

![DistEntry 背压状态机：满水位挂起半水位唤醒](assets/20-distribution-protocol-epmd-net-tick/fig-05.svg)

历史版本中，`net_kernel` 与 `global` 为免自身被挂起，用 `erlang:send(..., [nosuspend])` 遇忙 `spawn` 临时进程代发；如 `net_kernel.erl:1012–1015, 2945–2950` 注释所言，拥塞期这会制造派生风暴、二次拷贝与信号失序。OTP 25.3 引入 `process_flag(async_dist, true)`（`F_ASYNC_DIST`，`dist.c:3274` 置 `ignore_busy = 1`），OTP 29.2 的 `net_kernel` 与 `global` 默认启用，既免挂起又保序且零派生。业务进程不宜开启 `async_dist`，以免失去背压防 OOM 保护。

下表由 `calc/20.py` 对比默认 1 MiB、16 MiB 与 RabbitMQ 默认 `128000` KiB（125 MiB，`RABBITMQ_DISTRIBUTION_BUFFER_SIZE` [[28]](https://www.rabbitmq.com/docs/configure)）的内存包络与排空时间：

| `+zdbbl` 配置 | 60 节点最坏上限（59 对端） | 80 节点最坏上限（79 对端） | 1 Gbps 满/半排空 | 100 Mbps 满/半排空 | 16 Mbps 满/半排空 |
|---|---|---|---|---|---|
| 1,024 KiB（1 MiB，默认） | 59.0 MiB | 79.0 MiB | 8.4 / 4.2 ms | 83.9 / 41.9 ms | 524.3 / 262.1 ms |
| 16,384 KiB（16 MiB） | 944.0 MiB | 1,264.0 MiB | 134.2 / 67.1 ms | 1,342.2 / 671.1 ms | 8,388.6 / 4,194.3 ms |
| 128,000 KiB（125 MiB，RabbitMQ 默认） | 7,375.0 MiB | 9,875.0 MiB | 1,048.6 / 524.3 ms | 10,485.8 / 5,242.9 ms | 65,536.0 / 32,768.0 ms |

3–7 节点局域网集群设 125 MiB 可平滑突发；照搬到 80 节点跨区集群则最坏包络达 9.64 GiB（9,875.0 MiB），且 16 Mbps 拥塞链路排空 125 MiB 需 65.5 s，反超默认 60 s 心跳。大集群稳健区间常在 16,384–65,536 KiB。

### 3.2 `net_ticktime` 四段式心跳状态机与 `[0.75T, 1.25T]` 检测窗

存活探测由全部运行在 `priority = max` 的 `net_kernel`、`ticker` 与各连接控制进程协同驱动（`net_kernel.erl:1023, 2165`、`dist_util.erl:1276`）。默认 `net_ticktime = 60` s、`net_tickintensity = 4`（范围 `4..1000`），步长 `TickInterval = T div I = 15` s。每周期 `dist_util:send_tick/2`（`dist_util.erl:1174–1238`）执行三项动作：

```erlang
%% lib/kernel/src/dist_util.erl:1174-1238 (OTP 29.2, 精简)
send_tick(#state{handle = DHandle, socket = Socket,
                 tick_intensity = TickIntensity,
                 publish_type = Type, f_tick = MFTick, ...}, Tick) ->
    #tick{tick = T0, read = Read, write = Write, ticked = Ticked0} = Tick,
    T = T0 + 1, T1 = T rem TickIntensity,
    case getstat(DHandle, Socket, MFGetstat) of
        {ok, Read, _, _} when Ticked0 =:= T -> {error, not_responding};
        {ok, R, W1, Pend} ->
            RDiff = R - Read,
            W2 = case need_to_tick(Type, RDiff, W1 - Write, Pend) of
                     true  -> MFTick(Socket), W1 + 1;
                     false -> W1
                 end,
            Ticked1 = case RDiff of 0 -> Ticked0; _ -> T end,
            {ok, Tick#tick{write = W2, tick = T1, read = R, ticked = Ticked1}}
    end.
```

- **复用业务流量与 `[force]` 4 字节空帧**：仅当本周期无写出且待发为空（或对 `hidden` 节点 `RDiff == 0`），才经 `inet_tcp_dist:tick/2`（599–606 行）调 `Driver:send(Socket, [], [force])` 发送 4 字节 `<<0, 0, 0, 0>>` 绕过 Port 忙态。OTP 29.2 新增 `-kernel log_missed_net_ticks true`（`dist_util.erl:1185–1208`），单周期漏包即提前告警。
- **精确推导 `[0.75T, 1.25T]` 检测窗**：设对端 B 在 $`t = 0`$ 发来末包。若本端在 $`t = 0 + \epsilon`$ 检完并刷新 `ticked = 1`，B 在下一个发包点前夕 $`t = 15 - \epsilon`$ 宕机，本端于 $`t = 15, 30, 45, 60 + \epsilon`$ 连续 4 次见 `RDiff == 0` 判超时，B 实际仅失联 $`45.0\text{ s}`$（$`T_{\min} = T(1 - 1/I)`$，`calc/20.py` 模拟 45.02 s）。反之，若本端在 $`t = 0 - \epsilon`$ 检完而 B 在 $`t = 0 + \epsilon`$ 宕机，本端到 $`t = 15 - \epsilon`$ 才读到末包刷新 `ticked = 1`，再漏 4 次到 $`t = 75 - \epsilon`$ 才判死，实际耗时 $`75.0\text{ s}`$（$`T_{\max} = T(1 + 1/I)`$，模拟 74.98 s）。

![四段心跳检测窗：60 秒配置实测 45 至 75 秒](assets/20-distribution-protocol-epmd-net-tick/fig-06.svg)

| `net_ticktime`（$`T`$） | `net_tickintensity`（$`I`$） | `TickInterval` | 最快检测 $`T_{\min}`$ | 最慢检测 $`T_{\max}`$ | 窗口宽度 | 适用场景 |
|---|---|---|---|---|---|---|
| 15 s | 4 | 3.75 s | 11.25 s（75.0%） | 18.75 s（125.0%） | 7.50 s | 同机房低抖动快切 |
| 30 s | 4 | 7.50 s | 22.50 s（75.0%） | 37.50 s（125.0%） | 15.00 s | 常规局域网折中 |
| 60 s | 4（默认） | 15.00 s | 45.00 s（75.0%） | 75.00 s（125.0%） | 30.00 s | 通用默认基线 |
| 60 s | 12 | 5.00 s | 55.00 s（91.7%） | 65.00 s（108.3%） | 10.00 s | 不缩容忍度收窄抖动 3x |
| 60 s | 20 | 3.00 s | 57.00 s（95.0%） | 63.00 s（105.0%） | 6.00 s | 极窄检测窗（心跳 5x） |
| 120 s | 4 | 30.00 s | 90.00 s（75.0%） | 150.00 s（125.0%） | 60.00 s | 跨地域高抖动链路 |

在线修改 `net_ticktime` 经 `net_kernel:set_net_ticktime(NewT, TransitionPeriod)`（默认过渡期 `60` s，`net_kernel.erl:1265–1306, 2180–2211`）：调长时立即放宽检测并由 `aux_ticker` 按旧短间隔发 `aux_tick`；调短时先由 `aux_ticker` 按新短间隔加速发包，待 `transition_period_end` 后再收紧检测周期，过渡期内全网统一下发即可无损切换。

### 3.3 假断连的四大触发链

生产中 `nodedown_reason => net_tick_timeout` 常见于四类非宕机链路：(1) 同步 NIF、共享核锁饥饿（如 ERL-09 `erlang/otp#12364`）或高频 `persistent_term` 写入触发全节点字面量 GC 饿死 `ticker`；(2) `-proto_dist inet_tls` 满队列致 `tls_sender` 卡在 `prim_inet:send/4` 阻断退出与心跳（`#12235`/`#12266`）；(3) 将 `net_ticktime` 压至 5–10 s 撞上云厂商热迁移或短暂丢包（RabbitMQ 建议不低于 5 s）；(4) 慢链路叠加上百 MiB `+zdbbl` 拉长排空延迟。

---

## 第 4 章 · 全连接网状 $`O(N^2)`$ 瓶颈、`global` 同步放大与超百节点替代拓扑

### 4.1 传递性全连接网格与 60–100 节点拐点量化

默认 `connect_all = true` 下，可见节点互联后 `global`（`global.erl:1438–1453`）立即交换节点清单并拉起全网互联，形成 $`E(N) = N(N - 1)/2`$ 条 TCP 连接与 $`\lambda_{\text{tick,cluster}} = N(N - 1) / (T / I)`$ 空载心跳的完全图。OTP 25 默认开启 `prevent_overlapping_partitions = true`（`global.erl:1470–1543`）防重叠分区脑裂（详拆见相邻篇 ERL-21）：任一链路断开，存活侧经 `gns_volatile_multicast/5` 向其余 $`N - 2`$ 节点广播 `lost_connection` 且中继再转。若滚动发布同时重启 20%（$`K`$ 台）节点，断裂边数 $`K(N - K)`$ 乘以每边 $`N - 2`$ 份组播，控制面风暴呈立方级 $`O(N^3)`$ 爆发。

由 `calc/20.py` 核算 10 至 500 节点的连接、空载心跳（60 s / 4）、每节点 Atom Cache 常驻与 20% 发布单跳 POP 组播量：

| 集群节点数 $`N`$ | 全网 TCP 连接数 | 每节点对端数 | 全网空载心跳（pkt/s） | 每节点心跳（TX+RX/s） | 每节点 Atom Cache | 20% 节点发布 POP 组播量 |
|---|---|---|---|---|---|---|
| 10 | 45 | 9 | 6.00 | 1.20 | 0.28 MiB | 128 条（2 台） |
| 30 | 435 | 29 | 58.00 | 3.87 | 0.91 MiB | 4,032 条（6 台） |
| 60 | 1,770 | 59 | 236.00 | 7.87 | 1.84 MiB | 33,408 条（12 台） |
| 80 | 3,160 | 79 | 421.33 | 10.53 | 2.47 MiB | 79,872 条（16 台） |
| 100 | 4,950 | 99 | 660.00 | 13.20 | 3.09 MiB | 156,800 条（20 台） |
| 200 | 19,900 | 199 | 2,653.33 | 26.53 | 6.22 MiB | 1,267,200 条（40 台） |
| 500 | 124,750 | 499 | 16,633.33 | 66.53 | 15.59 MiB | 19,920,000 条（100 台） |

工业界与 Partisan 论文均将 60–100 节点视作默认全连接实用拐点（公开最大生产全网约 200 节点）。静态内存并非主因（200 节点每机 Atom Cache 仅 6.22 MiB），真正击穿大集群的是两股动态瓶颈：扩缩容下数十万级 POP 组播涌向单进程 `global_name_server` 与 `net_kernel`；节点对间单条 TCP 让多核业务争抢同一 `dep->qlock` 与单拥塞窗口。

![全连接网状平方膨胀与 HyParView 局部视图对照](assets/20-distribution-protocol-epmd-net-tick/fig-07.svg)

### 4.2 OTP 原生解耦与 Partisan / 外部总线演进

超出 60 节点可按一致性诉求逐档演进：

- **Hidden 节点（`-hidden`）**：挂入 `erts_hidden_dist_entries`（`erl_node_tables.h:235`），不置 `DFLAG_PUBLISHED`、不参与 `global` 同步与传递互联，`nodes()` 默认不可见。适合 `remsh`、监控采集与边缘无状态网关。
- **关闭传递互联（`-kernel connect_all false`）与 `global_group`**：停用 `global` 自动拉连（`global.erl:1433–1436`），可构如 EMQX 5+ 的 Core/Replicant 两层拓扑，将连接压至 $`O(N_{\text{core}}^2 + N_{\text{rep}})`$；若仍需子域内 `global` 锁，用 `global_group` 切为多组不超 60 节点的子域。
- **Partisan（HyParView + 多通道并行 TCP）**：Meiklejohn 等在 USENIX ATC 2019 提出的 Partisan 接管用户态 TCP，运行时切换 Full Mesh（约 200 节点）、Client-Server（约 1,000 节点）与 HyParView 局部视图（约 2,000 节点），并以并行 TCP 与命名通道物理隔离控制面与数据面，实测最高获 38.07 倍吞吐提升与 13.5 倍延迟下降。
- **单元化 + 外部总线**：跨可用区或多语言体系把 BEAM 分布网封在单区 60 节点以内单元，跨单元走 gRPC、NATS 或 Kafka。

![五类集群拓扑与传输对照：规模上限与一致代价](assets/20-distribution-protocol-epmd-net-tick/fig-08.svg)

![分布网拓扑与参数选型树：先定规模再配缓冲心跳](assets/20-distribution-protocol-epmd-net-tick/fig-09.svg)

---

## 第 5 章 · 典型故障与公开事故：EPMD 句柄耗尽、TLS 心跳锁死与大集群背压雪崩

以下三起公开事故全部来自 Erlang/OTP 官方安全通告与 GitHub 一手 Issue，分别命中 EPMD、TLS 心跳控制面与 60+ 节点全连接缓冲放大；末节以声明的示意算例复现 80 节点突发拥塞边界。

### 5.1 【公开事故】Erlang/OTP EPMD `accept(EMFILE)` 致命退出叠加 systemd 限速致端口 4369 永久下线（`CVE-2026-42792`，2026）

- **现象与一手证据**：2026 年 7 月 27 日，Erlang/OTP 发布 `GHSA-h6f3-hx58-xhj6`（`CVE-2026-42792`，由 Ryan Moore 披露），波及自至少 OTP R11 起的全部旧版。默认 Debian/Ubuntu 打包中，`epmd.socket` 经 `systemd` 绑全网卡 `0.0.0.0:4369` 与 `[::]:4369`，继承软上限 `LimitNOFILE = 1024`（即 `FD_SETSIZE`）。单源 IP 建满连接并定时发 1 字节续命 60 s 超时，即可令 `accept(2)` 返回 `EMFILE` 杀掉 `epmd`；`systemd` 每次重启均在约 1 s 内再崩，10 s 内满 5 次触达 `service-start-limit-hit`，将 `epmd.service` 与 `epmd.socket` 永久锁死为 `failed` 并释放 4369，直至人工 `systemctl reset-failed` 方可恢复。
- **机制根因与修复**：`epmd_srv.c` 的 `do_accept()` 未把 `EMFILE`/`ENFILE` 列为可恢复错误而调 `epmd_cleanup_exit(g, 1)`，叠加无每 IP 限流与 `FD_SETSIZE` 截断。OTP 27.3.4.15、28.5.0.4 与 29.0.4（含 29.2）已修为返回 `EPMD_FALSE`；运维侧官方建议封禁公网 4369，在 `epmd.socket` 覆写 `ListenStream=` 仅绑回环或私有地址，并设 `LimitNOFILE=65536` 与 `Restart=always`。

### 5.2 【公开事故】TLS 分布网满队列下 `net_tick_timeout` 延迟 10 秒与 `disconnect_node/1` 锁死 `net_kernel`（`erlang/otp#12235` / `#12266`，2026）

- **现象与一手证据**：2026 年 11 月 17 日与 21 日，`joagre` 在 OTP 29（ssl 11.7.8）提交两份精确复现：`#12235` 显示 `-proto_dist inet_tls` 对端静默且队列满时，`ticker` 按时以 `net_tick_timeout` 退出，但 `nodedown` 再延迟 10.002 s（与 `net_ticktime` 无关）才送达；`#12266` 进一步揭示，若主动调用 `erlang:disconnect_node/1` 摘除该连接，`net_kernel` 永久阻塞，停止向集群全部健康对端发 `tick`，一切 `connect_node/1`、`get_net_ticktime/0` 与入站 `ping` 卡死，最终本节点被全网健康邻居踢出。
- **机制根因**：`tls_sender` 开启 `trap_exit`，满队列时卡在 `gen_tcp:send/2`（`prim_inet:send/4`）无法消费 `'EXIT'`；SSL 接收端 `terminate/3` 先等 5 s 发关闭告警确认再等 5 s 静默对端回 FIN，合计 10 s 才关 socket（PR `#12237` 移除后 5 s 仍余 5.001 s）。而 OTP 29.2 `net_kernel.erl:2135–2147` 同步断连进入无超时选择性接收：

```erlang
%% lib/kernel/src/net_kernel.erl:2135-2147 (OTP 29.2)
disconnect_ctrlr(Ctrlr, S0, Async) ->
    exit(Ctrlr, disconnect),
    S2 = case Async of
             true -> S0;
             false ->
                 receive
                     {'EXIT',Ctrlr,Reason} ->
                         {_,S1} = handle_exit(Ctrlr, Reason, S0),
                         S1
                 end
         end,
    {true, S2}.
```

`Async = false` 遇上阻塞的 `tls_sender` 令全节点唯一 `net_kernel` 停摆，单条病态连接演变为全节点心跳雪崩。上游异步化前，TLS 集群脚本应避免对拥塞对端高频同步调 `erlang:disconnect_node/1`。

### 5.3 【公开事故】60+ 节点全连接集群升级 OTP 25 遇 `+zdbbl` 1 MiB 触发派生风暴与 OOM（`erlang/otp#6214` / `#6470`，2022，与 ERL-21 5.2 跨篇呼应）

- **现象与跨篇视角分工**：2022 年 8 月与 11 月，Blitz App 工程师 `MikaAK` 在 `erlang/otp#6214` 与 `#6470` 报告 60+ 节点集群升 OTP 25 后频现 `global` 主动断连、`:global.sync` 挂起与批量部署 10–15 节点即 OOM（期间亦因漏写 `-kernel` 前缀致关闭开关静默失效）[[25]](https://github.com/erlang/otp/issues/6214)[[26]](https://github.com/erlang/otp/issues/6470)。`global` 防重叠分区多跳泛洪机理详见 [ERL-21 第 5.2 节](./21-mnesia-pg-global-consistency.md)；本节聚焦底层分布通道背压——即便将默认 1,048,576 B 的 `dist_buf_busy_limit` 翻倍，60 节点并发变动 12 台仅单跳组播即达 33,408 条（含中继转发更达百万级），早期 OTP 25 的 `[nosuspend]` + 遇忙 `spawn` 代发在 1 MiB 缓冲打满后引爆派生与深拷贝 OOM。
- **演进修复**：该案推动 OTP 25.3 引入 `process_flag(async_dist, true)`（OTP 29.2 `global.erl:774` 与 `net_kernel.erl:1015` 默认开启），并确立了 60+ 节点收紧发布批次与重估 `connect_all` 的基线。

### 5.4 【示意】80 节点集群大二进制突发与 `+zdbbl` 背压引发业务雪崩的量化算例

以下为按机制构造的示意场景，数字为算例（不含真实企业，数值由 `calc/20.py` 生成）。

- **场景设定**：80 节点全连接集群（79 对端/机，全网 3,160 条连接），默认 `+zdbbl = 1024` KiB（1 MiB）与 `net_ticktime = 60` s（`net_tickintensity = 4`）。跨区拥塞致 A 到 B 单流吞吐跌至 2 MiB/s；此时 A 上 16 个工作进程并发向 B 推送各 4 MiB 快照（共 64 MiB，拆成 1,024 片 64 KiB 分片），网关同步以 5.0 s 超时向 B 发起 `gen_server:call`。
- **分片保住明文心跳，但 `+zdbbl` 挂起击穿 RPC**：2 MiB/s 下无分片单包 HOL 为 2.00 s，64 KiB 分片压至 31.26 ms，明文 4 字节心跳仍可借隙送达不误判 `nodedown`。但 16 片（1 MiB）瞬间打满 `+zdbbl` 触发 `ERTS_DE_QFLG_BUSY`，将网关调用一并挂起。64 MiB 排空需 32.00 s，5.0 s 超时窗仅排空 10.0 MiB（15.62%），发件进程按 500.0 ms（Port）/ 250.0 ms（TLS 半水位）周期反复挂起唤醒致批量 RPC 超时；若叠加 TLS 满队列且同步调 `disconnect_node/1`，还会触发 `#12266` 令 A 与其余 78 台健康节点在 45–75 s 内全线失联。
- **治理收敛**：将 `+zdbbl` 调至 16 MiB（16,384 KiB），80 节点单机最坏包络可控在 1.23 GiB（$`79 \times 16\text{ MiB}`$）；同时把 4 MiB 快照迁出分布通道并加应用限流，中长期以 `connect_all false` 拆小网格。

---

## 第 6 章 · Runbook：分布网、EPMD 与心跳治理 12 项量化清单

- [ ] **封堵 EPMD 4369 公网暴露并核验 `CVE-2026-42792` 补丁**：执行 `ss -lntp 'sport = :4369'` 与 `erl -eval 'io:format("~s~n",[erlang:system_info(otp_release)]), halt().'`；确认 4369 仅绑回环或私有网卡且 OTP 不低于 27.3.4.15 / 28.5.0.4 / 29.0.4。未达标时设 `ERL_EPMD_ADDRESS`、`epmd.socket` 覆写（`LimitNOFILE=65536`、`Restart=always`）并升级。
- [ ] **云原生单 Pod 节点评估去 EPMD 化**：确认容器仅跑单 BEAM 实例后，灰度切换 `-start_epmd false -erl_epmd_port <Port>` 或对接 K8s Headless Service DNS 的自定义 `-epmd_module`，将 4369 查询延迟与 EPMD 故障面归零。
- [ ] **跨非信任网络启用双向 TLS 分布与固定端口段**：检查 `init:get_argument(proto_dist)` 与 `inet_dist_listen_min`..`max`；跨区或共享 VPC 统一启用 `-proto_dist inet_tls` 双向证书校验并锁定防火墙白名单，不把明文 Cookie 当作防线。
- [ ] **审计可见节点规模是否越过 60 节点拐点**：执行 `length(erlang:nodes())` 与 `length(erlang:nodes(connected))`；全连接可见节点超 60（1,770 连接）进入架构评审，超 100（4,950 连接）列为高危，将 `remsh`、监控采集与边缘接入迁至 `-hidden`，并规划 `connect_all false`、`global_group` 或 Partisan。
- [ ] **核验全集群 `net_ticktime` 与 `net_tickintensity` 一致**：核对 `net_kernel:get_net_ticktime()` 与 `net_tickintensity`，确保全网一致且 `net_ticktime >= 15`（默认 60 s，不低于 5 s）。需收窄 45–75 s 抖动时试点 `net_tickintensity = 12`（55–65 s）；在线调参一律用 `net_kernel:set_net_ticktime/2` 在过渡期内全网下发。
- [ ] **开启 `log_missed_net_ticks` 前移心跳预警**：在 OTP 29.2 配置 `-kernel log_missed_net_ticks true` 并监控 `net tick .*/.* missed` 日志；单节点 5 分钟内连续出现 2 次以上 `missed` 即排查丢包、CPU 饱和与大消息突刺。
- [ ] **挂载 `busy_dist_port` 系统监控定位高频发件者**：执行 `erlang:system_monitor(MonPid, [busy_dist_port])`（或开 RabbitMQ / EMQX `sysmon`）；每分钟超 10 次即抓发件进程 `current_stacktrace` 与目标节点，拆分大二进制广播或加应用限流。
- [ ] **按节点数与实测带宽双约束核定 `+zdbbl`**：查 `erlang:system_info(dist_buf_busy_limit)`；满足 `(N - 1) * limit <= 物理内存 20%` 且 `limit / 实测单流带宽 <= 0.3 * net_ticktime`。高吞吐局域网可设 16,384–65,536 KiB，避免慢链路照搬 128,000 KiB。
- [ ] **巡检单连接队列积压与 `DFLAG_FRAGMENTS` 协商**：遍历 `erlang:system_info(dist_ctrl)` 结合 `inet:getstat(Sock, [send_pend, recv_cnt, send_cnt])` 与 `erlang:dist_get_stat/1`；确认全对端协商分片位，`send_pend` 持续超 512 KiB 达 10 s 即排查对端阻塞或链路限速。
- [ ] **订阅 `net_kernel:monitor_nodes/2` 细粒度断连归因**：开启 `net_kernel:monitor_nodes(true, #{node_type => all, nodedown_reason => true, connection_id => true})`，区分 `net_tick_timeout`、`send_net_tick_failed`、`connection_closed` 与 `disconnect` 入库。
- [ ] **收紧开启 POP 的全连接集群滚动发布批次**：30–80 节点集群开启 `prevent_overlapping_partitions` 时，每批重启控制在 1–2 台（不超总节点 5%）并待 `global:sync/0` 收敛后再推下批，防复现 `#6470` 组播 OOM。
- [ ] **排查 TLS `tls_sender` 阻塞并收敛 `disconnect_node/1`**：在 `-proto_dist inet_tls` 集群巡检 `tls_sender` 邮箱长度及 `current_function` 是否停在 `prim_inet:send/4`；避免脚本对拥塞 TLS 对端同步高频调用 `erlang:disconnect_node/1`，防触发 `#12266` 锁死 `net_kernel`。

---

## 延伸阅读

- 本书相邻篇：[ERL-02 Refc Binary 堆外陷阱与分片泄漏](./02-binaries-subbin-refc-bitstrings.md)、[ERL-05 信号双队列与 EEP 76 优先消息](./05-signals-mailbox-priority-receive.md)、[ERL-09 软实时调度器与 4000 Reductions 抢占](./09-scheduler-reductions-preemption.md)、[ERL-16 Link、Monitor 与退出信号传播](./16-links-monitors-exit-signals.md)、[ERL-21 Mnesia 事务锁、Distributed pg / global 与分区脑裂治理](./21-mnesia-pg-global-consistency.md)、[ERL-22 生产追踪、msacc 与在线诊断](./22-tracing-recon-crash-dumps-observer.md)。
- 兄弟书外链：[分布式算法演进录](https://zyaochen.github.io/distributed-algorithms/)（故障检测器、HyParView 与分区治理）、[SRE-Network](https://zyaochen.github.io/sre-network/)（TCP 拥塞窗口与 TLS 握手）、[SRE-Control](https://zyaochen.github.io/sre-control/)（队列背压与过载熔断）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言运行时治理）。

---

## 参考文献

[1] Erlang/OTP. `erts/emulator/beam/dist.h` — DFlags, `enum dop`, Fragment Size & Busy Limit (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.h)

[2] Erlang/OTP. `erts/emulator/beam/dist.c` — `erts_dsig_send`, `erts_dist_command` & `dist_seq_rbt` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/dist.c)

[3] Erlang/OTP. `erts/emulator/beam/external.h` — ETF Tags, `VERSION_MAGIC` & `ERTS_ATOM_CACHE_SIZE` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.h)

[4] Erlang/OTP. `erts/emulator/beam/external.c` — 2039 Atom Cache & `erts_encode_ext_dist_header_finalize` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.c)

[5] Erlang/OTP. `erts/emulator/beam/erl_node_tables.h` — `DistEntry` & Visible/Hidden Lists (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_node_tables.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_node_tables.h)

[6] Erlang/OTP. `erts/emulator/beam/erl_init.c` — `+zdbbl` & `+zdntgc` Parsing (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)

[7] Erlang/OTP. `erts/epmd/src/epmd.h` — EPMD Wire Protocol Codes (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd.h)

[8] Erlang/OTP. `erts/epmd/src/epmd_int.h` — Timeouts, `MAX_UNREG_COUNT` & `struct enode` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd_int.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd_int.h)

[9] Erlang/OTP. `erts/epmd/src/epmd.c` — EPMD Startup & `FD_SETSIZE` Cap (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd.c)

[10] Erlang/OTP. `erts/epmd/src/epmd_srv.c` — `select()` Loop, `EMFILE` Fix & 32-bit Creation (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd_srv.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/epmd/src/epmd_srv.c)

[11] Erlang/OTP. `lib/kernel/src/erl_distribution.erl` — `net_sup` Supervisor (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/erl_distribution.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/erl_distribution.erl)

[12] Erlang/OTP. `lib/kernel/src/erl_epmd.erl` — Port 4369 & Alternative Discovery Callbacks (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/erl_epmd.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/erl_epmd.erl)

[13] Erlang/OTP. `lib/kernel/src/net_kernel.erl` — Ticks, `async_dist`, `aux_ticker` & `disconnect_ctrlr/3` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/net_kernel.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/net_kernel.erl)

[14] Erlang/OTP. `lib/kernel/src/dist_util.erl` — OTP 23+ `'N'` Handshake & `send_tick/2` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/dist_util.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/dist_util.erl)

[15] Erlang/OTP. `lib/kernel/src/inet_tcp_dist.erl` — `{packet, 2}`/`{packet, 4}` & `tick/2` (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/inet_tcp_dist.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/inet_tcp_dist.erl)

[16] Erlang/OTP. `lib/kernel/src/global.erl` — `connect_all` & `prevent_overlapping_partitions` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/global.erl)

[17] Erlang/OTP. Distribution Protocol & EPMD Specification (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_dist_protocol.html](https://www.erlang.org/doc/apps/erts/erl_dist_protocol.html)

[18] Erlang/OTP. External Term Format Specification (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_ext_dist.html](https://www.erlang.org/doc/apps/erts/erl_ext_dist.html)

[19] Erlang/OTP. Kernel Application Configuration — `net_ticktime` & `net_tickintensity` (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/kernel/kernel_app.html](https://www.erlang.org/doc/apps/kernel/kernel_app.html)

[20] Erlang/OTP. Alternative Node Discovery for Erlang Distribution (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/alt_disco.html](https://www.erlang.org/doc/apps/erts/alt_disco.html)

[21] Erlang/OTP. Using TLS for Erlang Distribution User's Guide (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/ssl/ssl_distribution.html](https://www.erlang.org/doc/apps/ssl/ssl_distribution.html)

[22] Erlang/OTP Security Advisory GHSA-h6f3-hx58-xhj6 / CVE-2026-42792. `epmd`: DoS via `accept(EMFILE)` (2026) [https://github.com/erlang/otp/security/advisories/GHSA-h6f3-hx58-xhj6](https://github.com/erlang/otp/security/advisories/GHSA-h6f3-hx58-xhj6)

[23] Erlang/OTP Issue #12235. `nodedown` comes 10 s after `net_tick_timeout` on a full TLS socket (2026) [https://github.com/erlang/otp/issues/12235](https://github.com/erlang/otp/issues/12235)

[24] Erlang/OTP Issue #12266. `erlang:disconnect_node/1` blocks `net_kernel` and every tick until controller exits (2026) [https://github.com/erlang/otp/issues/12266](https://github.com/erlang/otp/issues/12266)

[25] Erlang/OTP Issue #6214. `prevent_overlapping_partitions` in 60+ node clusters & `+zdbbl` guidance (2022) [https://github.com/erlang/otp/issues/6214](https://github.com/erlang/otp/issues/6214)

[26] Erlang/OTP Issue #6470. `prevent_overlapping_partitions` 60+ node rolling deploy OOM (2022) [https://github.com/erlang/otp/issues/6470](https://github.com/erlang/otp/issues/6470)

[27] C. S. Meiklejohn, H. Miller, P. Alvaro. PARTISAN: Scaling the Distributed Actor Runtime (USENIX ATC '19, 2019) [https://www.usenix.org/conference/atc19/presentation/meiklejohn](https://www.usenix.org/conference/atc19/presentation/meiklejohn)

[28] RabbitMQ. Configuration & `RABBITMQ_DISTRIBUTION_BUFFER_SIZE` (`128000` KiB) (2025–2026) [https://www.rabbitmq.com/docs/configure](https://www.rabbitmq.com/docs/configure)

---

上一篇：[ERL-19｜OTP 容错与热代码演化｜双版本代码表、热代码升级、Purge 杀进程与模块字面量清理](./19-code-loading-hot-upgrade-purge.md) · [目录](./README.md) · 下一篇：[ERL-21｜分布式集群与生产诊断｜Mnesia 事务锁、Distributed pg / global 与分区脑裂治理](./21-mnesia-pg-global-consistency.md)
