# ERL-17｜OTP 容错与热代码演化｜gen_server / gen_statem 内核、同步调用超时与邮箱背压

> **一句话**：OTP 以 `proc_lib` 同步握手、`gen` 进程别名防污染协议与 `sys` 系统消息骨架封装出可观测、可热更的通用行为体，而单进程串行上限、5,000 ms 默认同步超时与无界邮箱决定了背压与分片才是生产稳定性的分水岭。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的 `proc_lib.erl`、`gen.erl`、`gen_server.erl`、`gen_statem.erl` 与 `sys.erl` 逐层拆到源码行级，厘清 `init_fail/3` 如何消除启动资源竞态、`gen:do_call/4` 组合 `monitor/3` 与 Process Alias 拦截迟到回复的精确边界、`gen_statem` 暂存重放与三类定时器的墓碑去重机制，以及单进程瓶颈、重试级联雪崩与背压治理的量化选型。
>
> 使用方式：可顺读建立从 OTP 行为体内核到邮箱背压工程的完整模型，也可直接查阅末节 Runbook 排查线上邮箱积压、同步超时与状态机异常退出。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3 / STDLIB 8.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（`init_fail/3` 先等退出再回传，消除重启资源竞态）**：行为体底层经 `proc_lib:start_link/5` 原子挂载 `[link, monitor]` 启动，并写 `$ancestors`、`$initial_call` 与 OTP 27 `$process_label` [[4]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)[[14]](https://www.erlang.org/doc/apps/stdlib/proc_lib.html)。OTP 26 `proc_lib:init_fail/3` 发 `{nack, Pid, Ret}` 后退出，父进程经 `flush_EXIT` 与 `await_DOWN` 确认端口和注册名释放后才返回。
- **结论 2（`gen:do_call/4` 以 `{alias, demonitor}` 拦截迟到回复，却救不了服务端僵尸计算）**：OTP 29.2 的 `gen:do_call/4` 与 `do_send_request/3` 调 `monitor(process, Process, [{alias, demonitor}])` 并以 `[alias | Mref]` 发包，超时后 `demonitor(Mref, [flush])` 停用别名并 `after 0` 捞取已先入队回复 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl)[[11]](https://www.erlang.org/eeps/eep-0053)。但已入服务端邮箱的请求仍被逐条执行；在 2,000 req/s 上限下，队列过 10,000 条（5 s 延迟线）后有效吞吐归零。
- **结论 3（OTP 28/29 改用零参 `hibernate/0` 保留栈休眠与回调缓存）**：OTP 29.2 的 `gen_server` 与 `gen_statem` 以 `erlang:hibernate/0` 替代弃栈重启的 `proc_lib:hibernate/3`，并在 `#server_data{}` 缓存四个外部回调 `fun`，唤醒与 `sys` 恢复时经 `update_callback_cache/1` 刷新 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl)[[3]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_statem.erl)。
- **结论 4（`gen_statem` 靠三队列排序与墓碑 Map 守住状态语义，29.2 尚存四元组边界缺陷）**：引擎按 `next_event` → 反序 FIFO `postponed` → 原队列余项 → 零毫秒队 `t0q` → 外部邮箱严格保序，以 `TimerRef => []` 墓碑 $`O(1)`$ 丢弃陈旧超时。OTP 29.2 仍含 `#12424`（跳过 `terminate/3`）与 `#12425`（变量复用误杀多选项），PR `#12428` 已合入修复（目标 OTP 29.3）[[25]](https://github.com/erlang/otp/issues/12424)[[26]](https://github.com/erlang/otp/issues/12425)[[27]](https://github.com/erlang/otp/pull/12428)。
- **结论 5（无背压 `cast` 与单进程扇入是高核数集群的主要雪崩源）**：单进程 M/M/1 在 99% 利用率下 P99 放大至服务时间的 460 倍，5 s 超时配 2 次重试单跳放大 3.00x、3 跳达 27x。Discord 2026 年复盘证实：单进程 Supervisor 邮箱达 100k 给选择性接收加约 1 ms，达 1M 且维持 100/s spawn 时无法追平，拖垮 `etcd` 60 s 续租 [[22]](https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage)。

本篇从四维展开：结构上拆解 `proc_lib` 字典契约、`#server_data{}` 缓存与 `gen_statem` 的 `#params{}` / `#state{}`；时序上追踪启动握手、`[{alias, demonitor}]` 超时拦截、`{continue, C}` 与 `postpone`/`t0q` 链路；成本上量化 M/M/1 尾延迟、选择性接收 $`O(N)`$ 临界点、重试放大与背压内存上界；演进上梳理四代行为体内核更替。

![OTP 行为体内核四代演进：消除迟到回复与弃栈休眠](assets/17-gen-server-statem-backpressure/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | OTP 行为体如何统一启动握手、崩溃报告与热更？ | `proc_lib:start_link`、`init_fail/3`、`$ancestors`、`sys` 协议 | `proc_lib:translate_initial_call/1`、`sys:get_status/1` |
| 第 2 章 | `gen_server:call` 超时后为何不再污染调用方邮箱？ | `[{alias, demonitor}]`、`[alias\|Mref]`、`continue`、`hibernate/0` | `gen_server:send_request/4`、`beam_ssa_recv` |
| 第 3 章 | `gen_statem` 如何保证切态时事件与定时器不乱序？ | 双回调模式、`postpone` 回灌、`t0q`、三类超时与墓碑 Map | `sys:statistics/2`、`gen_statem` 调试日志 |
| 第 4 章 | 单个热 `gen_server` 如何拖垮多核节点？怎么加背压？ | M/M/1、僵尸计算、重试放大、`send_request` 窗口、`credit_flow` | `process_info(Pid, message_queue_len)`、`recon:proc_count/2` |
| 第 5 章 | 邮箱扫描雪崩、单点超时与状态机解析缺陷如何引爆？ | Discord 2026、`otp#10282`、`#12424`/`#12425` + 校验器算例 | `recon:proc_window/3`、`erlang:system_monitor/2` |
| 第 6 章 | 上线前与排障中按什么阈值逐项排查行为体风险？ | 12 项量化核查、邮箱水位熔断与超时治理基线 | `recon` / `sys` / `erlang:process_info/2` |

---

## 第 1 章 · OTP 通用进程骨架：`proc_lib` 同步启动、`gen` 抽象层与 `sys` 治理协议

裸 `erlang:spawn_link/3` 进程缺乏就绪同步、崩溃上下文与热更挂起协议。OTP 用三层正交模块补齐契约：`proc_lib` 负责启动同步与崩溃取证，`gen` 封装注册名解析与请求/响应协议，`sys` 提供挂起、状态观测与热切协议 [[14]](https://www.erlang.org/doc/apps/stdlib/proc_lib.html)[[15]](https://www.erlang.org/doc/apps/stdlib/sys.html)[[18]](https://www.erlang.org/doc/system/spec_proc.html)。

### 1.1 `proc_lib:start_link` 同步启动握手、`init_ack` 与 OTP 26 `init_fail/3`

调用 `gen_server:start_link/4` 或 `gen_statem:start_link/4` 时，控制流先经 `gen:start/6`（`gen.erl:109–115`）检查重名，再委派 `proc_lib:start_link/5` 用 `?VERIFY_NO_MONITOR_OPT` 拒收用户透传的 `monitor` 选项，以 `spawn_opt(..., [link, monitor | SpawnOpts])` 原子建链并进入 `sync_start/2`（`proc_lib.erl:438–454`） [[4]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)：

```erlang
%% lib/stdlib/src/proc_lib.erl:438-454 (OTP 29.2)
sync_start({Pid, Ref}, Timeout) ->
    receive
        {ack, Pid, Return} ->
            erlang:demonitor(Ref, [flush]),
            Return;
        {nack, Pid, Return} ->
            flush_EXIT(Pid),
            _ = await_DOWN(Pid, Ref),
            Return;
        {'DOWN', Ref, process, Pid, Reason} ->
            flush_EXIT(Pid),
            {error, Reason}
    after Timeout ->
            kill_flush_EXIT(Pid),
            _ = await_DOWN(Pid, Ref),
            {error, timeout}
    end.
```

四条分支分别覆盖四类启动结局与竞态防护：

- **成功握手（`{ack, Pid, Return}`）**：子进程完成注册名绑定与 `Mod:init/1` 后发 `proc_lib:init_ack(Starter, {ok, self()})`；父进程 `demonitor(Ref, [flush])` 后返回 `{ok, Pid}`，保证监督树按序拉起下游。
- **OTP 26 优雅失败（`{nack, Pid, Return}`）**：旧版在 `ignore` 或重名时先 `init_ack` 再 `exit(normal)`，父进程立即重试会撞上未释放的端口或注册名。OTP 26.0 新增 `proc_lib:init_fail/3`（`proc_lib.erl:735–748`）发 `{nack, self(), Return}` 后退出；父进程先 `flush_EXIT` 再 `await_DOWN` 确认销毁才返回。`gen_server:init_it/6`（2258–2266 行）遇 `{error, Reason}` 或 `ignore` 先解注册再调 `init_fail/3` 以 `normal` 退出，零多余崩溃日志。
- **初始化崩溃与超时强杀**：`Mod:init/1` 异常或 `{stop, Reason}` 走 `'DOWN'` 并写崩溃报告；超时调 `kill_flush_EXIT(Pid)`（614–619 行），先 `unlink` 再 `exit(Pid, kill)`、清残余 `'EXIT'` 后 `await_DOWN`，防止 `killed` 反向杀父。`start_monitor/5`（OTP 23.0）由 `gen:monitor_return/1`（`gen.erl:174–184`）消费失败回放的 `'DOWN'`。

![同步启动：init_fail 先等退出再回传](assets/17-gen-server-statem-backpressure/fig-02.svg)

### 1.2 `$ancestors`、`$initial_call` 与 OTP 27 `$process_label` 进程字典契约

`proc_lib:init_p/5`（`proc_lib.erl:326–337`）写入字典契约并用 `try ... catch` 裹住整个生命周期：

- **`$ancestors`**：存 `[Parent | ParentAncestors]`，优先记录父进程本地注册名，供 `gen:get_parent/0` 与 `observer` 重建监督树。
- **`$initial_call`**：裸 `process_info(Pid, initial_call)` 仅见 `{proc_lib, init_p, 5}`；`trans_init/3`（929–944 行）还原 `{Module, init, 1}` 或 `{supervisor, Module, 1}`，供 `c:i/0` 与 `recon` 归因 [[21]](https://github.com/ferd/recon)。
- **`$process_label`（OTP 27.0）**：`proc_lib:set_label/1`（869–891 行）为动态连接与分片进程写结构化标签（如 `{shard, 7}`），崩溃日志自动携带且零 Atom 泄漏。

异常进入 `exit_p/3`（350–368 行）时，除 `normal`/`shutdown`/`{shutdown, Term}` 外输出含最多 15 个非 `trap_exit` 链接邻居（`max_neighbours() -> 15`）的 `CRASH REPORT`，并将 `error`/`throw` 转为 `exit` 类别防 ERTS 重复打印。

### 1.3 `sys` 系统消息协议：挂起、代码热切、`format_status/1` 与 `proc_lib:stop/3`

行为体与特殊进程均在主循环处理 `{system, From, Req}` 与父进程 `{'EXIT', Parent, Reason}` [[18]](https://www.erlang.org/doc/system/spec_proc.html)。`sys` 控制命令经 `sys:send_system_msg/2,3`（`sys.erl:748–762`）发标签为 `system` 的 `gen:call`（默认 5,000 ms） [[5]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/sys.erl)：

```text
运维 / release_handler ── gen:call(Pid, system, Req, 5000) ──▶ decode_msg / loop_msg
   └─ sys:handle_system_msg(running, Req, From, Mod, Debug, Misc, Hib)
       ├─ suspend      → reply(ok) → suspend_loop（仅接收 system 与 Parent EXIT）
       ├─ change_code  → 仅 suspended 态放行 → Mod:system_code_change → 保持 suspended
       ├─ resume       → reply(ok) → 尾调用 Mod:system_continue 回到业务循环
       ├─ get_state/status → 回调 system_get_state / format_status → 继续当前态
       └─ {terminate,R}    → reply(ok) → 尾调用 Mod:system_terminate
```

三处运维边界：其一，系统消息共用 FIFO 邮箱，高水位下 `sys:get_state/1` 同样排队超时，应改用无邮箱的 `erlang:process_info/2` [[19]](https://www.erlang.org/doc/apps/erts/erlang.html)[[20]](https://www.erlang-in-anger.com/)；其二，`suspend_loop/6`（905–928 行）在 `Hib = true` 时遇非系统消息经 `after 0` 退回 `proc_lib:hibernate/3`，而 `gen:format_status/4`（`gen.erl:768–799`）优先调用 OTP 25 `Mod:format_status/1` 脱敏大状态防撑爆 `logger`；其三，`stop/3` 调 `proc_lib:stop/3`（1586–1619 行），先挂监视器记单调时钟 `T0`，经 `sys:terminate/3` 后扣除已耗毫秒等 `'DOWN'` 并校验退出原因一致。

---

## 第 2 章 · `gen_server` 主循环与 `$gen_call` 超时防污染内核

`gen_server` 的全部运行时行为浓缩在 `gen.erl` 与 `gen_server.erl` 两份模块里：前者承接同步/异步请求与 Alias 防污染，后者实现回调缓存、续算插队与保留栈休眠。

### 2.1 `#server_data{}` 回调缓存、主循环分派与 `{continue, Term}` 续算语义

OTP 29.2 的 `gen_server.erl:258–281, 2355–2371` 将元数据封装进 `#server_data{}`，初始化时一次性构造四个外部回调 `fun` 引用存入记录，热路径直接调用省去导出表查表；休眠唤醒与 `sys` 恢复时调 `update_callback_cache/1` 刷新版本以适配热切 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl)。无调试器（`Debug =:= []`）与开启调试分走两套平行子句（2498–2589 行），让常规路径零分支跳过 `sys:handle_debug/4`。

OTP 21.0 引入的 `{continue, Continue}` 解决了「`init/1` 重初始化阻塞父 Supervisor，改发 `self() ! msg` 又被外部请求插队」的两难 [[12]](https://www.erlang.org/doc/apps/stdlib/gen_server.html)。源码 `gen_server.erl:2290–2299` 呈现了其零邮箱直通机制：

```erlang
%% lib/stdlib/src/gen_server.erl:2290-2299 (OTP 29.2)
loop(ServerData, State, {continue, Continue} = Msg, Debug) ->
    Reply = try_handle_continue(ServerData, State, Continue),
    case Debug of
        [] -> handle_common_reply(ServerData, State, Msg, undefined, Reply);
        _  -> Debug1 = sys:handle_debug(Debug, fun print_event/3, ServerData#server_data.name, Msg),
              handle_common_reply(ServerData, State, Msg, Debug1, undefined, Reply)
    end;
```

`Mod:init/1` 返回 `{ok, State, {continue, warmup}}` 时，`init_it/6` 先发 `proc_lib:init_ack` 放行父进程，随即尾调用命中上述子句跳过 `receive` 直跑 `handle_continue/2`；`handle_call/3` 返回 `{reply, Reply, NState, {continue, post}}` 则先回包解放调用方再同步续算。另两处语义常影响排障：返回 `{stop, Reason, Reply, NState}` 时（2511–2516 行）在 `try terminate(...) after reply(From, Reply) end` 中先清理资源再回包；未导出 `handle_info/2` 时（2438–2453 行）捕获 `error:undef` 仅记录 `no_handle_info` 警告并返回 `{noreply, State}`，不会崩溃。

### 2.2 `$gen_call` 与 EEP 53 Process Alias：为什么 `gen.erl` 选 `{alias, demonitor}` 而非 `reply_demonitor`

`gen_server:call/2` 默认超时在 `gen.erl:49` 定义为 `?default_timeout = 5000` ms。OTP 24 以前，服务端直发 `Pid ! {Mref, Reply}`，调用方超时后若 `catch` 继续存活，迟到回复会滞留邮箱导致泄漏或误匹配 [[11]](https://www.erlang.org/eeps/eep-0053)。OTP 24.0 落地的 EEP 53 引入可撤销别名：停用 Alias 后，发往它的消息由 ERTS 原地丢弃、绝不入队。OTP 29.2 `gen:do_call/4`（`gen.erl:231–281`）核心路径如下 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl)：

```erlang
%% lib/stdlib/src/gen.erl:231-281 (OTP 29.2)
do_call(Process, _Label, _Request, _Timeout) when Process =:= self() -> exit(calling_self);
do_call(Process, Label, Request, infinity) when ... -> %% 本地无超时零 Alias 快路径
    Mref = erlang:monitor(process, Process),
    Process ! {Label, {self(), Mref}, Request},
    receive {Mref, Reply} -> erlang:demonitor(Mref, [flush]), {ok, Reply};
            {'DOWN', Mref, _, _, Reason} -> exit(Reason)
    end;
do_call(Process, Label, Request, Timeout) when is_atom(Process) =:= false ->
    Mref = erlang:monitor(process, Process, [{alias, demonitor}]),
    erlang:send(Process, {Label, {self(), [alias | Mref]}, Request}, [noconnect]),
    receive
        {[alias | Mref], Reply} -> erlang:demonitor(Mref, [flush]), {ok, Reply};
        {'DOWN', Mref, _, _, noconnection} -> exit({nodedown, get_node(Process)});
        {'DOWN', Mref, _, _, Reason} -> exit(Reason)
    after Timeout ->
            erlang:demonitor(Mref, [flush]),
            receive {[alias | Mref], Reply} -> {ok, Reply}
            after 0 -> exit(timeout)
            end
    end.
```

对照底层 `bif.c:723–738`、`erl_proc_sig_queue.c:9644–9647` 与 `erlang.erl:4678–4720`，这里有五项关键设计 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)[[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)[[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erlang.erl)：

1. **自调用拦截与本地 `infinity` 快路径**：231 行拦 `Process =:= self()` 抛 `calling_self`；本地无超时调用绝不超时也不出 `noconnection`，跳过 Alias 注册。
2. **为何选 `{alias, demonitor}` 而非 `{alias, reply_demonitor}`**：`monitor/3` 在 `bif.c:725–735` 提供 `explicit_unalias`、`demonitor` 与 `reply_demonitor`（`ERTS_ML_STATE_ALIAS_ONCE`，首条 Alias 回复即自动停用并撤销监视器）。`gen:do_call/4` 与 `do_send_request/3`（`gen.erl:252, 318`）选用 `{alias, demonitor}` 配 `demonitor(Mref, [flush])`，既兼容不支持 Alias 而直回 `Pid` 的旧节点，又在收到回复后同步调用 `demonitor(Mref, [flush])` 冲刷服务端回包即退出窗口内的 `'DOWN'`（注：`erl_proc_sig_queue.c:9644–9647` 所述的 Dirty Scheduler 放锁等待仅发生在用 `{alias, reply_demonitor}` 监控 Port 而非进程时）。
3. **非规范列表 `[alias | Mref]` 与 `[noconnect]`**：2 字 cons cell 比二元组省 1 字，由 `gen:reply/2`（549–554 行）识别后发往 `Alias`；`[noconnect]` 避免失联节点重复触发重连。
4. **超时后的二次 `after 0` 捞取**：274 行 `demonitor(Mref, [flush])` 立即停用 Alias 拦截未来迟到回复，随后的 `receive ... after 0` 捞出停用前已入队的合法回复，不丢响应也不留垃圾。
5. **`beam_ssa_recv` 游标与无中间进程 `multi_call`**：`beam_ssa_recv`（`beam_ssa_recv.erl:28–76`）插入 `reserve_marker` / `bind_marker` 从监视器创建时的队尾起扫实现 $`O(1)`$ 接收 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl)；`gen.erl:323–331` 特设 `'@wait_response_recv_opt'/3` 为 `wait_response/2` 与 `receive_response/2` 诱导同款优化。OTP 29.2 `gen_server:multi_call/4`（`gen_server.erl:2005–2080`）取消旧版中间进程，改用单 `Alias = alias()` 配 `monitor(process, NN, [{tag, Alias}])`，超时一次 `unalias(Alias)` 即拦截全部迟到回复。

![同步调用借 Alias 停用拦截超时迟到回复](assets/17-gen-server-statem-backpressure/fig-03.svg)

配合 `gen_server:send_request/2,4` 的三组收包函数清理语义不同（`gen.erl:343–474`）：`wait_response/2,3` 超时保留 Monitor 与 Alias 供续等，直接弃用会泄漏监视器；`receive_response/2,3` 超时即全量 `demonitor([flush])` 并清干已入队回复；`check_response/2,3` 在上游 `handle_info/2` 中非阻塞校验，不阻塞主循环。

### 2.3 休眠机制演进：`hibernate_after`、OTP 28 `erlang:hibernate/0` 与定时休眠动作

空闲会话类 `gen_server` 易滞留峰值扩张的进程堆。OTP 提供 `{hibernate_after, T}`（默认 `infinity`）与回调返回 `hibernate` 或 `{hibernate, T, M[, Opts]}` 两条收缩路径（`gen_server.erl:2311–2346`）：

```erlang
%% lib/stdlib/src/gen_server.erl:2311-2346 (OTP 29.2)
loop(ServerData, State, hibernate, Debug, Timer) ->
    receive Msg -> erlang:garbage_collect(),
                   decode_msg(ServerData, State, hibernate, Debug, Timer, Msg)
    after 0     -> erlang:hibernate(), loop_wakeup(ServerData, State, Timer, Debug)
    end;
```

三项改进：其一，返回 `hibernate` 而邮箱非空时先 `garbage_collect/0` 并解码，仅 `after 0` 确认空邮箱才真休眠，防高频唤醒抖动；其二，OTP 28/29 零参 `erlang:hibernate/0` 替代弃栈重启的 `proc_lib:hibernate/3`，保留调用栈完成 Fullsweep 收缩并在 `loop_wakeup/4` 刷新回调缓存；其三，传统裸 `Time` 会走 `after Time` 覆盖 `hibernate_after` 令进程永不自动休眠，OTP 29.2 `handle_action/2`（2596–2644 行）借 `#server_data.tag` 挂 `erlang:start_timer/3,4`（支持 `{abs, true}`），允许 `{timeout, T, M}` 与 `{hibernate, T, M}` 并存，遇外部消息以 `[{async, true}, {info, false}]` 异步取消并忽略过期超时。

![gen_server 四态流转：续算优先与零参休眠](assets/17-gen-server-statem-backpressure/fig-04.svg)

---

## 第 3 章 · `gen_statem` 状态机引擎：双回调模式、`postpone` 与三类定时器

面对多阶段协议握手、租约续期与熔断器状态流转，OTP 19 引入的 `gen_statem` 将状态分派、事件暂存重放与三类独立超时收进统一引擎，取代了早期功能受限的 `gen_fsm` [[3]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_statem.erl)[[13]](https://www.erlang.org/doc/apps/stdlib/gen_statem.html)[[17]](https://www.erlang.org/doc/system/statem.html)。

### 3.1 `state_functions` 与 `handle_event_function` 选型、`state_enter` 与回调模块栈

`gen_statem` 将不变配置存入 `#params{}`，每步跃迁存入 `#state{state_data, postponed, timers, t0q, hibernate}`（`gen_statem.erl:2079–2118`）。注意默认值差异：`gen_statem:call/2`（2530 行）默认超时是 `infinity` 而非 `gen_server` 的 5,000 ms；历史的 `{clean_timeout, T}` 与 `{dirty_timeout, T}` 在 OTP 24 引入 Alias 后均映射到同一条 `gen:call/4`（2582–2591 行），零中间进程且不污染邮箱。

`callback_mode/0` 在两种模式二选一，并可叠加 `state_enter`（3733–3745 行）：

- **`state_functions`**：按 `Module:State(Type, Content, Data)` 派发，要求 `State` 为 `atom()`，适合离散有限协议态。
- **`handle_event_function`**：缓存 `fun Module:handle_event/4`，允许任意复合元组或 Map 状态，尾部单子句即可覆盖全状态指标查询。
- **`state_enter` 入态守卫**：真实切态、`repeat_state` 或初始化首次入态时触发 `Type = enter, Content = PrevState`（3909–3913 行），期间硬禁止切态、`postpone`、`next_event` 与模块栈变更（3780、3979、4026、4283 行报 `bad_state_enter_*`），将入态不变量收敛到唯一入口。
- **动态回调模块栈**：`change_callback_module` / `push_callback_module` / `pop_callback_module`（3995–4068 行）维护 `#params.modules` 栈并重读 `callback_mode/0`，适合握手与转发解耦。

### 3.2 `postpone` 逆序重放、`next_event` 队头插入与 `t0q` 零毫秒队列精确执行序

`gen_statem` 在邮箱外维护当前队列 `Q`、暂存栈 `#state.postponed` 与零毫秒队列 `#state.t0q`：

1. **`postpone` 压栈与切态反序回灌**：返回 `postpone` 时（4311–4317 行）头插压栈 `[Event | Postponed]`；同态绝不重放避免死循环，切至新态时 `loop_state_change/9`（4393–4420 行）用 `lists:reverse(Postponed, Events)` 恢复 FIFO 插到余下事件前（1–2 元素免 `reverse` 特化）。
2. **`next_event` 抢占队头**：`{next_event, Type, Content}`（4253–4276 行）经 `loop_done/5`（4748–4758 行）插至 `Q` 最前端，优先于回灌的 `postponed` 与外部邮箱。
3. **`t0q` 零毫秒队列**：0 ms 超时用 `make_ref()` 伪造引用入 `t0q`（4587–4596 行）而不进时间轮；`loop_done/4`（4770–4783 行）先空 `Q` 再经 `loop_t0q/5` 按 FIFO 消费未取消项，全空才回 `loop/3` 从外部邮箱 `receive`。

![gen_statem 三队列推移：暂存反序回灌](assets/17-gen-server-statem-backpressure/fig-05.svg)

注意 `postponed` 的「隐形积压」：它驻留进程堆变量而非邮箱，`message_queue_len` 显示为 0。长期卡在 `connecting` 态并无节制暂存会令堆持续膨胀至 OOM，凡启用 `postpone` 均应配 `state_timeout` 或计数拒绝护栏。

### 3.3 三类超时生命周期与 `timers` Map 墓碑去重

`gen_statem` 三类正交超时统一托管于 `#state.timers`（2021–2028、2093–2100 行）：

- **事件超时（`timeout` / 裸 `Time`）**：任意新事件到来即自动取消，用于单步空闲检测。
- **状态超时（`state_timeout`）**：同态收任意事件不取消，仅 `NextState =/= State` 切态自动取消（4433 行），用于握手或熔断半开窗。
- **具名通用超时（`{timeout, Name}`）**：按 `Name` 独立并发，不受新事件与切态影响，仅到期、覆写或 `cancel` 结束。

三类均支持 `{TimeoutType, update, NewMsg}` 原地改消息（未运行则合成 0 ms 超时，4718–4744 行），同次转移由 `Seen` Map 保证末条生效。去重关键在 `cancel_timer/3` 与 `loop_msg/4`（3609–3624、5380–5393 行）：

```erlang
%% lib/stdlib/src/gen_statem.erl:5380-5393, 3609-3624 (OTP 29.2)
-define(cancel_timer(TimeoutType, TimerRef, Timers),
    maps:remove(TimeoutType,
        case erlang:cancel_timer(TimerRef) of
            false -> maps:put(TimerRef, [], Timers);  %% 已触发在途：写墓碑
            _     -> Timers
        end)).

%% loop_msg/4 收到 {timeout, TimerRef, TimeoutType}:
case S#state.timers of
    #{TimeoutType := {TimerRef, TimeoutMsg}} -> ...;  %% 活动定时器到期
    #{TimerRef := _} ->                               %% 命中墓碑：O(1) 摘除丢弃
        loop(P, Debug, S#state{timers = maps:remove(TimerRef, Timers)});
    #{} ->                                            %% 非引擎管理消息，转 info
        loop_msg_event(P, Debug, S, {info, Msg})
end.
```

当 `erlang:cancel_timer(TimerRef)` 返回 `false`（说明超时消息已在取消前入队）时，引擎不去做会扫描整个邮箱的 `receive ... after 0` 同步冲刷（防止在大邮箱上退化为 $`O(N)`$ 扫描），而是记入一条 `TimerRef => []` 墓碑；待该陈旧消息自然滑到队头时，在 $`O(1)`$ Map 查找中命中墓碑直接摘除丢弃。

![三类超时与双回调模式对照：取消时机与命名隔离](assets/17-gen-server-statem-backpressure/fig-06.svg)

---

## 第 4 章 · 单进程串行瓶颈、同步级联超时与邮箱背压工程

BEAM 可将数十万进程铺满多核，但单个行为体在同一时刻只能在单调度器上串行消费一条消息，且邮箱默认无界 [[16]](https://www.erlang.org/doc/system/gen_server_concepts.html)[[20]](https://www.erlang-in-anger.com/)。这两条约束构成了高核数节点的主要稳定性隐患。

### 4.1 单进程 M/M/1 排队模型与 5,000 ms 超时下的僵尸计算

设单次回调平均耗时 $`T_s`$，串行上限 $`\mu = 1 / T_s`$；泊松扇入速率 $`\lambda`$、利用率 $`\rho = \lambda / \mu < 1`$ 时，M/M/1 平均排队 $`L_q`$、平均响应 $`W`$ 与 P99 $`W_{99}`$ 为：

$$
L_q = \frac{\rho^2}{1 - \rho}, \qquad W = \frac{1}{\mu(1 - \rho)}, \qquad W_{99} = \frac{\ln 100}{\mu(1 - \rho)} \approx 4.605 \cdot W
$$

以 $`T_s = 0.20\text{ ms}`$（$`\mu = 5,000\text{ req/s}`$）为例（复算脚本生成）：

| 利用率 $`\rho`$ | 入站 $`\lambda`$ | 平均排队 $`L_q`$ | 平均响应 $`W`$ | P99 $`W_{99}`$ |
|---|---|---|---|---|
| 0.50 | 2,500 req/s | 0.50 条 | 0.40 ms | 1.84 ms |
| 0.70 | 3,500 req/s | 1.63 条 | 0.67 ms | 3.07 ms |
| 0.80 | 4,000 req/s | 3.20 条 | 1.00 ms | 4.61 ms |
| 0.90 | 4,500 req/s | 8.10 条 | 2.00 ms | 9.21 ms |
| 0.95 | 4,750 req/s | 18.05 条 | 4.00 ms | 18.42 ms |
| 0.98 | 4,900 req/s | 48.02 条 | 10.00 ms | 46.05 ms |
| 0.99 | 4,950 req/s | 98.01 条 | 20.00 ms | 92.10 ms |

$`\rho \le 0.70`$ 时 P99 仅 3.07 ms，越过 0.90 陡升，0.99 时达 92.10 ms（460 倍服务时间）。超载（$`\rho > 1`$）时邮箱以 $`\Delta r = \lambda - \mu`$ 线性膨胀，撞穿 5,000 ms 延迟墙的深度为 $`L_{\text{tmo}} = \mu \cdot T_{\text{tmo}}`$（$`\mu = 5,000`$ 时 25,000 条，$`\mu = 1,000`$ 时 5,000 条，$`\mu = 200`$ 时 1,000 条）。按 512 B/条与 4 GiB 预算测算 $`\mu = 5,000\text{ req/s}`$ 失控时间：

| 超载倍数（$`\lambda`$） | 净增速 $`\Delta r`$ | 触达 5,000 ms 墙（25,000 条） | 触达 4 GiB 内存 |
|---|---|---|---|
| 1.10x（5,500 req/s） | +500 msg/s | 50.00 s | 279.6 min |
| 1.20x（6,000 req/s） | +1,000 msg/s | 25.00 s | 139.8 min |
| 1.50x（7,500 req/s） | +2,500 msg/s | 10.00 s | 55.9 min |
| 2.00x（10,000 req/s） | +5,000 msg/s | 5.00 s | 28.0 min |

越过 $`L_{\text{tmo}}`$ 即坠入「僵尸计算（Goodput Collapse）」：请求排满 5,000 ms 后调用方超时停用 Alias，但无法撤回服务端邮箱中的请求，服务端满核算完再丢向失效 Alias——CPU 满载而有效吞吐归零。若进程还存在未命中 `beam_ssa_recv` 的选择性接收，扫描耗时 $`t_{\text{scan}}(N) = c \cdot N`$ 会在 $`N_{\text{crit}} = 1 / (c \cdot \lambda_{\text{spawn}})`$ 处正反馈失控；代入 Discord 2026 标定的 $`c = 1.0\text{ ms}/100{,}000\text{ msg}`$ 与 100 spawn/s，解得 $`N_{\text{crit}} = 1{,}000{,}000`$ 条，跨过即光扫邮箱就吃满吞吐预算 [[22]](https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage)。

### 4.2 重试放大与多跳级联雪崩：从 1 跳 3.00x 到 3 跳 27x

超时后无退避重试会把瞬时过载引爆为持久风暴。最多重试 $`k`$ 次、超时率 $`p`$ 时，单跳放大 $`A(k, p) = \sum_{i=0}^{k} p^i`$：$`p \to 1`$ 时重试 1/2/3/5 次放大 2.00x/3.00x/4.00x/6.00x；$`p = 0.80`$ 时重试 2/3 次也达 2.44x/2.95x。$`h`$ 跳每层重试 $`r`$ 次最坏放大 $`A_{\text{chain}} = (1 + r)^h`$：

| 调用链深度 $`h`$ | $`r = 1`$ | $`r = 2`$ | $`r = 3`$ |
|---|---|---|---|
| 1 跳 | 2x | 3x | 4x |
| 2 跳 | 4x | 9x | 16x |
| 3 跳 | 8x | 27x | 64x |
| 4 跳 | 16x | 81x | 256x |

3 跳每层重试 2 次即令底层扇入放大 27 倍；外层超时短于内层还会造成同笔业务多层并行复制。另按 `erlang/otp#7510`，服务端因自身超时 `{stop, normal, State}` 退出时，调用方收到退出原因 `normal` 而非 `timeout`，误判分类重试同样会放大流量。

### 4.3 `cast` 无背压、`call`、`send_request` 窗口化与 `credit_flow` 定量对比

将慢 `call` 改为 `gen_server:cast/2`（`gen_server.erl:1809–1826`）会彻底切断背压。600 并发调用者、512 B/条、$`\mu = 4,000\text{ req/s}`$ 下四类机制上界如下：

| 机制 | 最大在途上界 | 最坏排队上界 | 内存硬上界 | 特征与适用边界 |
|---|---|---|---|---|
| 裸 `gen_server:cast/2` | $`\infty`$ | $`\infty`$ | 直至 OOM | 零反馈；仅限低频可丢通知 |
| 同步 `gen_server:call/3` | 600 条（$`C`$） | 150.0 ms | 300.0 KiB | 1:1 并发封顶；调用方同步阻塞 |
| `send_request` 窗口 $`W = 4`$ | 2,400 条（$`C \cdot W`$） | 600.0 ms | 1.17 MiB | 异步流水线封顶；控 `reqids_size/1` |
| `send_request` 窗口 $`W = 16`$ | 9,600 条（$`C \cdot W`$） | 2,400.0 ms | 4.69 MiB | 高吞吐；需 $`C \cdot W / \mu < T_{\text{tmo}}`$ |
| `credit_flow {400, 200}`（10 通道） | 4,000 条 | 1,000.0 ms | 1.95 MiB | 多跳异步反压至入口 TCP 停读 |

同步 `call` 借 Little 定律将总在途锁死在并发进程数 $`C`$ 内，但无限起新进程去 `call` 单点服务会使背压失效。异步多跳流水线可参考 RabbitMQ `credit_flow.erl` [[29]](https://github.com/rabbitmq/rabbitmq-server/blob/main/deps/rabbit_common/src/credit_flow.erl)：上下游共享 `{InitialCredit, MoreCreditAfter}`（如 `{400, 200}`），发送方递减信用、下游每消费 200 条回发 `{bump_credit, ...}`；下游变慢时反压直推至入口 `rabbit_reader` 检查 `credit_flow:blocked/0` 暂停读 socket。需保证 `InitialCredit >= MoreCreditAfter`，误配 `{200, 400}` 会导致链路死锁。

![单点扇入雪崩对比十六分片池与信用流控背压拓扑](assets/17-gen-server-statem-backpressure/fig-07.svg)

### 4.4 拆分单点与过载熔断：分片池、`PartitionSupervisor`、`gen_batch_server` 与入口队列自保护

扇入逼近单进程 $`\mu`$ 时按四层化解：

1. **读路径旁路 ETS / `atomics`**：配置与计数写 `read_concurrency` ETS（ERL-14）或 `counters`/`atomics`（ERL-15），单进程写、读路径零消息并发。
2. **水平分片与 `PartitionSupervisor`**：按 `schedulers_online` 拆为 $`K`$ 片，经 `erlang:phash2(Key, K)` 路由将上限扩至 $`K \cdot \mu`$。
3. **动态批量消费（`gen_batch_server`）**：需单流顺序落盘（如 WAL）时，RabbitMQ `gen_batch_server` 在邮箱积压时动态整批抽干摊薄回调与 `fsync` 开销 [[30]](https://github.com/rabbitmq/gen-batch-server)。
4. **入口水位熔断与截止期透传**：发送前查 `process_info(Pid, message_queue_len)`，超 $`L_{\text{max}}`$（如 200 条）直接返 `{error, overloaded}`；并透传单调时钟 `Deadline`，服务端入口遇过期请求微秒级快丢 `{noreply, State}` 切断僵尸计算。

![OTP 通信与过载保护选型树：先判有序性再定背压](assets/17-gen-server-statem-backpressure/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：邮箱扫描雪崩、单点同步超时与状态机解析缺陷

以下三起公开事故均取自一手工程复盘与 Erlang/OTP 官方 Issue，覆盖单进程邮箱与选择性接收雪崩、标准库隐蔽单进程同步调用 5 s 超时以及 OTP 29.2 基线源码中 `gen_statem` 四元组超时解析缺陷；末节给出明确声明的示意算例对比三种方案。

### 5.1 【公开事故】Discord 语音集群单进程 Supervisor 邮箱积压与 `etcd` 60 秒续租级联雪崩（2026）

- **现象与一手证据**：2026 年 3 月 25 日 12:13–15:30 PDT，Discord 语音与视频降级超三小时，通话卡在「Awaiting Endpoint」。4 月 29 日，工程师 Bo Ingram 与 Stephen Birarda 发布官方复盘《You've Got (Too Much) Mail: Behind the Scenes of the 3/25/26 Voice Outage》 [[22]](https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage)。
- **机制根因**：K8s 缩容瞬停 `us-east1-b` 50% Pod 致全局 17% 活跃会话断开，15 台 `voice syncers` 向 25,000+ SFU 密集重连。建连须穿过两个单进程 `GenServer` Supervisor（`Holster.Pool DynamicSupervisor` 与全局 `gun` Supervisor），每次 spawn 均选择性接收扫邮箱等 ACK。压测证实：邮箱积 100k 消息给每次 spawn 增约 1 ms，达 1M 且维持 100/s 时彻底失控（命中 $`N_{\text{crit}} = 1{,}000{,}000`$）。`etcd` 心跳共用该瓶颈致 60 s TTL 超时掉环，存活实例承接多倍流量（实例 `2-8` 一度吃下 3/15 全局流量）；`recon` 立即锁定 `Holster.Pool DynamicSupervisor`，而 13:05 全重启 4 分钟后即因冷启动惊群再度打满。
- **修复与演进**：现场靠上游限流并扩容 15 台恢复；事后用 `PartitionSupervisor` 分片替代单点 `Holster.Pool`，将 `gun` 连接下沉至池内撤销全局 Supervisor，并加装 K8s 优雅排空 Webhook。

### 5.2 【公开事故】Erlang/OTP `httpc:set_options/2` 并发同步调用 `application_controller` 触发 5 秒超时（`erlang/otp#10282` / `#10307`，2025）

- **现象与一手证据**：2025 年 10 月 14 日 `erlang/otp#10282` 报告，OTP 28.0.2 启动期并发为数千 `httpc` profile 调 `httpc:set_options/2` 时大面积触发 `gen_server:call` 默认 5,000 ms 超时 [[23]](https://github.com/erlang/otp/issues/10282)。
- **机制根因**：此前 PR `#9133` 在 `httpc:set_options/2` 中加入了 `application:which_applications/0`。核对 OTP 29.2 `application_controller.erl:294–297, 903–915` 可见，该函数向全节点唯一的单进程 `application_controller` 发起无参 5,000 ms 同步 `call` 并遍历 `S#state.running` 查 ETS [[10]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_controller.erl)，数千并发瞬间击穿超时线。
- **修复与启示**：2025 年 12 月 2 日合入 PR `#10307`（OTP 28.3 / `inets-9.5`）移除该检查改用局部 `try ... catch` [[24]](https://github.com/erlang/otp/pull/10307)。这与 RabbitMQ `#4872`（36+ 核高连接抖动打爆单进程 `rabbit_event` 邮箱致 OOM）一致：高频路径里任何全局单进程调用都会被多核放大成故障源 [[28]](https://github.com/rabbitmq/rabbitmq-server/discussions/4872)。

### 5.3 【公开事故】Erlang/OTP 29.2 `gen_statem` 四元组超时解析缺陷致绕过 `terminate/3` 与多选项误杀（`erlang/otp#12424` / `#12425`，2026）

- **现象与一手证据**：2026 年 12 月 15 日，`erlang/otp#12424` 与 `#12425` 披露基线 OTP 29.2 `gen_statem.erl` 两处超时解析缺陷，次日合入的 PR `#12428` 已修复（目标 OTP 29.3） [[25]](https://github.com/erlang/otp/issues/12424)[[26]](https://github.com/erlang/otp/issues/12425)[[27]](https://github.com/erlang/otp/pull/12428)。
- **源码级根因**（OTP 29.2 本地源码实证）：

```erlang
%% lib/stdlib/src/gen_statem.erl:4111-4135 & 4811-4819 (OTP 29.2)
TimeoutOptsList ->
    case parse_timeout_opts_abs(TimeoutOptsList) of
        true when ?absolute_timeout(Time) -> ...;
        false when ?relative_timeout(Time) -> ...;
        error -> terminate(error, {bad_action_from_state_function, Timeout}, ...)
    end

parse_timeout_opts_abs(Opts, Abs) ->
    case Opts of
        [] -> Abs;
        [{abs, Abs_1} | Opts] when is_boolean(Abs_1) -> parse_timeout_opts_abs(Opts, Abs_1);
        _ -> error
    end.
```

  - `#12424`：空选项配负相对时间的四元组（如 `{state_timeout, -1, msg, []}`）落入 4111 行，`parse_timeout_opts_abs([])` 返回 `false`，内层 `case` 失配且无 `_ ->` 兜底，抛裸 `{case_clause, false}` 并跳过 `Mod:terminate/3`。
  - `#12425`：4815 行尾部模式复用已绑定形参 `Opts`，要求列表等于自身尾部，令进入通用分支的任意多选项列表全数失配返回 `error`，误杀状态机。
- **工程规避**：升级 OTP 29.3 前对四元组相对时间做 `max(0, Time)` 钳位，仅传单元素选项列表或改用三元组。

### 5.4 【示意】16 核网关订单校验器：`cast` 积压、5 秒 `call` 重试雪崩与 16 分片窗口化对照算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，全部数值由复算脚本生成）。

- **场景**：16 核网关订单校验服务，$`T_s = 0.25\text{ ms}`$（单进程上限 $`\mu = 4,000\text{ req/s}`$），512 B/条，600 并发连接进程。常态 2,800 req/s（$`\rho = 0.70`$）下平均排队 1.63 条、平均响应 0.83 ms、P99 3.84 ms。
- **突发（$`\lambda_{\text{burst}} = 5,600\text{ req/s}`$，1.40x 上限，净增 +1,600 msg/s）**：
  - **方案 A（单进程 + 裸 `cast`）**：邮箱以 1,600 条/秒（800.0 KiB/s）增长，60 秒积 96,000 条（46.88 MiB），30 分钟积 2,880,000 条（1.37 GiB），滑向长 GC 与 OOM。
  - **方案 B（单进程 + 5,000 ms `call` + 重试 2 次）**：12.50 秒撞穿 $`L_{\text{tmo}} = 20,000`$ 条延迟墙；2 次重试将入站推至 3.00x（16,800 req/s，净增 +12,800 msg/s），Alias 护住了调用方邮箱，服务端有效吞吐却跌至 0 req/s，100% 陷入僵尸计算。
  - **方案 C（16 分片 + `send_request` 窗口 $`W = 4`$ + `message_queue_len > 200` 熔断）**：总上限扩至 64,000 req/s，每片仅 350 req/s（$`\rho = 0.0875`$），平均响应 0.27 ms、P99 1.26 ms；热点下 200 条（50.0 ms）入口熔断保住 99% 以上有效吞吐，全节点在途硬封顶 2,400 条（1.17 MiB）。

![校验器三方案邮箱水位演化：无背压增长对比熔断封顶](assets/17-gen-server-statem-backpressure/fig-09.svg)

---

## 第 6 章 · Runbook：OTP 行为体健康检查、邮箱背压与超时治理清单

- [ ] **每 10 秒巡检全节点邮箱长度 Top-N**：执行 `recon:proc_count(message_queue_len, 10)` 或迭代 `erlang:processes_iterator/0` [[21]](https://github.com/ferd/recon)。稳态单进程低于 100 条；持续超 500 条预警，突破 5,000 条立即查单点扇入并启动限流。
- [ ] **用时间窗净增速区分脉冲与失控积压**：执行 `recon:proc_window(message_queue_len, 10, 3000)` 观测 3 秒增量；连续两窗保持正净增（$`\Delta r > 0`$）即表明已超串行上限 $`\mu`$，立即切流或扩容分片。
- [ ] **高水位期绕开 `sys:get_state/1` 改用无邮箱探针**：目标 `message_queue_len > 1000` 时避免调走 FIFO 邮箱的 `sys:get_state/1`，改用 `erlang:process_info(Pid, [current_stacktrace, status, reductions, memory])` 与 `proc_lib:translate_initial_call(Pid)` 排障。
- [ ] **统一审计同步调用超时与跨层预算**：排查代码中的 `gen_server:call/2`（默认 5,000 ms）与 `gen_statem:call/2`（默认 `infinity`），显式配置业务截止期，并保持外层超时 ≥ 内层超时 × (1 + 重试次数) + 抖动余量。
- [ ] **清退热路径上的无背压裸 `cast`**：盘点全仓 `gen_server:cast` / `gen_statem:cast`；峰值 $`\lambda > 0.5 \cdot \mu`$ 的链路改用带窗口上限的 `send_request/4`（控 `reqids_size/1`）或信用流控。
- [ ] **联动监控单进程 `reductions` 增速与整节点利用率**：对照 `recon:proc_window(reductions, 10, 2000)` 与 `scheduler:utilization(5)`；整节点加权利用率低于 25% 而单进程 2 秒耗超 8,000,000 归约时，按 `schedulers_online` 拆为分片池或 `PartitionSupervisor`。
- [ ] **收紧超时重试并落地队列熔断与截止期快丢**：将同步超时无退避重试压至 0–1 次并配指数退避与全抖动，热服务端入口增设 `message_queue_len > L_max` 快速拒绝及单调时钟 `Deadline` 过期丢弃。
- [ ] **审计万级空闲会话的休眠配置**：对超 10,000 并发的长寿空闲进程配 `{hibernate_after, 5000}`–`30000`；如需并存定时等待，使用 OTP 28/29 的 `{hibernate, T, M}` 动作避免裸 `Timeout` 覆盖空闲休眠分支。
- [ ] **核查 `gen_statem` 暂存长度与 29.2 四元组边界**：凡使用 `postpone` 均配 `state_timeout` 或计数拒绝护栏防私有堆隐蔽膨胀；OTP 29.2 节点对四元组相对超时做 `max(0, Time)` 钳位且仅传单元素选项列表，规避 `#12424`/`#12425`。
- [ ] **核对异步 `send_request` 的超时清理函数**：审计 `wait_response/2,3` 调用点；超时后不再续等的一律改用 `receive_response/2,3`，确保即时 `demonitor([flush])` 并停用 Alias。
- [ ] **为持有大状态或凭据的行为体实现 `format_status/1`**：裁剪大二进制与缓存并脱敏敏感键，同步在 `logger` handler 配 `depth` 与 `chars_limit` 防批量崩溃拖垮日志进程内存。
- [ ] **挂载 `proc_lib:set_label/1` 与编译期 `+recv_opt_info` 校验**：OTP 27+ 为动态分片与会话进程写入结构化标签免造 Atom，热模块编译开启 `+recv_opt_info` 确认选择性接收命中 `beam_ssa_recv` 游标优化。

---

## 延伸阅读

- 本书相邻篇：[ERL-04 PCB、栈堆与 hibernate/0](./04-process-pcb-heap-stack-mailbox.md)、[ERL-05 信号双队列、选择性接收与优先消息](./05-signals-mailbox-priority-receive.md)、[ERL-11 分层时间轮与 BIF Trapping](./11-timers-bif-trapping-sys-io.md)、[ERL-14 ETS 并发存储引擎](./14-ets-concurrency-tables-decentralized.md)、[ERL-16 Link、Monitor 与 Exit 信号协议](./16-links-monitors-exit-signals.md)、[ERL-18 监督树重启策略与强度熔断](./18-supervision-trees-let-it-crash.md)、[ERL-19 热代码升级与 Purge](./19-code-loading-hot-upgrade-purge.md)、[ERL-22 生产追踪与 recon 诊断](./22-tracing-recon-crash-dumps-observer.md)。
- 跨语言与 SRE 兄弟书：[SRE-Control](https://zyaochen.github.io/sre-control/)（过载保护、自适应限流与反馈控制环）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言线上运行时治理）、[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Channel 阻塞背压与 `context.Context` 截止期传播）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（有界 `mpsc` 通道与 Future 取消传播）。

---

## 参考文献

[1] Erlang/OTP Team. `lib/stdlib/src/gen.erl` — `do_call/4` (`{alias, demonitor}`), `send_request` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen.erl)

[2] Erlang/OTP Team. `lib/stdlib/src/gen_server.erl` — `#server_data{}`, `hibernate/0`, `multi_call/4` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_server.erl)

[3] Erlang/OTP Team. `lib/stdlib/src/gen_statem.erl` — `postpone`, `t0q`, Timers & Tombstones (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_statem.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/gen_statem.erl)

[4] Erlang/OTP Team. `lib/stdlib/src/proc_lib.erl` — `sync_start/2`, `init_fail/3`, `set_label/1`, `stop/3` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/proc_lib.erl)

[5] Erlang/OTP Team. `lib/stdlib/src/sys.erl` — `send_system_msg/3`, `suspend_loop/6` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/sys.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/sys.erl)

[6] Erlang/OTP Team. `erts/emulator/beam/bif.c` — `monitor/3` Alias Option Parsing (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_proc_sig_queue.c` — Dirty Signal Handling for `reply_demonitor` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_proc_sig_queue.c)

[8] Erlang/OTP Team. `erts/preloaded/src/erlang.erl` — `monitor/3` Alias Modes (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erlang.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erlang.erl)

[9] Erlang/OTP Team. `lib/compiler/src/beam_ssa_recv.erl` — Selective Receive Marker Optimization (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl)

[10] Erlang/OTP Team. `lib/kernel/src/application_controller.erl` — `which_applications/0` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_controller.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/application_controller.erl)

[11] Rickard Green. EEP 53: Process Aliases (OTP 24.0, 2019–2021) [https://www.erlang.org/eeps/eep-0053](https://www.erlang.org/eeps/eep-0053)

[12] Erlang/OTP Team. `gen_server` Reference (OTP 29.2 / STDLIB 8.1.3) [https://www.erlang.org/doc/apps/stdlib/gen_server.html](https://www.erlang.org/doc/apps/stdlib/gen_server.html)

[13] Erlang/OTP Team. `gen_statem` Reference (OTP 29.2 / STDLIB 8.1.3) [https://www.erlang.org/doc/apps/stdlib/gen_statem.html](https://www.erlang.org/doc/apps/stdlib/gen_statem.html)

[14] Erlang/OTP Team. `proc_lib` Reference (OTP 29.2 / STDLIB 8.1.3) [https://www.erlang.org/doc/apps/stdlib/proc_lib.html](https://www.erlang.org/doc/apps/stdlib/proc_lib.html)

[15] Erlang/OTP Team. `sys` Reference (OTP 29.2 / STDLIB 8.1.3) [https://www.erlang.org/doc/apps/stdlib/sys.html](https://www.erlang.org/doc/apps/stdlib/sys.html)

[16] Erlang/OTP Team. OTP Design Principles — `gen_server` (OTP 29.2) [https://www.erlang.org/doc/system/gen_server_concepts.html](https://www.erlang.org/doc/system/gen_server_concepts.html)

[17] Erlang/OTP Team. OTP Design Principles — `gen_statem` (OTP 29.2) [https://www.erlang.org/doc/system/statem.html](https://www.erlang.org/doc/system/statem.html)

[18] Erlang/OTP Team. OTP Design Principles — `sys` and `proc_lib` (OTP 29.2) [https://www.erlang.org/doc/system/spec_proc.html](https://www.erlang.org/doc/system/spec_proc.html)

[19] Erlang/OTP Team. `erlang` BIF Reference (OTP 29.2 / ERTS 17.1.3) [https://www.erlang.org/doc/apps/erts/erlang.html](https://www.erlang.org/doc/apps/erts/erlang.html)

[20] Fred Hebert. Stuff Goes Bad: Erlang in Anger (2014–2024) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[21] Fred Hebert. `recon` — Production-Safe Erlang Diagnostics (2013–2026) [https://github.com/ferd/recon](https://github.com/ferd/recon)

[22] Bo Ingram & Stephen Birarda (Discord Engineering). Behind the Scenes of the 3/25/26 Voice Outage (2026) [https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage](https://discord.com/blog/behind-the-scenes-of-the-3-25-26-voice-outage)

[23] Erlang/OTP Issue #10282. `httpc:set_options` bottlenecked by `application:which_applications()` (2025) [https://github.com/erlang/otp/issues/10282](https://github.com/erlang/otp/issues/10282)

[24] Erlang/OTP PR #10307. `fix: rm which_applications in httpc:set_options/2` (OTP 28.3, 2025) [https://github.com/erlang/otp/pull/10307](https://github.com/erlang/otp/pull/10307)

[25] Erlang/OTP Issue #12424. `gen_statem`: four-tuple timeout crashes with `case_clause` bypassing `terminate/3` (2026) [https://github.com/erlang/otp/issues/12424](https://github.com/erlang/otp/issues/12424)

[26] Erlang/OTP Issue #12425. `gen_statem`: `parse_timeout_opts_abs/2` reuses bound `Opts` (2026) [https://github.com/erlang/otp/issues/12425](https://github.com/erlang/otp/issues/12425)

[27] Erlang/OTP PR #12428. `stdlib`: Fix bound tail variable in `gen_statem:parse_timeout_opts_abs/2` & four-tuple timeout `case_clause` (2026) [https://github.com/erlang/otp/pull/12428](https://github.com/erlang/otp/pull/12428)

[28] RabbitMQ Discussion #4872. `rabbit_event` bottleneck and OOM under high connection churn (2022) [https://github.com/rabbitmq/rabbitmq-server/discussions/4872](https://github.com/rabbitmq/rabbitmq-server/discussions/4872)

[29] RabbitMQ Team. `credit_flow.erl` — Credit-Based Flow Control (2007–2026) [https://github.com/rabbitmq/rabbitmq-server/blob/main/deps/rabbit_common/src/credit_flow.erl](https://github.com/rabbitmq/rabbitmq-server/blob/main/deps/rabbit_common/src/credit_flow.erl)

[30] RabbitMQ Team. `gen_batch_server` — Batching Generic Server Behaviour (2019–2026) [https://github.com/rabbitmq/gen-batch-server](https://github.com/rabbitmq/gen-batch-server)

---

上一篇：[ERL-16｜OTP 容错与热代码演化｜Link、Monitor、Exit 信号传播与 trap_exit 语义不变量](./16-links-monitors-exit-signals.md) · [目录](./README.md) · 下一篇：[ERL-18｜OTP 容错与热代码演化｜监督树重启策略、强度熔断与 OTP Application 生命周期](./18-supervision-trees-let-it-crash.md)
