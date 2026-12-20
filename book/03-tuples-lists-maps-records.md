# ERL-03｜值、进程与邮箱｜Tuple、List、Map（Flatmap/HAMT）与 OTP 29 Native Records

> **一句话**：BEAM 在不可变语义与每进程独立堆之上，用 2 词 Cons Cell 共享尾链、连续 Tuple 词数组、32 键内共享键元组的 Flatmap、33 键起 16 路位图压缩 HAMT，以及 OTP 29 原生 `RECORD_SUBTAG` 记录体，构建出五层分工清晰的聚合容器谱系。
>
> 🎯 **这篇文档解决什么问题**：把 Erlang/OTP 29.2 中 List、Tuple、Map（Flatmap 与 16-way HAMT）及 EEP 79 Native Records 的内存布局、更新拷贝成本、32 键临界跃迁、OTP 26 Atom 索引序、OTP 29 一致迭代序与 BeamAsm JIT 快路径拆解到源码行级，直接定位「小表越过 32 键后堆内存突跳」「高频 `setelement/3` 与左结合 `++` 推高 Minor GC」「JIT 单键更新退化、ETF 嵌套键损坏与构表卡死」三类生产顽疾。
>
> 使用方式：可顺读建立从单对象词数到百万进程内存模型的完整图景，也可直接对照末节 Runbook 按阈值排查线上容器膨胀与拷贝放大。源码路径核对于 Erlang/OTP 29.2（ERTS 17.1.3），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（不可变共享边界决定 List 与 Tuple 成本）**：64-bit BEAM 中，Cons Cell 严格占 2 词（16 B），头插 `[H | T]` 零拷贝复用尾链；而 `LHS ++ RHS` 复制全部 `LHS` [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_lists.c)，2,000 次单元素左结合 `++` 分配 4,002,000 词（30.53 MiB），是头插配 `lists:reverse/1`（8,000 词、62.50 KiB）的 500.25 倍。Tuple 占 $`N + 1`$ 词支持 $`O(1)`$ 下标读，但 `setelement/3` 通过 `sys_memcpy` 整块拷贝 $`N + 1`$ 词 [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)，对 1,000 元 Tuple 改写 500 次需拷 500,500 词（3.82 MiB），是同规模 HAMT 路径拷贝（21,311.5 词）的 23.48 倍。
- **结论 2（32 键是 Flatmap 与 16 路 HAMT 的内存悬崖）**：OTP 29.2 在 `erl_map.h` 锁定 `MAP_SMALL_MAP_LIMIT = 32`（DEBUG 为 3） [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.h)。不超过 32 键的 Flatmap 分离存放 `keys` 元组与连续值数组，共享 `keys` 时单实例边际仅 $`3 + N`$ 词。插入第 33 键触发重建为 16 路 HAMT 且丧失跨实例键共享：按 `ihash_mix64` 实算，33 键 HAMT 占 123 词（984 B，稀疏系数 $`F = 1.73`$，落入官方文档 $`[1.6, 1.8]`$ 区间 [[21]](https://www.erlang.org/doc/system/memory.html)），较 32 键共享 Flatmap（35 词、280 B）跳增至 3.51 倍。
- **结论 3（OTP 26 Atom 索引序与 OTP 29 一致迭代序收官 Map 演进）**：OTP 26 经 PR `#6151` 将 Flatmap 内部 Atom 排序改为内存索引差 `key_a - key_b` [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_utils.h)，32 键 Atom `maps:from_list/1` 从 1.60 us 降至 160.47 ns（提速 9.97 倍） [[25]](https://github.com/erlang/otp/pull/6151)，有序需求转由 `maps:iterator/2` 承接 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/maps.erl)。OTP 29 进一步统一 `erts_internal_map_next_3` 与 `hashmap_keys`/`hashmap_values` 遍历方向 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)，保证同一 Map 经所有迭代与推导接口产出完全一致的顺序 [[20]](https://www.erlang.org/blog/highlights-otp-29/)。
- **结论 4（OTP 29 EEP 79 Native Records 将记录压回 2 + N 词并消除 .hrl 耦合）**：Native Record 拥有独立头标签 `RECORD_SUBTAG = 0x7` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)。每个堆实例 `ErtsRecordInstance` 仅占 `2 + N` 词 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_record.h)，与传统元组记录持平；规范定义体 `ErtsRecordDefinition` 驻留模块字面量区全节点共享，33 字段仅占 35 词/实例（比 33 键 HAMT 省 71.54%），同时具备 `-export_record` 封装与热升级隔离 [[18]](https://www.erlang.org/eeps/eep-0079)。
- **结论 5（跨表示转换与 C/JIT 边界是生产故障高发区）**：BeamAsm JIT 单键 Map 更新跳过堆空间检查会诱发紧密循环堆碎片风暴，8 键更新慢至 3 键更新的 4.18 倍（54.7 ns 对 13.1 ns） [[26]](https://github.com/erlang/otp/issues/11981)；ETF 解码先建外层 HAMT 后排内层 Flatmap 会导致嵌套键哈希错位丢数据 [[27]](https://github.com/erlang/otp/issues/6496)；`maps:from_list/1` 的 YCF 协作让出路径遇超长畸形尾元素会因 `BIF_ERROR` 未展开永久挂死 [[28]](https://github.com/erlang/otp/issues/12383)。

从四维视角看，本篇在结构上剖解 Cons Cell、Tuple `ARITYVAL`、`flatmap_t`、16 路 HAMT 节点头与 `ErtsRecordInstance`/`ErtsRecordDefinition` 堆布局；在时序上追踪 `erts_maps_put` 32→33 键升级重建、`erts_hashmap_insert_down/up` 两阶段路径拷贝与 YCF 让出链条；在成本上用纯标准库复算脚本量化五种容器词占用、字节数与更新拷贝倍率；在演进上梳理 BEAM 从 Cons/Tuple、EEP 43 Maps、OTP 26 索引序到 OTP 29.2 EEP 79 原生记录与一致迭代序的四代变迁。

![BEAM 复合容器演进：从元组伪装到原生记录与一致迭代](assets/03-tuples-lists-maps-records/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `++` 与 `setelement/3` 会拖高 Minor GC？ | 2 词 Cons、`ErtsAppendContext`、`lists_reverse_onheap`、`sys_memcpy` | `erts_debug:size/1`、`flat_size/1` |
| 第 2 章 | 小表为何能共享键？OTP 26 键序为何变动？ | `flatmap_t` 分离 `keys`、同值 `HRelease`、`erts_cmp_flatmap_keys` | `map_to_tuple_keys/1`、`maps:iterator/2` |
| 第 3 章 | 超 32 键内存为何突跳？OTP 29 如何统一迭代序？ | 16 路 HAMT、`popcount`、两阶段路径拷贝、`erts_qsort` YCF | `erts_debug:map_info/1`、`term_type/1` |
| 第 4 章 | Native Records 怎么实现？五类容器怎么选？ | `RECORD_SUBTAG`、代码分代定义表、`instr_records.cpp` | `records:get_definition/2`、`is_record/1` |
| 第 5 章 | 单键变慢、ETF 丢键与构表挂死如何发生？ | `#11981`、`#6496`/`#6521`、`#12383` + 百万会话 32→33 算例 | `recon:proc_count/2`、`process_info/2` |
| 第 6 章 | 上线前与排障时按哪些阈值逐项排雷？ | 12 项量化检查、容器边界与版本补丁基线 | `erts_debug` / `recon` / `eprof` |

---

## 第 1 章 · List 与 Tuple 的底层布局：2 词 Cons Cell、共享尾链与连续词数组

### 1.1 2 词 Cons Cell、非正规列表与结构共享边界

BEAM 为非空列表保留了独立一级主标签 `TAG_PRIMARY_LIST = 0x1`（低 2 bit 为 `01`），无需 Boxed 头词即可直接寻址 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)。去掉低 2 bit 后的指针直指进程堆上连续两字：偏移 0 为表头 `CAR(x)`，偏移 1 为表尾 `CDR(x)`。64-bit 平台（`wordsize == 8`）下每个 Cons Cell 严格占 2 词（16 B）；空表 `[]` 为二级立即数 `_TAG_IMMED2_NIL`，占 0 堆词。

```c
/* erts/emulator/beam/erl_term.h:73,235-244 (OTP 29.2) */
#define TAG_PRIMARY_LIST 0x1
#define _unchecked_list_val(x) ((Eterm*) ((x) - TAG_PRIMARY_LIST))
#define CONS(hp, car, cdr) (CAR(hp)=(car), CDR(hp)=(cdr), make_list(hp))
#define CAR(x) ((x)[0])
#define CDR(x) ((x)[1])
```

官方文档 Memory Usage 将列表体积计为「1 词 + 每元素 1 词 + 各元素自身大小」 [[21]](https://www.erlang.org/doc/system/memory.html)：含 $`N`$ 个立即数的列表在进程堆占 $`2N`$ 词，加外部持有入口指针 1 词共 $`2N + 1`$ 词。若列表作为 charlist 存储文本，每字符占 1 词小整数加 1 词 `CDR` 共 16 B，1,000 字符消耗 16,000 B，相比 UTF-8 Binary 放大 16 倍。相反，非正规列表 `[A | B]` 仅用 2 词（16 B），比 3 词二元组 `{A, B}`（24 B）少占 33.3% 空间——ERTS 内部因此把 HAMT 叶子 `[K | V]`、迭代器 `[Path | Map]` 与记录槽 `[CanonicalDef | DefaultsTuple]` 全部压进 2 词 Cons Cell [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)[[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_record.h)。

不可变语义令进程堆指针恒从新对象指向旧对象，List 由此获得 $`O(1)`$ 头插零拷贝共享尾链（Structural Sharing） [[30]](https://github.com/happi/theBeamBook)：构造 `L2 = [0 | L1]` 只写 2 词。代价落在尾部修改与拼接：`LHS ++ RHS`（`lists:append/2` [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/lists.erl)）无法改写原表末端的 `NIL`，只能整段复制 `LHS` 再把新尾指针指向 `RHS`（且历史原因不检验 `RHS` 是否为列表，`[1, 2] ++ 3` 静默产出 `[1, 2 | 3]`） [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_lists.c)。

![List 共享尾链与 Tuple 扁平数组决定读写拷贝边界](assets/03-tuples-lists-maps-records/fig-02.svg)

`lib/stdlib/src/lists.erl:251–253` 的 `lists:append/1` 采用右结合递归 `H ++ append(T)`，每个子表只拷贝一次 [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/lists.erl)。一旦在循环里写出左结合 `Acc ++ [X]`，第 $`i`$ 步需复制已累积的 $`i`$ 个节点与 1 个尾节点。对 $`M = 2,000`$ 次追加，累计分配 Cons Cell 为

$$
C_{\text{append}}(M) = \sum_{i=0}^{M-1} (i + 1) = \frac{M(M+1)}{2} = 2{,}001{,}000 \text{ cells}
$$

即 4,002,000 词（30.53 MiB）临时堆垃圾；即便改成每批 50 元素的 100 次分块 `++`，仅 `LHS` 拷贝仍达 247,500 节点（495,000 词、3,867.19 KiB）。OTP 29.2 在 `erl_bif_lists.c:47–240` 为 `++` 实现了基于 Magic Binary 的让出上下文 `ErtsAppendContext`（常规拷贝按 `lists_append_onheap` 60 节点/归约、`lists_append_alloc` 40 节点/归约扣费；当 `RHS == []` 时走 `append_empty_rhs` 按 `ELEMENTS_PER_RED = 32` 仅验正规后零拷贝返回原表），可防止超长拼接锁死调度器，却消除不了单进程自身的 $`O(M^2)`$ 堆垃圾。

### 1.2 `lists:reverse/2` 双轨分配、`lists:sort/1` 与 `lists:keyfind/3` 上限

标准解法是循环头插 `[H | Acc]` 加收尾 `lists:reverse/1` [[23]](https://www.erlang.org/doc/system/commoncaveats.html)。$`M = 2,000`$ 时头插与反转各分配 2,000 节点，总计 8,000 词（62.50 KiB），比左结合 `++` 减少 500.25 倍。`erl_bif_lists.c:1160–1263` 的 `lists_reverse_2` 采用双轨分配 [[8]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_lists.c)：

1. **快路径 `lists_reverse_onheap`**：当 `HeapWordsLeft(c_p) > 8` 时，不预扫链表长度，直接利用空闲堆顶边读边倒序写入 Cons Cell（`CELLS_PER_RED = 60`）。
2. **慢路径 `lists_reverse_alloc`**：堆顶填满且归约有余时，按剩余归约上限前瞻扫描长度，一次性 `HAlloc` 成批反转；归约耗尽则以剩余链表和已反转尾链执行 `BIF_TRAP2` 协作让出。

同样契合链表顺序访问的 `lists:sort/1`（`lists.erl:1079–1141`）使用稳定自然归并排序，最坏 $`O(N \log N)`$ [[15]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/lists.erl)。但任何基于 Proplist 的按键查询都躲不开线性扫描与缓存未命中：`erl_bif_lists.c:1302–1370` 的 `keyfind` 虽为小整数与立即数做了特化循环，单次仍最多扫描 `max_iter = 10 * CONTEXT_REDS = 40,000` 个节点即触发 `BIF_TRAP3` 让出，高频按键查表场景不宜使用 Proplist。

### 1.3 Tuple 扁平数组、`setelement/3` 全拷与传统元组记录局限

Tuple 带有二级主标签 `TAG_PRIMARY_BOXED = 0x2`，指向堆上连续内存块：首词为 `ARITYVAL_SUBTAG = 0x0` 头部（高位存元数 `arity`），随后紧跟 $`N`$ 个连续槽位 `ptr[1] .. ptr[N]` [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)。

```text
64-bit Tuple 堆布局（TAG_PRIMARY_BOXED = 0x2 -> ptr）
┌───────────────────────────┬─────────┬─────────┬─────┬─────────┐
│ arity (24b) | 0000 | 00   │  Elem1  │  Elem2  │ ... │  ElemN  │
│  _TAG_HEADER_ARITYVAL     │ ptr[1]  │ ptr[2]  │     │ ptr[N]  │
└───────────────────────────┴─────────┴─────────┴─────┴─────────┘
  纯堆占用 = 1 + N 词（空元组 {} 复用 ERTS_GLOBAL_LIT_EMPTY_TUPLE，占 0 进程堆词）
```

OTP 29.2 在 `erl_term.h:322` 限定最大元数为 `MAX_ARITYVAL = (1 << 24) - 1 = 16,777,215`；空元组 `{}` 由 `make_tuple_2` 直接返回全局常量 `ERTS_GLOBAL_LIT_EMPTY_TUPLE` [[9]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)。`element/2` 经一次边界检查与基址寻址达到 $`O(1)`$，但 `bif.c:2976–3002` 的 `setelement_3` 每次改写单槽都得申请整块 `N + 1` 词并执行全量 `sys_memcpy`：

```c
/* erts/emulator/beam/bif.c:2988-3001 (OTP 29.2) */
ptr  = tuple_val(BIF_ARG_2);
ix   = signed_val(BIF_ARG_1);
size = arityval(*ptr) + 1;
if ((ix < 1) || (ix >= size)) goto error;
hp = HAlloc(BIF_P, size);
sys_memcpy(hp, ptr, sizeof(Eterm) * size);
hp[ix] = BIF_ARG_3;
BIF_RET(make_tuple(hp));
```

对 1,000 元大 Tuple 连续执行 500 次 `setelement/3` 会复制 500,500 词（3.82 MiB）垃圾内存 [[23]](https://www.erlang.org/doc/system/commoncaveats.html)。传统 `-record(user, {id, name, role}).` 仅在编译期展开为 `{user, Id, Name, Role}`，占 `N + 2` 词，虽读写紧凑，却存在三项硬伤：运行时与普通 Tuple 无法区分（`is_tuple/1` 为真）；共享 `.hrl` 增删字段后全引用模块须同步重编，热升级极易因元数错位崩溃；字段完全对外裸露，缺乏模块封装。

---

## 第 2 章 · Flatmap（小表）与共享 Keys Tuple：32 键以内的空间密码与 OTP 26 排序重构

### 2.1 `flatmap_t` 三词头部与分离存储布局

EEP 43 在 OTP 17 引入原生 Map [[17]](https://www.erlang.org/eeps/eep-0043)，OTP 18 起定型为「小表 Flatmap + 大表 16 路 HAMT」双引擎 [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.h)。在 `erl_term.h:144` 中，Map 占 Boxed 头子标签 `MAP_SUBTAG = 0xB`（`1011`），紧邻其上的 2 bit 编码 4 种内部子类型 `mtype`，高 16 位留作 HAMT 位图：

```text
Map Header Word（erl_map.h:155-166, OTP 29.2）
┌────────────────────────┬───────────┬────────┬────────┬────┐
│  val : 16 bit          │ arity: 8b │ mtype  │  1011  │ 00 │
│  (bitmap 或 0x0)       │ (头内元数) │  2 bit │  MAP   │HDR │
└────────────────────────┴───────────┴────────┴────────┴────┘
  00 = Flatmap 头 | 01 = HAMT 位图内部节点 | 10 = HAMT 满数组根(0xffff) | 11 = HAMT 位图根
```

当键数 $`N \le \text{MAP\_SMALL\_MAP\_LIMIT}`$（32，DEBUG 为 3）时一律使用 Flatmap。Flatmap 将键与值分离：键独立存成一只有序 Tuple，值紧贴在 3 词 `flatmap_t` 头部之后连续排列：

```c
/* erts/emulator/beam/erl_map.h:57-61 (OTP 29.2) */
typedef struct flatmap_s {
    Eterm thing_word;   /* MAP_HEADER_FLATMAP */
    Uint  size;         /* 0 <= N <= 32 */
    Eterm keys;         /* 指向 {K1, ..., Kn} 的普通 Tuple */
} flatmap_t;
/* 紧随其后为 Eterm V1 .. Vn */
```

以 64-bit 立即数键值计，头部加值体占 `3 + N` 词，独立 `keys` 元组占 `1 + N` 词（`N = 0` 时复用全局空元组占 0 堆词），非共享总计 `4 + 2N` 词（加 1 词外部句柄即官方 Memory Usage 的「5 词 + 全部键值」 [[21]](https://www.erlang.org/doc/system/memory.html)）。只要键集不变，多只同构实例即可共用同一 `keys` 元组，单实例边际堆占用压至 `3 + N` 词：`N = 16` 从 36 词降至 19 词（压缩 47.22%），`N = 32` 从 68 词降至 35 词（280 B），仅比传统元组记录（34 词）多 1 词。若键元组源自编译期字面量模板，它会驻留在模块只读字面量区，跨进程发送消息同样免拷贝共享；若经运行期动态拼装在进程堆上，跨进程发消息时会触发键元组深拷贝。

![共享键元组与规范记录定义把元数据开销摊薄到跨实例零复制](assets/03-tuples-lists-maps-records/fig-03.svg)

### 2.2 `erts_maps_update` / `erts_maps_put` 乐观路径、No-op 快退与临界重建

`erts_maps_get`（`erl_map.c:186–218`）对不超过 32 键的 Flatmap 刻意采用线性扫描而非二分查找 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)：立即数键仅做连续寄存器相等比对 `ks[i] == key`，至多扫 4 条 64 B 缓存行，比跳跃式二分更快；非立即数键才走精确等价 `EQ(ks[i], key)`（`=:=` 语义，`0` 与 `0.0` 为不同键）。

更新路径 `erts_maps_update`（`M#{K := V}`，`erl_map.c:2036–2094`）与 `erts_maps_put`（`M#{K => V}`，`erl_map.c:2105–2229`）围绕「假设键集不变」构造了四段快速路径：

```c
/* erts/emulator/beam/erl_map.c:2055-2093 (OTP 29.2, 节选) */
hp  = HAlloc(p, MAP_HEADER_FLATMAP_SZ + n); /* 乐观预分配 3+n 词 */
shp = hp;
*hp++ = MAP_HEADER_FLATMAP; *hp++ = n; *hp++ = mp->keys;
for (i = 0; i < n; i++) {
    if (ks[i] == key) goto found_key;
    *hp++ = *vs++;
}
HRelease(p, shp + MAP_HEADER_FLATMAP_SZ + n, shp);
return 0;
found_key:
if (*vs == value) {                         /* 同值零拷贝快退 */
    HRelease(p, shp + MAP_HEADER_FLATMAP_SZ + n, shp);
    *res = map;
} else {
    *hp++ = value; vs++;
    if (++i < n) sys_memcpy(hp, vs, (n - i) * sizeof(Eterm));
    *res = make_flatmap(shp);
}
```

1. **一趟完成扫描与值复制**：先按 `3 + n` 词预分配并直拷 `mp->keys` 指针，扫描前半段顺手拷值，命中后写新值再 `sys_memcpy` 剩余尾部。
2. **同值零分配快退**：命中后判 `*vs == value`（按位相等），未变更则立即 `HRelease` 回退堆顶并返回原 `map` [[19]](https://www.erlang.org/blog/otp-26-highlights/)。
3. **小表新增键的原位复用与 1 词填充**：`erts_maps_put` 遇新键且 `n < 32` 时，新 `keys` 元组需 `n + 2` 词，恰好放进刚预分配在 `shp` 的 `3 + n` 词空间里，末尾剩余 1 词写入 GC 可跳过的 `erts_write_heap_filler(shp, 1)`，再 `HAlloc(p, 3 + n + 1)` 写入新 Flatmap，总计分配 `2n + 7` 词（如 `n = 8` 占 23 词、`n = 16` 占 39 词）。
4. **32→33 键升级与删除合并**：遇新键且 `n >= 32` 时，`HRelease` 退回 35 词并调用 `erts_hashmap_from_ks_and_vs_extra` 重建 33 键 HAMT。类似地，`erts_maps_take`（`erl_map.c:1943–2034`）删空末键时复用全局空元组、未命中则 `HRelease` 原样返回；`flatmap_merge`（`erl_map.c:1286–1395`）双指针线性归并并在合并后 `n > 32` 时即时升级为 HAMT。

![单键写入在 32 键临界点释放预分配堆并重建 HAMT](assets/03-tuples-lists-maps-records/fig-04.svg)

因此 Efficiency Guide 给出三条实操建议：建表时以字面量一次性列出全部键以把键元组固化进只读字面量区；更新已有键优先用 `:=` 避免拼错静默扩键丢共享；只改少数键时避免调用会经 `maps:from_list/1` 整表重建的 `maps:map/2` [[22]](https://www.erlang.org/doc/system/maps.html)。

### 2.3 OTP 26 Atom 索引序重构（PR `#6151`）与有序迭代器

OTP 25 及之前，Flatmap 按标准 Erlang term 字典序排列 `keys`，比较两个 Atom 需查全局 Atom 表逐字节比对，既拖慢建表与合并，又令不少测试误把小表碰巧呈现的字母序当成语言保证。OTP 26 合入 José Valim 的 PR `#6151`（`OTP-18414`） [[19]](https://www.erlang.org/blog/otp-26-highlights/)[[25]](https://github.com/erlang/otp/pull/6151)，在 `erl_utils.h:267–272` 将 Atom 键比较简化为 64-bit 立即数相减 [[6]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_utils.h)：

```c
/* erts/emulator/beam/erl_utils.h:267-272 (OTP 29.2) */
ERTS_GLB_INLINE Sint erts_cmp_flatmap_keys(Eterm key_a, Eterm key_b) {
    if (is_atom(key_a) && is_atom(key_b)) return key_a - key_b;
    return erts_cmp(key_a, key_b, 1, 0);
}
```

PR `#6151` 实测构建 32 键 `atom-INDEX` 小表时，`maps:from_list/1` 从 1.60 us（624.32 K ops/s）降至 160.47 ns（6.23 M ops/s），提速 9.97 倍 [[25]](https://github.com/erlang/otp/pull/6151)。语言层面的 `<`/`>` 比较仍保持独立词法全序，分布传输与 ETS 按目标节点本地顺序归位；但并行加载使每次启动 VM 的 Atom 索引不可预测，OTP 26 同步提供 `maps:iterator/2`（支持 `undefined`、`ordered`、`reversed` 与自定义比较器）及 `io:format` 的 `~k`/`~K` 修饰符 [[14]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/maps.erl)[[19]](https://www.erlang.org/blog/otp-26-highlights/)。`maps:iterator(M, ordered)` 先对 `maps:keys(M)` 执行 $`O(N \log N)`$ 归并排序包装为 `[SortedKeys | M]`，再于 `erts_internal_map_next_3` 按 `ORDERED_ITER_FACTOR = 32` 分批取键并让出 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)，仅在规范序列化与摘要签名时启用即可。

---

## 第 3 章 · 16 路 HAMT（大表）：位图压缩、路径拷贝与 OTP 29 一致迭代序

### 3.1 64-bit `erts_map_hash` 与 16 路位图压缩节点

键数超过 32 后，ERTS 将 Map 切换为 16 路 Hash Array Mapped Trie（HAMT） [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.h)。键哈希由 `erl_term_hashing.c:2301–2319` 的 `erts_map_hash`（封装 `erts_internal_hash`）产出：立即数键直接执行 64-bit MurmurHash3 终混 `ihash_mix64` [[7]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.c)。BeamAsm x86-64 JIT 在 `instr_map.cpp:41–82` 将该终混手工展开为内联汇编，借 `mulx` 完成两次 64-bit 乘法免去 C 调用 [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_map.cpp)：

```text
emit_internal_hash_helper (x86-64 BeamAsm, instr_map.cpp:52-77)
  h = key ^ (key >> 33)
  h = (h * 0xFF51AFD7ED558CCDull) ^ ((h * 0xFF51AFD7ED558CCDull) >> 33)
  h = (h * 0xC4CEB9FE1A85EC53ull) ^ ((h * 0xC4CEB9FE1A85EC53ull) >> 33)
```

每下沉一层取最低 4 bit 作为分支下标（`hashmap_index(hx) = hx & 0xf`），随后右移 4 bit，因此 64-bit 平台最大哈希层深严格封顶为

$$
\text{HAMT\_MAX\_LEVEL} = \frac{\text{sizeof}(\text{erts\_ihash\_t}) \times 8}{4} = \frac{64}{4} = 16
$$

（32-bit 平台为 8 层）。每个节点把 16-bit 存在位图塞进头词高 16 位 `val:16`，只为置 1 分支分配槽位，共分五类节点：
- **叶子（Leaf）**：2 词 Cons Cell `[Key | Value]`，靠一级标签 `is_list(node)` 一步识别。
- **位图内部节点（`HAMT_SUBTAG_NODE_BITMAP`，`01`）**：占 `1 + k` 词（`k = popcount(bitmap)`）。
- **位图根节点（`HAMT_SUBTAG_HEAD_BITMAP`，`11`）**：多 1 词 `Uint size` 使 `map_size/1` 恒为 $`O(1)`$，占 `2 + k` 词。
- **满数组根节点（`HAMT_SUBTAG_HEAD_ARRAY`，`10`）**：根节点 16 槽全满（`bitmap == 0xffff`）时固定 18 词（`HAMT_HEAD_ARRAY_SZ`），跳过 `popcount` 直接索引。
- **碰撞节点（Collision Node）**：64 bit 哈希耗尽抵达 16 层后退化为普通 Tuple（`make_arityval(k)`，占 `1 + k` 词），按 Map 键序存放叶子 Cons Cell 并线性比对。

![16 路 HAMT 用位图压缩与路径拷贝换取大表对数更新](assets/03-tuples-lists-maps-records/fig-05.svg)

### 3.2 `popcount` 位图索引、两阶段路径拷贝与删除退化

`erts_hashmap_get`（`erl_map.c:2424–2475`）用硬件 `POPCNT`（`__builtin_popcountl`）把逻辑槽 `ix` 映射到紧凑槽位 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)：

```c
/* erts/emulator/beam/erl_map.c:2440-2455 (OTP 29.2) */
hval = MAP_HEADER_VAL(hdr);
ix   = hashmap_index(hx);
if (hval != 0xffff) {
    bp = 1 << ix;
    if (!(bp & hval)) return NULL;
    ix = hashmap_bitcount(hval & (bp - 1));
}
node = ptr[ix + 1];
if (is_list(node)) {
    ptr = list_val(node);
    return EQ(CAR(ptr), key) ? &(CDR(ptr)) : NULL;
}
```

不可变更新与插入（`erts_hashmap_insert`，`erl_map.c:2477–2792`）分两阶段执行：下行阶段 `erts_hashmap_insert_down` 沿路径将途经节点与位图压入 `ErtsEStack` 并精确累加总需词数 `size`（同键同值直接置 `*sz = 0` 零拷贝返回；叶子冲突则恢复旧键哈希向下展开分叉层直至第 16 层碰撞元组）；上行阶段 `erts_hashmap_insert_up` 一次性 `HAlloc(p, size)`，写出 2 词新叶并逐层浅拷贝路径节点，其余 15 棵子树全部共享（根节点位图凑满 `0xffff` 即自动转为 `HEAD_ARRAY`）。

删除路径 `hashmap_delete`（`erl_map.c:2881–3035`）在每次成功删键后检查 `n = hashmap_size(map) - 1`：只要 `n <= 32`，立即销毁路径栈，分配 `3 + 1 + 2 * n` 词遍历抽出剩余 32 对键值并排序退化回 Flatmap。32 与 33 之间没有滞回带，围绕该边界反复增删会在每一步触发全量 HAMT 重建与扁平排序。

![Map 随键数在空表、Flatmap 与 HAMT 间自动升降](assets/03-tuples-lists-maps-records/fig-06.svg)

### 3.3 `erts_qsort` 批量建树、32→33 键跃迁与 OTP 29 一致迭代序

批量建表（`maps:from_list/1`、`maps:from_keys/2` 与 32→33 键升级）在 `hashmap_from_unsorted_array`（`erl_map.c:764–824`）走排序直建路径：先由 `swizzle_map_hash`（`erl_map.c:4170–4179`）做字节反转与半字节交换，将低位先消费的哈希转成高位先比的字典序；再用 YCF 生成的可让出三路快排 `erts_qsort`（`utils.c:3626–3674`，子区间不超 `qsort_cut_off = 16` 转插入排序）排序去重后单遍自底向上直建紧凑 Trie，其中 `maps_from_list_1` 每 40 迭代计 1 归约、`maps_keys_1` 每 15 迭代计 1 归约 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)[[10]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/utils.c)。

按 OTP 29.2 真实 `ihash_mix64` 与 16 路 HAMT 布局复算（完整模型见 `calc/03.py`），不同项数下纯进程堆词占用（立即数，64-bit 每词 8 B）与单键更新拷贝词数如下：

| 项数 $`N`$ | List | Tuple | 元组/原生记录 | Flatmap（非共享） | Flatmap（共享键） | HAMT（实算 / 估算） | 稀疏系数 $`F`$ | Tuple vs HAMT 单键更新 |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 0 | 0 | 2 | 3 | 3 | - | - | - |
| 8 | 16 | 9 | 10 | 20 | 11 | - | - | 9 词 vs Flatmap 11 词 |
| 16 | 32 | 17 | 18 | 36 | 19 | - | - | 17 词 vs Flatmap 19 词 |
| 32 | 64 | 33 | 34 | 68 | 35 | - | - | 33 词 vs Flatmap 35 词 |
| 33 | 66 | 34 | 35 | - | - | 123 / 125 | 1.73 | 34 词 vs HAMT 21.2 词（1.60x） |
| 64 | 128 | 65 | 66 | - | - | 234 / 243 | 1.66 | 65 词 vs HAMT 26.3 词（2.47x） |
| 128 | 256 | 129 | 130 | - | - | 462 / 486 | 1.61 | 129 词 vs HAMT 29.6 词（4.36x） |
| 1,000 | 2,000 | 1,001 | 1,002 | - | - | 3,712 / 3,800 | 1.71 | 1,001 词 vs HAMT 42.6 词（23.48x） |

`erl_map.h:226–242` 的预算公式为 `3 * N + (2 * N * 4) / 10 = 3.8 N` 词（实测每键约 0.35 个内部节点） [[2]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.h)；实算 `N = 33` 形成 12 个节点（1 根 + 11 内部），总占 123 词（984 B，$`F = 1.73`$），精准落入官方文档 $`[1.6, 1.8]`$ 区间（118.8–125.4 词） [[21]](https://www.erlang.org/doc/system/memory.html)。跨过 32 键时，非共享 Flatmap 堆占跳增 +80.9%（1.81x），共享键 Flatmap 更是跳增 +251.4%（3.51x）；而在更新侧，`N = 33` 单键拷贝均值仅 21.2 词（深 2.00 层），到 `N = 1,000` 平均深 3.21 层仅拷 42.6 词，比 `setelement/3` 少 23.48 倍。

在遍历一致性方面，OTP 28 及之前同一只 33 键 HAMT 调用 `maps:keys/1`、`maps:to_list/1` 与 `maps:iterator/1` 会返回不同键序，且受剩余归约 `BIF_P->fcalls / 4` 影响。OTP 29 统一了全部入口 [[3]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)[[20]](https://www.erlang.org/blog/highlights-otp-29/)：`hashmap_keys`/`hashmap_values`（`erl_map.c:2801–2878`）反向弹叶配 `CONS` 头插生成前向列表；`erts_internal_map_next_3`（`erl_map.c:3631–3897`）用每层 4 bit 路径游标（首轮封顶 32 项防堆浪费）维持有界内存，其 `iterator` 模式前向遍历并原地回填尾指针摆脱归约干扰，`list` 模式反向遍历配 `CONS` 头插，确保 `maps:keys/1`、`maps:values/1`、`maps:to_list/1`、`maps:iterator/1` 与 Map 推导对同一 Map 永远产出完全一致的遍历序。

---

## 第 4 章 · OTP 29 EEP 79 Native Records：真正的运行时记录类型与五种容器选型

### 4.1 独立 `RECORD_SUBTAG = 0x7` 与模块封装语义

OTP 29.0 落地了 Björn Gustavsson 等人起草的 EEP 79 Native Records（`PR #10617`），在 `erl_term.h:107,139,1445` 启用 `RECORD_SUBTAG = 0x7`（`0111`）和术语全序等级 `RECORD_DEF = 0x04`（介于 `MAP_DEF` 与 `TUPLE_DEF` 之间），使记录首次成为真运行时类型 [[1]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)[[18]](https://www.erlang.org/eeps/eep-0079)。声明时在 `-record` 上加 `#` 且归属具体模块（不入 `.hrl`），字段默认私有，跨模块读写须显式 `-export_record([Name])` [[20]](https://www.erlang.org/blog/highlights-otp-29/)：

```erlang
-module(session).
-export([new/2, touch/2]).
-export_record([state]).

-record #state{
    uid :: pos_integer(),
    last_seen = 0 :: non_neg_integer(),
    flags = #{} :: map()
}.

new(Uid, Now) -> #state{uid = Uid, last_seen = Now}.
touch(S, Now) -> S#state{last_seen = Now}.
```

新守卫 BIF `is_record/1` 仅对 Native Record 返回 `true`，而 `is_tuple/1` 与 `is_map/1` 均返回 `false`，彻底割断元组冒充记录的历史隐患 [[18]](https://www.erlang.org/eeps/eep-0079)。

### 4.2 `ErtsRecordInstance` 与 `ErtsRecordDefinition` 源码布局

打开 `erts/emulator/beam/erl_record.h:30–78`，Native Record 通过「2 词瘦实例 + 代码分代规范定义表」兼得了低内存与热升级解耦 [[4]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_record.h)：

```c
/* erts/emulator/beam/erl_record.h:30-71 (OTP 29.2) */
typedef struct {
    Eterm module, name;
    Eterm definitions[ERTS_ADDRESSV_SIZE]; /* 字面量 Cons: [CanonicalDef | Defaults] */
} ErtsRecordEntry;

typedef struct {                           /* 伪装 Tuple 头简化 GC，不暴露给用户 */
    Eterm thing_word;
    Eterm field_order;                     /* 声明序 -> 排序下标映射 Tuple */
    Eterm hash;                            /* 按声明序预计算的 phash2 哈希 */
    Eterm module, name, is_exported;
    Eterm keys[];                          /* 按 erts_cmp_flatmap_keys 排序 */
} ErtsRecordDefinition;

typedef struct {                           /* 进程堆实例，仅 2 + FieldCount 词 */
    Eterm thing_word;                      /* RECORD_SUBTAG (0x7) */
    Eterm record_definition;               /* 指向规范 ErtsRecordDefinition */
    Eterm values[];                        /* 与 defp->keys[] 对齐的值数组 */
} ErtsRecordInstance;
```

核心运行机制落在 `erl_record.c` 五处设计 [[5]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_record.c)：
1. **单实例严格 `2 + N` 词**：与传统元组记录一字不差，比共享键 Flatmap 再省 1 词。33 字段实例仅占 35 词（280 B），全节点共享的 `ErtsRecordDefinition` 加 `field_order` 合计 73 词（584 B）驻留模块字面量区，百万进程收发零元数据拷贝。
2. **伪装 Tuple 简化 GC**：定义体打上 `ARITYVAL` 头词，直接复用分代 GC 与字面量区现有 Tuple 扫描逻辑。
3. **代码分代暂存表与规范归并**：全节点维护基于 `erl_code_staged.h` 的记录注册表（`RECORD_INITIAL_SIZE = 4000`、`RECORD_LIMIT = 524,288`），随模块热加载原子切换 `code_ix`，旧版实例仍持旧定义体独立存活。经 ETF（`RECORD_EXT = 'C'`，十进制 67 [[11]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.h)）或反射构造时，`erts_canonical_record_def` 比对全部字段并归并回全节点唯一规范指针。
4. **复用 Flatmap 键序实现 $`O(F)`$ 单遍归并**：`keys[]` 沿用 `erts_cmp_flatmap_keys` 顺序（`defp->hash` 在 `qsort` 重排前按声明序 `make_hash2` 预计算以保跨节点哈希稳定）。因此 `erl_get_record_elements`、`erl_update_native_record`（堆满前用 `reg[live] = src` 保活原记录再 GC）与 `records_update_4` 接收 Flatmap 更新源时，全部双指针单遍线性归并，零排序、零哈希。
5. **`catch` 哨兵标记必填项**：默认元组中无默认值字段写入 `catch` 标记，创建时缺失暂记 `EXC_NOVALUE`，且非法字段 `EXC_BADFIELD` 优先级更高。

### 4.3 BeamAsm 快路径、反射边界与五类容器选型

BeamAsm x86-64 JIT 在 `instr_records.cpp:30–112` 为 `is_any_native_record`、`is_native_record` 与 `is_record_accessible` 生成零 C 调用内联偏移比对 [[13]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_records.cpp)。STDLIB 配套 `records` 反射模块（`lib/stdlib/src/records.erl`）提供 `get/2`、`create/4`、`update/4`、`get_definition/2` 等 8 个 BIF，但文档明示仅用于调试器、打印与工具链——其中 `records:create/4` 每次都在进程堆临时构造整份定义体并向 `ERTS_ALC_T_TMP` 申请数组跑 libc `qsort`，绝不适合热路径 [[16]](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/records.erl)[[24]](https://www.erlang.org/doc/apps/stdlib/records.html)。此外，Native Records 在 OTP 29 仍标为实验特性，`debugger`、`erl_interface`、`jinterface` 与 NIF 尚未补齐支持，且旧节点不识别 `RECORD_EXT = 'C'` [[18]](https://www.erlang.org/eeps/eep-0079)[[20]](https://www.erlang.org/blog/highlights-otp-29/)。

![五类聚合容器横向对照：堆词、共享与更新拷贝各有边界](assets/03-tuples-lists-maps-records/fig-07.svg)

工程选型可按四问逐层收敛：顺序流与栈式归集走 List（头插加 `lists:reverse/1`，双端队列用 `queue`）；固定字段高密度长寿实体在纯 OTP 29 模块内评估 Native Record（2 + N 词），需稳定 ABI 或兼容旧节点/NIF 时用模块私有元组记录或 2–8 元短 Tuple；动态键且稳守 32 键以内用字面量模板 Flatmap 并优先 `:=`；超 32 键高频更新走 16 路 HAMT（跨进程只读大配置则移入 ETS 或 `persistent_term`）。

![BEAM 聚合容器选型四问：先看键集合与规模，再定结构](assets/03-tuples-lists-maps-records/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：JIT 碎片风暴、ETF 损坏大表与 YCF 构表卡死

复合容器的线上事故往往爆发在运行时三条隐蔽接缝上：BeamAsm JIT 共享片段与堆空间检查的断口、ETF 反序列化顺序与双表示不变量的冲突，以及 YCF 协作让出状态机与 C 错误宏的交互盲区。

![三类 Map 线上故障链路：碎片风暴、乱序哈希与构表卡死](assets/03-tuples-lists-maps-records/fig-09.svg)

### 5.1 【公开事故】Erlang/OTP BeamAsm JIT 单键 Map 更新绕过堆检查引发堆碎片风暴（`#11981`，2026）

- **背景与现象**：2026 年 10 月 29 日，José Valim 在 `erlang/otp#11981` 报告：默认堆尺寸下用 `M#{k4 := N}` 在紧密循环更新 8 键 Flatmap 的单键，耗时达同时更新 3 键（`M#{k1 := N, k4 := N, k8 := N}`）的 4.18 倍 [[26]](https://github.com/erlang/otp/issues/11981)。arm64（Apple M 系列，`master` `ffb927e043`，20,000,000 次迭代）实测：8 键 1 键 `:=` 为 54.7 ns/op、3 键仅 13.1 ns/op；32 键 1 键 `:=` 为 71.9 ns/op、3 键仅 22.7 ns/op（慢 3.17 倍）。
- **底层根因**：PR `#7713`（`2b227d7149`）为压缩单键更新机器码，在 x86-64 与 ARM64 JIT 中用 `emit_update_map_single_exact_body_shared` 直调 `erts_maps_update()`、`emit_update_map_single_assoc_shared` 直调 `erts_maps_put()` [[12]](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_map.cpp)。两条共享片段切入 C 前未检查剩余堆空间，返回时也缺乏 BIF/NIF 路径的 `ERTS_IS_GC_DESIRED` 钩子。一旦主堆写满，循环内每次 `HAlloc()` 均退回向 `eheap_alloc` 申请外挂堆碎片（`ErlHeapFragment`），在整个 4,000 归约时间片内持续累积直至 BIF 调用或切出才触发回收。
- **验证与缓解**：启动加 `+hms 1000000` 避开主堆打满后，单键更新回落至 8.5–15.8 ns/op；Lukas Larsson（`garazdawi`）确认属待修缺陷，前置 GC 检查原型（`X` 寄存器 `Live..Live+2` 保活）令 4 键从 48.7 ns 降至 10.6 ns（4.59x）、32 键从 71.9 ns 降至 16.7 ns（4.31x），堆充足时额外开销约 1 ns。补丁合入前，热循环合并多键更新或提高热点进程 `min_heap_size` 可立即缓解。

### 5.2 【公开事故】Erlang Distribution 与 `binary_to_term` 嵌套未排序 Flatmap 键致大 HAMT 静默损坏（`#6496` / `OTP-18343`，2022）

- **背景与现象**：2022 年 11 月 22 日，Andrew Bennett（`potatosalad`）在分布协议有状态属性测试中发现（`erlang/otp#6496` / `OTP-18343`）：当 `erl_interface` / `jinterface` 经 ETF `MAP_EXT`（116）编码发送一只超 32 键大 Map，且其中某键本身为未排序小 Map（如 `#{0.0 => [], 0 => []}`）时，`binary_to_term/1` 正常成功返回，但解出的大 Map 静默损坏——`maps:get/2,3` 查不到该键、模式匹配失配且 `erlang:display/1` 异常 [[27]](https://github.com/erlang/otp/issues/6496)。
- **底层根因**：Sverker Eriksson（`sverker`）定位到 `external.c` `dec_term()` 尾部后处理次序错误 [[29]](https://github.com/erlang/otp/pull/6521)：原逻辑先为全部大 Map 建 HAMT，再排序全部小 Flatmap。当未排序小 Flatmap 充当外层大 HAMT 键时，`erts_map_hash()` 按乱序内部布局算出错误哈希并放进错桶，随后第二步又把小 Flatmap 排成规范序，令后续查询彻底失联。
- **修复与启示**：PR `#6521`（OTP 25.2 / 24.3.4.11）改为自底向上单遍归位，确保内层小 Map 先排序、外层大表再哈希建树。异构节点互通时切勿假设对端 `MAP_EXT` 有序，并尽量避免以 Map 作大表键。

### 5.3 【公开事故】Erlang/OTP `maps:from_list/1` 处理超长畸形列表触发 YCF 无限死循环（`#12383`，2026）

- **背景与现象**：2026 年 12 月 8 日，`GRoguelon` 在 `erlang/otp#12383` 报告影响 OTP 24.0–29.2 的高危挂死：`maps:from_list(lists:duplicate(200000, {a, a}) ++ [x])` 不会抛 `badarg`，而是永久卡死并吃满一颗调度器核心（`is_process_alive(P)` 恒为 `true`）；将末尾改为 `{x, x}` 则毫秒完成 [[28]](https://github.com/erlang/otp/issues/12383)。
- **底层根因**：核对 OTP 29.2 源码 `erl_map.c:321–363, 605–615`：`maps:from_list/1` 走 YCF 可让出状态机（`iterations_per_red = 40`），200,000 项超过单时间片 160,000 迭代容量必然中途让出；恢复后撞见 `x` 跳入 `error: BIF_ERROR(p, BADARG);`，但 YCF 代码转换器不展开预处理器宏，漏掉 `BIF_ERROR` 内藏的 `return` 语句，破坏让出状态机导致 `erts_ycf_trap_driver` 陷入永久死循环。
- **工程防线**：短列表在首个时间片内直接报错极易绕过单测；在修复补丁落地前，对超过 100,000 项或不可信输入先在纯 Erlang 层校验二元组并限长，或改用分片 `maps:put/3` 折叠。

### 5.4 【示意】百万会话跨越 32 键红线并叠加 `++` 与大 Tuple 更新的堆内存与拷贝放大算例

以下为按机制构造的示意场景，数字为算例（全部数值由纯标准库脚本 `calc/03.py` 精确复算）。

设想一台 64-bit 长连接接入网关节点，常驻 1,000,000 个在线会话状态对象。初始版本每个会话用 32 键同构字面量 Flatmap 存储（立即数值，全节点共享字面量区 `keys` Tuple），单实例边际堆占 $`3 + 32 = 35`$ 词（280 B），总存活堆仅 267.03 MiB。新需求写入第 33 个灰度键 `State#{route_bucket => B}` 后触发三重放大：

1. **32→33 键内存悬崖**：第 33 键触发升级重建，按 `ihash_mix64` 实算每只 33 键 HAMT 含 12 个节点（1 根 + 11 内部）与 33 个 2 词叶，单实例从 35 词跃升至 123 词（984 B，+251.4%、3.51 倍），百万会话存活堆从 267.03 MiB 跃升至 938.42 MiB，仅增 1 字段即多吞 671.39 MiB（叠加分代 GC 复制双空间峰值，RSS 增量逼近 1.3 GiB）。
2. **迁移 OTP 29 Native Record**：改用 33 字段 `-record #session_state{...}.`，单实例 `ErtsRecordInstance` 仅占 `2 + 33 = 35` 词（280 B），73 词（584 B）定义体在字面量区全节点共享，百万会话总堆回落至 267.03 MiB，较 33 键 HAMT 节省 671.39 MiB（71.54%）。
3. **叠加拷贝放大对比**：同网关若对 2,000 条审计日志做左结合 `Log ++ [Ev]`，单次分配 4,002,000 词（30.53 MiB），改头插加 `lists:reverse/1` 仅 8,000 词（62.50 KiB，降 500.25 倍）；若另有一条本地路由表把 1,000 项装入 Tuple 并每轮做 500 次 `setelement/3`，单轮拷贝 500,500 词（3.82 MiB），换 1,000 键 HAMT 均值仅拷 21,311.5 词（166.5 KiB，降 23.48 倍）。

| 场景维度 | 反模式实现 | 堆分配 / 存活体积 | 优化实现 | 优化后体积 | 改善倍数 / 节省 |
|---|---|---:|---|---:|---:|
| 百万会话 33 字段状态 | 33 键 HAMT（由 32 键越界） | 938.42 MiB（123 词/个） | OTP 29 Native Record（或拆分 ≤32 键） | 267.03 MiB（35 词/个） | 节省 671.39 MiB（71.54%） |
| 2,000 次事件列表追加 | 循环左结合 `Acc ++ [Ev]` | 30.53 MiB（4,002,000 词） | `[Ev \| Acc]` + `lists:reverse/1` | 62.50 KiB（8,000 词） | 分配减少 500.25x |
| 1,000 项状态 500 次改写 | Tuple 反复 `setelement/3` | 3.82 MiB（500,500 词） | 1,000 键 16 路 HAMT | 166.5 KiB（21,311.5 词） | 拷贝减少 23.48x |

---

## 第 6 章 · Runbook：复合容器内存、拷贝与升级排雷清单

- [ ] **核查长寿进程状态 Map 是否跨过 32 键悬崖**：在热进程样本执行 `erts_internal:term_type(State)` 与 `map_size(State)`；量化阈值：常驻实例超 10,000 且 `map_size` 位于 30–36 或刚转 `hashmap` 即标红。处置：将低频扩展键折入单个子 Map、迁移为 OTP 29 Native Record，或在单测锁死键数上限不超 32，消除 32↔33 抖动。
- [ ] **审计同构 Flatmap 的 `keys` 元组共享率**：对 100 只同构小表样本对比 `erts_debug:size/1` 与 `erts_debug:flat_size/1`（辅以 `erts_internal:map_to_tuple_keys/1`）；量化阈值：16 键同构小表 `size / flat_size` 高于 0.70（理论全共享约 0.53）即未共享。处置：改用编译期字面量模板建表，已有键更新统一走 `:=`。
- [ ] **巡检大 HAMT 树深分布与碰撞节点**：对超 1,000 键核心大 Map 抽样运行 `erts_debug:map_info(Map)` 检查 `depth` 与 `collisions`；量化阈值：1,000 键表最大深度约 5、`collisions` 为 0；若 `collisions > 0` 或深度超 10 即触发核查。处置：审查键来源并在业务入口加键数上限保护。
- [ ] **捕获高频 `++` 与大 Tuple `setelement/3` 拷贝热点**：用 `recon:proc_count(memory, 10)` 与 `recon:proc_window(reductions, 10, 5000)` 锁定热点进程并短时跑 `eprof` 或 `garbage_collection` trace；量化阈值：单进程每秒 Minor GC 超 50 次且热点在 `erlang:'++'/2`、`lists:append/2` 或 `erlang:setelement/3`。处置：循环追加改头插加 `lists:reverse/1`，超 32 元高频更新 Tuple 换 HAMT 或 `array`。
- [ ] **排查 OTP 26+ 升级中隐式依赖 Flatmap 键序的用例**：在 3 次独立启动的 BEAM 节点交叉运行全量测试，检索对 `maps:to_list/1`、`maps:keys/1`、`maps:fold/3` 或 `~p` 做顺序断言的代码；量化阈值：3 次启动间出现任意 1 处顺序漂移即阻断上线。处置：需有序的序列化与签名摘要统一改用 `maps:iterator(M, ordered)` 或 `~kp`。
- [ ] **核验 OTP 29 一致迭代序对旧冗余拷贝的清理边界**：确认全集群彻底清空 OTP 28 及以下节点后，检索为对齐键值顺序而写的 `lists:unzip(maps:to_list(M))`；量化阈值：单次遍历超 10,000 键时中转多占 `5N` 词。处置：在无旧版混布前提下按需精简冗余中间列表。
- [ ] **排查 BeamAsm JIT 单键 Map 循环堆碎片风暴（`#11981`）**：采集高频单键 `M#{K := V}` / `M#{K => V}` 进程的 `process_info(Pid, [heap_size, total_heap_size, garbage_collection_info])` 与 `eheap_alloc` 碎片统计；量化阈值：`total_heap_size - heap_size` 持续超 `heap_size` 2 倍且单键延迟高于三键 3 倍以上。处置：跟踪升级含 `#11981` 修复的 OTP 版本，临时合并多键更新或提高 `min_heap_size`。
- [ ] **加装超长不可信列表直喂 `maps:from_list/1` 入口护栏（`#12383`）**：检索外部批量解码数据直传 `maps:from_list/1` 的入口并用 `recon:proc_window(reductions, 10, 3000)` 查长跑进程；量化阈值：列表长度可能超 100,000 且元素不可信即标红。处置：补丁落地前入口先用纯 Erlang 验二元组并限长，或分片 `maps:put/3` 折叠。
- [ ] **审计跨语言 ETF 节点互通与嵌套 Map 键风险（`#6496`）**：盘点所有 `erl_interface` / `jinterface` / 第三方 ETF 通信节点及 OTP 版本；量化阈值：存在 OTP 25.2 之前（或 24.3.4.11 之前）节点且允许 Map 作大表键即列高危。处置：升级至含 PR `#6521` 修复版本，并约定 Map 键仅用 Atom、Binary、Integer 或固定元组。
- [ ] **管控 OTP 29 Native Records 灰度试点范围**：引入 `-record #Name{...}` 前用 `records:get_definition(Mod, Name)` 核对字段与导出属性；量化阈值：涉及 `erl_interface`、`jinterface`、NIF 直访记录或与 OTP 28 旧节点组网（不认 `RECORD_EXT = 'C'`）的模块暂缓引入。处置：先限定在纯 OTP 29 节点私有模块状态灰度，待 OTP 30 稳定 ABI 后再外推。
- [ ] **拦截 `records` 反射模块进入业务热路径**：用 Xref 或 CI 规则扫描全库 `records:create/4`、`records:update/4`、`records:get/2` 调用点；量化阈值：除调试器与序列化基础设施外，业务热路径调用数保持为 0。处置：全部替换为原生 `#Mod:Name{}` 语法走 BeamAsm 内联检查。
- [ ] **建立 OTP 升级前复合容器微基准门禁**：跨版本升级前在预发环境运行对应 `calc/03.py` 的 Erlang 微基准（32/33 键内存、1 键对 3 键 `:=` 延迟、200,000 项 `maps:from_list/1` 畸形尾元素回归与 `flat_size/1` 抽检）；量化阈值：单键更新延迟回退超 15% 或同构状态堆增超 20% 即暂停放量。

---

## 延伸阅读

- [ERL-01｜值、进程与邮箱｜Eterm 位标记、立即数、Boxed 堆对象与全局 Atom 表](./01-eterm-tagging-box-atoms.md)：拆解 `TAG_PRIMARY_LIST`、`TAG_PRIMARY_BOXED` 与全局 Atom 表索引分配，承接 `erts_cmp_flatmap_keys` 索引序来源。
- [ERL-02｜值、进程与邮箱｜Binary 四种内部表示、Sub-binary 视图与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md)：说明 charlist 16 倍堆放大与 Refc Binary 堆外共享。
- [ERL-04｜值、进程与邮箱｜进程控制块 PCB、共享栈堆布局与 hibernate/0 瘦身](./04-process-pcb-heap-stack-mailbox.md)：展开 `HAlloc`/`HRelease` 所在的每进程栈堆布局与百万进程内存基线。
- [ERL-08｜编译与 BeamAsm JIT｜BeamAsm 原生 JIT：从解释器到 AsmJit 模板编译（OTP 24–29）](./08-beamasm-jit-x86-arm64.md)：深入 `instr_map.cpp` 与 `instr_records.cpp` 的 AsmJit 共享片段机制。
- [ERL-12｜并发存储与内存回收｜每进程分代复制 GC、Fullsweep 触发与 MSO 堆外清单](./12-per-process-gc-generational-mso.md)与[ERL-14｜并发存储与内存回收｜ETS 并发存储引擎：哈希/有序树、write_concurrency 与去中心化计数](./14-ets-concurrency-tables-decentralized.md)：剖析 `ErlHeapFragment` 合并、填充词跳过与跨进程共享存储替代路径。
- 兄弟书对照：[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)（Swiss Table map 与 Slice）、[《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/)（零成本 struct/enum 与 `HashMap`）、[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)（Compact Dict 与共享键表 `PyDictKeysObject`）。

## 参考文献

[1] Erlang/OTP. `erts/emulator/beam/erl_term.h` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term.h)

[2] Erlang/OTP. `erts/emulator/beam/erl_map.h` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.h)

[3] Erlang/OTP. `erts/emulator/beam/erl_map.c` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_map.c)

[4] Erlang/OTP. `erts/emulator/beam/erl_record.h` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_record.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_record.h)

[5] Erlang/OTP. `erts/emulator/beam/erl_record.c` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_record.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_record.c)

[6] Erlang/OTP. `erts/emulator/beam/erl_utils.h` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_utils.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_utils.h)

[7] Erlang/OTP. `erts/emulator/beam/erl_term_hashing.c` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_term_hashing.c)

[8] Erlang/OTP. `erts/emulator/beam/erl_bif_lists.c` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_lists.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/erl_bif_lists.c)

[9] Erlang/OTP. `erts/emulator/beam/bif.c` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/bif.c)

[10] Erlang/OTP. `erts/emulator/beam/utils.c` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/utils.c](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/utils.c)

[11] Erlang/OTP. `erts/emulator/beam/external.h` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.h](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/external.h)

[12] Erlang/OTP. `erts/emulator/beam/jit/x86/instr_map.cpp` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_map.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_map.cpp)

[13] Erlang/OTP. `erts/emulator/beam/jit/x86/instr_records.cpp` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_records.cpp](https://github.com/erlang/otp/blob/OTP-29.2/erts/emulator/beam/jit/x86/instr_records.cpp)

[14] Erlang/OTP. `lib/stdlib/src/maps.erl` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/maps.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/maps.erl)

[15] Erlang/OTP. `lib/stdlib/src/lists.erl` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/lists.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/lists.erl)

[16] Erlang/OTP. `lib/stdlib/src/records.erl` (OTP-29.2) (2026) [https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/records.erl](https://github.com/erlang/otp/blob/OTP-29.2/lib/stdlib/src/records.erl)

[17] Björn-Egil Dahlberg. EEP 43: Maps (2013) [https://www.erlang.org/eeps/eep-0043](https://www.erlang.org/eeps/eep-0043)

[18] Björn Gustavsson. EEP 79: Native records (2024) [https://www.erlang.org/eeps/eep-0079](https://www.erlang.org/eeps/eep-0079)

[19] Björn Gustavsson. Erlang/OTP 26 Highlights (2023) [https://www.erlang.org/blog/otp-26-highlights/](https://www.erlang.org/blog/otp-26-highlights/)

[20] Björn Gustavsson. Erlang/OTP 29 Highlights (2026) [https://www.erlang.org/blog/highlights-otp-29/](https://www.erlang.org/blog/highlights-otp-29/)

[21] Erlang/OTP. Erlang System Documentation v29.2: Memory Usage (2026) [https://www.erlang.org/doc/system/memory.html](https://www.erlang.org/doc/system/memory.html)

[22] Erlang/OTP. Erlang System Documentation v29.2: Efficiency Guide — Maps (2026) [https://www.erlang.org/doc/system/maps.html](https://www.erlang.org/doc/system/maps.html)

[23] Erlang/OTP. Erlang System Documentation v29.2: Common Caveats (2026) [https://www.erlang.org/doc/system/commoncaveats.html](https://www.erlang.org/doc/system/commoncaveats.html)

[24] Erlang/OTP. OTP 29.2 STDLIB Reference: `records` (2026) [https://www.erlang.org/doc/apps/stdlib/records.html](https://www.erlang.org/doc/apps/stdlib/records.html)

[25] José Valim. Erlang/OTP PR #6151: Use in-memory atom ordering for map ordering (2023) [https://github.com/erlang/otp/pull/6151](https://github.com/erlang/otp/pull/6151)

[26] José Valim. Erlang/OTP Issue #11981: JIT single-key map updates allocate a heap fragment per update when the heap is full (2026) [https://github.com/erlang/otp/issues/11981](https://github.com/erlang/otp/issues/11981)

[27] Andrew Bennett. Erlang/OTP Issue #6496: Decoding External Term Format (ETF) heap map with a flat map as a key results in a broken map (2022) [https://github.com/erlang/otp/issues/6496](https://github.com/erlang/otp/issues/6496)

[28] GRoguelon. Erlang/OTP Issue #12383: `maps:from_list/1` hangs forever with a malformed pair (2026) [https://github.com/erlang/otp/issues/12383](https://github.com/erlang/otp/issues/12383)

[29] Sverker Eriksson. Erlang/OTP PR #6521: Fix decode hashmap with unsorted smallmap as keys (2022) [https://github.com/erlang/otp/pull/6521](https://github.com/erlang/otp/pull/6521)

[30] Erik Stenman. The BEAM Book (2017) [https://github.com/happi/theBeamBook](https://github.com/happi/theBeamBook)

---

上一篇：[ERL-02｜值、进程与邮箱｜Binary 四种内部表示、Sub-binary 视图与 Refc Binary 堆外陷阱](./02-binaries-subbin-refc-bitstrings.md) · [目录](./README.md) · 下一篇：[ERL-04｜值、进程与邮箱｜进程控制块 PCB、共享栈堆布局与 hibernate/0 瘦身](./04-process-pcb-heap-stack-mailbox.md)
