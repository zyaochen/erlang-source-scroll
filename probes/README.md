# Erlang 源码长卷 · 单命令探针集（`probes/`）

本目录提供 6 条单命令探针，使用本机 `erl` / `erlc` 直接观察《Erlang 源码长卷》中的 Eterm 词占用、BEAM 汇编、Reductions 抢占计数、Flatmap 与 HAMT 分界、sub-binary 共享与每进程 GC 统计。

> 说明：`probes/` 用于机制层面的可复现观察，不是正文示意算例的基准复算脚本；不同 OTP 版本输出细节可能略有差异（书中基线为 Erlang/OTP 29.2 / ERTS 17.1.3）。

## 探针清单

| 脚本 | 观察机制 | 所需工具链 | 对应篇目 |
|---|---|---|---|
| `bash probes/01-term-size.sh` | `erts_debug:size` 与 `flat_size` 对比立即数、元组、列表与共享项 | `erl` | ERL-01, ERL-03 |
| `bash probes/02-beam-asm.sh` | `erlc -S` 输出最小尾递归模块的 BEAM 指令汇编 | `erlc` | ERL-06, ERL-07 |
| `bash probes/03-reductions.sh` | `process_info(self(), reductions)` 观测循环耗费的 Reduction 步数 | `erl` | ERL-09 |
| `bash probes/04-flatmap-vs-hamt.sh` | 对比 ≤32 键 Flatmap 与 >32 键 HAMT Map 的键序与内存占用 | `erl` | ERL-03 |
| `bash probes/05-subbinary-refc.sh` | `binary:referenced_byte_size/1` 观察小切片拖住大 Refc Binary 的现象 | `erl` | ERL-02 |
| `bash probes/06-process-gc.sh` | `erlang:process_info(self(), garbage_collection_info)` 观察私有堆 GC | `erl` | ERL-12 |
