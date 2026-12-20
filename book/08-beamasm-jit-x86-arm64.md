# ERL-08｜编译与 BeamAsm JIT｜BeamAsm 原生 JIT：从解释器到 AsmJit 模板编译（OTP 24–29）

> **一句话**：BeamAsm 放弃了多层追踪优化与解释/原生混合模式，在模块加载期经由 AsmJit 将每条 BEAM 指令直接翻译为手写机器码模板，配合 93–95 个全局共享片段、版本化 `Type` Chunk 特化与 W^X 双映射热补丁，在不破坏软实时抢占、热升级与可观测性的前提下移除了纯解释分派成本。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2（ERTS 17.1.3）中 BeamAsm 的架构取舍、x86-64/ARM64 寄存器约定、原生栈与 C 边界切换、ARM64 分支寻址与 Veneer 跳板、`Type` Chunk v4 特化、`RegisterCache` 块内缓存、OTP 29 小端位串折叠、W^X 双映射（`+JMsingle`）及 `+JPperf`/GDB 剖析拆到源码行级，帮助定位「`RLIMIT_FSIZE`/SELinux 阻断启动」「单架构 JIT 漏洞隔离与回退」「`+JPperf` 栈与 `/tmp` 膨胀」「ARM64 超大模块加载中止」四类生产问题。
>
> 使用方式：可顺读建立从 `.beam` 加载到原生码执行与剖析的心智模型，也可直接查末节 Runbook 核验上线基线。源码核对于 `OTP-29.2`，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（全量模板编译击败 HiPE 与 LLVM）**：直接线程化解释器（`Goto(*I)`）在紧凑整数与位串循环中，47.8%–75.9% 的周期耗在取指解包与间接分支误预测 [[20]](https://www.erlang.org/blog/the-road-to-the-jit/)。历经 HiPE 跨界开销高与三轮 LLVM Tracing JIT 编译过慢后，OTP 24 转向 AsmJit 加载期全量单指令翻译，并借 93 个（x86-64）或 95 个（ARM64）全局共享片段把代码膨胀从 2.00x 压回 1.10x [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)[[18]](https://www.erlang.org/blog/a-first-look-at-the-jit/)。
- **结论 2（双架构寄存器与分支分化）**：两套后端均把 VM 核心指针锁进 callee-save 寄存器实现调用 C 零溢出。x86-64 将 Erlang 栈置于 `rsp` 借硬件 `call`/`ret`，X 寄存器留内存配 20 槽 `RegisterCache`；ARM64 将 OS 栈留 `sp`、Erlang 栈放 `x20`，常驻 6 个硬件 X 与 8 个 F 寄存器，配 `disp32K`/`disp1MB`/`disp128MB` Veneer 跳板。
- **结论 3（`Type` Chunk v4 与 OTP 29 小端折叠持续提速）**：版本化 `Type` Chunk（v4 含 Native Record）把元组判定缩减 40.0%、守卫 `<` 缩减 63.6%、不溢出 `i_plus` 缩减 70.0% [[21]](https://www.erlang.org/blog/type-based-optimizations-in-the-jit/)；OTP 29（`OTP-19747` / PR `#10126`）补齐小端多段逆序折叠，三段 64-bit 写入压至单次落盘（-66.7%） [[25]](https://github.com/erlang/otp/pull/10126)。
- **结论 4（W^X 双映射与 `+JPperf` 的隐性系统成本）**：默认 `kUseDualMapping` 按 32 MiB 块映射共享 `memfd` 的 `RX`/`RW` 双视图，配 8/12 B 序言实现单指令热补丁。但 `RLIMIT_FSIZE < 64 MiB` 触发 `SIGXFSZ` 无声中止 [[28]](https://github.com/erlang/otp/issues/11661)；`+JPperf true` 退化为单映射 RWX、令 `S_RESERVED` 从 4 词翻倍至 8 词，且 `jit.dump`（59.65 MiB 起）只追加不随 Purge 缩容。
- **结论 5（单架构缺陷可由 `emu` 立即绕过）**：2026 年 `CVE-2026-115747`（ARM64 缓存）与 `CVE-2026-125415`（x86-64 位串跳过）均仅影响单一后端，OTP 29.2 已封堵，`erl -emu_flavor emu` 可即刻绕过 [[26]](https://github.com/erlang/otp/security/advisories/GHSA-x527-4ww5-wwr5)[[27]](https://github.com/erlang/otp/security/advisories/GHSA-w529-g9cj-9xcv)。

![BEAM 执行引擎四代演进：全量模板编译胜出](assets/08-beamasm-jit-x86-arm64/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为什么放弃 HiPE 与 LLVM 改做模板编译？ | 直接线程化分派、AsmJit、`BeamGlobalAssembler` | `system_info(emu_flavor)`、`+JDdump` |
| 第 2 章 | 双架构生成码有何差异？超大模块为何在 ARM64 中止？ | 静态寄存器、`emit_enter_runtime`、ARM64 Veneer | `erl +JDdump true`、`objdump` |
| 第 3 章 | 类型特化、块内缓存与小端折叠如何协同提速？ | `Type` Chunk v4、`RegisterCache`、逆序累加器 | `erlc -S`、`+JDdump true` |
| 第 4 章 | W^X 如何热打断点？`+JPperf` 有何隐性成本？ | `kUseDualMapping`、`erts_asm_bp_enable`、`jit.dump` | `perf record -k mono`、`gdb` |
| 第 5 章 | 双架构 CVE 与 `memfd` 启动崩溃如何触发与隔离？ | `CVE-2026-115747`/`125415`、`#11661` + 千模块算例 | `strace`、`ulimit -f`、`-emu_flavor emu` |
| 第 6 章 | 上线 BeamAsm 与生产火焰图按什么阈值排雷？ | 12 项量化核查与应急回退基线 | `system_info`、`audit2why` |

---

## 第 1 章 · 为什么放弃 HiPE 与 LLVM：BeamAsm 模板 JIT 的四条架构红线

### 1.1 从 JAM/BEAM/C、HiPE 到三轮 LLVM Tracing JIT 的工程取舍

BeamAsm 选择「加载期单指令极简翻译」，源于 BEAM 历史上三次重型原生化路线的实战教训 [[20]](https://www.erlang.org/blog/the-road-to-the-jit/)：

1. **JAM 与 BEAM/C（1989–1998）**：1989 年栈式虚拟机 JAM 较初代 Prolog 解释器提速 70 倍仍不够快，随后 Bogumil Hausman 提出 TEAM 与 BEAM。早期 BEAM 经转译 C 再调 GCC 生成原生码（BEAM/C），但 C 固定兆字节栈与 Erlang 每进程轻量堆栈冲突，编译慢且难支持热升级，OTP R4 移除了 BEAM/C。
2. **HiPE（OTP R8–23）**：乌普萨拉大学用 Erlang 自举的离线原生编译器，纯顺序数值循环提速明显，但因离线编译慢导致线上常只编部分模块，解释器与 HiPE 之间频繁模式切换（Mode Switch）吞噬收益；加之电信集群热点多在消息拷贝、ETS 与 GC，且独立后端双份维护沉重，最终于 OTP 24 移除。
3. **三轮 LLVM Tracing JIT（2015–2019）**：OTP 团队与 RISE/SICS 合作做了三代 LLVM 追踪 JIT 原型，在多阶段负载（如编译器多遍 Pass）上暴露结构性矛盾：追踪录制耗时、LLVM 编译过慢，热路径编完时执行早已切入下一遍 [[20]](https://www.erlang.org/blog/the-road-to-the-jit/)。

2020 年 1 月，Lukas Larsson 反向试验「零追踪、零 LLVM、加载期逐指令直译」原型，仅省去拆包与分派就提速约 2 倍 [[20]](https://www.erlang.org/blog/the-road-to-the-jit/)。团队随之确立四条红线 [[18]](https://www.erlang.org/blog/a-first-look-at-the-jit/)：全模块一律编译为原生码（消除模式切换与去优化）；指令间仅经 BEAM 寄存器传值（复用 SSA 分配，GC/热升级几乎零改动）；加载期线性单指令翻译（免预热）；借内嵌 C++17 库 AsmJit（OTP 29.2 锁在 `5fe1940275d0`）手写模板把操作数偏移与标签直接烧录进机器码。排除 AsmJit 本身，整套 BeamAsm 体量与解释器相当 [[18]](https://www.erlang.org/blog/a-first-look-at-the-jit/)。

![四类 BEAM 执行引擎对照：简单模板换来低开销](assets/08-beamasm-jit-x86-arm64/fig-02.svg)

### 1.2 解释器直接线程化分派的微架构成本模型

传统解释器在 `emu/beam_emu.c` 已用直接线程化分派（`Goto(Rel) -> goto *((void *)BeamCodeAddr(Rel))`）省去 `switch` 边界检查，但在现代 14–19 级深流水线 CPU 上仍受制于两道硬墙：

1. **间接分支误预测**：高频 BEAM 指令（`move`、`is_tuple`、`get_tuple_element`）末尾各自只有一处物理 `jmp [reg]` 站点，但后继指令组合多达数十种，导致 BTB/ITTAGE 误预测率常落于 15%–35%，每次冲刷流水线罚 15–18 周期。
2. **指令拆包与超指令膨胀**：解释器每次需加载指令词并移位掩码解包操作数，迫使 `emu/ops.tab` 维护 330 条融合规则（单 `is_nonempty_list` 就衍生 8 种特化超指令 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)）。

设有效计算耗时 $`c_{\text{work}}`$，解释器取指解包 $`c_{\text{disp}} = 7`$ 周期，误预测率 $`p_{\text{miss}}`$，惩罚 $`c_{\text{pen}} = 16`$ 周期：

$$
c_{\text{emu}} = c_{\text{work}} + c_{\text{disp}} + p_{\text{miss}} \cdot c_{\text{pen}}
$$

BeamAsm 将指令平铺为连续原生码，顺序执行零分派，条件跳转为直接相对分支且独立占 BTB 槽位。复算四类负载如下：

| 负载形态 | 解释器有效计算（周期） | 误预测率 | 解释器总周期（分派占比） | BeamAsm 周期 | 理论加速比 |
|---|---|---|---|---|---|
| 紧凑整数与守卫循环 | 4.00 | 35% | 16.60（75.9%） | 3.00 | 5.53x |
| 二进制位串热循环 | 10.00 | 30% | 21.80（54.1%） | 6.00 | 3.63x |
| 常规 RPC / 协议解析 | 12.00 | 25% | 23.00（47.8%） | 9.50 | 2.42x |
| ETS 拷贝 / 重 BIF 主导 | 45.00 | 15% | 54.40（17.3%） | 43.00 | 1.27x |

该区间与 `BeamAsm.md` FAQ 给出的「无差别到最高 4 倍加速」实测范围一致 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)：热点落在 C 实现的 ETS/NIF 时提速约 1.2x–1.3x；纯 Erlang 协议解析与编解码循环则可兑现 2.4x–4x 提速。

### 1.3 加载期管线、`codegen()` 与全局共享片段压缩代码体积

BeamAsm 复用 `beam_file.c` 解析前端，将 `ops.tab` 规则从解释器 330 条精简为 235 条（x86-64，-28.8%）与 250 条（ARM64，-24.2%）。加载管线由 `asm_load.c` 与 `beam_jit_common.cpp` 分五步串联 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.cpp)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/asm_load.c)：

```text
.beam IFF 流 -> 1. beam_load_prepare_emit() 创建 BeamModuleAssembler 与 Label/覆盖率表
             -> 2. beam_load_emit_op() -> beamasm_emit() 分发至 instr_*.cpp 生成 AsmJit 字节流
             -> 3. beam_load_finish_emit() 嵌入 line/str .rodata -> beamasm_codegen() 展平重定位
             -> 4. RW 镜像页打补丁：patchLiteral / patchStrings / finish_line_table -> seal
             -> 5. beam_load_finalize_code() 写 import/lambda/catch -> flush_icache -> 注册元数据
```

其中 `BeamAssemblerCommon::codegen()`（`beam_jit_common.cpp:92–134`）展示出重定位与双视图写入的精确分离：

```cpp
/* erts/emulator/beam/jit/beam_jit_common.cpp:92-134 (OTP 29.2) */
err = code.flatten();
ERTS_ASSERT(err == Error::kOk && "Could not flatten code");
err = code.resolve_cross_section_fixups();
ERTS_ASSERT(err == Error::kOk && !code.has_unresolved_fixups() &&
            "Could not resolve all labels");
...
err = allocator->alloc(out, code.code_size() + 16);
*executable_ptr = span.rx();
*writable_ptr = span.rw();
VirtMem::protect_jit_memory(VirtMem::ProtectJitAccess::kReadWrite);
code.relocate_to_base((uint64_t)*executable_ptr);
code.copy_flattened_data(*writable_ptr, code.code_size(),
                         CopySectionFlags::kPadSectionBuffer);
```

若 `allocator->alloc` 遭遇 `Error::kTooManyHandles`，源码直接报 `"out of file descriptors"`；重定位基准取执行地址 `span.rx()`，而字节流拷贝写入镜像地址 `span.rw()`。

为压低早期原型 2.00x 代码膨胀，OTP 29.2 通过三招把体积压至约 1.10x（50 MiB 解释器代码从 100.0 MiB 降至 55.0 MiB）：启动时 `BeamGlobalAssembler` 全局只编一次慢路径（x86-64 93 个、ARM64 95 个，含 `garbage_collect`、`plus_body_shared`、`i_test_yield_shared`、`export_trampoline`），模块经末尾 `_dispatchTable` 共享跳转；`lateInit()` 启用 `kOptimizeForSize | kOptimizedAlign`；`beam_jit_main.cpp:300–308` 静态断言 `Process` 7 个热字段偏移 < 128 B，x86-64 让 `rbx` 指向 `x_reg_array.d`（断言 `x_reg_offset <= 128`），确保 `aux_regs` 与 `X0`–`X15` 走 1 B 短位移 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_main.cpp)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp)。

---

## 第 2 章 · x86-64 与 ARM64 寄存器约定、原生栈帧与 C 运行时边界切换

### 2.1 双架构静态寄存器分配与平台 ABI 差异

两套后端均把最热的 VM 状态锁死在平台 C ABI 的 callee-save 寄存器上，调用 ERTS C 函数时由 C 编译器自动保存恢复、零额外溢出 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)[[19]](https://www.erlang.org/blog/jit-part-2/)。因通用寄存器数量悬殊（x86-64 16 个 vs ARM64 31 个），两套分配截然不同（`x86/beam_asm.hpp:105–182`、`arm/beam_asm.hpp:83–193`） [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp)[[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp)：

| VM 角色 | x86-64（System V / Win64） | ARM64（AAPCS64 / Apple） | 设计差异 |
|---|---|---|---|
| 调度器寄存器组 | `rbx`（指 `x_reg_array.d`） | `x19`（指 `ErtsSchedulerRegisters`） | 均 callee-save；x86 指中部省 8-bit 偏移 |
| Erlang 栈 `E` | `rsp`（`NATIVE_ERLANG_STACK`） | `x20`（OS 栈常驻 `sp`） | x86 借 `call`/`ret` 与 RSB；ARM64 免切 `sp` |
| 帧指针 / 暂存 | `rbp`（开 FP 作帧指针，否则作 `E_saved`） | `x29`（仅 C 运行时用） | x86 切 C 栈时用 `rbp` 零访存暂存 `E` |
| 活跃代码索引 | `r12` | `x24` | 热升级与 `save_calls` 查 `addresses[ix]` |
| 当前进程 `c_p` | `r13` | `x21` | `struct process` 热字段偏移 < 128 B |
| 剩余归约 `FCALLS` | `r14d`（32-bit 有符号） | `w22`（32-bit 有符号） | 函数入口两指令递减，详见 ERL-09 |
| 堆顶指针 `HTOP` | `r15` | `x23` | 新对象分配直接递增 `HTOP` 比较 `E` |
| Erlang X / F | 全在内存（配 20 槽 `RegisterCache`） | `X0`–`X3`=`x25`–`x28`、`X4`–`X5`=`x15`–`x16`、`F0`–`F7`=`d8`–`d15` | ARM64 前 6 个 X 与 8 个 F 常驻硬件 |
| 参数与保留 | `ARG1`–`ARG6` 随 SysV/Win64 映射 | `x0`–`x7` 参数、`x14`=`SUPER_TMP` | ARM64 避开 Apple 保留寄存器 `x18` |

x86-64 在 `beam_asm.hpp:56–82` 还内建了 `ERTS_JIT_ABI_WIN32` 模拟层（借 `__attribute__((ms_abi))` 在 Linux 用 `rr` 复现 Windows x64 的 32 B shadow space 缺陷）。ARM64 将硬件 X 寄存器分两档：`X0`–`X3` 属 callee-save，跨常规 C 调用免保存；`X4`–`X5` 属 caller-save，按 `live` 按需冲刷；`DEBUG` 构建还把 `X3` 下放为 caller-save 并向硬件 X 槽灌入毒指针 `0xcafebad0000002UL`，便于单测捕获漏传 `live` 的缺陷。

![双架构寄存器剖面：ARM64 多出六槽驻留 X 寄存器](assets/08-beamasm-jit-x86-arm64/fig-03.svg)

### 2.2 原生栈帧、`S_REDZONE` 红区与 `emit_enter_runtime` 栈切换协议

x86-64 以硬件 `call`/`ret` 驱动 Erlang 栈，ARM64 用 `str x30, [x20, #-8]!` 与 `ldr x30, [x20], #8` 维护 `x20` 上的 Erlang 栈（ARM64 硬件 `sp` 要求 16 B 对齐而 BEAM 栈槽为 8 B）。该模型引入两条刚性约束：

1. **4 字节 CP 对齐（`_CPMASK == 3`）**：GC 凭低 2 位全零识别栈上返回地址。ARM64 天然 4 B 对齐；x86-64 由 `aligned_call()`（`x86/beam_asm.hpp:420–439`）在 `call` 前垫入 1–3 B NOP 保证返回地址 4 B 对齐。
2. **红区 `S_REDZONE` 与 `S_RESERVED`**：为防紧接 `test_heap` 耗尽堆尾后的 `call` 或断点跳板踩踏新分配对象，`erl_vm.h:106–117` 为 BeamAsm 划出 3 个 CP 红区 [[17]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)：

```c
/* erts/emulator/beam/erl_vm.h:106-117 (OTP 29.2) */
#if defined(BEAMASM) && (defined(NATIVE_ERLANG_STACK) || defined(__aarch64__))
#define S_REDZONE (CP_SIZE * 3)
#else
#define S_REDZONE 0
#endif
#define S_RESERVED (CP_SIZE + S_REDZONE)
```

无帧指针时 `CP_SIZE = 1`、`S_RESERVED = 4` 词（32 B）；启用 `+JPperf` 帧指针布局（`ERTS_FRAME_LAYOUT_FP_RA`）后 `CP_SIZE = 2`、`S_RESERVED` 翻倍至 8 词（64 B）。

因进程初始共享堆栈仅 233 词（1,864 B），无法承载 C 深调用，所有 C 边界均经成对模板 `emit_enter_runtime<Spec>()` / `emit_leave_runtime<Spec>()` 护航（两端 `Update` 掩码 `eStack`/`eHeap`/`eReductions`/`eCodeIndex`/`eXRegs` 须严格一致）：

- **x86-64（`x86/beam_asm.hpp:707–868`）**：`eHeap | eStack` 同时置位时，借 `htop`/`stop` 相邻布局用 AVX `vmovq`/`vpinsrq`/`vmovdqu`（非 AVX 用 SSE）单次 16 B 写回；无 FP 且不改栈时用 `mov rbp, rsp` 零访存暂存 `E`；随后 `lea rsp, [runtime_stack]` 切回 C 栈，并在模拟器未带 `__AVX__` 编译但宿主机支持 AVX 时补 `vzeroupper()` 防 AVX-SSE 过渡惩罚。
- **ARM64（`arm/beam_asm.hpp:459–615`）**：免切 `sp`，单条 `stp HTOP, E, [c_p, #offset(htop)]` 写回堆栈指针，按 `live > 4` 刷 `X4`–`X5`，仅置位 `Update::eXRegs` 时才用三条 `stp` 全量同步 `X0`–`X5`。

![运行时栈切换时序：进出 C 边界精确同步最小集合](assets/08-beamasm-jit-x86-arm64/fig-04.svg)

### 2.3 ARM64 26-bit 分支寻址、三级位移窗与 Veneer 跳板机制

x86-64 的相对跳转覆盖 `±2 GiB`，而 ARM64 指令定长 32-bit，塞不下 64-bit 地址且条件分支窗口极窄。ARM64 后端（`arm/beam_asm.hpp:861–906`、`arm/beam_asm_module.cpp:664–955`）为此内置了 Veneer 跳板与内嵌常量池调度器 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp)[[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm_module.cpp)：

| 位移档位（`Displacement`） | 源码精确字节上限 | 适用 ARM64 指令 | 超距策略 |
|---|---|---|---|
| `dispUnknown` | 28,668 B（28.00 KiB） | 通用辅助函数 | `32 KiB - 4 - STUB_CHECK_INTERVAL` |
| `disp32K` | 32,764 B（±32 KiB） | `tbz`/`tbnz`、PC 相对字面量 `ldr` | 每 ~28 KiB 窗口刷新 `_pending_constants` |
| `disp1MB` | 1,048,572 B（±1 MiB） | `adr`/`b.cond`/`cbz`/`cbnz` | 在 `latestOffset` 到期前插入 Veneer 锚点 |
| `disp128MB` | 134,217,724 B（±128 MiB） | 无条件 `b`/`bl`（26-bit 词偏移） | 超距或未绑定前向标签走 16 B 间接 Veneer |

每翻译一条 BEAM 指令前，`check_pending_stubs()` 检查偏移推进是否越过 `STUB_CHECK_INTERVAL = 4,096 B`（不可达点前移 128 B 省跳过分支），触发 `flush_pending_stubs(8192)` 集中吐出未来 8 KiB 内到期的常量与 Veneer；`resolve_label()` 优先复用 `_veneers` 中可达旧锚点；`emit_veneer()` 对已绑定且距离在 `disp128MB` 内的目标仅发 4 字节直接 `b target`（`DEBUG` 下按 `(offset % 512) >= 256` 强制覆盖间接路径），对未绑定前向目标发 16 字节 `ldr SUPER_TMP, [pointer]; br SUPER_TMP; .quad target` [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm_module.cpp)。

| 模块形态 | 生成代码规模 | `dispUnknown` 常量窗口 | 跨 1 MiB 条件 Veneer | 跳板与派发表字节（占比） |
|---|---|---|---|---|
| 小型 stdlib 模块 | 16.0 KiB | 1 | 0 | 240 B（1.46%） |
| 中型业务模块 | 256.0 KiB | 10 | 0 | 600 B（0.23%） |
| 大型生成编解码模块 | 2,400.0 KiB | 86 | 80 | 2,180 B（0.09%） |
| 2 万子句稀疏整数模块（`#12418`） | 8,000.0 KiB | 286 | 420 | 7,920 B（0.10%） |

常规模块 Veneer 体积不足 0.3%，但极端生成模块会撞破边界：2026 年 12 月 `erlang/otp#12418` 证明，加载 20,000 个稀疏整数子句模块在 x86-64 上返回 `{module, big}`，在 Linux/macOS ARM64（OTP 26–29.2）却于 `beam_jit_common.cpp:95` 触发 `"Could not resolve all labels"` 断言令节点中止 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.cpp)[[30]](https://github.com/erlang/otp/issues/12418)。

---

## 第 3 章 · `Type` Chunk 类型引导特化、`RegisterCache` 与 OTP 29 小端位串 JIT 优化

### 3.1 `Type` Chunk（v4）打通编译期 SSA 分析与 64-bit JIT

OTP 24 首版 JIT 仍存在信息断层：SSA 编译器（ERL-06）早已推导出寄存器的类型与整数上下界，但 `.beam` 须兼顾 32/64-bit 可移植性，不能写死 60-bit 小整数位宽；而加载期单指令 JIT 看不到前序守卫，只能继续发射完整标签与溢出检测 [[21]](https://www.erlang.org/blog/type-based-optimizations-in-the-jit/)。

OTP 25 引入的 `Type` Chunk 在 OTP 29.2 演进至 `BEAM_TYPES_VERSION = 4`（`beam_file.c:630–711`、`beam_jit_types.hpp`） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_types.hpp)[[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_file.c)：

- **13 位原始类型与版本兼容**：OTP 29 新增 `BEAM_TYPE_RECORD = 1 << 12` 支持 EEP 79 Native Records，将 `HAS_LOWER_BOUND`/`HAS_UPPER_BOUND`/`HAS_UNIT` 上移至 bit 13–15；`parse_type_chunk()` 加载 v3 文件时自动位移还原，遇未知旧/新版本调用 `init_fallback_type_table()` 静默退化为 `BEAM_TYPE_ANY` 保证安全加载。每条 `BeamArgType` 附带可选 64-bit `min`/`max` 与 `size_unit`。
- **编译期重叠守卫**：针对曾误写 `Integer | MaybeBoxed`（遗漏 Pid/Port 也属非装箱）的历史缺陷，`beam_jit_types.hpp:83–105` 的 `BeamTypeIdUnion` 用 `static_assert` 在编译 ERTS 时禁止把 `MaybeBoxed`/`MaybeImmediate` 与其他类型取并集 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_types.hpp)。

![BeamAsm 五代特化链：类型引导到小端位串折叠](assets/08-beamasm-jit-x86-arm64/fig-05.svg)

### 3.2 类型引导模板裁剪：`emit_is_small` 与 `emit_i_plus` 源码解剖

`BeamModuleAssemblerCommon`（`beam_jit_common.hpp:200–350`）向双架构暴露 `exact_type<T>`、`always_one_of<T...>`、`always_small`（精确 `Integer` 且 `IS_SSMALL(min) && IS_SSMALL(max)`）等原语 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.hpp)。以 x86-64 `emit_i_plus()`（`x86/instr_arith.cpp:39–259`）为例 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_arith.cpp)：

- **无类型通用路径（~10 条指令）**：掩码检测双小整数、`lea` 去标签、`add` + `jno` 查溢出，失败调共享片段 `plus_body_shared` 进入 `erts_mixed_plus`。
- **已知为 `Number`（小整数检验 5 → 4 条，-20.0%）**：`emit_are_both_small()` 利用小整数低位 `1111` 与装箱数低位 `xx10` 的差异，按位与后单条 `test reg8, TAG_PRIMARY_LIST` 区分。
- **已知双小整数且和值不溢出（3 条指令，-70.0%）**：

```cpp
/* erts/emulator/beam/jit/x86/instr_arith.cpp:191-223 (OTP 29.2) */
if (always_small(LHS) && always_small(RHS) && small_result) {
    comment("add without overflow check");
    mov_arg(RET, LHS);
    ...
    mov_arg(ARG2, RHS);
    preserve_cache([&]() {
        a.lea(RET, x86::qword_ptr(RET, ARG2, 0, -_TAG_IMMED1_SMALL));
    }, RET);
    mov_arg(Dst, RET);
    return;
}
```

单条 `lea rax, [rax + rsi - 15]` 同时完成求和与抵消多余的 `_TAG_IMMED1_SMALL`（15），零分支零溢出检验。OTP 官方代码库实测缩减幅度如下 [[21]](https://www.erlang.org/blog/type-based-optimizations-in-the-jit/)[[22]](https://www.erlang.org/blog/more-optimizations/)：

| 常见 BEAM 操作 | 无类型指令数 | 特化后指令数 | 缩减幅度 | 高频触发场景 |
|---|---|---|---|---|
| 元组类型判定 | 5 条 | 3 条 | -40.0% | `record` 访问、模式匹配 |
| 小整数操作数检查 | 5 条 | 4 条 | -20.0% | 已知 `Number` 算术/比较 |
| 守卫关系比较（`<`） | 11 条 | 4 条 | -63.6% | 位串抽取整数范围守卫 |
| `i_plus` 已知小整数且不溢出 | 10 条 | 3 条 | -70.0% | 索引递增、校验和、协议偏移 |

省 1–2 条指令的浅层简化出现频次约为深层不溢出算术的 10 倍；叠加 OTP 26 的 `bs_match` 与 `update_record`，`base64` 编码提速约 4 倍、解码提速超 3 倍 [[22]](https://www.erlang.org/blog/more-optimizations/)。

### 3.3 基本块内 `RegisterCache` 与 `preserve_cache` 信任边界

为消除基本块内相邻指令反复写回又立刻读取同一 `X`/`Y` 槽位的冗余访存，OTP 27 起双架构引入 `RegisterCache<Size, Mem, Reg>`（`beam_jit_register_cache.hpp:29–130`）：x86-64 为 20 槽（8 个暂存寄存器池，排除常作元组基址的 `ARG2`），ARM64 为 16 槽 [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_register_cache.hpp)[[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp)[[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp)。

其安全锁是 `consolidate(a.offset())`：只要中间出现任何未登记的原生指令推进了代码偏移使 `position != offset`，或遇到标签绑定 `emit_label()`，缓存即整表失效（执行 `trim` 时 `trim_yregs()` 自动平移栈槽偏移）。为保留局部算术后的缓存命中，后端提供 `preserve_cache(lambda, clobber...)`——执行 lambda 后仅失效显式列出的 `clobber` 并刷新 `position`。一旦 lambda 内有冷分支调用会改写其他 caller-save 寄存器的共享片段却漏标 `clobber`，就会留下陈旧映射，这正是 `CVE-2026-115747` 的根因。

### 3.4 OTP 29 小端位串 JIT 优化（`OTP-19747` / PR `#10126`）

Erlang 位语法历史上围绕大端网络序优化，但现代 x86/ARM 节点间协议（Parquet/Arrow/BSON/物联网帧）大量采用小端多段整数。OTP 29.0（`OTP-19747` / PR `#10126`）重构 `beam_jit_bs.cpp` 与双架构 `instr_bs.cpp`，补齐小端全链路加速 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_bs.cpp)[[23]](https://www.erlang.org/doc/apps/erts/notes.html)[[25]](https://github.com/erlang/otp/pull/10126)：

1. **构造期逆序折叠（`beam_jit_bsc_combine_segments`，`beam_jit_bs.cpp:106–253`）**：连续已知位宽且总宽 `<= 64` 位的同端序整数字段合并为单 64-bit 累加器动作。遇 `BSF_LITTLE` 组（如 `<<A:16/little, B:32/little, C:16/little>>`）时，`push_group()` 改用逆向迭代器按 `C -> B -> A` 折叠：

```text
小端三段逆序折叠（beam_jit_bs.cpp:149-157）：
  Acc0 = C                   -> Acc1 = (Acc0 bsl 32) bor B -> Acc = (Acc1 bsl 16) bor A
  单次 64-bit 原生写内存：mov [dst], Acc （免 bswap/rev64！）
```

   约束边界位于 `beam_jit_bs.cpp:204–205`：大端允许非字节宽拼接（如 4×6-bit），而小端仅在前导已累积长度满足 `combinedSize % 8 == 0`（除末段外全整字节对齐）时才允许继续并组，保证单字节内比特位序严格合规 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_bs.cpp)。写内存次数对 3 段协议头从 3 次减至 1 次（-66.7%），4×16-bit 减至 1 次（-75.0%），8×8-bit 减至 1 次（-87.5%）。
2. **匹配期小端直读与硬件提取**：`beam_jit_opt_bsm_segments` 合并 `<= 64` 位连续 `GET_INTEGER`/`EQ`/`SKIP`；x86-64（`x86/instr_bs.cpp:2857–2912`）对独立字节对齐 16/32-bit 小端段直发原生 `movzx`/`movsx`/`mov` 跳过 `movbe`/`bswap` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_bs.cpp)；ARM64（`arm/instr_bs.cpp:2790–2827`）以 `ubfx`/`sbfx` 配单周期 `rev16`/`rev32`/`rev64` 完成提取与端序翻转。

![小端位串逆序折叠：三段写入压成单次寄存器落盘](assets/08-beamasm-jit-x86-arm64/fig-06.svg)

---

## 第 4 章 · W^X 双映射内存、零停顿断点补丁与 `+JPperf`/GDB 原生可观测性

### 4.1 W^X 双映射、`+JMsingle`、Apple Silicon `MAP_JIT` 与 ARM64 刷 I-Cache

为满足 SELinux、OpenBSD、PaX 与 macOS 的 W^X（写执行互斥）要求，同时兼顾热加载与追踪补丁，`beam_jit_main.cpp:181–243` 的 `pick_allocator()` 实现四分支内存策略 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_main.cpp)：

- **默认双映射（`kUseDualMapping`）**：通过 `memfd_create("vmem", ...)` 创建匿名共享页并在虚拟地址空间映射为互不相邻的 `RX` 与 `RW` 两段（物理页仅 1 份，依赖 ASLR 隔离写视图），载体块固定 `block_size = 32 << 20`（32 MiB）防耗尽 fd。
- **强制切入单映射（`erts_jit_single_map = 1`）的四类条件**：显式 `+JMsingle true` [[24]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)；Valgrind 环境；Apple Silicon（macOS ARM64 上双映射分配过慢且原生 `MAP_JIT` 每线程权控同等安全，Intel macOS 仍用双映射）；以及启用任意非 `false` 的 `+JPperf`（`perf` 解析双映射存在缺陷） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_main.cpp)。双映射初始化失败时自动回落单映射，全败则 `ERTS_INTERNAL_ERROR` 中止。

| 解释器代码规模 | BeamAsm 物理代码（RSS，1.10x） | 双映射 VSZ（2.0x） | 单映射 VSZ（1.0x） | 32 MiB `memfd` 载体块 |
|---|---|---|---|---|
| 20.0 MiB | 22.0 MiB | 44.0 MiB | 22.0 MiB | 1 块 |
| 50.0 MiB | 55.0 MiB | 110.0 MiB | 55.0 MiB | 2 块 |
| 100.0 MiB | 110.0 MiB | 220.0 MiB | 110.0 MiB | 4 块 |

写完 `RW` 页后的跨核指令缓存同步呈现鲜明架构差异（`beam_jit_main.cpp:450–506`）：x86-64 硬件维护 D/I-Cache 一致，仅需借 Thread Progress 执行序列化屏障冲刷因双线性地址产生的预取队列；ARM64 Linux 硬件不保证一致，`init_cache_info()` 读取 `ctr_el0` 缓存行步长，`beamasm_flush_icache()` 手写 `dc cvau`（清 D-Cache 至 PoU）→ `dsb ish` → `ic ivau`（失效 I-Cache）→ `dsb ish`，再交 Thread Progress 在全节点所有调度器统一执行指令同步屏障（Apple/Windows 委托系统 API） [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_main.cpp)。

### 4.2 函数序言单指令热补丁：零停顿 Tracing 与 `load_nif` 状态机

为避免高并发下修改多字节机器码触发 `SIGILL`，BeamAsm 在每个函数体前预埋固定长度序言（`beam_asm.h:126–262`：x86-64 8 B、ARM64 12 B） [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_asm.h)：

```text
x86-64（8 B）：0x0: EB 06 (jmp +6) | 0x2: 90 (nop) | 0x3: E8 <rel32> (call bp_trampoline) | 0x8: 函数体
ARM64（12 B）：0x0: str x30,[x20,#-8]! | 0x4: 14000002 (b +8) | 0x8: bl bp_trampoline    | 0xC: 函数体
```

开启 `dbg` 追踪或 `erlang:load_nif/2` 时，按四步零停顿流转：1）`erts_unseal_module()` 开写窗（Apple Silicon 等每线程权控平台在让出调度器前须成对 `beamasm_seal_module()` [[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/asm_load.c)）；2）`erts_asm_bp_enable()` 写 `RW` 页——x86-64 仅改单字节 `rw_code[1] = 0x01`，ARM64 仅发单次 32-bit 写把 `0x14000002` 改为 `0x14000001`（满足 ARM 并发可改写分支子集约束 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm_module.cpp)），并置 `ErtsCodeInfo.u.metadata.breakpoint_flag`；3）`beamasm_flush_icache()` + `erts_seal_module()` + Thread Progress；4）命中调用跳入 `i_breakpoint_trampoline_shared`，按返回地址负偏移读标志位分流至 `generic_bp_local` 或 `call_nif_early`。远程导出追踪改走全局 `export_trampoline`（约定将 `Export*` 置入 x86-64 `RET` 或 ARM64 `ARG1`） [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)。40,000 个函数的序言总计仅 312.5 KiB（x86-64）或 468.8 KiB（ARM64）。

![代码页密封与断点补丁：单字节跳转改写零停顿生效](assets/08-beamasm-jit-x86-arm64/fig-07.svg)

### 4.3 `+JPperf`、GDB 原生符号集成与只追加元数据容量开销

BeamAsm 在 `beam_jit_metadata.cpp` 中彻底打破解释器时代 `perf` 只见一根 `process_main()` 巨柱的盲区 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_metadata.cpp)：

- **GDB 原生接口**：加载完成调用 `beamasm_insert_gdb_info()` 挂链 `__jit_debug_descriptor` 并触发空函数 `__jit_debug_register_code()`；模块 Purge 时由 `beamasm_delete_gdb_info()` 摘链释放。
- **Linux `perf` 六档开关（`erl_init.c:1742–1766`）** [[24]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)：`+JPperf map` 输出 `/tmp/perf-<pid>.map`（`$M:F/A` 与 `$global::` 前缀，配 `fp` 帧指针支持 `--call-graph=fp` 火焰图）；`+JPperf dump` 写 `/tmp/jit-<pid>.dump`（40 B `"JiTD"` `FileHeader` 并 `PROT_READ|PROT_EXEC` `mmap` 通知 `perf`，配 `perf record -k mono` + `perf inject --jit` 支持行级 `perf annotate`）；`+JPperf true` 等于 `dump|map|fp`；另设 `fp`/`no_fp`（LBR 采样）与 `+JPperfdirectory <dir>`。

开启 `+JPperf` 有三项刚性代价：其一，强制回落单映射 RWX [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_main.cpp)；其二，帧指针令 `S_RESERVED` 从 4 词升至 8 词、每进程多耗 $`(d_{\text{call}} + 4) \times 8`$ 字节（200,000 进程×8 层增耗 12 词/进程 = +18.31 MiB），尾调用需重压帧指针 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)；其三，`beamasm_unregister_metadata()`（`beam_jit_metadata.cpp:595–599`）仅释放 GDB 节点，对 `perf.map` 与包含完整原生码拷贝（56 B `JitCodeLoadRecord` + 32 B 行号头 + 16 B/行）的 `jit.dump` 只追加不缩容 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_metadata.cpp)：

| 指标（1,000 模块 / 40,000 函数 / 44.0 MiB 代码，6 行/函数） | 启动基线 | 10 轮全量热重载（只追加） | 风险提示 |
|---|---|---|---|
| `perf-<pid>.map`（54 B/区间 × 41,000 区间） | 2.11 MiB | 23.23 MiB | 温和，适合金丝雀常驻火焰图 |
| `jit-<pid>.dump`（44.0 MiB 代码 + 3.48 MiB 头 + 12.17 MiB 行号） | 59.65 MiB | 656.14 MiB | 易灌满 `/tmp`；`perf inject` 还消耗大量 inode |

`BeamAsm.md:455–457` 特别提示 `perf inject --jit` 会在 `/tmp/` 与 `~/.debug/tmp/` 产生海量临时 ELF 耗尽 inode [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)。生产常驻建议 `+JPperf false`，火焰图节点首选 `+JPperf map +JPperfdirectory <独立卷>`。

![生产 JIT 参数选型树：先判宿主机策略再开剖析](assets/08-beamasm-jit-x86-arm64/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：寄存器缓存失同步、位串溢出与 `memfd` 截断中止

以下三起公开事故核实自 Erlang/OTP 官方安全通告、GitHub Issue 与 Red Hat Bugzilla；末节给出明确标注的示意算例。

### 5.1 【公开事故】Erlang/OTP AArch64 JIT 寄存器缓存漏标 Clobber 致 `xmerl_sax_parser` 远程 `SIGSEGV`（`CVE-2026-115747`，2026）

- **现象与一手出处**：2026 年 11 月 24 日官方通告 `GHSA-x527-4ww5-wwr5`（`CVE-2026-115747`，CVSS 5.9，`OTP-20523` / PR `#11967`） [[23]](https://www.erlang.org/doc/apps/erts/notes.html)[[26]](https://github.com/erlang/otp/security/advisories/GHSA-x527-4ww5-wwr5)。AArch64 JIT 节点收到含超大字符引用 `&#576460752303423488;` 的 XML 时，标准库 `xmerl_sax_parser` 的 `?is_char` 范围守卫即刻引发 `beam.smp` 段错误（`SIGSEGV`）。影响 OTP 27.0 至 27.3.4.20 / 28.5.0.9 / 29.1.3 之前的 AArch64 JIT；x86-64 JIT 与 `emu` 完全不受影响。
- **源码根因与修复**：提交 `06d402a750` 在 `jit/arm/instr_common.cpp` 的 `emit_is_ge_lt()` 外层加了 `preserve_cache(..., TMP1)`，只声明快路径改写 `TMP1`。当输入 $`2^{59}`$ 超出小整数范围落入 Bignum 冷路径调用共享片段 `is_ge_lt_shared` 时，共享片段覆写了 `ARG1` 等未声明的 caller-save 寄存器，后续指令命中陈旧缓存把脏值当指针解引用即崩。OTP 29.2（`arm/instr_common.cpp:2696–2726`）彻底移除该处 `preserve_cache` 并加注说明；升级前可用 `erl -emu_flavor emu` 立即绕过。

### 5.2 【公开事故】Erlang/OTP x86-64 JIT 可变长跳过位串段整数溢出致死循环与内存耗尽（`CVE-2026-125415`，2026）

- **现象与一手出处**：2026 年 12 月安全通告 `GHSA-w529-g9cj-9xcv`（`CVE-2026-125415`，CVSS 5.9，`OTP-20585` / PR `#12290`） [[23]](https://www.erlang.org/doc/apps/erts/notes.html)[[27]](https://github.com/erlang/otp/security/advisories/GHSA-w529-g9cj-9xcv)。在 x86-64 JIT 上匹配可变长且 `unit > 1` 的跳过段（如 `<<_:Size/binary, Rest/binary>>`）时，若攻击者使 `Size * Unit` 落入 $`[2^{59}, 2^{60})`$，本应失败的匹配反倒成功且位游标 `sb->start` 倒退回已读区域，令循环解析器陷入死循环直至堆内存耗尽。该缺陷自 OTP 24.0 潜伏至 OTP 29.2（及 27.3.4.21/28.5.0.10）之前，仅影响 x86-64 JIT，ARM64 与 `emu` 均免疫。
- **源码根因与修复**：`jit/x86/instr_bs.cpp:110–121` 的 `emit_bs_get_field_size()` 将清掉低 4 位标签的 `Size << 4` 与 `unit` 做无符号乘法 `mul(ARG3)`；乘积落入 $`[2^{63}, 2^{64})`$ 时不触发无符号溢出 `jo`，但 bit 63 置 1。旧代码误用算术右移 `sar` 而非逻辑右移 `shr`，高位补 1 使 `RET` 变为带符号回绕的大无符号数，加到 `sb->start` 后回绕变小并骗过 `ja Fail` 越界检查。OTP 29.2 修复为无符号 `a.shr` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_bs.cpp)：

```cpp
/* erts/emulator/beam/jit/x86/instr_bs.cpp:110-121 (OTP 29.2, PR #12290) */
mov_imm(ARG3, unit);
a.mul(ARG3); /* CLOBBERS ARG3! */
if (can_fail) { a.jo(fail); }
/* Product can have sign bit set without overflowing; shift unsigned. */
a.shr(RET, imm(_TAG_IMMED1_SIZE));
```

### 5.3 【公开事故】BeamAsm W^X 双映射 `memfd` 触碰 `RLIMIT_FSIZE` 触发 `SIGXFSZ` 无声中止与 SELinux 拦截（`erlang/otp#11661` & Bugzilla `#2020278`，2021–2026）

- **现象与一手出处**：其一，2021 年 Red Hat Bugzilla `#2020278` 记录 SELinux Enforcing 下 `rabbitmq_t` 先被拒 `memfd:vmem` `{ write }`、回落单映射又被拒 `{ execmem }`，在 `pick_allocator()` 报 `Internal error: jit: Cannot allocate executable memory` 触发 `SIGABRT` [[29]](https://bugzilla.redhat.com/show_bug.cgi?id=2020278)。其二，2026 年 9 月 `erlang/otp#11661` 披露在设置较小文件大小上限（如 `ulimit -f 32768` 即 32 MiB）的容器中，连 `erl -noshell -eval 'halt().'` 都会在启动期收到信号 25（`SIGXFSZ`，退出码 153）静默死亡 [[28]](https://github.com/erlang/otp/issues/11661)：

```text
# ulimit -f 32768 (32 MiB) on erlang:28-alpine (aarch64) -> rc=153 (SIGXFSZ)
memfd_create("vmem", MFD_CLOEXEC|MFD_EXEC) = 16
ftruncate(16, 67108864)                    = -1 EFBIG  # 64 MiB 载体截断直接送出 SIGXFSZ
```

- **根因与治理**：Linux 内核对 `memfd` 同样施加 `RLIMIT_FSIZE`，越界时直接发送默认终止的 `SIGXFSZ`，`pick_allocator()` 根本来不及捕获降级。OTP 26.2 在 64 MiB 尚可启动、48 MiB 失败，OTP 28.1 则 64 MiB 即死、需 128 MiB 才过；传入 `+JMsingle true` 绕开 `memfd` 在 1 MiB 下也能启动。容器应设 `LimitFSIZE=infinity`（或至少 256 MiB）并更新 SELinux 策略；受限沙箱允许 RWX 时用 `+JMsingle true`，全禁 `execmem` 时退回 `-emu_flavor emu`。

![BeamAsm 故障域边界：模板缺陷只限于单架构](assets/08-beamasm-jit-x86-arm64/fig-09.svg)

### 5.4 【示意】千模块通信网关迁往 BeamAsm 并开启 `+JPperf` 的容量与吞吐算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，全部数值按 OTP 29.2 源码常量复算）。

- **场景设定**：1,200 模块、48,000 函数、150,000 长连接进程（平均栈深 6 层）的 16 核（3.0 GHz，70% 预算 = $`3.36 \times 10^{10}`$ 周期/秒）二进制协议网关，原 `emu` 代码区 40.0 MiB；单报文 200 条 BEAM 指令（120 条小端位串/守卫 + 80 条常规 RPC/Map）。
- **代码内存与吞吐**：迁往 OTP 29.2 BeamAsm 后物理代码区为 44.0 MiB（+10.0%，48,000 函数序言占 375.0 KiB x86-64 / 562.5 KiB ARM64），双映射 VSZ 88.0 MiB（占 2 个 32 MiB 载体 = 64 MiB 预留，`RLIMIT_FSIZE` 需设为 `unlimited` 或不低于 256 MiB）。单报文周期由解释器 `120 × 21.8 + 80 × 23.0 = 4,456` 降至 BeamAsm `120 × 6.0 + 80 × 9.5 = 1,480`（加速 3.01 倍），16 核稳态吞吐由 7.54M 报文/秒升至 22.70M 报文/秒。
- **ARM64 模块与 `+JPperf true` 成本**：若含 1 个 2,400.0 KiB 自动生成编解码模块，ARM64 切分 86 个 `dispUnknown` 窗口与 80 个跨 1 MiB Veneer（总 2,180 B，占 0.09%）可控。若全量开启 `+JPperf true`，150,000 进程因帧指针每进程多占 10 词（80 B）合计增耗 +11.44 MiB RAM，同时退化为单映射 RWX，启动落盘 `perf.map` 2.53 MiB 与 `jit.dump` 62.78 MiB，经 5 轮各 100 模块热升级后 `jit.dump` 涨至 88.94 MiB——故生产池保持 `+JPperf false`，仅金丝雀节点开 `+JPperf map`。

---

## 第 6 章 · Runbook：BeamAsm JIT 上线核查、排障与应急回退清单

- [ ] **核对运行 Flavor 与架构**：启动后确认横幅含 `[jit]` 且 `erlang:system_info(emu_flavor) == jit`；若意外落回 `emu`，核查构建是否缺 C++17、误传 `--disable-jit` 或非 x86-64/ARM64。
- [ ] **核查 `RLIMIT_FSIZE` 防 `#11661` 退出码 153**：在容器/systemd 执行 `ulimit -f` / `prlimit --fsize`，双映射下设为 `unlimited`（至少 256 MiB）；沙箱锁定小上限且允许 RWX 时配 `+JMsingle true`。
- [ ] **巡检 SELinux / PaX 审计拦截**：检索 `/var/log/audit/audit.log` 是否出现 `memfd:vmem` `{ write }` 或 `{ execmem }` 拒绝；优先升级 SELinux 策略包，临时止血改用 `-emu_flavor emu`。
- [ ] **镜像保留双 Flavor 逃生舱**：同时打包 `jit` 与 `make FLAVOR=emu` 产出的 `beam.emu.smp`，遇单架构 JIT 安全通告可 1 分钟内靠 `-emu_flavor emu` 切走。
- [ ] **核验已含 2026 双架构安全补丁**：确认 `erlang:system_info(version)` 达到 ERTS 15.2.7.16（OTP 27.3.4.21）、16.4.0.9（28.5.0.10）或 17.1.3（29.2），同时封堵 `CVE-2026-115747` 与 `CVE-2026-125415`。
- [ ] **监控 `code` RSS 与 `memfd:vmem` 映射数**：常态 `erlang:memory(code)` 较 `emu` 涨 5%–15%、VSZ 高约 1 倍属正常；若 `/proc/<pid>/maps` 中 `memfd:vmem` 只增不减，排查动态编译模块未 Purge 泄漏。
- [ ] **建立 ARM64 巨型模块 CI 加载门禁**：对 `> 1 MiB` `.beam` 或 `> 2,000` 子句自动生成模块在真实 ARM64 Runner 跑 `code:load_file/1`，防 `#12418` 加载中止，超标拆分或迁入 ETS/`persistent_term`。
- [ ] **分级启用 `+JPperf` 并防 inode 枯竭**：常规火焰图仅开 `+JPperf map`（~2–3 MiB）；需 `perf annotate` 时在诊断机临时挂 `+JPperf true +JPperfdirectory /var/tmp/beam-perf` 配 `perf record -k mono`，每次 `perf inject --jit` 后清理 `/tmp/` 与 `~/.debug/tmp/` 保 inode 使用率 < 80%。
- [ ] **评估 `+JPperf` 安全降级与栈内存增量**：确认可接受强制单映射 RWX，按 `进程数 × (栈深 + 4) × 8 B` 预留栈内存（20 万×8 层约 +18.31 MiB），高频热升级节点定期轮换释放只增元数据。
- [ ] **用 `+JDdump true` 离线验证热路径特化**：测试机运行 `erl +JDdump true -noshell -eval 'code:ensure_loaded(Mod), halt().'` 查 `Mod.asm` 确认 `# add without overflow check` 与小端累加折叠命中；线上禁开 `+JDdump true`。
- [ ] **抽检依赖库 `Type` Chunk 版本避免静默降级**：用 `beam_lib:chunks(Mod, ["Type"])` 确认热点三方库经 OTP 27–29 重编，避免静默回落 `BEAM_TYPE_ANY` 错失 20%–70% 裁剪收益。
- [ ] **固化 JIT 升级四维灰度基线**：升级 OTP 或改 `+JMsingle`/`+JPperf`/`-emu_flavor` 前，在金丝雀观察 24 小时 `scheduler:utilization/1`、P50/P99、`memory(code)`、`/tmp` 与 core dump 计数，保留旧镜像支持 1 分钟回滚。

---

## 延伸阅读

- 本书相邻篇：[ERL-01 Eterm 位标记与装箱](./01-eterm-tagging-box-atoms.md)、[ERL-02 Binary 四种内部表示与位串](./02-binaries-subbin-refc-bitstrings.md)、[ERL-06 编译器管线与 BEAM SSA](./06-compiler-pipeline-core-ssa.md)、[ERL-07 BEAM 寄存器虚拟机与模块加载器](./07-beam-isa-loader-registers.md)、[ERL-09 软实时调度器与 4000 归约抢占](./09-scheduler-reductions-preemption.md)、[ERL-19 热代码升级与双版本代码表](./19-code-loading-hot-upgrade-purge.md)、[ERL-22 生产追踪与 Trace Sessions](./22-tracing-recon-crash-dumps-observer.md)。
- 跨语言兄弟书：[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（PEP 659 特化与 Copy-and-Patch JIT 对照）、[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（SSA 静态编译）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（LLVM AOT 代码生成）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言运行时剖析与容器边界）。

---

## 参考文献

[1] Erlang/OTP. `BeamAsm.md` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/BeamAsm.md)

[2] Erlang/OTP. `beam_asm.h` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_asm.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_asm.h)

[3] Erlang/OTP. `beam_jit_main.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_main.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_main.cpp)

[4] Erlang/OTP. `beam_jit_common.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.cpp)

[5] Erlang/OTP. `beam_jit_common.hpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_common.hpp)

[6] Erlang/OTP. `beam_jit_types.hpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_types.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_types.hpp)

[7] Erlang/OTP. `beam_jit_register_cache.hpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_register_cache.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_register_cache.hpp)

[8] Erlang/OTP. `beam_jit_bs.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_bs.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_bs.cpp)

[9] Erlang/OTP. `beam_jit_metadata.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_metadata.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/beam_jit_metadata.cpp)

[10] Erlang/OTP. `asm_load.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/asm_load.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/asm_load.c)

[11] Erlang/OTP. `x86/beam_asm.hpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/beam_asm.hpp)

[12] Erlang/OTP. `x86/instr_arith.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_arith.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_arith.cpp)

[13] Erlang/OTP. `x86/instr_bs.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_bs.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_bs.cpp)

[14] Erlang/OTP. `arm/beam_asm.hpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm.hpp)

[15] Erlang/OTP. `arm/beam_asm_module.cpp` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm_module.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/arm/beam_asm_module.cpp)

[16] Erlang/OTP. `beam_file.c` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_file.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/beam_file.c)

[17] Erlang/OTP. `erl_vm.h` (OTP 29.2) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)

[18] John Högberg. A first look at the JIT (2020) [https://www.erlang.org/blog/a-first-look-at-the-jit/](https://www.erlang.org/blog/a-first-look-at-the-jit/)

[19] John Högberg. Further adventures in the JIT (2020) [https://www.erlang.org/blog/jit-part-2/](https://www.erlang.org/blog/jit-part-2/)

[20] Björn Gustavsson. The Road to the JIT (2020) [https://www.erlang.org/blog/the-road-to-the-jit/](https://www.erlang.org/blog/the-road-to-the-jit/)

[21] Björn Gustavsson. Type-Based Optimizations in the JIT (2022) [https://www.erlang.org/blog/type-based-optimizations-in-the-jit/](https://www.erlang.org/blog/type-based-optimizations-in-the-jit/)

[22] Björn Gustavsson. More Optimizations in the Compiler and JIT (2023) [https://www.erlang.org/blog/more-optimizations/](https://www.erlang.org/blog/more-optimizations/)

[23] Erlang/OTP. ERTS Release Notes 17.0–17.1.x (2026) [https://www.erlang.org/doc/apps/erts/notes.html](https://www.erlang.org/doc/apps/erts/notes.html)

[24] Erlang/OTP. `erl` Emulator Flags Reference (OTP 29.2) [https://www.erlang.org/doc/apps/erts/erl_cmd.html](https://www.erlang.org/doc/apps/erts/erl_cmd.html)

[25] Björn Gustavsson. PR #10126: Optimize binary syntax for little-endian segments (2026) [https://github.com/erlang/otp/pull/10126](https://github.com/erlang/otp/pull/10126)

[26] Erlang/OTP. GHSA-x527-4ww5-wwr5 (`CVE-2026-115747`, AArch64 JIT) (2026) [https://github.com/erlang/otp/security/advisories/GHSA-x527-4ww5-wwr5](https://github.com/erlang/otp/security/advisories/GHSA-x527-4ww5-wwr5)

[27] Erlang/OTP. GHSA-w529-g9cj-9xcv (`CVE-2026-125415`, x86-64 JIT) (2026) [https://github.com/erlang/otp/security/advisories/GHSA-w529-g9cj-9xcv](https://github.com/erlang/otp/security/advisories/GHSA-w529-g9cj-9xcv)

[28] Erlang/OTP. Issue #11661: BEAM dies with SIGXFSZ under RLIMIT_FSIZE (2026) [https://github.com/erlang/otp/issues/11661](https://github.com/erlang/otp/issues/11661)

[29] Red Hat Bugzilla #2020278. Erlang JIT prevented by SELinux (2021) [https://bugzilla.redhat.com/show_bug.cgi?id=2020278](https://bugzilla.redhat.com/show_bug.cgi?id=2020278)

[30] Erlang/OTP. Issue #12418: AArch64 JIT aborts loading sparse integer clauses (2026) [https://github.com/erlang/otp/issues/12418](https://github.com/erlang/otp/issues/12418)

---

上一篇：[ERL-07｜编译与 BeamAsm JIT｜BEAM 寄存器虚拟机、X/Y/F 寄存器与模块加载器](./07-beam-isa-loader-registers.md) · [目录](./README.md) · 下一篇：[ERL-09｜调度、抢占与外部边界｜软实时调度器、4000 Reductions 抢占与 Run Queue 负载均衡](./09-scheduler-reductions-preemption.md)
