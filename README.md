# Erlang 源码长卷

一本按「机制 → 源码 → 演进」三步讲清 BEAM / ERTS 与 OTP 从经典解释器到 OTP 29.2 的手绘读本。

正文在 [`book/`](book/README.md)，从总览 ERL-00 读起。在线阅读：<https://zyaochen.github.io/erlang-source-scroll/>；本地预览：`pip install -r docs-site/requirements.txt && mkdocs serve`。

所属系列：[语言源码长卷与 nginx](https://zyaochen.github.io/lang.html)（跨书检索与运行时对比实验台）。

所属系列：[语言源码长卷与 nginx](https://zyaochen.github.io/lang.html)（跨书检索与运行时对比实验台）。

## 这本书在做什么

Erlang 与 BEAM 走过四十年，真正让它至今屹立于即时通讯、物联网消息队列与软实时网关核心的，是 ERTS 如何在同一台物理机上托起数百万并发 Actor：用 64 位低位标签压缩对象表示、靠每进程私有堆与复制 GC 消除全局停顿、借 4000 Reductions 抢占与 Dirty Scheduler 隔离保住尾延迟、再以双版本代码表与监督树把故障爆炸半径锁死在局部边界。

这本书的目标很朴素：让你在 Erlang 或 Elixir 里写下一次 `spawn`、`!`、`receive`、ETS 读写、`gen_server:call`、热更新或跨节点通信时，知道它在 `erts/emulator/beam/` 和 `lib/` 里对应哪段 C 或 Erlang 代码、是哪个 OTP 版本与 EEP 改的、为什么改、线上踩过哪些坑。

- **22 篇正文 + 1 篇总览**，六阶段：值、进程与邮箱 → 编译与 BeamAsm JIT → 调度、抢占与外部边界 → 并发存储与内存回收 → OTP 容错与热代码演化 → 分布式集群与生产诊断
- **199 张手绘 SVG**（每篇 9 张 + 总览 1 张，统一由 [sketch-figure](https://github.com/zyaochen/skills) 引擎在 spec 上确定性生成，禁止 `<foreignObject>` 与外链字体）
- **66 起公开事故**（全部来自 Erlang/OTP Issue / CVE / GHSA 与 RabbitMQ、EMQX、Discord、CouchDB、Heroku、Riak 等团队公开复盘）与 **6 条单命令探针**（[`probes/`](probes/README.md)：用本机 `erl`/`erlc` 直接观察项字长、BEAM 汇编、Reductions、Flatmap/HAMT、sub-binary 与 GC 统计）
- **656 条一手引用**，全部来自 erlang.org/doc、erlang.org/eeps、erlang/otp 源码与公开工程复盘

它不教「Erlang 语法入门」。它聚焦在：BEAM 虚拟机怎么排内存、怎么调度、怎么容错、为什么在特定边界下会 OOM 或雪崩、以及跨版本演进替换了什么。

## 它建立在三份公开资料之上

- Erik Stenman《The BEAM Book》
- Fred Hebert《Erlang in Anger》
- [Erlang/OTP Documentation](https://www.erlang.org/doc/) 与仓库内置 `erts/emulator/internal_doc/`

本书重写了其中机制主线，逐条对齐到 **Erlang/OTP 29.2**（tag `OTP-29.2`，commit `4a11817e5a`，ERTS `17.1.3`，2026-12-09 发布）源码与 EEP；经典读本未覆盖的现代演进（OTP 24–29 BeamAsm x86-64/ARM64 类型引导 JIT、OTP 27 位串物理结构重构、16 路 HAMT Map 与 EEP 79 Native Records、锁分离信号队列与 EEP 76 优先消息、OTP 28 `erlang:hibernate/0` 与 `processes_next/1`、OTP 29 `recvmmsg` socket 批处理、ETS CA-Tree 与去中心化计数、`persistent_term`、TLA+ 验证新 Link 协议与 Process Alias、OTP 25 `prevent_overlapping_partitions`、OTP 29 `data_publisher` 版 `pg`、Trace Sessions 多会话隔离与加密 Crash Dump 等）均按一手源码续写。

## 目录结构

| 路径 | 内容 |
|---|---|
| `book/README.md` | ERL-00 总览、阅读路线与问题速查 |
| `book/NN-slug.md` | 第 NN 篇正文，文件名编号与标题里的 `ERL-NN` 一致 |
| `book/assets/NN-slug/fig-KK.svg` | 配图 SVG（已生成可直接浏览） |
| `figures/NN-slug/KK.json` | 配图 spec：判断句标题、结构要素、数字与来源 |
| `probes/` | 单命令编译器/运行时探针，说明见 [`probes/README.md`](probes/README.md) |
| `book.json` | 篇号前缀、阶段名与门禁阈值 |
| `tools/check_book.py` | 全书门禁：标题格式、引用一一对应、配图标题对账、Runbook 清单、篇幅与禁用词 |
| `tools/build_figures.py` | 从 spec 生成 SVG；`--check` 校验已提交的 SVG 是否与 spec 一致 |
| `mkdocs.yml`、`docs-site/` | 在线阅读站配置、构建钩子与锁定依赖 |

## 本地校验

```bash
python3 -m unittest discover -s tools     # check_book 单测
python3 -m unittest discover -s docs-site # MkDocs 构建钩子单测
python3 tools/check_book.py --all         # 全部 Markdown 门禁检查
python3 tools/build_figures.py --check    # 配图 spec ↔ SVG 一致性
```

## 限制

- 所有事实只用公开来源。「公开事故」标【公开事故】并附复盘或通告链接；按机制构造的算例标【示意】，参数与算式在正文给出；`probes/` 仅作机制层面的可复现观察，不替代真实线上负载压测。
- 算例与布局模型锚定 64 位架构与 Erlang/OTP 29.2（ERTS 17.1.3）源码，不替代真实线上负载的基准压测。
- 内部结构体字段、默认值与实验特性（如 EEP 79 Native Records）随 OTP 迭代会持续变化。如发现过期或疏漏，欢迎提 Issue。

## 许可

[MIT](LICENSE)。文中引用的官方文档、EEP、论文与公开技术复盘，版权归原作者所有。
