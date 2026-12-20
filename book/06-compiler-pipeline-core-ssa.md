# ERL-06｜编译与 BeamAsm JIT｜编译器管线：Erlang AST、Core Erlang、BEAM SSA 与别名分析

> **一句话**：Erlang/OTP 29.2 编译器以 32 个默认顶层 Pass 与 45 个 SSA 子遍串联 Erlang AST、Core Erlang、BEAM SSA 与强弱双校验器，在类型格有限收敛与别名共享状态图约束下，将不可变代码降维为可喂给 BeamAsm JIT 做类型引导特化的 `.beam` 字节码。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2（`compiler-10.0.9`）的 `compile.erl` 管线、`erl_lint` 的 `-unsafe` 门禁、`v3_core` 常量 Map 推导式优化、单遍 `beam_core_to_ssa`、类型格分析 `beam_ssa_type`、`beam_ssa_alias` 共享状态图、OTP 29.2 摘除 `beam_ssa_destructive_update` 的安全动因，以及 `beam_validator` 双校验与诊断工具拆到源码行级，定位编译慢/OOM、位语法与接收退化、字面量污染三类问题。
>
> 源码路径核对于 Erlang/OTP 29.2（`compiler-10.0.9`），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（32 顶层 Pass，独立 Kernel 已合并）**：`compile.erl` 默认串联 32 个顶层 Pass（前端 8、Core 4、SSA 与代码生成 10、ASM 与落盘 10） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/compile.erl)。早年 `v3_kernel` 与 `beam_kernel_to_ssa` 已合并为单遍 `beam_core_to_ssa` [[4]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_core_to_ssa.erl)[[23]](https://www.erlang.org/blog/beam-compiler-history/)；前端提供 OTP 28/29 严格生成器、OTP 29 `-unsafe` 门禁 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/erl_lint.erl) 与常量 Map 推导式 `maps:from_keys/2` 优化（省 60.0% 临时堆） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/v3_core.erl)。
- **结论 2（`beam_ssa_opt` 六阶段与 16 轮固定点）**：BEAM SSA 以显式基本块、Phi 与 `?EXCEPTION_BLOCK = 1` 异常边重构控制流 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa.hrl)[[24]](https://www.erlang.org/blog/otp-22-highlights/)。`beam_ssa_opt` 编排 6 阶段 45 个子 Pass（全管线展开 76 单元），13 个核心子遍按正反调用序交替推进，封顶 `?MAX_REPETITIONS = 16` 轮 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_opt.erl)。
- **结论 3（六大类型格硬界与 `Type` Chunk v4）**：`beam_types.hrl`、`beam_ssa_type.erl` 与 `beam_bounds.erl` 以 `?ATOM_SET_SIZE = 5`、`?TUPLE_ELEMENT_LIMIT = 12`、`?TUPLE_SET_LIMIT = 12`、`?MAX_TYPE_DEPTH = 4`、`?RETURN_LIMIT = 30` 与 128-bit 区间守住格收敛 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.hrl)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_bounds.erl)[[12]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_type.erl)，并经 2–19 B 编码写入 `Type` Chunk v4 喂给 BeamAsm JIT [[9]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.erl)[[19]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_asm.erl)。算术拓宽失守时（`#11534`），10 行递归即拖慢编译至约 190 秒 [[29]](https://github.com/erlang/otp/issues/11534)。
- **结论 4（别名分析保留、破坏性更新在 OTP 29.2 摘除）**：`beam_ssa_alias` 依托 `beam_ssa_ss`（深度上限 4/30、固定点 16 轮）标注 `unique`/`aliased`、`first_fragment_dies` 与 `source_dies` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_alias.erl)[[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_ss.erl)。虽可令 10,000 次 64 B 追加写流量降 1895.6 倍，但 `CVE-2026-133560`（`GHSA-75q3-ppwc-2ghp`）暴露起源回溯漏追经 `get_tl`/`map_get/2` 取出的共享字面量致数据污染或 `SIGSEGV`（139），促使 OTP 29.2 摘除破坏性更新 Pass [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_destructive_update.erl)[[27]](https://github.com/erlang/otp/security/advisories/GHSA-75q3-ppwc-2ghp)。
- **结论 5（强弱双验证器与可观测诊断）**：`beam_validator_strong` 与 `beam_validator_weak` 分守代码生成后与尾块共享后 [[18]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_validator.erl)；`+time`、`+bin_opt_info`、`+recv_opt_info`、`+diffable` 与 `%ssa%` 断言将优化回归纳入 CI [[21]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/internal_doc/ssa_checks.md)[[22]](https://www.erlang.org/doc/apps/compiler/compile.html)。

![BEAM 编译器四代演进：从栈式直译到 SSA 别名与安全收紧](assets/06-compiler-pipeline-core-ssa/fig-01.svg)

| 章节 | 回答的构建与线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `.erl` 如何降维到 Core Erlang？`-unsafe` 与常量 Map 推导式做了什么？ | `compile.erl` 32 遍、`erl_lint:check_unsafe/2`、`v3_core:mc_pairs/6` | `+time`、`+dcore`、`+warn_possibly_unsafe_function` |
| 第 2 章 | BEAM SSA 如何建模异常与类型格？类型信息怎样喂给 JIT？ | `#b_blk{}`、`?EXCEPTION_BLOCK`、6 大界常数、`Type` Chunk v4 | `+dssa`、`+dssaopt`、`beam_disasm:file/1` |
| 第 3 章 | 不可变语言如何做原地更新？OTP 29.2 为何摘除破坏性更新？ | `beam_ssa_alias`、`beam_ssa_ss`、三阶段 `destructive_update` | `+dssaopt`、`beam_lib:chunks/2` |
| 第 4 章 | 如何确认位语法与选择性接收已优化？为何需强弱两遍验证器？ | `beam_ssa_bsm`、`beam_ssa_recv`、`beam_validator`、`%ssa%` | `+bin_opt_info`、`+recv_opt_info`、`+diffable` |
| 第 5 章 | 字面量污染、验证器指数退化与值域发散如何引爆？ | `CVE-2026-133560`、`#5915`、`#11534` + 8,000 子句算例 | `erlc +time`、单模块开关对照 |
| 第 6 章 | OTP 升级、大生成代码与热路径上线前按什么阈值排雷？ | 12 项量化门禁、分片策略与回归清单 | `rebar3`/`mix`、`xref`、`{check_ssa, post_ssa_opt}` |

---

## 第 1 章 · 从 Erlang AST 到 Core Erlang：前端管线、`-unsafe` 门禁与 `v3_core` 规约

### 1.1 `compile.erl` 四段 32 遍骨架与多前端入口

`lib/compiler/src/compile.erl` 用条件组合子编排声明式 Pass 列表，由 `passes/2` 与 `select_passes/2`（`compile.erl:1527–1694`）按选项裁剪序列 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/compile.erl)。它向 BEAM 生态开放四类入口（`compile.erl:1556–1564`）：`.erl` 走 `parse_module` + `standard_passes/0`；Elixir 等经 `compile:forms/2` 投递 `.abstr` 走 `abstr_passes(non_verified_abstr)` 并默认补跑 `lint_module`；`.core` 经 `core_lint_module` 与 `sys_core_prepare` 汇入主干；`.S` 直入 `asm_passes/0`。为支持源码内 `-compile([...]).` 覆盖命令行选项，后段套以 `{delay, Passes}`（`compile.erl:1666–1675`），待 `compile_directives` 合并模块属性后再二次展开。

按默认 `.erl` 到 `.beam` 路径逐行清点 `compile.erl:1745–1906`，共执行 32 个顶层 Pass（将 `beam_ssa_opt` 替换为内部 45 子遍声明合计 76 个变换单元）：

```text
compile.erl 默认 32 顶层 Pass（OTP 29.2, compiler-10.0.9）
├─ 前端 AST（8） : parse_module -> transform_module -> lint_module -> beam_docs
│                  -> remove_doc_attributes -> compile_directives -> expand_records -> core
├─ Core 优化（4）: sys_core_fold -> sys_core_alias -> core_transforms -> sys_core_bsm
├─ SSA 生成（10）: core_to_ssa -> beam_ssa_bool -> beam_ssa_share -> beam_ssa_recv
│                  -> beam_ssa_bsm -> beam_ssa_opt(45子) -> beam_ssa_throw
│                  -> beam_ssa_pre_codegen -> beam_ssa_codegen -> beam_validator_strong
└─ ASM 落盘（10）: beam_a -> beam_block -> beam_jump -> beam_clean -> beam_trim
                   -> beam_flatten -> beam_z -> beam_validator_weak -> beam_asm -> save_binary
```

每道 IR 边界均配只读转储选项 [[22]](https://www.erlang.org/doc/apps/compiler/compile.html)：`-P` / `+dpp` 看宏展开，`-E` / `+dexp` 看记录展开，`+dcore` / `+dcopt` 看 Core 折叠，`+dssa` / `+dssaopt` 看 SSA 与类型/别名注解，`-S` / `+diffable` 看可 `diff` 汇编，`+to_dis` 核对落盘字节码。

![compile.erl 四段管线将源码降维为 32 个默认顶层 Pass](assets/06-compiler-pipeline-core-ssa/fig-02.svg)

### 1.2 `erl_lint` 与 OTP 29 `-unsafe` 静态安全门禁

OTP 28 加入拼写错误候选提示并收紧非法模式检查 [[25]](https://www.erlang.org/blog/highlights-otp-28/)；OTP 29 在 `lib/stdlib/src/erl_lint.erl` 新增旧式 `catch`、非短路 `and`/`or`、构造器合一匹配告警以及 `-unsafe` 静态门禁（`erl_lint.erl:985–986, 1356–1369, 1670–1718`），把 `erlang:list_to_atom/1`（见相邻篇 ERL-01）、`erlang:binary_to_term/1` 与弱密码原语的防控前移至编译期 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/erl_lint.erl)[[26]](https://www.erlang.org/blog/highlights-otp-29/)：

- **声明校验（`check_unsafe/2`）**：接受 `{F, A}`、`{F, A, possibly}`、`{F, A, Reason}`、通配 `{'_', '_'}` / `{F, '_'}` 及整模块 `-unsafe(module).`，并通过 `unsafe_fa/4` 核对函数存在于导出表或 BIF，拼错即报 `{bad_unsafe, {F, A}}`。
- **调用分级与 MFA 豁免**：默认开启 `{unsafe_function, true}`；`{possibly_unsafe_function, false}` 默认静默，可对公网接入服务开启 `+warn_possibly_unsafe_function` 并配合 `xref:analyze(S, unsafe_function_calls)` 跨应用扫描。`not_unsafe/2` 读取 `-compile([{nowarn_possibly_unsafe_function, MFAs}])` 实施单 MFA 精确豁免（OTP 29.2 自身的 `v3_core.erl:85`、`beam_ssa_opt.erl:42` 与 `beam_core_to_ssa.erl:65` 均采用此粒度）。

### 1.3 `v3_core` 降糖、严格生成器与 OTP 29 常量 Map 推导式

经 `beam_docs`、`compile_directives` 与 `expand_records`（展开传统记录；OTP 29 EEP 79 Native Records 保留独立 `#t_record{}` 与 `Recs` 块，见相邻篇 ERL-03）后，`lib/compiler/src/v3_core.erl` 产出 Core Erlang [[3]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/v3_core.erl)：

1. **多子句规约与 `-nifs` 标注**：多子句函数折叠为嵌套 `case` 树；`form/3`（`v3_core.erl:244–252`）记录 `-nifs([...])`，防止后端将 `erlang:nif_error(undef)` 存根误裁为必抛异常。
2. **OTP 28 严格生成器与 OTP 29 多值推导式**：`v3_core.erl:2293–2297` 将 `<:-`、`<:=` 解析为 `generate_strict`、`b_generate_strict`、`m_generate_strict`，由 `lc_tq1/5`（`v3_core.erl:1833–1854`）在失配时直接抛出 `{badmatch, BM}`，全严格场景省略整段跳过子句 [[25]](https://www.erlang.org/blog/highlights-otp-28/)；OTP 29 另补多值推导与推导内赋值（`compr_assign`） [[26]](https://www.erlang.org/blog/highlights-otp-29/)。
3. **OTP 29 常量 Map 推导式 `maps:from_keys/2` 优化**：`v3_core:mc_pairs/6`（`v3_core.erl:1771–1815`）检查 `#{K => Val || K <- Keys}` 的全部值表达式是否满足 `is_safe(ValExpr)`、`ValPre =:= []`、不依赖推导内绑定变量且经 `is_safe_same/2` 彼此等价。命中时跳过 `[{K, Val}]` 二元组列表与 `maps:from_list/1`，直接生成扁平键列表调用 `maps:from_keys(Keys, ValExpr)`。64-bit BEAM（8 B/词）下，每键由 5 词（2 词 Cons + 3 词二元组）降至 2 词（`calc/06.py`）：1,000 键临时堆从 5,000 词（39.1 KiB）降至 2,000 词（15.6 KiB），100,000 键从 500,000 词（3906.2 KiB）降至 200,000 词（1562.5 KiB），均省 60.0%。

### 1.4 Core 优化层与独立 Kernel Erlang 层的退场

Core 层默认运行 `sys_core_fold`（常量折叠、死分支裁剪与 `lists` 高阶函数内联）、`sys_core_alias`（复用匹配子项）、`core_transforms` 与 `sys_core_bsm` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/compile.erl)；显式 `inline` 才触发 `cerl_inline`。早年 R6B 引入的独立 Kernel Erlang 层（`v3_kernel` + `beam_kernel_to_ssa`）在核心优化迁入 SSA 后只剩额外整树拷贝 [[23]](https://www.erlang.org/blog/beam-compiler-history/)[[24]](https://www.erlang.org/blog/otp-22-highlights/)；OTP 29.2 将两遍合入单模块 `lib/compiler/src/beam_core_to_ssa.erl`，三步完成变量展平与模式匹配编译（位串展开上限 `?EXPAND_MAX_SIZE_SEGMENT = 1024`）、闭包提升与尾调用标注、以及直接产出 BEAM SSA 块图 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_core_to_ssa.erl)。

---

## 第 2 章 · BEAM SSA 中间表示与模块级类型格分析（`beam_ssa_type`）

### 2.1 BEAM SSA 数据结构与显式异常控制流不变量

OTP 22 之前，旧后端在扁平寄存器指令流上做局部扫描，寄存器反复覆写且缺汇合值合并 [[24]](https://www.erlang.org/blog/otp-22-highlights/)。BEAM SSA 将函数重构为 `#b_function{args, bs, cnt}` 基本块 CFG（`lib/compiler/src/beam_ssa.hrl:23–76`），每块 `#b_blk{is, last}` 含若干单赋值 `#b_set{dst, op, args}` 与一个终结器（`#b_ret{}`、`#b_br{}` 或 `#b_switch{}`），分支汇合处由块首 `phi` 合并版本（OTP 27 起 `cnt` 保证新变量永不与历史名冲突） [[5]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa.hrl)[[20]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/internal_doc/beam_ssa.md)。

异常控制流被提升为一等边（`internal_doc/beam_ssa.md`） [[20]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/internal_doc/beam_ssa.md)：`new_try_tag` 挂起异常标签并把失败边指向 `landingpad`；非尾调用紧跟 `succeeded:body`，裸调用失败边直指伪块 `?EXCEPTION_BLOCK = 1`（落盘改 `{f, 0}`，禁止任何 Pass 合并普通块进标签 1）；着陆块按 `0 -> 1 -> 2` 顺序用 `extract` 拆出 `class/reason/stack`，正常出口与着陆块各跑 `kill_try_tag`，未匹配异常经 `resume` 重抛。一旦受保护块被证恒不失败，着陆块仅剩 `new_try_tag` 前驱，`ssa_opt_try` 直接删除整套异常帧。

### 2.2 `beam_ssa_opt` 六阶段编排与 16 轮正反序固定点

`lib/compiler/src/beam_ssa_opt.erl` 先以 `isolate_nifs/1` 隔离 `-nifs` 存根，再在未设 `no_module_opt` 时经 `build_func_db/1` 构建调用图 `FuncDb`（`beam_ssa_opt.hrl:25–52` 的 `#func_info{}` 记录 `in`/`out`、`exported`/`on_load`、按 `{CallerId, CallDst}` 索引的 `arg_types` 及 `succ_types`） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_opt.erl)[[7]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_opt.hrl)。随后 `run_phases/3`（`beam_ssa_opt.erl:71–96, 247–322`）分六阶段调度 45 个子 Pass：

| 阶段 | 模式 | 子 Pass 数 | 核心子遍（`beam_ssa_opt.erl:247–322`） |
|---|---|---|---|
| 1. `prologue_passes` | `once` | 10 | `split_blocks`、`coalesce_phis`、`tail_phis`、`element`、`linearize`、`tuple_size`、`record`、`update_tuple`、`cse`、`live` |
| 2. `module_passes` | `module` | 2 | `ssa_opt_bc_size`、`ssa_opt_type_start`（模块签名 `signatures/3`） |
| 3. `repeated_passes` | `fixpoint`（≤16） | 13 | `live`、`is_between`、`ne`、`bs_create_bin`、`dead`、`cse`、`tail_phis`、`sink`、`tuple_size`、`merge_updates`、`record`、`try`、`type_continue` |
| 4. `early_epilogue_passes` | `once` | 5 | `type_finish`、`float`、`sw`、`no_reuse`、`deoptimize_update_tuple` |
| 5. `epilogue_module_passes` | `module` | 1 | `ssa_opt_alias`（OTP 29.2 仅此 1 遍） |
| 6. `late_epilogue_passes` | `once` | 14 | `live`、`bsm`、`bsm_shortcut`、`sink`、`blockify`、`redundant_br`、`merge_blocks`、`bs_ensure`、`try`、`get_tuple_element`、`tail_literals`、`trim_unreachable`、`unfold_literals`、`ranges` |

`fixpoint/6`（`beam_ssa_opt.erl:102–120`）按调用图后序与反序每轮翻转推进：调用者先跑向内推送窄实参，被调者先跑向外反哺窄返回值；`changed/5` 仅重排有变更的函数，空集即停，触及 `?MAX_REPETITIONS = 16` 封顶返回合法 SSA。`passes_1/2` 为每子遍自动生成 `no_<pass_name>` 诊断开关 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_opt.erl)。

![beam_ssa_opt 用六阶段交替固定点驱动 45 个子 Pass 收敛](assets/06-compiler-pipeline-core-ssa/fig-03.svg)

### 2.3 类型格、六大有限界常数与 128-bit 值域算术

`lib/compiler/src/beam_types.hrl` 定义顶为 `any`、底为 `none`、中间拆为互不相交子树（`#t_atom{}`、`#t_number{}` 下分浮点与整数、`#t_list{}`、`#t_tuple{}`、`#t_record{}` 与 `other` 含 fun/map/identifier/bitstring）及无重叠 `#t_union{}` 的代数格 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.hrl)。分支汇合做 `join`（最小上界），守卫测试做 `meet`（最大下界）。为保证单调性与收敛速度，OTP 29.2 钉死六道界常数：

1. **`?ATOM_SET_SIZE = 5`**（`beam_types.hrl:88`）：单个 `#t_atom{}` 最多精确记 5 个原子，第 6 个并入即拓宽为 `any`。
2. **`?TUPLE_ELEMENT_LIMIT = 12`**（`beam_types.hrl:156`）：仅追踪 1..12 号槽位，超 12 一律弃为 `any`；不按元素总数折叠，以免 `meet(槽1..6, 槽7..13)` 反向变宽破坏单调性。
3. **`?TUPLE_SET_LIMIT = 12`**（`beam_types.hrl:196`）：`record_set` 最多追踪 12 种 `{Arity, Tag}` 并集 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.erl)。
4. **`?MAX_TYPE_DEPTH = 4`**（`beam_types.hrl:197`）：嵌套超 4 层经 `limit_depth/2`（`beam_types.erl:905`）截断为 `any`。
5. **`?RETURN_LIMIT = 30`**（`beam_ssa_type.erl:59`）：单函数达 30 个 `#b_ret{}` 即静态开启 `limit_return`，在 `ust_limited/3`（`beam_ssa_type.erl:2029–2040`）统一折叠为单一宽泛返回类型，避免中途折叠震荡 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_type.erl)。
6. **`?NUM_BITS = 128`**（`beam_bounds.erl:46`）：按 Warren《Hacker's Delight》算术边界推导 128-bit 内精确整数区间，超界退回 `any` [[10]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_bounds.erl)。

![类型格六大有限界常数守住收敛速度并框定精度上界](assets/06-compiler-pipeline-core-ssa/fig-04.svg)

因 `beam_ssa_type:signatures/3`（`beam_ssa_type.erl:142–235`）工作表无外层步数封顶，递归算术依赖正确的拓宽规则。PR `#11566` 修复后的 `beam_call_types.erl:523–538` 严格限定加法半无限拓宽仅在 `is_integer(A), A >= 0, is_integer(C), C >= 0`（双侧非负）时生效；异号相加（如正累积量加负字面量）立刻落入 `mixed_arith_types/1` 一步收敛，终结 `#11534` 的千万级下界爬行 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_call_types.erl)[[30]](https://github.com/erlang/otp/pull/11566)。

### 2.4 从 `beam_ssa_type` 到 `Type` Chunk v4：喂给 BeamAsm JIT

`ssa_opt_type_finish` 与 `ssa_opt_ranges` 回写类型后，`beam_ssa_codegen` 生成 `var_info` 注解交验证器核验，再由 `beam_asm:build_file/9`（`beam_asm.erl:208–211`）写入 IFF `Type` 分块，头部带 32-bit 版本 `?BEAM_TYPES_VERSION = 4`（OTP 26 为 v2、OTP 27 为 v3、OTP 29 为 v4 以容纳 Native Records，旧块经 `convert_ext/2` 转换 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.erl)） [[19]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_asm.erl)。`beam_types:encode_ext/1`（`beam_types.erl:1850–1924`）按 16-bit 大端位掩码加可选 64-bit 下界/上界与 8-bit 位串单位编码：基础类型为 2 B，对齐位串 3 B，带完整上下界整数 18 B，最大 19 B。BeamAsm JIT（见相邻篇 ERL-08）据此裁去 60-bit 小整数 Bignum 慢路径、已知 Cons 标签检查与位串对齐分支；启用 `strip_types` 或 `+no_type_opt` 将抹除这项 JIT 收益 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/compile.erl)。

---

## 第 3 章 · 别名分析与破坏性更新安全边界（`beam_ssa_alias` 与 `beam_ssa_destructive_update`）

### 3.1 不可变语义下的两类高频堆分配代价

纯函数式值不可变性换来了无写屏障的分代复制 GC，却在两类热循环中放大拷贝流量与堆垃圾：

1. **循环二进制追加（Binary Append）**：反复执行 `Acc1 = <<Acc/binary, Chunk/binary>>` 时，按朴素不可变语义每步重拷贝已有前缀，追加 $`N`$ 块、每块 $`C`$ 字节的总写流量呈二次方增长：

$$
W_{\text{naive}}(N, C) = \sum_{k=1}^{N} k \cdot C = \frac{C \cdot N (N + 1)}{2}
$$

   反观底层可写缓冲几何倍增扩容（`bs_writable_binary` + `private_append`，初始容量 256 B，满时翻倍），累计写入流量维持线性 $`O(N \cdot C)`$。按 64 B/块测算（`calc/06.py`）：

| 追加次数 $`N`$（64 B/块） | 最终大小 | 朴素不可变写流量 | 翻倍写缓冲写流量 | 降幅（最终容量） |
|---|---|---|---|---|
| 100 次 | 6.2 KiB | 0.31 MiB | 0.014 MiB | 22.5x（8.0 KiB） |
| 1,000 次 | 62.5 KiB | 30.55 MiB | 0.123 MiB | 247.8x（64.0 KiB） |
| 10,000 次 | 625.0 KiB | 3052.06 MiB | 1.610 MiB | 1895.6x（1024.0 KiB） |

2. **循环元组 / 记录字段更新（`update_record`）**：OTP 26 统一用 `update_record` 承载记录字段更新与 `setelement/3`。单次拷贝 $`M`$ 元元组在 64-bit 堆上分配 $`M + 1`$ 词（1 词 Arity 头 + $`M`$ 词元素）；100,000 次循环下，8 元、16 元、32 元元组分别产生 900,000 词（6.87 MiB）、1,700,000 词（12.97 MiB）与 3,300,000 词（25.18 MiB）堆垃圾；原地覆盖目标槽位则为 0 词（0.00 MiB）。

在不违背语言不可变语义的前提下安全解锁这两项收益，构成了 OTP 26–28 研发全局别名分析 `beam_ssa_alias` 与破坏性更新 `beam_ssa_destructive_update` 的核心动力 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_alias.erl)[[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_destructive_update.erl)。

### 3.2 `beam_ssa_alias` 与 `beam_ssa_ss` 共享状态图

`beam_ssa_alias.erl` 位于 `beam_ssa_opt` 的 `epilogue_module_passes` 阶段，在类型定稿后运行，依托图数据库 `lib/compiler/src/beam_ssa_ss.erl` 为每个基本块追踪变量共享状态 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_alias.erl)[[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_ss.erl)：

- **三态顶点与提取/嵌入边**：顶点标注 `'unique' | 'aliased' | 'no_info'`（导出函数入参一律初始为 `aliased`，局部函数入参初始为 `no_info`；小整数、原子、PID、Port、Reference 归为 `plain` 不入图）。边标注 `{extract, hd | tl | Idx}`、`embed` 与 `{embed, Elem}`，使得解构唯一元组后只要旧元组变量死亡，提取出的子元素即可解除共享约束，避免误判假别名；OTP 28 的 PR `#8695` 据此使别名分析提速约一倍并减少保守回退 [[25]](https://www.erlang.org/blog/highlights-otp-28/)。
- **精确死亡集 `killsets/2` 与强制别名 `forced_aliasing/1`**：分析前按 CFG 后序逆向扫描算出每条指令的死亡变量集，最终直接贴出 `first_fragment_dies`（对 `bs_create_bin` 额外经 `bs_create_bin_var_in_segments/2` 确认首片段未复现于后续段参数）与 `source_dies`（对 `update_record`）注解；同时 `forced_aliasing/1`（`beam_ssa_alias.erl:1655–1710`）提前识别同一元组同索引被多次提取的情形并强制标为别名 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_alias.erl)。
- **独立 16 轮固定点与不收敛即放弃**：`beam_ssa_alias.erl:344–364` 说明，类型分析未收敛直接返回中间结果仍安全，但别名分析一旦把未传播完的 `aliased` 错判为 `unique` 将导致内存破坏。因此 `aa_fixpoint/4` 独立持有每函数最多 `?MAX_REPETITIONS = 16` 轮的 `run_count`：仅全部函数收敛时才写入注解，任一函数超限即整体返回原始 `StMap`。
- **自适应剪枝与深度熔断**：每块出口裁剪已死顶点时，`aa_blocks`（`beam_ssa_alias.erl:450–477`）基于约 80% 场景超半数节点存活的统计默认采用增量删除 `prune/3`（`del`），若剪枝后存活节点不足一半则自动切为重建 `prune_by_add/2`（`add`）。`beam_ssa_ss.erl:66–67` 另设硬上限 `?ARGS_DEPTH_LIMIT = 4` 与 `?SS_DEPTH_LIMIT = 30`，值链超深即抛 `throw:too_deep`，由外层捕获并无损放弃整模块别名改写 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_ss.erl)。

### 3.3 `beam_ssa_destructive_update` 三阶段协议与四重安全护栏

消费别名注解执行破坏性改写的 `lib/compiler/src/beam_ssa_destructive_update.erl` 按三阶段运行 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_destructive_update.erl)：

1. **Scan（`find_applicable_instructions/2`）**：筛出 `first_fragment_dies := true` 且首片段 `unique` 的 `bs_create_bin`（`append`），以及 `source_dies := true` 且源元组 `unique` 的 `update_record`。
2. **Initial-value-search（`find_initial_values/3`）**：沿数据流反追起源（提取深度上限 `?ELEMENT_DEPTH_LIMIT = 15`，超限抛 `too_deep`）。因空二进制 `<<>>` 与常量元组位于跨进程共享的只读字面量区（`LitT`），且带 `reuse` 的上游 `update_record` 不保证独占堆副本，本阶段登记将追到的字面量 `<<>>` 改为堆分配 `bs_writable_binary`（对齐单位 256）、字面量元组改为 `put_tuple`，并对上游 `reuse` 登记 `ForceCopy` 剥离。
3. **Patching（`patch_instructions/4`）**：替换初始字面量、剥离 `reuse`，将目标 `bs_create_bin` 改为 `private_append`（运行时走 `erts_bs_private_append_checked`）、将 `update_record` 改为 `inplace`（运行时走 `i_update_record_in_place` / BeamAsm `emit_update_record_in_place`）。

由此立起原地更新的四重护栏：共享状态图证明 `unique`、更新点源变量命中 `killset` 死亡、对象位于当前进程可写堆（剥离 `LitT`）、上游无 `reuse` 回流。

![别名分析与破坏性更新协作时序：起源漏追如何击穿字面量区](assets/06-compiler-pipeline-core-ssa/fig-05.svg)

![四重边界框定不可变语义下的破坏性更新安全区](assets/06-compiler-pipeline-core-ssa/fig-06.svg)

### 3.4 安全边界为何在 OTP 29.2 收紧

OTP 29.2 源码树仍保留 `beam_ssa_destructive_update.erl` 及 ERTS/BeamAsm 的 `inplace` 与 `private_append` 指令实现，但 `beam_ssa_opt.erl:290–295` 的 `epilogue_module_passes/1` 仅挂载 `ssa_opt_alias` 而移除了 `beam_ssa_destructive_update:opt/2`：

```erlang
%% lib/compiler/src/beam_ssa_opt.erl:290-295 (OTP 29.2)
epilogue_module_passes(Opts) ->
    Ps0 = [{ssa_opt_alias, fun({StMap, FuncDb}) -> beam_ssa_alias:opt(StMap, FuncDb) end}],
    passes_1(Ps0, Opts).
```

动因即 2026 年 12 月 9 日披露的 `CVE-2026-133560`（`GHSA-75q3-ppwc-2ghp`） [[27]](https://github.com/erlang/otp/security/advisories/GHSA-75q3-ppwc-2ghp)。`beam_ssa_alias` 乐观地将编译期字面量一律标为 `unique`，把字面量搬回进程堆的职责交给 `beam_ssa_destructive_update` 的 `fiv_track_value_in_fun/6`；但起源回溯漏掉了 `get_tl`、`hd/1`、`tl/1`、`element/2` 与 `map_get/2`，致使从常量容器取出的字面量未经堆重建仍被下发 `inplace` 或 `private_append`，引发跨进程污染或 `SIGSEGV`（退出码 139）。面对枚举完备性裂缝，OTP 29.2 选择将破坏性更新移出默认管线以守住跨进程内存隔离。

---

## 第 4 章 · 专项 SSA 优化、双重 `beam_validator` 与编译器可观测性

### 4.1 两大高回报专项 Pass：`beam_ssa_bsm` 与 `beam_ssa_recv`

位于 `beam_ssa_opt` 主循环前的两遍专项 Pass（`compile.erl:1845–1852`）直接决定协议解析与高并发 RPC 的延迟与吞吐。

#### 位语法匹配上下文复用（`beam_ssa_bsm.erl`）

协议解析循环递归切分 `<<Len:16, Payload:Len/binary, Rest/binary>>` 时，直译每步会为 `Rest` 分配 Sub-binary 并新建 Match Context（见相邻篇 ERL-02）。`beam_ssa_bsm` 全模块折叠连续匹配进同一上下文，通过 `accept_context_args` 让本地函数直接接收裸上下文寄存器零分配扫描，并在其后重跑一轮 `combine_matches`（`beam_ssa_bsm.erl:83–89`） [[16]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_bsm.erl)。一旦 `Rest` 逃逸至 `byte_size/1`、日志、外部函数或复合容器，复用即退化。开启 `+bin_opt_info` 后 `collect_opt_info/1`（`beam_ssa_bsm.erl:965–1024`）按行号输出命中与阻断原因：

| `+bin_opt_info` 常见阻断模式 | 底层触发原因 | 改写策略 |
|---|---|---|
| 匹配后把 `Rest` 传给 `byte_size/1` 或日志 | Match Context 不可泄露给通用函数 | 仅在结束分支访问或改打印已解包标量 |
| 尾部匹配子句间夹杂非二进制或守卫分支 | 无法静态证明上下文单调推进 | 合并纯二进制子句并对齐递归槽位 |
| 将 `Rest` 装入 `#state{buf = Rest}` 或返回外部 | 跨模块无法维持上下文生命周期 | 尾递归消费整批完整帧后再存半包切片 |
| 同局部函数混传普通 Binary 与匹配尾部 | 违背入口寄存器约定 | 拆出专用本地解析循环函数 |

#### 选择性接收零扫描标记（`beam_ssa_recv.erl`）

`gen_server:call/3` 构造唯一 `Ref = make_ref()` 或 `MRef = erlang:monitor(process, Pid)` 后等待匹配消息；若邮箱积压数万旧消息，队头扫描退化为 $`O(N)`$（见相邻篇 ERL-05）。`beam_ssa_recv`（`beam_ssa_recv.erl:44–89`）跨局部函数插入四条标记指令 [[17]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl)：先在 `monitor/2` 调用前用 `recv_marker_reserve` 锁住队尾游标，返回后再由 `recv_marker_bind` 绑定给 `MRef`，消除返回瞬间投递 `'DOWN'` 的竞态；且 `recv_marker_use`/`clear` 对非活跃标记静默无操作，使共享接收函数兼容多方调用。`+recv_opt_info`（`beam_ssa_recv.erl:871–932`）逐处报告 `used_receive_marker`、`matches_any_message` 或 `unoptimized_selective_receive`。

### 4.2 代码生成、汇编后优化与强弱双重 `beam_validator`

SSA 末段经 `beam_ssa_throw`、`beam_ssa_pre_codegen`（分配栈槽 `Y` 与瞬态 `X` 寄存器）与 `beam_ssa_codegen` 产出抽象汇编，随后穿过强弱两道验证器与七遍后优化：

- **`beam_validator_strong`（`compile.erl:1868`）**：`lib/compiler/src/beam_validator.erl` 模拟执行每函数，核验 `X`/`Y` 初始化、异常标签、栈深度 `numy` 与 `test_heap` 堆预留 [[18]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_validator.erl)。`strong` 级别要求严格子类型 `meet(Given, Required) =:= Given`，违背即抛 `Internal consistency check failed - please report this bug`。
- **七遍汇编后优化（`asm_passes/0`）**：`beam_a`、`beam_block`、`beam_jump`（含 `share/1` 共享等价尾部块）、`beam_clean`、`beam_trim`（提前释放顶部死 `Y` 槽）、`beam_flatten` 与 `beam_z`。
- **`beam_validator_weak`（`compile.erl:1898`）**：源码注释（`beam_validator.erl:1991–2027`）以两子句共享尾部为例——`bug({Tag, _, _} = Key)` 与 `bug({Tag, _} = Key)`（`Tag == a; Tag == b`）经 `beam_jump:share/1` 合并后，入口只能推断 `Key` 为元数至少 2、首槽 `a|b` 的元组，略宽于原局部类型。因 `strong` 已前置证明严格子类型，`weak` 级别放行 `meet(Given, Required) =/= none`，同时继续死守栈、寄存器与堆安全。最终 `beam_asm`（`beam_asm.erl:143–229`）组装 `AtU8`、`Code`、`ImpT`、`ExpT`、`LocT`、`FunT`、`LitT`、`Line`、`Recs`、`BDI` 与 `Type` Chunk v4 并写 MD5 落盘。

### 4.3 编译器可观测性工具箱与开关选型决策树

四类工具可将优化行为接入日常排障与 CI：`erlc +time` 输出 32 顶层 Pass 耗时与内存；`+bin_opt_info` 与 `+recv_opt_info` 逐行提示复用与标记命中；`+diffable`（`compile.erl:1891–1893`）剥离易变标签输出可 `diff` 的 `.S` 汇编；内嵌 `%ssa%` 断言（`{check_ssa, post_ssa_opt}`，`internal_doc/ssa_checks.md`）允许在函数注释中直接断言指令形态与 `result_type`（支持 `pass`/`fail`/`xfail`） [[21]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/internal_doc/ssa_checks.md)：

```erlang
%% 编译测试: compile:file(Mod, [{check_ssa, post_ssa_opt}])
t0() ->
%ssa% () when post_ssa_opt ->
%ssa%   _ = call(fun return_int/0) { result_type => {t_integer, {17, 17}} },
%ssa%   _ = call(fun return_tuple/0) {
%ssa%       result_type => {t_tuple, 2, true, #{1 => {t_integer, {1, 1}}, 2 => {t_integer, {2, 2}}}}
%ssa%   }.
    X = return_int(), Y = return_tuple(), {X, Y}.
```

![四大编译器诊断工具对照：从位语法逃逸到内嵌 SSA 断言](assets/06-compiler-pipeline-core-ssa/fig-08.svg)

定位慢编译、OOM 或优化退化时，沿下述决策树先以 `+time` 锁定根因 Pass，再优先升级补丁、分片拆模块或局部改写，避免把 `+no_ssa_opt` 固化为全局选项：

![编译慢、OOM 或优化回退的四步定位与开关决策树](assets/06-compiler-pipeline-core-ssa/fig-07.svg)

---

## 第 5 章 · 典型故障与公开事故：字面量污染、验证器指数退化与值域发散

以下三起公开事故均取自 Erlang/OTP 官方安全公告与 GitHub Issue 一手记录，覆盖破坏性更新越界、自动生成代码验证器指数退化与值域分析发散；末节以明确声明的示意算例量化大生成路由模块编译膨胀与分片并行收益。

### 5.1 【公开事故】Erlang/OTP Compiler 破坏性更新误改共享字面量致数据污染与 `SIGSEGV`（`CVE-2026-133560`，2026）

- **现象与一手证据**：2026 年 12 月 9 日，Erlang/OTP 发布高危公告 `GHSA-75q3-ppwc-2ghp`（`CVE-2026-133560`），影响 OTP 26.0（`compiler-8.3`）至 OTP 27.3.4.20、OTP 28.5.0.9 与 OTP 29.1.x [[27]](https://github.com/erlang/otp/security/advisories/GHSA-75q3-ppwc-2ghp)。合法纯 Erlang/Elixir 代码在 OTP 27.0+ 下会将记录/元组更新（`R#r{...}`、`setelement/3`、`put_elem/3`）编为 `update_record` `inplace` 原地篡改共享字面量，导致全节点进程读到被污染常量直至模块重载或 Purge；在 OTP 26.0+ 下源自字面量 `<<>>` 的二进制追加编为 `private_append` 后触发 `SIGSEGV`（退出码 139）致整节点崩溃。
- **机制根因与修复**：`beam_ssa_alias` 将字面量乐观标为 `unique`，依赖 `beam_ssa_destructive_update`（OTP 26 为 `beam_ssa_private_append`）的 `fiv_track_value_in_fun/6` 回溯改写为堆分配；当字面量经 `get_tl`/`hd/1`/`tl/1`/`element/2`/`map_get/2` 间接取出时回溯中断却照发破坏性指令。OTP 27.3.4.21（`compiler-8.6.1.9`）、OTP 28.5.0.10（`compiler-9.0.6.5`）与 OTP 29.2（`compiler-10.0.9`）从管线移除该 Pass（旧版临时规避加 `+no_ssa_opt_destructive_update`）；因缺陷固化在 `.beam` 字节码中，升级后需全量重编应用及全部依赖。

### 5.2 【公开事故】PureScript-on-BEAM（`purerl`）深嵌套模式匹配触发 `beam_validator` $`O(2^n)`$ 编译时间爆炸（`erlang/otp#5915`，2022）

- **现象与一手证据**：2022 年 4 月 20 日，`purerl 0.0.15` 为含 30 个无参构造器的 PureScript ADT 派生 `Generic` 实例，生成 30 层右嵌套二元组匹配 `{inr, {inr, ..., {inl, _}}}` [[28]](https://github.com/erlang/otp/issues/5915)。在 OTP 24.2.1 上逐层放开，耗时压在 `beam_validator_strong` 与 `beam_validator_weak` 上呈指数倍增：

| 嵌套深度 $`n`$ | `beam_validator_strong` | `beam_validator_weak` | 两遍合计 | 较上一层倍数 |
|---|---|---|---|---|
| 23 层 | 4 s | 5 s | 9 s | 基线 |
| 24 层 | 9 s | 9 s | 18 s | 2.00x |
| 25 层 | 20 s | 19 s | 39 s | 2.17x |
| 30 层（按 2.08x/层外推） | — | — | 约 1,518 s（25.3 min） | 较 25 层 38.9x |

- **机制根因与修复**：`beam_types:meet/2` 对深层嵌套元组做递归交集触发 $`O(2^n)`$ 重复计算；次日 PR `#5920`（`OTP-18066`）优化元组 `meet/2` 并于 OTP 24.3.4 合入，同类生成文件回落至亚秒级。

### 5.3 【公开事故】Gleam 模糊测试触发 `beam_ssa_type` 值域收敛退化致 10 行递归编译耗时约 190 秒（`erlang/otp#11534`，2026）

- **现象与一手证据**：2026 年 8 月 26 日，Gleam 差分模糊测试触发 `erlang/otp#11534`：10 行纯 Erlang 递归模块（`f(N, Acc)` 内计算 `Acc + -60`，入口 `f(11, 1044442454)`）在 OTP 29.0.5 编译耗时约 190 秒 [[29]](https://github.com/erlang/otp/issues/11534)。统一初值 `100_000_000` 后，OTP 26.2.5.21（15.3 s）、27.3.4.16（16.3 s）、28.5.0.5（16.1 s）、29.0.5（15.7 s）与 `master`（24.5 s）全线复现，加 `+no_type_opt` 即瞬时完成。
- **机制根因与修复**：修复前 `beam_call_types.erl` 仅检查左操作数非负（`A >= 0`），导致正初值加 `-60` 每轮仅左移下界 60，无步数上限的 `signatures/3` 工作表被迫迭代 $`K = \lfloor 1{,}044{,}442{,}454 / 60 \rfloor + 1 = 17{,}407{,}375`$ 步（均耗 10.91 us/步；初值 `100,000,000` 时为 1,666,667 步、9.42 us/步）。PR `#11566`（提交 `6450870`，`OTP-20365`）删除异号分支，要求双侧非负才保留半无限区间，异号相加转入 `mixed_arith_types/1` 一步收敛 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_call_types.erl)[[30]](https://github.com/erlang/otp/pull/11566)。

### 5.4 【示意】自动生成大路由模块编译膨胀与循环更新堆拷贝对照算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，由 `calc/06.py` 复算生成）。某 API 网关脚本从 IDL 生成单文件静态路由，全部 $`C`$ 条规则平铺在单函数中（每子句约 18 个 SSA 块），构建机为 8 核 / 2 GiB 容器。随 $`C`$ 增长，SSA CFG、活跃集与验证器状态表超线性膨胀（算例取耗时项 $`C^{1.45}`$ 与二次方堆项）：

| 单函数子句数 $`C`$ | 展开 SSA 块数 | 编译进程峰值堆 | 默认全量优化耗时 | 加 `+no_ssa_opt` 耗时 |
|---|---|---|---|---|
| 500 子句 | 9,000 块 | 84.0 MiB | 2.85 s | 0.41 s |
| 2,000 子句 | 36,000 块 | 264.0 MiB | 20.47 s | 1.97 s |
| 8,000 子句 | 144,000 块 | 1614.0 MiB | 149.69 s | 9.65 s |

8,000 子句单核编译耗时 149.69 秒、峰值堆达 1614.0 MiB，在 2 GiB 容器易触发 OOM；全局 `+no_ssa_opt` 虽缩至 9.65 秒，却令全仓丧失跨函数类型推理、`Type` Chunk v4 与位语法优化。将 8,000 条规则按前缀哈希拆为 16 个各 500 子句的子模块，在 8 核上分 2 波并行编译：墙钟耗时降至 $`2 \times 2.85 = 5.69\text{ s}`$（提速 26.3 倍），单核峰值堆降至 84.0 MiB（下降 19.2 倍），且完整保留全量 SSA 与 JIT 优化。

![大生成模块分片与循环原地更新的编译/内存双维对比](assets/06-compiler-pipeline-core-ssa/fig-09.svg)

---

## 第 6 章 · Runbook：编译器升级、大模块构建与优化诊断排雷清单

- [ ] **核验全量制品已用 OTP 29.2+ 补丁重编（封堵 `CVE-2026-133560`）**：抽检线上 `.beam` 的 `beam_lib:chunks(Beam, [compile_info])` `version`，确认达到 `compiler-10.0.9`（OTP 29.2）、`compiler-9.0.6.5`（OTP 28.5.0.10）或 `compiler-8.6.1.9`（OTP 27.3.4.21），连同全部依赖一并重编。
- [ ] **CI 启用 `-unsafe` 告警与 `xref` 门禁**：保留默认 `unsafe_function` 与 `warnings_as_errors`；对公网接入服务追加 `+warn_possibly_unsafe_function` 与 `xref:analyze(S, unsafe_function_calls)`，受控内部调用仅按 MFA 粒度 `-compile([{nowarn_possibly_unsafe_function, {M, F, A}}]).` 豁免。
- [ ] **以 `erlc +time` 建立慢编译 Pass 耗时基线**：单模块超 5 秒时跑 `erlc +time Mod.erl`；若 `beam_ssa_type` 或 `beam_validator_*` 占比超 50%，优先对照 `#11534` 与 `#5915` 核查 OTP 补丁。
- [ ] **给自动生成代码设单函数子句与嵌套上限**：路由表、IDL 及 Elixir/Gleam/`purerl` 生成代码纳入 CI 门禁——单函数子句 ≤ 500、元组嵌套 ≤ 12 层（对齐 `?TUPLE_ELEMENT_LIMIT`/`?TUPLE_SET_LIMIT`），超限即分片拆模块。
- [ ] **审计构建配置杜绝全局禁优化与去类型块**：核查 `rebar.config`、`mix.exs` 与 `ERL_COMPILER_OPTIONS`，排除全局 `+no_ssa_opt`、`+no_type_opt`、`+no_bsm_opt` 与 `+strip_types`。
- [ ] **验证热路径 `.beam` 携带有效 `Type` Chunk v4**：对核心模块执行 `beam_lib:chunks(Beam, ["Type"])`，确认头部版本为 4 且条目数 > 0；为 0 时排查 `strip_types` 或顶层 `load_nif/2`。
- [ ] **对协议解析模块定向跑 `+bin_opt_info`**：审查每条 `SUB BINARY WAS CREATED`，将传给日志、通用 BIF 或状态元组的尾部引用移出匹配循环。
- [ ] **对高吞吐 RPC / `gen_server` 定向跑 `+recv_opt_info`**：确认 `make_ref/0` 与 `monitor/2` 等待块全部命中 `reference used to mark a message queue position`，逐条排查 `unoptimized_selective_receive`。
- [ ] **底层库接入 `{check_ssa, post_ssa_opt}` 内嵌 `%ssa%` 断言**：为编解码器与数值热循环锁定期望的 `result_type` 与指令形态，防止升级或重构回退。
- [ ] **跨 OTP 主版本升级前用 `+diffable` 比对热函数汇编**：对新旧 `erlc +diffable` 输出的 `.S` 执行 `diff -u`，核查循环内有无新增 `test_heap`、冗余类型分支或尾调用退化。
- [ ] **采用 OTP 28/29 推导式新特性**：常量集合映射改写为 `#{K => true || K <- Keys}` 命中 `maps:from_keys/2` 省 60.0% 临时堆；禁止静默跳脏数据的推导式改用严格生成器 `<:-`/`<:=`。
- [ ] **遇 `beam_validator` 内部一致性报错留存最小复现**：不以 `+no_postopt` 绕过后直接上线，保留最小源码、`+dssaopt` 与 `-S` 转储定位 Pass 并升级官方补丁。

---

## 延伸阅读

- 本书相邻篇：[ERL-01 Eterm 位标记与 Atom 表](./01-eterm-tagging-box-atoms.md)、[ERL-02 Binary 四种内部表示与 Sub-binary](./02-binaries-subbin-refc-bitstrings.md)、[ERL-03 Tuple、Map 与 OTP 29 Native Records](./03-tuples-lists-maps-records.md)、[ERL-05 信号双队列与选择性接收优化](./05-signals-mailbox-priority-receive.md)、[ERL-07 BEAM 寄存器虚拟机与模块加载器](./07-beam-isa-loader-registers.md)、[ERL-08 BeamAsm 原生 JIT](./08-beamasm-jit-x86-arm64.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Go 编译器 SSA 与逃逸分析）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（MIR 借用检查与编译期别名证明）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（CPython 字节码特化与分层优化器）。

---

## 参考文献

[1] Erlang/OTP Team. `lib/compiler/src/compile.erl` — Compiler Pass Orchestration (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/compile.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/compile.erl)

[2] Erlang/OTP Team. `lib/stdlib/src/erl_lint.erl` — Static Linting & `-unsafe` Check (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/erl_lint.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/erl_lint.erl)

[3] Erlang/OTP Team. `lib/compiler/src/v3_core.erl` — AST to Core Erlang & `maps:from_keys/2` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/v3_core.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/v3_core.erl)

[4] Erlang/OTP Team. `lib/compiler/src/beam_core_to_ssa.erl` — Core Erlang to BEAM SSA (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_core_to_ssa.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_core_to_ssa.erl)

[5] Erlang/OTP Team. `lib/compiler/src/beam_ssa.hrl` — BEAM SSA Records & `?EXCEPTION_BLOCK` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa.hrl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa.hrl)

[6] Erlang/OTP Team. `lib/compiler/src/beam_ssa_opt.erl` — Six-Phase SSA Optimizer (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_opt.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_opt.erl)

[7] Erlang/OTP Team. `lib/compiler/src/beam_ssa_opt.hrl` — `#func_info` & `#opt_st` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_opt.hrl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_opt.hrl)

[8] Erlang/OTP Team. `lib/compiler/src/beam_types.hrl` — Type Lattice & `?BEAM_TYPES_VERSION = 4` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.hrl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.hrl)

[9] Erlang/OTP Team. `lib/compiler/src/beam_types.erl` — Lattice Ops & `Type` Chunk Codec (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_types.erl)

[10] Erlang/OTP Team. `lib/compiler/src/beam_bounds.erl` — 128-bit Integer Range Bounds (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_bounds.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_bounds.erl)

[11] Erlang/OTP Team. `lib/compiler/src/beam_call_types.erl` — BIF Types & Range Widening (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_call_types.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_call_types.erl)

[12] Erlang/OTP Team. `lib/compiler/src/beam_ssa_type.erl` — Signatures Worklist & `?RETURN_LIMIT` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_type.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_type.erl)

[13] Erlang/OTP Team. `lib/compiler/src/beam_ssa_alias.erl` — Alias Analysis & Killsets (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_alias.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_alias.erl)

[14] Erlang/OTP Team. `lib/compiler/src/beam_ssa_ss.erl` — Sharing State Graph & Depth Caps (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_ss.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_ss.erl)

[15] Erlang/OTP Team. `lib/compiler/src/beam_ssa_destructive_update.erl` — Destructive Update Pass (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_destructive_update.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_destructive_update.erl)

[16] Erlang/OTP Team. `lib/compiler/src/beam_ssa_bsm.erl` — Binary Match Reuse & `+bin_opt_info` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_bsm.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_bsm.erl)

[17] Erlang/OTP Team. `lib/compiler/src/beam_ssa_recv.erl` — Selective Receive & `+recv_opt_info` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_ssa_recv.erl)

[18] Erlang/OTP Team. `lib/compiler/src/beam_validator.erl` — Strong & Weak Bytecode Verifier (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_validator.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_validator.erl)

[19] Erlang/OTP Team. `lib/compiler/src/beam_asm.erl` — BEAM IFF Assembly & `Type` Chunk (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_asm.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/src/beam_asm.erl)

[20] Erlang/OTP Team. `lib/compiler/internal_doc/beam_ssa.md` — BEAM SSA Invariants (OTP 29.2, 2023–2025) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/internal_doc/beam_ssa.md](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/internal_doc/beam_ssa.md)

[21] Erlang/OTP Team. `lib/compiler/internal_doc/ssa_checks.md` — Embedded `%ssa%` Checks (OTP 29.2, 2025) [https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/internal_doc/ssa_checks.md](https://github.com/erlang/otp/blob/OTP-29.2/lib/compiler/internal_doc/ssa_checks.md)

[22] Erlang/OTP Team. `compile` Reference Manual — OTP 29.2 (`compiler 10.0.9`) (2026) [https://www.erlang.org/doc/apps/compiler/compile.html](https://www.erlang.org/doc/apps/compiler/compile.html)

[23] Björn Gustavsson (Erlang/OTP Team). A Brief History of the BEAM Compiler (2018) [https://www.erlang.org/blog/beam-compiler-history/](https://www.erlang.org/blog/beam-compiler-history/)

[24] Lukas Larsson (Erlang/OTP Team). OTP 22 Highlights — BEAM SSA Rewrite (2019) [https://www.erlang.org/blog/otp-22-highlights/](https://www.erlang.org/blog/otp-22-highlights/)

[25] Isabell Huang (Erlang/OTP Team). Erlang/OTP 28 Highlights — Strict Generators & Alias Analysis (2025) [https://www.erlang.org/blog/highlights-otp-28/](https://www.erlang.org/blog/highlights-otp-28/)

[26] Björn Gustavsson (Erlang/OTP Team). Erlang/OTP 29 Highlights — `-unsafe` & Map Comprehensions (2026) [https://www.erlang.org/blog/highlights-otp-29/](https://www.erlang.org/blog/highlights-otp-29/)

[27] Erlang/OTP Advisory `GHSA-75q3-ppwc-2ghp` (`CVE-2026-133560`). Destructive update pass updates literals in place (2026) [https://github.com/erlang/otp/security/advisories/GHSA-75q3-ppwc-2ghp](https://github.com/erlang/otp/security/advisories/GHSA-75q3-ppwc-2ghp)

[28] Erlang/OTP Issue #5915. `O(2^n)` perf on `beam_validator_strong` and `beam_validator_weak` (`purerl`) (2022) [https://github.com/erlang/otp/issues/5915](https://github.com/erlang/otp/issues/5915)

[29] Erlang/OTP Issue #11534. `beam_ssa_type` signatures pass fails to converge quickly for `Acc + NegativeLiteral` (2026) [https://github.com/erlang/otp/issues/11534](https://github.com/erlang/otp/issues/11534)

[30] Björn Gustavsson / Erlang/OTP PR #11566. Ensure quick convergence in value range analysis (`OTP-20365`) (2026) [https://github.com/erlang/otp/pull/11566](https://github.com/erlang/otp/pull/11566)

---

上一篇：[ERL-05｜值、进程与邮箱｜异步信号队列、选择性接收优化与 EEP 76 优先消息](./05-signals-mailbox-priority-receive.md) · [目录](./README.md) · 下一篇：[ERL-07｜编译与 BeamAsm JIT｜BEAM 寄存器虚拟机、X/Y/F 寄存器与模块加载器](./07-beam-isa-loader-registers.md)
