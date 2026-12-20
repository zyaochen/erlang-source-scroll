# ERL-19｜OTP 容错与热代码演化｜双版本代码表、热代码升级、Purge 杀进程与模块字面量清理

> **一句话**：BEAM 以模块级的 `curr`/`old` 双代槽位配合全局 3 代无锁 `code_ix` 索引，实现零全局停顿的原子热切版；同时以高优先级系统进程 `erts_code_purger` 与 `erts_literal_area_collector` 分层治理滞留进程与只读常量池，在保活长连接与守住内存安全之间划出精确边界。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 的双版本代码表、BeamAsm 外部跳转切版、并发 Purge 强杀、模块字面量异步拷贝、`sys`/`relup` 升级编排与 OTP 29 当前目录代码路径后移（`OTP-19842`）拆到源码行级，帮助排查「连载三次强杀海量连接」「Purge 释放大字面量区触发 `max_heap_size` 误杀与内存尖刺」「`erts_code_purger` 或 `code_server` 锁死」「串行 `sys:suspend` 击穿 5 秒超时」四类线上顽疾，并量化热升级与云原生蓝绿滚动发布的选型边界。
>
> 使用方式：可顺读建立从双代代码表到并发清理与生产发布的完整模型，也可直接对照末节 Runbook 审查热补丁与升级演练方案。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（双代模块槽与三代代码索引正交协作）**：OTP 29.2 的 `struct erl_module` 维护 `curr`、`old` 与 `on_load` 三槽 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/module.h)，而全局 6 类代码访问表维护 `ERTS_NUM_CODE_IX = 3` 套轮转副本 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.h)。`finish_loading/1` 写 Staging 索引并等全核跨过代码屏障后单原子翻页 `the_active_code_index`，消除全局 STW 停顿 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md)。
- **结论 2（全限定调用切版、局部调用滞留、三次重载必经硬清理）**：BeamAsm 将局部调用编为直接相对跳转，唯有 `M:F/A` 查 `Export.dispatch.addresses[active_code_ix]` 切入新版 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/export.h)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_call.cpp)。双槽均满时 `finish_loading/1` 报 `{not_purged, [Mod]}` [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)；`code:load_file/1` 暴露错误，而 `c:l/1` 与 `code:load_binary/3` 隐式触发硬 `purge` 强杀滞留进程 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code.erl)[[16]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code_server.erl)[[18]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/c.erl)。
- **结论 3（并发 Purge 仅查直接引用，旧 Fun 挂起而非盲杀）**：`erts_code_purger` 以 `PRIORITY_HIGH` 按默认 `2 * 调度器数`（`+zosrl`）的在途窗口并发扫栈 [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)[[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_code_purger.erl)；旧匿名函数经 `beam_unloaded_fun` 暂挂至 `pending_purge_lambda/3`，硬清理以 `MAX_CPC_NO_OUTSTANDING_KILLS = 10` 限量发送 `kill` [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_fun.c)。
- **结论 4（字面量清理藏有整区膨胀与 `max_heap_size` 误杀）**：旧码释放后，`literal_area` 由 `erts_literal_area_collector` 按 512 词/归约初筛与 `MAX_GC_OUTSTND = 2` 节流拷贝 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_literal_area_collector.erl)。拷贝前按整区调用 `erts_next_heap_size(lit_size, 0)` 预检 `max_heap_size` [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)——4 MiB 区抬升至 833,026 词（6.36 MiB），仅引 4 KiB 的限额连接也会被 `am_killed`。
- **结论 5（OTP 29 路径后移 `.` 与不可变发布边界）**：`OTP-19842`（`bf8ddaee5f`）将 `.` 移至默认路径末尾防止本地 `.beam` 遮蔽标准库 [[21]](https://github.com/erlang/otp/commit/bf8ddaee5f)。受限于串行 `sys:suspend` [[28]](https://github.com/erlang/otp/issues/11001)、无原地回滚及 `-pa` 补丁遮蔽 [[29]](https://github.com/emqx/emqx/pull/17593)，主流集群默认滚动或蓝绿部署 [[30]](https://www.rabbitmq.com/docs/upgrade)，受控热重载仅留给海量长连接保活与纯逻辑止血。

按四维视角展开：结构解剖 `Module` 双槽、`ErtsDispatchable` 与 `BeamCodeHeader`；时序串联加载、翻页、Purge、字面量搬家与 `sys` 挂起；成本量化 10 万/50 万进程扫描、三次重载强杀、字面量膨胀与挂起积压；演进梳理 BEAM 热代码四代更迭。

![BEAM 热代码演化四代：从全局停顿加载到无锁原子切版](assets/19-code-loading-hot-upgrade-purge/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 不停机加载为何不撕裂在途外部调用？ | `Module` 双槽、`ERTS_NUM_CODE_IX = 3`、Export 分发与 `.` 后移 | `code:get_path/0`、`erlang:check_old_code/1` |
| 第 2 章 | 为何连载三次强杀连接？旧 Fun 为何不被盲杀？ | `erts_code_purger`、`check_process_code`、`pending_purge_lambda/3` | `code:soft_purge/1`、`erlang:check_process_code/2` |
| 第 3 章 | Purge 后为何延迟 OOM 或误杀限额进程？ | `erts_literal_area_collector`、`MAX_GC_OUTSTND = 2`、`erts_next_heap_size` | `erlang:system_info(outstanding_system_requests_limit)` |
| 第 4 章 | `sys:suspend` 积压多深？热升与蓝绿怎么选？ | `sys:suspend`/`change_code`/`resume`、`relup`、滚动与蓝绿 | `sys:get_status/1`、`release_handler:which_releases/0` |
| 第 5 章 | Purge 卡死、字面量扫堆崩溃与加载竞态怎么发生？ | OTP `#8119`/`#8300`、`#4184`、`#8510` 与 50 万进程四重算例 | `erlang:process_info(whereis(erts_code_purger))` |
| 第 6 章 | 线上热修、Purge 治理与升级演练怎么把关？ | 12 项量化门禁、路径审计与灰度回滚核查清单 | `code` / `sys` / `recon` / `erlang:processes_iterator/0` |

---

## 第 1 章 · 双版本模块槽位与三代无锁 `code_ix`：原子切版如何做到零全局停顿

### 1.1 `Module` 双代槽位与 `ERTS_NUM_CODE_IX = 3` 的正交解耦

BEAM 热代码架构建立在两项正交设计之上：模块级的 `curr`/`old` 双代实例，与虚拟机全局的 3 代无锁代码索引（`ERTS_NUM_CODE_IX = 3`）。前者限定同一模块最多同时驻留两份已生效代码，后者让多核调度器在不加读锁、不发全节点停顿的前提下原子观察到一次代码提交。

在 OTP 29.2 的 `erts/emulator/beam/module.h:29–53` 中，每个模块由 `struct erl_module` 承载 `curr`、`old` 与 `on_load` 三个 `erl_module_instance` 槽位 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/module.h)：

```c
/* erts/emulator/beam/module.h:29-53 (OTP 29.2 精简) */
struct erl_module_instance {
    const BeamCodeHeader* code_hdr; /* 指向函数表、md5、NIF 与 literal_area */
    int code_length;
    struct erl_module_nif* nif;
    const void *executable_region;  /* BeamAsm W^X 可执行映射 */
    void *writable_region;          /* 加载/追踪期临时解封可写映射 */
    int unsealed;
};
typedef struct erl_module {
    IndexSlot slot;
    int module;
    struct erl_module_instance curr;
    struct erl_module_instance old; /* 活跃旧槽受 the_old_code_rwlocks[ix] 保护 */
    struct erl_module_instance* on_load;
} Module;
```

`code_hdr` 指向 `BeamCodeHeader`（`beam_code.h:59–138`），集中挂载该版的函数地址表 `functions[]`、行号表、OTP 27 覆盖率表、16 字节校验和 `md5_ptr`、`-nifs()` 标记、`-on_load` 入口以及只读常量池 `literal_area` [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_code.h)。活跃表的 `curr` 槽无锁可读；`old` 槽则受按索引分槽的 `the_old_code_rwlocks[ERTS_NUM_CODE_IX]` 保护，使并发的 `check_process_code` 持读锁扫描，而 Purge 最终释放旧码时持写锁清零。

R16B 之前的多核加载需停住全部调度器原地改表；R16B 起，ERTS 将全局代码访问结构扩展为 3 份逻辑副本。OTP 29.2 的 `code_ix.c:120–171` 统一编排 6 张访问表——`beam_catches`、Fun 表、Export 表、OTP 29 新增的 Native Record 表、Module 表与地址范围表 `beam_ranges`——以 `the_active_code_index` 与 `the_staging_code_index` 在 0、1、2 间轮转 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c)：

- **活跃索引（Active）**：执行 Erlang 代码的调度器以无屏障 `erts_atomic32_read_nob()` 只读该表，热点调用同步成本归零。
- **暂存索引（Staging）**：抢到加载权限的进程在此副本上增量写入新模块与新导出地址。
- **第三代轮转索引（Next Staging）**：消除连续批量加载时的二次 Thread Progress 等待——上一轮提交前已完成一次全核进度推进，两代前的索引已确认无在途 BIF 引用，下一轮可直接复用 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.h)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md)。

同时，`code_ix.c` 将排他权限拆为 `code_stage_permission`（保护 Staging 翻页）与 `code_mod_permission`（保护追踪断点与最终释放代码区），规定先持 `code_mod` 再加 `code_stage` 的单向锁序防死锁：当 `erts_code_purger` 清理不含旧 Fun 的模块时可立即释放 `code_stage_permission`，不阻挡其他模块并发加载或在线追踪。

### 1.2 全限定调用 `M:F/A` 切版与局部调用滞留的汇编真相

Erlang 语义规定全限定外部调用（`M:F(Args)`、`apply/3`、外部引用 `fun M:F/A`）永远进入最新 `curr` 版本，而模块内局部调用（`F(Args)`）始终留在调用方所处版本 [[19]](https://www.erlang.org/doc/system/code_loading.html)。该语义在 `export.h:40–54` 与 BeamAsm x86-64 后端 `jit/x86/instr_call.cpp:80–143` 中直接落为机器码差异 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/export.h)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_call.cpp)：

```cpp
/* export.h:40-54: Export 偏移 0 为 ErtsDispatchable{ addresses[4] }（第 4 槽留给 save_calls） */
/* jit/x86/instr_call.cpp:80-143 (OTP 29.2 精简) */
void BeamModuleAssembler::emit_i_call_only(const ArgLabel &CallDest) {
    emit_leave_frame();
    a.jmp(resolve_beam_label(CallDest));      /* 局部尾调用：直接相对跳回本版旧地址 */
}
void BeamModuleAssembler::emit_i_call_ext_only(const ArgExport &Exp) {
    mov_arg(RET, Exp);                        /* 载入 Export* */
    x86::Mem dest = emit_setup_dispatchable_call(RET);
    /* [RET + active_code_ix * 8 + offsetof(ErtsDispatchable, addresses)] */
    emit_leave_frame();
    a.jmp(dest);                              /* 外部尾调用：按活跃索引间接跳入新版 */
}
```

局部尾递归 `loop(State)` 不读 `the_active_code_index`、不经过 `Export` 表，即便系统已翻页到 V2 也永远滞留在 V1 地址段。全限定尾递归 `?MODULE:loop(State)` 经由 `Export.dispatch.addresses[active_code_ix]` 单指令间接跳转切入 V2，同时销毁旧栈帧，使进程完全脱离 V1。此外，`Export.lambda` 为每个导出项预建全局共享字面量形式的 `fun M:F/A`，存进长寿状态或 ETS 后同样自动追踪新版；而模块内局部匿名函数 `fun(...) -> ... end` 绑定旧版 MD5 的 `ErlFunEntry`，不会自动切版。至于无屏障读取 `the_active_code_index` 的跨核一致性，由于发送消息、写 ETS 等 IPC 原语自带释放/获取内存屏障且提交前已跨越 Thread Progress，收到新版进程消息的接收方必然可见新代码索引 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md)。

![双代模块槽与三代代码索引：外部跳转切版而局部滞留](assets/19-code-loading-hot-upgrade-purge/fig-02.svg)

### 1.3 两阶段非阻塞加载、`on_load` 暂存与 OTP 29 `.` 路径后移

模块加载拆为并发准备与串行提交两段：

1. **并发准备（`erlang:prepare_loading/2`）**：调用方进程无锁解析字节码、由 BeamAsm 翻译原生机器码并构造字面量区，返回 Magic Binary；OTP 26 起 `code:ensure_loaded/1` 将其下放请求方并在 `code.erl:597` 主动 GC，减轻单点 `code_server` 压力 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code.erl)。
2. **原子提交（`erlang:finish_loading/1`）**：`beam_bif_load.c:341–568` 抢占 `code_load_permission`（冲突则 `ERTS_BIF_YIELD1` 让核）；底层 BIF `erlang:finish_loading/1` 收到多于 1 个含 `-on_load` 的已准备模块时抛 `system_limit`（`SYSTEM_LIMIT`），而上层 `code:atomic_load/1` 在 `prepare_loading` 阶段即提前拦截并返回 `{error, [{Mod, on_load_not_allowed}]}`；双槽非空则中止报 `{not_purged, [Mod]}`。普通模块经 `erts_finish_loading()` [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c) 重置 Staging 旧导出为 `op_call_error_handler`、清理 Native Record 元数据、搬移 `modp->old = modp->curr` 并写入新 `curr`；`staging_epilogue()` 借 `erts_schedule_code_barrier` 等待全核完成 Thread Progress 与指令缓存同步后原子翻页（仅挂有追踪断点时退化为短暂 `erts_thr_progress_block()`）。

含 `-on_load`（如 NIF）的模块先挂入 `modp->on_load` 且导出槽设 `deferred`；`code_server` 派生子进程执行回调，成功经 `erts_code_purger:finish_after_on_load/2` 转正，失败按 Purge 清除且不伤旧槽，自递归由 `code_server.erl:1287–1289` 检出报 `{error, deadlock}`。

![模块双代槽位状态机：三次重载必经硬清理强杀滞留进程](assets/19-code-loading-hot-upgrade-purge/fig-03.svg)

路径治理上，OTP 26 起 `code_server.erl:516–551` 默认缓存 `$OTPROOT`、`ERL_LIBS` 与 boot 目录清单（`-pa`、`-pz` 与 `"."` 保持 `nocache`）；OTP 29 `OTP-19842`（commit `bf8ddaee5f`）将交互模式 `"."` 移至末尾——`init.erl:1166` 改为 `Pa ++ Pz ++ ["."]`、`code_server.erl:111` 改为 `UserLibPaths ++ Paths ++ ["."]` [[21]](https://github.com/erlang/otp/commit/bf8ddaee5f)，防止本地残留 `.beam` 静默遮蔽核心库（确需覆盖传 `-pa .`）。

---

## 第 2 章 · `erts_code_purger` 并发扫描引擎：`soft_purge` 拒清 vs 硬 `purge` 强杀与 Fun 挂起

### 2.1 高优先级系统进程、在途流控窗口与限量强杀

V2 加载后 V1 退入 `old` 槽，ERTS 无法对每个程序计数器维护引用计数，只能在 Purge 时扫描全节点所有存活进程确认无滞留。OTP 19 将清理编排抽离为常驻系统进程 `erts_code_purger`（`erl_init.c:2550–2557`，优先级 `PRIORITY_HIGH`，异常退出直接终止 VM；闲置 60,000 ms 自动休眠） [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)[[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_code_purger.erl)。

`erts_code_purger` 用 `erlang:processes_iterator/0` 增量游标逐一取 PID，向目标进程发送异步系统任务 `{check_process_code, {Tag, Pid}, Mod}`，由目标进程在自己所在调度器并行自检；若清理期间又有新请求抵达，先暂存 `PReqs` 队列串行衔接。为避免向数十万进程瞬间倾泻系统任务撑爆邮箱，在途未决任务数受 `outstanding_system_requests_limit` 约束（`erl_init.c:1354` 默认 `2 * erts_no_schedulers`，可用 `+zosrl` 或 `erlang:system_flag/2` 调整）；硬清理强杀阶段另设 `MAX_CPC_NO_OUTSTANDING_KILLS = 10`（`erts_code_purger.erl:203`），同时在途的 `monitor + exit(Pid, kill)` 至多 10 个，收一条 `'DOWN'` 放行一个，防止集中退出洪峰冲垮清理进程。

### 2.2 `check_process_code()` 四项扫描与旧 Fun 暂挂协议

OTP 20 起，`check_process_code()`（`beam_bif_load.c:1149–1217`）不再因持有旧字面量或旧 Fun 盲杀进程，仅检查四类直接代码执行引用 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)：

1. 当前程序计数器 `rp->i` 是否落入 `modp->old` 地址区间；
2. 原生函数/NIF 调度帧 `erts_check_nfunc_in_area()` 是否引用旧区；
3. 进程栈 `rp->stop .. STACK_START(rp)` 中的延续指针 CP 是否落入旧区（每 32 词折算 1 归约）；
4. 异常栈转储 `rp->ftrace`：若命中旧区，不杀进程，直接清空过期 trace。

对于正在 Dirty Scheduler 运行长 NIF 的进程，系统进程 `erts_dirty_process_signal_handler` 通过 `erts_internal_check_dirty_process_code_2` 非阻塞 `trylock` 借锁代检，防止 Dirty NIF 拖死全节点 Purge。

若进程堆里存着未调用的旧版匿名函数 `fun(...) -> ... end`，如何防止它在并发扫描半途被突然调用钻回旧机器码？`erts_internal:purge_module(Mod, prepare)` 与 `erts_fun_purge_prepare()`（`erl_fun.c:181–241`）实现了三段式暂挂协议 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_fun.c)：

- **准备封锁**：抢占 `code_stage_permission`，把属于旧版的所有 `ErlFunEntry` 入口备份至 `pend_purge_address`、将活跃槽改指向哨兵 `beam_unloaded_fun`，等待一轮 Thread Progress 让全核可见后再开始扫进程。
- **中途暂挂**：扫描窗口内调用旧 Fun 的进程会落入 `erts_suspend_process_on_pending_purge_lambda()`，挂起并切至 `erts_code_purger:pending_purge_lambda/3`。
- **完成或回退**：若硬清理执行 `complete`，清空备份指针并释放旧码后唤醒暂挂进程，重新 `apply(Fun, Args)` 时干净抛出 `badfun` 异常而非段错误；若 `soft_purge` 遇滞留走 `abort`，则先改回入口、跨一轮 Thread Progress 再唤醒，业务无缝跑完旧 Fun [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_code_purger.erl)。

![并发代码清理时序：匿名函数挂起、分批扫栈与限量强杀](assets/19-code-loading-hot-upgrade-purge/fig-04.svg)

### 2.3 `soft_purge` 与硬 `purge` 的 API 陷阱及三次重载强杀概率

收到首个 `{check_process_code, ..., true}` 回执时两路径直接分叉：`code:soft_purge/1` 立刻 `abort` 返回 `false`，零进程受损；`code:purge/1` 扫完全节点并发送不可拦截的 `exit(Pid, kill)`（不跑 `terminate/2`），收齐 `'DOWN'` 后释放旧码。线上误杀常源于混淆加载接口是否隐式自带硬 Purge：

| API 入口 | 源码位置 | `Purge` 标志 | 当 `old` 槽非空时的行为 | 线上安全等级 |
|---|---|---|---|---|
| `code:load_file/1` | `code.erl:559–563` | `false` | 返回 `{error, not_purged}`，不杀进程 | 高（遇滞留显式报错） |
| `code:load_abs/1,2` | `code.erl:633–646` | `false` | 返回 `{error, not_purged}`，不杀进程 | 高 |
| `code:atomic_load/1` | `code_server.erl:1249–1258` | `false` | 整批校验 `old` 槽，任一未清即原子拒绝 | 最高（多模块原子切版） |
| `code:load_binary/3` | `code.erl:667–680` | `true` | `code_server.erl:325` 直接调 `do_purge(Mod)` 强杀 | 低（隐式硬杀高危） |
| `c:l/1` / `c:nl/1` | `c.erl:728–740` | 先显式调 `code:purge/1` | 本地/集群无条件硬杀滞留旧版进程 | 极危（避免线上盲敲） |

连续热修（V1 → V2 → V3）最易踩中该陷阱：首次加载 V2 时 `old` 为空看似无事，间隔 $`\Delta T`$ 后再敲一次 `c:l/1` 或 `load_binary/3` 加载 V3 便触发硬 Purge。此时局部尾递归进程滞留率为 100.00%；采用全限定尾递归 `?MODULE:loop/1` 的空闲长连接则需等到收到消息才切入 V2，若唤醒服从均值 $`T_{\text{wake}}`$ 的泊松过程，滞留强杀概率为 $`P_{\text{kill}}(\Delta T) = e^{-\Delta T / T_{\text{wake}}}`$。由复算脚本得出各间隔强杀规模：

| V2 → V3 间隔 $`\Delta T`$ | 均唤醒 60 s 强杀概率 | 10 万连接强杀数（60 s） | 50 万连接强杀数（60 s） | 均唤醒 300 s 强杀概率 | 50 万连接强杀数（300 s） |
|---|---|---|---|---|---|
| 10.0 s | 84.65% | 84,648 | 423,241 | 96.72% | 483,608 |
| 30.0 s | 60.65% | 60,653 | 303,265 | 90.48% | 452,419 |
| 60.0 s | 36.79% | 36,788 | 183,940 | 81.87% | 409,365 |
| 180.0 s | 4.98% | 4,979 | 24,894 | 54.88% | 274,406 |
| 300.0 s | 0.67% | 674 | 3,369 | 36.79% | 183,940 |

即便代码严格写了全限定尾递归，在 60–300 s 心跳周期下于 30 秒内连推两版补丁，仍会强杀 60.65%–90.48% 的长连接。

### 2.4 10 万与 50 万进程下 `erts_code_purger` 扫描与排空耗时

按利特尔法则，设 16 调度器节点默认 `OSRL = 32`，单条系统任务往返 $`t_{\text{rtt}}`$，`erts_code_purger` 单进程收发上限 $`R_{\text{purger}} = 500{,}000\ \text{proc/s}`$，有效吞吐 $`R_{\text{eff}} = \min(\text{OSRL} / t_{\text{rtt}},\ R_{\text{purger}})`$，扫描总时 $`T_{\text{scan}} = N / R_{\text{eff}}`$。复算脚本结果如下：

| 存活进程数 $`N`$ | 负载形态（$`t_{\text{rtt}}`$） | `OSRL = 32`（16 核默认） | `OSRL = 128`（`+zosrl 128`） | `OSRL = 512`（`+zosrl 512`） |
|---|---|---|---|---|
| 100,000 | 中等负载（160.0 us） | 500.0 ms（窗口受限） | 200.0 ms（循环上限） | 200.0 ms（循环上限） |
| 100,000 | 重负载（800.0 us） | 2,500.0 ms（窗口受限） | 625.0 ms（窗口受限） | 200.0 ms（循环上限） |
| 500,000 | 中等负载（160.0 us） | 2,500.0 ms（窗口受限） | 1,000.0 ms（循环上限） | 1,000.0 ms（循环上限） |
| 500,000 | 重负载（800.0 us） | 12,500.0 ms（窗口受限） | 3,125.0 ms（窗口受限） | 1,000.0 ms（循环上限） |

由于 `code_server` 同步阻塞等待 Purge 返回，50 万进程重负载节点用默认 `+zosrl` 会锁死 `code_server` 12.50 秒；将 `+zosrl` 调至 128–512 可提速 4–12.5 倍。若硬清理叠加大量强杀，受 `MAX_CPC_NO_OUTSTANDING_KILLS = 10` 限制，单进程轻退出（0.2 ms，50,000 kill/s）杀 50,000 进程另耗 1,000.0 ms；重度级联清理（2.0 ms，5,000 kill/s）杀 10,000 进程耗 2,000.0 ms，杀 50,000 进程则达 10,000.0 ms。

---

## 第 3 章 · 模块字面量清理：`erts_literal_area_collector`、全节点堆扫描与内存膨胀成本

### 3.1 释放机器码后的常量池延迟回收与双代每核阻塞计数

`.beam` 中 `LitT` 段的编译期常量加载后存于 `BeamCodeHeader.literal_area` 只读内存块供全节点零拷贝共享。`purge_module(Mod, complete)` 释放旧码后，存活进程仍可能持有指向该只读区的 Eterm 指针，直接 `free` 会触发 Use-After-Free。

OTP 20 起，`beam_bif_load.c:2322–2373` 通过 `erts_queue_release_literals()` 将待收区推入全局 FIFO `release_literal_areas` 并通知系统进程 `erts_literal_area_collector` 异步搬家。为防并发消息拷贝或 ETS 写入与 `free` 竞态，`beam_bif_load.c:1550–1955` 维护缓存行对齐的双代每核阻塞计数器：跨锁访问借 `erts_block_release_literal_area()` 给当前 `block_ix`（0/1）对应本核计数加 1，用完减 1；所有进程搬完后，`release_area_switch()` 翻转 `block_ix`、等待一轮 Thread Progress 并确认旧索引各核计数均回落至 1，才安全归还内存。

### 3.2 两阶段扫描、`MAX_GC_OUTSTND = 2` 节流与 `temp_lit` 拷贝算法

`erts_literal_area_collector.erl` 一次只处理队头一个字面量区，分两阶段推进 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_literal_area_collector.erl)：

1. **阶段一（全表 `init` 初筛）**：按 `OSRL` 窗口游标遍历全节点，投递 `init` 任务。目标进程先清理信号队列中的旧字面量，再由 `erts_check_copy_literals_gc_need()`（`beam_bif_load.c:1006–1116`）线性扫过 9 类区域——异常值 `fvalue`（命中直接清空）、栈、年轻代堆、`abandoned_heap`、老年代堆、进程字典、`mbuf`、`msg_frag` 与寄存器 `arg_reg`，并在 `any_heap_refs()` 里追踪 `HEADER_SUB_BITS` 切片的 `sb->orig`。成本按 `ERTS_CLA_SCAN_WORDS_PER_RED = 512` 计归约（4 KiB 耗 1 归约，32 KiB 耗 8 归约，256 KiB 耗 64 归约即时间片的 1.60%）。未命中回 `ok`，命中或处于 `F_DISABLE_GC` 则回 `need_gc`/`check_gc`。
2. **阶段二（双并发深拷贝）**：命中的进程压入 `NeedGC` 队列，由 `-define(MAX_GC_OUTSTND, 2)` 严控全节点至多 2 个进程同时执行字面量拷贝 GC。

![模块字面量清理时序：全表初筛配合双并发全扫拷贝](assets/19-code-loading-hot-upgrade-purge/fig-05.svg)

极窄的并发度 2 源自 `erts_garbage_collect_literals()`（`erl_gc.c:1144–1387`）的拷贝开销 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)：

```c
/* erts/emulator/beam/erl_gc.c:1172-1247 (OTP 29.2 精简) */
p->flags |= F_NEED_FULLSWEEP;
reds = garbage_collect(p, ...); /* 先强制 Fullsweep（超长阈值甩给 Dirty CPU） */

if (MAX_HEAP_SIZE_GET(p)) {
    new_heap_size = HEAP_END(p) - HEAP_START(p);
    old_heap_size = erts_next_heap_size(lit_size, 0); /* 按整块 literal_area 估算 */
    if (has_reached_max_heap_size(p, new_heap_size + old_heap_size) && ...) {
        erts_set_self_exiting(p, am_killed);          /* 超限直接强杀 */
        return 0;
    }
}
old_heap_size = erts_next_heap_size(lit_size, 0);
p->old_heap = ERTS_HEAP_ALLOC(ERTS_ALC_T_OLD_HEAP, sizeof(Eterm) * old_heap_size);
temp_lit = erts_alloc(ERTS_ALC_T_TMP, byte_lit_size);
sys_memcpy(temp_lit, literals, byte_lit_size);        /* 整区克隆供 Cheney 写 MOVED */
/* 重定位指针、Cheney 搬入老年代、递增被拷走 Refc Binary/Magic Ref 引用计数后释放 temp_lit */
```

Cheney 复制 GC 需在源对象头部原位写入 `MOVED` 转发标记，无法修改共享只读区，因此每个执行拷贝的进程都要先 `memcpy` 一份完整 `temp_lit`，再按 `erts_next_heap_size(lit_size, 0)` 预分配足够装下整区常量的老年代。压在双并发正是为了避免瞬态内存失控。

### 3.3 整区按序膨胀、`max_heap_size` 误杀与 10 万/50 万进程内存成本

按 OTP 29.2 `erl_gc.c:265–291` 的 64-bit 真实堆尺寸表（索引 0–22 按 `h[i-1] + h[i-2] + 1` Fibonacci+1 增长，23 起按 +20% 增长），复算脚本算得不同大小模块常量池的瞬态峰值与对齐放大倍率：

| 模块字面量区大小 | 原始词数（64-bit） | `erts_next_heap_size(lit_size, 0)` | 预分配老年代（放大倍率） | 单进程瞬态（`old_heap + temp_lit`） | 双并发峰值（`MAX_GC_OUTSTND = 2`） |
|---|---|---|---|---|---|
| 64 KiB | 8,192 词 | 10,958 词 | 0.08 MiB（1.34x） | 0.15 MiB | 0.29 MiB |
| 256 KiB | 32,768 词 | 46,422 词 | 0.35 MiB（1.42x） | 0.60 MiB | 1.21 MiB |
| 1 MiB | 131,072 词 | 196,650 词 | 1.50 MiB（1.50x） | 2.50 MiB | 5.00 MiB |
| 4 MiB | 524,288 词 | 833,026 词 | 6.36 MiB（1.59x） | 10.36 MiB | 20.71 MiB |
| 16 MiB | 2,097,152 词 | 2,487,399 词 | 18.98 MiB（1.19x） | 34.98 MiB | 69.95 MiB |

这一算法暗藏两道重击。第一是 `max_heap_size` 整区误杀：假设连接进程设了 `max_heap_size = 500,000` 词（3.81 MiB），当前年轻代仅 2,586 词，只引用了 4 MiB 策略模块中的 4 KiB 片段；Purge 后预检直接拿整区算得 `2,586 + 833,026 = 835,612` 词，越过 500,000 词上限立刻 `am_killed`（1 MiB 常量池校核值 199,236 词则幸免）。

![字面量拷贝内存剖面：整区临时副本与老年代按序膨胀](assets/19-code-loading-hot-upgrade-purge/fig-06.svg)

第二是持久内存膨胀与长尾排空：原全局共享的常量拷贝到各进程老年代后变为 $`N`$ 份独立副本，且双并发串行排空使十万级引用者动辄耗时数十秒，阻塞后续 Purge 与 `persistent_term:put/2` 回收队列。按单进程 Fullsweep 叠加拷贝 0.40 ms 复算：

| 节点总进程数 | 持有旧字面量进程数（占比） | 拷贝 2 KiB/进程 | 拷贝 4 KiB/进程 | 拷贝 8 KiB/进程 | `MAX_GC_OUTSTND = 2` 排空耗时 |
|---|---|---|---|---|---|
| 100,000 | 20,000（20%） | +39.1 MiB | +78.1 MiB | +156.2 MiB | 4.00 s |
| 100,000 | 50,000（50%） | +97.7 MiB | +195.3 MiB | +390.6 MiB | 10.00 s |
| 500,000 | 100,000（20%） | +195.3 MiB | +390.6 MiB | +781.2 MiB | 20.00 s |
| 500,000 | 250,000（50%） | +488.3 MiB（0.48 GiB） | +976.6 MiB（0.95 GiB） | +1,953.1 MiB（1.91 GiB） | 50.00 s |

在 50 万进程、半数持有 8 KiB 配置常量的节点上，一次不慎的模块重载加 Purge 会永久多占 1.91 GiB 物理内存并持续占用回收器 50.00 秒，将「动态编译大配置模块」的零拷贝收益瞬间反噬为内存风险。

---

## 第 4 章 · `sys` 协议、`appup`/`relup` 热升级编排与现代云原生蓝绿滚动的工程权衡

### 4.1 `sys:suspend`、`code_change/3` 与 `sys:resume` 的状态转换与串行积压

双代代码表与并发 Purge 解决的是无状态切换；当 `gen_server` 的内部 `#state{}` 字段演化时，OTP 在 `lib/stdlib/src/sys.erl` 定义了四步在线迁移协议 [[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/sys.erl)：

1. **`sys:suspend(Pid, Timeout)`**：发送 `{system, From, suspend}`（默认超时 5,000 ms），目标进程处理完手头消息后进入 `suspend_loop()`（`sys.erl:905–928`），仅接收 `{system, ...}` 与父进程 `EXIT`，所有业务消息原封不动留在邮箱排队（休眠进程经 `suspend_loop_hib()` 维持休眠防唤醒膨胀）。
2. **加载新码并调用 `sys:change_code/4,5`**：`do_cmd(suspended, {change_code, ...})` 校验进程处于挂起态后在 `try ... catch` 中调用 `Mod:system_code_change/4`（转调新版 `CallbackMod:code_change(OldVsn, State, Extra)`）；若失败则原样保留旧状态并返回 `{error, Reason}` 维持挂起。
3. **`sys:resume/1,2`**：回复 `ok` 后以全限定尾调用 `Mod:system_continue(Parent, NDebug, NMisc)` 切入 V2 机器码，开始消化积压邮箱。

单进程看这套协议滴水不漏，放大到数百同类工作进程却会撞上串行瓶颈。2026 年 4 月 `erlang/otp#11001` 指出，SASL `release_handler` 仍按顺序逐一 `sys:suspend` 目标进程，最坏耗时达 $`N \times \text{Timeout}`$ [[28]](https://github.com/erlang/otp/issues/11001)。设每分片挂起 15 ms、加载 40 ms、`code_change/3` 20 ms、恢复 2 ms、流量 200 req/s/分片（512 B/条），复算结果如下：

| `gen_server` 分片数 | 首片（#1）总挂起时长 | 全分片平均挂起时长 | 首片积压请求数 | 全节点累计积压（内存） | 击穿 5,000 ms 默认超时 |
|---|---|---|---|---|---|
| 10 | 377.0 ms | 318.5 ms | 75 req | 637 req（0.31 MiB） | 否 |
| 50 | 1,777.0 ms | 1,458.5 ms | 355 req | 14,585 req（7.12 MiB） | 否 |
| 200 | 7,027.0 ms | 5,733.5 ms | 1,405 req | 229,340 req（111.98 MiB） | 是（超 2,027 ms） |
| 500 | 17,527.0 ms | 14,283.5 ms | 3,505 req | 1,428,350 req（697.44 MiB） | 是（超 12,527 ms） |

分片达 200 时，1 号分片被迫等待其余 199 片全部挂起与状态变换完成才恢复，冻结 7,027.0 ms 击穿 5 秒同步调用默认超时，解冻时 229,340 条积压叠加客户端重试极易引发雪崩。

### 4.2 `appup`/`relup` 指令骨架、无原地回滚与真实生态边界

SASL 将声明式 `.appup` 编译为底层 `relup` 指令序列 [[20]](https://www.erlang.org/doc/apps/sasl/relup.html)：

```text
relup 低级指令骨架（SASL relup(4)）
1. {load_object_code, {App, Vsn, [ModA, ModB]}}  %% 预读字节码到内存
2. point_of_no_return                            %% 越过此点失败即重启旧版，不再部分回退
3. {suspend, [ModA, ModB]}                       %% 逐一 sys:suspend 冻结受影响进程
4. {load, {ModA, brutal_purge, soft_purge}}      %% 提交新代码（慎配 brutal_purge）
5. {code_change, up, [{ModA, Extra}]}            %% 逐一 sys:change_code 迁移活状态
6. {resume, [ModA, ModB]}                        %% sys:resume 切入新版循环
7. {purge, [ModA, ModB]}                         %% 释放旧码并触发字面量异步清理
```

在现代生产落地中，该体系面临三道硬边界：其一，越过 `point_of_no_return` 且活状态与 Mnesia 已被变换后无原地原子回滚，失败往往需靠升级前 `data/` 冷备还原重装；其二，EMQX PR `#17593`（2026 年 6 月）暴露了应急 `-pa data/patches/` 补丁目录对正式 `relup` 的静默遮蔽——未清空旧补丁即升版会导致加载器继续读到陈旧 `.beam`，故不得不把目录非空预检设为默认阻断门禁 [[29]](https://github.com/emqx/emqx/pull/17593)；其三，未冻结模块在 `suspend` 与 `load` 窗口间仍可派生落入旧版的新进程，且维护多存量版本组合的 `code_change/3` 测试矩阵代价高昂（Elixir `mix release` 默认不再生成 `relup`）。

### 4.3 热代码升级与云原生蓝绿滚动部署的工程选型

![线上升级四路线对照：模块热重载、发布升级、滚动与蓝绿](assets/19-code-loading-hot-upgrade-purge/fig-07.svg)

一线 BEAM 系统的实践清楚划出了分工：RabbitMQ 官方升级指南不采用 `relup`，推荐排空队列领导者后逐节点滚动重启，跨大版本则走独立新集群蓝绿切流，换取初始化路径全量验证与分钟级可复现回滚 [[30]](https://www.rabbitmq.com/docs/upgrade)；而单机承载数十万长连接、客户端缺乏抖动退避导致整机重启会击穿鉴权网关的场景，则保留受控单模块热重载（限纯逻辑修复、严守 `soft_purge` 门禁并同步合入镜像）与受限补丁矩阵内经过全链路预演的小版本 `relup`。

![热升级与不可变发布选型树：先判有状态连接与接口变更](assets/19-code-loading-hot-upgrade-purge/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：Purge 卡死、字面量扫堆崩溃与 `code_server` 竞态

以下三起公开事故全部来自 Erlang/OTP 官方 Issue 与维护者修复提交；末节为明确声明的 50 万进程示意算例，全部数值与复算脚本严格一致。

### 5.1 【公开事故】Elixir 编译器与生产竞价节点 `erts_code_purger` 永久卡死（`erlang/otp#8119` / `#8300`，2024）

- **现场现象**：2024 年 2 月 José Valim 在 `erlang/otp#8119` 报告 OTP 26 编译期调用 `purge` 会令 `erts_code_purger` 永久停在 `cpc_receive/4` [[22]](https://github.com/erlang/otp/issues/8119)；次月 `erlang/otp#8300` 记录生产广告竞价节点（OTP 26.2.2，以 `foil` 高频动态编译配置模块并调 `code:soft_purge/1`）每 1–2 天活锁一次，重启方能恢复 [[23]](https://github.com/erlang/otp/issues/8300)。现场快照显示 `code_server` 卡在 `{erts_code_purger, soft_purge, 1}`（`message_queue_len: 7`），而高优先级的 `erts_code_purger` 滞留 `cpc_receive/4`、`status: waiting` 且邮箱里明明躺着 1 条未读回执。
- **机制根因与修复**：Rickard Green 在 PR `#8201` 定位到外信号队列缓冲函数 `erts_proc_sig_queue_try_enqueue_to_buffer()` 的唤醒竞态：全节点并发回传 `check_process_code` 回执时，发送线程撞上并发 flush 重启内层 `while` 循环后覆盖了 `nonempty_slots_before`，外加旧条件 `if (len && !nonempty_slots_before)` 遗漏非消息信号，导致最后一条回执入槽却漏发唤醒，令 `erts_code_purger` 永久沉睡并拖死单点 `code_server` [[24]](https://github.com/erlang/otp/pull/8201)。PR `#8201` 引入 `restarted` 锁存首次观测值并将判据修正为 `if (!nonempty_slots_before)`，随 OTP 26.2.3 / 25.3.2.10 发布，生产竞价集群升级后故障绝迹。

### 5.2 【公开事故】字面量清理器扫描 `F_DISABLE_GC` 半构造 `mbuf` 致段错误（`erlang/otp#4184`，2020）

- **现场现象**：2020 年 3 月 `erlang/otp#4184`（`ERL-1188`）报告 OTP 22.0–22.2.8（Solaris SPARC 64-bit）运行 Elixir 标准库测试约半数概率触发 `beam.smp` 段错误 [[25]](https://github.com/erlang/otp/issues/4184)。gdb 栈帧停在 `any_heap_refs()` ← `erts_proc_copy_literal_area()` ← `execute_sys_tasks()`；目标进程正挂起在 `erts_internal:binary_to_term_trap/1`，进程标志位带有 `disable-gc`，`mbuf` 堆碎片达 549,573 词。
- **机制根因与修复**：该进程在反序列化大型 PLT 文件途中因归约耗尽挂起并置 `F_DISABLE_GC`，`c_p->mbuf` 里是尚未构造完毕的半成品记录。恰逢另一模块被 Purge 触发 `erts_literal_area_collector` 初筛，旧版 `erts_proc_copy_literal_area` 未检查 `F_DISABLE_GC` 即直接扫描 `mbuf`，`any_heap_refs()` 误把半成品词当成对象头解码出畸形 `thing_arityval`（`0xab0002`）导致指针越界崩溃。OTP 22.3.1 在 `erts_check_copy_literals_gc_need()` 入口补加 `if (c_p->flags & F_DISABLE_GC) goto done;`（沿用至今于 OTP 29.2 `beam_bif_load.c:1014–1019`），将扫描安全延后至 GC 恢复 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)。

### 5.3 【公开事故】并发短命请求加载 `-on_load` 模块致 `code_server` 崩溃（`erlang/otp#8510`，2024）

- **现场现象**：2024 年 5 月 `erlang/otp#8510` 报告 OTP 26/27 上的 Cowboy 服务在冷启并发短命请求下频繁击毙 `code_server`（`badmatch: error`）；同期 ElixirLS 与 Lexical 并发按需加载含 `-on_load` 的 NIF 依赖时亦高频复现 [[26]](https://github.com/erlang/otp/issues/8510)。
- **机制根因与修复**：OTP 26/27 下放并行客户端预加载后，`code_server` 内部分裂出「客户端加载队列」与「`on_load` 回调表」两套状态机：当触发加载的短命请求进程刚把字节码交回 `code_server` 派生完 `on_load` 子进程即自行 `shutdown` 时，`'LOADER_DOWN'` 处理器提前删空了 `loading` 表项；稍后 `on_load` 子进程跑完回调回返 `code_server` 执行 `maps:take` 便当场 `badmatch` 崩溃。2024 年 10 月 PR `#8744` 将其重构为 OTP 29.2 现行的单一 `loading` 队列配独立 `on_load` 死锁追踪表（`code_server.erl:1283–1404`） [[16]](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code_server.erl)[[27]](https://github.com/erlang/otp/pull/8744)。生产节点对含 `-on_load` 模块宜在 `-mode embedded` 或应用启动期预加载，避开高峰首访竞态。

### 5.4 【示意】50 万进程网关三次重载强杀、字面量误杀膨胀与串行挂起四重算例

以下为按 OTP 29.2 源码公式构造的示意场景，数字为算例（不含任何真实企业）。

- **场景设定**：16 调度器节点（默认 `OSRL = 32`）稳态运行 500,000 个进程：480,000 个全限定尾递归长连接（泊松均唤醒 60 s）与 20,000 个误用局部尾递归的遗留监控协程；120,000 个进程引用了 4 MiB 策略模块（524,288 词）中的 4 KiB 路由片段，其中 50,000 个设了 `max_heap_size = 500,000` 词（3.81 MiB，年轻代 2,586 词）；节点另含 200 个有状态 `gen_server` 分片（200 req/s/分片，512 B/条）。
- **链一（30 秒内 `c:l/1` 连载 V1 → V2 → V3 硬杀 62.23%）**：30 秒后推 V3 触发无条件硬 Purge，20,000 个局部递归进程 100.00% 被强杀；480,000 个全限定连接有 $`e^{-30/60} = 60.65\%`$（291,135 个）未收到唤醒消息遭强杀；合计瞬间击毙 311,135 个进程（余 188,865 存活）。中等负载 $`t_{\text{rtt}} = 160\ \mu\text{s}`$ 下默认 `OSRL = 32` 全扫耗时 2,500.0 ms（调至 `+zosrl 256` 可压至 1,000.0 ms）。
- **链二（4 MiB 字面量清理误杀 50,000 连接并永久增耗 273.4 MiB）**：`erts_next_heap_size(524_288, 0) = 833,026` 词（6.36 MiB），50,000 个限额连接因 `2,586 + 833,026 = 835,612 > 500,000` 全部被 `am_killed`；余下 70,000 个持有者在 `MAX_GC_OUTSTND = 2` 下历时 14.00 秒完成深拷贝（单进程瞬态 10.36 MiB，双并发峰值 20.71 MiB），老年代永久多占 +273.4 MiB（0.27 GiB）。
- **链三（200 分片串行 `sys:suspend` 击穿 5 秒超时）**：按每分片挂起 15 ms、加载 40 ms、`code_change` 20 ms、恢复 2 ms 计，1 号分片总冻结 7,027.0 ms（均值 5,733.5 ms），单首片积压 1,405 条请求、200 片合计积压 229,340 条（111.98 MiB）。

![五十万进程三次重载爆炸半径：硬杀与字面量拷贝叠加](assets/19-code-loading-hot-upgrade-purge/fig-09.svg)

治理对应三步拆弹：改用 `code:soft_purge/1` + `code:load_file/1` 并在 V2 后先广播心跳唤醒连接再推 V3；将 4 MiB 大常量表迁出至 ETS 或低频写 `persistent_term`；超 50 个高吞吐分片放弃串行 `relup` 改走滚动或蓝绿切流。

---

## 第 6 章 · Runbook：线上热代码加载、Purge 风险与升级演练核查清单

- [ ] **锁定 `-mode embedded` 并验证 OTP 29 代码路径顺序**：核对 `code:get_mode()` 返回 `embedded`，检查 `code:get_path()` 确认 `"."` 位于末尾或不存在，并清理 `-pa` 中过期 `data/patches/` 防止模块遮蔽。
- [ ] **禁用裸 `c:l/1`、`c:nl/1` 与 `code:load_binary/3` 直推热更**：封装受控加载入口，强制前置 `code:soft_purge(Mod)`，仅返回 `true` 时执行 `code:load_file(Mod)` 或 `code:atomic_load(Mods)`。
- [ ] **重载前扫描 `old` 槽滞留进程并区分调用栈**：核查 `erlang:check_old_code(Mod)`，用 `erlang:processes_iterator/0` 增量调 `erlang:check_process_code/2` 定位滞留 PID 与栈帧，区分待唤醒连接与局部递归缺陷。
- [ ] **审计长寿循环模块采用全限定尾调用**：静态检查与评审覆盖手写 `receive` 循环与 `proc_lib` 进程，确认尾递归写成 `?MODULE:loop(State)` 而非局部 `loop(State)`。
- [ ] **按进程规模校准 `+zosrl` 避免 `code_server` 锁死**：10 万以上进程节点评估将 `outstanding_system_requests_limit` 从默认 `2 * schedulers` 调至 128–512，把全表 Purge 扫描控制在 1 秒量级。
- [ ] **巡检 `code_server` 与 `erts_code_purger` 邮箱防活锁**：每 30 秒采集三名系统进程的 `message_queue_len` 与 `current_function`；若 `erts_code_purger` 持续滞留 `cpc_receive/4`，确认 OTP 版本已合入 PR `#8201` 与 `#8744`。
- [ ] **校验模块字面量池与 `max_heap_size` 误杀阈值**：对含大常量表的模块按 `erts_next_heap_size(lit_words, 0)` 预估老年代占用；超过 512 KiB 且被万级进程引用的配置表迁出至 ETS 或低频写 `persistent_term`。
- [ ] **监控字面量回收器防背压与持久膨胀**：热重载后观察 `erts_literal_area_collector` 排空时长与 `erlang:memory(processes_used)` 增量，队列未清零前暂停后续重载。
- [ ] **启动期预加载所有含 `-on_load` 回调的 NIF 模块**：在应用 `start/2` 或 boot script 中顺序预加载，规避高峰短命并发请求首访竞态与 `code:atomic_load/1` 返回 `on_load_not_allowed`（或底层 `erlang:finish_loading/1` 抛 `system_limit`）。
- [ ] **执行 `relup` 前测算串行 `sys:suspend` 停顿预算**：按 `N * (t_susp + t_cc)` 估算首片冻结时长，超过上游超时阈值 50%（默认 2,500 ms）即改走分批摘流滚动重启。
- [ ] **为 `relup` 建立补丁目录清空与 `data/` 冷备门禁**：仅在已回归测试的补丁矩阵内跳转，升级前清空 `-pa` 热补丁目录（参照 EMQX `#17593`）并保留可秒级还原的 `data/` 备份。
- [ ] **建立热补丁双写记录与不可变镜像兜底**：单模块应急热修后 30 分钟内合入发布分支触发镜像滚动替换，并定期比对集群各节点 `Mod:module_info(md5)` 一致性防重启回退。

---

## 延伸阅读

- 本书相邻篇：[ERL-07 BEAM 指令集与模块加载器](./07-beam-isa-loader-registers.md)、[ERL-08 BeamAsm 原生 JIT](./08-beamasm-jit-x86-arm64.md)、[ERL-12 每进程分代复制 GC 与 MSO](./12-per-process-gc-generational-mso.md)、[ERL-15 persistent_term 与字面量区全局 GC](./15-persistent-term-atomics-literals.md)、[ERL-17 gen_server 与同步调用背压](./17-gen-server-statem-backpressure.md)、[ERL-18 监督树重启策略与强度熔断](./18-supervision-trees-let-it-crash.md)、[ERL-20 Erlang Distribution 与 EPMD](./20-distribution-protocol-epmd-net-tick.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（静态单二进制与不可变发布取舍）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（模块字典动态重载语义对比）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-Control](https://zyaochen.github.io/sre-control/)（线上灰度、连接排空与过载保护）。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/module.h` — `Module` Current/Old/On-Load Slots & `the_old_code_rwlocks` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/module.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/module.h)

[2] Erlang/OTP Team. `erts/emulator/beam/code_ix.h` — `ERTS_NUM_CODE_IX = 3`, `ErtsDispatchable` & Code Permissions (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.h)

[3] Erlang/OTP Team. `erts/emulator/beam/code_ix.c` — `erts_commit_staging_code_ix` & Round-Robin Code Index Commit (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/code_ix.c)

[4] Erlang/OTP Team. `erts/emulator/beam/export.h` — `Export` Table Entry & Trampoline Layout (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/export.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/export.h)

[5] Erlang/OTP Team. `erts/emulator/beam/beam_code.h` — `BeamCodeHeader` & `literal_area` Anchor (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_code.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_code.h)

[6] Erlang/OTP Team. `erts/emulator/beam/beam_bif_load.c` — `finish_loading_1`, `check_process_code`, `erts_internal_purge_module_2` & Literal Area Release (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_bif_load.c)

[7] Erlang/OTP Team. `erts/emulator/beam/beam_load.c` — `erts_finish_loading` & `on_load` Staging (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_load.c)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_fun.c` — `erts_fun_purge_prepare`, Abort & Complete Protocols (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_fun.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_fun.c)

[9] Erlang/OTP Team. `erts/emulator/beam/erl_gc.c` — `heap_sizes[]`, `erts_next_heap_size` & `erts_garbage_collect_literals` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)

[10] Erlang/OTP Team. `erts/emulator/beam/erl_init.c` — `-zosrl` Default (`2 * schedulers`) & System Process Boot (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)

[11] Erlang/OTP Team. `erts/emulator/beam/jit/x86/instr_call.cpp` — BeamAsm Local Jump vs External Export Dispatch (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_call.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_call.cpp)

[12] Erlang/OTP Team. `erts/emulator/internal_doc/CodeLoading.md` — Non-Blocking Code Loading Design Document (OTP 29.2, 2014–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/CodeLoading.md)

[13] Erlang/OTP Team. `erts/preloaded/src/erts_code_purger.erl` — Concurrent Code Purger System Process (OTP 29.2, 2016–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_code_purger.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_code_purger.erl)

[14] Erlang/OTP Team. `erts/preloaded/src/erts_literal_area_collector.erl` — Literal Area Collector (`MAX_GC_OUTSTND = 2`) (OTP 29.2, 2016–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_literal_area_collector.erl](https://github.com/erlang/otp/blob/OTP-29.2/erts/preloaded/src/erts_literal_area_collector.erl)

[15] Erlang/OTP Team. `lib/kernel/src/code.erl` — `code` Module Public API & Current/Old Code Semantics (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code.erl)

[16] Erlang/OTP Team. `lib/kernel/src/code_server.erl` — Code Path Initialization, Unified Loading Queue & Purge Hook (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code_server.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/kernel/src/code_server.erl)

[17] Erlang/OTP Team. `lib/stdlib/src/sys.erl` — `sys:suspend`, `change_code`, `resume` & `suspend_loop` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/sys.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/sys.erl)

[18] Erlang/OTP Team. `lib/stdlib/src/c.erl` — Shell Helper `c:l/1` & `c:nl/1` Unconditional Hard Purge (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/c.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/c.erl)

[19] Erlang/OTP Team. Erlang Reference Manual — Compilation and Code Loading (OTP 29.2, 2026) [https://www.erlang.org/doc/system/code_loading.html](https://www.erlang.org/doc/system/code_loading.html)

[20] Erlang/OTP Team. SASL `relup(4)` — Release Upgrade File Reference Manual (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/sasl/relup.html](https://www.erlang.org/doc/apps/sasl/relup.html)

[21] Erlang/OTP Commit `bf8ddaee5f` (`OTP-19842`). `erts: by default cwd should be last in the path` (2025–2026) [https://github.com/erlang/otp/commit/bf8ddaee5f](https://github.com/erlang/otp/commit/bf8ddaee5f)

[22] José Valim / Erlang/OTP Issue #8119. `erts_code_purger` hangs on `cpc_receive` during purge (2024) [https://github.com/erlang/otp/issues/8119](https://github.com/erlang/otp/issues/8119)

[23] Erlang/OTP Issue #8300. Livelock in Code Purger on Production Bidder Running `foil` `code:soft_purge` (2024) [https://github.com/erlang/otp/issues/8300](https://github.com/erlang/otp/issues/8300)

[24] Rickard Green / Erlang/OTP PR #8201. `[erts] Fix signal wakeup issue` (2024) [https://github.com/erlang/otp/pull/8201](https://github.com/erlang/otp/pull/8201)

[25] Erlang/OTP Issue #4184 (`ERL-1188`). `beam.smp` crashes in `any_heap_refs` during `erts_proc_copy_literal_area` (2020) [https://github.com/erlang/otp/issues/4184](https://github.com/erlang/otp/issues/4184)

[26] Erlang/OTP Issue #8510. Crash in `code_server.erl` (`badmatch: error`) under concurrent `on_load` loading (2024) [https://github.com/erlang/otp/issues/8510](https://github.com/erlang/otp/issues/8510)

[27] José Valim / Erlang/OTP PR #8744. Refactor code server to use a single queue (2024) [https://github.com/erlang/otp/pull/8744](https://github.com/erlang/otp/pull/8744)

[28] Erlang/OTP Issue #11001. `sasl: processes are suspended sequentially` during `release_handler` upgrade (2026) [https://github.com/erlang/otp/issues/11001](https://github.com/erlang/otp/issues/11001)

[29] EMQX PR #17593. `feat(emqx_relup): add data/patches preflight check to relup upgrade` (2026) [https://github.com/emqx/emqx/pull/17593](https://github.com/emqx/emqx/pull/17593)

[30] RabbitMQ Team. Upgrading RabbitMQ — Rolling Node Upgrades & Blue-Green Deployment Strategies (2025–2026) [https://www.rabbitmq.com/docs/upgrade](https://www.rabbitmq.com/docs/upgrade)

---

上一篇：[ERL-18｜OTP 容错与热代码演化｜监督树重启策略、强度熔断与 OTP Application 生命周期](./18-supervision-trees-let-it-crash.md) · [目录](./README.md) · 下一篇：[ERL-20｜分布式集群与生产诊断｜Erlang Distribution 协议、EPMD、net_ticktime 与全连接网状瓶颈](./20-distribution-protocol-epmd-net-tick.md)
