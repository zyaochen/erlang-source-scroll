# ERL-18｜OTP 容错与热代码演化｜监督树重启策略、强度熔断与 OTP Application 生命周期

> **一句话**：OTP 监督树以单个 `gen_server` 维护子进程逆序表、单调秒滑动窗口与两段式 `monitor` 关停协议，将局部崩溃锁在分层故障域内；顶层监督者熔断退出 `shutdown` 后，`application_master` 按组长扫杀孤儿进程，`application_controller` 逆序停掉其余应用并经 `init` 休眠 500 ms 写 Crash Dump 停机。
>
> 🎯 **这篇文档解决什么问题**：逐层解剖 Erlang/OTP 29.2 的 `supervisor`、`supervisor_bridge`、`application_master`、`application_controller` 与 `init` 源码，厘清四种策略停启顺序与爆炸半径、整数秒窗口边界、EEP 56 自动收敛、单监督进程 `start_child` 邮箱雪崩及应用崩溃停机链，支撑线上排查共享熔断传染、邮箱阻塞与慢挂死循环。源码核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（逆序停、正序启靠 `children_map` 自翻转与两段式 `monitor` 关停）**：`supervisor.erl` 在 `start_children/2` 后把 `#state.children` 常驻为终止逆序，`terminate_children/2` 逆序停完自动翻回启动正序再重启 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor.erl)。关停先 `monitor` 再 `exit(Pid, shutdown)`，配合 `unlink_flush/2` 防 `unlink(Sup)` 死锁，超时（`worker` 默认 5000 ms、`supervisor` 默认 `infinity`）降级 `kill`。8 子进程流水线 C3 崩溃时，`rest_for_one` 与 `one_for_all` 停机耗时达 `one_for_one`（150 ms）的 14.33 倍与 19.67 倍；`simple_one_for_one` 对含 5% 挂死的 1,000 动态子进程并行关停仅 5.00 s，较串行 297.50 s 快 59.5 倍。
- **结论 2（整数秒窗口严格小于淘汰，多层 `intensity` 呈乘积放大）**：`can_restart/5` 用 `erlang:monotonic_time(second)` 并以 `Restart < Now - P` 淘汰旧记录，真实窗宽落入 `[P, P + 1)` 秒；默认 `1/5` 下间隔 5.98 s 仍可熔断，EMQX `#20579` 的 `2/10` 在 5.009/10.010/15.011 s 恰于差 10 熔断 [[27]](https://github.com/emqx/emqx/issues/20579)。$`L`$ 层树最坏放行 $`\prod(I_k + 1)`$ 次崩溃（三层 `(5,5,5)` 达 216 次），而单轮 5,200 ms 慢挂令 5 s 窗口永归零、陷无限僵尸循环。
- **结论 3（单监督进程是隐藏序列化点，`proc_lib:sync_start` 遇大邮箱呈二次发散）**：`supervisor` 串行处理 `start_child/2`，其 `proc_lib:sync_start/2` 对无 `Ref` 的 `{ack, Pid, Return}` 做选择性接收，无法命中 OTP 24 引用标记优化 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl)。按 Discord 2026 年事故口径（10 ns/条），100 万积压令吞吐由 5,000.0 次/秒降至 98.0 次/秒、100 次/秒即发散 [[26]](https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage)；16 分区 `PartitionSupervisor` 将单分区扫描降至 1/256 [[24]](https://hexdocs.pm/elixir/PartitionSupervisor.html)。
- **结论 4（EEP 56 自动收敛与两层 `_sup_sup` 根治空壳滞留与共享预算传染）**：OTP 24 引入 `significant` 与 `auto_shutdown` 实现动态子树声明式自毁，禁配 `permanent` 与 `simple_one_for_one` [[18]](https://www.erlang.org/eeps/eep-0056)[[19]](https://github.com/erlang/otp/pull/4521)。RabbitMQ `#16652` 单一全局 `simple_one_for_one`（100/1 s）熔断连累 52 条 Quorum Queue 永久搁浅；顶层配 `restart => temporary` 托管每实例中层监督者即可跳过 `add_restart/1` 免疫熔断 [[25]](https://github.com/rabbitmq/rabbitmq-server/issues/16652)。
- **结论 5（`permanent` 应用崩溃经五进程链写 Crash Dump 停节点，与 `init:stop/0` 分化）**：`application_master` 任组长并派生隐形进程 `X` 隔离启动 I/O，退出时经 `prep_stop` → 停根监督者 → `stop` → `kill_all_procs/0` 扫杀同组孤儿 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_master.erl)。`permanent`（及因 `shutdown` 非 `normal` 退出的 `transient`）应用崩溃令 `application_controller` 逆序停尽其余应用后退出，经 `init:terminate/3` 休眠 500 ms 调 `halt(String)` 写 `erl_crash.dump`，而 `init:stop/0` 以退出码 0 优雅退场 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_controller.erl)[[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/init.erl)。

全篇按结构、时序、成本与演进四条线索展开，串起 `#state{}` 与三进程拓扑、策略停启与停机链、爆炸半径与邮箱扫描成本，以及至 OTP 28/29 休眠与单查的四代演进。

![OTP 监督树四代演进：从静态策略到自动收敛与休眠](assets/18-supervision-trees-let-it-crash/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 如何保证逆序停、正序启且不滞留参数？ | `children_map` 自翻转、`dynamics` 分化、`try_again_restart`、`hibernate_after` | `supervisor:which_child/2` |
| 第 2 章 | 为何间隔 5.98 s 仍触 5 s 熔断？策略差多少？ | `monotonic_time(second)` 窗、`shutdown/1` + `unlink_flush/2`、并行关停 | `sys:get_state/1`、SASL 报表 |
| 第 3 章 | 动态子树如何自毁？Let It Crash 边界在哪？ | EEP 56 `significant`/`auto_shutdown`、`proc_lib:sync_start` 与分区监督 | `recon:proc_count/2` |
| 第 4 章 | 单个应用崩溃为何带走整节点并写 Dump？ | `application_master` 组长清场、`application_controller`、`init:terminate/3` | `application:info/0`、Crash Dump |
| 第 5 章 | 共享熔断、邮箱雪崩与边界停机如何发生？ | RabbitMQ `#16652`、Discord 2026 语音事故、EMQX `#20579` + 示意算例 | `observer` / `recon` / `logger` |
| 第 6 章 | 上线前与排障中如何审计监督树与停机配置？ | 12 项量化核查与架构加固基线 | `supervisor` / `application` |

---

## 第 1 章 · 监督进程内核：单 `gen_server` 骨架、逆序双结构与同步启停协议

### 1.1 `supervisor` 作为 `gen_server` 的行为约定与同步启动骨架

OTP 监督进程是标准 `-behaviour(gen_server)` 回调模块（`lib/stdlib/src/supervisor.erl:295`） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor.erl)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl)。全部控制面接口（`start_child/2`、`terminate_child/2`、`restart_child/2`、`delete_child/2`、`which_children/1`、`which_child/2`、`count_children/1`）均经 `call(Sup, Req) -> gen_server:call(Sup, Req, infinity)` 同步串行执行（`supervisor.erl:871–872, 949–965`）：

```erlang
/* lib/stdlib/src/supervisor.erl:949-965 (OTP 29.2) */
init({SupName, Mod, Args}) ->
    process_flag(trap_exit, true),
    case Mod:init(Args) of
        {ok, {SupFlags, StartSpec}} ->
            case init_state(SupName, SupFlags, Mod, Args) of
                {ok, State} when ?is_simple(State) -> init_dynamic(State, StartSpec);
                {ok, State} -> init_children(State, StartSpec);
                Error -> {stop, {supervisor_data, Error}}
            end;
        ignore -> ignore;
        Error -> {stop, {bad_return, {Mod, init, Error}}}
    end.
```

四条硬约束由此确定：首行 `trap_exit` 把子进程崩溃转为 `{'EXIT', Pid, Reason}` 而不杀监督者（见相邻篇 ERL-16）；非 `simple_one_for_one` 在 `init_children/2`（`supervisor.erl:967–980`）从左到右经 `proc_lib:start_link/5` 深度优先同步拉起全子树 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)，任一节点在 `do_start_child_i/3`（`supervisor.erl:1034–1058`）失败即调用 `terminate_children/2` 逆序回滚并以 `{stop, {shutdown, Reason}}` 退出 [[11]](https://www.erlang.org/doc/apps/stdlib/supervisor.html)；热升级 `code_change/3`（`supervisor.erl:1325–1385`）重调 `Mod:init(Args)`（须无副作用）并经 `update_childspec1/3` 迁移存活 `pid` 与 `KeepOld`；非 OTP 子系统可经 `lib/stdlib/src/supervisor_bridge.erl` 桥接（开 `trap_exit` + `link(Pid)`，`which_children` 返回 `[]`，关停调 `Mod:terminate/2`） [[2]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor_bridge.erl)[[12]](https://www.erlang.org/doc/apps/stdlib/supervisor_bridge.html)。因 `call/2` 写死 `infinity`，子进程在回调里反向同步调父监督者 `terminate_child/2` 或 `stop/1,3` 会立即死锁。

### 1.2 `#state{}` 与 `children = {Ids, Db}` 自翻转列表及 `dynamics` 双轨分化

监督者运行态收口于 `#state{}` 与 `#child{}`（`supervisor.erl:443–486`），默认 `strategy => one_for_one`、`intensity => 1`、`period => 5`、`auto_shutdown => never`、`restart => permanent`、`type => worker` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor.erl)，关键结构有三项取舍：

1. **`children = {Ids, Db}` 自翻转**：`Db` 是按 `child_id()` 索引的 Map，`Ids` 保序。`children_map/2`（`supervisor.erl:1951–1965`）以 `[Id|Acc]` 头插且不做尾部反转：`check_startspec/2` 正序 `[C1..C4]` 经 `start_children/2` 后常驻为逆序 `[C4..C1]`；`start_child/2` 头插维持后启先停；`terminate_children/2` 顺读逆序并翻回正序，无缝交 `start_children/2` 正序重启再翻回逆序（遇 `{abort, Reason}` 用 `lists:reverse(Ids) ++ [Id|Acc]` 保逆序回滚）。
2. **`dynamics` 双轨分化**：`simple_one_for_one` 存单模板于 `children`、实例于 `dynamics`（`supervisor.erl:2501–2540`）。`temporary` 用 `{mapsets, #{}}` 仅存 `Pid => []`、直接丢弃 `ExtraArgs`（静态 `save_child/2` 亦将参数置 `undefined`）；`permanent`/`transient` 用 `{maps, #{}}` 长期留存 `Pid => Args` 备重启。`erlang/otp#6870`（2023 年）因短连接动态子进程误配 `transient`，压测后滞留 58,043,584 字节（占节点内存 73.087%，含 1,285,115 个唯一二进制引用） [[20]](https://github.com/erlang/otp/issues/6870)。
3. **`count_children/1` 复杂度**：静态策略遍历 `Db` 逐一 `is_process_alive/1`（$`O(N)`$），`simple_one_for_one` 读 `map_size(Db)` 与 `dynamic_restarts` 为 $`O(1)`$（`supervisor.erl:1213–1249`）。

![监督进程双结构布局：逆序列表与动态子进程映射](assets/18-supervision-trees-let-it-crash/fig-02.svg)

### 1.3 四种策略停启路径与 `try_again_restart` 异步退让

`restart/3`（`supervisor.erl:1493–1569`）分派四种策略：`one_for_one` 仅重启故障项；`simple_one_for_one` 经 `dyn_erase` 后用原参数重启；`rest_for_one` 经 `split_child/2`（`supervisor.erl:1841–1851`）把逆序 `[S4, S3, Ch, S1, S0]` 拆出 `ChAfter = {[S4, S3, Ch], Db1}`，仅逆序停 S4→S3、正序启 Ch→S3→S4 再拼回；`one_for_all` 清已死项后逆序停全表并正序重启整组。若 `start_link` 返回 `{error, Reason}`，监督者将 `pid` 置 `{restarting, OldPid}`（连带兄弟置 `{restarting, undefined}`）并调用 `try_again_restart` 自发 `gen_server:cast` 让出循环（`supervisor.erl:1568–1569`），保证可优先响应上级 `shutdown` 与运维查询；每次 `handle_cast` 重试均重新进入 `add_restart/1` 扣减一次预算。

![停止逆序与重启正序：尾部切片与失败退避时序](assets/18-supervision-trees-let-it-crash/fig-03.svg)

### 1.4 OTP 28/29 现代演进：`hibernate_after`、`which_child/2` 与 `stop/1,3`

OTP 28.0 与 29.0 新增三项能力 [[11]](https://www.erlang.org/doc/apps/stdlib/supervisor.html)：OTP 28.0 `hibernate_after` 为 `simple_one_for_one` 保留 `infinity`，其余策略默认空闲 1000 ms 休眠，休眠与 `wakeup/1`（`supervisor.erl:1342–1348, 2098–2101`）均调 `purge_restarts/1` 清过期时间戳压缩堆（见相邻篇 ERL-04）；OTP 28.0 `which_child/2`（`supervisor.erl:795–804, 1183–1211`）提供 $`O(1)`$ 单查替代易 OOM 的 `which_children/1`；OTP 29.0 官方导出 `supervisor:stop/1,3`（`supervisor.erl:834–869`）封装 `gen_server:stop/3` 同步停子树。

---

## 第 2 章 · 重启语义、两段式关停协议与滑动窗口强度熔断

### 2.1 `permanent` / `transient` / `temporary` 退出原因分流

捕获 `{'EXIT', Pid, Reason}` 后，`find_child_and_args/2` 定位记录（`simple_one_for_one` 查 `dynamics` 为 $`O(1)`$，静态反查 `find_child_by_pid/2` 扫 `Db` 为 $`O(N)`$），交 `do_restart/3`（`supervisor.erl:1426–1444`）按顺序分流 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor.erl)：

| `restart` 类型 | `normal` / `shutdown` / `{shutdown, Term}` | 其他任意异常退出 | 是否计入 `intensity` | 退出后规格去向 |
|---|---|---|---|---|
| `permanent`（默认） | 记 `child_terminated` 并重启 | 记 `child_terminated` 并重启 | 全部计入 | 保留规格，更新 `pid` |
| `transient` | 静默不重启，进 `do_auto_shutdown` | 记 `child_terminated` 并重启 | 仅异常计入 | 静态留存；`simple` 删除 |
| `temporary` | 静默不重启，进 `do_auto_shutdown` | 记 `child_terminated`，永不重启 | 永不计入 | 立即删除规格 |

四条推论随之成立：`permanent` 子进程即便返回 `{stop, normal, State}` 仍触发重启并扣 `intensity`；`temporary` 永不触及 `add_restart/1`，是两层 `_sup_sup` 顶层免疫熔断的源码根基 [[25]](https://github.com/rabbitmq/rabbitmq-server/issues/16652)；`one_for_all`/`rest_for_one` 兄弟崩溃时，`temporary` 子进程在 `terminate_children/2`（`supervisor.erl:1575–1586`）被直接摘除不再拉起；`transient` 需带状态体面退场时应返回 `{stop, {shutdown, Term}, State}`。

### 2.2 `shutdown/1` 两段式关停、`unlink_flush/2` 与动态并行关停

主动关停由 `shutdown/1` 与 `unlink_flush/2`（`supervisor.erl:1609–1686`）实现（下以 `check_shutdown_reason` 折叠两个 `receive` 分支中内联展开的 `shutdown`/`{shutdown,_}`/`normal` 守卫）：

```erlang
/* lib/stdlib/src/supervisor.erl:1627-1686 (OTP 29.2) */
shutdown(#child{pid=Pid, shutdown=Time} = Child) ->
    Mon = monitor(process, Pid),
    exit(Pid, shutdown),
    receive {'DOWN', Mon, process, Pid, R0} -> check_shutdown_reason(Child, unlink_flush(Pid, R0))
    after Time ->
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, R0} -> check_shutdown_reason(Child, unlink_flush(Pid, R0)) end
    end.

unlink_flush(Pid, noproc) ->
    {links, Ls} = process_info(self(), links),
    T = case lists:member(Pid, Ls) of true -> infinity; false -> 0 end,
    receive {'EXIT', Pid, Reason} -> Reason after T -> child_process_unlinked end;
unlink_flush(Pid, Reason) ->
    unlink(Pid), receive {'EXIT', Pid, _} -> ok after 0 -> ok end, Reason.
```

协议具备四重防护：先 `monitor` 再 `exit(Pid, shutdown)`，即使子进程主动 `unlink(Sup)` 仍必收 `'DOWN'`；`unlink_flush/2` 在 `noproc` 时核对 `links` 等齐在途 `'EXIT'`（已断报 `child_process_unlinked`），常规路径则 `unlink` 后 `after 0` 清残余 `'EXIT'` 防误判二次崩溃；`brutal_kill` 直发 `kill`，整数毫秒（`worker` 默认 5000 ms）先发可捕获 `shutdown`（须子进程开 `trap_exit` 才跑 `terminate/2`），超时降级 `kill` 报 `shutdown_error`（且 `permanent` 仅接受 `shutdown`），`supervisor` 默认 `infinity`（配有限值会泄漏孙进程，而 `worker` 配 `infinity` 在清理卡死时锁死全树 [[11]](https://www.erlang.org/doc/apps/stdlib/supervisor.html)[[13]](https://www.erlang.org/doc/system/sup_princ.html)）；`simple_one_for_one` 的 `terminate_dynamic_children/1`（`supervisor.erl:1696–1794`）批量 `monitor` + 广播 `exit`，共享唯一 `erlang:start_timer(Time, self(), kill)` 并发回收 `'DOWN'` 并将同类异常折入 `EStack` 防日志风暴，到期 `maps:foreach` 一键广播 `kill`。

![子进程重启与关停状态机：三类策略与两段式强杀](assets/18-supervision-trees-let-it-crash/fig-04.svg)

### 2.3 滑动窗口 `intensity`/`period` 源码解剖与整数秒边界陷阱

`add_restart/1` 与 `can_restart/5`（`supervisor.erl:486, 2260–2290`）限制 `period`（默认 5）秒内最多重启 `intensity`（默认 1）次，超限则停全树并以 `shutdown` 退出：

```erlang
/* lib/stdlib/src/supervisor.erl:486, 2260-2290 (OTP 29.2) */
-define(DIRTY_RESTART_LIMIT, 1000).
add_restart(#state{intensity = 0} = S) -> {terminate, S};
add_restart(#state{intensity = I, restarts = R, nrestarts = NR} = S)
  when NR < min(I, ?DIRTY_RESTART_LIMIT) ->
    {ok, S#state{restarts = [erlang:monotonic_time(second)|R], nrestarts = NR + 1}};
add_restart(#state{intensity = I, period = P, restarts = R} = S) ->
    Now = erlang:monotonic_time(second),
    case can_restart(I - 1, Now - P, R, [], 0) of
        {true, NR1, R1}  -> {ok, S#state{restarts = [Now|R1], nrestarts = NR1 + 1}};
        {false, NR1, R1} -> {terminate, S#state{restarts = R1, nrestarts = NR1}}
    end.
can_restart(_, _, [], Acc, NR) -> {true, NR, lists:reverse(Acc)};
can_restart(_, T, [Restart|_], Acc, NR) when Restart < T -> {true, NR, lists:reverse(Acc)};
can_restart(0, _, [_|_], Acc, NR) -> {false, NR, lists:reverse(Acc)};
can_restart(N, T, [Restart|Rest], Acc, NR) -> can_restart(N - 1, T, Rest, [Restart|Acc], NR + 1).
```

`intensity = 0` 短路直返 `{terminate, S}`；`?DIRTY_RESTART_LIMIT = 1000` 快路径免裁剪且封顶脏列表。OTP 18 用 `erlang:monotonic_time(second)` 隔绝 NTP 回拨，但整数秒向下取整叠加严格小于 `Restart < Now - P`（`Now - Restart =< P` 均仍有效），使真实窗宽落入 `[P, P + 1)` 秒：

| 配置（`I`, `P`） | 崩溃墙钟时刻（s） | 取整单调秒 | 末次 `Threshold = Now - P` | 实际跨度 | 判定结果 |
|---|---|---|---|---|---|
| `I=1, P=5`（默认） | 10.01, 15.99 | 10, 15 | `15 - 5 = 10`（`10 < 10` 为假） | 5.98 s | 熔断 `terminate` |
| `I=1, P=5`（默认） | 10.99, 16.01 | 10, 16 | `16 - 5 = 11`（`10 < 11` 为真） | 5.02 s | 允许重启 `ok` |
| `I=2, P=10`（EMQX `#20579`） | 5.009, 10.010, 15.011 | 5, 10, 15 | `15 - 10 = 5`（`5 < 5` 为假） | 10.002 s | 第 3 次熔断 `terminate` |

对固定周期巡检任务，`period` 紧贴 `巡检周期 × intensity` 易触发边界误熔断 [[27]](https://github.com/emqx/emqx/issues/20579)，须至少预留 2 秒相位余量。

### 2.4 四种策略爆炸半径与串并行关停成本模型

对 8 子进程流水线 `[C1..C8]`（停 250 ms、启 150 ms、超时 5000 ms），C3 崩溃时的复算结果如下：

| 重启策略 | 主动关停数 | 重启数 | 爆炸半径 | 正常停启耗时（相对基线） | 单兄弟卡满 5000 ms 后耗时 |
|---|---|---|---|---|---|
| `one_for_one` | 0 | 1（C3） | 12.5% | 150 ms（1.00x） | 150 ms |
| `rest_for_one` | 5（C8→C4） | 6（C3→C8） | 75.0% | 2,150 ms（14.33x） | 6,900 ms |
| `one_for_all` | 7（其余全部） | 8（全组） | 100.0% | 2,950 ms（19.67x） | 7,700 ms |

对 1,000 动态子进程（正常退出 50 ms，5% 即 50 个挂死至 5000 ms）：全正常退出时串行 50.00 s vs `simple_one_for_one` 并行 0.05 s（1,000 倍）；含 5% 挂死时串行 297.50 s，并行凭共享 5000 ms 定时器严格封顶 5.00 s（59.5 倍）。

![四种重启策略横向对照：爆炸半径与停机耗时分化](assets/18-supervision-trees-let-it-crash/fig-05.svg)

---

## 第 3 章 · OTP 24 动态子树自动收敛（EEP 56）与 Let It Crash 的工程边界

### 3.1 EEP 56 `significant` 与 `auto_shutdown` 状态机及三条红线

协议会话与分布式事务常需多个进程协作组成动态子树。OTP 24.0 经 EEP 56（PR `#4521`）引入 `auto_shutdown` 与 `significant` [[18]](https://www.erlang.org/eeps/eep-0056)[[19]](https://github.com/erlang/otp/pull/4521)：非 `permanent` 子进程不重启并由 `del_child/2` 摘除后，调用 `do_auto_shutdown/2`（`supervisor.erl:1446–1470`） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor.erl)：

```erlang
/* lib/stdlib/src/supervisor.erl:1446-1470 (OTP 29.2) */
do_auto_shutdown(_Child, S=#state{auto_shutdown = never}) -> {ok, S};
do_auto_shutdown(Child, S) when not ?is_significant(Child) -> {ok, S};
do_auto_shutdown(_Child, S=#state{auto_shutdown = any_significant}) -> {shutdown, S};
do_auto_shutdown(_Child, S=#state{auto_shutdown = all_significant}) ->
    case children_any(fun(_, #child{pid = undefined}) -> false;
                         (_, #child{significant = true}) -> true;
                         (_, _) -> false end, S#state.children) of
        true  -> {ok, S};
        false -> {shutdown, S}
    end.
```

返回 `{shutdown, S}` 后，监督者以 `{stop, shutdown, S1}` 逆序停尽其余辅助进程并退出。校验函数 `do_check_flags/1` 与 `validSignificant/3`（`supervisor.erl:2075–2085, 2207–2215`）设下三条红线：`auto_shutdown => never` 禁配 `significant => true`；`restart => permanent` 禁配 `significant => true`；`simple_one_for_one` 禁启 `auto_shutdown`。跨早于 OTP 24 版本运行时，旧版会忽略这两个键并静默泄漏空壳监督者 [[11]](https://www.erlang.org/doc/apps/stdlib/supervisor.html)。

### 3.2 `one_for_all`/`rest_for_one` 静默失效边界与标准双层动态子树

自动关停仅在重要子进程自身退出进入 `do_restart/3` 时判定：在 `one_for_all` 或 `rest_for_one` 中，若非重要兄弟崩溃导致 `terminate_children/2` 连带停掉一个 `temporary` 重要子进程，该重要子进程被直接 `remove` 却不触发 `do_auto_shutdown/2`，监督者继续空转 [[18]](https://www.erlang.org/eeps/eep-0056)。标准动态会话模式（如 OTP `ssh`）采用两层结构：

```text
PoolSup  (simple_one_for_one, 子规格 type=supervisor, restart=temporary, shutdown=infinity)
 └─ ConnSup [实例 #k]  (one_for_one, auto_shutdown=any_significant)
     ├─ ConnWorker     (worker, restart=transient 或 temporary, significant=true)
     ├─ ReaderAux      (worker, restart=permanent, significant=false)
     └─ MetricsAux     (worker, restart=permanent, significant=false)
```

`ConnWorker` 退出后 `ConnSup` 自动逆序清场退出 `shutdown`，顶层 `PoolSup` 因 `temporary` 直接摘除且不递增 `intensity`，零泄漏且零跨实例传染；复用的调用方只需捕获自毁并发窗口内的 `exit:{noproc, _}` 按需重建。

![OTP 24 自动收敛域：重要子进程退场触发子树关停](assets/18-supervision-trees-let-it-crash/fig-06.svg)

### 3.3 Let It Crash 与误差内核（Error Kernel）的工程边界

Joe Armstrong（2003）以「误差内核」将系统切为极小且经严格防御校验的状态宿主（如托管 ETS 表所有权的 Table Heir）与外围随时可抛弃重建的工作进程 [[21]](https://erlang.org/download/armstrong_thesis_2003.pdf)。但在生产中滥用 Let It Crash 会撞上三条边界：

1. **只治内部瞬态错，不治外部持续不可用**：下游数据库切主或限流时，工作进程硬匹配崩溃会把监督树变成零退避同步重试循环，数秒内打穿 `intensity` 击垮自身 [[22]](https://www.erlang-in-anger.com/)[[23]](https://learnyousomeerlang.com/supervisors)；外部故障须在进程内以指数退避加抖动与断路器吸收。
2. **共享监督预算引发跨租户传染**：海量独立队列或连接以 `permanent`/`transient` 平铺在同一监督者下共用单只熔断器，局部 5% 抖动即可清光 95% 健康兄弟。
3. **多层 `intensity` 乘积放大**：深度 $`L`$ 的全 `permanent` 监督树击穿根节点前会经历 $`F_{\text{total}} = \prod_{k=1}^{L}(I_k + 1)`$ 次崩溃与 $`F_{\text{total}} - 1`$ 次重启——三层均设 `5` 会放行 $`6^3 = 216`$ 次叶进程崩溃与 215 次重启；合理做法是叶层留有限容错、中上层收紧至 `1` 或 `0`。

### 3.4 单进程监督者串行拥堵点：`proc_lib:sync_start` 扫描与分区监督

高并发动态派生时，单个 `supervisor` 串行吞吐全部 `start_child/2`，内部经 `proc_lib:start_link/5` 调 `proc_lib:sync_start/2`（`lib/stdlib/src/proc_lib.erl:438–454`） [[9]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)：

```erlang
/* lib/stdlib/src/proc_lib.erl:438-454 (OTP 29.2) */
sync_start({Pid, Ref}, Timeout) ->
    receive
        {ack, Pid, Return} -> erlang:demonitor(Ref, [flush]), Return;
        {nack, Pid, Return} -> flush_EXIT(Pid), _ = await_DOWN(Pid, Ref), Return;
        {'DOWN', Ref, process, Pid, Reason} -> flush_EXIT(Pid), {error, Reason}
    after Timeout -> kill_flush_EXIT(Pid), _ = await_DOWN(Pid, Ref), {error, timeout}
    end.
```

因 `{ack, Pid, Return}` 未携带 `Ref`，该选择性接收无法命中 OTP 24 `recv_marker` 零扫描优化（见相邻篇 ERL-05），每次派生都要线性扫描队头全部 $`Q`$ 条积压。设空邮箱基础耗时 $`t_{\text{base}} = 0.20\text{ ms}`$、扫描系数 $`c_{\text{scan}} = 10\text{ ns/条}`$（按 Discord 2026 年实测 10 万条加 1.00 ms [[26]](https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage)），$`S(Q) = t_{\text{base}} + c_{\text{scan}} Q`$，$`\mu(Q) = 1000 / S(Q)`$，在到达率 $`\lambda = 100\text{ 次/秒}`$ 下呈现非线性坍塌：

| 邮箱积压 $`Q`$ | 选择性接收增量 | 单次耗时 $`S(Q)`$ | 极限吞吐 $`\mu(Q)`$ | $`\lambda = 100/\text{s}`$ 利用率 $`\rho`$ | 稳态判定 |
|---|---|---|---|---|---|
| 0 | 0.00 ms | 0.20 ms | 5,000.0 /s | 0.020 | 稳定清空 |
| 10,000 | 0.10 ms | 0.30 ms | 3,333.3 /s | 0.030 | 可追平 |
| 100,000 | 1.00 ms | 1.20 ms | 833.3 /s | 0.120 | 延迟毛刺 |
| 500,000 | 5.00 ms | 5.20 ms | 192.3 /s | 0.520 | 临近失速 |
| 1,000,000 | 10.00 ms | 10.20 ms | 98.0 /s | 1.020 | 严格发散 |

若中途夹杂一次卡满 5000 ms 的 `terminate_child/2`，200 次/秒到达率下立憋 1,000 条新积压，叠加客户端重试迅速滑入 $`O(Q^2)`$ 发散。引入 `PartitionSupervisor`（或 Erlang 侧按 `phash2` 路由到 $`P`$ 个独立动态监督者） [[24]](https://hexdocs.pm/elixir/PartitionSupervisor.html)：$`P = 16`$ 时单分区扫描直降 256 倍、全节点总扫描降 16.0 倍。

---

## 第 4 章 · OTP Application 生命周期：组长进程、`application_controller` 与整节点停机链

### 4.1 `.app` 规格、分阶段启动与 OTP 26 并发 DAG 启动

监督树经 `.app` 封装为独立启停单元 [[14]](https://www.erlang.org/doc/apps/kernel/application.html)[[28]](https://www.erlang.org/doc/apps/kernel/app.html)：`mod` 为空属纯库应用（不启进程） [[4]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_controller.erl)；`applications` 与 `optional_applications` 由 `find_missing_dependency/2` 校验强依赖 `Apps -- OptApps`；`included_applications` 与 `start_phases` 由 `application_starter.erl:47–117` 按阶段递归调主从 `Mod:start_phase/3` [[7]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_starter.erl)；`maxT`（`application_master.hrl:23` 默认 `infinity`）到期经 `timer:exit_after` 正常退出 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_master.hrl)。OTP 26.0 在 `application.erl:350–482` 新增 `ensure_all_started(Apps, Type, concurrent)` [[3]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application.erl)，按依赖 DAG 把入度为 0 的应用经 `gen_server:send_request` 并发拉起、逐层解锁上游，任一失败即等在途落定并回滚全量已启应用。

### 4.2 `application_master` 三进程拓扑与 Group Leader 清场

带 `mod` 的应用由 `application_master:start_link/2` 构建三进程结构（`application_master.erl:88–161`） [[5]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_master.erl)：

```text
[AM (Group Leader)] --link--> [隐形进程 X (start_it/loop_it)] --link--> [Top Supervisor]
```

`AM` 在 `init/3` 调 `proc_lib:init_ack`、开 `trap_exit`、设 `group_leader(self(), self())` 并登记 `ac_tab`；另派隐形进程 `X` 同步跑 `M:start(Type, A)`，避免启动期 `io:format` 向身为组长的 `AM` 发 `io_request` 自锁（`AM` 全程在三套循环内经 `relay_to_group_leader/2` 转发 I/O）。停止或根监督者崩溃时，`X`（`loop_it/4`，`373–400` 行）与 `AM`（`terminate/2`、`kill_all_procs/0`，`238–242, 435–453` 行）依次执行：调可选 `Mod:prep_stop(AppState)` 摘流量刷缓冲 → 主动停机则向 `Top Supervisor` 发 `shutdown` 等逆序清完 → 调 `Mod:stop/1` 后 `X` 退出 → `AM` 循环扫 `processes()` 对全部 `group_leader == self()` 残留进程发 `kill` 直至归零，连裸 `spawn/1` 孤儿亦一并清场。

### 4.3 `application_controller`、`ac_tab` 与三种重启语义

单进程 `application_controller` 管理全节点应用状态、分布式故障转移/接管（`dist_ac` 定义 `start_phases` 时传 `{failover, Node}`）与 `config_change/3` [[15]](https://www.erlang.org/doc/system/applications.html)。它经 `spawn_link` + `enter_loop/4` 启动免额外 SASL 崩报，以 `{read_concurrency, true}` 公开 ETS `ac_tab` 承接零锁 `application:get_env/2,3`，显式 `application:stop/1` 则记 `stop_req` 并派 `spawn_stopper/3` 异步停机。某应用 `AM` 非预期退出时，`handle_info({'EXIT', Pid, Reason}, S)`（`application_controller.erl:1230–1256`）裁决节点去留：

```erlang
/* lib/kernel/src/application_controller.erl:1238-1253 (OTP 29.2) */
case lists:keyfind(AppName, 1, S#state.stop_req) of
    {_AppName, _Req} -> {noreply, S};
    false ->
        cntrl(AppName, S, {ac_application_stopped, AppName}),
        case lists:keyfind(AppName, 1, S#state.started) of
            {_AppName, temporary} -> info_exited(AppName, Reason, temporary), {noreply, NewS};
            {_AppName, transient} when Reason =:= normal -> info_exited(AppName, Reason, transient), {noreply, NewS};
            {_AppName, Type} ->
                info_exited(AppName, Reason, Type),
                {stop, to_string({application_terminated, AppName, Reason}), NewS}
        end
end
```

`application:start/1` 默认 `temporary`，Release `.boot` 常把核心业务标为 `permanent`：`temporary` 退出不伤节点；`transient` 仅 `Reason =:= normal` 保节点，但监督树退出原因为 `shutdown`，故 `application.erl:535–536` 明言其对监督树几乎无实用价值；`permanent` 任何非主动退出一律令 `application_controller` 返回 `{stop, ReasonStr, NewS}`。

### 4.4 整节点两条停机通道：`init:stop/0,1` 优雅退场 vs 内核进程终止写 Crash Dump

核对 `application_controller.erl:1263–1303` 与 `erts/preloaded/src/init.erl:924–1157`，整节点停机分两条通道 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/init.erl)：

- **通道一：优雅停机（`init:stop/0,1` 或 `SIGTERM`）**：`init` 启 `-shutdown_time`（默认 `infinity`）看门狗、通知 `global_name_server` 准备停机，逆序向 Kernel pid 发 `shutdown`。`application_controller:terminate/2` 先调可选 `kernel:shutdown_func`，按 `kernel:shutdown_timeout`（默认 `infinity` [[16]](https://www.erlang.org/doc/apps/kernel/kernel_app.html)）逆序停尽 `S#state.running` 各应用——期间拦截并发 `$gen_call` 立回 `{error, terminating}` 防死锁、超时降级 `kill`，末删 `ac_tab`。若 `-shutdown_time` 到期则打断等待，`init` 经 `processes_iterator/0` 强杀非系统进程并停 `heart`/`logger`，调 `halt()` 以码 0 退场且不写 Crash Dump [[17]](https://www.erlang.org/doc/apps/erts/init.html)。
- **通道二：`permanent`（或异常 `transient`）应用崩溃引发内核进程终止**：`application_controller` 先跑 `terminate/2` 逆序优雅停掉节点内其余全部应用后退出；因其登记在 `init` 的 `State#state.kernel` 并有 link，`init:terminate/3`（`init.erl:1139–1148`）收到退出后先 `sleep(500)` 留给 `logger` 刷盘，随后调 `crash("Kernel pid terminated", [application_controller, ReasonStr])` → `erlang:halt(String)`，写完整 `erl_crash.dump` 并以非零码退出交外层编排器重启 [[22]](https://www.erlang-in-anger.com/)。

![应用崩溃触发停机链：从组长清理到内核进程终止](assets/18-supervision-trees-let-it-crash/fig-07.svg)

顺着「动态同构 vs 固定拓扑 → 单邮箱派生速率 → 依赖方向 → 进程内退避边界」四步决策树，可在设计期收口策略、分层与熔断边界。

![监督树防雪崩选型树：策略、分层隔离与熔断边界](assets/18-supervision-trees-let-it-crash/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：共享熔断级联、单监督邮箱雪崩与永久应用停机

以下三起公开事故均取自 2026 年一手复盘与开源 Issue，末节附声明的示意算例量化三层乘积放大与慢挂失效。

### 5.1 【公开事故】RabbitMQ 全局 `simple_one_for_one` 熔断级联致 52 条 Quorum Queue 永久搁浅（`rabbitmq/rabbitmq-server#16652`，2026）

- **现象与一手证据**：2026 年 6 月 `rabbitmq/rabbitmq-server#16652` 披露，运行 RabbitMQ 4.2.4（OTP 27.3.4.2）、承载约 564 条 `at-least-once` 死信 Quorum Queue 的 3 节点集群在成员变更期间，52 条队列永久搁浅（成员卡死 `noproc`、无 Leader，只能人工 `ra:restart_server`），普通 Quorum Queue 未受波及 [[25]](https://github.com/rabbitmq/rabbitmq-server/issues/16652)。每台存活节点 `ra_server_sup` 录得 500 条以上 `reached_max_restart_intensity`，节点唯一的 `rabbit_fifo_dlx_sup` 自身最多放弃一次。
- **机制根因与解法**：队列升主调用 `supervisor:start_child(rabbit_fifo_dlx_sup, [QRef])`，全节点 DLX worker 共用单一全局 `simple_one_for_one`（`100/1 s`）。切主震荡时大批 worker 因 `{error, ra_command_failed}` 集中退出（1 秒超 80 次），击穿 100/1 共享预算令 `rabbit_fifo_dlx_sup` 熔断；随后各队列升主纷纷抛 `exit:{noproc, ...}`，在约 1.1 秒内连崩 3 次打穿每队列 `ra_server_sup`（`2/5 s`）而被永久放弃。该 Issue（截至 2026 年 9 月仍开启，PR `#16672` 因非技术原因未合入）指出根治方案为两层 `_sup_sup`：顶层 `simple_one_for_one` 配 `restart => temporary` 托管每队列独立 `worker_sup`，跳过 `add_restart/1` 免疫熔断。

### 5.2 【公开事故】Discord 语音同步器单进程监督者同步 `start_child` 邮箱雪崩（2026）

- **现象与一手证据**：2026 年 3 月 25 日 12:13–15:30 PDT，Discord 全球音视频降级超 3 小时，大量用户卡在「Awaiting Endpoint」 [[26]](https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage)。Kubernetes 缩容误停 `us-east1-b` 50% 会话 Pod 切断全网 17% 活跃会话，重连洪峰冲向 15 台 Elixir/Erlang 语音同步器，进程邮箱垂直飙升、全部节点掉出 `etcd` 哈希环；`recon` 倒排 `message_queue_len` 榜首为内部连接池 `Holster.Pool` 的单一 `DynamicSupervisor`。
- **机制根因与加固**：每条新 SFU HTTPS 连接串行穿过 `Holster.Pool` 与 `gun` 两只单进程监督者，其同步 `start_child` 选择性接收在 ~100,000 条积压下每次加 ~1 ms，涨至 1,000,000 条遇 100 次/秒到达率即永久发散；因 `etcd` 心跳共用这两只监督者，阻塞超 60 s TTL 令节点掉环，13:05 全重启在 4 分钟内再次填满。长期以 `PartitionSupervisor` 替换单一池监督者、把 `gun` 并入池内移除全局监督者，并隔离服务发现与业务出站故障域。

### 5.3 【公开事故】EMQX Replicant 因 `emqx_license_sup` 边界熔断经 `application_controller` 拖垮整节点（`emqx/emqx#20579`，2026）

- **现象与一手证据**：2026 年 12 月 `emqx/emqx#20579` 披露，EMQX `6.3.4-rc.2`（OTP 28、Mria 1.0.2，100,100 连接 / 600,000 订阅）对 3 台 Core 指向 Replicant `R1` 施加 3 分钟 1 Mbps 单向限速后，21:14:25.878、21:14:30.879、21:14:35.880 三个连续拉起的 `emqx_license_resources` 均在 `ets:lookup_element(bpapi, {multicall, emqx_license}, 3)` 报 `badarg (cause => badkey)` 崩溃 [[27]](https://github.com/emqx/emqx/issues/20579)。21:14:35.881 `emqx_license_sup` 熔断停监听器，21:14:53 写 Crash Dump 停机，Slogan 直指永久应用终止：

```text
Slogan: Kernel pid terminated (application_controller) ("{application_terminated,emqx_license,shutdown}")
```

- **机制根因与互证**：`emqx_license_sup` 配 `permanent` 与 `intensity = 2, period = 10` s；隔离复现中三次崩溃落于 5.009/10.010/15.011 s，恰好踩中 `supervisor.erl:2274–2286` 整数秒边界（`Threshold = 15 - 10 = 5`，`5 < 5` 为假，未过期即熔断），旁路巡检硬读缺键便经 `permanent` 应用链带垮整台十万连接节点。

### 5.4 【示意】三层监督树级联放大、爆炸半径与同步阻塞耗时算例

以下为按机制构造的示意场景，数字为算例（不含真实企业，数值由复算脚本按 OTP 29.2 源码语义复算）。

- **拓扑与快崩级联**：三层全 `permanent` 监督树——叶层 `S1`（`3/5 s`）、中层 `S2`（`2/30 s`）、顶层 `S3`（`1/60 s`），每层清场 400 ms、单轮崩溃重启 150 ms。`S1` 第 4 次崩溃退出耗 1,000 ms（跨度 0.45 s）；`S2` 经 3 个 `S1` 化身耗 3,400 ms（跨度 2.00 s）；`S3` 经 2 个 `S2` 化身耗 7,200 ms（7.20 s，跨度 3.40 s），累计 24 次叶进程崩溃 / 23 次重启（18 + 4 + 1）。对照全默认 `(1,1,1)` 为 8 次崩溃 / 7 次重启（2.60 s），而过度放宽的 `(5,5,5)` 飙升至 216 次崩溃 / 215 次重启（41.00 s）。
- **慢挂失灵**：若单轮耗 5,200 ms（5000 ms `shutdown` 超时 + 200 ms 启动），`S1` 三次间隔达 15.60 s 远超 5 s 窗口，旧记录每次均因 `Restart < Now - 5` 归零，永不向上熔断而陷无限僵尸循环；叠加 200 次/秒 `start_child`，单次 5 s 阻塞立憋 1,000 条积压滑向邮箱雪崩。

![三层熔断放大与邮箱阻塞：快崩级联对比慢挂死锁](assets/18-supervision-trees-let-it-crash/fig-09.svg)

---

## 第 6 章 · Runbook：监督树健壮性与应用生命周期线上治理清单

- [ ] **排查全局 `simple_one_for_one` 共享熔断风险**：检索 `simple_one_for_one` 且子进程为 `permanent`/`transient` 的监督者；动态实例超 50 个时改两层 `_sup_sup`（顶层 `restart => temporary`、中层每实例独立 `one_for_one`），消除 RabbitMQ `#16652` 类全节点传染。
- [ ] **巡检动态监督者邮箱积压与派生速率**：用 `recon:proc_count(message_queue_len, 10)` 与 `supervisor:count_children/1` 抽检 [[22]](https://www.erlang-in-anger.com/)；稳态积压超 100 或峰值 `start_child` 超 500 次/秒时迁至 `PartitionSupervisor`（8–16 分片匹配核数），并将服务发现心跳与业务出站池拆树隔离。
- [ ] **用 `which_child/2` 替换高频 `which_children/1`**：子进程超 1,000 个时改用 OTP 28 `supervisor:which_child/2` 或 ETS/Registry 查 `Pid`，避免构造巨型列表诱发 OOM。
- [ ] **审计动态监督进程内存与 `ExtraArgs` 载荷**：检查 `erlang:process_info(SupPid, memory)`；单进程超 10 MiB 且非 `temporary` 时核查启动参数是否含大二进制，短连接改 `temporary` 落入 `mapsets` 丢弃参数，需重启者仅传紧凑键名。
- [ ] **核算多层 `intensity` 乘积与慢挂周期匹配度**：控制有状态子系统总乘积 $`\prod(I_k + 1) \le 24`$（顶层取 1 或 0），并使 `period` 同时大于「定时周期 × `intensity` + 2 s 余量」与单轮 `shutdown` 超时之和。
- [ ] **核验全部 `supervisor` 与 `worker` 的 `shutdown` 配置**：确保 `type => supervisor` 全保持 `shutdown => infinity` 防泄漏孙进程，确认 `worker` 无未验证死锁的 `infinity` 并按实测将 5000 ms 收敛至 1000–3000 ms。
- [ ] **审计 EEP 56 `auto_shutdown` 与策略组合**：排除 `one_for_all`/`rest_for_one` 中混用 `temporary` 重要子进程，并确认其父监督者配 `temporary`/`transient` 而非 `permanent`。
- [ ] **核对应用 `RestartType` 故障定级**：查 `application:info/0` 的 `started` 列表 [[14]](https://www.erlang.org/doc/apps/kernel/application.html)；仅基础应用与核心主应用留 `permanent`，旁路统计与许可巡检改 `temporary` 配告警，防重演 EMQX `#20579`。
- [ ] **建立四级优雅停机超时梯度**：确保满足 `单应用串行 shutdown 总和 < kernel:shutdown_timeout < erl -shutdown_time < 容器 terminationGracePeriodSeconds`（如 10 s < 15 s < 25 s < 35 s），保障 `prep_stop/1` 与逆序清理先于 `SIGKILL` 完成。
- [ ] **清除以崩溃充当外部重试循环的反模式**：评审 `init/1` 与定时 `handle_info/2` 中的硬匹配（如 `ok = db:connect()`、`ets:lookup_element/3`），改为 `continue` 异步建连、指数退避加抖动与判空降级。
- [ ] **核查 OTP 28+ 监督者 `hibernate_after` 生效状态**：抽查非 `simple` 监督者休眠率；若监控每 500 ms 调 `count_children/1` 打断默认 1000 ms 休眠计时器，把采集间隔放宽至 5–10 s。
- [ ] **固化 `erl_crash.dump` Slogan 首分钟定界流程**：异常退出后先 `head -n 20 erl_crash.dump` 查 `Slogan`；若命中 `Kernel pid terminated (application_controller) ("{application_terminated,App,shutdown}")`，倒序拉取停机前 30 s 内该 `App` 的 `SUPERVISOR REPORT` 先锁失控子进程再排其他原因。

---

## 延伸阅读

- 本书相邻篇：[ERL-04 进程控制块 PCB 与 hibernate/0 瘦身](./04-process-pcb-heap-stack-mailbox.md)、[ERL-05 信号双队列与选择性接收优化](./05-signals-mailbox-priority-receive.md)、[ERL-16 Link、Monitor 与 Exit 信号语义](./16-links-monitors-exit-signals.md)、[ERL-17 gen_server / gen_statem 内核与邮箱背压](./17-gen-server-statem-backpressure.md)、[ERL-19 双版本代码表与热代码升级](./19-code-loading-hot-upgrade-purge.md)、[ERL-22 生产追踪、Crash Dump 与在线诊断](./22-tracing-recon-crash-dumps-observer.md)。
- 跨书专题：[SRE-Control](https://zyaochen.github.io/sre-control/)（过载保护、熔断器与重试风暴控制）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（运行时优雅停机与容器生命周期治理）、[Outage Anatomy](https://zyaochen.github.io/outage-anatomy/)（级联故障与惊群雪崩解剖）、[分布式算法演进录](https://zyaochen.github.io/distributed-algorithms/)（一致性哈希环、Raft 切主与租约失效）。

---

## 参考文献

[1] Erlang/OTP Team. `lib/stdlib/src/supervisor.erl` — Supervision Strategies, Sliding Window Intensity, Shutdown & OTP 28/29 Extensions (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor.erl)

[2] Erlang/OTP Team. `lib/stdlib/src/supervisor_bridge.erl` — Generic Supervisor Bridge Behaviour (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor_bridge.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/supervisor_bridge.erl)

[3] Erlang/OTP Team. `lib/kernel/src/application.erl` — OTP Application API & Concurrent DAG Startup (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application.erl)

[4] Erlang/OTP Team. `lib/kernel/src/application_controller.erl` — Application Lifecycle, `ac_tab` & Node Termination Trigger (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_controller.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_controller.erl)

[5] Erlang/OTP Team. `lib/kernel/src/application_master.erl` — Group Leader Process, Invisible Process X & `kill_all_procs` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_master.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_master.erl)

[6] Erlang/OTP Team. `lib/kernel/src/application_master.hrl` — `#appl_data{}` Record Definition (`maxT`, `maxP`) (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_master.hrl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_master.hrl)

[7] Erlang/OTP Team. `lib/kernel/src/application_starter.erl` — Start Phases Execution for Included Applications (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_starter.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_starter.erl)

[8] Erlang/OTP Team. `erts/preloaded/src/init.erl` — System Boot, `init:stop/0,1`, `-shutdown_time` & Kernel Pid Crash Handler (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/init.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/init.erl)

[9] Erlang/OTP Team. `lib/stdlib/src/proc_lib.erl` — `start_link/5` & `sync_start/2` Selective Receive Handshake (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)

[10] Erlang/OTP Team. `lib/stdlib/src/gen_server.erl` — Generic Server Loop Underlying `supervisor` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl)

[11] Erlang/OTP Team. `supervisor` Module Reference Manual (OTP 29.2 / stdlib 8.1.3, 2026) [https://www.erlang.org/doc/apps/stdlib/supervisor.html](https://www.erlang.org/doc/apps/stdlib/supervisor.html)

[12] Erlang/OTP Team. `supervisor_bridge` Module Reference Manual (OTP 29.2 / stdlib 8.1.3, 2026) [https://www.erlang.org/doc/apps/stdlib/supervisor_bridge.html](https://www.erlang.org/doc/apps/stdlib/supervisor_bridge.html)

[13] Erlang/OTP Team. Supervisor Behaviour — Erlang System Documentation v29.2 (2026) [https://www.erlang.org/doc/system/sup_princ.html](https://www.erlang.org/doc/system/sup_princ.html)

[14] Erlang/OTP Team. `application` Module Reference Manual (OTP 29.2 / kernel 11.0.5, 2026) [https://www.erlang.org/doc/apps/kernel/application.html](https://www.erlang.org/doc/apps/kernel/application.html)

[15] Erlang/OTP Team. Applications — Erlang System Documentation v29.2 (2026) [https://www.erlang.org/doc/system/applications.html](https://www.erlang.org/doc/system/applications.html)

[16] Erlang/OTP Team. Kernel Application Configuration Parameters (`shutdown_timeout`, `shutdown_func`) (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/kernel/kernel_app.html](https://www.erlang.org/doc/apps/kernel/kernel_app.html)

[17] Erlang/OTP Team. `init` Module Reference Manual (OTP 29.2 / erts 17.1.3, 2026) [https://www.erlang.org/doc/apps/erts/init.html](https://www.erlang.org/doc/apps/erts/init.html)

[18] Maria Scott & Jan Uhlig. EEP 56: Automatic supervisor shutdown triggered by termination of significant children (2021) [https://www.erlang.org/eeps/eep-0056](https://www.erlang.org/eeps/eep-0056)

[19] Erlang/OTP PR #4521. Implement EEP 56 (`auto_shutdown` and `significant` children in `supervisor`) (2021) [https://github.com/erlang/otp/pull/4521](https://github.com/erlang/otp/pull/4521)

[20] Erlang/OTP Issue #6870. Supervisor with `simple_one_for_one` strategy retains memory for `transient` children after load test (2023) [https://github.com/erlang/otp/issues/6870](https://github.com/erlang/otp/issues/6870)

[21] Joe Armstrong. Making reliable distributed systems in the presence of software errors — PhD Thesis, Royal Institute of Technology (2003) [https://erlang.org/download/armstrong_thesis_2003.pdf](https://erlang.org/download/armstrong_thesis_2003.pdf)

[22] Fred Hebert. Stuff Goes Bad: Erlang in Anger (2014–2024) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[23] Fred Hebert. Learn You Some Erlang — Who Supervises The Supervisors? (2013–2024) [https://learnyousomeerlang.com/supervisors](https://learnyousomeerlang.com/supervisors)

[24] Elixir Team. `PartitionSupervisor` Module Documentation (Elixir v1.20.5, 2026) [https://hexdocs.pm/elixir/PartitionSupervisor.html](https://hexdocs.pm/elixir/PartitionSupervisor.html)

[25] RabbitMQ Issue #16652. `at_least_once` DLX quorum queues permanently stranded during membership churn via `rabbit_fifo_dlx_sup` max restart intensity (2026) [https://github.com/rabbitmq/rabbitmq-server/issues/16652](https://github.com/rabbitmq/rabbitmq-server/issues/16652)

[26] Discord Engineering. You've Got (Too Much) Mail: Behind the Scenes of the 3/25/26 Voice Outage (2026) [https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage](https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage)

[27] EMQX Issue #20579. Replicant exits when `emqx_license_resources` repeatedly reads a missing `bpapi` version (`emqx_license_sup` max restart intensity -> `application_controller` termination) (2026) [https://github.com/emqx/emqx/issues/20579](https://github.com/emqx/emqx/issues/20579)

[28] Erlang/OTP Team. `app` Application Resource File Specification (OTP 29.2 / kernel 11.0.5, 2026) [https://www.erlang.org/doc/apps/kernel/app.html](https://www.erlang.org/doc/apps/kernel/app.html)

---

上一篇：[ERL-17｜OTP 容错与热代码演化｜gen_server / gen_statem 内核、同步调用超时与邮箱背压](./17-gen-server-statem-backpressure.md) · [目录](./README.md) · 下一篇：[ERL-19｜OTP 容错与热代码演化｜双版本代码表、热代码升级、Purge 杀进程与模块字面量清理](./19-code-loading-hot-upgrade-purge.md)
