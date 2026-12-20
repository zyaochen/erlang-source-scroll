# ERL-12｜并发存储与内存回收｜每进程分代复制 GC、Fullsweep 触发与 MSO 堆外清单

> **一句话**：BEAM 凭借 Share-Nothing 私有堆与不可变数据不变量，省去全节点 STW 与跨代写屏障，以每进程分代 Cheney 复制配合 MSO 代龄早停、128K 词 Dirty CPU 卸载与 `max_heap_size` 预检熔断，把 GC 停顿锁定在单进程存活词数的线性上界内。
>
> 🎯 **这篇文档解决什么问题**：将 Erlang/OTP 29.2（ERTS 17.1.3）的每进程垃圾回收器从 Cheney 搬运宏、Young/Old 双代晋升、Fullsweep 五条触发路径、`BinRef` 与 MSO 堆外清单、`bin_vheap_sz` 黄金比例伸缩、131,072 词 Dirty GC 卸载到 `max_heap_size` 预检熔断拆至源码行级，帮助定位并治理「节点 RSS 攀升而进程堆偏小」「单进程 Fullsweep 触发双倍内存峰值或 OOM」「长寿进程持大二进制诱发高频 Major GC」三类线上顽疾。
>
> 使用方式：可顺读建立从 `test_heap` 触发到跨代搬运与堆外计数的完整模型，也可对照末节 Runbook 排查线上内存与停顿异常。源码核对于 OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（无写屏障与无全局 STW 源自 Share-Nothing 与不可变性）**：每个进程独占相向生长的栈堆块，初始仅 `H_DEFAULT_SIZE = 233` 词（64-bit 下 1,864 B） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)。堆内数据不可原地改写，老年代绝不指向年轻代 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/GarbageCollection.md)，BEAM 免除跨代写屏障与全节点 STW；短命进程退出时整块归还分配器，零扫描成本。
- **结论 2（Cheney 停顿与存活词数线性相关，超 128K 词卸载至 Dirty CPU）**：`erl_gc.c` 按 `gc_cost = live/10 + resize/100` 扣减归约 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)。按 30 ns/词计，32 KiB RPC 进程停顿 0.123 ms，16 MiB 大堆 Fullsweep 达 62.915 ms。待扫词数达 `ERTS_POTENTIALLY_LONG_GC_HSIZE = 131,072` 词（1.00 MiB）时 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.h)，普通核置 `F_DIRTY_MAJOR_GC` / `F_DIRTY_MINOR_GC` 交由 Dirty CPU 池执行 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。
- **结论 3（双空间复制导致 Fullsweep 瞬时 2 倍峰值，`fullsweep_after` 权衡 CPU 与滞留内存）**：Cheney 需先分配 To-Space 再释放 From-Space，Fullsweep 峰值常达原双堆之和的 1.94x–2.07x [[23]](https://www.rabbitmq.com/docs/memory-use)。默认 `fullsweep_after = 65535` [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)；20,000 周期算例表明全局设 0 使拷贝量增至 12.92 倍（1,040.00M vs 80.48M 词），局部设 20–100 仅增 11%–56% 拷贝量即可把峰值死数据压降 95%–99%。
- **结论 4（MSO 靠代龄早停提速，但 `erl_gc.c:3293` 缺陷在 OTP 29.2 仍诱发 Major GC 乒乓）**：OTP 27+ 以 3 词 `BinRef` 替代 `ProcBin` [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)，连同 Magic Ref 与 External Thing 挂入 `MSO(p).first` [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)，Minor GC 遇首个老年代节点即早停。但 `erlang/otp#11841` 揭示 Fullsweep 末尾误传旧 `MSO(p).overhead` 给 `next_vheap_size()`，致使持 >46,422 词长寿二进制的进程把 `bin_old_vheap_sz` 折半至 0.37 MB 并陷入每两次 GC 必 Fullsweep，单行修复后 RabbitMQ 吞吐回升 20%–50% [[26]](https://github.com/erlang/otp/issues/11841)。
- **结论 5（`max_heap_size` 按双空间预检熔断，须开 `include_shared_binaries` 拦住堆外二进制）**：`p->max_heap_size` 高位存词数、低 3 位存 `KILL`/`LOG`/`INCLUDE_OH_BINS`，默认关闭 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)。校验先于 `ERTS_HEAP_ALLOC` 并叠加目标新堆，稳态仅占限额 56.2% 的大堆也可能在 Fullsweep 预检时被强杀 [[27]](https://github.com/emqx/emqx/issues/6406)；未启 `+hmaxib true` 时单进程可凭堆外二进制绕过限额打光 RAM [[28]](https://github.com/erlang/otp/issues/5889)[[29]](https://github.com/erlang/otp/pull/6345)。

从四维视角看，本篇在结构上拆解 `struct process` 堆指针、`heap_sizes[154]`、Move Marker、`BinRef`/MSO 与 1 GiB 字面量区；在时序上追踪 Young/Old 高水位晋升、Fullsweep 升级、Dirty CPU 卸载与 `max_heap_size` 预检；在成本上量化停顿、双空间峰值、`fullsweep_after` 折中与虚拟堆折半退化；在演进上梳理 BEAM GC 从单代复制到分代/MSO、字面量区/`off_heap` 邮箱再到 Dirty GC、全口径熔断与 `BinRef` 的四代演进。

![BEAM GC 四代演进：从全堆复制到分代与大堆卸载](assets/12-per-process-gc-generational-mso/fig-01.svg)

| 章节 | 回答的问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何无全节点 STW？堆为何按固定阶梯跳跃？ | Share-Nothing、Move Marker、`erts_is_literal`、`heap_sizes[]` | `process_info(Pid, heap_size)` |
| 第 2 章 | 对象何时晋升？Fullsweep 有哪五条触发路径？ | High-Water Mark、`do_minor`、`fullsweep_after`、`abandoned_heap` | `process_info(Pid, garbage_collection_info)` |
| 第 3 章 | 进程堆小为何节点 OOM？堆外二进制何时释放？ | `BinRef`、MSO 早停、`wrt_bins` 收缩、`bin_vheap_sz` 1.618x | `recon:bin_leak/1`、`erlang:memory(binary)` |
| 第 4 章 | 大堆 GC 会卡死同核吗？`max_heap_size` 为何误杀/漏杀？ | `ERTS_POTENTIALLY_LONG_GC_HSIZE`、Dirty 卸载、`+hmaxib` | `system_monitor/2`、`msacc:print/1` |
| 第 5 章 | MSO 成环 OOM、Fullsweep 乒乓与熔断盲区如何发生？ | CouchDB `#8044`、RabbitMQ `#11841`、EMQX `#6406`/`#5889` | `gdb etp`、`recon:proc_count/2` |
| 第 6 章 | 上线前与排障时按哪些命令与阈值逐项排雷？ | 12 项量化核查与熔断治理清单 | `recon` / `msacc` / `system_monitor` |

---

## 第 1 章 · Share-Nothing 隔离与 Cheney 双空间复制：为什么 BEAM 没有全节点 STW

### 1.1 每进程独立堆与无写屏障的不可变前提

共享全堆的运行时（JVM G1/ZGC、Go 三色并发标记、CPython 分代引用计数）必须借助写屏障、记忆集与全局安全点协调并发读写；BEAM 则把堆切碎到每个进程内部，换取极简回收器 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/GarbageCollection.md)[[20]](https://github.com/happi/theBeamBook)。OTP 29.2 `struct process`（`erl_process.h:1051–1160`）中的 GC 核心字段如下 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)：

```c
/* erts/emulator/beam/erl_process.h (OTP 29.2) */
struct process {
    Eterm *htop, *stop, *heap, *hend, *abandoned_heap;
    Uint   heap_sz, min_heap_size, min_vheap_size, max_heap_size;
    Uint16 gen_gcs, max_gen_gcs; /* Minor 计数与 fullsweep_after(65535) */
    Eterm *high_water, *old_hend, *old_htop, *old_heap;
    ErlOffHeap off_heap;         /* MSO 链表 {first, overhead} */
    struct erl_off_heap_header *wrt_bins;
    ErlHeapFragment *mbuf, *live_hf_end;
    Uint   mbuf_sz;
    Uint64 bin_vheap_sz, bin_old_vheap_sz, bin_old_vheap;
};
```

零全局 STW 与零写屏障建立在三条硬不变量之上：

1. **私有堆零跨进程指针**：进程栈、年轻堆与老年代仅指向自身私有块、只读字面量区或全局引用计数堆外对象，绝不指向他进程私有堆。年轻代单块相向布局：`htop` 向上 Bump-Pointer 分配，`stop` 向下生长，相遇才触发 GC，无需暂停他进程或拿全局堆锁。
2. **数据不可变消除 Old-to-Young 指针**：Tuple、Cons Cell、Map 均不可原地修改，对象只能指向早于自己创建的项，老年代绝不指向年轻代（调试构建由 `disallow_heap_frag_ref_in_old_heap()` 断言 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)），省去跨代写屏障与记忆集。
3. **短命进程免回收直接归还**：大量请求进程在 233 词（1,864 B）或数千词内退出，整块直接交还 `eheap_alloc`，0 次 GC。

![每进程独立堆隔离：无跨堆写入省去写屏障与全局 STW](assets/12-per-process-gc-generational-mso/fig-02.svg)

### 1.2 Cheney 双空间广度优先复制与 Move Marker 原地转发

当 `{test_heap, Need, Live}` 发现 `stop - htop < Need`，或 `ERTS_IS_GC_DESIRED(p)`（`erl_gc.h:132–138`）命中 `stop - htop < mbuf_sz`、`off_heap.overhead > bin_vheap_sz` 或 `F_FORCE_GC` 时 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.h)，进程进入 `garbage_collect()`。BEAM 采用 Cheney（1970）非递归双空间复制：成本正比于存活词数，天然无碎片，并以 To-Space 充当 BFS 队列让扫描游标 `n_hp` 追赶分配游标 `n_htop`：

1. **组装根集 `setup_rootset()`**（`erl_gc.c:2624–2792`）：默认使用栈上 `Rootset.def[32]`，超出再分配 `ERTS_ALC_T_ROOTSET`。收录栈、`p->dictionary`、存活 X 寄存器 `objv`、`seq_trace_token`、`group_leader`、`parent`、`fvalue`、`ftrace`、`recv_mrk_blk`、NIF/BIF 参数及 `on_heap` 邮箱未消费消息。
2. **拷贝根集首层并写入 Move Marker**：若 `erts_gc_after_bif_call_lhf()` 传入已知全活边界 `live_hf_end`，先由 `collect_live_heap_frags()` 整段搬入新年轻堆；随后立即数跳过，Cons Cell 与 Boxed 调用 `move_cons()` 与 `move_boxed()`（`erl_gc.h:36–94`）：

```c
/* erts/emulator/beam/erl_gc.h:36-94 */
#define IS_MOVED_BOXED(x) (!is_header((x)))
#define IS_MOVED_CONS(x)  (is_non_value((x)))
ERTS_GLB_INLINE void move_cons(Eterm *ptr, Eterm car, Eterm **hpp, Eterm *orig) {
    Eterm *htop = *hpp, gval = make_list(htop);
    htop[0] = car; htop[1] = ptr[1]; *orig = gval;
    ptr[0] = THE_NON_VALUE; ptr[1] = gval; *hpp += 2;
}
ERTS_GLB_INLINE Eterm* move_boxed(Eterm *ptr, Eterm hdr, Eterm **hpp, Eterm *orig) {
    Sint nelts = header_arity(hdr); /* Map/Fun 另加键值/自由变量词数 */
    Eterm *htop = *hpp, gval = make_boxed(htop);
    *orig = gval; *htop++ = hdr; *ptr++ = gval;
    while (nelts--) *htop++ = *ptr++;
    *hpp = htop; return ptr;
}
```

   Move Marker 复用 Eterm 位标签 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)：Cons Cell 无头词，用 `THE_NON_VALUE` 占 `car`、新地址放 `cdr`；Boxed 首词由 `TAG_PRIMARY_HEADER`（`00`）覆写为 `TAG_PRIMARY_BOXED`（`10`）新地址，凭 `!is_header(x)` 判已搬运。共享 DAG 首次搬运留转发指针，后续引用直接复用，不会展开膨胀。
3. **广度优先清扫 `sweep()`**（`erl_gc.c:2300–2365`）：`n_hp` 扫至 `n_htop`。透明头词（如 Tuple `ARITYVAL`）步进 1 词扫元素；Thing 头词（`ErlHeapBits`/Bignum/Float）整段跳过 `thing_arityval(gval) + 1` 词防误判指针。OTP 27+ 的 `HEADER_SUB_BITS`（`ErlSubBits`）虽属 Thing 却内含 `sb->orig`，跳过前显式搬运 `sb->orig` 并调 `erl_sub_bits_update_moved()` 修正数据基址 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)。
4. **栈迁移、释放与归约扣费**：`copy_erlang_stack()`（`erl_gc.c:1589–1644`）迁移栈并平移帧指针，`erts_deallocate_young_generation()` 释放旧堆与 `mbuf`，`gc_cost()`（`erl_gc.c:219–230`）按每 10 个存活词扣 1 归约计费：

$$
\text{reds}_{\text{gc}} = \max\!\left(1,\ \left\lfloor\frac{W_{\text{live}}}{10}\right\rfloor + \left\lfloor\frac{W_{\text{resize}}}{100}\right\rfloor\right)
$$

![Cheney 双空间复制：原地转发标记免递归广度扫描](assets/12-per-process-gc-generational-mso/fig-03.svg)

### 1.3 字面量零拷贝跳过：三套跨平台检测路径

模块编译期常量、`persistent_term` 与 `erl_global_literals.c` 全局常量驻留在 `literal_alloc` 管理的只读字面量区 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c)。`global.h:1572–1588` 的 `erts_is_literal()` 分平台零拷贝跳过 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/global.h)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h)：

| 平台类别 | 判定路径 | 原理与开销 | 容量与边界 |
|---|---|---|---|
| 64-bit Unix | `erts_is_in_literal_range()`（`erl_alloc.h:345`） | `mmap` 预约 `ERTS_LITERAL_VIRTUAL_AREA_SIZE`（默认 1 GiB，`erl_mmap.h:99`） [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.h)，单次无符号区间比较 | 未触碰页不占 RAM；超 1 GiB 用 `+MIscs <MB>` 扩容 [[18]](https://www.erlang.org/doc/apps/erts/erl_cmd.html) |
| 32-bit 平台 | `erts_is_in_literal_range()`（`erl_alloc.h:339`） | 按需申请 256 KiB 对齐段，以 256 词位图 `erts_literal_vspace_map` 查表 | 1 次位移 + 1 次读表，不挤占 4 GiB 虚址 |
| 64-bit Windows / Debug | `is_literal_ptr(tptr)`（`erl_term.h:58`） | 复用指针低 3 位 `TAG_LITERAL_PTR = 0x4`，单条位测试识别 | 零访存，常规 64-bit Unix 留作保留位 |

`ErtsInYoungGen()` 用按位与 `&` 连接 `!erts_is_literal` 与 `!ErtsInArea` 减少分支误预测。模块 Purge 或 `persistent_term` 释放旧字面量块时，ERTS 对仍持有引用的进程派发 `erts_garbage_collect_literals()`（`erl_gc.c:1145–1403`）：Fullsweep 后新开老年代调用 `sweep_literals_to_old_heap()` 将引用字面量深拷贝回私有老年代并过户堆外引用，再释放旧区（见 ERL-15、ERL-19）。

### 1.4 堆大小阶梯：`heap_sizes[154]` 的 Fibonacci+1 与 20% 增长序列

`erts_init_gc()`（`erl_gc.c:265–291`）预生成阶梯表 `heap_sizes[]`（64-bit 定义 `MAX_HEAP_SIZES = 154`，触及 $`2^{53}/8`$ 上限前实填 138 档）：

- **第一阶段（下标 0..22，`Fib + 1`）**：以 12、38 起步，按 $`h_i = h_{i-1} + h_{i-2} + 1`$ 增长，逼近 1.618x。前 11 档为 12、38、51、90、142、233、376、610、987、1,598、2,586 词，命中 `H_DEFAULT_SIZE = 233`；`VH_DEFAULT_SIZE = 32,768` 对齐为 46,422 词（371,376 B ≈ 362.67 KiB），构成默认 `BIN_VH_MIN_SIZE` [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)。
- **第二阶段（下标 23..137，+20% 定比）**：在下标 22 的 833,026 词（6.36 MiB；注：源码第 282 行历史注释仍写 1.3 mega words，实际切换点为 833,026 词）切换为 $`h_i = h_{i-1} + \lfloor h_{i-1}/5 \rfloor`$，步进收敛至 1.200x，防止大堆翻阶过猛。

| 目标规模（64-bit） | 目标词数 | `erts_next_heap_size(sz, 0)` | 对齐内存 | `offset = 1`（老年代领先一阶） | 步进 |
|---|---|---|---|---|---|
| 1.00 MiB（Dirty GC） | 131,072 | 196,650 词 | 1.50 MiB | 318,187 词（2.43 MiB） | 1.618x |
| 6.36 MiB（idx 22 切换） | 833,026 | 833,026 词 | 6.36 MiB | 999,631 词（7.63 MiB） | 1.200x |
| 8.00 MiB | 1,048,576 | 1,199,557 词 | 9.15 MiB | 1,439,468 词（10.98 MiB） | 1.200x |
| 32.00 MiB | 4,194,304 | 4,298,223 词 | 32.79 MiB | 5,157,867 词（39.35 MiB） | 1.200x |
| 128.00 MiB | 16,777,216 | 18,481,566 词 | 141.00 MiB | 22,177,879 词（169.20 MiB） | 1.200x |

Fullsweep 后 `adjust_after_fullsweep()`（`erl_gc.c:2070–2106`）执行 25%–75% 迟滞伸缩：需求超现堆立刻 `grow_new_heap()`；使用率超 75% 置 `F_HEAP_GROW` 下次升阶；低于 25% 且超 `H_MIN_SIZE` 则按 `2 * need_after` 调 `shrink_new_heap()` 缩容。

---

## 第 2 章 · Young/Old 双代晋升、High-Water Mark 与 Fullsweep 触发状态机

### 2.1 High-Water Mark 晋升机制与 `do_minor()` 分流路径

BEAM 不在对象头存年龄字节，仅用单指针 `p->high_water` 实现「活过一轮即晋升」：

1. **首次 Minor GC 划定高水位**：新进程 `OLD_HEAP == NULL`、`high_water == heap`（成熟区 0 词）。首次 Minor 拷贝后设 `HIGH_WATER(p) = HEAP_TOP(p)`；此后新分配落在 `high_water .. htop`（新生区），活过一轮的对象留在 `heap .. high_water`（成熟区 `mature`）。
2. **老年代懒创建且领先一阶**：下次 Minor 若 `mature_size > 0` 且 `OLD_HEAP == NULL`，`minor_collection()`（`erl_gc.c:1471–1487`）按 `erts_next_heap_size(size_before, 1)` 申请首块老年代，比当前用量高一阶以减少早期 Fullsweep。
3. **双指针分流拷贝**：`do_minor()`（`erl_gc.c:1647–1823`）对可达对象做三路判定：落于成熟区拷入 `&old_htop` 晋升；落于新生区或 `mbuf` 拷入 `&n_htop` 留年轻代；已在老年代或字面量区则跳过。
4. **补扫新晋升段守护不变量**：若本轮发生晋升（`OLD_HTOP < old_htop`），第 1815–1816 行追加 `sweep_new_heap(OLD_HTOP, old_htop, ...)` 将新晋升对象引用的新生子图一并迁入老年代，维持「老年代绝不指向年轻代」。

![双代晋升与全堆回收时序：高水位分流到合并清扫](assets/12-per-process-gc-generational-mso/fig-04.svg)

Minor GC 缩容更保守（`erl_gc.c:1535–1559`）：仅当年轻代超 3,000 词、使用率 < 25% 且「年轻代超 8,000 词或大于老年代」时才按 `3 * need_after` 收缩，且不低于 `old_heap_sz / 8` 防震荡。

### 2.2 触发 Fullsweep（Major GC）的五条路径

Minor GC 不清老年代死对象也不释老年代二进制。进入 `major_collection()`（`erl_gc.c:1863–1968`）后，`full_sweep_heaps()` 将双代存活项合并拷入新年轻堆，整块释放并置空 `OLD_HEAP`、清零 `GEN_GCS`、重置 `HIGH_WATER`。全部五条触发路径为：

1. **Minor 计数触顶 `fullsweep_after`**：`GEN_GCS >= MAX_GEN_GCS`（全局默认 65535，可由 `ERL_FULLSWEEP_AFTER` 或 `process_flag(fullsweep_after, N)` 调整 [[17]](https://www.erlang.org/doc/apps/erts/erlang.html)）。
2. **老年代空槽不足成熟区上界**：`minor_collection()` 第 1495 行要求 `mature_size <= OLD_HEND - OLD_HTOP`，按成熟区全活上界检验，不足则返回 `-1` 升级 Major。
3. **老年代二进制虚拟堆超限**：同条件第 1496 行要求 `bin_old_vheap_sz > bin_old_vheap`，否则返回 `-1` 逼出 Fullsweep。
4. **`F_NEED_FULLSWEEP` 置位**：`erlang:garbage_collect/0,1` 或 `{type, major}`（`bif.c:4081`） [[15]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)；`{type, minor}` 仅作建议，命中路径 2/3 仍升级。
5. **休眠紧缩与字面量清理**：`erlang:hibernate/0,3`（经 `TMP_HEAP` 紧缩至精确存活词数并销毁老年代）及 `erts_garbage_collect_literals()`。

![每进程 GC 状态机：年轻代升级与大堆后台卸载](assets/12-per-process-gc-generational-mso/fig-05.svg)

### 2.3 双空间瞬时内存峰值与 `fullsweep_after` 的 CPU / RAM 权衡

Cheney 复制在拷贝前先分配 To-Space，造成新旧堆并存的瞬时 2 倍峰值，也是 RabbitMQ 内存文档重点警示的 OOM 诱因 [[23]](https://www.rabbitmq.com/docs/memory-use)。按 `erl_gc.c` 精确复算四组 64-bit 场景：

| 回收场景 | 回收前双堆 | 新分配 To-Space | 瞬时峰值（倍率） | 回收后稳态 | 工程解读 |
|---|---|---|---|---|---|
| Minor（Old 17.75 + Young 2.42 MiB） | 20.17 MiB | 2.43 MiB | 22.60 MiB（1.12x） | 20.18 MiB | 仅复制年轻代，毛刺温和 |
| Fullsweep（80% 活，双堆 20.17 MiB） | 20.17 MiB | 18.98 MiB | 39.15 MiB（1.94x） | 18.98 MiB | 高活率无缩容，瞬时近翻倍 |
| Fullsweep（20% 活，老年代膨胀） | 20.17 MiB | 18.98 MiB | 39.15 MiB（1.94x） | 7.63 MiB | 先按最坏分配再缩容，瞬时达活数据 11.77x |
| Fullsweep（100% 活，91.68 MiB 巨堆） | 91.68 MiB | 97.92 MiB | 189.60 MiB（2.07x） | 97.92 MiB | 叠加阶梯上取整，突破 2 倍 |

再模拟长寿工作进程（50,000 词稳态活状态，每次 Minor 晋升 2,000 词死缓存并挂 16 KiB 死 Refc Binary，老年代上限 4,000,000 词）运行 20,000 周期，观察 `fullsweep_after` 的 CPU / RAM 权衡：

| `fullsweep_after` | Major / Minor | 累计拷贝词数（相对默认） | 均值死堆 | 均值死二进制 | 峰值死数据合计 |
|---|---|---|---|---|---|
| 0（每次全扫） | 20,000 / 0 | 1,040.00M（12.92x） | 0.00 MiB | 0.00 MiB | 0.00 MiB |
| 20 | 952 / 19,048 | 125.70M（1.56x） | 0.15 MiB | 0.16 MiB | 0.62 MiB |
| 100 | 198 / 19,802 | 89.50M（1.11x） | 0.76 MiB | 0.78 MiB | 3.09 MiB |
| 1000 | 19 / 19,981 | 80.91M（1.01x） | 7.62 MiB | 7.81 MiB | 30.88 MiB |
| 65535（默认） | 10 / 19,990 | 80.48M（1.00x） | 14.91 MiB | 15.27 MiB | 61.00 MiB |

全局设 `ERL_FULLSWEEP_AFTER=0` 会把拷贝量放大至 12.92 倍；对实证滞留进程局部设为 20–100，仅增 11%–56% 拷贝量即可把峰值死数据从 61.00 MiB 压至 0.62–3.09 MiB（下降 94.9%–99.0%）。

### 2.4 `on_heap` / `off_heap` 邮箱与 `delay_garbage_collection()` 临时弃堆

`process_flag(message_queue_data, on_heap | off_heap)`（全局 `+hmqd`）决定未消费消息是否进入 GC 根集 [[18]](https://www.erlang.org/doc/apps/erts/erl_cmd.html)：`on_heap` 将全部积压消息纳入每次 GC 扫描并推入老年代；`off_heap` 一律分配在独立堆碎片且移出根集，仅匹配消费后入年轻代，虽多一次碎片分配，却能隔离邮箱积压对 GC 停顿的放大。

当 BIF 持未登记根集的裸指针（`F_DISABLE_GC`/`F_DELAY_GC`）或普通核卸载大堆至 Dirty CPU 时，`delay_garbage_collection()`（`erl_gc.c:508–611`）申请一块 `stack_size + need + 40 + S_RESERVED + 1` 词的临时碎片，拷栈、暂存原堆至 `p->abandoned_heap`、将原 `high_water` 藏入碎片末尾 `*hend` 并重置活跃 `high_water = heap`、原堆尾隙填 `erts_write_heap_filler()` 后置 `F_FORCE_GC` 并用 `virtual_reds` 扣光归约，促使进程抵达首个安全点立刻切出完成正式 GC。

---

## 第 3 章 · MSO 堆外清单、虚拟二进制堆与可写二进制收缩

### 3.1 MSO 链表结构与三类托管堆外对象

BEAM 私有堆仅内联存放 `<= 64` B（`ERL_ONHEAP_BINARY_LIMIT = 64`）的 Heap Binary [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)；大于 64 B 的 Refc Binary 存放在全局 `binary_alloc` 池靠原子 `intern.refc` 计数。进程借 MSO（Mark-and-Sweep Off-heap）单链表 `ErlOffHeap`（`erl_message.h:89–92`）跟踪堆外句柄 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)：

```c
/* erts/emulator/beam/erl_message.h & erl_bits.h */
struct erl_off_heap_header {
    Eterm thing_word; UWord opaque; struct erl_off_heap_header *next;
};
typedef struct erl_off_heap {
    struct erl_off_heap_header *first; Uint64 overhead;
} ErlOffHeap;
typedef struct bin_ref { /* ERL_BIN_REF_SIZE = 3 词 */
    Eterm thing_word; Binary *val; struct erl_off_heap_header *next;
} BinRef;
```

挂入 `MSO(p).first` 的句柄有三类（`erts_init_gc()` 编译期 `ERTS_CT_ASSERT` 校验字段偏移一致）：

1. **`BinRef`（`BIN_REF_SUBTAG`）**：OTP 27+ 用 3 词 `BinRef` 加 `ErlSubBits` 视图替代旧版 6 词 `ProcBin`，业务代码经 `ErlSubBits.orig` 间接引用。
2. **`ErtsMRefThing`（Magic Reference）**：NIF `enif_alloc_resource()` 托管资源，归零触发 C/Rust 析构。
3. **`ExternalThing`（外部 PID/Port/Ref）**：引用远端节点表项 `ErlNode`，归零调 `erts_deref_node_entry()`。

MSO 清扫复用 Cheney 转发标记、零额外标记位：拷贝阶段已在存活句柄原 `thing_word` 写入 Move Marker（`IS_MOVED_BOXED`）。`sweep_off_heap()` 沿旧链遍历，已搬运者沿转发地址重链回新 `MSO(p).first` 并按归属累加 `orig_size / sizeof(Eterm)` 至 `bin_vheap` 或 `bin_old_vheap`；未搬运者即死句柄，直接调 `erts_bin_release()` 或 `erts_deref_node_entry()` 释放。

### 3.2 按代龄有序的早停清扫与 `wrt_bins` 独立链表

MSO 借头插维持「年轻代段在前、老年代段在后」严格分段有序（调试构建由 `erts_check_off_heap2()` 断言）。Minor GC 执行 `sweep_off_heap(p, 0)`（`erl_gc.c:3087–3094`）遇到首个未搬运且位于老年代的节点即 `break` 早停，跳过整段老年代 MSO：

```c
/* erts/emulator/beam/erl_gc.c:3087-3094 */
        else if (ErtsInArea(ptr, oheap, oheap_sz)) {
            ASSERT(!fullsweep);
            break; /* 余下节点皆在老年代，Minor GC 零触碰跳过 */
        }
```

![MSO 堆外清单清扫：按代龄早停跳过老年代节点](assets/12-per-process-gc-generational-mso/fig-06.svg)

唯一例外是尾部追加期的可写二进制（`BIN_FLAG_WRITABLE`）。为防其双倍预留空间晋升老年代后躲过早停，OTP 将其剥离到 `p->wrt_bins`（`erl_gc.c:3154–3288`），Minor GC 亦全链巡检：活跃写者（`BIN_FLAG_ACTIVE_WRITER`）清标志保容量；非活跃候选在存在其他活跃写者时压至 0% 余量，全场无活跃写者时按候选数分级留余——`<= 1` 个（`ERTS_INACT_WR_PB_LEAVE_MUCH_LIMIT`）留 20%、2..10 个（`ERTS_INACT_WR_PB_LEAVE_LIMIT`）留 10%、超 10 个留 0%，节省 `>= 8` B 即调 `erts_bin_realloc()` 收缩；丧失可写标志后按代龄插回 `MSO(p).first`。

### 3.3 虚拟二进制堆的黄金比例伸缩与 `#11841` 缺陷剖析

3 词 `BinRef`（24 B）即可牵引数十 MiB 堆外内存，BEAM 因此用 `MSO(p).overhead > p->bin_vheap_sz` 提前触发 GC。每次 GC 末尾 `do_next_vheap_size()`（`erl_gc.c:2923–2961`）按 25%–75% 迟滞窗伸缩阈值：超 75% 循环乘 1.618 放大，低于 25% 右移折半收缩，底限为 `min_vheap_size`（默认 46,422 词 ≈ 362.67 KiB）。

但老年代虚拟堆阈值 `p->bin_old_vheap_sz` 在 OTP 29.2 `erl_gc.c:3290–3297` 仍存在缺陷 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)[[26]](https://github.com/erlang/otp/issues/11841)：

```c
/* erts/emulator/beam/erl_gc.c:3290-3297 (OTP 29.2) */
    if (fullsweep) {
        p->bin_old_vheap = 0;
        p->bin_old_vheap_sz = next_vheap_size(p, MSO(p).overhead, p->bin_old_vheap_sz);
    }
    p->bin_vheap_sz = next_vheap_size(p, bin_vheap, p->bin_vheap_sz);
    MSO(p).overhead = bin_vheap;
```

第 3293 行传入的是 Fullsweep 前年轻代残余旧值 `MSO(p).overhead`（长寿二进制全在老年代，该值趋近 0），而非刚清点出的全部存活量 `bin_vheap`。于是每次 Major 都把 `bin_old_vheap_sz` 折半直至 46,422 词底限，随后陷入「Minor 晋升 → 冲破底限 → 下次被迫 Fullsweep」的无效乒乓。

### 3.4 MSO 完整性边界：堆重定位与 `binary_to_term/1` 陷阱

`BinRef` 等节点嵌在堆内，`resize_new_heap()`（`erl_gc.c:2802–2880`）发生基址平移时须经 `offset_heap()` 与 `offset_off_heap()` 将 `oh->next`、`MSO(p).first` 与 `p->wrt_bins` 全部平移 `offs` 词。在 BIF Trapping 路径上，2026 年 7 月 `erlang/otp#11404`（影响 OTP 26.2.5.15+，PR `#11425` 在 OTP 29.1 修复）暴露出：`binary_to_term/1` 在 `HeapFactory` 预分配挂载堆外节点后因归约耗尽陷入 Trap，破坏 `off_heap` 链表一致性并在下次 `sweep_off_heap()` 触发段错误崩溃 [[30]](https://github.com/erlang/otp/issues/11404)。

---

## 第 4 章 · 大堆 Dirty GC 卸载、`max_heap_size` 熔断与 GC 观测工具链

### 4.1 128K 词阈值与 Dirty CPU 后台卸载机制

16 MiB 大堆若在普通核同步 Fullsweep，会阻塞同队列短请求数十毫秒。OTP 在 `erl_gc.h:26` 与 `erl_gc.c:696–723` 引入大堆 Dirty CPU 卸载 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.h)：

```c
/* erts/emulator/beam/erl_gc.h:26 & erl_gc.c:696-723 */
#define ERTS_POTENTIALLY_LONG_GC_HSIZE (128*1024) /* 131,072 词 = 1.00 MiB */
static ERTS_INLINE void check_for_possibly_long_gc(Process *p, Uint ygen_usage) {
    int major = (p->flags & F_NEED_FULLSWEEP) || GEN_GCS(p) >= MAX_GEN_GCS(p);
    Sint sz = ygen_usage + (p->hend - p->stop) + (major ? (p->old_htop - p->old_heap) : 0);
    if (p->sig_qs.flags & FS_ON_HEAP_MSGQ) {
        Sint max_len = ERTS_POTENTIALLY_LONG_GC_HSIZE - sz;
        Sint len = (max_len < 0) ? -1 : erts_proc_sig_privqs_len(p, max_len, 1000);
        sz = (len < 0) ? ERTS_POTENTIALLY_LONG_GC_HSIZE : sz + (Uint)len;
    }
    if (sz >= ERTS_POTENTIALLY_LONG_GC_HSIZE) {
        p->flags |= major ? F_DIRTY_MAJOR_GC : F_DIRTY_MINOR_GC;
        erts_schedule_dirty_sys_execution(p);
    }
}
```

该检查覆盖入口 GC、Minor 升级 Major、休眠与字面量清理（`erts_debug:get_internal_state(dirty_gc_limit)` 返回 131,072 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_info.c)）。超限后弃堆让出普通核，由 Dirty CPU 线程在 `erl_process.c:11196–11201` 完成回收 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)。复算 15 / 30 / 60 ns/词停顿如下：

| 存活规模（64-bit） | 存活词数 | `gc_cost`（满片） | @ 15 ns/词 | @ 30 ns/词 | @ 60 ns/词 | 执行归属 |
|---|---|---|---|---|---|---|
| 轻量协程（1 KiB） | 128 | 12（0.0） | 0.002 ms | 0.004 ms | 0.008 ms | Normal |
| 常规 RPC（32 KiB） | 4,096 | 409（0.1） | 0.061 ms | 0.123 ms | 0.246 ms | Normal |
| 中等状态（256 KiB） | 32,768 | 3,276（0.8） | 0.492 ms | 0.983 ms | 1.966 ms | Normal |
| Dirty 分水岭（1 MiB） | 131,072 | 13,107（3.3） | 1.966 ms | 3.932 ms | 7.864 ms | Dirty CPU |
| 大型缓存（16 MiB） | 2,097,152 | 209,715（52.4） | 31.457 ms | 62.915 ms | 125.829 ms | Dirty CPU |
| 单体巨堆（128 MiB） | 16,777,216 | 1,677,721（419.4） | 251.658 ms | 503.316 ms | 1,006.633 ms | Dirty CPU |

1.00 MiB 对应 2–8 ms 停顿，恰为普通核软实时边界。Dirty 卸载保护的是同核邻居而非大堆自身（128 MiB 单体进程仍冻结 0.5–1.0 s），大堆扎堆还会挤满共享 Dirty CPU 池拖慢计算型 NIF。

### 4.2 `max_heap_size` 进程级 OOM 熔断机制

`p->max_heap_size` 高位存词数、低 3 位编码 `MAX_HEAP_SIZE_KILL`（bit 0，默认开）、`MAX_HEAP_SIZE_LOG`（bit 1，默认开）与 `MAX_HEAP_SIZE_INCLUDE_OH_BINS`（bit 2，默认关），全局默认 `H_DEFAULT_MAX_SIZE = 0`（关闭） [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)。可经 `+hmax` / `+hmaxk` / `+hmaxel` / `+hmaxib` 或 `process_flag(max_heap_size, #{...})` 启用：

```c
/* erts/emulator/beam/erl_gc.c:1899-1914 & 3738-3746 */
static int has_reached_max_heap_size(Process *p, Uint total_heap_size) {
    Uint used = total_heap_size;
    if (MAX_HEAP_SIZE_FLAGS_GET(p) & MAX_HEAP_SIZE_INCLUDE_OH_BINS)
        used += p->bin_old_vheap + p->off_heap.overhead;
    return (used > MAX_HEAP_SIZE_GET(p));
}
/* major_collection() 在 ERTS_HEAP_ALLOC(new_sz) 前按双空间口径预检 */
Uint heap_size = size_before + (OLD_HEND - OLD_HTOP) + (HEAP_END - HEAP_TOP) + new_sz;
if (has_reached_max_heap_size(p, heap_size) && reached_max_heap_size(p, heap_size, new_sz, 0))
    return -2; /* 免分配直接 killed 并写诊断日志 */
```

预检抢在分配前返回 `-2` 避免诱发整机 OOM，但送审口径包含新旧双空间，故线上限额需留业务稳态峰值的 2.5x–3.0x。下图横向对照五种治理机制：

![五种 BEAM 回收治理机制对照：停顿、峰值与代价](assets/12-per-process-gc-generational-mso/fig-07.svg)

### 4.3 生产级 GC 观测工具链与调优选型

线上排查宜按四层证据逐级收敛：

1. **`msacc` 拆 `gc` 与 `gc_full`**：`msacc:start(3000), msacc:print(), msacc:stop().` [[19]](https://www.erlang.org/doc/apps/runtime_tools/msacc.html)。正常普通核 `gc + gc_full` < 10%；若 Dirty CPU 长期泡在 `gc_full`，指向大堆高频全扫或 `#11841` 退化。
2. **`system_monitor` 抓长停顿与大堆**：临时挂 `erlang:system_monitor(Pid, [{long_gc, 50}, {large_heap, 1048576}])`（50 ms / 8 MiB） [[17]](https://www.erlang.org/doc/apps/erts/erlang.html)，核查 `old_heap_size`、`mbuf_size` 与 `recent_size`。
3. **单进程 11 项 `garbage_collection_info`**：`erts_process_gc_info()`（`erl_gc.c:3658–3736`）一次返回新旧堆块与四项虚拟二进制堆指标，对照 `bin_old_vheap_size` 与 `bin_old_vheap_block_size` 可识别老年代二进制逼出 Fullsweep。
4. **`recon` 区分真泄漏与老年代二进制滞留**：先看 `erlang:memory([total, processes, binary, ets])` 与 `recon:proc_count(memory, 10)` [[21]](https://www.erlang-in-anger.com/)[[22]](https://ferd.github.io/recon/recon.html)；`binary` 占比高而单进程堆不大时，在单节点执行 `recon:bin_leak(10)` 锁定释放量头部进程，再用 `binary:referenced_byte_size/1` 查短切片锁大报文，配 `binary:copy/1` 或 `hibernate_after` 治理。

![线上 GC 排障与调优选型树：先判停顿来源再定边界](assets/12-per-process-gc-generational-mso/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：MSO 成环 OOM、Fullsweep 乒乓与熔断陷阱

以下三起公开事故均取自 Apache CouchDB、RabbitMQ、EMQX 与 Erlang/OTP 官方 Issue 一手记录，末节以声明的示意算例量化大堆 Fullsweep 峰值、Dirty 卸载与熔断轨迹。

### 5.1 【公开事故】Apache CouchDB / Erlang/OTP：BeamAsm JIT 漏同步 `htop` 致 MSO 成环与 2 分钟 58 GB OOM（`erlang/otp#8044` / `#8104`，2024）

- **现象与一手证据**：2024 年 1 月，Apache CouchDB 维护者 Nick Vatamaniuc 在 `erlang/otp#8044` 报告：从 OTP `24.3.4.13` 升至 `25.3.2.8` 后，反复拉取 50 MB JSON 文档时 `beam.smp` 在 2 分钟内涨至 58 GB 遭 OOM killer 终止，OTP 24 从不复现 [[24]](https://github.com/erlang/otp/issues/8044)。5 份核心转储显示线程死锁在 `erts_cleanup_offheap_list()`（`beam/erl_message.c:187`），`offheap->first` 出现 2 节点环形链表；测试集群同步观测到 39,085 个进程卡在 `bif_return_trap/2`、30,748 个卡在 `dsend_continue_trap/1`，RSS 升至约 40 GB 后拒收连接。
- **机制根因**：Sverker Eriksson 经 `rr` 逆向调试与环路断言构建锁定根因：BeamAsm JIT 调运行时函数前漏带 `Update::eHeap`（未将寄存器 `HTOP` 回写 `c_p->htop`）。运行时分配堆外节点头插 `MSO(p)` 后，JIT 切回按过期旧 `htop` 覆写同址堆内存，踩坏 `next` 指针闭合为环，退出清理或 `sweep_off_heap()` 遂死锁。
- **修复与启示**：PR `#8104` 补齐 `Update::eHeap`（主干为 `Update::eHeapAlloc | Update::eReductions`），合入 OTP 25.3.2.x、26.2.x 与 27.0，生产连跑数月零复发 [[25]](https://github.com/erlang/otp/pull/8104)。遇进程退出卡死叠加 RSS 直线拉升时，留 `gcore` 查 `off_heap` 是否成环是一手捷径。

### 5.2 【公开事故】RabbitMQ / Erlang/OTP：`sweep_off_heap` 误用旧态 `MSO(p).overhead` 令长寿进程每两次 GC 必 Fullsweep（`erlang/otp#11841`，2026）

- **现象与一手证据**：2026 年 10 月 `erlang/otp#11841` 报告：任何长持超 `min_bin_vheap_size`（46,422 词 ≈ 0.37 MB）堆外 Refc Binary 的进程都会陷入「每两次 GC 必执行一次 Fullsweep」的无效循环 [[26]](https://github.com/erlang/otp/issues/11841)。真实长寿进程上 `bin_old_vheap_block_size` 从 7,061 MB 逐轮折半至 3,530 → 1,765 → 882.62 MB，15 轮 Major 后跌至 0.37 MB 底限（与复算脚本逐轮吻合）。
- **机制根因**：OTP 29.2 `erl_gc.c:3293` 仍把 Fullsweep 前年轻代旧值 `MSO(p).overhead`（趋近 0）传给 `next_vheap_size()`，而非刚清点出的 `bin_vheap`，导致阈值持续折半跌破老年代实际持有量（如 6 MiB 复现用例第 11 轮跌至 3.45 MB），此后每次 Minor 晋升即逼出下次 Fullsweep。
- **修复与收益**：Lukas Larsson 经 `git bisect` 追溯至 `#5195`（OTP 27 `#7828`/`#7935` 补齐统计后全面显性化）；单行改传 `bin_vheap` 后，RabbitMQ 维护者 Michał Kuratczyk 在 `maint-29` 相对 OTP 29.1.2 实测吞吐提升 20%–50%，回近 OTP 26 基线。补丁上线前，长持 >362 KiB 二进制的核心进程可局部抬高 `min_bin_vheap_size` 或迁入 ETS。

### 5.3 【公开事故】EMQX / Erlang/OTP：`max_heap_size` 双空间预检早杀与堆外 Refc Binary 绕过熔断（`emqx/emqx#6406` & `erlang/otp#5889` / `#6345`，2021–2023）

- **现象与一手证据**：2021 年 12 月 `emqx/emqx#6406` 报告 EMQX 4.3.8 收发 1.2 MB 文件触发 `maximum heap size reached` 强杀连接 [[27]](https://github.com/emqx/emqx/issues/6406)：`force_shutdown_policy = 10000|64MB` 映射为 `max_heap_size => 8388608`（64-bit 词而非字节）；按 `erl_gc.c:1899–1914` 复算，老年代（22.77 MiB）加年轻代（13.18 MiB）仅 35.95 MiB（限额的 56.2%）时，Fullsweep 预检叠加 32.79 MiB 目标新堆达 68.74 MiB 即强杀。反面地，2022 年 4 月 `erlang/otp#5889` 报告即便限额压至 1,000 词，单进程仍可凭巨型堆外 Refc Binary 绕过熔断打光 RAM（1 MiB 限额下持 512 MiB 堆外二进制而私有堆仅 2,586 词默认逃逸） [[28]](https://github.com/erlang/otp/issues/5889)。
- **修复与准则**：PR `#6345` 新增 `include_shared_binaries`（`+hmaxib true`），纳入 `bin_old_vheap + off_heap.overhead`，512 MiB 进程校验值跃至 512.02 MiB 立刻熔断 [[29]](https://github.com/erlang/otp/pull/6345)。线上配置须同步做到：除以 8 按词换算、按稳态峰值乘 2.5x–3.0x 覆盖双空间预检、高风险入口启 `include_shared_binaries => true`。

### 5.4 【示意】16 核消息网关大堆聚合进程 Fullsweep 峰值、Dirty 卸载与熔断算例

以下为按机制构造的示意场景，数字为算例（不含任何真实企业，由复算脚本按 `erl_gc.c` 公式生成）。

- **场景设定**：16 核、32 GiB RAM 网关承载 100,000 轻量连接与 8 个分片聚合进程（Shard 0–7），按 64-bit、30 ns/词建模。单分片稳态持老年代 `4,298,223` 词（32.79 MiB，用 3,600,000 词）、年轻代 `1,199,557` 词（9.15 MiB，用 1,100,000 词，栈 256 词），回收前双堆 5,497,780 词（41.94 MiB），另挂 96.00 MiB（12,582,912 词）堆外 Refc Binary。
- **Dirty CPU 卸载与停顿**：Minor 待扫 1,100,256 词（131,072 阈值的 8.39x）、Major 待扫 4,700,256 词（35.86x），均卸载至 Dirty CPU 保护普通核。单分片冻结差距悬殊：Minor（250,000 活词）停顿 7.50 ms（`gc_cost = 25,000`）；Fullsweep（3,850,000 活词）停顿 115.50 ms（Minor 的 15.40x，`gc_cost = 385,000`）。
- **Fullsweep 双倍峰值与 8 分片共振**：`major_collection()` 目标新堆对齐为 `5,157,867` 词（39.35 MiB），单分片峰值达 10,655,647 词（81.30 MiB，回收前 1.94x）。8 分片同步 Fullsweep 时堆峰值从 335.56 MiB 跃至 650.37 MiB，叠加二进制占 1,418.37 MiB，同步占满 8 个 Dirty CPU 核心 115.50 ms。
- **`max_heap_size = 128.00 MiB`（16,777,216 词）双口径对照**：未开 `include_shared_binaries` 时预检 81.30 MiB <= 128.00 MiB 放行；开启后纳入 96.00 MiB 堆外二进制，校验值达 23,238,559 词（177.30 MiB > 128.00 MiB），在分配 39.35 MiB 新堆前返回 `-2` 触发 `killed` 交监督树重建。

![大堆全扫双倍峰值时序：后台卸载与熔断触发](assets/12-per-process-gc-generational-mso/fig-09.svg)

---

## 第 6 章 · Runbook：线上 GC 健康巡检、MSO 排雷与 `max_heap_size` 治理清单

- [ ] **核对全局 GC 基线与字面量区容量**：查 `erlang:system_info(fullsweep_after)`、`min_bin_vheap_size`、`max_heap_size` 与 `{allocator, literal_alloc}`；64-bit 默认 `min_bin_vheap_size = 46,422` 词、字面量区 1 GiB，静态常量或 `persistent_term` 超 700 MiB 时用 `+MIscs 2048` 扩容。
- [ ] **用 `msacc` 拆分普通核与 Dirty CPU 的 `gc` / `gc_full`**：执行 `msacc:start(3000), msacc:print(), msacc:stop().`；正常普通核 `gc + gc_full` < 10%、Dirty CPU `gc_full` < 15%，异常升高即排查超 131,072 词大堆。
- [ ] **定位 Top 10 内存进程与堆剖面**：跑 `recon:proc_count(memory, 10)` 并抽查 `process_info(Pid, [memory, total_heap_size, message_queue_len, garbage_collection_info])`；单进程 `total_heap_size` 持续超 4,000,000 词（30.5 MiB）即迁 ETS 或分片。
- [ ] **排查老年代 Refc Binary 滞留与短切片锁死**：核对 `erlang:memory([total, processes, binary])`；`binary` 占比超 35% 时在单灰度节点跑 `recon:bin_leak(10)`，用 `binary:referenced_byte_size/1` 查短切片并改 `binary:copy/1`。
- [ ] **筛查 OTP 27–29.2 `#11841` 老年代二进制 Fullsweep 乒乓**：对长持 >46,422 词二进制的核心进程连采 5 次 `garbage_collection_info`；若 `bin_old_vheap_block_size` 跌至 46,422 词且 `gc_full` 飙高，局部抬高 `min_bin_vheap_size` 至稳态 2 倍或升级补丁版。
- [ ] **局部调优 `fullsweep_after` 替代全局设为 0**：核查 `vm.args` 禁配全局 `ERL_FULLSWEEP_AFTER=0`；仅对经 `bin_leak` 实证滞留且活堆 < 64 KiB 的特定长寿进程在 `spawn_opt` 局部设 20–100，前后比对 `msacc` `gc_full` 与 RSS。
- [ ] **长连接空闲态优先配 `hibernate_after`**：检查 Cowboy / TLS / MQTT / WebSocket 进程收发双侧是否配 `{hibernate_after, 5000}`（5–15 s），排查高频心跳定时器打断休眠。
- [ ] **高风险入口配全口径 `max_heap_size` 熔断**：对协议解析与解码进程设 `process_flag(max_heap_size, #{size => Words, kill => true, error_logger => true, include_shared_binaries => true})`，按 64-bit 词数换算并留稳态峰值 2.5x–3.0x。
- [ ] **评估邮箱积压进程的 `message_queue_data`**：对 `message_queue_len` 峰值常超 5,000 的汇聚进程设 `process_flag(message_queue_data, off_heap)` 移出根集，变更后核验 Minor 停顿与碎片。
- [ ] **临时挂 `long_gc` / `large_heap` 抓停顿元凶**：排查毛刺时挂限流收集器 `erlang:system_monitor(Pid, [{long_gc, 50}, {large_heap, 1048576}])` 观察 5–10 分钟，记录 `initial_call`、`old_heap_size` 与 `mbuf_size`，结束即调 `system_monitor(undefined)` 卸载。
- [ ] **建立 `maximum heap size reached` 告警与基线**：为该日志配独立告警；单类进程每分钟超 5 次时区分恶意大包（前端限流）与词数口径偏紧（调大限额或流式拆分）。
- [ ] **识别 MSO 异常与升级前大报文回归压测**：OTP 升级前以 10–50 MB 最大报文连压 2 小时验 RSS 归还；遇进程退出卡死叠加 RSS 直线拉升时留 `gcore` 在 `gdb` 用 `etp` 核查 `off_heap` 是否成环，确保含 `#8104` / `#11425` 修复。

---

## 延伸阅读

- 本书相邻篇：[ERL-02 Binary 与 Refc 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)、[ERL-04 PCB 与 hibernate/0](./04-process-pcb-heap-stack-mailbox.md)、[ERL-05 信号队列与 off_heap 邮箱](./05-signals-mailbox-priority-receive.md)、[ERL-10 Dirty Scheduler 隔离池](./10-dirty-schedulers-nifs-ports.md)、[ERL-13 erts_alloc 与 Carrier 碎片](./13-erts-alloc-carriers-fragmentation.md)、[ERL-15 persistent_term 与字面量区](./15-persistent-term-atomics-literals.md)、[ERL-22 生产追踪与 Crash Dump](./22-tracing-recon-crash-dumps-observer.md)。
- 跨语言兄弟书：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)。

---

## 参考文献

[1] Erlang/OTP Team. `erts/emulator/beam/erl_gc.h` — `ERTS_POTENTIALLY_LONG_GC_HSIZE`, `move_cons`, `move_boxed` & `ERTS_IS_GC_DESIRED` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.h)

[2] Erlang/OTP Team. `erts/emulator/beam/erl_gc.c` — Generational Cheney Copying GC, `sweep_off_heap` & `max_heap_size` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_gc.c)

[3] Erlang/OTP Team. `erts/emulator/internal_doc/GarbageCollection.md` — Erlang Garbage Collector Architecture (OTP 29.2, 2017–2025) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/GarbageCollection.md](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/internal_doc/GarbageCollection.md)

[4] Erlang/OTP Team. `erts/emulator/beam/erl_process.h` — `struct process` Heap, Generation, MSO & `MAX_HEAP_SIZE_*` Flags (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.h)

[5] Erlang/OTP Team. `erts/emulator/beam/erl_process.c` — Dirty GC System Task Execution & Spawn Option Defaults (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_process.c)

[6] Erlang/OTP Team. `erts/emulator/beam/erl_vm.h` — `H_DEFAULT_SIZE = 233`, `VH_DEFAULT_SIZE = 32768` & `H_DEFAULT_MAX_SIZE = 0` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_vm.h)

[7] Erlang/OTP Team. `erts/emulator/beam/erl_init.c` — `erts_max_gen_gcs = 65535`, `ERL_FULLSWEEP_AFTER` & `+h*` Flags (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_init.c)

[8] Erlang/OTP Team. `erts/emulator/beam/erl_global_literals.c` — Global Shared Constant Literal Chunks (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_global_literals.c)

[9] Erlang/OTP Team. `erts/emulator/beam/global.h` — `erts_is_literal()` Inline Detection Dispatch (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/global.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/global.h)

[10] Erlang/OTP Team. `erts/emulator/beam/erl_alloc.h` — `erts_is_in_literal_range()` 64-bit Range & 32-bit Card-Mark Lookup (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_alloc.h)

[11] Erlang/OTP Team. `erts/emulator/sys/common/erl_mmap.h` — `ERTS_LITERAL_VIRTUAL_AREA_SIZE` (1 GiB Default Supercarrier) (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/sys/common/erl_mmap.h)

[12] Erlang/OTP Team. `erts/emulator/beam/erl_term.h` — `TAG_LITERAL_PTR = 0x4` & Primary Term Tags (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)

[13] Erlang/OTP Team. `erts/emulator/beam/erl_bits.h` — `BinRef`, `ErlSubBits` & `ERL_ONHEAP_BINARY_LIMIT = 64` (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bits.h)

[14] Erlang/OTP Team. `erts/emulator/beam/erl_message.h` — `struct erl_off_heap_header` & `ErlOffHeap` MSO List (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_message.h)

[15] Erlang/OTP Team. `erts/emulator/beam/bif.c` — `erts_internal_garbage_collect_1` Minor/Major GC BIF Dispatch (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)

[16] Erlang/OTP Team. `erts/emulator/beam/erl_bif_info.c` — `dirty_gc_limit` & Process GC Info BIFs (OTP 29.2, 2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_info.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_info.c)

[17] Erlang/OTP Team. `erlang` Module BIF Reference — `garbage_collect/0,1,2`, `process_flag/2` & `system_monitor/2` (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erlang.html](https://www.erlang.org/doc/apps/erts/erlang.html)

[18] Erlang/OTP Team. `erl` Emulator Command-Line Flags Reference — `+hms`, `+hmbs`, `+hmax*`, `+hmqd` & `+MIscs` (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/erts/erl_cmd.html](https://www.erlang.org/doc/apps/erts/erl_cmd.html)

[19] Erlang/OTP Team. `msacc` Microstate Accounting Reference — `gc` & `gc_full` States (OTP 29.2, 2026) [https://www.erlang.org/doc/apps/runtime_tools/msacc.html](https://www.erlang.org/doc/apps/runtime_tools/msacc.html)

[20] Erik Stenman. The BEAM Book — Memory Management, Generational GC & Off-Heap Binaries (2017–2025) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

[21] Fred Hebert. Stuff Goes Bad: Erlang in Anger — Memory Leaks, Binary Leaks & GC Diagnostics (2014–2024) [https://www.erlang-in-anger.com/](https://www.erlang-in-anger.com/)

[22] Fred Hebert. `recon` Library Reference — `recon:bin_leak/1` & `recon:proc_count/2` (2014–2026) [https://ferd.github.io/recon/recon.html](https://ferd.github.io/recon/recon.html)

[23] RabbitMQ Team. Reasoning About Memory Use — Per-Process Copying GC & Twice-Memory Spike (2025–2026) [https://www.rabbitmq.com/docs/memory-use](https://www.rabbitmq.com/docs/memory-use)

[24] Nick Vatamaniuc (Apache CouchDB) / Erlang/OTP Issue #8044. Rapid memory leak in OTP 25 (58 GB in 2 min) & circular MSO off-heap list (2024) [https://github.com/erlang/otp/issues/8044](https://github.com/erlang/otp/issues/8044)

[25] Sverker Eriksson / Erlang/OTP PR #8104. Fix circular offheap list bug in BeamAsm JIT runtime entry (2024) [https://github.com/erlang/otp/pull/8104](https://github.com/erlang/otp/pull/8104)

[26] Erlang/OTP Issue #11841. A process that keeps off-heap binaries alive does a major collection on every other GC (2026) [https://github.com/erlang/otp/issues/11841](https://github.com/erlang/otp/issues/11841)

[27] EMQX Issue #6406. Maximum heap size reached (`force_shutdown_policy` 8,388,608 words = 64 MiB) (2021–2022) [https://github.com/emqx/emqx/issues/6406](https://github.com/emqx/emqx/issues/6406)

[28] Erlang/OTP Issue #5889. Support vheap size limit for off-heap binaries bypassing `max_heap_size` (2022–2023) [https://github.com/erlang/otp/issues/5889](https://github.com/erlang/otp/issues/5889)

[29] Sverker Eriksson / Erlang/OTP PR #6345. Support including off-heap binaries (`include_shared_binaries`) in `max_heap_size` (2022–2023) [https://github.com/erlang/otp/pull/6345](https://github.com/erlang/otp/pull/6345)

[30] Erlang/OTP Issue #11404. `binary_to_term/1` trap after HeapFactory preallocation corrupts MSO off-heap list and crashes in `sweep_off_heap` (2026) [https://github.com/erlang/otp/issues/11404](https://github.com/erlang/otp/issues/11404)

---

上一篇：[ERL-11｜调度、抢占与外部边界｜分层时间轮、BIF Trapping 让出与 enif_select / socket I/O](./11-timers-bif-trapping-sys-io.md) · [目录](./README.md) · 下一篇：[ERL-13｜并发存储与内存回收｜erts_alloc 分配器家族、Carrier 迁移策略与内存碎片治理](./13-erts-alloc-carriers-fragmentation.md)
