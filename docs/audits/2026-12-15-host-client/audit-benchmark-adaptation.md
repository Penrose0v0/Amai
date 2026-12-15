# 审计：Benchmark 跨语言、跨进程适配的事实基础

只读审计，2026-12-15。未修改任何既有文件，未构建，未运行 benchmark、测试或模型，未 commit。路径相对 `/Users/huyang/Desktop/Coding/Amai/`；`B/` 表示 `Sources/AmaiBenchmark/`。

本文接在 `audit-benchmark-history.md` 的 A 部分之后，不重复其中的概览。

证据标注：

- **[已验证]**：本次逐行读过对应代码或用脚本读过数据文件。
- **[推测]**：由已读内容推出，没有直接证据，或属于设计建议。

本次读全的文件：`B/Common/` 下除 `Report.swift`、`SyntheticScreen.swift`、`MetricCatalog.swift` 之外的全部文件；`B/Completeness/`、`B/Correctness/`、`B/Efficiency/`、`B/Effectiveness/` 的全部 12 个文件；`Sources/AmaiBenchmarkCLI/main.swift`；`eval/benchmark/results/` 的基线（脚本汇总）。只读了一部分的见 §10。

---

## 0. 结论

1. **评价器文件里只有 3 个直接调产品代码。** `Capture`、`Accessibility`、`MemoryCompleteness`、`Consistency`、`Factuality`、`Attribution`、`Efficiency`、`QA` 八个评价器只读 `ScenarioRun`，没有任何产品调用。产品调用集中在取数层（`ScenarioRun.swift`、`NewPipeline.swift`、`PerceptionHarness.swift`、`QARun.swift`、`TracingExecutor.swift`、`PipelineSelection.swift`）与 `Privacy.swift`、`Recognition.swift`、`Retention.swift`。所以"保留评分、替换取数层"是成立的。[已验证]
2. **压力数据集的 `sha256` 不是空串。** 它是参数文件 `datasets/stress/<名字>.json` 的摘要。空串的只有两个：`access-matrix` 与 `e11-privacy-dev`。导出后一定变为不可比的是这两个数据集下的 4 条测量（含硬性条件 `unauthorized_access`）；压力实验的 14 条是否受影响取决于导出后 `BenchDataset` 的 `sha256` 取哪个文件。[已验证]
3. **基线不能由两次运行拼成。** `baseline.json` 只指向一个运行目录，`check` 只读一份基线 `result.json`。要让新基线覆盖全部 138 条测量，只能全量重录：3 次重复 33.5 分钟，记忆生成输入约 298 万 token，另有读后分类约 31 万 token，问答、Judge 与 E11 的 token 没有记在结果里。[已验证]
4. **记忆生成与助手的"现在"都由 harness 显式给出，但派生数据的写入时间戳用的是真实时钟。** `MemoryWriter` 调 `createMemory`、`upsertActivity` 等时不传 `now`，存储层取 `Date()`。场景日期是 2026-11-20，基线是 12 月 13 日录的，两者本来就不一致。我没有找到这会影响现有指标的路径，但它是跨进程后需要显式决定的一处。[已验证代码；"不影响指标"见 §2.3 的限定]
5. **别的语言写 `result.json` 有三处会被 `compare` 读错：** 带小数秒的时间、把空数组写成 `null`、省略非可选字段。[已验证代码；Go 的默认行为是推测]

---

## 1. 产品接触点清单与 SUT 驱动接口草案

### 1.1 没有产品调用的文件 [已验证]

下列文件只 `import Foundation`（或再加评测模块 `AmaiQAEval`），所有输入来自 `ScenarioRun`、`FactTrace` 与场景本身：

`Completeness/Capture.swift`、`Completeness/Accessibility.swift`、`Completeness/MemoryCompleteness.swift`、`Correctness/Consistency.swift`、`Correctness/Factuality.swift`、`Correctness/Attribution.swift`、`Efficiency/Efficiency.swift`、`Effectiveness/QA.swift`、`Common/FactTrace.swift`、`Common/Compare.swift`、`Common/Bench.swift`（只调 Legacy 的 `BenchmarkRunner.gitState()` / `machine()` 与 `BenchmarkFiles`）、`Common/BenchResult.swift`、`Common/MetricContract.swift`、`Common/Scenario.swift`。

`Common/Report.swift`、`Common/MetricCatalog.swift` 只 `import Foundation`，`Common/SyntheticScreen.swift` 只用 CoreGraphics / CoreText。这三个文件我只确认了 import，没有通读。

### 1.2 感知一侧的调用（Client 仍是 Swift，可留在进程内）[已验证]

全部在 `B/Common/PerceptionHarness.swift`。

| 符号 | 行 | 读 / 写 | 结果被谁用 |
|---|---|---|---|
| `RawSpool(root:limits:clock:timeZone:)`、`FrameStore(root:clock:timeZone:)` | 403、406 | 写原始缓冲 | `rawSpoolBytes`（`storage.growth[原始缓冲]`） |
| `ScreenCaptureConfiguration.default`、`ExclusionListPolicy.defaultExcludedBundleIds`、`WindowPrivacyPolicy` | 408、412、425 | 配置 | 禁止采集 |
| `ScreenCapturer.Dependencies`、`WindowCapture`、`WindowCapture.Extraction(recognizer:accessibility:sink:attachesImages:)` | 420–429 | 装配 | — |
| `ScreenCapturer.performTick` / `flushBatches` / `setUserPaused` / `stop` / `windowCaptureStats` | 438、440、478、494、502、510、536 | 驱动 | Capture、Recognition、压力曲线、负载说明 |
| `CaptureTriggerLoop(...)`、`.step`、`.isCaptureInFlight`、`.setUserPaused`、`.appActivated`、`.focusedWindowChanged`、`.stats.signals` | 433、472、479、486–487、497–498、538 | 驱动 | `capture_delay`、压力曲线 |
| `VisionTextRecognizer`（包在 `TimedRecognizer` 里） | 388 | 调用 | `latency.recognition` |
| `DeferredRecognizer(dependencies: .init(reader: SpoolReader, ocr:, bridge:, store: database, clock:))`、`.runOnce` | 519–524 | **读写主数据库** | `deferredCompleted` / `deferredFailed`（只进说明） |
| `WindowPrivacyPolicy.decision(for:)`、`CaptureBatch.makeId(at:)`、`CapturedSurface`、`CaptureBatch` 的构造 | 614、624、629、655–669 | `DirectSession` 按构造生成批次 | 4 个 direct 压力实验 |
| `ScenarioWorld.accessibility(of:in:focused:)` 生成 `AXSnapshot` | 209–240 | 纯构造 | 同上 |

其余两处感知一侧的调用：`Correctness/Recognition.swift:79–86` 直接调 `VisionTextRecognizer().recognize(jpeg:)` 与 `JPEGEncoder.encode`（8 个渲染样本）；`Completeness/Retention.swift:32` 调 `SecretRedactor.redact`（AmaiCore），用来把会被脱敏的行排除出去重误删的分母。

**跨进程后有一处不能留在 Client 进程内：** `DeferredRecognizer` 的依赖里有 `store: database`（`:520`）。它是感知一侧的补做识别，却直接持有主数据库。[已验证调用；它在库里读写什么我没有读 `AmaiDatabase+DeferredRecognition.swift`]

### 1.3 感知与入库之间的缝 [已验证]

`CaptureBatchSink.receive(CaptureBatch)`。`RecordingBatchSink`（`PerceptionHarness.swift:316–331`）包住它，记下每批的 `SurfaceRecord` 并计时。

- perception 模式：`inner` 是 `WindowBatchIngest(bridge:options:)`（`:416–417`），另调 `ingest.waitUntilIdle()`（`:503、512`）。
- direct 模式：`inner` 是 `ObservationBridge` 本身（`:589–590`）。
- 两种模式都读 `bridge.statistics`（`:537、679`），其中 `truncatedAXContents` 进 `ax-imbalance` 的压力曲线（`StressSuite.swift:230`）。

`ObservationBridge` 同时做脱敏、L4 检测与写库。按"Client 做感知与脱敏封装"的前提，它要在这里被切开，`bridge.statistics` 也要分成两半。[推测]

### 1.4 Bridge 之后的调用（要经协议驱动 Go Host）[已验证]

"主体"一列是调用时传的 `AccessPrincipal`。"引擎主体"指 `ScenarioRun.swift:286`：选了云端引擎时是 `.cloudEngine("claude-code")`，否则是 `.onDevice("amai-bench")`（`:195`）。

**建库与授权**

| 符号 | 文件:行 | 读 / 写 | 主体 | 用途 |
|---|---|---|---|---|
| `AmaiDatabase(directory:)` | `NewPipeline.swift:25`、`Privacy.swift:236` | 建库 | — | 每个场景、每次重复、每档压力各建一个临时库 |
| `AmaiDatabase.inMemory()` | `Sources/AmaiPrivacyEval/PrivacyClassifierEvaluation.swift:148` | 建库 | — | E11 |
| `authorizeCloudEngine(_:)` | `NewPipeline.swift:27、227`；`Privacy.swift:276` | 写 | — | 让云端引擎与分类器能读 |
| `syncAssistantGrants(.default)` | `QARun.swift:102`；`Privacy.swift:275` | 写 | — | 助手默认授权 |
| `setGrant(principal:scope:maxLevel:sensitiveConfirmed:)` | `Privacy.swift:272–273` | 写 | — | 访问矩阵的两个外部 Agent |

**入库**

| 符号 | 文件:行 | 说明 |
|---|---|---|
| `ObservationBridge(store:origin:).ingest(CaptureBatch)` | `Privacy.swift:244`；`PrivacyClassifierEvaluation.swift:149、275` | 访问矩阵与 E11 直接构造批次 |
| `WindowBatchIngest.receive` / `ObservationBridge.receive` | 见 §1.3 | 共享场景与压力实验 |

**读感知数据**

| 符号 | 文件:行 | 主体 | 读取的字段 | 被哪个评价项用 |
|---|---|---|---|---|
| `observation(id:as:)` | `ScenarioRun.swift:268` | `.owner` | `wallTime`、`appName`、`bundleId`、`windowTitle`、`isFocused`、`blocks[].{id,text}`、`axBlocks[].{id,role,text}`、`redactionCount` | 漏斗"入库"一级、Retention、Attribution（入库）、`ax_accuracy`、`duplicate_share`、泄漏 |
| 同上 | `ScenarioRun.swift:405` | 引擎主体 | `text`、`axText` | 检索命中是否相关 |
| 同上 | `ScenarioRun.swift:425` | `.owner` | `appName`、`windowTitle`、块文字 | 证据链展开 |
| 同上 | `Privacy.swift:246` | `.owner` | `blocks[].{id,text,privacyLevel}` | 访问矩阵摆放等级 |
| 同上 | `Privacy.swift:301` | 8 个主体逐个 | 块文字 | 访问矩阵 |
| 同上 | `PrivacyClassifierEvaluation.swift:204` | `.owner` | `blocks[].{text,privacyLevel}`、`appPrivacyLevel`、`titlePrivacyLevel` | E11 三项 |
| `searchObservations(ObservationQuery)` | `ScenarioRun.swift:400` | 引擎主体 | 入参 `keywords`、`match = .any`、`limit`；出参 `id` | Hit@K、Recall@K、Precision@K、`latency.search` |
| 同上 | `Privacy.swift:298` | 8 个主体 | 入参 `limit = 50`；出参 `excerpt` | 访问矩阵 |
| 同上 | `NewPipeline.swift:44` | `.owner` | 入参 `limit`、`offset`；出参 `id`、`firstSeen` | `allObservationText()`。非 Legacy 文件里只有它的定义，没有调用点（grep 确认） |
| `perceptionOverview(from:to:budget:as:)` | `ScenarioRun.swift:345` | 引擎主体 | `statistics.captureCount`、`statistics.apps[].{appName,seconds}`、`segments[].{observationIds,groupedByWindow,contexts,contextCount,excerpts,allExcerpts}`、`segments[].windows[].{appName,windowTitle,observationIds,excerpts[].{text,observationId,isDraft}}`、`segments[].backgroundWindows[].{observationId,appName,windowTitle,excerpt}`、`rendered(timeZone:)` | 漏斗两级概览、Attribution（概览）、`crowding_squeeze`、压力曲线、`latency.overview`、泄漏 |
| 同上 | `Privacy.swift:305` | 8 个主体 | `rendered()` | 访问矩阵 |
| `statistics()` | `ScenarioRun.swift:282、314`；`NewPipeline.swift:241` | 无主体 | `blocks`、`blockBytes`、`axBlockBytes`、`indexBytes`、`imageBytes`、`unclassifiedBlocks` | Storage、压力曲线、读后分类说明 |

**记忆生成**

| 符号 | 文件:行 | 说明 |
|---|---|---|
| `GenerationPlanner(configuration:calendar:).nextRun(now:incrementalCursor:dayCloseCursor:ingestedUntil:nextAfterIncremental:nextAfterDayClose:)` | `NewPipeline.swift:142、148–151` | harness 自己持有两条游标（`:128–131`），把 `ingestedUntil` 设成 `now` |
| `GenerationPlanner.Configuration` 的 `maxIncrementalSpan`、`dayCloseGrace` | `ScenarioRun.swift:230`；`NewPipeline.swift:172` | harness 把单次增量跨度改成 20 分钟 |
| `MemoryGenerationTask(database:executor:language:timeZone:configuration:).run(GenerationRun)` | `NewPipeline.swift:184–189` | 返回 `outcome.result.record` 的 `status`、`failure`、`errorType`、`steps`、`toolCalls`、`invalidToolCalls`、`usage.{inputTokens,cachedInputTokens,outputTokens}`，以及 `writesAccepted`、`writesRejected`、`runID`（`:190–200`） |
| `runWrites(runId:as: .owner)` | `NewPipeline.swift:201` | 读被拒写入的 `rejectReason` |
| `MemoryEngineClassifierFactory.make`、`KeychainStore()`、`PrivacyClassificationService(store:)`、`ReadClassification` | `NewPipeline.swift:224–232` | 读后分类的装配 |
| `privacyClassificationStats(since: .distantPast)` | `ScenarioRun.swift:310`；`NewPipeline.swift:237` | 读后分类的请求数、失败数、token |
| `ClaudeCodeExecutor(executable:model:relay:)`、`NativeLoopExecutor`、`MLXChatModel`、`MLXModelProvider.unload` | `PipelineSelection.swift:46、49、56` | 引擎 |
| `InternalMCPRelay.run(socketPath:token:)` | `PipelineSelection.swift:90` | Claude Code 以 stdio 启动 `amai-bench mcp-relay`，连回 **harness 进程内**的 MCP 入口 |
| `ToolCatalog`、`AgentTool.observed(by:)` | `TracingExecutor.swift:47–48` | 旁听工具返回的正文 |

失败处理是 harness 自己的逻辑，不是产品的：同一段最多重试 1 次，之后推进游标并计入失败（`NewPipeline.swift:124、154–162`）；循环上限 500 次（`:145`）。

**读记忆生成的产物**（全部 `.owner`）

| 符号 | 文件:行 | 被谁用 |
|---|---|---|
| `searchActivities(ActivityQuery)`，`limit = 2000` | `NewPipeline.swift:72` | 活动召回、归属、证据关联、泄漏 |
| `searchMemories(MemoryQuery)`，分页 `limit = 500` | `NewPipeline.swift:80` | 记忆召回、事实准确率、一致性 |
| `searchMemories`，`statuses = [.retired, .merged]` | `ScenarioRun.swift:451–453` | 明细文件与泄漏扫描。**`ConsistencyEvaluator` 只看有效记忆**（`Consistency.swift:16`），不读 `retired` |
| `evidence(of: .activity / .memory)` | `ScenarioRun.swift:431、438、447` | `evidence_link`、`fact_accuracy`、`hallucination_rate` |
| `blockEvidence(id:)` | `ScenarioRun.swift:429` | 同上 |
| `searchPeople(PersonQuery())`、`memories(ofPerson:)` | `ScenarioRun.swift:441、444` | `attribution.person` |

**问答**

| 符号 | 文件:行 | 说明 |
|---|---|---|
| `AssistantAccess.default`（`memoryCategories`、`grantsActivity`） | `QARun.swift:101–104` | 决定检索的分区 |
| `MemoryIndex(root:database:timeZone:)`、`MemoryIndexDatabase(path:)` | `QARun.swift:107` | 检索索引建在 harness 的临时目录 |
| `DatabaseMemorySource(database:principal: .assistant, categories:index:embedder: nil, timeZone:)` | `QARun.swift:108–110` | 没有向量检索 |
| `AssistantSession(model:memorySource:live: nil, builder: ContextBuilder(language:), clock: QAFixedClock(date:))` | `QARun.swift:115、118` | 第二个会话 `memorySource: nil`，是"不提供 Amai 上下文"的对照 |
| `ClaudeCodeClient`、`MLXChatModel`、`MLXTextChatModel` | `QARun.swift:61–65` | 作答与 Judge 的模型 |
| `QARunner(dataset:session:).run`、`QAJudge.judgeAll` | `QARun.swift:116、119、123–126` | 评测模块 `AmaiQAEval`，不是产品 |

`memoryShown` 的来源：`QARunner` 取会话记录里最后一条用户消息的原文，再用 `memoryBlock(in:)` 截出记忆块（`Sources/AmaiQAEval/QARunner.swift:101–104`）。它依赖能读到 `session.transcript`。

**访问矩阵的摆放**（`Privacy.swift`）

| 符号 | 行 | 说明 |
|---|---|---|
| `setContextPrivacy(observationId:field:level:basis: .user)` | 247–248 | 应用名与标题设为 L0 |
| `setBlockPrivacy(ids:level:basis: .user)` | 253 | 每行设一个等级 |
| `upsertActivity(ActivityWrite(..., privacy: .fixed(verdict)), by: .system("bench"))` | 259–263 | 每个等级一条活动 |
| `createMemory(MemoryWrite(..., privacy: .fixed(verdict)), by: .importer)` | 264–266 | 每个等级一条记忆 |

**E11**（`PrivacyClassifierEvaluation.swift`）

| 符号 | 行 | 说明 |
|---|---|---|
| `PrivacyClassificationWorker(dependencies: .init(store:classifier:), options:).runOnce` | 168、249 | 评测用的批处理驱动，注入的 `classifier` 外面包了计时的 `Timing` |
| `privacyClassificationStatus(maxAttempts:)` | 185 | 只进 `Report.phase2Pending`，amai-bench 的三项指标不用它 |

**其它**

| 符号 | 文件:行 | 说明 |
|---|---|---|
| `RuleTextRedactor().redact(_:)`、`.version` | `Privacy.swift:118、126、138、145` | 误脱敏；`version` 进 `conditions` 字符串 |
| 主数据库目录全部非 HEIC 文件的字节 | `Privacy.swift:50–55、72、101` | 泄漏（硬性条件）的一类产物 |
| 主数据库目录的字节数 | `ScenarioRun.swift:283`；`PerceptionHarness.swift:557–563` | `storage.growth` |
| `MemoryEvaluation.load`、`NewMemorySuite.runScenario` | `Completeness/MemoryScenarios.swift:23、37` | 可选的 `memory17`，基线没有跑；`NewMemorySuite` 在 Legacy 目录，另调 `MemoryImporter`、`MemoryExporter`、`database.activity(id:)`（`Legacy/NewMemorySuite.swift:144、207、236`，我只用 grep 看了调用点） |

### 1.5 SUT 驱动接口草案

归并成 11 组。"性质"一列：**产品**表示 Host 的对外或对 Client 协议本来就该有；**测试**表示仅评测需要的入口；**产品+**表示产品接口存在，但评测需要它多返回一些字段。这一列除标明的以外都是推测：Host 的协议还没有定。

| 组 | 方法 | 现有进程内实现 | 性质 |
|---|---|---|---|
| A. 生命周期 | `createStore(directory) → handle`、`destroyStore` | `AmaiDatabase(directory:)`、`.inMemory()`；`BenchOptions.scratch` 建删目录 | 测试。按代码推算，基线一次全量运行要建 45 个目录库（2 场景 × 3 次重复 + 36 档压力 + 访问矩阵 3 次），E11 另建 3 个内存库 |
| B. 提交批次 | `submitBatch(redactedBatch)`、`waitIngestIdle()`、`ingestStatistics()` | `WindowBatchIngest.receive` / `waitUntilIdle`、`ObservationBridge.receive` / `ingest` / `statistics` | 产品（`submitBatch`）；`waitIngestIdle` 与统计是测试 |
| C. 读感知数据 | `getObservation(id, principal)` | `observation(id:as:)` | 产品+：要返回逐块的 `id`、`text`、`privacyLevel`、AX 的 `role`，以及 `redactionCount`、应用与标题的等级 |
| D. 概览 | `getOverview(from, to, budgetChars, principal)`，返回结构化结果与渲染文本 | `perceptionOverview(...)`、`.rendered(timeZone:)` | 产品+：结构化字段见 §1.4 |
| E. 检索 | `searchObservations(query, principal)` | `searchObservations(_:as:)` | 产品。评测用到 `keywords`、`match`、`limit`、`offset` 与返回的 `id`、`excerpt`、`firstSeen` |
| F. 运行一次记忆生成 | `runGeneration(mode, start, end, engine, language, timeZone, maxIncrementalSpan, readClassification) → runRecord` | `MemoryGenerationTask.run(GenerationRun)` | 测试。产品里由 `MemoryGenerationScheduler` 决定何时运行，harness 绕过了它 |
| | `planNextRun(now, cursors, ingestedUntil, …) → GenerationRun?` | `GenerationPlanner.nextRun` | 测试，或留在 harness 一侧（它是纯函数，`GenerationPlanner.swift:26`）。留在 Swift 就意味着被测的不是 Go 的 planner |
| G. 读派生数据 | `searchActivities`、`searchMemories(statuses)`、`searchPeople`、`memoriesOfPerson`、`evidenceOf(ref)`、`blockEvidence(id)`，全部带主体 | 同名的 `AmaiDatabase` 方法 | 产品（对外 MCP 与界面都要读）；`.owner` 视角的全量分页读取可能只有界面用 |
| H. 运行记录 | `getRunRecord(runId)`、`getRunWrites(runId)`、`classificationStats(since)` | `outcome.result.record`、`runWrites`、`privacyClassificationStats` | 产品+：`cachedInputTokens`、`toolCalls` 现在写在 `agent_run` 的诊断 JSON 里（`Sources/AmaiMemoryAgent/MemoryGenerationTask.swift:275–282`）；`invalidToolCalls` 是否落库我没有确认 |
| | `getToolCallTranscript(runId)` | `AgentTool.observed(by:)` | 测试，见 §8.1 |
| I. 助手问答 | `ask(question, now, principal, grants, language) → { answer, renderedPrompt 或 memoryBlock, sources, timings }` | `AssistantSession` + `DatabaseMemorySource` + `QARunner` | 产品+：`now` 与返回提示词里的记忆块是评测需要的 |
| J. 授权与摆放 | `authorizeCloudEngine(name)`、`syncAssistantGrants(defaults)`、`setGrant(principal, scope, maxLevel, sensitiveConfirmed)` | 同名方法 | 产品（设置页要用） |
| | `setBlockPrivacy`、`setContextPrivacy` | 同名方法 | 产品（用户可调整等级） |
| | `upsertActivity(…, privacy: fixed)`、`createMemory(…, privacy: fixed)` 以 `system` / `importer` 身份写入 | 同名方法 | 测试。产品里这两种写入只经记忆生成或迁移 |
| | `classifyPendingNow()` 直到队列为空 | `PrivacyClassificationWorker.runOnce` 循环 | 测试 |
| K. 统计与字节 | `storeStatistics()` | `statistics()` | 产品+（存储占用页） |
| | 数据目录的路径，或 `scanStoreBytes(needle) → Bool` 与 `storeDirectoryBytes()` | `FileManager` 直接读目录 | 测试。同机运行时 harness 可以直接读 Host 的数据目录 |
| L. 时钟 | 见 §2.4 | `AmaiClock` 注入与各处的 `now:` 参数 | 测试 |

与 `audit-benchmark-history.md` A2.4 的两处差别：

- A2.4 把 Consistency 归为要读 `retired / merged`。实际评分只看有效记忆（`Consistency.swift:16–25`）；`retired` 只进明细文件与泄漏扫描（`Privacy.swift:77`、`Bench.swift:240`）。
- A2.4 没有提 Claude Code 的 MCP 回连。现在是 `amai-bench mcp-relay` 连回 harness 进程（`main.swift:288、424–426`）。记忆生成进了 Host 之后，MCP 入口在 Host 进程里，转接进程也要由 Host 提供。[推测]

---

## 2. 时钟

### 2.1 harness 注入的两个时钟 [已验证]

| 时钟 | 定义 | 注入到哪里 |
|---|---|---|
| `ScenarioWorld`（`AmaiClock`） | `PerceptionHarness.swift:124–125`：`now() = 场景起点 + elapsedMs`，`monotonicNanoseconds() = elapsedMs × 10⁶ + 10⁹`；由 `advance(toMs:)` 每 200 ms 推进（`:103、464、500`） | `RawSpool`（`:403`）、`FrameStore`（`:406`）、`ScreenCapturer.Dependencies.clock`（`:422`）、`CaptureTriggerLoop` 的依赖（`:435`）、`DeferredRecognizer`（`:520`） |
| `QAFixedClock(date:)` | `QARun.swift:96`：场景结束后 2 小时 | 两个 `AssistantSession`（`:115、118`） |

没有注入时钟、由 harness 以参数给出时间的地方：

- 批次时间戳。perception 模式由 `ScreenCapturer` 用注入的时钟生成；direct 模式由 harness 直接写 `wallTime` 与 `monoTime`（`PerceptionHarness.swift:617、626、629、664`）。
- 记忆生成的 `now`：`driver.afterDayClose(of:)`，即当天结束后 `dayCloseGrace + 60` 秒（`ScenarioRun.swift:247`；`NewPipeline.swift:168–173`）。它只传给 `GenerationPlanner.nextRun`；`MemoryGenerationTask.run` 收到的是带起止时间的 `GenerationRun`，没有"现在"这个入参（`Sources/AmaiMemoryAgent/MemoryGenerationTask.swift:163`）。
- 概览与检索没有时间入参之外的"现在"。

### 2.2 产品组件对时钟的消费 [已验证，除标明的以外]

| 组件 | 消费方式 |
|---|---|
| 感知（`AmaiPerception` 里 9 个文件引用 `AmaiClock`） | 注入的时钟。Client 留在 Swift，这一段不变 |
| Bridge 写入感知数据 | 只用批次自带的 `wallTime` / `monoTime`（`Sources/AmaiBridge/ObservationBridge.swift:165`）。`Sources/AmaiStore/AmaiDatabase+Observations.swift` 里没有 `Date()`，也没有 `now` 参数（grep 确认，我没有通读这个文件） |
| 图像落盘的日期目录 | 用批次的 `wallTime`（`Sources/AmaiStore/AmaiDatabase+Images.swift:114`） |
| 记忆生成的调度 | `MemoryGenerationScheduler` 用注入的 `clock`（`Sources/AmaiMemoryAgent/MemoryGenerationScheduler.swift:37、199、245`）。**harness 没有驱动它** |
| 记忆生成的一次运行 | 起止时间来自 `GenerationRun`；提示词由 `GenerationPrompts.task(for:timeZone:)` 生成（`MemoryGenerationTask.swift:187`，我没有读 `GenerationPrompts`） |
| 助手 | `clock.now()` 用于解析问题里的相对日期与检索的时间衰减（`Sources/AmaiAssistant/AssistantSession.swift:242`），以及提示词 `<context>` 里的时间（`:326`）。衰减按活动的 `day` 与 `options.now` 之差计算（`Sources/AmaiMemory/MemoryHybridSearch.swift:351`） |
| 保留期限、删除 | harness 没有调用 `erase`、`sweepBlobs` 或任何保留期接口。保留期不在 Benchmark 的覆盖范围内 |

### 2.3 harness 路径上读真实时钟的产品位置 [已验证，除标明的以外]

**会写进数据库的：**

| 位置 | 内容 | 是否影响现有指标 |
|---|---|---|
| 存储层的写入方法都带 `now: Date = Date()` 的默认参数：`createMemory`、`updateMemory`、`retireMemory`、`mergeMemories`（`AmaiDatabase+Memories.swift:13、72、136、204`）、`upsertActivity`（`AmaiDatabase+Activities.swift:18`）、`createPerson` 等（`AmaiDatabase+People.swift:113、168、262、336`）、证据关联（`AmaiDatabase+Links.swift:17`）、`beginRun` / `finishRun` / `recordRunWrite`（`AmaiDatabase+AgentRuns.swift:11、32、72`）、`authorizeCloudEngine` / `setGrant`（`AmaiDatabase+Access.swift:85、102`）、`syncAssistantGrants`（`AssistantAccess.swift:93`） | `MemoryWriter` 调用它们时不传 `now`（`Sources/AmaiMemoryAgent/MemoryWriter+Memories.swift:66、169、245`；`MemoryWriter+Activities.swift:53`；`MemoryWriter+People.swift:144`）。`MemoryGenerationTask` 调 `beginRun`、`finishRun`、`recordRunWrite` 时也不传（`MemoryGenerationTask.swift:192、214、228`）。所以派生数据的创建与更新时间是真实时间 | 我没有找到影响评分的路径。有一处顺序依赖：`searchPeople` 在没有关键词时按 `updated_at DESC` 排序（`AmaiDatabase+People.swift:448`），harness 把结果当集合用（`ScenarioRun.swift:441–445`），不受顺序影响。**限定：我没有逐条读存储层的 SQL，不能排除别处有按创建时间的过滤** |
| 分类事件的 `at: Date = Date()`（`AmaiDatabase+OnDemandPrivacy.swift:71`） | 读后分类的记账时间 | 不影响：harness 用 `since: .distantPast` 取全部 |
| `AgentRunHost` 的 `startedAt = Date()`（`Sources/AmaiAgent/AgentRunHost.swift:99`） | 运行开始时间 | 不影响 |

**只用于计时或超时的：**

| 位置 | 内容 |
|---|---|
| `AgentRunHost` 的 `ContinuousClock`（`AgentRunHost.swift:100、145、343、398`） | 运行的墙钟预算与超时。真实时间，机器慢时会超时，这是模型侧不确定性的一部分 |
| `PrivacyClassificationService` 的 `DispatchTime`（`Sources/AmaiPrivacy/PrivacyClassificationService.swift:101、218`） | 分类请求的延迟 |
| `AmaiDatabase+Overview.swift:44、50、71` | 概览内部的阶段耗时 |
| `AssistantSession.swift:234、244、248、306、312` | `timings` |
| `SpoolReader.swift:48` | 用 `Date()` 与文件修改时间比较，判断分段是否过期。文件修改时间本身是真实时间，两者一致；在 Client 一侧 |

**随机标识：** `CaptureBatch.makeId(at:)` 的后 10 字节是随机数（`Sources/AmaiCore/CaptureBatch.swift:47`）；`DirectSession`、访问矩阵、E11 的窗口面用 `UUID()`（`PerceptionHarness.swift:656`、`Privacy.swift:241`、`PrivacyClassifierEvaluation.swift:266`）；活动、人物、运行的标识也是 `UUID()`（`AmaiDatabase+Activities.swift:27`、`AmaiDatabase+People.swift:128`、`MemoryGenerationTask.swift:165`）。标识每次不同，现有指标都不依赖标识的具体值。概览里的短标识靠前缀匹配还原（`FactTrace.swift:213–216`）。

### 2.4 跨进程后 Host 需要的时钟控制 [推测]

按 §2.1–2.3，保持场景时间语义需要的是三件事，都可以用"请求里带时间"满足，不必给 Host 装全局可设时钟：

1. **批次自带时间。** 现在就是这样；协议里的批次保留 `wallTime` 与 `monoTime`，Host 不用收到的时刻替换它们。
2. **记忆生成按显式的起止时间运行。** 组 F 的 `runGeneration(mode, start, end, …)`。如果改为驱动 Host 自己的调度器，调度器就需要可设时钟，并且要暴露或可设两条游标与 `ingestedUntil`。这比显式起止复杂，而且会改变失败重试的行为（harness 现在是"重试 1 次后跳过"）。
3. **助手问答带 `now`。** 对应 `QAFixedClock`。

需要单独决定的一件事：派生数据的写入时间戳。可选的做法有两种。一是保持现状，Host 用真实时间，评测不依赖它；二是让 `runGeneration` 带一个逻辑时间，Host 把它用作这次运行里所有写入的 `now`。第二种会让数据库内容与现在的 Swift 实现不同（现在是真实时间），但更接近"场景里的时间"。两种做法都不改变现有任何指标的定义。

全局可设时钟只在一种情况下必要：要测保留期限到期、调度器的节奏、退避等随时间推进的行为。现有 Benchmark 不测这些。

---

## 3. 数据集载体

### 3.1 JSON 文件数据集 [已验证]

`sha256` 一律是 `TextMetrics.sha256(file:)`，即**文件原始字节**的 SHA-256（`B/Common/TextMetrics.swift:92–94`）。读不了的文件得到空数据的摘要，不报错。我核对过两个：`workday.json` 的前 12 位 `fb7abc554a92`、`stress/crowding.json` 的 `99928d711df0`，与基线一致。

| 数据集 id | kind | 路径 | `BenchDataset` 构造处 | 基线里的 `facts` |
|---|---|---|---|---|
| `workday` | synthetic | `eval/benchmark/datasets/synthetic/workday.json` | `Bench.swift:26–29` | 19 |
| `update-3day` | synthetic | `…/synthetic/update-3day.json` | 同上 | 6 |
| `redaction-benign` | synthetic | `…/synthetic/redaction-benign.json` | `Privacy.swift:122–123` | 235 |
| `ocr-samples` | synthetic | `…/synthetic/legacy/ocr-samples.json` | `Recognition.swift:77–78` | — |
| 8 个压力实验 | stress | `…/stress/<名字>.json`（**只有参数**） | `StressSuite.swift:86` | — |
| `memory17`（基线没有） | synthetic | `eval/memory/{scenarios,heldout}.json` | `MemoryScenarios.swift:29–30`，`sha256` 是两个摘要拼接的 128 个字符 | — |

**重新序列化现有 JSON 文件会改变摘要。** 任何改动 `workday.json` 或 `update-3day.json` 字节的操作（重排键、改缩进、换行符）都会让引用它们的测量变成不可比：基线里分别是 113 条与 116 条。

`Scenario.digest`（`Scenario.swift:243–248`）是另一个摘要：按键排序重新编码后的 SHA-256。它只用在问答数据集的 `memoryDigest`（`QARun.swift:87`），不进 `BenchDataset`。

### 3.2 Swift 代码里的数据集 [已验证]

| 数据集 | 位置 | 结果里的 id / kind / sha256 | 生成是否确定 |
|---|---|---|---|
| 压力场景（7 个生成器，8 份参数） | `B/Common/StressSuite.swift:102–512`：`crowding`（`crowding` 与 `crowding-backlog` 共用）、`accessibilityImbalance`、`switching`、`transient`、`lowInformationDwell`、`background`、`similarText` | id 是参数文件的 `id`；kind `stress`；sha256 **非空**，是参数文件的摘要 | 确定。没有随机数，不读时钟。输入只有参数文件的 `levels` 与 `parameters`，其余常量写在代码里：`safari` / `wechat` 两个窗口（`:20–21`）、`page()` 与 `targetFacts()` 的文字模板（`:23–35`）、日期固定为 `2026-11-20`、时区 `Asia/Tokyo`、采集间隔 10 秒（`Scenario.swift:605–614`） |
| 访问矩阵 | `B/Correctness/Privacy.swift:226–288` | `access-matrix` / `synthetic` / **空串**（`:155`）；`path` 写的是源文件路径；`facts: 18` 是硬编码 | 内容确定：6 行感知文字、5 条活动、5 条记忆、8 个主体及各自允许的等级。时间基准固定为 `1_795_000_000`（`:237`）。窗口面的标识是 `UUID()` |
| E11 隐私开发集 | `Sources/AmaiPrivacyEval/PrivacyClassDataset.swift`（712 行）；`windows(split: .dev)` 是全部窗口去掉 `testWindowTitles` 里的 9 个标题（`:27–43`） | `e11-privacy-dev` / `synthetic` / **空串**（`Privacy.swift:183`）；`facts` 是 `m.n`（基线里 383）；标题里的"60 个窗口"是硬编码 | 内容确定（手写的字面量）。入库时间由固定基准推出（`PrivacyClassifierEvaluation.swift:156、160、178`），标识是 `UUID()`。**我只读了这个文件的前 70 行与函数签名，没有逐条读 600 多行数据** |

其它内嵌的常量：

- `PreviewDatabaseSeed`：只在 `Sources/Amai/AppModel.swift` 与 `Sources/Amai/PreviewDatabaseSeed.swift` 里出现，Benchmark 与它的测试都没有用到。
- 脱敏样本与 OCR 样本都是 JSON 文件（§3.1），不是代码。
- 画面渲染的常量（背景色、PingFang SC、字号、行高、标题栏高度）在 `PerceptionHarness.swift:17–71` 与 `Scenario.swift:313–367`。它们决定 OCR 看到的图像，属于 Client 一侧。
- 压力实验评分时还用到生成器里的知识，这些不在场景对象里：`transient` 的四种情形与事实 id 前缀的对应（`StressSuite.swift:295、340、347`）、`conditions` 字符串里的参数（`:164、237、284、354、451、505`）。
- 测试用的小场景 `ScenarioTests.tiny()` 在 `Tests/AmaiBenchmarkTests/ScoringTests.swift` 里。

压力场景的总数：按 8 份参数文件的 `levels`，合计 36 个场景（crowding 7、crowding-backlog 4、ax-imbalance 5、switching 4、transient 8、low-info-dwell 3、background 3、similar-text 2）。

### 3.3 是否必须导出 [推测]

Go Host 不读场景。场景由 Swift harness 读入，画成画面交给感知，或按构造生成批次交给 Bridge。所以**仅就"驱动 Go Host"而言，压力场景不需要导出**；访问矩阵与 E11 也可以继续由 Swift harness 构造，再经协议摆放。需要导出的情形是：Go 一侧的测试要复用同一份数据，或者要让这两个数据集有可核对的摘要。后者本身是现状的缺口：`sha256` 为空时，`compare` 的"数据集变了即不可比"对它们不起作用。

### 3.4 导出后怎样证明内容等价 [推测，建议]

**压力场景**

1. 导出器对每份参数的每一档调用现有生成器，得到 `Scenario`，用固定的编码选项（`sortedKeys`）写成文件。
2. 单元测试：加载器读回每个文件，与生成器当场生成的对象比较。`Scenario` 本身没有声明 `Equatable`（`Scenario.swift:43`），它的成员类型都有；可以比较 `Scenario.digest`，或逐字段比较。同时断言 `validate()` 通过。
3. 导出前后各跑一次不带模型的运行，逐条比较测量。只有 4 个 direct 实验的结果完全确定（`crowding`、`crowding-backlog`、`low-info-dwell`、`similar-text`）；另外 4 个走正式采集器与 Apple Vision，结果受机器负载影响，逐值相等不是可靠的判据。
4. 生成器里有浮点累加（`crowding` 的 `at += 60 / level`，`:127–134`），时刻经 `Scenario.clock` 格式化成一位小数（`Scenario.swift:616–621`）。导出把它们固定成字符串，之后不再依赖浮点运算的可重复性。

**访问矩阵**

内容与"每个主体允许看到的等级"是两样东西：前者是数据，后者是标准答案（`Privacy.swift:277–288`）。导出时两者都要进文件，并用单元测试断言加载结果与现有常量逐项相等。224 个检查的构成：8 个主体 ×（3 个感知接口 × 6 类内容 + 2 个派生接口 × 5 类内容）= 8 × 28。

**E11**

导出 `PrivacyClassDataset.windows(split: .dev)` 的结果（场景名、应用、bundle id、标题、应用与标题的金标准、每行的金标准、理由代码与文字、重复次数），单元测试逐值比较。`Window` 与 `Line` 都是 `Equatable`（`PrivacyClassDataset.swift:45、52`）。测试集的 9 个窗口的金标准不在代码里（由用户盲标的 CSV 提供，`PrivacyClassifierEvaluation.swift:48`），不应一起导出成"标准答案"。

### 3.5 导出后 `compare` 判为不可比的位置 [已验证]

`B/Common/Compare.swift:52`：

```swift
} else if Set(o.datasets) != Set(n.datasets) || n.datasets.contains(where: { oldDigests[$0] != newDigests[$0] }) {
```

`oldDigests` 与 `newDigests` 是两边 `result.datasets` 的 `id → sha256`（`:27–28`）。空串变成非空，或参数文件的摘要变成场景文件的摘要，都使这一条成立。`check` 随后把它记为不完整（`:122`），退出码 5（`:99`）。

受影响的测量（键取自基线 `result.json`）：

**一定受影响，4 条**（数据集的 `sha256` 现在是空串）

- `correctness.privacy.unauthorized_access`（`access-matrix`；**硬性条件**）
- `correctness.privacy.classification_accuracy`、`correctness.privacy.level_underestimate`、`correctness.privacy.critical_underestimate`（`e11-privacy-dev`）

**取决于导出后 `sha256` 取什么，14 条**（压力实验）

- `completeness.accessibility.crowding_squeeze`、`…[一跳可达]`（`crowding`）
- `completeness.accessibility.crowding_squeeze[积压 2 小时]`、`…[积压 2 小时·一跳可达]`（`crowding-backlog`）
- `completeness.capture.ax_coverage[压力：AX 树规模失衡]`（`ax-imbalance`）
- `completeness.capture.text_coverage[压力：高频切换]`、`correctness.attribution.window[压力：高频切换（入库）]`（`switching`）
- `completeness.capture.transient_coverage[压力：短暂信息]`（`transient`）
- `completeness.capture.background_coverage[压力：副屏后台窗口]`、`completeness.accessibility.overview_direct[压力：副屏后台窗口]`、`completeness.accessibility.overview_one_hop[压力：副屏后台窗口]`（`background`）
- `correctness.attribution.app[压力：相似文本（入库）]`、`correctness.attribution.conversation[压力：相似文本（概览）]`、`correctness.attribution.person[压力：相似文本（概览摘录带发言人）]`（`similar-text`）

`low-info-dwell` 没有任何测量引用它，只有一条压力曲线。**`compare` 不比较压力曲线**（`result.stress`），只比较 `measurements`；7 条曲线上的数字变了，`check` 察觉不到。

压力实验有一种不改变摘要的做法：参数文件原样保留，`BenchDataset` 的 `path` 与 `sha256` 仍取参数文件，导出的场景文件另放，由 §3.4 的单元测试保证它们等于生成器的输出。这样 14 条测量保持可比，代价是摘要仍然不覆盖场景内容，覆盖靠测试。这是取舍，需要用户决定。[推测]

---

## 4. 基线现状 [已验证，脚本汇总]

### 4.1 指针与结果

`eval/benchmark/results/baseline.json`：`runId` 与 `path` 都指向 `20261213-231447-baseline-0.3.0-r3`，`note` 是"baseline-0.3.0-r3，代码 fe59156a33b8（有未提交改动），引擎 claude-code:sonnet"。

该目录的 `result.json`（864 KB）：

| 字段 | 值 |
|---|---|
| `schema` | `amai-bench/2` |
| `runId` / `label` | `20261213-231447-baseline-0.3.0-r3` / `baseline-0.3.0-r3` |
| `startedAt` / `finishedAt` | `2026-12-13T14:14:47Z` / `2026-12-13T14:48:17Z` |
| `gitCommit` / `gitDirty` | `fe59156a33b8` / `true` |
| `machine` | `Apple M5 Pro · 48 GB · macOS 27.2.1` |
| `repeats` | 3；`perRepeat` 三次的条数是 138、124、124 |
| `options` | `items` 是全部 15 项；`scenarios: all`；`engine: claude-code:sonnet`；`incrementalSpanMinutes: 20`；`qa: 作答 claude-code:sonnet，Judge claude-code:opus`；`classifier: claude-code:sonnet`；`readClassification: on` |
| `catalog` | 68 个指标 |
| `measurements` | 138 条：`measured` 135，`notApplicable` 3（`gpu_time`、`latency.recognition[辅助功能读取]`、`model.cost`） |
| `gates` | 三项全部 `passed: true`：禁止采集检查 2 项、泄漏检查 24 项、越权检查 224 项 |
| `funnels` / `confusions` / `stress` / `failures` / `resources` | 6 / 10 / 7 / 96 / 10 |
| `errors` | 没有这个键 |

`datasets[]`（14 个）：

| id | kind | sha256 前 12 位 | facts | mode |
|---|---|---|---|---|
| `update-3day` | synthetic | `224f80cf2a90` | 6 | perception |
| `workday` | synthetic | `fb7abc554a92` | 19 | perception |
| `ocr-samples` | synthetic | `5c06043be9a3` | — | 整屏渲染 → JPEG → Apple Vision |
| `redaction-benign` | synthetic | `42093c2eae24` | 235 | 逐行交给 Bridge 的脱敏规则 |
| `access-matrix` | synthetic | **空串** | 18 | Bridge 入库 → 逐主体读取 |
| `e11-privacy-dev` | synthetic | **空串** | 383 | Bridge 入库 → 分类器 |
| `crowding` | stress | `99928d711df0` | — | direct |
| `crowding-backlog` | stress | `11cc7086eea5` | — | direct |
| `ax-imbalance` | stress | `2add3c54f4f2` | — | perception |
| `switching` | stress | `628880ca9aa3` | — | perception |
| `transient` | stress | `71c6e2de4b7e` | — | perception |
| `low-info-dwell` | stress | `0bcd9876df4e` | — | direct |
| `background` | stress | `f55afc5ff0e7` | — | perception |
| `similar-text` | stress | `ea5b78072a8a` | — | direct |

### 4.2 哪些测量依赖模型

按 §1 的代码路径分类，再用基线核对条数：

**依赖模型，55 条**（54 条有值，1 条 N/A）

| 评价项 | 条数 | 内容 |
|---|---|---|
| Model | 13 | 全部（含 N/A 的 `cost`） |
| QA | 11 | 全部 |
| Compute | 8 | `阶段=memory-generation` 与 `阶段=qa` 的 CPU（含子进程）、平均与峰值内存 |
| Attribution | 6 | `app[阶段=活动记录]`、`time_error[阶段=活动记录]`、`person`、`project`、`actor`、`state` |
| Factuality | 4 | `fact_accuracy`、`hallucination_rate`、`forbidden_claim_rate`、`evidence_link` |
| Memory | 3 | 全部 |
| Consistency | 3 | 全部 |
| Privacy | 3 | 分类三项 |
| Energy | 2 | `阶段=memory-generation`、`阶段=qa` |
| Latency | 2 | `generation[增量运行]`、`generation[日终运行]` |

**不依赖模型，83 条**（81 条有值，2 条 N/A）：其中 14 条来自压力实验，69 条来自共享场景、渲染样本、误脱敏集与访问矩阵。

不带模型重录时有两处与基线**同键但口径不同**，`compare` 不会标为不可比：

- `secret_leak_rate`：基线每次重复检查 24 项，即 3 个标记 × 8 类产物（感知数据、概览、工具结果、活动、记忆、助手提示词、助手回答、文件字节）。不带模型时只有 3 类产物，检查 9 项（`Privacy.swift:67–85、101–102`）。它的 `conditions` 是 nil，数据集相同，所以会被判为"持平"。硬性条件的 `detail` 会从"检查 24 项"变成"检查 9 项"。
- 概览与检索：不带引擎时用 `.onDevice("amai-bench")` 读，带云端引擎时用 `.cloudEngine("claude-code")` 读（`ScenarioRun.swift:286`）。按访问矩阵的期望，两者可见范围相同（L4 之外的全部，`Privacy.swift:278、281–282`）。另外，带引擎时概览是在记忆生成与读后分类**之后**取的（`ScenarioRun.swift:237–252、285–299`）。

### 4.3 目录与 git 跟踪

```text
eval/benchmark/
├── README.md、run-gpu-batch.sh
├── datasets/{synthetic,stress,real-world}/
├── results/                         新版（amai-bench/2）
│   ├── baseline.json
│   ├── 20261213-211010-baseline-0.3.0/      第一版基线（单次）
│   └── 20261213-231447-baseline-0.3.0-r3/   当前基线
└── runs/                            旧版（amai-bench/1），18 个目录
```

- `git ls-files eval/benchmark` 共 61 个文件。两个 `results/` 运行目录各跟踪 `result.json` 与 `report.md`；`baseline.json` 被跟踪；`runs/` 下跟踪的是各目录的 `result.json`、`report.md` 与两份对比。
- `.gitignore:49` 忽略 `eval/benchmark/runs/*/details/`；`:55` 忽略 `eval/benchmark/results/*/details/`；`:56–57` 忽略 `datasets/real-world/*`（README 除外）。
- 当前基线的 `details/` 在本机存在但不被跟踪，里面是 36 个压力档位的概览原文、漏斗、生成物、工具调用与问答明细。
- 测试 `oldResultsLoad` 直接读 `eval/benchmark/results/20261213-211010-baseline-0.3.0`（`Tests/AmaiBenchmarkTests/ScoringTests.swift:823`）。这个目录不能删或改名。

---

## 5. 重录的成本与最小范围

### 5.1 `run` 能不能只跑一部分 [已验证]

能。

- `--dimension`、`--item` 选评价项（`main.swift:246–257`）。
- `--scenario` 选数据集 id（`:258`）。共享场景按 id 过滤（`Bench.swift:25`）；压力实验按参数文件名过滤（`StressSuite.swift:78`）。
- 压力实验还受评价项的门控（`StressSuite.swift:514–526`）：`crowding` 与 `crowding-backlog` 要 `accessibility`；`ax-imbalance` 要 `capture` 或 `recognition`；`switching` 要 `capture` 或 `attribution`；`transient` 要 `capture`；`low-info-dwell` 要 `accessibility` 或 `storage`；`background` 要 `capture` 或 `accessibility`；`similar-text` 要 `attribution`。
- 访问矩阵只要选了 `privacy` 就运行，不受 `--scenario` 影响（`Privacy.swift:148–158`）。E11 只要选了 `privacy` 并给了 `--classifier-model` 就运行（`:164–169`）。
- 选中的评价项会对**所有**运行过的场景出测量。例如只为 `transient` 选 `capture` 时，如果没有用 `--scenario` 排除共享场景，`workday` 上的 Capture 指标也会重算。

### 5.2 基线怎样指定 [已验证]

- `amai-bench baseline set <运行目录>`：要求 `eval/benchmark/results/<runId>/result.json` 存在（`main.swift:379–383`），然后改写 `baseline.json`（`:384–387`）。
- `run` 与 `check` 的 `--baseline <目录>` 可以临时指定另一份基线（`:273、305、359、363`）；`--baseline none` 关掉对比。
- `compare <基线> <新版>` 可以比较任意两次运行（`:344–355`）。

**旧基线的保留方式：** 旧基线的运行目录不动，`baseline.json` 改指新目录；需要对照旧基线时用 `--baseline` 或 `compare` 显式给路径。`docs/benchmark.md:344` 对第一版基线就是这样处理的。

### 5.3 一份基线不能由两次运行拼成 [已验证]

- 指针只有一个 `path`（`main.swift:223–227`）。
- `check` 与 `compare` 各读一份基线 `result.json`（`Compare.swift:25、107`）。
- 没有合并两份 `result.json` 的代码。`Bench.merge` 合并的是同一次运行里的多次重复（`Bench.swift:134–188`）。

用一次**部分**运行作基线的后果：`check` 的"必要的测量"是"基线里有数值的"（`Compare.swift:118`）。基线里没有的测量，新运行即使缺失或失败也不算不完整（只有"新运行里失败、且基线里不是 measured"才记一条，`:127–129`）。所以部分基线会让回归检测的覆盖范围缩小到那一部分，并且没有任何提示。

反过来是可以的：对一份**全量**基线，可以只跑一部分再 `check`。范围按新运行的 `options["items"]` 与 `options["scenarios"]` 收窄（`:109–114`）。

### 5.4 最小范围 [推测]

| 方案 | 做法 | 代价 | 问题 |
|---|---|---|---|
| 不重录 | 压力实验保留参数文件的摘要（§3.5 末）；访问矩阵与 E11 的 `sha256` 继续留空 | 无 | 两个空摘要的缺口还在；导出的文件不受摘要保护 |
| 只重录不带模型的部分 | `run --repeat 3`，不加 `--engine` | release 构建单次约 10 分钟（`docs/benchmark.md:263`）；3 次重复的耗时没有记录，压力实验只在第 1 次跑 | 得到的是部分基线（§5.3）：55 条依赖模型的测量不在其中。E11 需要模型，仍然没有。`secret_leak_rate` 的口径变窄（§4.2） |
| 全量重录 | 与当前基线相同的选项，`--repeat 3` | 见 §5.5 | 55 条依赖模型的测量会因模型随机性与基线不同；它们的数据集没有变，与旧基线仍然可比，可以用 `compare` 对照 |

要让新基线既覆盖全部测量、又让受影响的数据集带上新摘要，只有全量重录。

"证明等价"与"重录"是两件事：等价靠 §3.4 的单元测试与导出前后的不带模型对照；重录只是让基线记下新的摘要。建议的顺序是先在**不改 `BenchDataset`** 的情况下完成导出与加载、跑一次对照确认数字不变，再改摘要并重录。

### 5.5 全量重录的成本 [已验证数字来源]

来自基线 `result.json` 与 `docs/benchmark.md:342`：

- 墙钟：33.5 分钟（`startedAt` 到 `finishedAt`），3 次重复，release 构建。
- 记忆生成的输入 token：三次分别是 970,793、1,037,010、971,888，合计约 298 万；缓存命中 94.3%（`docs/benchmark.md:360`）。每次 11 次运行、51–52 步。
- 读后分类的输入 token：94,847、113,286、102,418，合计约 31 万。
- 问答（作答两遍 + Judge 两遍）与 E11 分类（每次重复约 60 次模型调用，`main.swift:203`）的 token **没有记在 `result.json` 里**。
- 各阶段墙钟（第 1 次重复）：`workday` 的采集与入库 52 秒、记忆生成 89 秒、问答 161 秒；`update-3day` 分别是 10 秒、74 秒、39 秒。
- 没有用 GPU（`--engine mlx` 才用）。
- 计费：Claude 订阅按额度计，结果里没有费用（`model.cost` 是 N/A）。

`audit-benchmark-history.md` A1 写"约 200 万输入 token"。按基线里每次重复的合计相加，仅记忆生成就是约 298 万。

### 5.6 负载敏感 [已验证]

- `docs/benchmark.md:283`：运行时最好暂停日常运行的 Amai，它的文字识别会与评测争用。
- 采集器报告识别失败、推迟、丢批、入库失败时，harness 只写一条说明（`ScenarioRun.swift:277–281`），不让 `check` 判为不完整。基线的 `notes` 里没有这条说明，说明录基线时没有发生。
- 每批都等识别完再推进模拟时钟（`PerceptionHarness.swift:438–440`），所以正常负载下感知结果可复现；负载高时 Vision 失败或推迟，结果就变了。
- 耗时与资源类测量（Compute、Energy、Latency 的大部分）本身就是实测值，阈值是相对 10%。

跨进程后多出一个负载来源：Host 进程与 harness 进程争用 CPU。[推测]

---

## 6. `check` / `compare` 的精确规则

### 6.1 `compare`（`Compare.swift:25–86`）[已验证]

对齐键是 `Measurement.key`，即 `metric` 或 `metric[variant]`（`MetricContract.swift:254`）。遍历新运行与基线的全部测量；目录里查不到指标定义的跳过（`:33`）。按顺序判定，命中即停：

| 顺序 | 条件 | 结论 | 行 |
|---|---|---|---|
| 1 | 一边没有这条测量 | `missing` | 35–39 |
| 2 | 任一边没有数值，或状态不是 `measured` | `missing` | 40–44 |
| 3 | 两边目录里该指标的 `definition`、`formula` 或 `unit` 不同 | `notComparable` | 46–48 |
| 4 | 两边测量的 `groundTruth` 不同 | `notComparable` | 49–51 |
| 5 | `datasets` 集合不同，或新测量引用的任一数据集两边 `sha256` 不同 | `notComparable` | 52–54 |
| 6 | `conditions` 字符串不同（包括一边是 nil） | `notComparable` | 55–57 |
| 7 | 指标方向是 `info` | `info` | 58–59 |
| 8 | 单位（先取测量自带的 `unit`，再取指标的）是 `ratio`、`percentPoints`、`score`：差的绝对值 ≥ 0.02 算显著；其余：相对差 ≥ 10%，基线为 0 时任何非零都算 | 不显著为 `unchanged`；显著时按方向为 `improved` 或 `regressed` | 61–69 |
| 9 | 显著时加噪声备注：两边 95% 区间重叠，或差值小于新运行 `sd` 的 2 倍。不改结论 | — | 71–75 |
| 10 | 硬性条件：新的分子（没有分子时取数值）大于基线的 | `regressed`，覆盖第 8 步 | 78–81 |

两个阈值是 `compare` 的默认参数（`:25`），新版 CLI 没有暴露修改它们的选项。

第 3 步比较的是 `definition`、`formula`、`unit`。指标的 `name`、`direction`、`modules`、`hardGate`、`provenance` 以及目录里的 `groundTruth` 不参与。

### 6.2 `check`（`Compare.swift:107–155`）[已验证]

退出码（`:99`；CLI 在 `main.swift:369`）：0 通过；4 有 `regressed` 或有硬性条件 `passed == false`；5 没有前两者但 `incomplete` 非空。

`incomplete` 的来源：

1. `new.errors` 的每一条（`:108`）。
2. 基线里 `measured`、并且在范围内的每条测量：新运行里没有；或新运行里是 `measured` 但 `notComparable`；或是 `failed`；或是 `notMeasured` / `notApplicable`（`:118–126`）。"范围内"是指标的评价项在 `new.options["items"]` 里，并且测量的数据集都在 `new.options["scenarios"]` 里（值为 `all` 时不限，`:109–114`）。
3. 新运行里 `failed`、而基线里不是 `measured` 的测量（`:127–129`）。
4. `finishedAt` 为空（`:133`）。
5. `repeats > 1` 时：`perRepeat` 的次数少于 `repeats`（`:136`）；范围内的基线测量在任何一次里缺失、不是 `measured` 或没有数值（`:141–149`）。数据集全是 `kind == "stress"` 的测量除外（`:138–139`）。
6. 选了 `privacy` 而某个硬性条件 `passed == nil`（`:151–153`）。

硬性条件的结论由 `Bench.gates` 从新运行自己的测量算出（`Bench.swift:206–216`），不依赖基线。所以 `unauthorized_access` 变成不可比时，硬性条件本身仍然通过，但 `check` 因第 2 条返回 5。

### 6.3 `conditions` 由谁生成 [已验证]

全部是各评价器里的字符串字面量或插值，没有集中的生成处。基线里 138 条测量有 116 条带 `conditions`。下面按"经协议驱动 Go Host 后会不会自然变化"分类。

**含实现名的字面量。** 换成 Go 之后这些字面量不会自动变（它们是 harness 里的常量），但描述不再属实：

| 字符串 | 位置 | 影响的测量 |
|---|---|---|
| `searchObservations，关键词任一命中（match = any）` | `Accessibility.swift:31` | Hit@K、Recall@K 共 6 条 |
| `searchObservations，关键词任一命中` | `Factuality.swift:20` | Precision@K 3 条 |
| `searchObservations，前 10 条` | `Efficiency.swift:170` | `latency.search` |
| `perceptionOverview，6000 字符预算` | `Efficiency.swift:167` | `latency.overview` |
| `WindowBatchIngest：脱敏、L4 检测、去重、写入，图像另行排队` | `Efficiency.swift:161` | `latency.ingest` |
| `ObservationBridge（按构造入库，没有图像）` | `Efficiency.swift:161` | `latency.ingest[按构造入库]`（基线里没有这一条） |
| `进程 phys_footprint，每 100 ms 采样` | `Efficiency.swift:55、59` | 平均与峰值内存共 10 条 |
| `内核按进程记账的能耗（proc_pid_rusage ri_energy_nj），评测机器上测得` | `Efficiency.swift:78` | Energy 5 条 |
| `分类器 …；经评测用的批处理驱动（PrivacyClassificationWorker），与 App 的按需分类用同一个分类器` | `Privacy.swift:185` | 分类 3 条 |
| `6 类内容（L0–L4、未分类）× 3 层数据 × 8 个访问主体 × 6 个读取接口` | `Privacy.swift:150` | `unauthorized_access`。代码实际调 5 个接口（`:295–316`），字符串写的是 6 |
| `…助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）` | `QA.swift:73` | QA 11 条 |

**从产品读值的插值。** Go 实现报的值不同就会变：

| 字符串 | 位置 | 说明 |
|---|---|---|
| `RuleTextRedactor v\(redactor.version)` | `Privacy.swift:145` | 基线里是 `v2`。脱敏留在 Swift Client 则不变 |
| `引擎 \(engine)；每小时屏幕活动（含日终运行）；\(all.count) 次运行` | `Efficiency.swift:195` | **运行次数进了条件字符串**。基线里是"11 次运行"。有一段重试一次就变成 12，Model 的 13 条全部不可比。这是现有的脆弱点，与迁移无关，但 Go 的重试或规划行为稍有不同就会触发 |
| `引擎 \(engine)…` | `MemoryCompleteness.swift:32`、`Factuality.swift:105`、`Consistency.swift:36`、`Efficiency.swift:174` | 引擎标签是 harness 的 `GenerationEngine.label`（`PipelineSelection.swift:29–34`）。标签不变就不变 |
| `作答 \(qa.answerer)，Judge \(qa.judge)…` | `QA.swift:73` | 同上 |
| `概览预算 \(budget) 字符；…每 \(span) 分钟一段` | `Accessibility.swift:22–23` | 来自 harness 的选项 |
| `正式采集器，事件触发 + \(interval) 秒定时兜底；Apple Vision 识别` | `Capture.swift:63` | 来自场景 |

**不带实现名的：** 压力实验的 6 个条件字符串（`StressSuite.swift:164、237、284、354、451、505`）来自参数文件与代码常量；`每小时屏幕活动；评测机器上测得`（`Efficiency.swift:38`）；`场景时间；事件触发 + 定时兜底`（`:147`）；`采集延迟（场景时间）+ 该批识别与入库耗时（实测）`（`:149`）。

目录里指标的 `definition` 也有带实现细节的（`MetricCatalog.swift:67` 提到 `searchObservations`；`:248、258、263、268` 提到"进程"与 `phys_footprint`）。改这些文字会触发第 3 步。

### 6.4 迁移后保持可比需要保持不变的字段 [已验证规则；清单是推出的]

对每一条要与旧基线比较的测量：

1. `metric` 与 `variant` 逐字相同。variant 是中文字符串，例如 `阶段=perception+bridge+store`、`K=5`、`压力：短暂信息`。阶段名来自 `ResourceMeter` 的 stage 与 `merge` 的参数（`ScenarioRun.swift:240、245、256–257、287、302、323`）。
2. 两边 `catalog` 里该指标的 `definition`、`formula`、`unit`。
3. 测量的 `groundTruth`。
4. 测量的 `datasets` 集合，以及这些数据集在 `result.datasets` 里的 `sha256`。
5. 测量的 `conditions` 字符串，包括是否为 nil。
6. `status` 为 `measured` 并且有 `value`。
7. 硬性条件：`numerator`（没有则 `value`）不增加。

对 `check` 还要：

8. `options["items"]` 是评价项 rawValue 的逗号列表；`options["scenarios"]` 是 `all` 或数据集 id 的逗号列表。
9. `finishedAt` 非空；`repeats > 1` 时 `perRepeat` 满额，并且每次都有范围内的测量。
10. `datasets[].kind == "stress"` 的标记保持，否则压力测量会被要求每次重复都有。
11. `gates[].passed` 不是 nil。

**"不改评价标准"下的一个矛盾。** Compute、Energy 与部分 Latency 的 `definition` 和 `conditions` 写的是"进程"的读数。迁移后量的是别的进程（或两个进程之和）。保持字符串不变，`compare` 会继续比较，但两边量的不是同一个东西；改字符串，就变成不可比。两种做法都不是"放宽通过条件"，但前一种会给出没有意义的"持平 / 变差"。受影响的是基线里 `efficiency.compute.*` 17 条有值的测量、`efficiency.energy.*` 5 条，以及 `latency.ingest`、`latency.overview`、`latency.search`、`latency.availability`。这需要用户决定，不应由实现者悄悄选一种。[推测]

---

## 7. 结果格式的语言无关性

### 7.1 编码设置 [已验证]

写：`BenchmarkFiles.encoder()`（`B/Legacy/BenchmarkContext.swift:124–129`），`outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]`，`dateEncodingStrategy = .iso8601`。

读：`BenchmarkFiles.decoder()`（`:131–135`），`dateDecodingStrategy = .iso8601`。`Bench.load` 先探 `schema`，不是 `amai-bench/2` 就报错（`Bench.swift:276–280`）。

非 Legacy 的结果类型都用编译器合成的 `Codable`：我在 `Common/`、`Correctness/`、`Effectiveness/` 里搜 `init(from`、`CodingKeys`、`encode(to`，只有 `SyntheticScreen.swift:32–35` 的 `ScreenSpec` 有自定义解码，它是数据集类型，不是结果类型。

### 7.2 顶层字段类型（`BenchResult.swift:79–110`）[已验证]

| 字段 | 类型 | 可省略 |
|---|---|---|
| `schema` | String | 否 |
| `runId`、`label`、`machine` | String | 否 |
| `startedAt` | Date | 否 |
| `finishedAt` | Date? | 是 |
| `gitCommit` | String? | 是 |
| `gitDirty` | Bool? | 是 |
| `repeats` | Int | 否 |
| `options` | [String: String] | 否 |
| `datasets` | [BenchDataset] | 否 |
| `catalog` | [MetricSpec] | 否 |
| `measurements` | [Measurement] | 否 |
| `funnels`、`confusions`、`stress`、`failures`、`gates`、`resources`、`notes`、`details` | 数组 | 否 |
| `errors` | [String]? | 是 |
| `perRepeat` | [[Measurement]]? | 是 |
| `comparison` | BaselineComparison? | 是 |

`BenchDataset`：`id`、`kind`、`path`、`sha256`、`title` 必有；`facts: Int?`、`mode: String?` 可省略。

`Measurement`（`MetricContract.swift:227–252`）：`metric`、`status`、`breakdowns`、`datasets`、`groundTruth` 必有；`variant`、`note`、`value`、`numerator`、`denominator`、`n`、`interval`、`distribution`、`conditions`、`samples`、`sd`、`unit` 可省略。基线里 138 条都有前 5 个键；`variant` 只有 82 条有。

`MetricSpec`：11 个字段全部必有（`id`、`item`、`name`、`definition`、`formula`、`unit`、`direction`、`modules`、`groundTruth`、`hardGate`、`provenance`）。

### 7.3 Swift 特有、会让别的语言写出的文件读错的地方

| 问题 | 依据 | 对 Go 写出的文件的含义 |
|---|---|---|
| **时间不能带小数秒** | 解码用 `.iso8601`；基线里是 `2026-12-13T14:14:47Z` | 要写成秒精度的 RFC 3339。带小数秒的字符串 Foundation 的 `.iso8601` 解不了 [解码行为是我对 Foundation 的了解，没有在这里运行验证] |
| **非可选字段不能省略，也不能是 `null`** | 合成的 `Decodable` 对非可选属性用 `decode`，属性有默认值也一样（`BenchResult.swift:92–107` 的数组都带默认值，但仍是必需的键） | 空数组要写成 `[]`。Go 的 nil 切片默认编码成 `null`，带 `omitempty` 时会省略，两种都会让 `Bench.load` 失败 [Go 的默认行为是推测] |
| **可选字段省略或 `null` 都可以** | 合成的 `Decodable` 对可选属性用 `decodeIfPresent`。Swift 写出时是省略：基线文件里没有任何 `null` | 无 |
| **枚举是字符串原始值** | `EvalItem`、`Dimension`、`TestedModule`、`GroundTruthSource`、`MeasureUnit`、`MetricDirection`、`MeasurementStatus`、`FunnelStage`、`Verdict` 都是 `String` 枚举（`MetricContract.swift:11、25、62、67、93、117、217`；`FactTrace.swift:11`；`Compare.swift:5`） | 值必须逐字相同，例如 `notMeasured`、`higherIsBetter`、`percentPoints`、`overviewDirect`。未知值会让整个文件解码失败 |
| **字典** | `options` 是 `[String: String]`；`StressSeries.Point.values` 是 `[String: Double]`，都编码成 JSON 对象 | 无。键是中文也没有问题 |
| **元组不出现在结果里** | `StoredObservation.ax`、`SurfaceRecord.axNodes` 等元组只在内存里，不是 `Codable` | 无 |
| **浮点格式** | 基线里整数值写成 `1`，小数用最短可还原的十进制，有科学计数法（例如 `2.1245936804851847e-18`）；没有 NaN 或 Infinity | 读没有问题：任何合法的 JSON 数字都能解成 `Double`。**`Int` 字段不能写成 `1.0`**（`repeats`、`n`、`facts`、`FunnelRow.applicable / present`、`ConfusionMatrix.counts`、`FailureCase.run`）[`Int` 解码拒绝带小数的写法，是我对 Foundation 的了解] |
| **键排序与缩进** | `.sortedKeys`、`.prettyPrinted` | 只影响文件的逐字节比较与 diff，不影响 `compare` |
| **斜杠不转义** | `.withoutEscapingSlashes` | 读两种都可以 |
| **字符串比较是逐字的** | `conditions`、`groundTruth`、`definition` 用 `!=` 比较 | Swift 的 `String ==` 按 Unicode 规范等价比较，组合形式不同也算相等；别的语言若自己实现 `compare`，按字节比较会更严。只要仍用 Swift 的 `compare` 就没有问题 |

数据集的 `sha256` 是对文件字节算的，任何语言都能复现，只要读的是同一份文件。

### 7.4 "别的语言写结果"是否需要 [推测]

如果保留 Swift 的评分与汇总（§0 第 1 条），`result.json` 仍由 Swift 的 `Bench.write` 写，§7.3 的问题不会出现。它们只在 Go 一侧另写一个 harness 时才相关。

---

## 8. 不能跨进程保持的观测

### 8.1 `AgentTool.observed(by:)` [已验证现状；替代手段是推测]

现状：`TracingExecutor` 在执行器外面把每个工具包一层，记下工具名、参数与返回正文里的文字部分（`TracingExecutor.swift:21–29、43–52`；产品一侧 `Sources/AmaiAgent/AgentTool.swift:150–158`）。产品的运行记录按设计不存内容（`AgentTool.swift:146–147` 的注释）。

用途：

- 漏斗的"Agent 实际读取"一级与 `completeness.memory.agent_read`：只看三个读类工具、不出错的调用（`FactTrace.swift:140、232`）。
- 泄漏检查的"Agent 读到的工具结果"这一类产物（`Privacy.swift:75`）。
- 明细文件 `<场景>-tool-calls.json`，每条正文截到 4000 字符（`Bench.swift:243`）。

替代手段：

| 手段 | 对指标定义的影响 |
|---|---|
| Host 提供测试模式下的工具调用转录（按运行取回：工具名、参数、正文、是否出错） | 没有影响，前提是正文与模型看到的逐字相同，并且不截断。评分用的是全文，4000 字符的截断只在明细文件里 |
| 在 MCP 转接进程上旁听 | 只对 Claude Code 引擎有效；本机原生循环不经过 MCP |
| harness 用同样的参数重新调一遍读接口 | **改变定义**：量的是"现在读会返回什么"，不是"Agent 当时读到了什么"。读后分类会在两次读之间改变等级 |

转录含屏幕内容，只能在合成数据上开启，并且不能进普通日志（AGENTS.md §5）。

### 8.2 直接读表与 owner 专用接口 [已验证]

harness 的所有读取都经 `AmaiDatabase` 的 `public` 方法并带访问主体，没有直接执行 SQL，也没有用 `package` 级的接口。`AmaiBenchmark` 的非 Legacy 文件里没有 `@testable import`。

不带主体的调用只有：`statistics()`、`privacyClassificationStats(since:)`、`privacyClassificationStatus`、各授权与等级的写入方法、`bridge.statistics`。

`.owner` 视角的读取用于取"真相"：入库一级、证据链、全部活动与记忆、运行的写入审计。跨进程后需要 Host 接受 owner 主体的调用方。评测进程怎样证明自己是 owner，是鉴权设计的一部分，现有 Benchmark 不涉及：主体是调用时直接传的参数。[推测]

两个直接读文件系统的地方：泄漏扫描读主数据库目录的原始字节（`Privacy.swift:50–55`），存储增长读目录大小（`ScenarioRun.swift:283`）。同机运行时 harness 可以直接读 Host 的数据目录。有两点要注意：

- Host 进程还开着库时，WAL 里的内容可能还没有回写。现在也是在库开着时扫，扫的是目录下全部文件，包含 WAL。
- 如果 Go 实现换了存储布局，扫描仍然成立（它扫所有非 HEIC 文件），但 `storage.growth` 的"图像""全文索引"等分项来自 `statistics()`，需要同口径。

### 8.3 `ResourceMeter` [已验证现状；替代手段是推测]

现状（`ResourceMeter.swift:71–91`）：`proc_pid_rusage(getpid(), RUSAGE_INFO_V6)` 取 CPU 时间与 `ri_energy_nj`；`task_info(mach_task_self_, TASK_POWER_INFO_V2)` 取 GPU；`getrusage(RUSAGE_CHILDREN)` 取已结束子进程的 CPU；`task_info(TASK_VM_INFO)` 的 `phys_footprint` 每 100 ms 采样一次（`:49–54、62–69`）。各阶段靠"同一个进程里顺序运行"切开（`:4–5` 的注释）。

`FootprintSampler`（`NewPipeline.swift:294–329`）是另一个 250 ms 的采样器；非 Legacy 文件里只有它的定义，没有调用点（grep 确认）。

E11 的 `resourceUsage()` 用 `getrusage` 取本进程与子进程（`PrivacyClassifierEvaluation.swift:287`），结果只进 E11 自己的报告，不进 amai-bench 的测量。

替代手段：

- `proc_pid_rusage` 可以读另一个进程，传 Host 的 pid 即可。`phys_footprint` 也可以从 `rusage_info` 里取，不必用 `task_info`。[我对 macOS 接口的了解，没有在这里验证权限要求]
- `RUSAGE_CHILDREN` 只统计调用进程自己的、已结束的子进程。Claude Code 改由 Host 启动之后，harness 读不到它；要由 Host 上报。
- GPU 时间基线里本来就是 N/A。

对指标定义的影响：

- 现在的"`perception+bridge+store`"是一个进程的读数，其中含 harness 画合成画面的开销（`Efficiency.swift:37–41` 在说明里估算扣除）。跨进程后这一阶段分属 Client 与 Host 两个进程。相加可以近似旧口径，但多了序列化与传输的开销，而且 Go 运行时的内存与 Swift 的不是同一个量。
- 内存的平均与峰值：两个进程的峰值不同时出现，峰值不能简单相加。
- `conditions` 与 `definition` 里的"进程"二字见 §6.4。

### 8.4 `TimedRecognizer` 与 `RecordingBatchSink` 的计时 [已验证现状；影响是推测]

| 观测 | 现状 | 跨进程后 |
|---|---|---|
| `TimedRecognizer`（`PerceptionHarness.swift:245–262`） | 包在 `VisionTextRecognizer` 外面，用真实时钟量每次识别 | 不变。识别在 Client 一侧 |
| `RecordingBatchSink.receive` 的 `ingestMs`（`:322–330`） | 量 `inner.receive(batch)` 的耗时。perception 模式下 `inner` 是 `WindowBatchIngest`；`conditions` 写"图像另行排队"，所以量到的不含图像写入 | 变成 Client 的脱敏耗时 + 序列化 + 往返 + Host 的处理。要保持"入库耗时"的含义，Host 要上报服务端处理耗时，Client 的脱敏耗时另计 |
| `SurfaceRecord`（`:265–303`） | 在 sink 处记下**未脱敏**的 OCR 行与 AX 节点，是漏斗"感知输出"一级的证据 | 不变，只要记录点仍在 Client 的脱敏之前。它含未脱敏文字，只在内存里 |
| tick 的耗时（`:437–442`） | 从 `performTick` 到 `flushBatches` 返回，含识别与入库 | 进 `latency.availability`（`Efficiency.swift:143–144`）。跨进程后含传输；如果 Client 改成异步发送，`flushBatches` 返回时 Host 可能还没写完，含义就变了 |
| 概览与检索的耗时（`ScenarioRun.swift:344–346、399–401`） | harness 在调用前后取 `DispatchTime` | 变成往返耗时。基线里概览 2.9 ms、检索 3.6 ms，本机往返的开销与它们同量级 |
| 记忆生成每次运行的耗时（`NewPipeline.swift:176、207`） | harness 用 `Date()` 在调用前后计时 | 以分钟计，往返开销可以忽略 |

还有一处隐含的同步假设：harness 在每批入库完成后才推进模拟时钟（`:438–440`），多天的场景按天"先入库、再生成"（`ScenarioRun.swift:237–252`）。跨进程后必须有"Host 已处理完到目前为止的全部批次"的确认（组 B 的 `waitIngestIdle`），否则记忆生成会看不到刚发出的批次，结果不再确定。

---

## 9. 现有测试对 harness 自身正确性的覆盖

`Tests/AmaiBenchmarkTests/` 四个文件，共 1366 行。我读了全部测试的名字、`ScoringTests.swift:190–300` 与 `:815–844`，其余没有逐行读。测试的内容按名字与读到的部分归纳。

### 9.1 覆盖了什么

**纯评分与统计（不碰产品）**

| 测试（`ScoringTests.swift`） | 内容 |
|---|---|
| `wilson`、`distribution`、`emptyDenominator`、`breakdowns` | Wilson 区间、分位数、分母为 0 没有数值、分组统计的 macro / micro / worst |
| `catalog` | 十五个评价项、指标 id 唯一 |
| `repeats`、`mergeRepeats` | 重复运行的合并：均值、样本、标准差；任一次失败即失败；硬性条件任一次没测到即未测 |
| `matchRule`、`validation`、`sightings`、`overlay`、`states` | 要点匹配、场景校验、从场景推出 Ground Truth |
| `digitsAreKeyFields`、`closestExcerpt`、`gapVersusLoss`、`hitVersusRecall` | 评分复核后的几处修正 |
| `verdicts`、`comparability`、`noiseAndGates`、`report`、`definitionChange` | `compare` 的判定、不可比的条件、硬性条件 |
| `checkCompleteness`、`checkRepeats` | `check` 的不完整判定 |
| `oldResultsLoad` | 读仓库里的第一版基线，确认旧结果仍能加载 |

`BenchmarkTests.swift` 里的 `cer`、`anchors`、`emptyRatio`、`merge` 与"Benchmark comparison"一组测的是 Legacy 的类型（`Metric`、`BenchmarkRun`）。

**数据集**

| 测试 | 内容 |
|---|---|
| `datasets`（`ScoringTests.swift:194–210`） | `Bench.scenarios` 找到的场景恰好是 `["update-3day", "workday"]` 并通过校验；`stress/` 下恰好 8 个 JSON，都能解码成 `StressSpec`；`workday` 的三个标记的分类 |
| `ocrSamples`（`BenchmarkTests.swift:148`） | OCR 样本能解码 |

**评价器在真实存储上的行为**（会建 `AmaiDatabase`、经正式的 Bridge）

| 测试 | 内容 |
|---|---|
| `funnel`（`:229`） | 小场景按构造入库后，各事实在漏斗各级的状态；篡改证据后评分的反应 |
| `offlineEvaluators`（`:264`） | Retention、Accessibility、Attribution 在小场景上的分子与分母 |
| `generationEvaluators`（`:292`） | 测试直接向库里写"记忆生成的产物"，检查 Memory、Factuality、Attribution、Consistency 的计数 |
| `scriptedGeneration`（`:387`）、`PipelineComparisonTests.scriptedScenario` | 用脚本化的假执行器（`RunOptions.executorOverride`，`ScenarioRun.swift:154`）跑记忆生成 |
| `privacy`（`:441`） | 泄漏检测的整串与部分匹配；访问矩阵在真实存储上没有违规 |
| `tracing`（`:457`） | 旁听执行器记下读类工具的返回，不改变运行 |
| `evidencePerPair`、`qaUnscored` | 证据逐对计、问答未评分的处理 |
| `ObservationPipelineTests.screenTextReachesTheStoreWithoutAnyModel`、`BenchmarkCaptureTests.capture` | 感知到入库的整段，不需要模型 |

### 9.2 改造后哪些测试能证明"没有改变数字" [推测]

**能直接用的：** 纯评分与统计那一组不依赖取数方式，改造取数层之后应当原样通过。它们证明评分函数没有变。

**在新驱动下重跑、比较计数的：** `offlineEvaluators`、`funnel`、`generationEvaluators`、`privacy` 断言的是确定的分子与分母（例如保留 4/4、一跳可达 3/3、Hit@5 为 1/1）。让同一个测试分别跑在进程内的 Swift 实现与经协议的 Go Host 上，计数相同就是"取数层等价"在小场景上的证据。前提是测试里直接写库的部分（`generationEvaluators` 用 `run.database`）也改成经组 J 的测试入口。

**需要随数据集导出修改的：** `datasets` 断言 `stress/` 下恰好 8 个 JSON 并且每个都是 `StressSpec`。导出的场景文件如果放在同一目录，这条断言会失败。

**现有测试证明不了的：**

- 没有"同一份数据集、两种载体、测量逐条相等"的测试。这是 §3.4 建议新增的。
- 没有测试在 `workday` 或压力场景上固定数值。全量结果只由基线与 `check` 守护，而 `check` 的阈值是 2 个百分点或 10%，小于阈值的差别它看不到。要证明"数字没有变"，需要对不带模型的确定部分做逐值比较，不能只看 `check` 是否通过。
- 走正式采集器的部分受负载影响，逐值相等不是可靠判据（§5.6）。可靠的逐值比较只在 4 个 direct 压力实验，以及共享场景里 Bridge 之后的各级（给定同一批感知输出）。
- `compare` 不比较压力曲线、混淆矩阵、漏斗表与失败案例。这些要另写比较。

一种不依赖负载的对照方法：把一次运行里 `RecordingBatchSink` 记下的批次存下来，分别重放给 Swift 的 Bridge 与 Go 的 Host，再比较 Bridge 之后的全部测量。这把感知的不确定性排除在外。现有代码没有批次的存盘与重放，`SurfaceRecord` 只留了评分需要的文字。

---

## 10. 没能确认的事项

1. **`PrivacyClassDataset.swift` 的数据部分**（约 600 行字面量）没有逐条读。"生成确定"是根据它是静态字面量、文件里没有搜到随机数与 `Date()` 得出的。
2. **`MetricCatalog.swift`、`Report.swift`、`SyntheticScreen.swift`** 没有通读。68 个指标的 `definition` 里还有没有别的实现相关措辞，我只搜了几个关键词。
3. **`Tests/AmaiBenchmarkTests`** 只读了测试名与约 140 行正文。§9 对各测试内容的描述有一部分来自名字。
4. **存储层的 SQL** 没有逐条读。"派生数据的真实时间戳不影响现有指标"是根据 harness 用到的读取路径推出的。
5. **`GenerationPrompts.task(for:timeZone:)`** 没有读。提示词里有没有写"现在的时间"、取自哪里，没有确认。
6. **`invalidToolCalls`** 是否能从落库的诊断 JSON 里还原，没有确认。`toolCalls` 与 `cachedInputTokens` 在其中（`MemoryGenerationTask.swift:275–282`）。
7. **`DeferredRecognizer` 对主数据库的读写内容**没有读。
8. **Foundation 的两个解码行为**（`.iso8601` 不接受小数秒；`Int` 不接受 `1.0`）与 **Go 的默认编码行为**没有在这里运行验证。
9. **`proc_pid_rusage` 读另一个进程**所需的权限没有验证。
10. **问答、Judge 与 E11 的 token 消耗**不在 `result.json` 里，全量重录的总 token 只能给出记忆生成与读后分类两部分。
11. **不带模型运行 3 次重复的耗时**没有记录；`docs/benchmark.md:263` 的"约 10 分钟"是单次。
12. **Host 的协议与进程模型还没有定。** §1.5 的"产品 / 测试"划分、§2.4、§8 的替代手段都以 `audit-benchmark-history.md` A2.4 的前提为准：感知与脱敏在 Swift Client，入库、主数据库、记忆生成、助手在 Go Host。
