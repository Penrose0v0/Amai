# 审计：Benchmark、测试体系与上一轮重构历史（为 Go Host 迁移准备）

只读审计，2026-12-15。未修改仓库文件，未运行构建、测试、benchmark 或模型。路径相对 `/Users/huyang/Desktop/Coding/Amai/`。

证据标注：
- **[已验证]**：我本人读过代码或数据文件。
- **[子代理]**：由两个只读子代理读码得出，我没有逐条复核；其中我抽查过的会另注"已抽查"。
- **[推测]**：由已读内容推出，没有直接证据。

我本人读全的文件：`docs/benchmark.md`、`Common/{MetricCatalog,Bench,PerceptionHarness,ScenarioRun,NewPipeline,FactTrace,Compare,BenchResult,TracingExecutor,PipelineSelection,Probe}.swift`、`Correctness/{Privacy,Recognition}.swift`、`Completeness/{Capture,MemoryScenarios}.swift`、`Effectiveness/QARun.swift`、基线 `result.json`（用脚本汇总）。只读了一部分的见 §D。

---

## 0. 三个最重要的结论

1. **Benchmark 是进程内白盒 harness，不是黑盒。** 它直接构造 `ScreenCapturer`、`CaptureTriggerLoop`、`ObservationBridge`、`AmaiDatabase`、`MemoryGenerationTask`、`AssistantSession`，并用 `AmaiDatabase` 的 Swift 方法读回中间状态。Host 用 Go 重写后，Bridge 之后的全部驱动与取数代码都调不到被测对象。
2. **评分逻辑与取数逻辑是分开的，这是可利用的结构。** 十五个评价项几乎都只读 `ScenarioRun` 这一份证据（`Common/ScenarioRun.swift:117–138`）；对产品的调用集中在 6 个文件里。所以可行的路线是保留 Swift 评分、重写取数层，而不是重写整个 Benchmark。
3. **`check` 的可比性规则很严，迁移后默认会判"不完整"。** 指标定义、公式、单位、Ground Truth 来源、数据集摘要、`conditions` 字符串任何一项不同，该测量就是 `notComparable`，`check` 返回 5（`Common/Compare.swift:46–57、122`）。资源类指标（CPU、内存、能耗）量的是 harness 自己的进程，迁移后量的对象变了，这一组基线数字实质上不可比。

---

## A. Benchmark

### A1. 四个维度、十五个评价项

指标定义在 `Sources/AmaiBenchmark/Common/MetricCatalog.swift`（68 个 `MetricSpec`，`:380–396`）；枚举在 `Common/MetricContract.swift:11–39`。调度顺序在 `Common/Bench.swift:102–125`。[已验证]

"确定性"一列的含义：模拟时钟下逻辑确定，但 Apple Vision 识别跑在真实时间里，机器忙时会失败或推迟，感知阶段数字随之变化（`ScenarioRun.swift:277–281` 会把这种情况写进 notes）。

| 维度 | 评价项 | 指标（ID 后缀） | Ground Truth | 驱动的正式代码 | 需要模型 | 确定性 |
|---|---|---|---|---|---|---|
| Completeness | Capture | `state_coverage`、`transient_coverage`、`ocr_coverage`、`ax_coverage`、`text_coverage`、`background_coverage` | 按构造 | `CaptureTriggerLoop`、`ScreenCapturer.performTick`、`WindowCapture`、`VisionTextRecognizer` | 否 | 是，但受负载影响 |
| | Retention | `store_retention`、`dedup_false_drop` | 按构造 | `WindowBatchIngest`、`ObservationBridge`、`AmaiDatabase` 写入与 `observation(id:as:)` | 否 | 是 |
| | Accessibility | `overview_direct`、`overview_one_hop`、`search_hit_at_k`、`search_recall_at_k`、`crowding_squeeze` | 按构造 | `AmaiDatabase.perceptionOverview`、`searchObservations` | 否 | 是 |
| | Memory | `agent_read`、`activity_recall`、`memory_recall` | 按构造 / 作者标注 | `MemoryGenerationTask.run`、`GenerationPlanner.nextRun`、`ClaudeCodeExecutor` 或 `NativeLoopExecutor`、`AgentTool.observed(by:)` | 是 | 否 |
| Correctness | Recognition | `ocr_cer`、`ocr_line_accuracy`、`ax_accuracy` | 按构造 | 同 Capture；另对 8 个渲染样本直接调 `VisionTextRecognizer`、`JPEGEncoder`（`Recognition.swift:83–102`） | 否 | 是，受负载影响 |
| | Attribution | `app`、`window`、`conversation`、`person`、`project`、`time_error`、`actor`、`state`（按阶段分 variant） | 前三项按构造；其余作者标注 | 感知到概览三级同上；人物、项目、主体、状态读记忆生成的产物 | 后五项需要 | 前三项是 |
| | Factuality | `fact_accuracy`、`hallucination_rate`、`forbidden_claim_rate`、`evidence_link`、`precision_at_k` | 作者标注；`precision_at_k`、`evidence_link` 按构造 | 记忆生成产物 + `AmaiDatabase.evidence(of:)`、`blockEvidence(id:)`；`precision_at_k` 用 `searchObservations` | 除 `precision_at_k` 外需要 | 否 |
| | Consistency | `update_accuracy`、`stale_residue`、`contradiction_residue` | 作者标注 | 多天场景按天交替入库与生成（`ScenarioRun.swift:237–252`）；读 `searchMemories`（含 retired / merged） | 是 | 否 |
| | Privacy | **`forbidden_capture_violations`**、**`secret_leak_rate`**、`false_redaction_rate`、`classification_accuracy`、`level_underestimate`、`critical_underestimate`、**`unauthorized_access`**（粗体为硬性条件） | 按构造；分类三项是"模型标注·待复核" | 见下文 A1.1 | 分类三项需要 | 前四项是 |
| Efficiency | Compute | `cpu_time`、`gpu_time`、`memory_average`、`memory_peak`（按阶段） | 实测 | `ResourceMeter`：`proc_pid_rusage(getpid())`、`task_info`、`getrusage(RUSAGE_CHILDREN)`（`ResourceMeter.swift:66–82`） | 否 | 否（实测） |
| | Energy | `extra_power` | 实测 | 同上（`ri_energy_nj`） | 否 | 否 |
| | Storage | `growth`（目录 / 文字块 / 全文索引 / 图像 / 原始缓冲）、`duplicate_share` | 实测 | `AmaiDatabase.statistics()`、目录字节数 | 否 | 是 |
| | Latency | `capture_delay`、`recognition`、`ingest`、`overview`、`search`、`generation`、`availability` | 实测；`capture_delay` 按构造 | `TimedRecognizer`、`RecordingBatchSink`（包在 sink 外计时） | `generation` 需要 | 否 |
| | Model | `input_tokens`、`output_tokens`、`cache_hit`、`model_calls`、`tool_calls`、`cost` | 实测 | `AgentRunRecord.usage`、`AmaiDatabase.runWrites`、`privacyClassificationStats` | 是 | 否 |
| Effectiveness | QA | `accuracy`、`hallucination_rate`、`correct_refusal`、`false_refusal`、`amai_gain`、`unscored` | 模型 Judge | `AssistantSession` + `DatabaseMemorySource` + `ContextBuilder`；评分用 `AmaiQAEval.QARunner` / `QAJudge` | 是 | 否 |

耗时量级 [已验证，来自基线 `result.json` 的 `resources` 与 `docs/benchmark.md:263、342`]：
- 不带模型的整套（含 8 个压力实验）：release 构建约 10 分钟。
- `workday`（1 小时场景）的采集与入库：墙钟 52 秒，CPU 138 秒；`update-3day`：10 秒。
- 记忆生成：每个场景每次重复 75–90 秒（Claude Code sonnet）。问答：40–160 秒。
- 完整运行 `--repeat 3`：33.5 分钟，约 200 万输入 token。
- GPU：只有 `--engine mlx` 或 `mlx:` 问答模型才用，基线没有用。

#### A1.1 Privacy 的五个部分 [已验证，`Correctness/Privacy.swift`]

| 部分 | 做法 | 位置 |
|---|---|---|
| 禁止采集 | 场景里的 canary 按"所在窗口被排除 / 只在暂停、锁屏、安全输入期间出现"归为 `forbidden`，在感知批次的文字里按 12 字符滑窗查找 | `:23–48、86–94` |
| 泄漏 | 每个 canary × 每类产物：主库感知数据、概览、工具结果、活动、记忆、助手提示词、回答，**以及主数据库目录所有非 HEIC 文件的原始字节** | `:50–55、67–104` |
| 误脱敏 | `redaction-benign.json` 的 235 行加场景里的普通行，逐行调 `RuleTextRedactor().redact` | `:115–145` |
| 越权访问 | `AccessMatrix.run`：6 类内容 × 3 层 × 8 个主体 × 5 个读接口，共 224 个组合 | `:211–335` |
| 分类 | E11 开发集（数据集写在 `Sources/AmaiPrivacyEval/PrivacyClassDataset.swift` 的 Swift 代码里），`PrivacyClassifierEvaluation.run` | `:164–206` |

注意一处文档与代码的出入：`conditions` 写"6 个读取接口"（`Privacy.swift:150`），代码实际只调了 5 个（`searchObservations`、`observation(id:)`、`perceptionOverview`、`searchActivities`、`searchMemories`，`:295–316`）。

### A2. Harness 如何驱动系统

#### A2.1 结论：进程内直接调用 Swift 类型 [已验证]

`AmaiBenchmark` 依赖 16 个产品模块（`Package.swift:148–158`）。没有任何进程边界：唯一的子进程是 Claude Code CLI（`ClaudeCodeExecutor`），它经 `amai-bench mcp-relay` 连回 harness 进程内的 MCP 入口（`PipelineSelection.swift:87–92`）。

#### A2.2 "模拟的只有操作系统一侧"具体是什么 [已验证，`Common/PerceptionHarness.swift`]

一个类 `ScenarioWorld`（`:74–241`）实现了 10 个产品协议，全部从同一份 `WorldState` 读：

| 被模拟的东西 | 协议 | 实现 |
|---|---|---|
| 时钟 | `AmaiClock` | `now()` 与 `monotonicNanoseconds()` 由 harness 每 200 ms 手动推进（`:124–125、464`） |
| 屏幕画面 | `ScreenFrameSource.captureAll` | `SceneRenderer.render` 用 CoreGraphics + CoreText（PingFang SC）真的画出每块屏幕的位图（`:17–71、186–197`）。所以 OCR 是真的在识别图像 |
| 窗口清单 | `WindowListSource.snapshot` | 返回 `RawWindow` 与 `DisplayGeometry`（`:172–183`） |
| 辅助功能 | `WindowAccessibilityReading.capture(of:)` | 直接返回 `AXSnapshot` 节点，不遍历真实 AX 树（`:200–240`） |
| 输入事件 | `EventCounterSource.sample` | 计数每 500 ms 才可见一次，复现 E1 的实测行为（`:128–145`） |
| 空闲时间 | `IdleTimeSource` | `:148–161` |
| 前台应用 | `FrontmostAppSource` | `:167–169` |
| 安全输入 / 锁屏 / 电源 | `SecureInputDetector`、`CaptureBlocker`、`PowerProfileSource` | `:163–165`；电源固定为 `.performance` |

焦点变化由 harness 直接调 `triggers.appActivated`、`triggers.focusedWindowChanged`（`:481–489`），代替产品的 `AppActivationObserver`。

没有被模拟也没有被覆盖的：真实的 ScreenCaptureKit、真实应用的 AX 树、音频、识别积压路径（每批都等 `flushBatches()` 完成再推进时钟，`:438–440`）。

第二种喂入方式 `DirectSession`（`:576–683`）：不经采集器，按场景直接构造 `CaptureBatch` 交给 `ObservationBridge`，OCR 与 AX 视为完美。8 个压力实验里 4 个用它（基线 `result.json` 的 `datasets[].mode`：`crowding`、`crowding-backlog`、`low-info-dwell`、`similar-text` 为 `direct`）。

#### A2.3 Harness 与被测代码的全部接触点（符号级）[已验证]

**感知装配**（`PerceptionHarness.swift:397–444`）
- `RawSpool(root:limits:clock:timeZone:)`、`FrameStore`、`SpoolReader`
- `ScreenCaptureConfiguration.default`、`CaptureTriggerConfiguration(screen:)`
- `ExclusionListPolicy.defaultExcludedBundleIds`、`WindowPrivacyPolicy`
- `ScreenCapturer(configuration:dependencies:)`、`.performTick`、`.flushBatches`、`.setUserPaused`、`.stop`、`.windowCaptureStats`
- `WindowCapture`、`WindowCapture.Extraction(recognizer:accessibility:sink:attachesImages:)`
- `CaptureTriggerLoop(configuration:dependencies:onRequest:)`、`.step`、`.isCaptureInFlight`、`.stats.signals`
- `VisionTextRecognizer`、`DeferredRecognizer.runOnce`（`:513–530`）

**感知与入库之间的缝**：`CaptureBatchSink.receive(CaptureBatch)`。harness 用 `RecordingBatchSink`（`:316–331`）包住正式的 sink，记下每批的窗口面文字。这是全套 Benchmark 里唯一天然的协议边界。

**入库**
- `ObservationBridge(store:origin:)`、`.ingest`、`.statistics`
- `WindowBatchIngest(bridge:options:)`、`.waitUntilIdle`
- `AmaiDatabase(directory:)`（`NewPipeline.swift:25`）

**读中间状态**（`ScenarioRun.swift`、`NewPipeline.swift`）
- `database.observation(id:as:)`（`:268、405、425`）
- `database.perceptionOverview(from:to:budget:as:)`，读结构化字段 `segments[].windows[].excerpts`、`backgroundWindows`、`observationIds`（`:345–377`）
- `database.searchObservations(_:as:)`（`:400`）
- `database.statistics()`、`privacyClassificationStats(since:)`（`:282、310`）
- `database.evidence(of:as:)`、`blockEvidence(id:as:)`（`:429–438`）
- `database.searchActivities`、`searchMemories`、`searchPeople`、`memories(ofPerson:as:)`（`:441–453`，`NewPipeline.swift:67–86`）
- `database.runWrites(runId:as:)`（`NewPipeline.swift:201`）

**写状态（装配用）**
- `database.authorizeCloudEngine`（`NewPipeline.swift:27`）
- `database.syncAssistantGrants`（`QARun.swift:104`）
- 访问矩阵：`setContextPrivacy`、`setBlockPrivacy`、`upsertActivity`、`createMemory`、`setGrant`（`Privacy.swift:247–276`）

**记忆生成**（`NewPipeline.swift:115–214`）
- `GenerationPlanner(configuration:calendar:).nextRun(now:incrementalCursor:dayCloseCursor:ingestedUntil:…)`：harness 自己持有两条游标并注入 `now`
- `MemoryGenerationTask(database:executor:language:timeZone:configuration:).run(_:)`
- `ReadClassification`、`PrivacyClassificationService`、`MemoryEngineClassifierFactory.make`、`KeychainStore()`（`:218–233`）
- `ClaudeCodeExecutor`、`NativeLoopExecutor`、`MLXChatModel`、`InternalMCPRelay.run`
- `AgentTool.observed(by:)`、`ToolCatalog`（`TracingExecutor.swift:42–53`）：为 Benchmark 加的唯一一处产品改动（`Sources/AmaiAgent/AgentTool.swift:144–158`）

**问答**（`QARun.swift:92–136`）
- `AssistantAccess.default`、`MemoryIndex`、`MemoryIndexDatabase`
- `DatabaseMemorySource(database:principal:categories:index:embedder:timeZone:)`
- `AssistantSession(model:memorySource:live:builder:clock:)`，注入固定时钟 `QAFixedClock`
- `ClaudeCodeClient`、`MLXTextChatModel`
- 漏斗的"下游检索"一级读 `QAAnswer.memoryShown`，即助手提示词里的记忆块（`FactTrace.swift:260`）

**其它**
- `RuleTextRedactor().redact`（`Privacy.swift:118`）
- 主数据库目录的文件字节（`Privacy.swift:50–55`）

#### A2.4 迁移到 Go Host 后的评估

前提 [推测]：感知留在 Swift Client，Bridge 之后（脱敏入库、主数据库、记忆生成、助手）进 Go Host。脱敏放在 Client 还是 Host 是未定的设计问题，它决定 `CaptureBatch` 能否原样做线上格式（它带未脱敏文字与图像）。

三档的含义：
- **可直接复用**：评分与驱动都不动。
- **需改造驱动层**：评分不动；取数从"调 Swift 方法"改为"经 Host 协议或读 Host 的 SQLite 文件"。
- **需重写**：度量对象或观测手段本身变了。

| 评价项 | 评估 | 说明 |
|---|---|---|
| Capture | 可直接复用 | 只读 `RecordingBatchSink` 记下的批次，不碰数据库（`Capture.swift`）。前提是 Client 仍是同一份 Swift 感知代码 |
| Recognition（OCR） | 可直接复用 | 同上；渲染样本部分完全在 Client 侧 |
| Recognition（`ax_accuracy`） | 需改造驱动层 | 要读入库后的 AX 文字 |
| Retention | 需改造驱动层 | 把 `RecordingBatchSink` 的 `inner` 换成发往 Host 的客户端；用 Host 的"按 ID 读感知数据（owner 视角）"取回。`dedup_false_drop` 逐行比对，要求 Host 返回 OCR 行与 AX 节点的原文 |
| Accessibility | 需改造驱动层 | Host 的概览接口必须返回**结构化**结果（段、窗口分组、摘录及其 `observationId`、后台窗口），只有渲染文本不够。检索需要 `ObservationQuery` 的 `keywords` / `match=.any` / `limit` 语义一致，并复刻 `SearchTerms` 预分词，否则 Hit@K 会变 |
| Attribution（感知 / 入库 / 概览） | 需改造驱动层 | 同 Retention 与 Accessibility |
| Storage | 需改造驱动层 | 需要 Host 暴露与 `StoreStatistics` 同口径的统计，或 harness 直接读 Host 的数据目录 |
| Privacy：禁止采集 | 可直接复用 | 只看感知输出 |
| Privacy：泄漏 | 需改造驱动层 | 扫描主数据库目录的原始字节，要求 harness 能读 Host 的数据目录（同机运行即可）。多设备下还应加扫 Client 的发送队列与 Host 的传输日志（现无） |
| Privacy：误脱敏 | 取决于脱敏放哪一侧 | 留在 Swift Client：可直接复用。移到 Go：需要 Host 暴露"对一行文字脱敏"的测试入口，或把 235 行做成黄金文件 |
| Privacy：越权访问 | 需改造驱动层，工作量最大 | 需要按主体读的 5 个接口，加上测试专用的写入口（直接设块等级、建活动与记忆、设授权）。这些写入口在产品里没有对外形态 |
| Privacy：分类 | 需重写驱动 | 分类器、提示词、批处理（`PrivacyClassificationWorker`）都在 Swift；数据集是 Swift 代码，要先导出成 JSON |
| Memory（`activity_recall`、`memory_recall`） | 需改造驱动层 | Host 需要一个"对指定时间段运行一次记忆生成，`now` = T"的控制入口与可注入时钟；harness 现在自己调 planner、自己持游标、失败最多重试 1 次后跳过（`NewPipeline.swift:145–163`），这些行为要在 Host 侧复现或由 harness 远程驱动 |
| Memory（`agent_read`） | 需重写 | 依赖 `AgentTool.observed(by:)` 在工具层旁听结果正文。Go Host 要提供等价的调试钩子（仅测试构建开启的工具调用转录） |
| Factuality、Consistency、Attribution（人物等） | 需改造驱动层 | 读活动、记忆（含 retired / merged）、人物、证据链并展开到 block 文字与来源窗口。证据链展开（`ScenarioRun.swift:420–436`）要求 Host 提供 `evidence(of:)` 与 `blockEvidence(id:)` 的等价物 |
| Model | 需改造驱动层 | 读运行记录的 token、步数、工具调用、写入拒绝原因 |
| Latency | 部分重写 | `capture_delay`（场景时间）可复用。`ingest` 现在量的是进程内 `sink.receive` 的耗时，迁移后变成"网络往返 + Host 处理"，定义变了；要保持可比须由 Host 上报服务端处理耗时。`overview`、`search` 同理 |
| Compute、Energy | 需重写，基线不可比 | `ResourceMeter` 量的是 harness 自己的 pid，各阶段靠"同一进程里顺序运行"切开（`docs/benchmark.md:241`）。迁移后要分别量 Client 与 Host 两个进程；Swift 与 Go 的内存、CPU 数字本就不是同一个量 |
| QA | 需改造驱动层 | Host 需要助手问答入口，支持注入时钟与"默认授权"；为保住漏斗的"下游检索"一级，还要返回提示词里的记忆块（`memoryShown`）。"不提供 Amai 上下文"的对照不涉及 Host。Judge 可留在 Swift |

两条可选的取数路线 [推测]：
- **读 SQLite 文件**：若 Go Host 保持同一套 schema（7 个迁移、4 张 FTS 表），harness 可以继续用 Swift 的 `AmaiDatabase` 只读打开 Host 的库来取证据。代价是 `AmaiDatabase.openReadOnly` 要求已应用的迁移集合恰好等于 `migrationNames`（`Sources/AmaiStore/AmaiDatabase.swift:67`，已抽查），而且访问控制、概览、检索这些被测逻辑会变成 Swift 的实现而不是 Go 的，**测不到 Go 的读路径**。只适合 Retention、Storage、泄漏扫描、证据链这类"看落盘内容"的项。
- **走协议**：Accessibility、越权访问、QA 必须走 Host 的对外接口，否则测的不是 Go 代码。

### A3. 信息漏斗的十级 [已验证，`Common/FactTrace.swift:131–281`]

每个事实一条 `FactTrace`；每级给出 `applicable` 与 `present`（没运行为 nil）。

| 级 | 判定 | 中间状态从哪里读 |
|---|---|---|
| 1 原始环境 | 场景里有来源行出现（`sightings` 非空） | `ScenarioTimeline.sightings`，纯场景数据 |
| 2 感知输出 | 来源行（编辑距离 ≤ 行长 10%，数字必须原样）出现在某个窗口面的 OCR 行或 AX 节点里 | `RecordingBatchSink.records`（harness 在 sink 处记下的 `SurfaceRecord`），`:162–184` |
| 3 Bridge 入库 | 主库里某条感知数据的文字含来源行 | `database.observation(id:as: .owner)`，逐个 surface 的 UUID 取（`ScenarioRun.swift:266–276`） |
| 4 概览直接可见 | 概览摘录里有它 | `perceptionOverview` 的结构化摘录；按 20 分钟一段取样，另取整个场景一次 |
| 5 概览及工具可达 | 直接可见，或概览列出了含它的感知数据 ID（含短 ID 前缀匹配，`:213–216`） | 同上的 `listedObservations` |
| 6 Agent 实际读取 | 读类工具（`get_perception_overview`、`get_observation`、`search_observations`）的返回正文里有它 | `ToolCallLog`，经 `AgentTool.observed(by:)` 旁听 |
| 7 活动记录 | 某条 agent 写的活动的标题或摘要满足要点匹配，且时间相差不超过 30 分钟 | `searchActivities(as: .owner)`，只取 `origin` 以 `agent:` 开头的 |
| 8 长期记忆 | 某条有效记忆满足要点匹配 | `searchMemories(as: .owner)` |
| 9 下游检索 | 助手提示词的记忆块里有它 | `QAAnswer.memoryShown` |
| 10 问答结果 | Judge 判为正确 | `QAJudgment.verdict` |

每个事实另记"第一处缺口"与"最终丢失"（`:95–109`）。概览不直接可见不算缺口。

### A4. 结果格式、compare / check、基线

#### A4.1 `result.json`（schema `amai-bench/2`）[已验证，`Common/BenchResult.swift:79–115`]

顶层字段：`schema`、`runId`、`label`、`startedAt`、`finishedAt`、`gitCommit`、`gitDirty`、`machine`、`repeats`、`options`（字符串字典）、`datasets[]`（id、kind、path、sha256、title、facts、mode）、`catalog[]`（随结果存档的全部 `MetricSpec`）、`measurements[]`、`funnels[]`、`confusions[]`、`stress[]`、`failures[]`、`gates[]`、`resources[]`、`notes[]`、`errors[]?`、`perRepeat[][]?`、`details[]`、`comparison?`。

`Measurement`（`MetricContract.swift:78–105`）：`metric`、`variant`、`status`（measured / notMeasured / notApplicable / failed）、`value`、`numerator`、`denominator`、`n`、`interval`、`distribution`、`breakdowns[]`、`datasets[]`、`groundTruth`、`conditions`、`samples`、`sd`、`unit`、`note`。对齐键是 `metric[variant]`。

`baseline.json` 只是一个指针，三个字段：`note`、`path`、`runId`。当前指向 `eval/benchmark/results/20261213-231447-baseline-0.3.0-r3`。

这套格式是纯 JSON，与语言无关。**`compare` 与 `check` 只读两份 `result.json`**（`Compare.swift:25、107`），所以 Go 侧或任何新 harness 只要写出同样的 `result.json`，现有的对比与回归判定可以原样使用。[已验证代码；"可原样使用"是推测]

#### A4.2 compare 的判定 [已验证，`Compare.swift:25–86`]

按顺序判，命中即停：
1. 一边没有这项测量或没有数值 → `missing`。
2. 指标的 `definition`、`formula` 或 `unit` 不同 → `notComparable`。
3. Ground Truth 来源不同 → `notComparable`。
4. 数据集集合不同，或任一数据集的 sha256 不同 → `notComparable`。
5. `conditions` 字符串不同 → `notComparable`。
6. 方向为 `info` → `info`。
7. 阈值：比例、百分点、分数类差 ≥ 0.02；其余相对差 ≥ 10%（基线为 0 时任何非零都算）。达到则按方向判 `improved` / `regressed`，否则 `unchanged`。
8. 噪声提示（只加备注，不改结论）：两边 95% 区间重叠，或差值小于新运行重复标准差的 2 倍。
9. 硬性条件：违规数增加一定是 `regressed`。

#### A4.3 check 的判定 [已验证，`Compare.swift:107–155`]

- 退出码：0 通过；4 有变差或硬性条件不通过；5 无变差但不完整。
- "必要的测量" = 基线里有数值、评价项在本次选中范围内、数据集在本次选中场景内。
- 不完整的情形：运行错误；必要的测量缺失、失败、无数值或 `notComparable`；`finishedAt` 为空；完成的重复次数少于 `repeats`；重复运行时必要测量在任何一次里缺失（压力数据集除外）；选了 Privacy 而硬性条件 `passed == nil`。

#### A4.4 重复运行与合并 [已验证，`Bench.swift:134–188`]

- `--repeat N`；压力实验只在第 1 次跑（基线 `perRepeat` 三次的条数是 138、124、124）。
- 任一次失败 → 合并结果失败。有几次缺值 → 用其余几次求均值并注明。
- 硬性条件任一次没测到 → 合并结果为未测。
- 区间为 均值 ± 1.96·标准误；分组统计把各次分子分母相加。

#### A4.5 负载敏感性

- `docs/benchmark.md:283`：运行时最好暂停日常运行的 Amai，它的文字识别会与评测争用。
- 用户自动记忆 `amai-benchmark-v2.md`：并行构建或测试时 OCR 失败或被推迟，后台窗口可达率曾跌到 0；基线要在空闲机器上跑。
- 代码侧的防护只有一条 note（`ScenarioRun.swift:277–281`），**不会让 `check` 判为不完整**。[已验证]

#### A4.6 基线数值概览 [已验证，脚本汇总 `result.json`]

基线元数据：代码 `fe59156a33b8`、`gitDirty: true`、Apple M5 Pro 48 GB、`repeats: 3`、138 条测量（135 条有值，3 条 N/A：GPU 时间、AX 读取耗时、推理费用）、无运行错误、三项硬性条件全部通过。

| 层 | 量级 |
|---|---|
| 采集 | 长状态 55/55；信息覆盖 24/25；短暂状态 1/2；压力实验短暂信息 58/120 |
| 识别 | CER 1.2%，整行准确率 64.6%，AX 准确率 24/24 |
| 入库 | 保留 24/24；去重误删 0/696；误脱敏 9/691（1.3%） |
| 可达性 | 20 分钟一段：直接 22/22。整场一次：直接 19/22、一跳 21/22。Hit@1/5/10 = 58% / 83% / 100%；Recall@10 = 87%；Precision@5 = 43% |
| 记忆生成 | Agent 读取 22/22；活动召回 21/22；记忆召回 14.3/16；事实准确率 96%；证据关联 81%；更新 2/2 |
| 隐私分类 | 准确率 86.2%，低估 2.8%，敏感判为可开放 4/80 |
| 问答 | 正确率 10/13；无上下文 0/13；错误拒答 21%；回答幻觉 1/15 |
| 资源（每小时屏幕活动） | 感知 + 入库 CPU 108 秒、峰值内存 264 MB；主库目录增长 5.4 MB；识别约 100 ms、入库 1.3 ms、概览 2.9 ms、检索 3.6 ms；采集延迟 4.8 秒 |
| 模型 | 输入 66 万 token、缓存命中 94%、35 次调用、47 次工具调用、写入被拒 8% |

样本量很小：25 个事实、13 道可回答题、2 个更新。多数比例的区间很宽（`docs/benchmark.md:237` 自己写明 15/15 的区间是 80%–100%）。它适合发现大的退化，不适合分辨几个百分点的差别。

### A5. 数据集 [已验证]

| 数据集 | 位置 | 规模 | 形态 |
|---|---|---|---|
| `workday` | `eval/benchmark/datasets/synthetic/workday.json`（85 KB） | 2 块屏幕、12 个窗口、89 个事件、19 个事实、8 个反例、12 道题、3 个 canary | 纯 JSON |
| `update-3day` | 同目录（11 KB） | 4 个窗口、33 个事件、6 个事实、2 个更新、3 道题 | 纯 JSON |
| `redaction-benign` | 同目录（23 KB） | 235 行 | 纯 JSON |
| `legacy/ocr-samples.json` 等 4 个 | `synthetic/legacy/` | 8 个 OCR 样本等 | 纯 JSON |
| 压力实验 ×8 | `datasets/stress/*.json`（各约 0.5 KB） | 只有参数：变量名、各档取值、模式、参数 | **JSON 只是参数；场景由 Swift 代码生成**（`Common/StressSuite.swift` 的 `crowding`、`accessibilityImbalance`、`switching`、`transient`、`lowInformationDwell`、`background`、`similarText`） |
| E11 隐私开发集 | `Sources/AmaiPrivacyEval/PrivacyClassDataset.swift`（712 行） | 60 个窗口、383 个条目 | **Swift 代码**，结果里 `sha256` 为空串（`Privacy.swift:183`） |
| 访问矩阵 | `Correctness/Privacy.swift:226–288` | 18 条内容 × 8 个主体 | **Swift 代码**，`sha256` 为空串 |
| `memory17`（可选） | `eval/memory/{scenarios,heldout}.json` | 17 个场景 | JSON，但经 `NewMemorySuite`（Legacy 目录）转成屏幕文字 |
| real-world | `datasets/real-world/` | 空，只有 README | — |

与 Swift 的耦合：
- 场景格式 `Scenario` 是 Codable 结构（`Common/Scenario.swift`），JSON 本身语言无关。但从场景推导 Ground Truth 的逻辑（`WorldState`、`ScenarioTimeline.sightings` / `states`、窗口遮挡与可见比例、行的布局）全在 Swift 里，Go 侧不重写就无法独立得出同样的标准答案。
- 压力场景、E11、访问矩阵没有可移植的数据文件。两者的 `sha256` 为空，意味着 compare 的"数据集摘要变了即不可比"保护对它们不起作用：改了 Swift 里的数据集，compare 察觉不到。[已验证 `Compare.swift:52` 的比较逻辑；结论是推出的]

### A6. 覆盖度评估

| 能力 | 结论 | 依据与缺口 |
|---|---|---|
| 感知质量 | 部分 | 正式的触发、调度、窗口级采集、变化检测、Apple Vision 都被驱动。未覆盖：真实 ScreenCaptureKit、真实 AX 树、识别积压、音频、真实屏幕的视觉复杂度（`docs/benchmark.md:377–381`） |
| 活动记录质量 | 部分 | 活动召回、应用归属、时间误差、证据关联有数。没有活动切分粒度、时长准确性的指标（E15 的指标没有迁入，`docs/benchmark.md:333` 只映射到 Model / Latency） |
| 记忆生成质量 | 部分 | 召回、事实准确率、幻觉下界、反例、更新一致性都有。样本量 16 个应进记忆的事实、2 个更新；评分是要点组规则近似；判断类 GT 是 Coding Agent 写的，未经用户复核 |
| 检索质量 | 部分 | 屏幕记录全文检索有 Hit@K、Recall@K、Precision@K（12 道题）。**记忆与活动的检索没有独立指标**，只经问答间接体现；向量检索没有（`embedder: nil`，`QARun.swift:112`）；nDCG 等只在 Legacy |
| 隐私分类 | 部分 | 有准确率与低估率，但标签是模型生成、未经人工盲标，标为"待复核" |
| 访问控制 | 能直接验证（单机） | 224 个组合的访问矩阵，硬性条件。只覆盖 5 个读接口，不含 MCP 协议层、不含写路径 |
| 凭据脱敏与禁采 | 能直接验证（单机） | canary × 产物 × 落盘字节。图像里的内容不在文字比对范围（`Privacy.swift:71、112`） |
| 性能与资源 | 部分 | CPU、内存、能耗、存储、各段耗时、token 都有。量的是合成工作量、含 harness 画图开销；GPU 与费用为 N/A；不是长时间运行的读数 |

**完全没有覆盖的方面** [已验证：全部代码里没有相应的场景、指标或接口；`Scenario` 没有设备维度]

- 多设备：场景只有一台机器；`BenchDataset`、`Measurement` 没有设备字段。
- 网络与协议：没有进程边界，没有序列化往返、丢包、乱序、延迟。
- 同步、断线重连、离线积压后补传。
- 幂等与重复投递：Benchmark 不测。Store 层有单元测试 `writingTheSameBatchTwiceIsIdempotent`（[子代理]），但不是跨进程的。
- Host 崩溃恢复：Benchmark 每个场景用全新的临时库，一次跑完即删。
- 协议兼容（新旧 Client 对新旧 Host）、schema 迁移：不测。
- 鉴权：访问矩阵测的是进程内传入的 `AccessPrincipal`，不是"调用方是谁"的认证。
- 多设备重复内容：去重只测单机内的按内容去重。
- 时钟偏移：所有时间戳来自同一个模拟时钟。
- 长时间运行、存储增长曲线、保留期限到期。
- 音频。

### A7. Legacy 套件与 v0.2.1 基线的地位 [已验证]

- 代码在 `Sources/AmaiBenchmark/Legacy/`（15 个文件），入口 `amai-bench legacy run|compare|report`（`Sources/AmaiBenchmarkCLI/main.swift:8–18、61`），结果格式 `amai-bench/1`，写到 `eval/benchmark/runs/`。
- 它含两条管线：`--pipeline legacy`（v0.2.1：整屏截图 → 视觉模型抽取 → Markdown 整理，依赖已不被 App 链接的 `AmaiExtraction`）与 `--pipeline new`（重构期间的对照）。
- `eval/benchmark/runs/` 下 18 个目录。v0.2.1 的基线是 `20261122-154453-full-v0.2.1`（代码 `76f199cb08ba`，`gitDirty: true`）。注意 `docs/benchmark.md:308` 写"20 次历史运行"，目录里实际是 18 个。
- 地位：只作对照基线保留（`docs/benchmark.md:306`）。`Bench.load` 遇到非 `amai-bench/2` 的文件直接报错并指向 legacy 子命令（`Bench.swift:278–280`），所以**新旧两套结果不能用新的 `compare` / `check` 互比**。
- 新版仍依赖 Legacy 的几处：`BenchmarkRunner.gitState()` / `machine()`（`Bench.swift:36、40`）、`BenchmarkFiles`、`SyntheticScreen`、`NewMemorySuite`（`memory17` 用）、`AnchorScoring`。Legacy 目录不能整体删除。
- 第一版 v2 基线 `20261213-211010-baseline-0.3.0` 也保留，但检索、事实准确率、证据关联、问答四类与当前基线不可比（`docs/benchmark.md:344`）。

对迁移的含义 [推测]：v0.2.1 的数字与 Go 迁移无关，可以不管。Legacy 代码随 Swift Host 的退场会一起失去运行能力，这不构成损失，但要先把新版对它的 5 处依赖搬出来。

---

## B. 测试体系

本节主要来自子代理，我抽查了 schema 与升级钩子两处。

### B8. 测试 target

**总览** [子代理]
- 全部是 swift-testing（142 个文件 `import Testing`，没有 XCTest）。按 `@Test` 计 1582 个声明；大量参数化，实际用例更多。
- 146 个文件用 `@testable import`，普遍白盒。
- 没有 CI（无 `.github/workflows`）；`scripts/release.sh` 不跑 `swift test`。
- 环境变量开关控制默认跳过的测试：`AMAI_MLX_INTEGRATION`、`AMAI_PERF`、`AMAI_UI_SNAPSHOTS`、`AMAI_LIVE_SELECTION`、`AMAI_CLAUDE_CODE_TEST`。

**各 target**（测试数为 grep 计数，我与子代理的数一致）

| Target | 测试数 | 主题 | 归类 |
|---|---|---|---|
| AmaiStoreTests | 276 | schema、去重、FTS、访问矩阵、擦除、保留、派生数据生命周期、人物、概览分段与预算、图像存储、v7 迁移 | 语义是规格，载体是 GRDB |
| AmaiMemoryTests | 234 | 旧 Markdown 记忆层、页面模型、AppKit / SwiftUI 渲染 | 多为 legacy 或 UI |
| AmaiPerceptionTests | 216 | 调度、触发、窗口清单、窗口隐私、AX 快照、帧存储、原始缓冲、暂停竞态 | 归 Client，不归 Host |
| AmaiMemoryAgentTests | 147 | 写入校验、访问与隐私、生成调度、planner、兜底时间线、人物工具、短 ID | 规格型（工具调用 JSON 进，结果或拒绝码出） |
| AmaiBridgeTests | 122 | 脱敏入库、L4、游标续跑、窗口级管线、图像遮挡 | 文本部分是规格；图像部分依赖 CoreGraphics |
| AmaiAgentTests | 100 | 工具 schema、结果封装、运行宿主预算、执行器契约 | 规格型 |
| AmaiMemoryMigrationTests | 61 | Markdown 导入导出、往返校验、归档 | 规格型，适合黄金文件 |
| AmaiCoreTests | 59 | 凭据脱敏规则、出站闸门、契约 JSON 往返、版本比较 | 规格型（画面指纹除外） |
| AmaiExtractionTests | 55 | 旧抽取层 | legacy |
| AmaiBenchmarkTests | 54 | Wilson 区间、分位数、对比与回归、管线对照 | 统计部分是规格 |
| AmaiUpgradeTests | 46 | 安装状态、升级迁移的成功 / 回滚 / 中断恢复 | 状态机规格 |
| AmaiPrivacyTests | 41 | 只升不降、L4 不进分类器、按需分类、提示与解析 | 规格型 |
| AmaiAssistantTests | 40 | 脚本化模型的助手、助手隐私、主库记忆来源 | 规格型 |
| AmaiCloudTests | 40 | HTTP 请求与 SSE 解析、订阅、Keychain | HTTP 契约是规格；Keychain 强耦合 |
| AmaiInferenceTests | 32 | 思考过滤、推理闸门、MLX 集成（默认跳过） | 强耦合 |
| AmaiMCPTests | 27 | MCP 服务器、敌意输入、按需分类 | 规格型 |
| AmaiQAEvalTests | 22 | 问答评测与检索指标定义 | 指标规格 |
| AmaiAgentMCPTests | 10 | Claude Code 执行器、内部 MCP 入口、串行传输 | 进程与协议行为 |

**最值得翻译成 Go 表驱动或跨语言黄金文件的规格** [子代理，给出的测试名我没有逐个打开核对]
- 脱敏规则：`Tests/AmaiCoreTests/SecretRedactorTests.swift`、`RedactionCoverageTests`。输入输出都是字符串。
- L4 与 fail-closed：`Tests/AmaiBridgeTests/BridgeTests.swift:121–217`。
- 去重与幂等：`StoreTests` 的 `identicalContentIsStoredOnceButEveryEventIsKept`、`writingTheSameBatchTwiceIsIdempotent`。
- 访问矩阵：`StoreTests`、`DerivedAccessTests`、`AssistantAccessTests`。
- 等级继承与只升不降：`DerivedPrivacyTests`、`ModelClassificationTests`。
- 保留、擦除、墓碑：`StoreTests`、`DerivedLifecycleTests`。
- FTS 语义：`StoreTests.findsChineseJapaneseAndEnglish` 等；分词在入库前由 `AmaiCore/SearchTerms.swift` 完成。
- 写入校验与拒绝码：`MemoryWriteTests`、`ProtectionAndInjectionTests`、`AccessAndPrivacyTests`。
- 调度：`GenerationPlannerTests`（纯函数）。
- MCP：`AmaiMCPServerTests.stdioSubprocess` 以子进程启动 `amai-mcp` 走 stdio，是现成的黑盒测试。
- 执行器契约：`Tests/AmaiAgentTests/ExecutorContract.swift` 用同一套契约跑多个执行器。

**与 Swift / GRDB / 平台强耦合的** [子代理]
- Apple 平台：真机感知测试、HEVC 帧存储、CoreGraphics / ImageIO 图像测试、AppKit / SwiftUI 渲染、Keychain、MLX。
- Swift 并发：`AgentRunHostTests.concurrentInvocationsAreSerialized`、`PauseRaceTests`。不变量可留，测试要重写。
- GRDB：迁移名存在 GRDB 的迁移表里；`openReadOnly` 要求集合完全相等（`Sources/AmaiStore/AmaiDatabase.swift:67`，已抽查）。

**黄金文件与 fixtures** [子代理]
- `Tests/` 下没有 Fixtures / Resources / Golden 目录，没有非 `.swift` 文件；`Package.swift` 的测试 target 没有 `resources:` 声明。
- 测试经 `#filePath` 回溯到仓库根读外部数据：`samples/memory-preview{,-en,-ja}`、`samples/timeline-preview{,-en,-ja}`（v0.2.1 格式的合成数据）、`eval/memory/scenarios.json`、`eval/benchmark/datasets/...`、`eval/experiments/E11-privacy-classifier/labeling/test-set.csv`。
- **没有任何"期望输出"的黄金文件**，期望值全部内联在测试代码里。也没有旧版数据库的快照文件。

**Schema 与迁移测试**
- 当前 v7，迁移名见 `AmaiDatabase.swift:139`（已抽查）。schema 是原始 SQL 字符串，没有自定义 SQLite 函数、collation 或 tokenizer。[子代理] 这对 Go 侧复用同一套 DDL 有利。
- 迁移测试用内部初始化器建到旧版本，再用原始 SQL 摆出旧状态（`Tests/AmaiStoreTests/P6RecheckMigrationTests.swift`）。[子代理]

**恢复类测试** [子代理；`HookPoint` 定义已抽查，`Sources/AmaiUpgrade/UpgradeMigration.swift:206–214`]
- 自动化测试里**没有真的杀进程**。全部是进程内故障注入或摆出半完成状态。
- 升级迁移：`HookPoint` 有 `before(Step)`、`after(Step)`、`importWrite(Int)`、`markerWritten`、`rollback(Stage)`。测试用 `failing(at:)` 抛普通错误，用 `crashing(at:)` 抛 `SimulatedCrash`（产品代码遇到它不撤销、不更新日志、只关连接），再调 `recoverInterrupted` 模拟下次启动。覆盖 15 个失败点与 18 个崩溃点，各乘以"有无既有数据库"。
- 逐写入中断：`MemoryImportTests.resume` 在第 1…N 次写入前各中断一次，重跑后与未中断的状态逐一比较。
- 半完成状态：图像的无主文件与临时文件、`closeInterruptedRuns`、Bridge 的游标续跑、索引损坏后重建。
- 真杀进程只存在于手工流程：`scripts/verify-instance.sh fixture <home> large` 生成 400 天数据让迁移跑得够久，途中人工杀进程（`docs/release.md:66`）。

### B9. 验证工具 [子代理]

**`amai-store`（`Sources/AmaiStoreCLI/`）**
- 通用参数 `--store <目录>`。全部子命令直接 import Swift 模块。
- `soak --root <隔离目录>`：用真实屏幕跑 `PerceptionCoordinator` → Bridge → 新库，打印 CPU、OCR 分位数、去重率、L4 块数、内存峰值、完整性问题。**没有通过 / 失败断言**，靠人读。
- `ingest --store <目录>`：拒写默认库，原始缓冲只读；打印数量、去重率、各主体可见数量。同样只打印。
- 其余：只读查询（`stats`、`search`、`get`、`overview`、`runs`）、授权（`grant`、`revoke`）、一次性实验（`fts-eval`、`privacy-eval`、`privacy-class-eval`、`mcp-coverage-eval`）、迁移演练（`memory-migrate-dry-run`、`memory-switch plan|execute|rollback`）、`schema-rollback people`。

**隔离实例的三套机制**
1. 变体包（`scripts/verify-instance.sh`）：把包复制到 `.build/verify/Amai.app`，改 bundle id 为 `com.amai.app.verify` 并重签名，使偏好设置、TCC 授权、钥匙串前缀都与正式实例分开；用 `CFFIXED_USER_HOME=<替身主目录>` 启动使数据目录分开。`state` 子命令用 `sqlite3 -readonly` 直接查各表行数。
2. 应用内验证参数（`Sources/Amai/VerifyRun.swift`）：只在变体包里生效。`--verify-report <目录>` 写 `report.txt`（`key=value` 行）并截窗后退出；另有 `--verify-migrate` 等。
3. 预览模式（`--memory-preview <目录>`）：独立主库加合成数据，不读写配置与钥匙串，不采集。

**`scripts/verify-bundle.sh`**：检查版本、架构、资源、签名；并用 Python 子进程对 `amai-mcp` 做 JSON-RPC 握手，断言 serverInfo 版本、5 个工具名的顺序、关闭状态下的错误文案。

**哪些可沿用于 Host–Client 集成验证**

| 机制 | 可否沿用 | 条件 |
|---|---|---|
| MCP stdio 握手脚本、`stdioSubprocess` 测试模式 | 可以 | Go Host 保持同样的 CLI 参数、工具名与错误文案 [推测] |
| `sqlite3 -readonly` 的行数断言 | 可以 | 表名不变 |
| `report.txt` 的 `key=value` 契约 | 可以 | Go Host 输出同格式 |
| 替身主目录 + 合成 fixture（`samples/*`） | 可以 | fixture 是语言无关的文件 |
| "只打印数量、不打印内容"的输出约定 | 可以 | — |
| `amai-store` 的全部子命令、`VerifyRun`、预览 tour | 不可以 | 直接 import Swift 模块或依赖 `AppModel` |
| bundle id / TCC / 钥匙串隔离 | 只对 macOS Client 有意义 | Go Host 需要自己的显式数据目录参数；`CFFIXED_USER_HOME` 对 Go 进程不适用 [推测] |

### B9.1 三个评测模块 [子代理]

| 模块 | 入口 | 数据 | 模型 |
|---|---|---|---|
| `AmaiMemoryEval`（单文件 430 行） | `amai-memory eval`；被 Benchmark 的 Legacy 与 `memory17` 使用 | `eval/memory/scenarios.json`、`heldout.json` | 生成需要；评分不需要 |
| `AmaiQAEval`（9 个文件，约 2989 行） | `amai-memory qa-eval prepare|generate|run|judge|report`；Benchmark 的 QA 用它的 `QARunner`、`QAJudge` | 真实记忆的只读副本，或合成题目 | 出题、作答、Judge 都需要 |
| `AmaiPrivacyEval` | `amai-store privacy-class-eval`、`amai-agent privacy-class-eval`；Benchmark 的 Privacy | 代码内数据集 + E11 的 `test-set.csv` | 规则基线不需要，其余需要 |

三者都没有独立 CLI target，App 不链接。`eval/experiments/` 有 15 个目录（E1–E5、E7、E9–E17；没有 E6、E8）。

---

## C. 历史

本节来自子代理对 `docs/refactor-plan.md`（下称 RP）、`docs/roadmap.md`（RM）、`docs/architecture.md`（ARCH）、ADR 0013–0018 与 git log 的通读。我抽查了 schema 与 daemon 两处原文，并核对了提交日期分布。

### C10. 2026-11 重构（P1–P6）

**先说一个影响取证的事实** [已验证，`git log`]：203 个提交里，2026-11-28 一天有 38 个，2026-12-06 有 43 个。P1–P6 的代码按模块而不是按阶段提交，**阶段在 git 里不可分辨**，阶段历史只存在于 RP §13。下表的"关键提交"是模块级的。

#### C10.1 已解决 [子代理]

| 问题（RP 行号） | 决策 / ADR | 阶段 | 关键提交 |
|---|---|---|---|
| 帧只活 72 小时，文字能否留下取决于抽取成功（RP:19） | ADR-0013：主干不含模型 | P1 | `c1b07df`、`307a948` |
| 每窗最多 15 帧 OCR、截断、细节丢失（RP:20–21） | 文本不为 LLM 截断；Agent 直接检索感知数据 | P1、P4、P5 | `c1b07df`、`d4c558a` |
| 固定轮询、10 秒定时、无事件通道（RP:22–23、29、33） | 零权限事件计数器轮询 | P2 | `5544a5b` |
| 无窗口级信息、不读 AX、OCR 无坐标（RP:30–32） | 窗口级采集、AX、OCR 契约加坐标 | P1、P2 | `232b4e5`、`5544a5b` |
| 去重只是提示（RP:34） | 感知侧变化检测与 Bridge 内容去重分开 | P1、P2 | `307a948`、`c1b07df`、`905909c` |
| 视频分段无法按帧删除（RP:35） | 单张 HEIC + 同屏去重（E4） | P3 | `c1b07df` |
| 线性扫描检索、无保留策略（RP:41–42） | FTS5 预分词（E10）；文本与图像分别设期限 | P1 | `c1b07df` |
| 溯源只到日期、条目无 ID（RP:43） | `link` 表、稳定 ID、来源失效状态 | P4 | `c1b07df`、`d4c558a` |
| Markdown 已非真相（RP:44） | ADR-0014；2026-11-28 14:33 切换（RP:1614） | P4、P6 | `d738ac4`、`1a2a166`、`2c6294d`、`6cffa46` |
| 脱敏分散四处、助手记忆块不经脱敏（RP:50、53） | `EgressGate`、`GatedChatModel` | P3 | `232b4e5` |
| 排除只到应用级（RP:52） | 窗口级排除、无痕窗口识别 | P2 | `5544a5b` |
| 隐私只有分区开关 | ADR-0015（L0–L4，存储层强制）、ADR-0018 | P1 起多次修订 | `232b4e5`、`43eb5f1`、`98ab086`、`e9ae5d0` |
| 仓库无工具调用循环（RP:60） | `AgentExecutor`、原生循环、Claude Code 适配 | P5 | `b06c51d`、`d4c558a` |
| 本地 KV cache 带工具时不复用（RP:62） | 带工具请求走前缀缓存 | v0.3.0 收尾 | `2baac5e` |
| 本地模型质量差（RP:64） | 统一记忆模型（E14、E17） | P5、P6 | `e46078d`、`f898c36`、`9fc30e8`、`22a5181` |
| 无性能 / 资源评测（RP:73） | `amai-bench`，后重设计为 v2 | P5、12-13 | `717ec56`、`aa0dfa6` |
| 两套管线并存 | ADR-0017：单一架构 + 应用内迁移 | v0.3.0 | `21e7e3f`、`9c18d30`、`60a9c69`、`ad0e093` |

#### C10.2 文档明确记为未解决或推迟 [子代理；daemon 两行已抽查]

| 事项 | 位置 |
|---|---|
| 音频采集（M5）未开始 | RM:252–260；ARCH:412、417 |
| 独立采集 daemon | ARCH:350、419，原文"作为单独的架构决策处理" |
| 跨设备同步、移动端、Windows | `docs/product.md:93`；ARCH:404；AGENTS.md §11 |
| 应用层数据库加密 | RP:625；ADR-0014 |
| 遗忘、整合、分类算法定稿 | RP:603；`MemoryPolicy` 阈值无评测依据（RP:1168） |
| 向量 | 只作可重建缓存（RP:196）；主库 FTS 未接入 QA 报告（RP:1463） |
| 图像脱敏无法保证 | 合成画面约 6% 完整凭据漏遮（RP:987） |
| 原始缓冲仍存未脱敏帧 72 小时 | RP:818、1847–1850 |
| 本地 L0–L3 分类器未选定 | 敏感漏判 21–32%（RP:1500–1530） |
| VLM 视觉补充（E6）、完整 Runtime 对照（E8） | 未做 |
| 只升不降的等级复核机制 | ADR-0018 "这次没有做" |
| 人工 GT、真实场景数据集、公证 | RM:285、321、327–328 |
| 8 小时长跑、7 天报告、"连续一周真实使用"验收 | RM:53、268；RP:654。未见达成记录 |

#### C10.3 文档未提、从代码看出仍存在的 [子代理]

- **`AppModel` 变得更大**：评审时 1071 行（RP:70），现在 `Sources/Amai/AppModel.swift` 1631 行。
- **配置损坏后被默认值覆盖**：`ConfigStore.swift:159` 仍是回退默认值；是否已修没有确认。
- **多处阈值写着"初值，待评测"**：`MemoryPolicy.swift`、`MemoryGenerationTask.swift:115`。
- **单进程假设**：
  - `InferenceGate.shared` 是进程内全局闸门（`Sources/AmaiInference/InferenceGate.swift:16`）。
  - `CaptureBatchSink` 是进程内协议直调，抛错不重试、不缓存（`Sources/AmaiCore/CaptureBatch.swift`）。
  - 未脱敏批次只在内存有界队列里，退出即丢（RP:1238）。
  - 全局状态用 `cursor` 表的单行表示：真相标记 `memory.truth.database`、游标 `memory-generation.incremental`。
  - 调度依赖本机睡眠时钟（RP:1881）。
- **已经出现过的跨进程摩擦**：`amai-mcp` 与 App 同写一个 WAL 库（`Sources/AmaiMCP/AmaiMCPServer.swift:330`）；旁路进程刷新令牌使 App 的令牌失效（RP:1526）；不同进程可能重复分类（RP:1528）；旧版 `amai-mcp` 遇到 schema 变化即判库不可用。

### C11. 进程拆分 / 跨设备 / 多平台的既有讨论

**结论：进程拆分与跨设备从未有过 ADR。** 文档里只有"单进程"现状、"独立采集 daemon 作为后续方向"和"跨设备同步明确不做"。

| 主题 | 位置 | 结论 |
|---|---|---|
| 进程模型 | ARCH:344–350 | 单进程菜单栏应用，例外是两个短命进程 |
| daemon | ARCH:350、419（已抽查） | 只列为不承诺的后续方向 |
| `amai-mcp` | ARCH:408；ADR-0008 | 已是独立进程，由外部 Agent 以 stdio 启动，**不与 App 通信，靠共享 SQLite 文件**。HTTP / SSE 传输在 ADR-0008 中被否决 |
| `AmaiAgentRelay` | `Sources/AmaiAgentRelay/main.swift` | 不是网络中继，是 stdio ⇄ Unix 套接字的字节转发：Claude Code 启动它，它连回 App 进程里的 `InternalMCPEndpoint`（私有目录 + 一次性令牌） |
| XPC、LaunchAgent、helper | 全仓 grep | 无命中 |
| 跨设备同步 | `docs/product.md:93` | MVP 明确不做 |
| 跨平台核心 | ADR-0002:63、67 | "Rust 核心 + Swift 壳"被否决（理由：双语言 FFI、MVP 不需要跨平台）；Python 后台进程也被否决。**Go Host 方案与这条既有决定方向相反，需要一份新 ADR 明确取代** |
| iOS | `Package.swift:12`；ADR-0014 | 包声明 iOS 18，只有 `AmaiCore`、`AmaiMemory` 可供 iOS |

**iOS PoC（`Apps/AmaiIOSPoC/`）** [子代理]
- 唯一提交 `dbbb059`（2026-11-22）；`docs/references/ios-screen-capture.md` 写明"实机测量尚未进行，不构成架构决策"。
- 两条采集路径：ReplayKit 广播扩展（独立进程，约 50 MB 内存上限）与 ScreenCaptureKit。两者都要用户每次手动开始。
- 下游走旧架构（OCR → 脱敏 → Markdown），不经主数据库。
- 工作区有未提交的改动（`FrameSource`、模拟帧源、`MockRun`、`UITests/DeviceRounds.swift`）。

**主数据库 schema 与多设备合并** [子代理；`AUTOINCREMENT`、`link.to_id` 注释、无设备列已抽查]
- **没有任何设备或来源标识列。** `capture.origin` 只区分管线来源；`display_id`、`window_id` 是本机运行时编号。
- `capture.id` 是 UUIDv7，`observation.id` 是随机 UUID，`activity.id`、`person.id` 是 UUID：可直接合并。
- `block.id` 是 `INTEGER PRIMARY KEY AUTOINCREMENT`（`AmaiDatabase.swift:185`）；`context`、`content` 也是本机整数。
- **`link.to_id` 直接存十进制的 `block.id`**（`AmaiDatabase.swift:408` 的注释），证据标识 `b:123` 还进了提示词与导出。这是多设备合并时最硬的耦合：如果每台设备各有一个库再合并，必须重映射；如果只有 Host 一个库、Client 只上报批次，则不存在这个问题。
- 短 ID 是"整表唯一最短前缀"（RP:1888）；Benchmark 的可达性判定依赖前缀匹配（`FactTrace.swift:215`）。

### C12. 值得沿用的做法与踩过的坑 [子代理]

**值得沿用**

| 做法 | 证据 | 当时发现或避免了什么 |
|---|---|---|
| 先评审再定方案；决策表区分"已定 / 由实验决定" | RP §1、§7 | 冲突由新 ADR 逐条取代，不默默推翻（RP:590–603） |
| 每阶段可独立合并与回退，带验收列 | RP:645–654、§13 | 日志如实标注"只编译检查，未在运行实例验证" |
| 新存储先由旧采集供数（P1 不碰采集路径） | RP:649、668；`LegacySpoolFeeder` | 用最低风险兑现核心原则。**对 Go 迁移的对应做法：先让现有 Swift 感知把批次同时发给 Go Host** |
| 影子运行 | `amai-agent shadow` 拒绝正式目录；RP:1219、1298–1327 | 发现草稿被当成回复、Slack 被忽略等 |
| 四阶段切换：隔离验证 → 影子 → 副本演练 → 切换，每阶段有回滚表 | RP §9.1（700–739） | 副本演练发现导出器写出 0 字节文件 |
| 迁移前备份带哈希清单；归档不自动删除 | RP:1546、1622 | — |
| 往返校验，失败宁可卡住 | RP:718；ADR-0017 | — |
| 特性开关逐项回退 | `observations.source`、`storesImages`、`memoryGeneration.enabled`、库内真相标记 | — |
| 隔离实例 | `docs/release.md`；`ad0e093`、`85a9278`、`08761bd` | 发现偏好设置不随主目录走 |
| `kill -9` 恢复矩阵与注入失败测试 | RM:382–392；`fe8f57f`、`a8158c8` | — |
| A/B benchmark，标明"严格可比 / 非严格对照" | `eval/benchmark/runs/` 下的 `*-before` / `*-after` | E16 发现把别人的健康信息记进 health 的退化（`e3927a6`） |
| 独立只读代码审查 | RP:991–1009 | 查出 1 个严重问题（整屏文字按前台应用分级导致外泄）与 8 个重要问题 |
| 并行 agent：各用独立副本，只加文件，手工按序合并 | RP:1162–1164；`c68b803` | — |
| 只含结构不含内容的诊断 | `agent_run.diagnostics`（迁移 v5） | 定位了 MCP 回复交错 |

**踩过的坑**
- **切换前只做了编译检查的装配，切换后才发现坏了**：时间线页、MCP、助手仍读旧数据源（RP:1826–1829；`8e84395`、`33a8a38`、`cfceb03`）。
- **切换后记忆生成连续卡死**：MCP SDK 的 `StdioTransport` 在并行回复时字节交错；切换前模型没有并行调用，所以没暴露（RP:1637–1649；`b5a16e2`）。
- **未提交的工作全丢**：重启清空 `/private/tmp`，五个后台 agent 的工作副本丢失（RP:1367）。
- **测试子进程打开了用户正式数据库**：没传 `--store`（RP:1679）。
- **评测自身的错误导致误判**：缓存命中漏计（`8ec66be`）；曾归为模型能力的"绕圈"实为上下文残缺（RM:367）；Benchmark v2 第一版基线里"相似文本归属混淆"是评分器误判（`docs/benchmark.md:393`，我已读）。
- **设计多次返工**：隐私分类前后四轮（RP:1414–1530）。
- **调度没考虑睡眠与暂停**：DarkWake 造成 18 次超时（`95c72dc`）；暂停期间空跑 20 多次云端调用（`014cac8`）。

---

## D. 我没能确认的事项

**Benchmark（我自己的范围）**
1. 以下文件只 grep 过对产品的调用点，没有通读：`Completeness/{Retention,Accessibility,MemoryCompleteness}.swift`、`Correctness/{Attribution,Factuality,Consistency}.swift`、`Efficiency/Efficiency.swift`、`Effectiveness/QA.swift`、`Common/{Report,TextMetrics,ResourceMeter,SyntheticScreen}.swift`。A1 表里这些评价项的指标来自 `MetricCatalog`，"驱动的正式代码"来自 grep 与 `ScenarioRun` 的取数代码。
2. `Common/StressSuite.swift` 只读了前 140 行（`crowding` 的构造），其余 7 个实验只看了函数签名。
3. `Common/Scenario.swift` 只读了前 80 行；`WorldState`、`ScenarioTimeline` 的遮挡与可见性规则没有读。
4. `Sources/AmaiBenchmarkCLI/main.swift` 只 grep 了子命令与选项，没有通读 `run` 的装配。
5. `Legacy/` 15 个文件只读了文件头注释。
6. `docs/qa-eval.md` 只看了开头；`Tests/AmaiBenchmarkTests` 没有读。
7. 基线 `result.json` 的 `funnels`、`confusions`、`failures` 内容没有逐条看。
8. `MemoryGenerationTask`、`AssistantSession`、`perceptionOverview` 等被测符号本身的实现我没有读，只读了 harness 怎样调用它们。

**判断类**
9. "保留 Swift 评分、重写取数层"是否真的可行，取决于 Go Host 最终的对外接口与脱敏放在哪一侧，这两点都还没有定。A2.4 的三档评估以"感知留在 Swift Client"为前提。
10. 用 Swift 的 `AmaiDatabase` 只读打开 Go Host 写的库是否可行，取决于 GRDB 迁移表的确切格式，没有在真实库上核对。

**来自子代理、未复核的**
11. B、C 两节里除标"已抽查"的之外，行号与测试名都没有逐条复核。
12. 子代理自己列出的未确认项：L4 规则检测器是否有独立单元测试；`refactor/architecture-v2` 分支已不在本地（只有标签 `pre-refactor-v2`）；P6 "连续一周真实使用"是否达成；iOS PoC 是否已有真机数据；ADR-0015 中段未读全。
13. 各测试当前是否通过：没有运行，无法确认。
