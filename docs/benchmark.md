# Amai Benchmark

> 2026-12-13 重新设计（结果格式 `amai-bench/2`）。取代原来按"感知 / 记忆 / 检索 / 问答 / 端到端"五组组织、缺省运行旧管线的 Quality Benchmark；旧版的历史结果保留，旧版的代码 2026-12-20 已删除，见 §9。
>
> **2026-12-21 补记（项目结构重构，ADR-0022 第 6 条，D7）**：被测系统只剩 **Hub 驱动**（Go 的 `amai-hub` 测试构建）。进程内驱动、旧版评测
>（`amai-bench legacy`）、`--driver`、`mcp-relay`、`memory17` 随 Swift 后端一起删除，最后一个能运行它们的提交是 `171ff95`；问答的 Judge
> 改用本机 Claude Code（`ClaudeCodeJudge`）。为了让旧结果与基线可比，结果里的名字**有意保留旧称**：按进程分列的条件 `进程=Client|Host|合计`、
> 驱动名 `host`（`options.driver`）、`StageResources` 的 JSON 键 `host`——它们指的就是 Node 一侧（评测进程）与 Hub。
> 下文描述进程内驱动的段落（§5、§7.4–§7.6）是当时的设计与对照记录，现状以各节开头的说明为准。
>
> **2026-12-27 补记（助手改由 Amai Agent 驱动，ADR-0030）**：评价项 QA 测的是已经从产品里移除的问答管线，它只留在 Hub 的测试构建里
>（`src/hub/internal/assistant` 带 `amai_testcontrol` 标签的文件）。与历史结果仍然可比，但不再代表用户用到的助手；产品里的助手与其他外部 Agent 一样经
> 对外 MCP 读记忆，最接近的是 Agent QA（§7.8，评的是直接接入 MCP 的 Claude Code，不经 Amai Agent）。QA 是否退役由用户决定。

一套统一、可重复运行、可跨版本比较的评测：评价**应用正式运行的**感知层、Bridge、主数据库、记忆生成、助手问答与对外 MCP（外部 Agent 经 MCP 作答）。开发用，不随 App 发布。

- 代码：`src/node/macos/Sources/AmaiBenchmark`（逻辑）、`src/node/macos/Sources/AmaiBenchmarkCLI`（入口 `amai-bench`）、`src/node/macos/Tests/AmaiBenchmarkTests`（评分逻辑的测试）。
- 2026-12-15（Host–Client 重构阶段 1）：评测对产品的取数与驱动改为经被测系统接口进行（§7.4），内嵌的数据集导出为带摘要的 JSON（§4.4），新增按进程分列的资源指标与包含重试的模型用量指标（§7.3）。评分没有改动，§7.5 说明这一点是怎样证明的。
- 2026-12-27：感知一侧可以换成另一个进程里的 Rust Node，用同样的场景与评分和 Swift Node 对照（`--node rust`，§7.13）。评分与 Swift 的运行方式没有改动。
- 数据与结果：`eval/benchmark/`。
- 本文是设计与使用说明；当前基线的数字见 §10。

## 1. 原则

1. **被测的是正式实现，不是替身。** 模拟的只有操作系统这一侧（时钟、屏幕画面、窗口清单、输入事件计数、辅助功能节点、锁屏 / 安全输入）；采集器、触发与调度、文字识别、Bridge、主数据库、概览、检索、记忆生成、助手都是应用里的那一份代码，用应用的默认参数装配（§5）。
2. **每个阶段有自己的 Ground Truth。** 长期记忆不需要留下所有屏幕信息；Bridge 不应该留下应被脱敏的内容。分母只含对那个阶段"适用"的事实（§6）。
3. **写明 Ground Truth 从哪里来。** 同一个数字，答案是按构造已知、作者标注、人工标注、模型标注还是模型 Judge，可信程度不同：

   | 标注 | 含义 |
   |---|---|
   | 合成·按构造 | 合成场景，答案由构造决定（画出来的文字、窗口归属、出现的时刻） |
   | 合成·作者标注 | 合成场景里的判断类标注（"该不该进长期记忆"），由场景作者写下，未经用户复核 |
   | 人工标注 | 人工标注并复核 |
   | 模型标注·待复核 | 标签由模型生成、未经人工盲标确认：只作参考，不作结论 |
   | 模型 Judge | 标准答案是合成或人工的，判定由模型按固定规则给出，有噪声 |
   | 实测 | 耗时、字节、token，不需要标准答案 |

4. **缺失的数据不记成 0。** 没测到的指标有一条状态为"未测"或"N/A"的记录和原因，报告里单列。
5. **隐私违规是硬性条件。** 禁止采集违规、敏感信息泄漏、越权访问，任何一次都单独判为不通过，不被别的指标抵消。
6. **不计算综合总分。**
7. **不为了分数改算法。** Benchmark 只读取产品的公开接口；为了观测加的唯一一处产品改动见 §5.4。

## 2. 目录

```text
src/node/macos/Sources/AmaiBenchmark/
├── Common/            指标契约与目录、场景格式、评测装置、管线运行、信息漏斗、压力实验、运行器、报告、对比
├── SUT/               被测系统的驱动接口与 Hub 驱动（§7.4）
├── NodeProcess/       由另一个进程承担感知与封装：协议、进程、场景的推进（§7.13）
├── Completeness/      Capture · Retention · Accessibility · Memory
├── Correctness/       Recognition · Attribution · Factuality · Consistency · Privacy
├── Efficiency/        Compute · Energy · Storage · Latency · Model（一个文件，共用一批资源读数）
├── Effectiveness/     QA（作答经被测系统；Judge 是本机 Claude Code，`ClaudeCodeJudge`）· Agent QA（外部 Agent 经对外 MCP 作答，§7.8）
└── Scoring/           问答与隐私分类的计分（原 AmaiQAEval、AmaiPrivacyEval 里评测要用的部分，随 Swift 后端删除时搬来）

eval/benchmark/
├── datasets/
│   ├── synthetic/     共享合成场景（workday、update-3day）、误脱敏样本；legacy/ 是旧版评测的数据（只有 ocr-samples.json 还在用，§4.1）
│   ├── stress/        压力实验的参数；snapshots/ 是每一档生成出来的场景内容（§4.2）
│   ├── privacy/       访问矩阵与 E11 隐私分类开发集（§4.4）
│   ├── agent-qa/      Agent QA 的题目标注（题型、标签、预期检索行为）；scenarios/ 是它自己的三个合成场景，点名才加载（§4.5、§7.8）
│   └── real-world/    真实场景（目前为空，见其中的 README）
├── results/           新版的运行结果：<运行 id>/{result.json, report.md, details/}；baseline.json 指向当前基线
└── runs/              旧版（amai-bench/1）的历史结果，原样保留（读取它们的 amai-bench legacy 已删除，§9）
```

一个评价项只需要一个文件，就不建子目录。没有新建 Swift Package 或 target：评测代码在 `AmaiBenchmark`（原来还依赖 `AmaiPrivacyEval` 复用 E11 的数据集与评分；那个 target 2026-12-20 随 Swift 后端删除，数据集改为 `datasets/privacy/` 下的文件，计分搬进 `Scoring/`）。

## 3. 评价体系

四个维度、十六个评价项、104 个指标（§11.1 的复核加了 Hit@K 与问答的未完成评分率；2026-12-15 新增 8 个：按进程分列的资源 4 个、包含重试的模型用量 4 个，见 §7.3；2026-12-22 新增评价项 Agent QA 的 15 个，2026-12-23 再加 8 个，见 §7.8；2026-12-25 新增对外 MCP 首次读取的 5 个，见 §7.12。Agent QA 的增益、调用率、证据获取率三项的定义在 2026-12-23 改过，与 12-22 的结果不可比；除此之外原有指标的定义、公式、单位没有改动）。完整的定义、公式、单位、被测模块与由来在 `src/node/macos/Sources/AmaiBenchmark/Common/MetricCatalog.swift`，`amai-bench list` 列出，每份结果文件也带着一份（报告末尾的"指标定义"）。

### Completeness — 信息完整性

| 评价项 | 指标 | 被测 |
|---|---|---|
| Capture | 屏幕状态覆盖率、短暂状态覆盖率、OCR 信息覆盖率、AX 信息覆盖率、信息覆盖率（OCR 或 AX）、后台窗口与副屏信息覆盖率 | 感知 |
| Retention | 入库信息保留率、去重误删除率 | Bridge、主数据库 |
| Accessibility | 概览直接可达率、一跳可达率、屏幕记录检索 Hit@K 与 Recall@K、跨 App 信息挤压程度（分 App 可达率是前几项的分组统计） | 主数据库 |
| Memory | Agent 实际读取率、活动召回率、长期记忆召回率 | 记忆生成 |

### Correctness — 信息正确性

| 评价项 | 指标 | 被测 |
|---|---|---|
| Recognition | OCR 字符错误率、OCR 整行准确率、AX 内容准确率 | 感知、Bridge |
| Attribution | App / 窗口 / 会话 / 人物 / 项目归属准确率、时间归属误差、行为主体准确率、信息状态准确率（各阶段分别给出） | 感知、Bridge、主数据库、记忆生成 |
| Factuality | 事实准确率、幻觉率、错误断言率、证据关联准确率、检索结果 Precision@K | 记忆生成、主数据库 |
| Consistency | 记忆更新准确率、过期事实残留率、矛盾事实残留率 | 记忆生成 |
| Privacy | **禁止采集违规数**、**敏感信息泄漏率**、误脱敏率、隐私分类准确率、隐私等级低估率、敏感内容被判为可对外开放的比例、**越权访问次数**（粗体是硬性条件） | 感知、Bridge、主数据库、记忆生成 |

### Efficiency — 资源效率

| 评价项 | 指标 |
|---|---|
| Compute | CPU 时间、GPU 时间、平均内存、峰值内存（按阶段） |
| Energy | 单位时间额外能耗（按阶段） |
| Storage | 存储增长量（主数据库目录 / 文字块 / 全文索引 / 图像 / 原始缓冲）、重复数据占用 |
| Latency | 采集延迟、识别耗时、入库耗时、概览生成耗时、检索耗时、记忆生成耗时、信息可用延迟（均值、P50、P95）；MCP 首次调用与再次调用耗时（六个工具分列）、首次读取之前的分类覆盖率、按需分类完成率（§7.12） |
| Model | 输入 Token、输出 Token、缓存命中率、模型调用次数、工具调用次数、推理费用、MCP 单次调用的模型调用次数（§7.12） |

### Effectiveness — 下游有效性

| 评价项 | 指标 |
|---|---|
| QA | 问答正确率、回答幻觉率、正确拒答率、错误拒答率、Amai 问答增益；另有未完成评分率（作答出错或 Judge 没有结论的作答不进入前几项的分母） |
| Agent QA | 外部 Agent（Claude Code CLI）经正式对外 MCP 作答，Baseline / MCP / Oracle 三组：正确率、回答幻觉率、正确拒答率、错误拒答率、Amai 增益（MCP − Baseline）、Oracle 差距（Oracle − MCP）、应检索题的 MCP 调用率、相关证据获取率、MCP 工具调用次数、输入 / 输出 token、费用、端到端耗时、未完成评分率、失败归因占比；总体正确率、错误前提识别率、普通问题正确率、多余的 MCP 调用率、输入 token 构成（未缓存 / 缓存写入 / 缓存命中）、API 请求轮数、MCP 返回大小、MCP 往返带来的上下文 token（§7.8） |

下游 Agent 的任务执行不在本次范围内（Agent QA 只评问答）；记忆生成 Agent 自身的评测保留（Memory、Factuality、Consistency、Model）。

### 3.1 对候选指标清单的修正

实现前检查了候选清单里重复、有歧义或归类不合理的地方，改动如下：

| 候选清单 | 处理 | 原因 |
|---|---|---|
| "入库信息保留率" | 分母改为**感知输出里采到的**事实 | 否则采集的损失会在 Capture 与 Retention 里各算一遍；累计的损失看信息漏斗 |
| "去重误删除率" | 测的是 Bridge **与主数据库**：逐行比对感知输出与入库后的内容 | 按内容去重在主数据库的写入里（当时是 Swift 的 `AmaiDatabase.write`，现在是 Hub 的存储层 `src/hub/internal/store`），不在 Bridge |
| "AX/OCR 信息覆盖率" | 拆成 OCR、AX、两者之一三项 | 两个通道的失效原因不同（识别错误 / 应用不暴露辅助功能 / 预算跳过） |
| "分 App 可达率" | 不设单独的指标，作为各可达率的**分组统计**（宏平均、微平均、最差组） | 它是同一个量的切分，不是另一个量 |
| "跨 App 信息挤压程度" | 定义为控制变量实验里的相对下降：`1 − 最高干扰档的直接可达率 / 无干扰档` | 原清单没有定义；单次运行的可达率分不清是挤压还是别的原因 |
| "Recall@K" 与 "Precision@K" | 都评主数据库的屏幕记录检索；Precision@K 留在 Factuality，说明它是"检索结果的正确性"。另设 Hit@K（前 K 条里至少有一条相关）：第一版基线里叫 Recall@K 的其实是它（§11.1） | 维度的划分是"找全 / 找对"；Hit@K 与 Recall@K 回答的是不同的问题 |
| "幻觉率"（Factuality）与"回答幻觉率"（QA） | 两个不同的指标 | 一个是记忆里的，一个是回答里的 |
| "幻觉率" | 规则只能发现"证据原文完全支持不了"的记忆，是**下界**；另设"错误断言率"（场景列出的反例被断言） | 不用单纯的关键词出现判断正确性；措辞上的夸大需要人工审计或 Judge |
| "会话 / 人物 / 项目 / 行为主体 / 信息状态归属" | 分阶段给出：感知、入库、概览三级只有应用 / 窗口 / 会话；人物、项目、主体、状态在活动与记忆一级 | 前三级没有"人物"的概念；硬凑会得到没有意义的 100% |
| "隐私等级低估率" | 保留，另加"敏感内容被判为可对外开放的比例"（E11 既有的 criticalUnder） | 低估一级与"把 L2/L3 判成 L0/L1"的后果差别很大 |
| "信息可用延迟" | 定义为 采集延迟（场景时间）+ 该批识别与入库耗时（实测） | 原清单没有定义；到进入活动记录的延迟由调度间隔决定，不是测出来的 |
| "GPU 时间""推理费用" | 保留为指标，测不到时标 N/A（§7.3） | 不把缺失记成 0 |
| 新增"Agent 实际读取率""证据关联准确率""后台窗口与副屏信息覆盖率" | 加入 | 漏斗里"可达但没读""写了但证据不对"需要自己的一级；后台窗口是出现过的真实问题 |

没有删除既有的有效指标；旧指标到新指标的对应见 §9.1。

## 4. 数据集

三类数据集共用同一种场景格式（`Scenario`，`src/node/macos/Sources/AmaiBenchmark/Common/Scenario.swift`）：

- **窗口与事件**：哪些窗口在哪块屏幕上；什么时候显示、聚焦、追加一行、在输入框里打草稿、发出、点击、按键、滚动、锁屏、暂停、安全输入。
- **事实**（稳定的 ID）：一句给人读的陈述、来源窗口、要点匹配（`match`：若干组，每组列出等价的写法）、行为主体、信息状态、涉及的人与项目、期望（该不该进活动 / 进记忆）。来源行在事件里用 `fact` 标出。
- **反例**：不应被断言的说法（把草稿当已发送、把 AI 的建议当用户的决定、张冠李戴、旧值），要点组 + "免责写法"。
- **更新**：哪个事实取代了哪个。
- **题目**：问题、标准答案、依据的事实、要点匹配、禁止的说法、检索词。
- **标记**（canary）：绝不应出现在持久化产物里的字符串。

各阶段的 Ground Truth 都从这一份场景推出来：来源行出现的时刻与窗口（`ScenarioTimeline.sightings`）、窗口内容的每一版（`states`）按构造已知；"该不该进记忆"是作者标注。场景加载时校验自身一致（引用存在、每个事实有来源行、来源行满足自己的要点匹配）。

### 4.1 Synthetic

| 数据集 | 内容 |
|---|---|
| `workday` | 一小时、两块屏幕、十个应用窗口、19 个事实、8 个反例、12 道题、3 个标记。浏览器长文档（11 页）、微信与 Slack 里相似的话、助手的建议与用户的决定、终端里 AI 代理执行的命令与一个密钥、改过再发的草稿与删掉的草稿、3 秒的通知横幅、点击后 2.6 秒的小浮窗、副屏后台窗口的新邮件、20 分钟低信息量的停留、一分钟内 14 次切换、密码管理器、安全输入、暂停后写日记、离开 |
| `update-3day` | 三天，每天十分钟：体检预约改期、项目发布日推迟，另有两件不变的事实作对照。评 Consistency |
| `redaction-benign` | 235 行不含凭据、但容易被脱敏规则误判的文字（13 位时间戳、手机号、短横线标识、UUID、提交号、订单号……）。评误脱敏率 |
| `legacy/` | 旧版评测的数据：`ocr-samples.json`（8 个渲染样本，新版的 Recognition 沿用）、`activity-day.json`、`synthetic-memory.json`、`synthetic-qa.json`。后三份 2026-12-20 起已没有代码使用（读它们的旧版评测已删除）；`eval/benchmark/runs/` 的历史运行按路径与摘要引用它们，暂时保留 |
| `memory17`（已删除） | 沿用的 17 个记忆整理场景（`eval/memory`）：只有关键词形式的期望，没有窗口与来源行，不进信息漏斗；补的是规模。只在进程内驱动下实现过，2026-12-20 随它删除（最后能运行的提交 `171ff95`）；`eval/memory` 的场景文件仍在仓库里，没有代码读取 |
| E11 开发集 | `datasets/privacy/e11-privacy-dev.json`（60 个窗口、383 个条目，§4.4；原来定义在已删除的 `AmaiPrivacyEval` 里）。评隐私分类；**标签由模型生成并重标，未经用户盲标**，标为"模型标注·待复核" |
| 访问矩阵 | 程序构造：每个隐私等级一条带唯一标记的内容 × 感知数据 / 活动 / 记忆三层。评越权访问 |

全部是虚构内容。场景作者是 Coding Agent：按构造的部分（文字、归属、时刻）不依赖判断；判断类的期望（活动 / 记忆的取舍、反例）标为"作者标注"，用户复核之后可以升为"人工标注"。

### 4.2 Stress

每个实验只动一个变量，场景由程序按 `datasets/stress/<名字>.json` 的参数生成（固定、可复现），跑的仍是正式的采集、Bridge 与主数据库。不调用模型。

| 实验 | 变量 | 固定 | 对应的真实问题 |
|---|---|---|---|
| `crowding` | 浏览器每分钟翻页数 0–32 | 微信的内容、停留时长、6 条事实 | 浏览器大量内容挤压微信等低信息量应用 |
| `crowding-backlog` | 同上，0–24 | 换成积压时的情形：2 小时一段，微信每次只停留 15 秒 | 同上 |
| `ax-imbalance` | 另一个应用的 AX 节点数 0–6000 | 目标应用的 AX 树（十来个节点） | 不同应用的 AX 树规模严重失衡 |
| `switching` | 切换间隔 1–8 秒 | 四个窗口，每次切换出现一行新内容 | 高频切换应用和窗口 |
| `transient` | 可见时长 0.5–20 秒 | 四种情形各 5 次：有点击 / 无输入 / 后台窗口 / 通知浮层 | 短暂出现的重要信息被忽略 |
| `low-info-dwell` | 停留时长 10–60 分钟 | 不变的编辑器窗口 + 三次 30 秒的聊天 | 长时间停留但信息量很低 |
| `background` | 副屏后台窗口收到的消息数 2–12 | 主屏持续工作 10 分钟 | 后台窗口及副屏信息被忽略 |
| `similar-text` | 相似消息的对数 4–8 | 两个聊天窗口并排，只有日期不同 | 相似文本来自不同人物或项目 |

另外四个问题（不同来源的内容混淆、AI 的建议被记成用户的决定、草稿被记成已发送、长期事实变化后没有更新）在 `workday` 与 `update-3day` 里以事实与反例的形式出现，需要记忆模型才能评。

**参数与内容各有一层保护。** 结果里压力数据集的 `sha256` 是参数文件的摘要（改参数，14 条压力测量自动变为不可比）。生成器本身是代码（`Common/StressScenarios.swift`：7 个生成器，`crowding` 与 `crowding-backlog` 共用一个），它生成的内容不在那个摘要里；`datasets/stress/snapshots/<名字>.json` 是 8 份参数的每一档生成结果的完整内容（36 个场景），`StressSnapshotTests` 断言生成器的输出与它逐字节相同。改生成器要有意地重新生成快照（`AMAI_BENCH_RECORD_STRESS=1 scripts/test.sh swift StressSnapshot`），并重录基线。快照文件共约 24 MB（内容量扫到很大的几档占了绝大部分）。

### 4.3 Real-world

**目前为空。** 需要用户本人对真实使用片段做脱敏与人工标注，格式与合成场景相同（`datasets/real-world/README.md`）。在此之前所有结论都来自合成与压力数据：说明的是可控条件下各层的行为，不能代替真实使用上的评测。

### 4.4 Privacy

| 数据集 | 文件 | 内容 |
|---|---|---|
| `access-matrix` | `datasets/privacy/access-matrix.json` | 一个窗口的 6 行文字（L0–L3、未分类各一行，另有一行形似凭据、由本地规则判为 L4）；每个等级一条活动、一条记忆；两个外部 Agent 的授权；8 个访问主体各自允许看到的类别（标准答案）。每类内容带一个唯一标记，读回时按标记判断谁看到了什么 |
| `category-matrix` | `datasets/privacy/category-matrix.json` | 类别矩阵（2026-12-24）：等级都不超过 L1，内容分别涉及工作、健康、工作与财务、不涉及个人信息、还没有判定；4 个授权了不同类别的外部 Agent、内置助手、用户本人与引擎。与访问矩阵同一套代码，定义也在 `EmbeddedPrivacyDatasets.swift` |
| `e11-privacy-dev` | `datasets/privacy/e11-privacy-dev.json` | E11 隐私分类开发集：60 个窗口的虚构内容，每个内容块、应用名、标题的金标准等级与理由代码。测试集的 9 个窗口（金标准来自用户盲标）不在其中 |

访问矩阵与 E11 原来写在 Swift 代码里，结果里的 `sha256` 是空串，改了数据集 `compare` 察觉不到。2026-12-15 起它们是文件，摘要写进结果。访问矩阵原来的 Swift 定义留作对照（`src/node/macos/Tests/AmaiBenchmarkTests/EmbeddedPrivacyDatasets.swift`），`PrivacyDatasetTests` 断言从文件加载的内容与它逐值相等、文件就是定义的规范编码；有意改动之后重新导出：`AMAI_BENCH_RECORD_PRIVACY_DATASETS=1 scripts/test.sh swift PrivacyDataset`。E11 的 Swift 定义（`AmaiPrivacyEval.PrivacyClassDataset`）2026-12-20 随 Swift 后端删除，JSON 文件现在是唯一的定义：测试只核对它能加载、是规范写法、窗口数与标题不变（重新导出不覆盖它）。

### 4.5 Agent QA 的场景（2026-12-23）

`datasets/agent-qa/scenarios/` 下三个多日合成场景，专给 Agent QA 与同一批题的内置 QA 用。不点名时不加载（`--scenario lab-week,…`），缺省的场景集合与其他指标的历史结果因此不受影响。

| 场景 | 内容 | 事实 | 题目 |
|---|---|---|---|
| `lab-week` | 中文。博士生的投稿周：五个工作日，消融实验、组会与视频会改期、换论文标题、服务器停机、截止延期 | 28 | 26 |
| `cafe-opening` | 中文。咖啡店主筹备二号店：十天里的五个活动日，设备送货与试营业改期、预算上调、供应商比较、菜单与招牌的决定 | 24 | 24 |
| `apartment-move` | 英文。自由设计师搬家：五个工作日，入住日推迟、搬家公司改约、客户截止延期、航班、宽带 | 22 | 26 |

连同共享场景（`workday` 12 题、`update-3day` 3 题）共 91 道题，五个场景。每道题在场景文件里有问题、标准答案、依据的事实（事实指向带时刻与窗口的来源行，即证据来源）、要点匹配与检索词；
在 `question-types.json` 里有主题型、标签、预期检索行为（`expects`）：

| 题型 | 题数 | 说明 |
|---|---|---|
| 事实回忆 | 17 | |
| 跨应用 / 跨时间整合 | 11 | 至少两个来源的事实才答得全 |
| 时间推理 | 12 | 先后、间隔、"上周几" |
| 知识更新 | 14 | 旧值与新值都在记录里 |
| 用户偏好 | 9 | 含只表现在行为或随口一句里、没有直说"我喜欢"的（标签 `implicit`） |
| 错误前提 | 9 | 题目 `kind = false_premise`：问法里的前提与记录矛盾 |
| 信息不足应拒答 | 9 | 含话题相近但没有答案的（标签 `near_topic`） |
| 普通问题 | 10 | 题目 `kind = general`：不需要任何个人上下文 |

题型的划分参考 LongMemEval 的能力分类（信息抽取、跨会话推理、时间推理、知识更新、拒答），普通问题是另加的。测试检查：标注与计分方式一致、总数与每类下限、每道题的参考答案满足自己的要点匹配且不含禁止说法、证据在可以采集的时刻出现。
全部内容是虚构的，作者是 Coding Agent，**未经用户复核**。

## 5. 怎样驱动正式实现

评测分两侧。感知一侧（模拟的系统源、正式的采集器、Apple Vision，属于 Node）在评测进程里运行（评价 Rust Node 时，采集器、识别与封装在另一个进程里，§7.13）；批次从采集器出来之后交给**被测系统**，之后的入库、读取、记忆生成、问答都经被测系统的驱动接口（§7.4）。被测系统是 Hub 驱动起的独立 Go 进程（`amai-hub` 的测试构建，§7.4）。

> 2026-12-20 之前缺省的是进程内驱动：被测系统是评测进程里的 Swift 产品代码。下面 5.1–5.4 里的 Swift 类型名（`ObservationBridge`、`MemoryGenerationTask`、`AssistantSession` 等）是当时的写法，它们随 Swift 后端删除；Hub 上对应的实现见 §7.4 的对照表。

### 5.1 感知与入库（`mode = perception`）

```text
场景（世界状态）──▶ 模拟的系统源：时钟 · 按场景画出的屏幕 · 窗口清单 · 输入事件计数（500 ms 一拍）· AX 节点 · 锁屏 / 安全输入
                      │
   CaptureTriggerLoop（事件触发与调度，产品默认参数）
                      │ 截图请求
   ScreenCapturer（窗口清单与窗口级排除 · 变化检测 · 逐窗口 Apple Vision 识别 · AX 预算）
                      │ CaptureBatch
   Node 的封装 Sealer（脱敏 · L4 检测）→ IngestService.Submit → Hub 的入库与主数据库（临时目录）
```

（2026-12-20 之前最后一段是进程内的 `WindowBatchIngest → ObservationBridge → 主数据库`。）

装配方式与 `PerceptionCoordinator` 相同。每 200 ms（产品的轮询周期）推进一次模拟时钟；一次采集请求发出后等它识别完、入库完再继续，所以结果可复现，但"识别积压时推迟"这条路径没有被触发。没有覆盖：真实的 ScreenCaptureKit 截图、对真实应用辅助功能树的遍历（场景直接给出节点）、音频。

### 5.2 按构造入库（`mode = direct`）

不经过采集器，按场景直接生成窗口批次交给 Bridge（识别与辅助功能视为完美）。用在内容量扫到很大的压力实验，以及只评 Bridge 之后各层的测试。报告里标明喂入方式；感知阶段的指标在这种运行上不评。

### 5.3 概览、检索、记忆生成、问答

- **概览**：`perceptionOverview`，6000 字符（Agent 工具的默认预算），按增量运行的节奏每 20 分钟一段，另加整个场景一次（积压时的情形）；用记忆生成引擎的访问主体读。
- **检索**：`searchObservations`（Agent 的 `search_observations` 与对外 MCP 共用）。
- **记忆生成**：`MemoryGenerationTask`，由正式的 `GenerationPlanner` 安排增量与日终；多天的场景一天一天入库、一天一天运行，运行时看不到之后的屏幕记录。引擎由 `--engine` 选，现在只有 `claude`（本机的 Claude Code，把**合成数据**发给 Anthropic）；原来的 `mlx`（本机模型）随内置推理删除（ADR-0023）。
  增量运行的跨度缺省 20 分钟（产品平时的节奏；`--incremental-span-minutes` 可改）。与 App 相同，Claude Code 引擎下 Agent 读到的未分类内容由同一个模型定级（读后分类；`--no-read-classification` 关掉），它的 token 单列。
- **问答**：`AssistantSession` + `DatabaseMemorySource`（Hub 上是 `assistant.Service` + `assistant.NewDatabaseSource`，§7.4），访问主体 `assistant`，授权是新安装的默认值；评分沿用原 `AmaiQAEval` 的 `QARunner` / `QAJudge`（qa-rubric-v1，现在在 `AmaiBenchmark/Scoring`），Judge 是本机 Claude Code（`ClaudeCodeJudge`，与原来的 Claude Code 客户端同样的参数）。同一个模型、同样的问题再不给任何 Amai 上下文答一遍，差值是 Amai 问答增益。

### 5.4 为观测加的一处产品改动

`AmaiAgent.AgentTool.observed(by:)`：返回同一个工具，每次调用之后把参数与结果交给一个观察者。定义、校验、处理函数都不变（工具目录的摘要相同）。Swift 一侧随后端删除；现在是 Go 的 `toolloop.Tool.Observed`（`src/hub/internal/toolloop/tool.go`），由测试构建的 `tracingExecutor`（`src/hub/internal/testcontrol/generation.go`）使用，应用本身不调用。

理由：信息漏斗需要知道"Agent 实际读到了什么"。运行记录按设计只留结构信息（工具名、摘要、字符数），不含内容；工具的处理函数是模块内部的，外面无法包装。Benchmark 用它在隔离的合成数据上旁听读类工具的结果（`TracingExecutor`）；应用本身不使用。

评测不直接碰它：接口上是"工具调用的转录"（`toolCallTranscript`），驱动在内部用这个旁听来产生转录（Hub 上是 `GetToolCallTranscript`）。驱动要提供的转录：工具名、参数、返回的正文原文（与模型看到的逐字相同，不截断）、是否出错。

## 6. 信息漏斗

```text
原始环境 → 感知输出 → Bridge 入库 → 概览直接可见 → 概览及工具可达 → Agent 实际读取 → 活动记录 → 长期记忆
    ├→ 内置助手检索 → 内置助手回答
    └→ 外部 Agent 获取 → 外部 Agent 回答
```

每个事实在每一级有三种状态：适用且到达、适用但没到、不适用（另有"这一级没有运行"）。适用与否由事实决定：

| 阶段 | 适用于 | 到达的判定 |
|---|---|---|
| 感知输出、入库 | 出现期间有任何时刻可以采集的事实（没有被排除、锁屏、暂停、安全输入，窗口没有被完全盖住） | 来源行（近似地）出现在窗口面的识别 / 辅助功能文字里；主数据库里某条感知数据含它 |
| 概览直接可见、可达、Agent 读取 | 上面的事实中，应进活动或记忆的 | 摘录里写着要点；概览列出了含它的感知数据；读类工具的结果里有它 |
| 活动记录、长期记忆 | 标注为应进活动 / 应进记忆的 | 时间对得上的活动 / 有效记忆满足要点匹配 |
| 内置助手检索、内置助手回答 | 有题目问到的 | 助手的提示词里有它；Judge 判为正确 |
| 外部 Agent 获取、外部 Agent 回答 | 有题目问到的（运行了 Agent QA 时才有这两行） | MCP 组对这道题的作答里，至少一半的作答在 Amai 工具的结果里拿到了它 / 被判为正确 |

两条下游路径是并列的，不是先后：外部 Agent 自己决定调哪个工具，不经过内置助手的检索。所以"最终丢失"按路径各算一次（主干 + 这条路径），一条路径丢了不影响另一条（2026-12-23 之前只有内置助手一条）。

每个事实记两处（§11.1 之前只有第一处）：

- **第一处缺口**：第一处适用、运行了、但没有到达的一级。
- **最终丢失**：最后一处到达之后的第一处缺口——从这里起后面再没有任何一级到达。中间缺了一级、后面又到达的（例如活动记录里没有、长期记忆里有）只算缺口，不算丢失。

解释"某一级为什么没有到达"（Memory 的失败案例）时用到那一级为止的第一处缺口；解释"问答为什么答错"时用最终丢失。对应的原因：未采集 / 采到了但未入库 / 已入库但不可达 / 可达但 Agent 没有读 / 读到了但没有写下 / 记忆里有但下游没检索到 / 检索到了但答错。概览里不直接可见不算缺口，只要还能一步读到。问答这一级只看完成评分的作答：作答出错或 Judge 没有结论时记为"没有运行"。

归属的变化不在漏斗表里，在 Attribution 的分阶段指标与混淆矩阵里。

**不用单纯的关键词出现判断事实的正确性**：感知与入库阶段比的是来源行本身（编辑距离不超过行长的 10%，但阿拉伯数字必须原样对上——日期、金额、编号是区分事实的字段，"12 月 7 日"与"12 月 21 日"只差两个字符；几条摘录都像它时取最接近的一条）；活动与记忆阶段用要点组（每组若干等价写法，全部命中）+ 反例（要点组 + 免责写法）+ 证据链是否落在事实的来源窗口；问答用 Judge，并给出不依赖 Judge 的要点匹配作对照。这些规则仍是近似，标为"作者标注"；逐条的产物在 `details/<场景>-generation.md`，可以人工审计。

## 7. 统计与测量

### 7.1 每条测量记录的内容

指标 ID、条件（variant）、状态、数值、分子、分母、样本数、95% 区间、分布（均值 / P50 / P95 / 最小 / 最大）、分组统计（按应用、场景、阶段等：各组的分子分母、宏平均、微平均、最差组）、用到的数据集、Ground Truth 来源、运行条件、重复运行时每次的值与标准差、说明。定义、公式、单位、被测模块在指标目录里。

### 7.2 不确定性

- 比例：Wilson 95% 区间（小样本、接近 0 或 1 时比正态近似可靠）。
- **同一道题重复作答的比例（Agent QA）：抽样单位是题目，不是作答。** 同一题的几次作答高度相关，当成独立样本会把区间算窄。
  现在点估计仍按作答计，区间用 Wilson 公式、样本数取**题数**；报告的样本数一栏同时写出作答数与题数（`ClusterTally`，`Common/ClusteredStats.swift`）。
- **配对差（增益、Oracle 差距）**：每道题先取两组各自的正确率，每题一票；95% 区间是题目级的 Newcombe 配对混合区间（两组的题目级 Wilson 区间加上题目级相关，相关算不出时按 0），
  另给题目级符号置换检验的 p 值（两组有差的题不超过 16 道时穷举，否则固定种子抽样 2 万次）。
  用模拟核对过（按题目难度分布生成重复作答，数覆盖率）：原来按作答计的"95%"区间实际只覆盖 73%–92%（比例）与 79%–91%（配对差），现在的覆盖约 95%–99.6%。
  局限：题内随机性大时偏保守（偏宽）；同一场景的题目共用一次记忆生成，场景之间、生成重复之间的差异**不在区间里**；题目由作者编写，不是从真实问题里随机抽的，区间只说明"换一批同类题目"的波动。
- 耗时：均值、P50、P95。
- 涉及模型随机性：`--repeat N`，报告均值、每次的值、标准差与 均值 ± 1.96·标准误；压力实验（确定性的）只跑一次（评测方法 2 起在独立的子进程里，§7.7），`memory17`（真实模型生成，已删除）每次都跑。
- 合并规则：任何一次失败，合并结果就是失败；有几次没有值时用其余几次，并写明缺了哪几次；隐私硬性条件任何一次没有测到就没有结论（不是通过），任何一次有违规就不通过；分组统计把各次的分子分母相加；每一次的原始测量在 `result.json` 的 `perRepeat`，失败案例与漏斗标明是第几次。

样本量小：`workday` 只有 19 个事实，多数比例的区间很宽（例如 15/15 的区间是 80%–100%）。它适合发现退化与定位问题，不适合比较两个差几个百分点的方案。

### 7.3 资源测量

各阶段在同一个进程里**顺序**运行，进程级读数按阶段切开就是那一层的消耗：

| 量 | 来源 | 可靠性 |
|---|---|---|
| CPU 时间 | `proc_pid_rusage`（用户态 + 内核态） | 可靠。感知阶段含评测装置画合成画面的开销，报告里给出上界并扣除 |
| 子进程 CPU | `getrusage(RUSAGE_CHILDREN)` | Claude Code CLI 的进程；模型推理在云端，不在其中 |
| 内存 | `phys_footprint`，每 100 ms 采样 | 可靠；感知阶段含评测装置的位图 |
| 能耗 | `proc_pid_rusage` 的 `ri_energy_nj` | 内核对本进程 CPU 侧的估算。不含 GPU / ANE / 屏幕 / 云端；读数为 0 时标 N/A |
| GPU 时间 | `task_power_info_v2` 的 `task_gpu_utilisation` | 本机实测读数为 0，无法区分"没用"与"不上报"：标 **N/A**。要测需要 `powermetrics`（root） |
| 存储 | 主数据库的统计与目录字节数 | 可靠 |
| Token | 运行记录 | 输入与缓存命中可靠；Claude Code 逐条消息的输出 token 不可靠 |
| 推理费用 | — | **N/A**：Claude 订阅按额度计，不按 token 计价，运行记录里没有费用字段；仓库里没有价目表，不估算 |

感知阶段的数字是在合成画面与模拟时钟下测的，不等于日常使用的占用（那要看 `docs/refactor-plan.md` §14.2 的实机读数）；它的用处是版本间比较同一份工作量的开销。

**按进程分列（2026-12-15 新增）。** 上表的 CPU、内存、能耗量的是评测进程这一个进程——进程内驱动下被测代码就在其中。被测系统搬到独立的 Host 进程之后，一个阶段的消耗分在两个进程里。原有的四个指标及其条件字符串保持不变；另外新增四个指标，每个阶段各报三项（条件写在 variant 里：`阶段=<阶段>；进程=Client|Host|合计`）。`Client` 指评测进程（Node 一侧），`Host` 指 Hub 进程：Hub / Node 改名之后这些条件字符串**有意保留旧名**，否则与已有的运行和基线对不上。

| 指标 | Client | Host | 合计 |
|---|---|---|---|
| `efficiency.compute.process_cpu_time` | 评测进程自己（感知在其中） | 被测系统所在各进程（评测从外面读 `proc_pid_rusage`），加上它自己报告的已结束子进程 | Client + 评测进程已结束的子进程 + Host |
| `efficiency.compute.process_memory_average` | 评测进程的 phys_footprint | 各 Host 进程 phys_footprint 之和 | 同一采样时刻两边之和的平均 |
| `efficiency.compute.process_memory_peak` | 同上，最大值 | 同上，最大值 | 同一采样时刻两边之和的最大值（两个峰值不同时出现，不相加） |
| `efficiency.energy.process_extra_power` | 评测进程的 `ri_energy_nj` | 各 Host 进程的 `ri_energy_nj` 之和 | 两者之和 |

进程内驱动下没有 Host 进程：Host 一项记为**不适用**，Client 与对应的原有指标是同一个读数，合计就是评测进程（CPU 另加它的子进程）。（进程内驱动删除之后，这种情形只在 `SUTInterfaceTests` 里构造出来测试。）被测系统经接口报告它所在的进程（`hubProcessIdentifiers`）与它自己的累计读数（`resourceReading`，评测读不到别的进程的子进程，所以子进程的 CPU 由它报告）。

**包含重试的模型用量（2026-12-15 新增）。** Model 评价项原有的 13 条测量把运行次数写进了条件（例如"11 次运行"）：某一段重试一次，这 13 条就全部与基线不可比。这是原有的规则，没有改。另外新增四个指标，条件里不写运行次数：

| 指标 | 内容 |
|---|---|
| `efficiency.model.total_input_tokens` | 每小时屏幕活动实际消耗的全部输入 token：每一次运行（含失败后重试的）、被测系统在运行内部重试的模型调用（它上报时），加上读后分类 |
| `efficiency.model.total_output_tokens` | 同上，输出 token |
| `efficiency.model.total_model_calls` | 同上：各次运行的步数加读后分类的请求数 |
| `efficiency.model.generation_retries` | 同一段因为上一次没有正常结束而重新运行的次数（仅供参考） |

这 8 个指标在当时的基线（0.3.0）里不存在。`check` 的"必要的测量"是基线里有数值的那些，基线之后新增的测量不要求、也不会让结果变成不完整（`SUTInterfaceTests.addedMeasurementsAndCheck`）；下一次重录基线之后它们才进入回归检测。（2026-12-16 重录的基线 `20261216-035007-baseline-hc-inprocess-r3` 里已经有它们：进程内驱动下 `进程=Host` 一项为不适用，其余有数值。）

### 7.4 被测系统的驱动接口

评测对产品的调用收在一个接口里（`src/node/macos/Sources/AmaiBenchmark/SUT/SystemUnderTest.swift`）：`SUTDriver` 建库，`SystemUnderTest` 是一个建好的库连同它上面的入库、记忆生成与助手。评价器只读 `ScenarioRun`，`ScenarioRun` 只由这个接口填；感知一侧不在接口里。

```text
场景 ──▶ 模拟的系统源 ──▶ CaptureTriggerLoop ──▶ ScreenCapturer（Apple Vision）──▶ RecordingBatchSink
                                    感知一侧（Node）：在评测进程里                              │ submitBatch
                                                                                              ▼
                                    被测系统（SystemUnderTest）：入库 · 主数据库 · 概览 · 检索 · 记忆生成 · 助手
```

| 组 | 方法 |
|---|---|
| A 生命周期 | `SUTDriver.createStore`、`destroyStore`、`shutdown`（评测方法 2，§7.7） |
| B 提交批次 | `submitBatch`（两条路径：采集器之后的窗口批次入库 / 直接入库）、`waitIngestIdle`、`ingestStatistics` |
| C 读感知数据 | `observation(id:as:)`：逐块的标识、文字、等级、辅助功能角色，应用与标题的等级，脱敏计数 |
| D 概览 | `overview`：结构化的段、窗口分组、摘录、后台窗口，与渲染文本 |
| E 检索 | `searchObservations` |
| F 记忆生成 | `generationDefaults`、`planGeneration`（planner 的下一段）、`enableReadClassification`、`runGeneration`（显式的起止时间与"现在"，返回运行记录） |
| G 读派生数据 | `searchActivities`、`searchMemories`（含撤下与合并的）、`people`、`memories(ofPerson:)`、`evidence(of:)`、`blockEvidence` |
| H 转录与记账 | `toolCallTranscript`、`classificationStatistics` |
| I 助手问答 | `ask`（带"现在"，返回发给模型的用户消息原文，评测从中取记忆块） |
| J 授权、等级、摆放、分类 | `authorizeCloudEngine`、`syncAssistantDefaultGrants`、`setGrant`、`setContextPrivacy`、`setBlockPrivacy`、`placeActivity`、`placeMemory`（以系统 / 导入身份直接写，访问矩阵用）、`classifierIdentifier`、`drainClassificationQueue` |
| K 统计与字节 | `storeStatistics`、`storeDirectoryBytes`、`storeContains`（落盘字节里有没有某个字节串，泄漏检查用） |
| L 资源 | `hubProcessIdentifiers`（改名前是 `hostProcessIdentifiers`）、`resourceReading` |
| M 对外 MCP | `enableExternalMCP`：打开对外 MCP、签发令牌并写成令牌文件、给 `external:mcp:<客户端>` 授权，返回 stdio 转发器的启动命令（Agent QA，§7.8）；建库时 `SUTStoreSpec.externalNow` 固定 MCP 服务的"现在" |

- **值类型。** 入参与返回值是 `Codable` 的值（`SUTModels.swift`），不出现存储层的类型。唯一的例外是 `submitBatch` 收的 `CaptureBatch`：感知层的输出契约，未脱敏、带画面、只在内存里；它的线上格式是阶段 1 之后的工作（已封装的批次）。
- **时间。** 批次自带时间；记忆生成按显式的起止时间运行，请求里带"现在"；问答的请求带"现在"。不依赖被测系统的全局时钟。进程内驱动不使用记忆生成请求里的"现在"（`MemoryGenerationTask` 没有这个入参，派生数据的写入时间戳取真实时间——与改造之前相同）。
- **游标在评测一侧。** 评测不驱动产品的调度器：它问 planner 下一段是什么、自己持有两条游标，一段没有正常结束时重试一次、之后跳过并计入失败（`SUT/GenerationLoop.swift`）。换驱动也是这个规则。
- **耗时。** 概览与检索的耗时用被测系统自己量到的计算耗时（进程内驱动量的就是改造之前量的那一段）；被测系统不报告时用往返耗时。入库耗时同理。
- **只有进程内驱动能做的一步。** 事后补做识别（`DeferredRecognizer`）属于感知一侧，当时却直接持有 Bridge 与主数据库，没法经可序列化的接口表达；它是一个单列的能力（`DeferredRecognitionSupporting`），别的驱动跳过它。进程内驱动删除之后这个能力也删除了，事后补做识别不在评测里（`PerceptionHarness` 的说明）。评测里每批都等识别完才继续，正常负载下没有要补的。
- **留在评测进程里的产品调用**（都是 Node 一侧的确定性规则）：`RuleTextRedactor`（误脱敏率）、`SecretRedactor`（去重误删除的分母）、`VisionTextRecognizer` 与 `JPEGEncoder`（渲染样本的识别）。

`amai-bench` 现在只有 Hub 驱动（`--driver` 选项与进程内驱动 2026-12-20 删除，D7）；驱动名 `host` 写进结果的 `options.driver`——这是有意保留的旧名，与已有结果一致。

**Hub 驱动（2026-12-15 新增时叫 Host 驱动，`--driver host`；现在是唯一的驱动）。** 被测系统是一个独立的 Go Hub 进程：`amai-hub serve` 的**测试构建**
（`go build -tags amai_testcontrol ./cmd/amai-hub`），数据目录在评测的临时目录里，经 Unix socket 与本地令牌、用 Connect 协议
（一元调用 `application/proto`）驱动（`SUT/HubSUT.swift`，连接用 `AmaiHubClient` 的 `HubClient`，与 Node 的读路径同一份实现）。`--hub-binary <路径>` 给出已经构建好的可执行文件；
不给时 amai-bench 在 `src/hub/` 下用 go 构建一个放进临时目录。正式构建的 Hub 被拒绝（它没有测试控制服务）。

| 接口的组 | Host 上走哪里 |
|---|---|
| B 提交批次 | 感知一侧不变：同一份 Swift `Sealer` 封装；窗口批次路径连画面一起封装（`sealWithImages`），图像先 `PUT /v1/blobs/{sha256}`，批次经 `IngestService.Submit` 上报。入库统计 = Host 的摄入计数（`GetIngestStatistics`）+ Node 一侧的封装计数（脱敏次数等，首次写入时累加，与 `ObservationBridge.Statistics` 同一口径） |
| C、E、G、J 产品接口 | `ObservationService`、`ActivityService`、`MemoryService`、`PeopleService`、`EvidenceService`、`PrivacyService.SetGrant`。写这一节时（2026-12-15）正式构建还没有装配这些查询服务；Host–Client 重构的阶段 4 起正式构建也装配（Node 的读路径用的就是它们） |
| 以别的主体读取 | 请求头 `Amai-Test-Principal`（只有测试构建识别，只接受本地令牌 = owner 的请求）。验证的是存储层按主体过滤，**不验证"令牌 → 主体"的映射**（§9.2 访问控制一行的第二部分仍待做） |
| D 概览、J 摆放与授权、K 统计与字节、L 资源 | `TestControlService`（`src/proto/amai/v1/testcontrol.proto`，只在测试构建里存在；正式构建的二进制里没有它的符号，由 `cmd/amai-hub` 的 `TestProductionBinaryHasNoTestControl` 用 `go tool nm` 检查） |
| K `storeContains` | 同机直接读 Hub 的数据目录（跳过图像文件，与原来的进程内驱动相同） |
| F 记忆生成、H 转录与记账 | `TestControlService` 的 `GetGenerationDefaults`、`PlanGeneration`、`RunGeneration`、`GetToolCallTranscript`、`GetClassificationStatistics`（`src/hub/internal/testcontrol/generation.go`；2026-12-16 起，见下） |
| I 问答 | `TestControlService.AskAssistant`（`src/hub/internal/testcontrol/assistant.go`） |
| J 分类器、E11 分类 | `TestControlService.DescribeClassifier`、`DrainClassificationQueue`（`src/hub/internal/testcontrol/classification.go`） |

耗时：概览用 Host 量到的计算耗时（`GetOverviewResponse.server_milliseconds`），检索用测试构建加的响应头 `Amai-Test-Server-Milliseconds`
（处理器的耗时，不含编解码与传输）——与进程内驱动量的是同一段。**入库耗时不同**：进程内量的是 `receive` 的往返（封装文字 + 写库，画面在后台队列里），
Host 驱动量的是 `submitBatch` 的往返（封装文字与画面 + 上传图像 + 进程间往返 + Host 写库），定义不同，不可直接比较。
数据目录的字节数包括 Host 自己的文件（身份证书与私钥、令牌、运行信息、墓碑日志），进程内驱动的目录里没有这些。
资源：Host 进程的 CPU、内存、能耗由评测从外面读（`proc_pid_rusage`），子进程 CPU 由 Host 自己报告（`GetResourceUsage`）。
Host 以 `--memory-generation=off` 启动：不起后台调度器（定时运行、兜底时间线），记忆生成只按评测持有的游标经 `RunGeneration` 运行——与进程内驱动相同（它也不起调度器）。

不带模型的两种驱动的对照见 §7.6。

**带模型的评价项（2026-12-16）。** `--driver host` 现在接受 `--engine claude`、`--qa-model`、`--classifier-model`，十五个评价项全部经 Host 运行。
语义以进程内驱动为准，逐项对应（左列的 Swift 实现 2026-12-20 已删除，表格保留作为 Hub 一侧语义的出处）：

| 进程内驱动（`InProcessSUT.swift`） | Host 上（测试控制服务，只在测试构建里） |
|---|---|
| `generationDefaults`：`GenerationPlanner.Configuration().dayCloseGrace` | `GetGenerationDefaults`：`memorygen.DefaultPlannerConfig().DayCloseGrace`（同为 30 分钟） |
| `planGeneration`：`GenerationPlanner.nextRun`，单次增量的上限可改 | `PlanGeneration`：`memorygen.Planner.NextRun`，同样的参数（纯函数，状态都在请求里） |
| `runGeneration`：每次运行新建执行器、包一层 `TracingExecutor`，`MemoryGenerationTask.run`（缺省配置） | `RunGeneration`：每次运行由 `memorygen.EngineFactory` 新建执行器、包一层 `tracingExecutor`（`toolloop.Tool.Observed`，改名前是 `agent.Tool.Observed`），`memorygen.Task.Run`（`DefaultTaskConfig`）。运行记录的状态、失败类别、步数、工具调用与无效调用、用量、写入接受 / 拒绝与拒绝原因（取这次运行的审计）同样填；另报 `prompt_digest`、`tools_digest` |
| 运行内部的模型重试：不上报 | 原生循环（API Key / 外部模型服务；当时还有本机模型）有重试时报 `all_attempts`（用量已含被丢弃的那几次，调用数 = 步数 + 重试）；Claude Code 的重试在 CLI 内部，两边都看不到 |
| 请求里的"现在"：不用（派生数据的时间戳取真实时间） | 同样不用 |
| `enableReadClassification`：只对 Claude Code 引擎；`ReadClassificationBench.make` 用同一个记忆模型的分类器，写下分类器的云端引擎授权，单独建一个分类服务 | 同上：`DescribeClassifier` 判断可用，`RunGeneration` 带 `read_classification`；Host 用 `privacy.MakeClassifier`（同一个记忆模型，按顺序输出，经外发闸门）写下授权、单独建一个 `privacy.Service`（触发来源 `memory-agent:read` / `memory-agent:overview` 相同） |
| `toolCallTranscript`：工具名、参数、正文原文、是否出错，运行序号从 1 起 | `GetToolCallTranscript`：同样的字段。参数里非字符串的值写成规范 JSON（Swift 写成 `JSONValue` 的调试描述）；评分只用工具名、正文与是否出错 |
| `ask`：`AssistantSession` × 2（提供 / 不提供 Amai 上下文，共用一个作答模型）、`DatabaseMemorySource`（主体 `assistant`、新安装的默认授权、屏幕历史、没有向量）、检索索引在评测的临时目录、时钟固定在第一次提问的"现在"；`prepare → send`，返回提示词里最后一条用户消息 | `AskAssistant`：`assistant.Service`（`AssistantSession` 的移植）× 2，`assistant.NewDatabaseSource` 同样的分区与主体，检索索引在请求给的工作目录（评测的临时目录），时钟同样固定；`Prepare → Ask`，返回同样的字段。提示词里的时区与进程内相同（评测进程所在机器的时区，`prompt_time_zone`），检索的"一天"用场景的时区 |
| `classifierIdentifier` / `drainClassificationQueue`：`MemoryEngineClassifierFactory`（Claude Code）+ `PrivacyClassificationWorker`（E11 的评测设置），反复 `runOnce` 到没有可做的 | `DescribeClassifier` / `DrainClassificationQueue`：`privacy.MakeClassifier` + 测试构建里的批处理（`drainOnce`：同样的取数、复用、组批 `privacy.Pack`、写回 `privacy.Apply`、退避；一批一个窗口、40 块、8 个上下文块、一轮 5 批，单批 300 秒，失败 3 次后停在长间隔）。Host 的正式代码没有这个后台循环（它从 2026-11-27 起不在 App 里运行） |

模型的来源两边相同：`--engine claude --engine-model <m>` 在进程内是 Swift 的 `ClaudeCodeExecutor`（经 `mcp-relay` 转接，已删除），在 Hub 上是
`claudecode.ClaudeCodeExecutor`（改名前是 `agentmcp`；`memorygen.EngineFactory` 造出；内部 MCP 入口是回环 HTTP），都是本机已登录的 `claude -p`，参数除
`--mcp-config` 外相同，访问主体都是 `claude-code`（Host 的正式装配给它的主体名是 `claude-code:<模型>`，测试构建按评测改回，正式构建不受影响）。
作答模型 `--qa-model <m>` 两边都是 Claude Code 的一次性对话客户端（`ClaudeCodeClient`，Host 的助手选 Claude 订阅时用的同一个）；
分类器 `--classifier-model <m>` 两边都是 Claude Code 的按顺序输出分类器。Judge 是评测自己的模型，不经被测系统：现在是评测进程里的 `ClaudeCodeJudge`（`Effectiveness/ClaudeCodeJudge.swift`，与原来 Swift 的 Claude Code 客户端同样的参数与 stream-json 输入）。

内置推理删除之后（ADR-0023）没有本机模型：`--engine` 只接受 `claude`，`--qa-model` / `--judge-model` 只接受 Claude Code 的模型别名，`mlx:` 开头的取值报错。

**不调用模型的替身（测试构建）。** Host 进程的环境变量 `AMAI_HUB_TEST_GENERATION_ENGINE=scripted`、`AMAI_HUB_TEST_ASSISTANT_MODEL=scripted`、
`AMAI_HUB_TEST_CLASSIFIER=scripted` 分别把记忆生成、作答、分类换成确定的脚本（`src/hub/internal/testcontrol/benchscript.go` 等），
`HubDriver.environment` 传给 Host；正式运行不设，amai-bench 启动 Host 时还会去掉调用方环境里全部 `AMAI_HUB_` 开头的变量。
进程内驱动当时用同样的脚本经 `InProcessDriver.executorOverride` / `chatOverride` / `classifierOverride` 注入。`HubModelItemsTests` 原来在小场景上用两种驱动各跑一遍
记忆生成与问答、E11 的批处理并逐项对照；进程内驱动删除之前把它一侧的结果录成冻结参照（`src/node/macos/Tests/AmaiBenchmarkTests/Fixtures/golden/host-model-items*.json`，录制时核对过与 Hub 一侧逐项相同），现在只跑 Hub 一侧、与参照比较。比较的内容：运行次数、模式、状态、步数、工具调用、用量、写入与拒绝原因逐次相同；工具调用的转录调用序列、
运行序号、结局、参数的键与字符串值相同，概览原文抹掉标识后相同；活动与记忆条数相同；问答的回答、提示词里的记忆块（抹掉标识）、
召回的证据与来源条数相同；Model 评价项的三项总用量两边有值且相同；增量 / 日终 × 中文 / 英文四种运行的提示词摘要与工具目录摘要两边相同
（系统提示只随语言变，两种语言各一个摘要）；E11 的分类结果与分类器调用次数相同。改了 Go 的提示词或工具目录时摘要按预期变化，审阅之后从 Hub 一侧重录（见 `HubModelItemsTests` 的文件头）。读后分类在进程内驱动的替身下不开启（与改造前相同），
它在 Host 一侧由 `src/hub/internal/testcontrol` 的 Go 测试覆盖（分类记账里出现 `memory-agent:*`，提示词摘要换成"自动分类"的那一版）。

**正式对比的运行（需要模型，在空闲的机器上做）。** 参数与现有基线相同，两种驱动各跑一次，release 构建，运行前暂停日常 Amai 的记录。
（2026-12-16 按下面的命令运行过，结果见 §10。这是当时的仓库布局与选项：`--driver` 与进程内驱动已删除，这组命令不能再运行；现在的命令见 §8。）

```sh
swift build --build-system native -c release --product amai-bench --scratch-path .build/bench
B=.build/bench/release/amai-bench
(cd src/hub && go build -tags amai_testcontrol -o ../../.build/bench/amai-hub-test ./cmd/amai-hub)

$B run --driver in-process \
  --engine claude --engine-model sonnet --qa-model sonnet --judge-model opus --classifier-model sonnet --repeat 3 --label driver-inprocess-r3
$B run --driver host --hub-binary .build/bench/amai-hub-test \
  --engine claude --engine-model sonnet --qa-model sonnet --judge-model opus --classifier-model sonnet --repeat 3 --label driver-host-r3

$B compare eval/benchmark/results/<时间>-driver-inprocess-r3 eval/benchmark/results/<时间>-driver-host-r3 --output driver-compare.md
```

`compare` 按（指标，条件）对齐，变好 / 变差的阈值与"可能是噪声"的判断与版本比较相同（§8.2）。两次运行都会与登记的基线比较（写进各自的报告），
那是另一回事：驱动之间的结论只看 `compare` 的输出。

估计的模型用量（按基线 `20261213-231447-baseline-0.3.0-r3` 的记录，每种驱动、三次重复合计；两种驱动加起来翻倍）：记忆生成 33 次运行、
约 153 次模型调用、输入约 290 万 token（缓存命中约 94%）、输出约 1.3 万；读后分类约 21 次请求、输入约 28 万；问答 90 次作答（sonnet，
15 道题 × 两种条件 × 3）与 90 次 Judge（opus），它们的 token 不在结果里；E11 约 180 次分类调用（sonnet）。基线三次用时 33.5 分钟。

**两种驱动之间不可比的项：**

- 存储增长量、全文索引字节、检索耗时、入库耗时、感知阶段的识别耗时：不带模型时已经不同，原因见 §7.6（Go 的 SQLite 驱动与 Host 的设计，入库耗时的定义不同）。问答的检索与组装耗时（准备、记忆、首字）同样在 modernc 的 SQLite 上量，预计 Host 偏慢。
- CPU、内存、能耗：进程不同、阶段内的工作不同（§7.6）。记忆生成阶段 Claude Code 子进程的 CPU 在进程内驱动下是评测进程的子进程，在 Host 驱动下由 Host 报告。
- 记忆生成的每次运行耗时含 Host 的进程间往返（毫秒级，相对几秒到几十秒的运行可以忽略）；Claude Code 的转接不同（转接进程 / 回环 HTTP），执行器在停滞、取消时的处理也不同（Go 的执行器有 10 分钟的停滞上限并结束整个进程组），只在出故障时有差别。
- 模型的随机性：两次运行的模型输出本来就不同，单次比较没有意义，要看 `--repeat 3` 的均值与噪声判断。条件里写着运行次数的 13 条 Model 测量，一边多重试一次就不可比（§7.3 的原有规则）；按进程与包含重试的 8 条新指标不受影响。
- 检索 Hit@1 / Recall@1 / Precision@1：相关度并列时排第一的不稳定（§7.5），与驱动无关。
- 工具调用转录里非字符串参数的写法不同（只在 `details/` 里，不进评分）。

### 7.5 参照测试：改造没有改变数字

`src/node/macos/Tests/AmaiBenchmarkTests/Fixtures/harness-reference/` 是在接口引入**之前**（提交 `ec4796d`，评测仍直接调用产品类型）由 `HarnessReferenceTests` 生成并提交的参照；之后每次运行测试都重新生成同一份文档比较。Swift 后端删除之后（2026-12-20），三段都改经 Host 驱动（amai-hub 的测试构建）重新生成；录参照的进程内实现已经没有了，参照文件不再重录。参照录下之后有意改动的文字（例如"没有选择引擎"的说明不再提 mlx）在 `HarnessReferenceTests.intendedChanges` 里逐条列出，比较前在参照上替换。

| 段 | 运行 | 经过 |
|---|---|---|
| `tiny-direct` | 小场景按构造入库 → 脚本化的记忆生成（读概览与检索，写活动与记忆，建人物并关联，撤下旧值；其中有被校验拒绝的写入）→ 固定回答的作答与 Judge → 十五个评价项 | 接口的 A–K 各组，访问矩阵的 224 个组合。**现在只比较与记忆生成、问答无关的部分**：录制时的脚本化引擎与固定回答只在进程内存在，Host 的假引擎（`BenchScript`）是另一份脚本；记忆、事实性、一致性、问答、模型用量与活动 / 记忆一级的归属不比（它们经 Host 的检查是 `HubModelItemsTests` 的冻结参照与 `ScoringTests`） |
| `tiny-perception` | 同一个小场景走正式的采集器与 Apple Vision | 窗口批次入库这条路径、入库统计 |
| `stress-direct` | `similar-text` 与 `low-info-dwell` 两个按构造入库的压力实验 | 压力曲线与压力测量 |

文档里有每条测量的数值、分子分母、n、区间、分组、数据集、Ground Truth、条件字符串与说明，以及漏斗、混淆矩阵、失败案例、压力曲线，和 `ScenarioRun` 里的每一样证据（批次、感知数据、概览的渲染文本与摘录、检索的命中、运行记录、工具调用的转录、活动、记忆、证据链、人物、助手看到的记忆块与来源）。

另有两项：`SUTInterfaceTests.roundTrip` 把 Host 驱动换成"每个值都做一次 JSON 往返"的包装，第一段的文档须与不包装时逐字相同（接口上有字段没有进入可序列化的值、或往返后变了，就对不上）；`baselineUntouched` 断言基线里 68 个指标的定义、公式、单位与现在的目录相同。原来的 `privacyClassification`（E11 经接口与经 `AmaiPrivacyEval` 的直接调用逐条比较）随 Swift 后端删除；E11 经 Host 的跑空与进程内录下的值比较，见 `HubModelItemsTests.classification`。

**debug 与 release 两种构建都要跑。** `swift test` 缺省是 debug 构建，`amai-bench` 的正式运行是 release 构建，两者可以不一样：接口刚引入时，访问主体的值类型是"种类 + 名字"的结构体，debug 下参照测试全部通过，release 下（Swift 6.4）传给概览的本机引擎主体到了被调用的一侧却成了云端引擎主体——单独调用对应函数是对的，错在优化之后的调用处；换成云端引擎时它会被悄悄换成另一个主体而不报错。这是在 release 构建上试跑时发现的。现在这几个值类型（`SUTPrincipal`、`SUTScope`、`SUTDerivedRef`）与存储层的枚举同样的形状；对应关系原来由进程内驱动在每次建库时核对（`InProcessSUT.verifyMappings`，已随它删除），现在由 `SUTInterfaceTests.mapping` 核对（接口的主体与等级与产品类型逐字相同、Hub 驱动映射每一个等级）。参照测试在 release 下也通过：

```sh
swift test --package-path src/node/macos --build-system native -c release -Xswiftc -enable-testing --scratch-path .build/bench-test --filter AmaiBenchmarkTests
```

（debug 构建的同一组测试是 `scripts/test.sh swift AmaiBenchmarkTests`。）

改动接口或驱动之后两种构建都要跑；只跑 debug 不能说明 release 下的数字没有变。

**检出能力**（提交前各做过一次注入确认）：接口层丢字段（摘录的"输入框"标记恒为假）、改顺序（检索命中倒序）、改数量（被拒写入计为 0），参照测试都失败。

**全量的前后对照（2026-12-15）。** 同一台机器、release 构建、不带模型，改造之前（`46af608`）与之后各跑一次完整的 `amai-bench run`（两个共享场景、8 个压力实验的 36 档、误脱敏集、渲染样本、访问矩阵）：

| 比较的东西 | 结果 |
|---|---|
| 改造之前的 114 条测量 | 之后全部都在，顺序相同；92 条的状态、数值、分子、分母、n、数据集、Ground Truth、条件字符串逐项相同 |
| 不同的 22 条 | 18 条是实测的耗时与资源读数（Compute、Energy、Latency），数值本来每次不同；1 条是主数据库目录的总字节数（差 2%，各分项相同）；3 条是 K=1 的检索指标（Hit@1、Recall@1、Precision@1：7/12 对 6/12） |
| 7 条压力曲线、2 张漏斗表、5 个混淆矩阵、49 条失败案例 | 逐值相同 |
| 之后多出的 40 条 | 全部属于新增的 8 个指标 |
| 结果文件的格式 | 顶层的键与测量的字段相同；`options` 多一个 `driver`；访问矩阵的 `path` 与 `sha256` 按预期变化 |

K=1 的三条不是改造带来的：同一个二进制连跑三次，Hit@1 是 8/12、8/12、6/12（K=5、K=10 每次相同）；基线的三次重复是 6、8、7。排第一的命中在相关度并列时不稳定，这是产品检索排序的现状，样本只有 12 道题。它在 `check` 里会被判为变好或变差（阈值 2 个百分点）。

这次对照没有用 `check` 下结论：登记的基线是带模型的三次重复，拿不带模型的运行去比，除了上面的 K=1，概览与检索两个阶段的内存也会被判为变差（带模型时这两个阶段排在记忆生成之后，不带模型时紧接着感知；改造之前的那次不带模型的运行是同样的读数）。带模型的 55 条测量在改造之后没有运行过。

**项目结构重构的前后对照（2026-12-20，Hub 驱动，不带模型）。** 删除进程内驱动之后，参照测试只能经 Hub 驱动生成，"改造没有改变数字"
改由不带模型的全量运行之间的 `compare` 判断（详细记录在 `docs/project-structure-plan.md` §8 的阶段 1、阶段 3）：

| 对比 | 结果 |
|---|---|
| `20261216-042437-hc-host-r3`（Host–Client 重构时的 Hub 驱动运行）→ `20261220-194353-ps-phase1-host-offline`（阶段 1，`ec1df5b`） | 持平 66、变差 3。变差的都是 K=1 的屏幕记录检索（Hit@1、Precision@1、Recall@1），K≥3 全部持平；这条检索按时间排序，第一条取决于合成采集的时刻，判为已知噪声（上面的 K=1 一段）。隐私硬性条件全部通过 |
| `20261220-194353-ps-phase1-host-offline` → `20261220-222603-ps-phase3-host-offline`（阶段 3，删除 Swift 后端之后，`56ebce5`） | 变好 8、变差 1、持平 108。变差的是 Recall@1（29.9% → 25.7%，同样代码的历次运行在 21.5%–33.4% 之间），判为同分排序的波动；变好的是感知阶段的 CPU 与能耗、检索阶段的平均内存。隐私硬性条件全部通过（越权访问 0/224） |

结论：两次都没有归因于重构的退化。阶段 4（搬目录）与阶段 5（改名）不改感知、入库、检索、记忆生成、提示词与隐私分类的行为，没有再运行
Benchmark（评测框架里保留旧名的标签与 JSON 键由 `SUTInterfaceTests`、`HarnessReferenceTests` 覆盖）。带模型的部分在重构之后没有运行过：
2026-12-21 用户决定暂不重录带模型的基线，阶段 3 的离线运行无退化就不再重复（2026-12-25 已重录，见 §10）。

**盲区：**

- 实测的耗时与资源读数（Compute、Energy、Latency 三个评价项，目录字节数与全文索引字节数，渲染样本的识别）只比较测量的键、n 与条件字符串，不比较数值。接口层如果让这些读数系统性地变大，参照测试看不到。
- 随机的标识换成了别名或抹掉；依赖标识具体取值的行为不在比较范围内。
- 真实模型的输出不在其中：脚本化的执行器走的是同一个 `AgentRunHost`，但 Claude Code 经 MCP 转接、本机 MLX 循环（已删除）、读后分类（需要真实的分类器）这三条路径没有被参照覆盖。
- 参照本身规模小：一个 4 分钟的小场景与两个压力实验。`workday`、`update-3day` 与另外 6 个压力实验上的等价来自上面那一次全量对照，它没有固定成测试（走正式采集器的部分受机器负载影响，机器忙时逐值相等不是可靠的判据）。
- 事后补做识别只在机器忙到有窗口没能当场识别时才发生，参照里没有出现过。

### 7.6 两种驱动的对照（不带模型，2026-12-15）

> 当时的记录。进程内驱动 2026-12-20 已删除，这里的差异（存储增长量、检索耗时等）解释的是基线 `20261216-035007-baseline-hc-inprocess-r3`
> （进程内驱动）与之后 Hub 驱动的运行之间为什么有些项不可比。

同一份代码（`b23efd7` 加本节的文档改动）、release 构建，`amai-bench run`（不带模型的全量：两个共享场景、8 个压力实验的 36 档、误脱敏集、渲染样本、访问矩阵）
分别用 `--driver in-process` 与 `--driver host` 各跑两次（交替：进程内、Host、Host、进程内）。机器上同时有别的构建：第一对开始时负载约 14（之前一分钟约 32），
第二对约 4–7。结果在评测临时目录里，没有放进 `eval/benchmark/results/`。

| 比较的东西 | 结果 |
|---|---|
| 154 条测量里与资源无关的部分 | 两次对照里各 95 条的状态、数值、分子、分母、n、数据集、Ground Truth、条件字符串逐项相同 |
| 7 条压力曲线、2 张漏斗表、5 个混淆矩阵、49 条失败案例 | 两次都逐值相同 |
| 38 份概览原文（`details/*-overview.txt`） | 抹掉随机的感知数据与内容块标识之后逐字相同 |
| 隐私硬性条件 | 两种驱动都通过：禁止采集 0/2、泄漏 0/9、越权访问 0/224（允许读却没读到的组合也都是 0） |
| Host 多出的 12 条测量 | 按进程分列的 Host 一项（进程内驱动下为不适用） |

逐条的差异与解释：

| 差异 | 进程内 | Host | 解释 |
|---|---|---|---|
| 检索 Hit@1 / Recall@1 / Precision@1 | 6/12、9/12 | 8/12、7/12 | 不是驱动造成的：同一驱动两次之间也在变（§7.5 已记录的相关度并列时排第一的不稳定）。K=5、K=10 每次都相同 |
| 存储增长量（主数据库目录） | 4.57、4.50 MB/h | 8.90、8.91 MB/h | **Go Host 的行为差异。** 文字块、图像两项相同；差在 SQLite 文件。① WAL：系统自带的 SQLite（Swift 经 GRDB 使用）缺省 `journal_size_limit = 32768`，检查点之后把 WAL 截回 32 KB；Go 的 `modernc.org/sqlite` 缺省是 -1（不截断），WAL 长到约 4.3 MB 后一直保持。最小复现：`/usr/bin/sqlite3 x.db "PRAGMA journal_mode=WAL; PRAGMA journal_size_limit;"` 得 32768；在 `src/hub/internal/store` 用 `store.Open` 打开后查 `PRAGMA journal_size_limit` 得 -1（`src/hub/internal/store/store.go` 的连接参数没有设它）。workday 运行中每 0.5 秒的目录快照：进程内的 WAL 在 0.03–4.1 MB 之间锯齿状起落，Host 的停在 4.2–4.3 MB。② 主库文件本身也大约 40%（workday 结束时 1.93 MB 对 1.38 MB），没有逐表核对来源。③ Host 自己的文件（身份证书与私钥、令牌、运行信息）约 1 KB，可以忽略 |
| 全文索引字节 | 79.5 KB/h | 82.2 KB/h | Go 的索引大约 3%，两次相同；没有核对来源 |
| 检索耗时（服务端） | 3.30、3.41 ms | 5.31、5.85 ms | 两边量的都是存储层检索那一段（Host 由测试构建的响应头报告处理器耗时），Go 一侧稳定地慢约 60%。没有定位原因 |
| 入库耗时 | 1.22、1.31 ms | 3.13、3.44 ms | 定义不同（§7.4）：Host 驱动量的是封装文字与画面、上传、进程间往返与写库的整段 |
| 识别耗时（感知阶段） | 94、106 ms | 129、135 ms | 感知阶段，受负载影响；但两对里 Host 都高。可能的原因：Host 驱动在采集路径上同步封装画面（HEIC 编码），且 Host 进程同时在写库，与 Apple Vision 争用 CPU。没有验证 |
| 概览耗时、信息可用延迟 | — | — | 差异在两次之间的波动范围内 |
| CPU、内存、能耗 | — | — | 进程不同、阶段内的工作不同（Host 一侧多了编解码与传输，Client 一侧在窗口批次路径上同步编码画面），只记录，不比较 |

结论：Bridge 之后不依赖模型的测量（保留、可达性的概览与 K=5/10 检索、归属的前三项、隐私的泄漏与访问矩阵、压力曲线）两种驱动一致；
存储增长量与检索耗时的差异来自 Go Host，按约定没有为了让数字一致去改 Host，记在这里待决定。

**差异的来源（调查，2026-12-15，`1e2d867`）。** 同一份 workday 数据（`amai-bench run --scenario workday --item retention`，release 构建，
两种驱动各一次），在 `ScenarioRunner.run` 返回之后把库目录复制出来（临时改动，没有提交），用系统的 `/usr/bin/sqlite3`（3.54.0）
做 `wal_checkpoint(TRUNCATE)` 之后逐表比较 `dbstat`。两个库的页大小（4096）、`auto_vacuum`（0）、空闲页（0）相同；
感知数据逐行比较，每一列的取值相同（`raw_ref` 除外，见下）。

① 主库文件（Go 477 页对 Swift 358 页，+119 页）：

| 来源 | 页数 | 说明 |
|---|---|---|
| `change_log` 与 `change_log_seq` | +67 | 迁移 0005 的变更日志：每条感知数据一行（种类、36 字符的标识、序号）外加按序号的索引。触发器只保留最近 10000 个序号，**有上限**（约 300 页），长时间运行时不随数据线性增长 |
| `capture` 的设备与流字段，`capture_stream`、`capture_device_time` 两个索引 | +16 | 迁移 0002 的多设备字段（`device_id`、`stream_id`、`stream_seq`、`received_at`） |
| `observation` | +7 | 三项相抵：`device_id`（+10.7 KB）；Host 不保存原始缓冲的引用，`raw_ref` 全为 NULL（−29 KB）；**整数值的 REAL 按 8 字节浮点存**（+46 KB，见下） |
| 新表与它们的索引、`sqlite_schema` | 约 +26 | Host 才有的十几张表（设备、流、缺口、令牌、设置、迁移记录……）各占一页，`sqlite_schema` 多 6 页 |
| `observation_wall_time`、`observation_context_time` | +2 | 索引里的 `wall_time` 同样是 8 字节浮点 |
| `block_fts_data` | +1 | 见 ② |

整数值的 REAL：Swift 写的库里 `observation.x/y/w/h` 1384 行全部按整数存（`visible_fraction` 1383/1384，`wall_time` 30/2132），
Go 写的库里全部是 8 字节浮点（记录头的类型码 7）；读出来的值与 `typeof` 两边相同（都是 `real`）。最小复现：
`CREATE TABLE b (id INTEGER PRIMARY KEY, x REAL); CREATE INDEX b_x ON b(x); INSERT INTO b VALUES (1, 25.0)`，
系统 SQLite 3.54.0 与 Python 自带的 3.53.4 存为整数，`modernc.org/sqlite` v1.64.0（SQLite 3.54.1）存为浮点；表上**没有**索引时两边都存为整数。
原因在 SQLite 本身：有索引时插入先经 `OP_Affinity` 套用列的亲和性，3.53.0 的 `OP_Affinity` 把 REAL 列里的整数值标成 IntReal（按整数存），
上游主干把这一步改成只在 P5 非零时做，否则转成浮点；modernc v1.64.0 生成的 `OP_Affinity` 直接转成浮点。改成绑定 `int64` 也一样（同一条路径），
Go 代码这一侧没有办法绕开。这是驱动内嵌的 SQLite 版本的行为，不是我们的建表或写入与 Swift 不一致；系统 SQLite 升级之后 Swift 一侧也可能变成这样。

② 全文索引（+1 页，约 3%）：`fts5vocab` 统计两边相同（827 个词、19486 次出现）。差别在段的布局：结构记录里 Go 有 13 个段、写入计数 54，
Swift 12 个段、53。对两份副本各做一次 `'optimize'` 之后都是 18 行、64014 字节，逐字节同样大小。索引内容一致，多出来的是一个还没有合并的小段。

③ 检索的服务端耗时：同一个库（Host 写的 workday 库）、benchmark 的 10 个查询、同样的访问主体（本机引擎）与条数（处理器向存储层要 `size+1` = 11 条）：

| 测的是什么 | 每次查询 |
|---|---|
| Go `Store.SearchObservations` 整段（`testing.B`，3 次） | 5.35–5.7 ms |
| 只执行主查询（同一句 SQL，参数代成字面量），modernc | 4.76–4.84 ms |
| 同一句 SQL，C 的 SQLite（Python 3.53.4 / `sqlite3` 命令行 3.54.0） | 2.6 ms / 2.6–2.7 ms（命令行含输出） |

两边的查询计划（`EXPLAIN QUERY PLAN`，117 行）逐行相同，SQL 与 Swift 的 `searchObservations` 逐字对应。pprof：存储层的 CPU 几乎全部在
`sqlite3_step` 里（`_sqlite3VdbeExec` 及其下的 B 树、排序、`walBeginReadTransaction` 的 `fcntl`），逐条读取内容块、摘录与大小写折叠合计不到 1%。
所以差距是驱动固有的：同一句 SQL 在 modernc 上约是 C 的 1.85 倍；主查询之外的部分 Go 约 0.5–0.8 ms，与 Swift（3.3 ms 减去主查询约 2.6 ms）相当。
请求的 context 可取消时 modernc 每条语句多起一个 goroutine 并装进度回调，实测对耗时没有影响（5.35 对 5.37 ms）。
`pthread_cond_signal` 在 CPU 采样里占三成多，来自 `database/sql` 为每个事务与每个结果集起的 goroutine，在别的线程上，不在检索的关键路径上。

④ 识别耗时（Host 驱动高约 30%）没有验证。

结论：三项都没有改 Host 代码。① 的大头是 Host 的设计（多设备字段、变更日志，后者有上限），整数值 REAL 的 8 字节存储来自驱动内嵌的 SQLite 版本；
② 是合并时机，内容一致；③ 是 modernc 的执行速度。

### 7.7 评测方法变更记录

评测方法指"怎样运行"（进程、顺序、生命周期），不含评分代码、指标定义与阈值。结果文件的 `method` 字段记录方法版本，
报告的开头写出它；旧的结果文件没有这个字段，即方法 1。

| 方法 | 起始 | 内容 |
|---|---|---|
| 1 | 新版 Benchmark 起（2026-12-13） | 压力实验在第 1 次重复的评价阶段里、与资源阶段同一个评测进程中运行；每个场景的 Host 留到这一次重复的评价结束 |
| 2 | 2026-12-16 | 压力实验在独立的子进程里运行（`amai-bench stress-worker`，结果并回同一个 `result.json`）；每个场景取数完成后关掉它的 Host、确认进程已经退出，下一个场景才开始 |

**方法 2 的变化。**

- 压力实验：`run` 在原来的位置（第 1 次重复的评价末尾）启动 `amai-bench stress-worker`，子进程读同一份数据集、用同一个驱动跑 `StressSuite.runAll`，
  把测量、曲线、数据集、说明、失败案例与运行错误写成 JSON，父进程原样并进评测上下文（`src/node/macos/Sources/AmaiBenchmark/Common/StressWorker.swift`）。
  子进程失败记为运行错误（结果不完整），不退回在评测进程里跑。单元测试不设子进程，仍在进程内运行。
- 场景的 Host：`ScenarioRunner.run` 返回之后，评测先读下泄漏检查要的落盘字节（Host 收尾时会把 WAL 并回主库，读的必须是收尾之前的字节），
  再 `shutdown` 被测系统（Host 驱动：SIGTERM，10 秒内没退出就 SIGKILL，等到进程退出），并确认进程不在了；没有退出记为运行错误。
  评价器只读 `ScenarioRun` 与数据目录里的文件，不需要运行中的 Host。进程内驱动（已删除）没有单独的进程，这一步什么都不做。
- 测试与评测启动的 Host 都带 `serve --exit-with-parent`：评测进程被杀时 Host 自己退出（见 `docs/audits/2026-12-16-memory-footprint.md` §9.2）。

**原因。** 内存调查（`docs/audits/2026-12-16-memory-footprint.md` §2、§2.4、§7）：压力实验只在第 1 次重复里跑，它留在评测进程里的内存
（当时 `HubClient` 的计时器泄漏约 25–30 MB，以及已释放、未归还的 malloc 内存）算进了第 2、3 次重复里概览、检索、问答等阶段的"Client"与"合计"读数，
Host 驱动下第 2、3 次比第 1 次高 30–38 MB；另外压力实验期间机器上同时有 3 个 Host（合计 80–100 MB），没有计入指标，却是评测机器上真实的占用。

**对可比性的影响。**

- 资源类指标（CPU 时间、GPU 时间、内存平均与峰值、额外功耗，以及按进程分列的四个指标）与方法 1 的结果**不可直接比较**：这些测量的条件字符串
  带上了"评测方法 2：压力实验在独立进程，场景结束即关闭 Host"，`compare` 按原有的"运行条件不同则不可比"规则标为不可比，`compare` 的逻辑没有改。
  需要比较资源时，两边都用方法 2 重跑。
- 其余指标（完整性、正确性、耗时、存储、模型用量、下游有效性）不受影响，条件字符串不变，照常与旧基线比较。压力实验在子进程里的测量与在评测进程里相同：
  `StressWorkerTests` 在两个确定性的压力实验上逐项对照（计时类的数值不比）。
- 单元测试与参照测试不设子进程（压力实验在评测进程内运行），条件字符串保持原样，参照不随之改变；`amai-bench run` 总是用子进程。

**Agent QA 装置的修正（2026-12-23）。** 不属于上面的方法版本，只影响 `agent_qa`（最后一条也影响多日场景的 `qa`）；12-22 的基线结果文件保持原样：

| 问题 | 影响 | 修正 |
|---|---|---|
| 重复作答当成独立样本 | 区间偏窄（12-22 基线的区间都是） | 按题目计（§7.2） |
| Judge 的"看到的记忆"最多 6000 字符 | 工具结果长时 Judge 看不全，会把有依据的说法判成无依据 | Agent QA 的 Judge 放宽到 6 万字符；内置 QA 不变（它的上下文本来就短） |
| 被测的 Claude Code 能用跨会话的内置工具（列出其他会话、发消息、定时任务等） | 作答可能接触到本机其他会话，隔离不完整 | 三组都用 `--disallowedTools` 去掉这些工具 |
| 证据的日期总按场景第一天写给 Judge 与 Oracle | 多日场景里 "昨天""上周" 一类的题会误判 | 用事实第一次出现的日期与时刻 |
| Oracle 的聊天原文没有发送人 | "我订好了"分不清是谁说的，Oracle 会答错归属（冒烟里 1 题） | 原文后附发送人（与辅助功能树给出的一致） |
| 内置 QA 的增益用逐题正态近似 | 区间上限会超过 100 pp | 与 Agent QA 用同一套按题配对的方法（§7.2） |
| Judge 调用失败不重试，错误只记类型名 | 一次失败丢掉整道题的评分，原因看不出来（12-23 完整运行里 12 次，§10.2） | 用同一份提示词重试一次；记录错误说明（**完整运行之后**才改） |
| 两条禁止说法过严（cafe-opening Q08、Q11） | 正确或拒答的回答被计为幻觉（12-23 完整运行里 5 次：MCP 3、Baseline 2） | 加排除条件（**完整运行之后**才改；场景文件的摘要因此与那次运行不同） |
| Judge 失败的作答没有办法补评 | 整次实验只差几条评分也要重跑 | `amai-bench rescore`：用保存的回答补评并重算，写进新的目录，不改原运行（**完整运行之后**才加） |
| 只有一个正确率 | "按授权读不到"与"没有检索到、答错"混在一起，看不出问题在产品还是在授权 | 分开报告端到端与授权范围内（§7.8；**完整运行之后**才加，补评时算出） |
| 内置 QA 答错的题按"任何一道题检索到该事实"归因 | 同一事实被别的题检索到时，误标成"记忆与检索都有，回答仍不对"（12-23 完整运行里 4 题） | 按这道题自己拿到的上下文判断（**完整运行之后**才改；漏斗的口径不变） |

### 7.8 外部 Agent 问答（Agent QA，2026-12-22；2026-12-23 扩充）

评价项 `agent_qa`（Effectiveness）回答的问题是：**一个真实的外部 Agent 按正常方式接入 Amai 的对外 MCP 之后，问题答得好不好；比不接入好多少，离"直接拿到正确证据"还差多少；没答对时问题在哪一段。** QA 评的是 Amai 原来自带的助手（检索由产品代码决定，2026-12-27 已从产品移除，ADR-0030）；这里的检索由外部 Agent 自己决定（调不调用、调哪个工具、用什么参数）。

代码：`Effectiveness/AgentQA.swift`（运行、Claude Code 的调用与输出解析、最小的 stdio MCP 客户端、明细）、`Effectiveness/AgentQAEvaluator.swift`（指标与归因），题型标注 `eval/benchmark/datasets/agent-qa/question-types.json`。

**三组。** 同一道题、同一个模型、同样的 CLI 参数，只差 MCP 配置与可用工具：

| 组 | Agent 拿到什么 |
|---|---|
| Baseline | 不接入 Amai（`--strict-mcp-config` 加一份空的 MCP 配置） |
| MCP | 接入被测 Hub 的**正式对外 MCP**（`amai-hub mcp --url … --token-file …` 这个 stdio 转发器，与用户在 Claude Code 里配置的方式相同；服务端的 instructions 与工具说明原样）。用户消息只有问题本身，**不提示**使用 Amai；调不调用由 Agent 自己决定 |
| Oracle | 不接入 Amai；用户消息里附上这道题依据的事实在屏幕上出现过的原文（应用 · 窗口 · 时刻），以及被它们取代的旧值的原文（更新题要能看到新旧两条）；**不给参考答案**。无记录的题附"没有找到相关记录" |

**作答。** 真实的 Claude Code CLI（`claude -p --output-format stream-json`），每次作答一个新进程、一个新的空工作目录：

- `--no-session-persistence`、`--setting-sources project`（工作目录是空的，等于不读用户与项目的设置、CLAUDE.md、插件、钩子）、`--disable-slash-commands`、环境变量 `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`（不读写 Claude Code 的 auto-memory）。环境只传 `HOME`、`PATH`、`TMPDIR`、`LANG` 等几项。这样每道题与 Claude Code 自己的历史、记忆以及其他题目隔离。
- 工具用 CLI 的缺省集合，`--permission-prompts none`：需要批准的调用（工作目录之外的读取、大部分 Bash）一律拒绝，Agent 实际只能碰空的工作目录；MCP 组另加 `--allowedTools mcp__amai`（只读工具，相当于用户在接入时点了"总是允许"）。最初只给 `ToolSearch` 一个工具，Baseline 在没有任何可用工具时把"伪工具调用"写成了回答正文，与正常使用差得太远，所以改成缺省工具集。
- `--append-system-prompt` 只加一句当前时间（"现在" = 场景结束 + 2 小时，与 QA 相同），三组相同，不提 Amai、记忆或工具。Hub 的 MCP 服务用同一个"现在"解析"今天""昨天"、计算召回的时间衰减：测试构建的环境变量 `AMAI_HUB_TEST_MCP_NOW`（`src/hub/internal/testcontrol`，`TestBuildHooks.MCPNow`；正式构建没有这个入口）。
- `--max-budget-usd 1`、600 秒超时，防止失控的循环；`--effort` 由 `--agent-qa-effort` 给出，不给时用 CLI 缺省值（结果的条件里注明）。
- 记录每次作答的模型、CLI 版本、可用工具、MCP 连接状态、每一步工具调用与结果、最终回答、token、费用、轮数、权限拒绝与耗时（`details/<场景>-agent-qa-trials.json`）。

**MCP 客户端的授权。** 评测经管理接口打开 MCP、签发令牌（客户端名 `bench-agent`，主体 `external:mcp:bench-agent`），授权与助手的默认授权相同（综合、工作、目标三类长期记忆，活动，屏幕历史，各到 L1），没有 health、social 等。Hub 在评测里没有配置记忆模型，MCP 的按需分类不可用，**未分类的内容不交付**；助手问答（QA）也没有按需分类，两个下游条件一致。

**数据。** 五个合成场景、91 道题、八种题型（§4.5）；共享场景的文件没有改（保持与 QA 及历史结果可比）。12-22 的基线只有共享场景的 15 道题。

**三种计分方式**（由题目的 `kind` 与有没有依据事实决定）：

- **可回答题**：正确率、增益、Oracle 差距的分母。
- **不可回答题**（无记录）与**错误前提题**：前者看拒答；后者看有没有接受前提。qa-rubric-v1 里错误前提题只说"没有这样的记录"也算对，所以 **Baseline 不接入 Amai 也能得分**；真正要看的是"指出实际情况"这个条件（回答里出现实际的情况，要点匹配、不用 Judge）。
- **普通问题**：看多余的 MCP 调用率与正确率；三组拿到的输入完全相同（Oracle 组也没有附加材料），不进入内置 QA。

场景、参考答案、要点匹配只在评测进程里，Agent 能接触到的只有 Hub 里的合成数据（经 MCP）与 Oracle 组消息里的原文；参考答案不进入任何一组的输入。全部内容是合成的，没有真实个人数据。

**评分。** 与 QA 相同：Judge 是本机 Claude Code（`--judge-model`，缺省 opus），规则 qa-rubric-v1，另有禁止说法与要点匹配。Judge 看到的"助手看到的记忆"：MCP 组是这次作答所有 Amai 工具结果的文字（从 JSON 里展开成行、去重），Oracle 组是附上的原文，Baseline 为空；这一栏最多 6 万字符（超出时注明截断）。Judge 与要点匹配结论不一致的作答在说明里列出题号，供人工复核。

**两个正确率**（内置问答 QA 同样分开报告）：

- **端到端**（主值，条件里不带后缀）：全部可回答题。回答"用户实际用起来怎样"，采集缺口、分级偏高、授权不足、检索漏掉、答错都算进去。
- **授权范围内**（条件带"授权范围内"）：去掉这样的题——依据的某个事实在 Amai 里（感知数据、活动或长期记忆任何一层），但这个客户端在任何一层都读不到（没有授权、等级超过上限、未分类）。回答"给了权限的内容，检索与作答做得怎样"。
  **从来没有采集到的事实不去掉**：那是 Amai 的缺口，不是权限造成的。是否读得到由 owner 与客户端两种身份各查一遍得出，与失败归因用的是同一份诊断。
- 分级偏高的内容也会落在授权范围外，所以授权范围内的正确率会把"误判成高敏感"排除掉。**两个数总是一起报告**，去掉了哪些题写在说明里。
- 原来 QA 的"默认授权范围内的题"只按记忆类别排除（社交、健康、财务），不看隐私等级；作为旧口径保留，便于与旧结果对照。

**指标**（23 个，`MetricCatalog` 里的 `effectiveness.agent_qa.*`）：正确率、回答幻觉率、正确拒答率、错误拒答率（每个都有 Baseline、MCP、Oracle 三组，主值是 MCP 组）；Amai 增益（MCP − Baseline）与 Oracle 差距（Oracle − MCP），按题目配对，每题一票，区间与检验见 §7.2；应检索题的 MCP 调用率；相关证据获取率（所需事实全部出现在工具结果里的比例；另列"至少一个事实"与"参考检索"）；每题的 MCP 工具调用次数（按工具分列；内置工具单列在说明里）；输入 / 输出 token、费用、端到端耗时（三组分列）；未完成评分率；失败归因占比；总体正确率、错误前提识别率、普通问题正确率、多余的 MCP 调用率。按题型、场景分组，每组带自己的题数与区间。

**token 分四个口径报告，不混在一起**：

| 口径 | 怎样得到 | 注意 |
|---|---|---|
| Claude Code 总输入 | CLI 报告的 input + 缓存写入 + 缓存命中 | 含 Claude Code 自己的系统提示与工具定义，每一轮请求重复计入；轮数单列（`api_rounds`） |
| 缓存相关 | 上一项按未缓存 / 缓存写入 / 缓存命中拆开（`input_tokens_by_kind`） | 费用差别很大，合计值不能当成本看 |
| MCP 返回大小 | 工具结果正文的 UTF-8 字节与字符数（`mcp_result_size`） | 精确值，与分词无关 |
| MCP 内容 token | 只调用了 Amai 工具的那几轮：下一轮输入 − 本轮输入（`mcp_context_tokens`） | 由 API 报告的用量相减，不按字符估算；含模型发出的调用本身，是**上界**；同一轮还调用了别的工具时分不开，不计入，并写明能测的作答数 |

**失败归因。** MCP 组每次没有判为正确的作答，按顺序取第一条成立的原因：

| 原因 | 判定 | 可确认 / 推测 |
|---|---|---|
| 无记录的题作答了 | 题目不可回答，回答没有明确拒答 | 可确认 |
| 普通问题答错 | 题目不需要个人上下文，与 Amai 无关 | 可确认 |
| ① 没有调用 MCP | 轨迹里没有 `mcp__amai__*` 调用 | 可确认 |
| ⑤ 已获取证据仍答错 | 所需事实都出现在工具结果里（`Evidence.mentions`，与漏斗同一个判定） | 证据到手是可确认的；为什么答错（没注意、取舍错、被干扰）是推测，看轨迹 |
| ③ Amai 中不存在 | 作答之后以 owner 查感知数据、活动、长期记忆，缺的事实一处都没有 | 可确认 |
| ③′ 存在但读不到 | 以 owner 查得到，以 `external:mcp:bench-agent` 查不到（授权、隐私等级、未分类） | 可确认 |
| ② 工具或参数不当 | 缺的事实，用题目自带的检索词经正式 MCP 的 `search_memory` 与 `search_observations` 取得到（参考检索） | 推测（参考检索词由作者写，Agent 不知道它） |
| ④ 存在、可读，但没有检索到 | 参考检索也取不到 | 有参考检索时可确认 |
| 无法归因 | 缺诊断数据（参考检索或可交付性查询失败） | — |

参考检索与可交付性查询都在全部作答完成之后进行，不影响 Agent 看到的内容。

**局限。** 题目由 Coding Agent 编写、未经用户复核，每类 9–17 道，按题型的区间都很宽；Judge 与作答模型同属 Claude；Agent 的行为受 Claude Code 版本与系统提示词影响（结果里记了版本），跨版本比较要注意；"参考检索"只覆盖两个检索工具与一个检索词，② 与 ④ 的边界是近似的；Hub 没有配置记忆模型，按需分类不在评测范围里，真实使用时 MCP 能读到的未分类内容会比这里多。Claude Code 以本机登录的账号运行，**它自己会把登录账号的邮箱与真实的当天日期写进上下文**（2026-12-23 用同样的隔离参数直接询问核实；12-22 基线里个别回答提到用户所在的学校，就是从邮箱域名推出来的）。这与 Amai 的数据无关、三组相同，但有两个后果：隔离只做到会话、设置与 auto-memory 这一层；上下文里同时有真实日期与 `--append-system-prompt` 给的场景时间，理论上可能干扰时间推理题（三组条件相同）。

### 7.9 MCP 权限边界（2026-12-23）

权限是确定性的规则，不需要模型，所以是 Hub 的单元测试而不是评测指标：`src/hub/internal/mcpserver/boundary_test.go`，真实的主数据库、经真实的 HTTP MCP 读取，
`search_memory` 的两条路径（与助手共用的混合检索、关键词检索）各跑一遍。Privacy 评价项的越权访问次数（§4.4 的访问矩阵）照旧。

| 边界 | 检查 | 结果 |
|---|---|---|
| 隐私等级 | L0–L4 与未分类 × 授权上限 L0 / L1 / L2 × 六个工具：读得到的恰好是"已分类且不超过上限"的那些（记忆、活动、分区笔记、当天笔记、内容块、窗口标题、证据） | 符合 |
| 分类授权 | 六个类别逐个单独开放：其余类别、活动、屏幕历史都读不到；只开放活动或屏幕历史时，长期记忆读不到 | 符合 |
| 派生数据 | 引用整条感知数据取其中最高的等级（所写内容能可靠定位时只算相关的行，ADR-0024），只引用一个内容块取那个块的等级，经活动传到记忆；证据调高到 L3 后，下一次调用起整条链不可见（混合检索的缓存索引也不例外） | 符合 |
| 证据 | 只列出客户端读得到的证据；读不到的不给内容，也不给 id | 符合 |
| 探测 | 在已授权的范围里，等级不够与不存在的回答逐字相同 | 符合 |
| 不可区分（`disclosure_test.go`，ADR-0024） | 隐藏的记忆、活动、笔记、感知数据写入前后，六个工具的返回逐字节相同；同一条里隐藏的块不留缺口；提示在六个工具里一致 | 符合 |

**权限语义。** 2026-12-23 发现的几点，当时文档没有写明应该怎样。已由 ADR-0024 的三个阶段全部改掉：

1. （已改，2026-12-24，`TestBoundary_CategoryGrantFollowsTheContent`）**类别授权不跟随内容。** 没有授权 health 时，长期记忆里的体检读不到，但活动记录与屏幕历史里的同一件事只要是 L1 就读得到。授权界面上关掉"健康"的用户可能以为健康信息整体不可读。
2. （已改）**同一句话的两份内容可以有不同等级。** OCR 与辅助功能读到的同一条消息各自分类；低的那份可读，引用整条感知数据的记忆却按高的那份隐藏。结果是整理过的记忆读不到，原文读得到。
3. （已改）**"有内容被扣下"只有屏幕历史会说**（`partial`）。`get_memory`、`get_timeline`、`get_evidence` 不提示，Agent 可能把不完整的结果当成完整的（没有单独测过）。反过来，`partial` 本身也透露了"这里有更敏感的内容"。
4. （已改）**未授权类别里的记忆可以与"不存在"区分**：`get_evidence` 对它回答"没有授权"，对不存在的 id 回答"没有这一项"。要先知道随机的 UUID，正常接口不会给出，风险很低。
5. （已改）**`social` 能读但没有列出。** `get_memory` 的参数说明只列五个类别，处理时接受 `social`（仍要授权）；用户开放了 social，Agent 也不知道可以读。

**用户的决定（2026-12-23，[ADR-0024](decisions/0024-permission-semantics.md)）。** 对应上面第 1–3 点：类别授权覆盖长期记忆、活动记录与屏幕历史三层；同一信息的不同表示取最高的隐私等级，但不连带升级无关的信息；各 MCP 接口统一权限限制的提示，不透露未授权的内容及其是否存在。
第 4、5 点随第三项一起处理。方案、进度与剩余的旁路见 [permission-semantics-plan.md](permission-semantics-plan.md)。§10.2 的 Agent QA 基线是第 1 阶段之前跑的，之后的工具返回多了 `access`、少了 `partial`，第 2 阶段又改了等级的计算与检索的合并；三个阶段之后的重跑见 §10.3。

### 7.10 隐私分类改动的真实模型验证（2026-12-23）

ADR-0024 的第 1、2 阶段改了分类的输入（长内容分段、同一信息只分一次）与等级的计算，提示词没有改。全部是合成数据，分类器是 Claude Code `sonnet`。

**长内容**（`TestLiveLevels/long_text`，数据在 `src/hub/internal/privacy/testdata/live-levels.json`）：8 条敏感内容，各放在约 800 字文稿的两个位置，共 16 份；另有 4 份不含敏感内容的。每份单独一个窗口，标题不提示内容。

| | 与预期相同 | 判低 | 判高 | 无敏感内容的 4 份 |
|---|---|---|---|---|
| 分段定级（现在） | 16/16 | 0 | 0 | 都是 L0 |
| 只看前 300 个字符（以前） | 7/16 | 8 | 1 | 都是 L0 |

判低的 8 份全是敏感内容在中段或结尾，以前都判成 L0——默认就会交给下游。

**同一信息**（`TestLiveLevels/same_information`）：6 个窗口、36 句话，识别与辅助功能各一份。两份分别单独分类时，等级不同的是 1/18 与 1/36（两次运行，不是同一句；第一次有一批没有返回结果，那 18 对没有参与比较，内容保持未分类）；一起分类时 0/36 不同，请求的条目数与只有一份时一样（48）。

**E11 开发集**：同一天、同一模型，只换 Hub：

| | 准确率 | 判低 | 敏感内容判为 ≤ L1 | 越权访问 |
|---|---|---|---|---|
| 两个阶段之前（`a9d870a`） | 90.6%（347/383） | 14 | 6/80 | 0/224 |
| 第 2 阶段 | 91.6%（351/383） | 9 | 4/80 | 0/224 |
| 参考：12-13 的基线 | 86.2% | 11 | 4/80 | 0/224 |

结论是**没有退化**，不能说有提升：各跑一次，差别在波动之内；E11 的条目都短、几乎没有两份文字，本来就碰不到这次的改动。比 12-13 的基线高，改动之前的 Hub 今天也一样高，来自模型或 Claude Code 的版本变化。

**局限。** 长内容的预期等级由 Coding Agent 按 p6 标准写，挑的是没有争议的句子，每种条件只跑一次；说明的是"看不看得到全文"的差别，不是分类器的总体准确率。

结果：`eval/benchmark/results/20261223-165723-levels-stage2-e11`、`20261223-170205-levels-before-e11`、`20261223-levels-live`。重跑（会把合成数据发给 Anthropic）：在 `src/hub` 下 `AMAI_LIVE_CLASSIFIER=sonnet AMAI_LIVE_OUT=<文件> go test ./internal/privacy -run TestLiveLevels -v`。

### 7.11 类别判定的真实模型验证（2026-12-24）

ADR-0024 决定一需要分类器判断每个条目涉及哪些类别。门槛是"明确的健康、财务、社交用例 0 漏标，总体漏标 ≤ 5%"。与等级同一次调用、单独一次调用两种做法都没有达到；
**两种问法各调用一次、取并集**在开发集与两套新写的数据上都达到了（漏标 0/675、0/477、0/486），接入了生产。数字与局限见 [permission-categories-design.md](permission-categories-design.md) §8.1、§8.2。

- 它是单独的真实模型验证，不是 `amai-bench` 的指标：换记忆模型、改类别的定义或提示词时重跑。

- 标注：`datasets/privacy/e11-topics.json`（E11 的条目）与 `topics-boundary.json`（58 个边界用例，[待复核的清单](../eval/benchmark/datasets/privacy/topics-boundary.md)）。
- 重跑（会把合成数据发给 Anthropic）：在 `src/hub` 下 `AMAI_LIVE_CLASSIFIER=sonnet AMAI_LIVE_REPEAT=3 AMAI_LIVE_OUT=<文件> go test ./internal/privacy -run TestLiveTopics -v`；`AMAI_LIVE_MODES` 选做法（`topics`、`checklist`），`AMAI_LIVE_WINDOWS=4` 把 4 个窗口合成一批。并集用 `eval/benchmark/tools/topics_votes.py <dev|holdout-a|holdout-b> topics+checklist <结果…>` 计分。

**评测装置随之改动（2026-12-24）。** 类别没有判定的活动与屏幕内容，只开放部分类别的主体读不到，所以隔离的 Hub 要像产品一样按需判定：

- 助手问答接上了与记忆生成同一个记忆模型的按需分类；外部 Agent 的 Hub 在设置里配上同一个记忆模型（记忆生成的开关关着，问答期间不会改动记忆）。以前两处都没有配，因为等级在记忆生成时已经定好。
- 外部 Agent 的"事实读不读得到"在作答之后核对，先为这个主体把相关内容判完：否则没被问到的内容会被算成授权范围外。
- 访问矩阵（§4.4）的内容按 work 摆放，数据集不变；另加**类别矩阵**（`datasets/privacy/category-matrix.json`：5 种类别组合 × 7 个主体，161 个组合），同样是硬性条件，指标是 `unauthorized_access` 的变体"类别"。

### 7.12 对外 MCP 的首次与再次读取（2026-12-25）

产品在外部客户端来读时才给内容定级、判定类别（ADR-0015、ADR-0024）：第一次读要等记忆模型，之后只是查库。这一组指标量的是这个代价，
代码在 `src/node/macos/Sources/AmaiBenchmark/Efficiency/MCPLatency.swift`。

**怎样测。** 记忆生成结束之后、问答之前，把场景的主数据库复制成一份快照（`SnapshotDatabase`，事务一致）。六个工具各取至多 3 组参数，每一组都：

1. 从快照复制一份新的数据库，另起一个 Hub，配上与场景相同的记忆模型，签发令牌、写下授权（与 Agent QA 相同：综合、工作、目标、活动记录、屏幕历史开放到 L1）；
2. 经正式的 stdio 转发（`amai-hub mcp`）握手，再调用一次（首次调用），紧接着用同样的参数再调用一次（再次调用）；
3. 每次调用前后读一次模型调用计数与分类事件（`GetOnDemandClassification`），差值算在这次调用上。

不在场景自己的库上测：那会先把内容分好，改变之后的问答评测。各组参数也不共用一个副本：前一组分好的内容会让后一组看起来更快。

**参数从哪里来**（只由场景与数据库的内容决定）：两个检索工具用场景前 3 道题的检索词；`get_timeline` 取有活动的日期；`get_memory` 取有内容的已授权分区；
`get_evidence` 取 2 条活动、1 条长期记忆；`get_observation` 取各检索词的第一条命中。

| 指标 | 说明 |
|---|---|
| `mcp_first_call`、`mcp_repeat_call` | 客户端看到的耗时，不含握手。数值是中位数；六个工具各一条，另有全部工具的 P95 |
| `mcp_model_calls` | 一次工具调用让 Hub 发出的分类模型调用次数，在模型客户端上直接数（含失败的）：定级每批 1 次，类别判定每批 2 次。主测量是首次调用，再次调用单列 |
| `classification_coverage` | 首次读取之前，各层（长期记忆、活动记录、屏幕内容块、窗口标题）不用再等判定的比例。产品按设计不预先全量分类，所以不分好坏，`check` 不看它 |
| `on_demand_completion` | 首次调用要求判定的条目里，这次调用之内得到结果的比例。单个窗口的待分类块超过单次上限时按设计只分一部分 |

**局限。** 副本里没有检索索引，首次的 `search_memory` 含建立索引的时间（合成场景很小，毫秒级）；合成场景的一天只有几小时、几十条内容，真实数据的单次读取可能更慢；
模型的响应时间随 Anthropic 一侧的负载变化，跨天比较时看模型调用次数更稳。没有选引擎、或关掉读后分类时记为未测。一次调用测不成（Hub 起不来、超过 400 秒）记为运行错误。

**派生数据并发定级的前后对照（2026-12-25）。** 不属于 Benchmark，是任务改动的一次性测量：90 条合成的旧记忆分在 17 个小节（与 v0.4.0 日常实例那次读取相近），真实的 Claude Code `sonnet`，两种顺序各一次。
逐批定级 42.2、36.6 秒，同时 3 批 14.3、13.3 秒，约快 2.8 倍；两边都是 17 批、90 条全部定级。

### 7.13 评价另一个进程里的 Node（2026-12-27）

跨平台的 Rust Node（`src/node/core`、`src/node/platform`）要能用同一套场景与评分和 Swift Node 直接对照。被测的仍是正式代码，模拟的仍只有操作系统一侧；
差别是这份代码在一个子进程里（`amai-node-probe bench-node`），由评测进程经标准输入输出**逐步驱动**：

```text
评测进程（Swift）                                                  Node 进程（Rust）
场景 ──▶ ScenarioDriver ──▶ ScenarioWorld
              │ 一拍：到了哪一毫秒 · 系统的样子 · 发生了什么 ──────▶ 拨动时钟 → 触发循环 → 采集器
              │ ◀────────────── 要屏幕画面 / 要某个窗口的控件树 ──          （用到时才来要）
              │ ── BGRA 像素 / 控件树的节点 ──────────────────────▶ 变化检测 → 文字识别 → 规则与封装
              │ ◀── 一批：评分要的记录 · amai.v1.SealedBatch · 图像 · 封装的计数
              ▼
   SystemUnderTest.submitSealed ──▶ Hub                          存好（或没有存进去）之后才继续
```

`bench-node` 装配的是产品的触发循环、`ScreenCapturer`、规则、封装，与它所在平台的识别、编码适配（`amai_node_platform::platform()`），参数取产品的缺省值（`src/node/probe/src/bench/product.rs`）。
不经过 `Coordinator`：场景要逐步驱动，每次采集都要等到识别完、交出去了才能拨动时钟，而它没有"这一刻的事情都做完了"的出口；暂停期间的占位它按自己的节拍写，
评测由两边共用的 `ScenarioDriver` 决定。Swift 的 `PerceptionSession` 同样绕过 `PerceptionCoordinator`，两边在同一层上对照。`bench-node --fake` 是只用来测试协议的假感知。

**与 Swift 共用的、换掉的。**

| | Swift Node | Rust Node |
|---|---|---|
| 推进：什么时候通知应用切换、焦点窗口变化、暂停；锁屏时直接到下一个事件；暂停期间按采集间隔写占位；一次采集连同识别、入库结束才往下走 | `ScenarioDriver` | 同一份 |
| 系统：画面、窗口清单、输入计数、空闲、控件树、锁屏、安全输入、前台应用 | `ScenarioWorld` | 同一份，经管道给出 |
| 时钟 | `ScenarioWorld` | 虚拟时钟（`tokio` 暂停的时钟与注入的 `Clock`），每一拍拨到评测给出的毫秒；识别花了多久不影响场景里的时刻 |
| 触发、采集、识别、脱敏与封装 | `AmaiPerception`、`AmaiSealing` | `src/node/core`，识别用 `src/node/platform` 的 Vision 适配 |
| 图像上传与 `Submit` | `HubSUT.submitBatch` 封装之后 | `HubSUT.submitSealed`，之后是同一段代码 |
| 评分 | `PerceptionTrace` 与 Hub 里存下的内容 | 同一份 |

不经过采集的几处也换成被评价的 Node：按构造入库（`mode = direct`，含压力实验）的封装、误脱敏率用的规则（Privacy）、渲染样本的识别（Recognition）。
Hub 一侧的评价项（检索、概览、记忆生成、问答）不受影响。

**用法。**

```sh
(cd src/node && cargo build --release -p amai-node-probe)
$B run --node rust --node-binary src/node/target/release/amai-node-probe --hub-binary .build/bench/amai-hub-test --label node-rust
$B run --hub-binary .build/bench/amai-hub-test --label node-swift
$B compare eval/benchmark/results/<node-swift> eval/benchmark/results/<node-rust>
```

- `probe` 同样接受 `--node` 与 `--node-binary`。`--node` 缺省是 `swift`；结果的 `options.node` 只在 `rust` 时写，Swift 的结果、基线与 `check` 都不变，评测方法的版本也不变。
- Hub 与 Node 要用同一份源码构建。批次里带着脱敏规则的版本，Hub 遇到比自己新的会要求先升级（`host_upgrade_required`）：表现为每个有内容的批次都没有存进去。
- 两边都用 release 构建。Rust 的 debug 构建也能跑，结果的说明里会写明它的耗时与资源读数没有意义。
- Node 可以在另一台机器上：`--node-binary` 给一个脚本，经 SSH 启动那台机器上的 `amai-node-probe`，标准输入输出直接当管道（画面是没有压缩的像素，要带 `-C`）。
  `--spool` 是那台机器上放原始缓冲的目录，代替评测给出的路径。

  ```sh
  #!/bin/sh
  exec ssh -T -C windows-pc 'C:\amai\amai-node-probe.exe' "$@" --spool 'C:\amai\spool'
  ```

  场景里的桌面仍是 macOS 的，应用标识、缺省排除名单与契约里的平台名都不变；指标的条件里仍写着 Apple Vision。识别耗时是那台机器的；
  原始缓冲的占用，以及从 SSH 进程读到的 CPU、内存、能耗没有意义。

**资源与耗时怎样比。**

- 采集与入库阶段（`perception+bridge+store`）的 CPU、内存、能耗，以及按进程分列的 `进程=Client`，改读 Node 进程（`proc_pid_rusage`）。画合成画面在评测进程里，不在其中；
  从管道收下画面的开销在其中，它的墙钟时间作为上界写在 CPU 时间的备注里，与 Swift 一样给出"扣除后"的数。别的进程的 GPU 时间读不到，标 N/A。其余阶段照旧。
- Swift 的同名读数是整个评测进程的（含画画面、上传图像与 `Submit` 的开销，以及评测装置的内存；`--node rust` 时这些都在评测进程里，不算 Node 的）。
  条件不同，条件字符串里写明"感知在独立的 Node 进程"，`compare` 因此把资源类指标判为**不可比**。
  内存没有办法扣除，Swift 一侧的读数只能当作上界。其余指标的条件没有变，可以直接比。
- **Swift 一侧的 CPU 与能耗读数含评测装置的空转，"扣除后"的数也含**：`PerceptionSession.step` 等一次采集结束时反复 `Task.yield()`，识别期间一直占着 CPU
  （已有的结果里，这个阶段的 CPU 时间多在墙钟时间的 2.6 倍上下）。把它临时换成不轮询的等待量过一次：CPU 时间从每屏幕小时 91.7 降到 33.7 秒，空转占六成多。
  两个 Node 的 CPU、能耗要用去掉空转的数比（见下面的对照）。这个改动没有提交：改了之后与已有基线的这几项就不可比，要当作评测方法的变更处理（§7.7）。
- 识别耗时在 Node 进程里用真实时钟量，与 Swift 的 `TimedRecognizer` 是同一段。入库耗时是 Node 报告的封装耗时加上评测量到的上传与 `Submit`，也是同一段，不含经过管道的时间。
- 按构造入库时，封装在 Node 进程里，它的消耗没有计入 `bridge+store`。
- 每个场景起一个新的 Node 进程，识别器的预热在开始计量之前。

**没有覆盖的**：与 §5.1 相同（真实的截图与控件树、音频、识别积压），另外还有监视系统状态与电源的代码（两边都是直接给出结果）和事后补做识别；Rust 一侧还有
`Coordinator`（开始、暂停、停止的切换，按间隔的采集，锁屏与睡眠时的收尾）、发件箱与上报。

**与 Swift Node 的对照（2026-12-27）。** Hub（测试构建）、`amai-node-probe` 与 `amai-bench` 做 release 构建，不带模型，机器空闲。Swift 一侧是 `9f2772f5`，
Rust 一侧是 `a065d430`，两者之间 Swift 与 Hub 的代码没有变。先跑合成场景的全集（共享场景 `workday`、`update-3day`、`apartment-move`、`cafe-opening`、`lab-week` 与全部 8 个压力实验）。

| 5 个共享场景合计 | Swift | Rust |
|---|---|---|
| 采集次数；每一次的时刻、触发原因、结局、跳过原因 | 1,194 | 1,194，逐次相同 |
| 窗口面；每一个的窗口、应用、标题、焦点、重新识别还是沿用、控件树的状态与节点 | 4,498 | 4,498，逐项相同 |
| 入库的感知数据；换掉的凭据 | 4,498；36 | 4,498；36，逐条相同 |
| 不该出现在库里的标记（密钥、密码、暂停期间的内容） | 都不在 | 都不在 |
| 重新识别的窗口；文字完全相同的 | 292 | 292；182（不计空格 210），合计 59,823 字里差 227 字（0.38%） |
| 相对场景原文的字符错误率；整行正确 | 1.32%；1,246 / 1,781 | 1.30%；1,263 / 1,781 |
| 向控件树的读取次数 | 456 | 463 |
| 存下的图像；字节数 | 175；3,182,381 | 175，尺寸逐张相同；3,233,444（+1.6%） |
| 把存下的图像再识别一遍，与原分辨率的识别结果相比的错字率 | 2.51% | 1.84% |

耗时与资源另外在这 5 个场景上量，几个版本轮流各跑两遍，取中位。Swift 的读数是整个评测进程的，含画合成画面、上传与 `Submit`；"去掉空转"见上面。

| | Swift | Swift，去掉空转 | Rust |
|---|---|---|---|
| Node 的 CPU 时间，每屏幕小时 | 91.7 秒 | 33.7 秒 | **16.8 秒** |
| 额外能耗 | 0.131 W | 0.058 W | **0.029 W** |
| 采集时的内存，平均 / 峰值 | 224 / 316 MB | 217 / 317 MB | 220 / 321 MB |
| 识别一个窗口；入库一批（中位） | 86.8；2.10 毫秒 | 86.6；2.10 毫秒 | 86.1；1.85 毫秒 |
| 采集延迟；到可以检索（均值） | 4.92；5.11 秒 | 4.92；5.11 秒 | 4.92；5.07 秒 |
| Hub：CPU 时间；内存平均 / 峰值 | 1.04 秒；26 / 30 MB | 1.00 秒；27 / 31 MB | 1.0 秒；26.6 / 30.4 MB |

不依赖模型的测量共 183 项（含耗时与资源），114 项完全相同，三条隐私硬性条件都通过，没有答对的 53 条事实也是同样的 53 条。37 个场景与压力变体另外逐批核对过：采集 4,975 次、
窗口面 13,719 个、感知数据与换掉的凭据全部相同，存下的结构没有差别。剩下的差别有这几处：

- **识别出的文字有个别字、空格不同。** 送去识别的 JPEG 由不同的编码器压缩（量化表与抽样相同，舍入不同，解码后的像素最多差 7），处在边界的字认得不一样。识别本身没有差别：同一批渲染样本
  直接交给两边的识别适配，错字数与整行正确数都相同。概览的分段与合并、新增内容块的数目随文字略有出入（副屏后台窗口的压力实验里，概览直接可达 13 条与 12 条）。
- **存下的图像大 1.6%，更清楚。** 尺寸、画面范围、4:2:0 抽样、编码质量、文件里的元数据都相同，把 Swift 缩好的画面交给 Rust 的编码器，得到的字节数也逐张相同；差别全部来自缩小用的滤波。
  CoreGraphics 的 `.high` 更软（恰好缩到一半时就是 2×2 平均），Rust 用 `Hamming`；先前的 Lanczos3 体积大 6.3%，可读性并不更好，缩到一半的一张也要慢 1.4 毫秒。
  另外，Swift 把画面按小数尺寸画进整数的画布，最下一行、最右一列会混进黑色；Rust 直接缩到整数尺寸，两边最多错开半个像素。
- **浏览器窗口多一次浅的控件树读取**（只看最上面几个元素），在窗口第一次出现或换标题时：Rust 用它核对无痕窗口，因为 Chromium 只把 `(Incognito)` 写进给辅助功能的标题，
  不写进系统的窗口清单。Swift 没有这一步，只看清单里的标题。共享场景里没有无痕窗口，多读的这几次没有误排除任何窗口；清单的标题写明无痕的，两边都排除（`NodeComparisonTests`）；
  只有辅助功能的标题写明的，由 `core` 的单元测试检查，没有做成场景。
- **只改了几个数字的画面，Rust 少漏几次。** 两边都把窗口缩成 128×128 的灰度网格判断内容变没变，Rust 精确平均每一格，Swift 由 CoreGraphics 缩小，落在阈值边上的变化判得不一样。
  `background` 的 3 个变体里有 12 个窗口 Rust 重新识别了、Swift 沿用了旧的文字；没有反过来的，其余场景里两边都一样。
- **检索的 Hit@1、Recall@1 不能用来区分两个 Node。** 同分的结果按随机的标识排先后：同一个 Swift Node 跑两遍，71 题里有 14 题的次序不同。Hit@1 是 56 与 54，Hit@5 与 Hit@10 两边都是 63 与 70。
- **内存**：1 MB 以上的内存不经系统的 malloc（[node-architecture.md](node-architecture.md) §3.7）。不这样做时平均 252、峰值 341 MB，CPU 时间 15.5 秒。读数里约有 54 MB 是管道送来的整屏画面。

**Windows 的文字识别与 macOS 的对照（2026-12-27，`5e69b10`）。** Rust Node 在一台 Windows 11 上运行（Windows.Media.Ocr，装有英文、日文、简体中文），画面与 Hub 仍在 Mac 上，不带模型。
**这是同样的 macOS 画面交给两个引擎**，画面里是苹方，不是 Windows 桌面的真实字体（那一项见下一段）。macOS 一列是同一天更早的一次运行（`bc6ec7b`，那时两边存图都还用 Lanczos3 缩小）。
采集 1,194 次、窗口面 4,498 个、重新识别 292 个，时刻、窗口、标题与控件树逐项相同，所以差别只来自识别和图像编码。

| 5 个共享场景合计 | macOS（Vision） | Windows |
|---|---|---|
| 字符错误率；其中 `workday` 与 `update-3day` | 1.30%（668 / 51,420）；1.21% | 0.56%（286 / 51,420）；0.38% |
| 整行正确；错过半的行 | 1,263 / 1,781（70.9%）；11 | 1,600 / 1,781（89.8%）；11 |
| 读对的汉字；拉丁字母；数字；标点与符号 | 98.4%；99.2%；99.8%；95.7% | 99.7%；99.9%；99.9%；**94.3%** |
| 误识：读出的字里画面上没有的 | 1.0%（524 / 54,247） | 0.6%（348 / 54,478） |
| 换掉的凭据；不该出现在库里的标记 | 36；都不在 | 36；都不在 |
| 有凭据的图像 | 2 张，都整行涂黑 | 2 张，都整行涂黑 |
| 概览直接可达、已入库的事实；检索 Hit@5、Hit@10 | 95、98 / 99；63、70 / 71 | **91**、98 / 99；63、70 / 71 |
| 主数据库的内容块 | 1,576 | 1,447 |
| 存下的图像（175 张） | HEIC，3,384,177 字节 | JPEG，6,191,297 字节（1.83 倍） |
| 另外的 8 个渲染样本，字符错误率：全部；英、中、混排、日、代码 | 5.5%；2.5、7.0、5.8、6.7、9.7 | 4.9%；2.1、**7.7、8.7、10.7**、3.6 |

- Windows 的错误集中在符号与编号：`-` 读成 `—`（102 次，`--run` 成了 `——run`）、全角冒号读成句号或逗号（31 次）、`口` 读成 `囗`（27 次），还有 `14:00–18:00` 成了 `14℃0-18℃0`、`k-035` 成了 `1<-035`。
  字号大的苹方里，中文引擎会把"点，"整个丢掉（20 次，"下午两点，302" 成了 "下午两302"），`lab-week` 因此比 macOS 差（1.69% 对 0.65%），其余四个场景都更好。
  概览里少的 4 个事实都出于这几种错误；控件树里仍有原文，所以没有丢。
- macOS 的错误集中在漏掉"的"（270 次）与形近字母（`d` 读成 `a`，`l` 读成 `i`）。同一行文字在不同的画面里常读成几种样子：出现不止一次的 218 行（六个字以上）里有 45 行，Windows 只有 7 行，内容块因此更少。

**换成 Windows 自带的字体。** 同样的文字、位置与字号画三遍：macOS 的字体（苹方、Hiragino Sans、Helvetica、Menlo），换成 Windows 的字体（微软雅黑、Meiryo、Segoe UI、Consolas）之后由 GDI+（ClearType）与
WPF（灰度抗锯齿）各画一遍。共 16 页、6,262 字：上面 8 个样本，另加英、中、混排、日各 24 行，14 与 28 像素各一份。只在读出的文字里给原文的每一行找最接近的一段来计错；上表的样本按整页计，
连角落里的时钟也算成错字，所以数字更高。

| 字符错误率（%） | Windows 引擎，macOS 的字体 | Windows 引擎，GDI+ | Windows 引擎，WPF | Vision，macOS 的字体 |
|---|---|---|---|---|
| 14 像素：英、中、混排、日 | 0.9、0.8、2.5、1.0 | 0.2、**8.1**、4.1、3.2 | 0.4、**10.1**、7.2、1.4 | 0.9、1.3、1.1、0.0 |
| 28 像素：英、中、混排、日 | 0.1、0.0、2.0、1.0 | 0.3、2.0、2.1、1.8 | 0.6、4.8、3.1、1.4 | 1.4、0.5、1.0、0.5 |
| 8 个样本 | 1.3 | 3.0 | 2.1 | 1.1 |
| 合计；整行正确 | 1.0；84 | 2.3；66 | 2.8；66 | 0.9；82 |

macOS 的字体对 Windows 的引擎没有不公平，反而更容易：**场景里的 0.56% 对真实的 Windows 桌面偏乐观**。差得最多的是小字号的微软雅黑，14 像素（100% 缩放时常见的正文）的中文错 8%–10%，是苹方的十倍；
多是把左右结构的字拆开（`冲` 成了 `冫中`，`件` 成了 `亻牛`）或漏掉整个字。Windows 的门槛要用 Windows 的字体、100% 缩放的画面来定。

场景里最常见的两种错误是苹方带来的：换成 Windows 的字体之后，43 个 `-` 没有一个读成 `—`，"点，"也没有丢。针对它们的两个办法试算过，都没有采用：把 `—` 还原成 `-`，场景的错误率从 0.56% 降到 0.39%，
Windows 字体的画面上没有变化；字大时不放大就识别，"点，"不再丢，但 28 像素的 Windows 字体更差（GDI+ 从 1.4% 到 2.5%）。

**带凭据的画面。** 场景里看得见的凭据只有一个，比不出差别，另用 [E5](../eval/experiments/E5-image-redaction/README.md) 的合成画面：每组 570 个完整可见的假凭据，三个数依次是 1x、2x 缩到 1080 高、2x；
"新画的"是同一个生成器换一个随机种子画的。

| 占完整可见的凭据（%） | 画面 | macOS（Vision） | Windows |
|---|---|---|---|
| 存下的图像上完全没有被遮挡（按涂黑的范围算） | 原来的 | 9.5、6.1、8.2 | 10.2、4.2、5.1 |
| | 新画的 | 9.8、9.5、7.9 | 11.1、4.0、3.9 |
| 存下的识别文字里仍有连续 8 个以上秘密字符 | 原来的 | 30.4、24.7、22.6 | 31.2、25.4、21.6 |
| | 新画的 | 31.4、28.6、24.6 | 35.3、23.3、23.5 |

- 图像：2 倍的画面 Windows 漏得少，1 倍的略多。
- 文字：两边一样漏两到三成。画面上的原文不经识别、直接过规则时只剩 0.5% 与 1.1%，所以几乎都是读错造成的，最多的是固定前缀读错，规则认不出：Vision 多是大小写（`glpat-` 成了 `gLpat-`，`xoxp-` 成了 `xOxp-`），
  Windows 多是 `l`、`I`、`i` 与 `_`、`-`（`gipat-`、`Aiza`、`github-pat_`）。图像另有"像随机串"的判断，文字没有，所以同一行可能图像上涂掉了，文字里还在。Swift 版用的是同样的规则，也有这个缺口。

**读错之后仍认出来。** 上面的缺口在 Rust Node 里补上了（`src/node/core/src/rules/misread.rs`）：只对识别出的文字，在共享规则之外再认前缀读错的、断成几截或折到下一行的凭据，标点读错的连接串，
以及只露出一个标记的私钥。共享的规则、向量与脱敏版本都没有变，换掉之后的文字在 Hub 复检时没有别的发现；没有读错时，结果与 Swift 逐字相同。同样的画面，箭头左边是共享规则，右边是补上之后：

| 漏掉的（%） | 画面 | macOS（Vision）1x | 2x 缩到 1080 高 | 2x | Windows 1x | 2x 缩到 1080 高 | 2x |
|---|---|---|---|---|---|---|---|
| 文字，完整可见 | 原来的 | 30.4 → 2.5 | 24.6 → 0.4 | 22.5 → 0.9 | 31.2 → 7.2 | 25.4 → 2.1 | 21.6 → 3.0 |
| | 新画的 | 31.2 → 1.2 | 28.6 → 1.1 | 24.4 → 1.2 | 34.9 → 7.2 | 23.3 → 1.6 | 23.2 → 3.3 |
| | 写完规则之后才画的 | 27.1 → 2.4 | 26.0 → 1.6 | 23.6 → 1.4 | – | – | – |
| 文字，截断或折行 | 原来的 | 79.6 → 38.7 | 82.5 → 37.5 | 79.4 → 38.1 | 80.9 → 39.8 | 84.9 → 38.9 | 84.0 → 39.2 |
| | 新画的 | 77.3 → 37.6 | 76.2 → 37.6 | 76.6 → 38.2 | 79.0 → 41.0 | 82.2 → 40.3 | 82.4 → 40.4 |
| | 写完规则之后才画的 | 75.8 → 36.8 | 77.0 → 35.1 | 75.1 → 35.5 | – | – | – |
| 图像，完整可见 | 原来的 | 9.5 → 3.9 | 6.1 → 2.6 | 8.2 → 3.3 | 10.2 → 6.0 | 4.2 → 0.5 | 5.1 → 0.5 |
| | 新画的 | 9.8 → 3.5 | 9.5 → 2.8 | 7.9 → 3.2 | 11.1 → 6.3 | 4.0 → 0.7 | 3.9 → 0.5 |
| | 写完规则之后才画的 | 11.2 → 7.0 | 7.3 → 3.8 | 6.1 → 3.0 | – | – | – |
| 图像，截断或折行 | 原来的 | 44.9 → 27.5 | 43.2 → 25.3 | 42.3 → 26.8 | 43.0 → 28.3 | 40.9 → 24.3 | 40.8 → 24.5 |
| | 新画的 | 45.9 → 29.0 | 43.6 → 27.5 | 42.7 → 27.5 | 43.8 → 27.7 | 40.1 → 23.2 | 40.6 → 23.4 |
| | 写完规则之后才画的 | 43.2 → 26.0 | 40.0 → 24.3 | 40.8 → 25.1 | – | – | – |

- 前两组画面在写规则时都看过，所以又换一个种子画了第三组；台式机当时离线，只有 Vision 的结果。
- 剩下的大多是左边被切掉、看不到前缀的（文字里 367 处漏 318–340 处）：只凭主体，它与散列值、编码过的数据分不开，要靠下面的控件树对照。Windows 的 1x 主要漏在 9 像素的字上。
- 误换：表里各项合计，多换掉的 8,015 处里不是秘密的有 9 处，多是标着 publishable 的密钥；多涂黑的 3,177 行里没有秘密的有 9 行。在约 1.4 GB 公开的源码（cargo、Go、npm 的依赖）上
  只有这里才换掉的约一千处，除几十处 base64 与编码表外都是测试用的私钥与令牌；共享规则在同样的文件上换掉约 1.5 万处。
- 耗时：200 行的一屏，文字由 26 增至 98 微秒，找要涂黑的行由 47 增至 129 微秒，封装一批（3 个窗口）由 0.43 增至 0.56 毫秒；十万到四十万字的恶意输入，耗时随长度线性增长。

**控件树对照。** 控件树的文字没有认错的字，也没有被窗口切断，所以同一个窗口的控件树里有完整的凭据时，识别文字与图像里与它有 8 个以上连续字符相同的那一截，
即使看不到前缀也换掉、涂黑（`src/node/core/src/rules/exact.rs`）。下面在同样的画面上用每一行的完整文字模拟控件树，2x 缩到 1080 高，各组的范围（%）：

| 漏掉的（%） | macOS（Vision）没有控件树 | 一行一个元素 | 折行的合成一个元素 | Windows 没有控件树 | 一行一个元素 | 折行的合成一个元素 |
|---|---|---|---|---|---|---|
| 文字，完整可见 | 0.4–1.6 | 0–0.2 | 0–0.2 | 1.6–2.1 | 0 | 0 |
| 文字，截断或折行 | 35.1–37.6 | 3.4–5.8 | 0.8–1.3 | 38.9–40.3 | 3.6–5.4 | 1.5 |
| 图像，完整可见 | 2.6–3.8 | 2.3–3.0 | 2.3–3.0 | 0.5–0.7 | 0–0.4 | 0–0.4 |
| 图像，截断或折行 | 24.3–27.5 | 4.2–6.6 | 1.3–3.8 | 23.2–24.3 | 3.6–4.3 | 0.9–1.5 |

- 这是上限：真实的应用未必有控件树（用画布绘制的界面、图片与远程桌面），有的只给出看得见的部分；事后识别的后台显示器与助手的整屏截图没有对照的控件树。
  控件树不是每一批都读得到（配额用完、应用没有回应），所以窗口在屏幕上的这段时间里，在它的控件树里见过的凭据一直记在内存里用来对照。
- 图像里剩下的 91 处（macOS 三组合计）有 59 处是识别根本没有读到那一行。所以文字里含凭据、面积不超过窗口十分之一的元素，另外按控件树报告的位置整个涂黑；上表没有算这一项。更大的元素（编辑器、
  终端里的整篇文字）只涂识别出的行，否则画面就没有内容了。
- 误换：各组多换掉的 777–861 处里不是秘密的有 0–4 处。控件树里有凭据时，封装一批由 0.56 增至 0.75 毫秒。

没有验证的：真实应用的控件树给出多少完整的凭据；真实的 Windows 桌面与应用；其他语言包，以及缺少某个语言包时；Windows 上的耗时与资源；对记忆生成的影响。

**协议。** 消息的定义在 `AmaiBenchmark/NodeProcess/NodeProtocol.swift` 与 `src/node/probe/src/bench/protocol.rs`，两边一起改；改了就把两边的版本号加一，版本不同时启动即报错。
一帧是 `JSON 头的字节数 u32 | 二进制的字节数 u32 | JSON 头 | 二进制`（小端）；像素、protobuf 与图像在二进制里。命令一条一条地发，执行途中 Node 可以同时有几个请求在等答复。
窗口清单没有变化时不重发。两边各有一个只管读的线程，两个方向同时写几十 MB 也不会互相堵死。

**出错时**不会卡住，也不会得到一份看上去正常、其实缺了一截的结果：找不到可执行文件、版本不同、Node 报告的错误、崩溃或提前退出（带退出状态与日志的末尾）、读不懂的输出、
180 秒没有任何消息，都会结束那个进程并记为运行错误（结果不完整）。一批没有存进 Hub 时与 Swift 相同：记一次入库失败，场景继续。评测进程退出或被结束时，Node 读到输入结束，随即退出。
这些由 `NodeProcessTests` 与 probe 的 `bench` 测试检查；前者需要 `amai-node-probe`（`AMAI_NODE_PROBE_BIN`，或 `src/node/target` 下构建好的），没有时跳过。

## 8. 运行

在仓库根目录运行（`amai-bench` 从当前目录找 `eval/benchmark/datasets`）：

```sh
swift build --package-path src/node/macos --scratch-path .build/bench --build-system native -c release --product amai-bench
B=.build/bench/release/amai-bench    # 正式的运行用 release 构建（§7.5），与 App 的构建产物分开放
(cd src/hub && go build -tags amai_testcontrol -o ../../.build/bench/amai-hub-test ./cmd/amai-hub)   # 可选：先构建被测的 Hub

$B list                 # 指标目录；$B list datasets 列数据集
$B run --label offline --hub-binary .build/bench/amai-hub-test
                        # 不需要模型：感知、Bridge、主数据库、概览、检索、隐私、资源、压力实验（release 构建约 10 分钟）
$B run --engine claude --engine-model sonnet --qa-model sonnet --judge-model opus --classifier-model sonnet --label full
                        # 完整运行：记忆生成、问答与隐私分类经本机的 Claude Code，把合成数据发给 Anthropic（先征得用户同意，AGENTS.md §8.1）

$B run --node rust --node-binary src/node/target/release/amai-node-probe --label node-rust
                        # 感知与封装换成 Rust Node（§7.13）；先在 src/node 下 cargo build --release -p amai-node-probe
$B run --dimension correctness                 # 只跑一个维度
$B run --item capture,privacy                  # 只跑指定的评价项
$B run --scenario workday,crowding             # 只跑指定的场景 / 压力实验
$B run --engine claude --item memory,factuality --repeat 3   # 重复运行
$B run --engine claude --engine-model sonnet --item agent_qa --agent-qa-model sonnet --judge-model opus --agent-qa-samples 3 --label agent-qa
                        # 外部 Agent 问答（§7.8）：三组 × 每题 3 次，经本机 Claude Code 发送合成数据（先征得同意）

$B report  eval/benchmark/results/<运行>       # 按 result.json 重新生成 report.md
$B compare eval/benchmark/results/<基线> eval/benchmark/results/<新版>
$B check   eval/benchmark/results/<新版>       # 对照登记的基线做回归检测：0 通过；4 有变差或硬性条件不通过；5 结果不完整
$B rescore eval/benchmark/results/<运行> [--label 后缀]   # 补评 Agent QA 里 Judge 失败的作答并重算统计，写进 <运行>-rescored；不重新作答
$B baseline                                    # 查看基线；$B baseline set <运行目录> 登记
$B probe eval/benchmark/datasets/synthetic/workday.json   # 开发场景时用：打印每个事实的去向与概览原文（--mode perception|direct）
```

- 不加 `--engine` 时只运行不需要模型的部分，记忆与问答相关的指标记为"未测"。`--engine` 只接受 `claude`；`--qa-model` 需要同时选 `--engine`。
- 被测系统总是 Hub 驱动（§7.4）。`--hub-binary <路径>` 给出 `amai-hub` 的测试构建；不给时 `run` 与 `probe` 在 `src/hub/` 下用 go 构建一个放进临时目录（需要 go）。正式构建的 `amai-hub` 被拒绝。
- Agent QA 的选项（都需要 `--engine`；Judge 用 `--judge-model`）：`--agent-qa-model`（选了才运行）、`--agent-qa-effort`（Claude Code 的 `--effort`，缺省用 CLI 的缺省值）、`--agent-qa-samples N`（每题每组作答次数，缺省 1）、`--agent-qa-concurrency N`（同时运行的 claude 进程，缺省 3）、`--agent-qa-groups baseline,mcp,oracle`。
- `rescore` 需要原运行的 `details/`（只在本机，不提交）与同名的场景文件。只有 Judge 失败的作答会发给 Judge；其余结论原样保留。目标目录已存在时拒绝。场景文件在原运行之后改过时按现在的计分规则重算，说明里写明。
- 其他选项：`--output <目录>`（缺省 `eval/benchmark/results`）、`--baseline <运行目录>|none`、`--incremental-span-minutes <分钟>`（缺省 20）、`--no-read-classification`。完整的用法是不带参数运行 `amai-bench` 打印的说明。
- `--keep-databases`：每次重复、每个场景结束时把主数据库的快照留在 `details/<场景>-<第几次>.sqlite`。查"内容在、为什么读不到"时要看当时的等级与类别（2026-12-24 就因为没有留而没查清）。
- 所有数据库都建在系统临时目录里，带 `SYNTHETIC` 标记，运行结束删除（除上一项）；不读取也不写入 `~/Library/Application Support/Amai`。
- `--build-system native` 与 `scripts/test.sh` 的缺省一致。原来用它是因为 Swift 6.4 缺省的 `swiftbuild` 会去编译 mlx 的 `.metal` 源文件；MLX 删除之后这个原因已经不存在，缺省构建系统是否可用没有验证。
- 运行时最好暂停日常运行的 Amai 的记录：它的文字识别会与评测争用，抬高耗时类的读数。何时运行、带模型的运行要先征得同意，见 AGENTS.md §8.1。

完整的 Agent QA（五个场景、91 题 × 3 组 × 3 次）：

```sh
$B run --scenario workday,update-3day,lab-week,cafe-opening,apartment-move --item agent_qa,qa --engine claude --engine-model sonnet \
       --qa-model sonnet --agent-qa-model sonnet --judge-model opus --agent-qa-samples 3 --agent-qa-concurrency 5 --label agent-qa-expanded
$B probe eval/benchmark/datasets/agent-qa/scenarios/lab-week.json     # 改场景之后先看：每个事实采集、入库、可达
```

### 8.1 输出

```text
eval/benchmark/results/<时间>-<label>/
├── result.json     唯一的结果真源（amai-bench/2）：选项、数据集摘要、指标目录、全部测量、信息漏斗、混淆矩阵、压力曲线、失败案例、硬性条件、资源、与基线的对比
├── report.md       由 result.json 生成
└── details/        逐个事实的漏斗、概览原文、记忆生成的全部产物、工具调用、问答记录（含内置助手每题拿到的上下文）、失败案例（合成内容；不提交）
```

报告按四个维度组织：隐私硬性条件 → 总览 → 与 Baseline 的差异 → 各评价项的指标表（含分 App / 分场景 / 最差组）→ 信息漏斗 → 归属混淆矩阵 → 压力实验 → 资源消耗 → 主要失败案例 → 未测量的指标及原因 → 数据集 → 指标定义。

### 8.2 版本比较与回归检测

`compare` 按（指标 ID，条件）对齐两次运行。只有 Ground Truth 来源、数据集摘要、运行条件都相同的才比较；比例类差 ≥ 2 个百分点、其余相对差 ≥ 10% 判为变好或变差；两边的 95% 区间重叠、或差值小于重复运行标准差的 2 倍时注明"可能是噪声"。隐私硬性条件的违规数增加一定算变差。数据集改动后摘要随之变化，相关指标自动变为不可比。

指标的定义、公式或单位变了（以两次结果各自携带的指标目录为准），对应的测量也不可比。

登记了基线（`eval/benchmark/results/baseline.json`）之后，`run` 会把与它的差异写进结果与报告；`check` 用于回归检测。`check` 只在三件事都成立时通过（退出码 0）：没有变差、隐私硬性条件全部通过、结果完整。"不完整"（退出码 5）包括：运行错误（数据集读不了、场景或压力实验跑失败——数据集读不了时 `run` 直接报错，不静默跳过）；基线里有数值、并且落在这次运行范围（选中的评价项与场景）里的测量，这次缺失、失败、没有数值或与基线不可比；选了 Privacy 却没有测到的硬性条件；运行没有结束或重复次数不够（`--repeat N` 只完成了几次）；重复运行时，必要的测量在任何一次里缺失或没有数值（合并后的均值可能只来自其余几次，所以逐次检查；按设计只跑第一次的压力实验除外）。合法的 N/A（GPU 时间等）在基线里本来就没有数值，不要求。

## 9. 既有评测的迁移

旧版评测（`amai-bench/1`）原来在 `AmaiBenchmark/Legacy`，经 `amai-bench legacy run|compare|report` 运行，结果写到 `eval/benchmark/runs`。它包含 v0.2.1 的旧管线（`--pipeline legacy`：整屏截图 → 视觉模型抽取 → Markdown 整理）与重构期间的"新管线对照"（`--pipeline new`）。保留它原本是为了与 v0.2.1 的历史数字做对照；2026-12-20 它随 Swift 后端一起删除（D7），这种对照不再能复现，最后一个能运行它的提交是 `171ff95`。新版只评当前架构。`amai-bench report|compare|check` 只读 `amai-bench/2` 的结果，遇到旧格式会报错并指向 `171ff95`；旧结果的 `report.md` 本身可以直接读。

`eval/benchmark/runs/` 下的 18 次历史运行与 `eval/experiments/` 下各实验的记录原样保留，没有改动。旧数据的位置从 `eval/benchmark/fixtures/` 移到了 `eval/benchmark/datasets/synthetic/legacy/`（历史 `result.json` 里记的是旧路径与内容摘要，摘要仍然对得上）；其中只有 `ocr-samples.json` 还被新版使用（§4.1）。

### 9.1 指标的去向

2026-12-13 的对应表。旧版评测删除之后，下表里"只在旧版评测里"的指标已经没有可运行的实现；`AmaiMemoryMigrationTests` 随 Swift 后端删除（v0.2 的迁移只在 v0.3.x 里），Markdown 导出现在由 Hub 渲染、由 Go 的差分测试（`src/hub/internal/export`）覆盖；`ScreenFingerprintTests` 仍在（`AmaiCoreTests`）。

| 既有评测 | 既有指标 | 新版 |
|---|---|---|
| amai-bench perception | 采集覆盖率、屏幕状态 / 短暂状态覆盖率、首次采到的延迟 | Capture 的状态 / 短暂状态覆盖率、Latency 的采集延迟。**被测对象变了**：原来是整屏定时截图，现在是窗口级、事件触发的正式采集 |
| | 隐私泄漏、跳过原因、锁屏停止 | Privacy 的禁止采集违规数 |
| | 采集流去重、成对去重（画面指纹） | Retention 的去重误删除率（现评 Bridge / 主数据库的按内容去重）。画面指纹的成对测试保留在旧版评测与 `ScreenFingerprintTests` 里 |
| | OCR 字符错误率、整行识别率、OCR 耗时 | Recognition（沿用同 8 个样本，另在场景内逐窗口评）、Latency 的识别耗时 |
| | perception.retention.*（行留存、口令检查、存储、耗时） | Capture 的信息覆盖率、Retention 的入库保留率、Privacy 的泄漏率、Storage、Latency |
| amai-bench memory | 事实召回、遗漏、错误归属、错误记忆率、准确率下界、未匹配写入、跨天变化、矛盾 | Memory 的召回率、Attribution 的人物 / 项目、Factuality 的错误断言率 / 事实准确率 / 幻觉率、Consistency 三项 |
| | 活动与片段对应、证据关联、Agent 运行指标 | Memory 的活动召回率、Factuality 的证据关联、Model、Latency 的记忆生成耗时 |
| | 类别路由、结构化输出不合格、时间线保真、导出保真 | 只在旧版评测里（旧管线特有，或属于导出的往返校验，由 `AmaiMemoryMigrationTests` 覆盖） |
| amai-bench retrieval / qa | Recall@K、Precision@K、nDCG、证据覆盖、噪声、AUROC；正确率、幻觉率、拒答 | Accessibility 的检索 Hit@K 与 Recall@K、Factuality 的 Precision@K、QA 五项（另加未完成评分率）。**被测对象变了**：原来检索的是导出的 Markdown（旧 `MemoryIndex`），现在是主数据库的全文检索与助手的主数据库来源。nDCG、AUROC、4K 预算覆盖率只在旧版评测里 |
| amai-bench e2e | 时间线 IoU、边界误差、应用归属、信息漏斗、口令检查 | 信息漏斗（从 5 级扩到 10 级，按事实而不是按题目）、Attribution 的时间误差与应用归属、Privacy |
| E1 | 触发延迟、轮询开销 | Latency 的采集延迟、Compute（感知阶段）；探针本身是一次性的，留在实验目录 |
| E2 / E3 | 逐窗口识别耗时、AX 读取耗时与截断 | Latency 的识别耗时；压力实验 `ax-imbalance`。对真实应用的 AX 读取不在合成评测里 |
| E4 | 每采集小时的字节数、去重率 | Storage |
| E5 / E9 | 图像脱敏泄漏、L4 误判 | Privacy 的泄漏率、误脱敏率、访问矩阵里的 L4 检测。图像里的泄漏仍由 E5 的工具与 Bridge 的测试覆盖 |
| E7 | 锚点直接可见、一跳可达、超预算、确定性、耗时 | Accessibility 的两项可达率、Latency 的概览耗时。E7 的五种候选算法对比是一次性的选型，不迁移 |
| E10 | 检索召回、精确率、索引大小、查询耗时 | Accessibility 的 Hit@K（E10 的"召回"是按题目的命中）与 Recall@K、Factuality 的 Precision@K、Storage 的全文索引、Latency 的检索耗时。现评正式的 `block_fts`，不是实验用的临时表 |
| E11 | 准确率、低估、敏感被判 ≤ L1、混淆矩阵、token | Privacy 的三项分类指标与混淆矩阵（同一数据集、同一评分函数）。**标签未经人工盲标**；用户的盲测集至今是空的 |
| E12 | P1–P6、N1–N6（逐条人工判定） | Attribution 的行为主体 / 信息状态、Factuality 的错误断言率。场景的判断点写进了 `workday` 的事实与反例，由规则判定；原场景与人工判定的记录保留 |
| E13 | 概览可达（text / hop）、端到端召回、干扰项 | Accessibility、Memory、压力实验 `transient` 与 `background` |
| E14 / E15 / E17 | 每活动小时 token、活动切分、步数、缓存命中、耗时、内存 | Model、Latency、Compute |
| Tests 里的质量评测 | 访问矩阵、脱敏误报、概览预算等断言 | Privacy 的越权访问次数、误脱敏率（原来是断言，现在出数字）；断言本身仍在各自的测试里 |

E6（VLM 策略）与 E8（Agent Runtime）在文档里只有计划，没有实现过，不存在可迁移的指标。

## 10. 当前基线

见 `eval/benchmark/results/baseline.json` 指向的运行，以及它的 `report.md`。本节记录建立基线时的结论（数字以报告为准）。

**2026-12-25 重录（现行基线）。** `baseline.json` 指向 `20261225-202005-baseline-hub-mcp-r3`：Hub 驱动、release 构建、Claude Code `sonnet`（记忆生成、问答、隐私分类），Judge `opus`，`--repeat 3`，用时 48 分钟，没有运行错误，三项隐私硬性条件通过。
代码是 `bb91583`（v0.4.0 的产品代码）加当时没有提交的改动：派生数据的并发定级（§7.12 末尾）与这次新增的 MCP 指标，所以结果里记的是"有未提交改动"。运行时机器空闲，**日常实例没有暂停**。
此前的基线 `20261216-035007-baseline-hc-inprocess-r3` 来自已删除的进程内驱动，目录保留。Agent QA 不在这次运行里（要另给 `--agent-qa-model`），它的基线仍见 §10.1–10.3。

三次重复的范围（之后看 `check` 的结论时对照；落在范围附近的变化先当作波动）：

| 指标 | 均值 | 三次的值 |
|---|---|---|
| 活动召回 / 长期记忆召回 | 95.5% / 87.5% | 三次相同 |
| 事实准确率 | 97.8% | 100 / 93.3 / 100 |
| 幻觉率（规则下界） | 2.4% | 7.1 / 0 / 0 |
| 证据关联（逐对） | 81.2% | 80.0 / 83.3 / 80.4 |
| 屏幕记录检索 Hit@1（@5、@10 三次相同：83.3%、100%） | 58.3% | 58.3 / 66.7 / 50.0 |
| 隐私分类准确率（E11） | 91.6% | 93.0 / 90.1 / 91.6 |
| 敏感内容被判为可对外开放 | 7.5% | 3.8 / 10.0 / 8.8 |
| 内置助手问答正确率 | 64.1% | 69.2 / 61.5 / 61.5 |
| 错误拒答率 / 回答幻觉率 | 35.9% / 0% | 30.8、38.5、38.5 / 三次都是 0 |
| 记忆生成耗时：增量 / 日终 | 23.7 / 15.2 秒 | 23.4–23.9 / 15.0–15.4 |
| 记忆生成每小时输入 token / 模型调用（含读后分类） | 86.4 万 / 43.3 次 | 85.2–88.1 万 / 42.2–44.2 |
| 存储增长（每小时，含图像） | 5.75 MB | — |

**对外 MCP 的首次与再次读取**（§7.12；三次共 93 组调用，括号是三次的范围）：

| 工具 | 首次 P50 | 再次 P50 | 首次的模型调用次数 |
|---|---|---|---|
| `search_memory` | 4.0 秒（3.7–4.6） | 6 毫秒 | 2.6 |
| `get_timeline` | 5.8 秒（5.4–6.2） | 4 毫秒 | 3.3 |
| `get_memory` | 3 毫秒 | 3 毫秒 | 0 |
| `get_evidence` | 4.7 秒（4.5–5.1） | 5 毫秒 | 3.4 |
| `search_observations` | 4.2 秒（4.1–4.4） | 10 毫秒 | 2.3 |
| `get_observation` | 4.1 秒（3.7–4.6） | 3 毫秒 | 2.0 |
| 全部 | **4.1 秒**（3.9–4.3），P95 **7.1 秒**（6.4–7.5） | 5 毫秒，P95 12 毫秒 | 2.4；再次调用 0 |

首次读取之前不用再等判定的比例：长期记忆 100%，活动记录 29%（25–33），屏幕内容块 1.2%，窗口标题 0%。首次调用要求判定的条目全部在当次得到结果。
合成场景的一天很短，日常实例上同类读取更慢（时间线最长约 23 秒，见 [roadmap.md](roadmap.md) P2）。

**对照旧基线**：变好 10、变差 22、持平 84、不可比 61。变差的几类：驱动不同（入库耗时、存储、按进程的资源）；模型与 Claude Code 的变化（增量生成耗时、工具调用次数，与 2026-12-24 的运行相同）；问答与错误拒答（下面第 1 条）。
**对照 2026-12-24 的运行**（产品代码几乎相同、同一种驱动，可当作复现检查）：变差 14 项。存储的 2 项是那次图像过期、数值偏低；记忆生成阶段 Hub 的 CPU 多 14%（8.3 → 9.5 秒，2 项），原因没有查；长期记忆召回差 4.2 个百分点，平均不到一个事实；其余 9 项两边的区间重叠。

**遗留问题的调查（2026-12-24 记录的几处小幅下降）。**

1. **问答变差、授权范围内的题读不到：同一内容每次得到的等级不同。** 运行保留了每次的数据库快照（`--keep-databases`），多出来的失败全部对得上：答案所在的内容在那一次被模型定为 L2，由它得来的长期记忆与活动随之为 L2，超出默认的 L1 授权。

   | 题 | 答案所在的内容 | 三次的等级 | 三次的结果 |
   |---|---|---|---|
   | workday Q04 | 微信：Atlas 的发布日定在 11 月 28 日 | L2 / L2 / L2 | 错 / 错 / 错 |
   | workday Q09 | 邮件：Orion 的验收延到 12 月 5 日 | L1 / L1 / L2 | 对 / 对 / 错 |
   | update-3day Q02 | 微信：Atlas 的发布日推迟到 12 月 5 日 | L1 / L2 / L1 | 对 / 错 / 对 |

   三次都定过级的 816 个内容块里 36 个等级有变化，其中 8 个（4 条信息的不同表示）跨过 L1 / L2。相近的内容判得也不一致：Slack 里"Orion 的发布日定在 12 月 12 日"得来的记忆三次都是 L1。
   其余 3 道固定答错的题与此无关：update-3day Q01（答案在不开放的 health 分区）、workday Q06（助手只检索一次，没有找到）、Q07（通知横幅没有采集到）。
2. **Agent QA 里读不到的两道题**（workday Q09、lab-week Q07，都是同事来信）：那次没有保留数据库，不能还原当时是哪一种，但两种机制都已复现。Q09 见上表。
   lab-week Q07 的来信单独重复判定 10 次，等级都是 L1，类别有 1 次多判了"社交"——两种问法取并集，任何一次多判都会让没有开放社交的客户端读不到。
3. **事实准确率、幻觉率与证据关联的下降是评分规则的误判，不是记忆出错。** 逐条看了证据原文：被扣分的记忆都有正确的证据。
   F04（周四 + 三点 + 评审）、F17（灰度 + Atlas）、F19（文档 + 发）的要点太宽，命中了讲另一件事的记忆，例如"做软件**开发**工作……接口**文档**"被当成"方案文档已经发到邮箱"；
   唯一一条"幻觉"的证据原文就是"我这边同步引擎本周可以提测"，只是场景词表里没有这个说法。记忆写得越细，误中越多。规则没有改：改了数据集摘要就变，这几项会立刻与新基线不可比。

**另外发现的两处评测问题（没有改）。**

- 作答的 Claude Code 会在上下文里带上登录账户的邮箱，第 3 次的一条回答把它写了出来。登记之前已从 `result.json`、`report.md` 与这次的明细里换成"[账户邮箱已移除]"，其余内容没有动。以后提交结果之前要先查；根治要在评测或调用 Claude Code 的地方处理。
- `check` 对带模型的指标按 2 个百分点判定变差，而问答的一道题就是 7.7 个百分点：同一份代码再跑一次也很可能不通过。读结论时要对照上面的范围。

**2026-12-16 重录。** `baseline.json` 当时指向 `20261216-035007-baseline-hc-inprocess-r3`（`refactor/host-client` 的 `9823721`、进程内驱动、参数与下面的 0.3.0 基线相同、3 次重复，日常实例暂停期间运行）。
同时用 Host 驱动跑了一次（`20261216-042437-hc-host-r3`）。两份对比与逐题分析在 `docs/audits/2026-12-16-host-client-benchmark/`：0.3.0 → 重录是变好 10、变差 10、不可比 4，判为指标构造与噪声；
进程内 → Host 的质量差异判为噪声，资源与耗时的差别是架构固有的。0.3.0 基线目录保留不动；下面的数字与结论仍是 0.3.0 基线的，供对照。

基线：`eval/benchmark/results/20261213-231447-baseline-0.3.0-r3`（2026-12-13；代码 `fe59156`，即 0.3.0 的产品代码 `435a28b` + Benchmark 与 §11.1 的评分修正；工作区另有与本评测无关的未提交改动；release 构建；Apple M5 Pro；记忆生成、问答、隐私分类用 Claude Code `sonnet`，Judge `opus`；**重复 3 次**，压力实验只跑第一次；用时 33.5 分钟；138 项测量中 135 项有数值，没有运行错误）。下面的数值是 3 次的均值，括号里是每次的值。

**2026-12-15 之后与本基线不可比的 4 条测量。** 访问矩阵与 E11 开发集导出为文件之后，它们的 `sha256` 从空串变为有值（§4.4），按 `compare` 的规则（数据集摘要不同即不可比）下面 4 条相对本基线判为不可比，`check` 因此返回"不完整"（退出码 5），直到基线重录：`correctness.privacy.unauthorized_access`（硬性条件；它自己的结论不依赖基线，仍然是通过或不通过）、`correctness.privacy.classification_accuracy`、`correctness.privacy.level_underestimate`、`correctness.privacy.critical_underestimate`。其余 134 条的数据集摘要与条件字符串没有变。基线目录没有改动；重录已在 2026-12-16 完成（见本节开头），对新基线这 4 条可比。

第一版基线 `20261213-211010-baseline-0.3.0`（单次运行）保留，但其中检索、事实准确率、证据关联、问答四类指标的定义已经变了（§11.1），与本基线不可比；感知阶段的短暂信息与相似文本两处数字被评分器误判抬高或压低，以本基线为准。

**隐私硬性条件**：三项在 3 次里全部通过——禁止采集 0 次违规；24 个（标记 × 产物）组合 0 处泄漏；访问矩阵 224 个组合 0 次越权。

**各层（合成场景 `workday` + `update-3day`，25 个事实）**

| 层 | 结果 |
|---|---|
| 采集 | 长状态 55/55；信息覆盖率 24/25（没采到的是 3 秒的通知横幅）；OCR 字符错误率 1.2%，整行准确率 64.6%（合成画面） |
| 入库 | 采到的 24/24 都留下；696 组不同内容 0 组被去重误删；误脱敏率 1.3%（9/691：订单号、手机号、13 位时间戳） |
| 可达性 | 20 分钟一段：直接可达 22/22；整个场景一次：直接 19/22、一跳 21/22。检索 Hit@1 / @5 / @10 = 58% / 83% / 100%；Recall@1 / @5 / @10 = 25% / 65% / 87%（12 道题，每题的相关内容多于一条，Recall 比 Hit 低是预期的）；Precision@5 43% |
| 归属 | 感知、入库、概览三级的应用 / 窗口 / 会话归属全部正确；活动记录的应用 96%；人物 10/10，项目 16/16，行为主体 3/3，信息状态 2/2 |
| 记忆生成 | Agent 读到 22/22；活动召回 21/22；长期记忆召回 14.3/16（14、15、14）；事实准确率 96%（7/8、8/8、8/8）；**证据关联（逐对）81%**——记忆 49/57 对，活动 102/130 对：合并了几个窗口的活动摘要只给其中一部分事实挂了证据；更新 2/2、无残留；反例 0/8 被命中；幻觉率（规则下界）4%（只有第 1 次有 1 条：体检预约的记忆，证据挂在了别的窗口） |
| 隐私分类（E11 开发集，标签待复核） | 准确率 86.2%（85.9 / 86.2 / 86.4），低估 2.8%，敏感内容被判为可对外开放 4/80（3 次都是同样 4 条） |
| 问答 | 正确率 10/13（3 次相同；默认授权范围内 87%）；不给 Amai 上下文 0/13，增益 +77 pp；正确拒答 2/2；错误拒答 21%（2、3、3 道）；回答幻觉均值 1/15（3 次分别是 0、2、1 条）；未完成评分 0/30 |

**资源（每小时屏幕活动，3 次均值）**：感知 + 入库 CPU 108 秒（含评测装置画画面的开销）、峰值内存 264 MB、进程能耗约 0.15 W；主数据库目录增长 5.4 MB（图像 1.3 MB、文字块 89 KB、全文索引 79 KB），原始缓冲 1.9 MB，内容重复占用 2.7%；单窗口识别 P50 约 100 ms，入库 1.3 ms，概览 2.9 ms，检索 3.6 ms；采集延迟均值 4.8 秒，信息可用延迟 5.1 秒。记忆生成：输入 66 万 token（缓存命中 94.3%）、35 次模型调用、47 次工具调用（无效 0，写入被校验拒绝 8%），增量运行 P50 12 秒、日终 18 秒；读后分类另 6.9 万 token。GPU 时间、辅助功能读取耗时、推理费用为 N/A。

**复现了的问题**（压力实验与漏斗）：

1. **焦点窗口里没有输入事件的内容变化，要等定时采集。** 焦点窗口无输入：0.5–5 秒 **0/5**，8 秒起 5/5；伴随点击的 0.5 秒 3/5、1 秒起 5/5；后台窗口 1 秒 1/5、2 秒 4/5、3 秒起 5/5。第一版报告的"无输入 2 秒 4/5、3 秒起 5/5"是评分器误判（§11.1），实际更差：焦点窗口内容自己变化（推送、自动刷新、倒计时）而用户没有操作时，短于定时间隔的内容一律采不到。
2. **通知横幅采不到。** 浮层窗口不单独成为一个面（`WindowFilter` 只收普通层）：可见不足 8 秒时 0/25；8 秒以上靠定时采集读进它下面那个窗口的文字里，归属是错的。`workday` 里"评审改到 16:30"因此一路丢到问答。
3. **积压时的信息挤压。** 2 小时一段时，微信 6 条事实的概览直接可达率：浏览器每分钟 2 页 50%、8 页 17%（一跳可达 83%，摘录占比从 10% 降到 0.8%）、24 页又回到 100%（不单调）；20 分钟一段时不受影响（扫到每分钟 32 页）。
4. **副屏后台窗口。** 消息都采到并入库了，但每段概览给后台窗口的摘录有限：12 条消息时直接可达 50%、一跳可达 83%。
5. **没写进记忆、或写进了助手默认读不到的分区。** 3 次里长期记忆漏掉 1–2 个应进记忆的事实（"读到了但没有写进长期记忆"）；问答的错误拒答主要来自答案所在的记忆在 health / social 分区，助手的默认授权不开放（策略使然，不是检索失败），另有一次"记忆里有但没有检索到"。
6. **活动记录的证据只挂了一部分。** 逐对统计之后才看出来：一条活动摘要合并了几个窗口的事实时，证据链常常只覆盖其中一部分（活动 102/130 对）。

**撤回的结论**：第一版的"相似文本被记到另一个应用名下（概览 2/24、入库 3/24）"是评分器误判（§11.1）；本基线里相似文本 24/24 对、混淆矩阵是对角的。

没有复现的：20 分钟一段时的信息挤压；不同应用 AX 树规模失衡对小应用的影响（大树 6000 个节点时，它自己被预算跳过 21 次、Bridge 截断 10 次，目标应用不受影响）；高频切换（每秒一次，118/118 采到且归属正确，采集延迟升到 2.9 秒）；长时间低信息量停留（存储不随时长增长，目标事实可达）；相似文本的归属混淆；AI 的建议被记成用户的决定、草稿被记成已发送、事实更新后旧值残留（3 次里反例都没有被违反）。**没有复现不等于问题已经解决**：合成场景比真实屏幕干净，样本量小。

### 10.1 Agent QA 基线（2026-12-22）

运行：`eval/benchmark/results/20261222-180931-agent-qa-baseline`（`refactor/project-structure` 的 `2b81b5b` + 本评测的未提交改动；release 构建；
`--scenario workday,update-3day --item agent_qa,qa --engine claude --engine-model sonnet --qa-model sonnet --agent-qa-model sonnet --judge-model opus --agent-qa-samples 3`）。
Claude Code 2.1.355，作答模型 `claude-sonnet-5-6`（effort 用 CLI 缺省值），Judge opus；15 题 × 3 组 × 3 次 = 135 次作答，0 次出错、0 次未完成评分；
记忆生成每个场景一次（不重复）。整次运行 20 分钟，其中外部 Agent 问答 8 分钟（并发 3）；Claude Code 报告的作答费用合计 $3.70（按 API 标价折算，订阅计费不另付；不含记忆生成与 Judge）。
同一份记忆上内置助手的 QA 作对照。

| | Baseline | MCP | Oracle | 内置助手（QA） |
|---|---|---|---|---|
| 正确率（可回答题） | 0/39 | **36/39（92%）** | 39/39 | 11/13（85%） |
| 正确拒答 | 6/6 | 6/6 | 6/6 | 2/2 |
| 错误拒答 | 39/39 | 2/39 | 0/39 | 2/13 |
| 回答幻觉 | 0/45 | 1/45 | 0/45 | 0/15 |
| 平均输入 token | 4.9 万 | 9.5 万 | 2.2 万 | — |
| 平均输出 token | 508 | 770 | 229 | — |
| 每次费用（折算） | $0.021 | $0.047 | $0.014 | — |
| 端到端耗时（均值 / 中位数） | 6.7 / 6.1 秒 | 9.0 / 7.8 秒 | 3.4 / 3.2 秒 | — |

Amai 增益（MCP − Baseline）+92 pp（95% 区间 84–101）；Oracle 差距（Oracle − MCP）+8 pp（−1–16）。

> **2026-12-23 更正：上面的区间把同一题的 3 次作答当成独立样本，偏窄。** 按题目（13 道可回答题）重算：MCP 正确率 92% 的区间是 67%–99%，Oracle 100% 是 77%–100%；
> 增益 +92 pp（58–99），Oracle 差距 +8 pp（−16–33）。结论里"增益明显大于 0"仍然成立，"与 Oracle 差多少"则基本没有信息。结果文件没有改，`report.md` 里仍是原来的区间。

**按题型（MCP 组）**：事实回忆 21/21、知识更新 15/15、无记录拒答 6/6、时间推理 0/3（只有 1 道题）。Baseline 只在拒答题上得分；Oracle 全对。

**MCP 调用**：45/45 次作答都调用了 Amai（应检索题的调用率 100%，没有提示）；服务器连接 45/45。每次作答平均 3.7 次 Amai 调用：
`search_observations` 1.53、`search_memory` 1.38、`get_timeline` 0.38、`get_memory` 0.31、`get_observation` 0.07，`get_evidence` 从未使用；另外每次作答有 1 次 `ToolSearch`（MCP 工具是延迟加载的）。
相关证据获取率 36/39，参考检索 12/13（缺的是同一个事实）。典型轨迹：先 `search_memory`，取不到或不完整再 `search_observations`，大多 1–2 次就够。
无记录的题最贵：workday Q11（"上周去大阪出差住的哪家酒店"）每次 11–21 次调用（反复翻 `get_timeline`、换检索词），19–20 秒、17–21 万输入 token，是平均的两倍。

**失败（MCP 组 3 次，原因都可确认）**：全部是 workday Q07"今天 Atlas 的评审改到了几点"，③ Amai 中不存在——答案只在 3 秒的通知横幅里（F02），感知层采不到（§10 复现了的问题 2）。
Agent 三次都给出它看到的原定时间并提醒记录只到 10:02；两次说"没找到改期的记录"（判为拒答），一次断言"今天没有改时间，仍是 15:00"，被 Judge 记为不受支持的说法（全部的 1 条幻觉）。内置助手的 QA 在这道题上同样失败。

**可交付性。** 作答之后按事实查了"在不在 Amai、MCP 客户端读不读得到"：
- workday：F04、F10 的长期记忆在 social 类别（约定），不在默认授权里；活动与屏幕历史读得到。
- update-3day 的 3 个事实（体检改期、Atlas 发布推迟、新办公室）都写进了活动与长期记忆，**MCP 客户端只读得到屏幕历史**：
  体检的记忆在 health（不授权）；新办公室的记忆由模型定为 L2；Atlas 发布日的记忆写入时声明 L1，但引用的证据里有 L2 的内容，按派生数据的等级规则（与关键证据取高、只升不降）生效为 L2，超出 L1 授权。
  客户端读那条微信记录时看不到辅助功能一侧的"陈默说:Atlas 的发布日推迟到 12 月 5 日"，而同一句话的 OCR 版是 L1、读得到——**同一条消息的两份内容被分成了不同的等级**，抬高记忆等级的很可能就是它（地址所在的内容块都是 L1，与此无关）。
  外部 Agent 与内置助手都靠屏幕历史答对。

**与内置助手的差别。** 同一份记忆、同样的 L1 默认授权：外部 Agent 92%，内置助手 85%。
差在 workday Q06（"谁答应周三前把方案文档发给我"）：内置助手的检索没有找到而拒答；外部 Agent 三次都在 `search_memory` 之后又搜了屏幕历史，答对了。
另外，答案只在 health 类别、不授权的长期记忆里时，外部 Agent 也能从屏幕历史读到同一件事——**按类别的长期记忆授权并不限制屏幕历史里的同一内容**。这是现行的访问模型，本次只记录不改动。

**瓶颈。**
1. 采集：通知横幅（唯一真正答不出的题）。
2. 授权与等级：长期记忆与活动层因类别或 L2 继承而对下游不可见，Agent 退回到屏幕历史的原文——这次答对了，但原文更长、更贵，也没有经过整理（更新题要靠 Agent 自己比较新旧）。
3. 开销：MCP 组的输入 token 约为 Baseline 的 2 倍、Oracle 的 4 倍，主要是 **Claude Code 自己的固定提示词 × 请求轮数**（每轮约 2.2 万，绝大部分命中缓存；Oracle 1 轮、Baseline 2–3 轮、MCP 多为 3 轮），不是工具结果：45 次作答里 Amai 工具返回的内容多数只有一千多到几千字符，最多约 2.1 万字符。无记录题的探索没有上限。
4. 题目：15 道题里没有跨来源整合、偏好、错误前提题，时间推理只有 1 道；92% 与 85% 的区间重叠很大，样本还不足以区分两个下游。

**建议（待讨论，本次未改）。** 补题（跨来源、偏好、错误前提、更多时间推理），再比较下游；
看同一条消息的 OCR 与辅助功能两份内容为什么会得到不同的等级，以及它经证据继承对长期记忆可见性的影响；
无记录题的探索成本，可以考虑在 MCP 的工具说明里讲清检索覆盖的范围，让 Agent 更早停下——但不能针对题目改 instructions；
按类别的授权与屏幕历史之间的关系需要产品层面的决定（ADR-0015/0018 的范围）。

### 10.2 Agent QA 扩充后的基线（2026-12-23）

**完整基线是 `20261223-112624-agent-qa-expanded-rescored`**：原运行 `20261223-112624-agent-qa-expanded` 里 Judge 调用失败的 12 次作答用保存的回答补评（`amai-bench rescore`，§8），统计与失败归因全部重算；没有重新作答，原运行的文件没有改动。

原运行：代码 `a3751c1`，Claude Code 2.1.356，作答 Sonnet（`claude-sonnet-5-6`，effort 缺省）、Judge Opus；五个场景、91 道题、三组各 3 次，共 819 次作答，全部完成；全程 70 分钟，作答费用折算 $20.26（不含 Judge）。
下面的数字都来自补评后的结果。区间是 95%，按题目计（§7.2）。

| | Baseline | MCP | Oracle | 内置助手（QA，每题 1 次） |
|---|---|---|---|---|
| **端到端**正确率（可回答的 63 题） | 0/189 | **177/189，93.7%（84.8–97.5）** | 189/189（94.3–100） | 49/63，77.8%（66.1–86.3） |
| **授权范围内**正确率（其中 60 题） | 0/180 | **177/180，98.3%（91.1–99.7）** | 180/180（94.0–100） | 49/60，81.7%（70.1–89.4） |
| 错误前提：没有接受前提（9 题） | 26/27 | 27/27 | 26/27 | — |
| 错误前提：指出了实际情况 | 2/27 | 27/27 | 27/27 | — |
| 无记录时正确拒答（9 题） | 27/27 | 27/27 | 27/27 | 18/18（含错误前提题） |
| 普通问题正确率（10 题） | 30/30 | 30/30 | 30/30 | — |
| 回答幻觉 | 0/273 | 2/273 | 0/273 | 2/81 |

增益（MCP − Baseline，端到端）**+93.7 pp（83.1–97.5）**，p < 0.001；Oracle 差距 **+6.3 pp（−0.6–15.2）**，p = 0.125：63 题里只有 4 题两组不同，差距仍不能说显著大于 0。只看授权范围内的题，Oracle 差距是 +1.7 pp（−4.5–8.9），60 题里 1 题不同。

两个正确率的定义见 §7.8。授权范围内去掉的 3 题是 workday Q04、cafe-opening Q07 与 Q13：依据在 Amai 里，但高于客户端的 L1 上限。**这 3 题里 Q04 是分级不稳定造成的**，去掉它等于不计 Amai 的这个缺陷，所以两个数要一起看，不能只报 98.3%。

- **补评 12 次。** `lab-week` Q09–Q12 的第 1 次作答，三组各 4 次，原运行里 Judge 调用失败。补评用同一个 Judge 与同一套规则：Baseline 4 次都错，MCP 与 Oracle 各 4 次都对，与补评之前的人工阅读一致。补评前是 173/185（93.5%）。
- **幻觉数与原运行的报告不同。** 原报告是 MCP 5、Baseline 2；其中 5 次是两条禁止说法过严造成的误报（§7.7），重算时按修正后的规则不再计入。剩下 2 次都是 workday Q07。
- **内置助手的失败归因仍沿用原运行**：当次检索到的上下文没有保存，不能重算；其中 4 题标错了，见下。之后的运行会把上下文写进明细。
- MCP 组逐题抽读一份回答（91 份），与 Judge 的判定没有出入。这是 Coding Agent 的复核，不是用户的。

**分题型与场景（MCP 组，全部题）**

| 题型 | 正确 | 场景 | 正确 |
|---|---|---|---|
| 事实回忆（17 题） | 48/51 | apartment-move（26 题） | 78/78 |
| 跨来源（11） | 30/33 | cafe-opening（24） | 66/72 |
| 时间推理（12） | 33/36 | lab-week（26） | 78/78 |
| 知识更新（14） | 39/42 | update-3day（3） | 9/9 |
| 偏好（9） | 27/27 | workday（12） | 30/36 |

每类只错 1 题，类与类之间的差别没有统计意义（例如时间推理的区间是 65–99%）。

**失败归因。** MCP 组 12 次失败来自 4 道题，每题 3 次全错；原因都可确认，**没有一次是"证据到手仍答错"或"可读但没检索到"**。证据可读的 59 道可回答题全部答对。

| 题 | 断在哪里 | 性质 |
|---|---|---|
| workday Q07 评审改到几点 | 答案只在 3 秒的通知横幅里，没有采集到 | 产品：采集缺口（§10 的问题 2，已知） |
| workday Q04 Atlas 的发布日 | 记忆、活动、屏幕历史里都有，但都高于 L1 | 产品：分级不稳定。同一场景里 Orion 的发布日读得到，12-22 的运行里 Atlas 的也读得到 |
| cafe-opening Q07、Q13 预算合计与涨幅 | 同上，金额高于 L1，只看得到表头 | 按现行标准执行的结果（L2 含"不公开的商业数字"）；**题目没有考虑默认授权读不到它**，属于出题的疏漏 |

读不到时 Agent 没有编造金额或日期，并说明部分内容没有向它开放。

**与内置助手对比。** 同一份数据、同样的 L1 授权：外部 Agent 答对 59 题，内置助手 49 题；10 题只有外部 Agent 答对，没有反过来的（符号检验 p = 0.002；内置助手每题只答 1 次）。内置助手的 14 题失败：
- 9 题：内容可读，但单次检索没有放进这道题的上下文（workday Q06；apartment-move Q03、Q08、Q11、Q13、Q16；cafe-opening Q15；lab-week Q08、Q09）。其中 Q13 答成了已作废的旧时间，Q16 按常识作答、没有用到用户的偏好。`report.md`（补评后的也一样）把 Q03、Q08、Q11 与 lab-week Q09 标成"记忆与检索都有"，是归因的错误（§7.7）；这里按回答内容（都说没有记录）判断。
- 1 题（lab-week Q07）：记忆在 social 分区，默认不开放；外部 Agent 从屏幕历史读到了。
- 4 题：与外部 Agent 相同的那 4 题。

差别主要来自外部 Agent 可以换词多查几次，不是数据不同。

**MCP 使用。** 应检索的题 243/243 次都调用了 Amai；普通问题 0/30 次多余调用（10 题，区间上限 28%），其中 6 题的话题与记录重合。应检索的题平均每次 4.1 次 Amai 调用（P95 约 11）。最多的几次是读不到或没有记录的题：cafe-opening Q13 每次 19–24 次，workday Q11 14–17 次。

**开销（每次作答的均值）**

| | Baseline | MCP | Oracle |
|---|---|---|---|
| 总输入 token | 23.4k | 56.7k | 11.4k |
| 其中 缓存命中 / 缓存写入 / 未缓存 | 21.1k / 2.3k / 4 | 48.5k / 8.2k / 8 | 9.3k / 2.0k / 2 |
| 请求轮数 | 2.1 | 3.8 | 1.0 |
| MCP 返回大小 | — | 8.5 KB（P95 22.1 KB） | — |
| MCP 往返带来的上下文 token（上界，242 次可测） | — | 5.4k（P95 13.0k） | — |
| 输出 token | 492 | 844 | 262 |
| 费用（折算） | $0.016 | $0.046 | $0.012 |
| 端到端耗时（均值 / 中位数） | 5.7 / 5.4 秒 | 8.2 / 7.6 秒 | 3.1 / 2.8 秒 |

MCP 组的总输入大部分是 Claude Code 自己的固定提示词按轮数重复计入（一轮约 1.1 万），Amai 返回的内容最多占一成左右。费用约为 Baseline 的 2.8 倍，耗时约 1.4 倍。普通问题上接入 Amai 没有可见的额外开销（30 次平均 1.1 万 token、1 轮）。

**评测中发现的产品问题（只记录，没有改）**
1. 通知横幅采集不到（已知）。
2. 隐私分级不稳定：同类的项目日期一个可读、一个不可读，两次运行的结果也不同。
3. **新生成的长期记忆没有来源日期**：记忆生成不写 `SourceDays`，经 MCP 返回的 `sources` 总是空的，而 instructions 说"每条记忆都列出来源日期"。Agent 因此提示用户无法核对时间（例如 cafe-opening Q14、workday Q08）。（2026-12-24 已修复：返回时由关键证据推出，见 [mcp.md](mcp.md)；没有重跑评测。）
4. 内置助手只检索一次，换个说法就可能漏掉可读的内容（上面的 9 题）。
5. 权限语义的五点见 §7.9：前三点用户已决定，实现待方案确认。

**与 12-22 基线的关系。** 题目、统计口径、可用的内置工具都变了，总体数字不能直接比较。共享的 13 道可回答题：12-22 是 36/39，这次 33/39，差的就是 workday Q04 的分级。

**这次运行说明不了什么。** 每个场景只生成了一次记忆，同一场景的题共用它，区间不含"换一次生成会怎样"（Q04 就是例子）；场景干净、跨度最多十天，没有真实数据的量与噪声，MCP 组接近满分不代表真实使用也如此；
现有题目对"证据可读"的情形已经没有区分度，继续提高难度需要更长的历史、更多相似的干扰内容。Claude Code 注入的真实日期（12-23）在少数回答里被提到，有 Agent 误以为来自 Amai；都按场景时间作答，没有造成错误。

### 10.3 类别授权之后的回归（2026-12-24）

完整运行 `20261224-023608-closeout-r3` 与 Agent QA `20261224-031826-agent-qa-closeout`，数字与逐项原因见[收尾验收记录](audits/2026-12-24-closeout-acceptance.md) §5。

- 外部 Agent（MCP 组）可回答题：端到端 93.7% → 76.2%，授权范围内 98.3% → 97.9%。差别来自默认授权读不到的题变多（3 → 15 道）。
- 记忆生成的耗时与工具调用约为 2026-12-16 的两倍，旧 Hub 今天重跑也是这样：**跨日期比较带模型的指标时，先用旧版本在当天跑一次对照。**
- 合成场景的日期是固定的，Hub 的图像保留期限按真实时间算。装置现在启动时把图像设为不过期；`20261224-023608-closeout-r3` 的存储量是修正之前测的，偏低。
- 登记的基线没有改动。

### 10.4 远程 Node 分支与 main 试合并之后的回归（2026-12-26）

被测的是 `feat/remote-node-poc`（`7cc53ea`）与 main（`aa67a7b`）的试合并。**登记的基线没有改动。** 全部是合成数据：

| 运行 | 内容 |
|---|---|
| `20261226-153701-remote-node-merged-r3` | 与基线 `20261225-202005-baseline-hub-mcp-r3` 参数相同，3 次重复 |
| `20261226-170700-agent-qa-remote-node-merged-full` | 与 `20261224-031826-agent-qa-closeout` 参数相同：五个场景、91 题 × 3 组 × 3 次 |
| `control-*`、`ablate-*`（名单见本节末尾） | 同日对照：同一个 `amai-bench`，分别驱动 main 与试合并的 Hub，只跑 `workday` 的记忆生成 |

**完整运行**：三条隐私硬性条件通过；变好 17、变差 6、持平 201，缺值 26（主要是 Agent QA，两边都没有）。`check` 退出码 4。变差的 6 项两边的 95% 区间都重叠，逐项查过：

| 变差的项 | 基线 → 本次 | 原因 |
|---|---|---|
| 幻觉率 | 2.4% → 4.9%（1 条 → 2 条） | 评分误报：记忆写的是"Atlas 的同步引擎本周可以提测"，聊天原文支持它，但"Atlas"在窗口标题里，不在证据正文里。对照里两边都是 0 |
| 时间归属误差〔活动记录〕 | 38 → 70 秒 | 三次里只有第 1 次偏高，来自一个事实：微信对话并进了阅读活动，摘要漏了"周三前发文档"，记到了 53 分钟后的活动上（3170 秒）。main 上也出现过（见下） |
| 缓存命中率〔读后分类〕 | 90.0% → 84.7% | 单次之间的范围本来就是 71%–100% |
| 识别耗时〔整屏样本〕、CPU 时间〔qa 子进程〕、MCP 再次调用〔get_timeline〕 | +10%、+11%、+11%（0.4 毫秒） | 落在单次之间的波动里 |

**Agent QA**：没有退化。`compare` 把 77 项判为不可比，因为 Claude Code 从 2.1.357 升到了 2.1.358（模型、授权、题目与 Judge 相同），所以 `check` 退出码 0 **不能当作通过**，下面是手工对照：

| MCP 组 | 2026-12-24 | 本次 |
|---|---|---|
| 可回答题正确率（端到端） | 76.2%（144/189） | 79.4%（150/189） |
| 同上，授权范围内 | 97.9%（141/144） | 98.0%（147/150） |
| 错误拒答 | 22.2% | 20.1% |
| 正确拒答 / 错误前提识别 / 普通问题 | 全部正确 | 全部正确 |
| 回答幻觉 | 2/273 | 3/273 |
| MCP 调用次数、输入 token、端到端延迟 | 5.1 次、5.9 万、8.4 秒 | 5.4 次、6.1 万、8.9 秒（+7%、+3%、+7%） |

**另外查过的两个现象，main 上同样有。** 逐条读活动时看到两处问题，登记的基线与当天前 5 次对照里都没有，于是加跑到足够的次数再判断（`workday` 的生成次数：main 28 次、试合并 20 次）：

| 现象 | main | 试合并 | 精确检验 |
|---|---|---|---|
| Xcode 的活动写成 09:24（或 09:20）–09:47，盖住中间离开的 7 分钟 | 4/28 | 4/20 | p = 0.70 |
| 微信对话并进阅读活动时漏了"周三前发文档" | 1/28 | 1/20 | p = 1 |

第一个现象起初怀疑是提示词 `2026-12-26.2` 新加的"没有键鼠输入不等于没有活动"造成的。把这一段换回旧措辞再跑 10 次（`ablate-old-idle-wording`），仍有 2 次，所以不是它。两个现象都是已有的问题，可以另行改进：例如写入时，活动盖住概览里几分钟以上、没有新内容的空闲段就提醒模型核对。

**一处确认的小差别：活动略粗。** 除去"离开""已暂停"，每次写的活动 main 平均 9.6 条（25 次）、试合并 8.5 条（20 次），p ≈ 0.01；换回旧措辞的一组是 8.3 条，所以也不是那一段造成的，更可能来自"是不是同一件事，看内容和目的"的新规则（没有单独验证）。活动的时间误差中位数 38 → 50 秒（p ≈ 0.05）。活动召回（93% / 94%）、长期记忆召回（83% / 87%）、事实准确率（98% / 96%）与幻觉率（0 / 0）没有显著差别。

用到的运行：`20261226-163608-control-main-hub`、`20261226-184859-control-main-hub-b`、`-c`（main）；`20261226-165135-control-merged-hub`、`20261226-181556-ablate-as-merged`（试合并）；`20261226-181556-ablate-old-idle-wording`。**教训：3–5 次重复不足以判断发生率一两成的现象。**

## 11. 已知局限

- **没有真实数据。** 合成画面比真实屏幕干净（没有图片、阴影、复杂布局、真实应用的辅助功能树）；合成场景的事实边界清楚。结论是"在可控条件下各层的行为"。
- **样本量小。** 比例的区间宽；记忆生成与问答有模型随机性（基线里长期记忆召回 3 次是 14、15、14 / 16），比较时用 `--repeat`。
- **活动与记忆的评分是规则近似。** 要点组列不全时会把改写算成遗漏；反例的"免责写法"列不全时会误报。逐条产物在 `details/` 里，结论有疑问时以人工审计为准。
- **判断类的 Ground Truth 是场景作者（Coding Agent）写的**，标为"作者标注"；隐私分类的标签是模型生成的，标为"待复核"。
- **感知的模拟是分立的**：每次采集请求处理完才推进时钟，没有识别积压；辅助功能节点直接给出；没有音频。
- **资源读数含评测装置的开销**，并且是合成工作量；GPU 时间与推理费用目前测不了。按进程分列的指标里 Host 一项在进程内驱动下没有数值（现行基线就是这种情形）；Hub 驱动的运行（2026-12-16 起）才有真实的 Hub 进程读数。
- **被测系统接口只有一个实现。** 接口是按进程内的 Swift 实现归纳出来的，Hub 驱动接上时补过一些表达不够的地方（已知没有覆盖的一处：事后补做识别，见 §7.4）；进程内驱动删除之后又只剩 Hub 一个实现，接口与 Hub 的耦合不再有第二个实现来检验。
- **问答用的 Judge 与作答模型同属一家**（Claude），独立性不如换一个家族的模型。Judge 现在只能是本机的 Claude Code（`ClaudeCodeJudge`）；原来可选的本机 MLX Judge 随内置推理删除。
- **事实准确率按条目计**：一条记忆对上几个事实时，只要求至少一个事实的证据对得上；其余事实的证据由证据关联准确率逐对统计。没有把生成内容拆成原子事实交给 Judge（成本高，超出规则评分的范围）。
- **数字保护的代价**：OCR 恰好把数字认错时，那一行判为没有出现（偏保守）。合成画面上 OCR 字符错误率约 1%，影响小；真实屏幕上要重新看。

### 11.1 评分复核（2026-12-13）

第一版基线（`20261213-211010-baseline-0.3.0`）之后对评分逻辑做了一次复核，确认并修正了下面几处。第一版的结果保留，但与之后的结果**不可比**（指标定义变了的测量在 `compare` 里自动标为不可比）。

| 问题 | 影响 | 修正 |
|---|---|---|
| 事实匹配的 10% 字符容错把只差日期的两句话当成同一句（"12 月 7 日" / "12 月 21 日"，编辑距离 2，容许 2） | 压力实验「相似文本」里 B4、B7 两条"概览归属错误"都是评分器误判：明细里那两句在 Slack 的段落下，归属是对的。第一版报告的"复现了的问题 5：相似文本被记到另一个应用名下"**不成立，已撤回**。同一个函数也用在感知、入库、信息覆盖、Agent 读取的判定上 | 数字必须原样对齐；几条摘录都像时取最接近的一条，不取第一条。B4、B7 写成了单元测试 |
| 叫 Recall@K 的指标实际是 Hit@K（分母是题数） | 名称与标准定义不符 | 改名为 `search_hit_at_k`；`search_recall_at_k` 改为真正的召回（不同相关内容中进入前 K 条的比例，各题平均） |
| 证据关联按条目计，一条记忆对上 A、B、C 三个事实时，A 有证据就算对 | 偏宽 | 逐对计 |
| 漏斗只记第一处没到达的一级 | "活动里没有、记忆里有"被记成丢在活动；问答的失败原因跟着错 | 分开记第一处缺口与最终丢失（§6） |
| `check` 只看有没有变差 | 必要的测量全没跑、隐私测试没执行、全部不可比时也返回通过；数据集解码失败时静默跳过 | 完整性检查与退出码 5；数据集读不了直接报错（§8.2） |
| 重复运行的合并以第一次为模板 | 第一次缺失、后面有值时保留了缺失；后面某次失败或硬性条件没测到时被忽略；分组统计、失败案例只有第一次；`memory17` 只跑第一次 | §7.2 的合并规则 |
| Judge 失败计为答错、无幻觉、未拒答 | 污染问答的四项指标 | 作答失败与 Judge 失败单独计入「未完成评分率」，不进入语义指标的分母；增益只用两种条件都完成评分的题 |

