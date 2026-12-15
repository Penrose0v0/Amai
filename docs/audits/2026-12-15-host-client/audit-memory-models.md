# 审计：记忆生成、Agent 运行时、隐私分类、模型运行时与云端模型客户端

仓库 `/Users/huyang/Desktop/Coding/Amai`，HEAD `46af608`，只读审计（未构建、未运行、未读钥匙串）。

## 0. 方法与可信度

- A、B、F、G、H、I、J、K 各节：我逐行读完了 `Sources/AmaiAgent/`（除 `JSONValue.swift`、`ToolSchema.swift` 的校验细节只读了头部与 `coerced`）、`Sources/AmaiMemoryAgent/` 全部 22 个文件、`Sources/AmaiAgentMCP/` 全部、`Sources/AmaiAgentRelay/main.swift`、`Sources/Amai/MemoryGenerationEngine.swift`，以及 `AppModel.swift` 的装配段（225–460、740–890、1242–1267）。
- C（云端）、D（本地推理）、E（隐私）三节由三个分工子审计各自读完对应模块后写成，原文附在本文件后半部分。我抽查并确认了其中 6 条关键结论（见 0.1），其余条目我没有逐条复核，引用时请按"子审计结论"对待。
- 标注：**[已验证]** = 我本人在代码里读到；**[子审计]** = 子审计读到、我未复核；**[推测]** = 由代码推断、没有运行证实。
- 测试只读了测试函数名清单，没有读测试体，也没有运行。

### 0.1 我对子审计结论的抽查

| 结论 | 抽查结果 |
|---|---|
| mlx-swift-lm 是上游 `exact: "3.32.3"`，不是 fork | [已验证] `Package.swift:34` |
| `PrivacyClassificationWorker` 只在评测里构造 | [已验证] 唯一构造点 `Sources/AmaiPrivacyEval/PrivacyClassifierEvaluation.swift:168` |
| 云端客户端把 `URLError` 包成 `CloudError.network`，所以原生循环不重试 | [已验证] `CloudChat.swift:46-50`、`CloudTextClient.swift:134-135`；`NativeLoopExecutor.isTransientNetworkError`（`NativeLoopExecutor.swift:67-76`）只认 `URLError`；`MemoryGenerationEngine.swift:62,66` 用默认 `Configuration` |
| 钥匙串 service = `com.amai.app.<name>`，account = `api-key` 或 `credential`（chatgpt*） | [已验证] `KeychainStore.swift:16,27-28` |
| `InferenceGate.shared` 进程级单例；"最近 30 秒有交互" | [已验证] `InferenceGate.swift:16,90` |
| `LocalModelRuntime` 用静态表按标签存 `LocalModelHost`；空闲 300 秒卸载 | [已验证] `LocalModelRuntime.swift:15,81` |

---

## 1. 最重要的结论（供总报告直接引用）

1. **记忆生成的"宿主"已经是与模型无关的一层**。`AgentRunHost`（`AgentRunHost.swift:31`）是工具调用的唯一入口，预算、访问主体、参数校验、结果封装、审计都只有这一份；执行器只负责"让模型出下一步"。这层是纯逻辑（依赖 Foundation、CryptoKit、os 锁），可以用 Go 原样重写。[已验证]
2. **行为契约集中在三处**：工具目录（21 个工具的名称、schema、中文说明）、`MemoryWriter`（约 40 个拒绝代码）、`MemoryPolicy`（阈值）。三者都直接依赖 `AmaiStore` 的带访问主体的读接口与写接口。Go 重写时，`MemoryWriter` 与 Store 必须在同一进程或同一事务边界内，因为"先查重再写入"靠的是进程内串行，不是数据库约束。[已验证]
3. **提示词与所有给模型看的文字都是 Swift 源码里的中文字符串字面量**，没有资源文件，没有多语言版本；只有"输出语言"一行与小节名随记忆语言（zh/en/ja）变化。迁移时要逐字搬的不只是系统提示，还包括工具说明、参数说明、拒绝说明、宿主提示（见 B.3 清单）。[已验证]
4. **已有一条进程间协议，但它只在本机有效**：Claude 订阅走 `claude -p` 子进程 + Unix 套接字（0700 目录、0600 套接字、一次性令牌）+ `amai-agent-relay` 字节转发，协议是 MCP（官方 Swift SDK 0.12.1）。它不是网络协议，不能直接当作 Host–Client 协议用。[已验证]
5. **调度依赖四个只在本机才有的信号**：省电档（感知层的 `currentPowerProfile`）、助手最近 30 秒是否在用（`InferenceGate.shared`）、系统睡眠时钟（`clock_gettime_nsec_np`）、感知数据入库水位。Host 与采集端分开后，这四个信号要么由 Client 上报，要么失去意义（例如 Host 是常开服务器时"省电""睡眠"不再适用，但"入库水位"变成每设备一个）。[已验证]
6. **游标是全局的、不分设备**：四个游标名是固定字符串（`MemoryGenerationScheduler.swift:107-110`），`GenerationPlanner` 假设单一时间线、单一时区（`Dependencies.timeZone`，默认 `.current`）。多设备数据汇入后，"按本地日切日终""不越过入库水位"都要重新定义。[已验证]
7. **退避状态只在内存里**：`backoffUntil`、`sleepSeen`、`agentBusy`、`status` 都是 `MemoryGenerationScheduler` 的 actor 状态，进程重启即清零（`MemoryGenerationScheduler.swift:115-125`）。[已验证]

---

## A. 一次记忆生成运行的完整路径（问题 1）

### A.1 装配与触发

| 步骤 | 符号 | 位置 | 说明 |
|---|---|---|---|
| 创建调度器 | `MemoryGenerationRunner(dependencies:options:)`（`typealias` = `MemoryGenerationScheduler`） | `Sources/Amai/AppModel.swift:397-428`；别名在 `MemoryGenerationEngine.swift:78` | 只在非预览、无启动错误、主数据库可用时创建 [已验证] |
| 是否运行 | `syncMemoryGeneration()` | `AppModel.swift:837-861` | `settings.enabled && !showsOnboarding` 时 `scheduler.start()`，否则 `stop()` [已验证] |
| 启动前收尾 | `observationStore.closeInterruptedRuns(startedBefore:)` | `AppModel.swift:431-440` | 上次进程留下的 `running` 运行记录先关掉 [已验证] |
| 定时器 | `MemoryGenerationScheduler.start()` 里的 `Task` 循环 | `MemoryGenerationScheduler.swift:133-148` | 不是 `Timer`，是 `while !Task.isCancelled { runOnce(); Task.sleep }`。刚跑完一段（游标推进、兜底、空白段）睡 1 秒，否则睡 `Options.interval` = 120 秒 [已验证] |
| 用户发起 | `identifyPeople()` | `MemoryGenerationScheduler.swift:191-221`；UI 入口 `AppModel.swift:866-880` | 不在定时计划里，不动游标，不受 `shouldRun` 限制，但与定时运行互斥（`agentBusy`） [已验证] |

### A.2 `plan()` 的判断顺序（`MemoryGenerationScheduler.swift:239-351`）[已验证]

1. 取引擎 `deps.engine()` → `AppModel.memoryGenerationEngine()`（`AppModel.swift:800-804`）→ `MemoryGenerationEngineFactory.engine`（`MemoryGenerationEngine.swift:82-92`）。云端执行器的 `principalName` 不等于 `confirmedCloudEngine` 时返回 `.fallback(reason: "cloud engine not confirmed")`。
2. 按引擎选游标：Agent 用 `memory-generation.incremental` / `memory-generation.day-close`；兜底用 `memory-generation.fallback.incremental` / `.fallback.day-close`（`:107-110`，`:242-244`）。
3. 读系统累计睡眠时间，算出"上次查看之后睡了多久"（`:246-248`）。
4. 游标不存在时初始化：增量游标 = `now − initialBackfill`（默认 24 小时，App 从 `config.memoryGeneration.initialBackfillHours` 取，`AppModel.swift:399`）；日终游标 = 那一天的 0 点（`:256-268`）。
5. 入库水位 `deps.ingestedUntil()`：旧缓冲没读完时是旧缓冲的游标，否则是"现在"（`AppModel.swift:411-416`）；再与 `db.earliestPendingDeferredRecognition()` 取小（`:269-271`）。
6. `db.firstCaptureTime(atOrAfter:)` 分别取两条游标之后的第一条数据（`:272-273`）。
7. `GenerationPlanner.nextRun(...)` 返回 nil → `.idle`（`:276-279`）。
8. 引擎是 `.fallback`：增量段调用 `FallbackTimeline.fill`，日终段只推进游标（`:283-293`）。
9. 引擎是 `.agent`，依次检查（`:294-313`）：
   - 退避期内 → `.backingOff`；
   - `db.hasRecordedContent(from:to:)` 为假 → 只写规则占位、推进游标、返回 `.nothingToDescribe`（不调用模型，不受 `shouldRun` 限制）；
   - `deps.shouldRun()` 为假 → `.deferred`；
   - 上次查看之后系统睡过 ≥ `sleepTolerance`（1 秒）→ `.deferred`；
   - `agentBusy` → `.deferred`。
10. 构造 `MemoryGenerationTask` 并 `run`（`:314-323`）。
11. 结局处理（`:333-349`）：`outcome.advancesCursor` 为真 → 游标设为 `run.end`、清零失败计数；否则若不是 `cancelled`：运行期间系统睡过则不计失败；否则 `consecutiveFailures += 1`、`backoffUntil = now + 30 分钟`。

`shouldRun` 的实际内容（`AppModel.swift:236-243`）[已验证]：验证变体包恒真；`InferenceGate.shared.interactiveRecentlyActive()` 为真则假；电源档 `.performance`/`.balanced` 为真，`.saver`/`.paused` 为假。注释说明的档位含义是"电池低于 40%、低电量模式或过热"（`:233`）。

退避是固定的 30 分钟，不随连续失败次数增长；`consecutiveFailures` 只用于状态显示（`:345-346`）。[已验证]

### A.3 `GenerationPlanner`（`GenerationPlanner.swift:30-98`）[已验证]

纯函数，不读库不看钟。配置（`:31-42`）：`incrementalInterval` 20 分钟、`settleDelay` 3 分钟、`maxIncrementalSpan` 2 小时、`dayCloseGrace` 30 分钟。

- `horizon = min(now − settleDelay, ingestedUntil)`（`:64`）。
- 日终优先（`:67-79`）：日终游标之后第一条数据所在的那一天已结束、过了宽限期、`ingestedUntil ≥ dayEnd`，并且增量游标已过当天结束（或游标之后当天内没有数据）→ `GenerationRun(.dayClose, dayStart, dayEnd)`。
- 增量（`:83-96`）：起点是增量游标；游标与下一条数据相隔超过 20 分钟时起点跳到下一条数据。终点 = `min(horizon, start + 2h)`，不跨本地日界。不足 20 分钟且没到边界时返回 nil。

"一天"按 `calendar.timeZone = deps.timeZone` 划分（`MemoryGenerationScheduler.swift:249-251`）。[已验证]

### A.4 `MemoryGenerationTask.run`（`MemoryGenerationTask.swift:163-259`）[已验证]

1. 生成 `runUUID`，建 `RunReadLedger`、`RunEvidenceIndex`、`RunScope`、可选的 `RunReadClassifier`（`:165-170`）。
2. 建 `MemoryWriter`（`:173-176`）；`people` 模式把 `maxNewPeoplePerRun` 换成 60（`:172`）。
3. `GenerationTools.catalog(...)`（`:177-184`）；`people` 模式只留 `PersonTools.identificationToolNames` 里的 12 个。
4. `AgentRunRequest`：系统提示 `GenerationPrompts.system`、任务 `GenerationPrompts.task`、预算按模式（`:185-191`）。
5. `database.beginRun(AgentRunStart(...))`（`:192-196`）——运行记录在执行器开始之前登记。
6. `executor.run(request, onEvent:)`（`:199`）。
7. 收尾放在一个不继承取消的 `Task` 里（`:204-254`）：等读后分类排空（最多 120 秒）→ `writer.quiesce()` → 把宿主层拒绝的写入补进审计（只补 `invalid_arguments`、`refused`，`:304`）→ `GenerationCompletion.assess` → `database.finishRun` → 完成的非 people 运行清掉被覆盖的占位并写规则占位。

预算默认值（`:117-120`）：

| 模式 | maxSteps | maxTokens | maxWallClock |
|---|---|---|---|
| incremental | 40 | 600,000 | 10 分钟 |
| day_close | 80 | 1,500,000 | 30 分钟 |
| people | 120 | 1,500,000 | 30 分钟 |

其余取 `AgentBudgets` 的默认（`AgentExecutor.swift:49-67`）：`maxToolCalls = maxSteps × 4`、`modelCallTimeout` 120 秒、`toolCallTimeout` 30 秒、`maxToolResultCharacters` 12,000、`maxConsecutiveInvalidToolCalls` 3。源码注释写明这些是"初值，待评测"。

`GenerationCompletion.assess`（`MemoryGenerationTask.swift:55-73`）：必须有一次成功的"输入读取"（按模式的工具集，`:42-49`）；最后一次非读取调用如果是 `invalidArguments`/`unknownTool`，或 `toolError` 且拒绝代码在 `unformedWriteReasons`（`:35-39`）里，则判为 `incomplete`。不完整的运行在库里记为 `failed`，`error = task_incomplete:<原因>`（`:226-233`）。

### A.5 `AgentRunHost`（`AgentRunHost.swift`）[已验证]

| 职责 | 实现 | 位置 |
|---|---|---|
| 访问主体 | `principal = executor.principal`；`AgentExecutor.principal` 是协议扩展，`sendsDataOffDevice ? .cloudEngine(name) : .onDevice(name)`，执行器无法改写，也得不到 `.owner` | `AgentRunHost.swift:89`；`AgentExecutor.swift:221-226` |
| 步数 | `beginStep()`：先 `gate()`，再比 `maxSteps` | `:116-122` |
| 取消、墙钟、token | `gate()` 依次查已停止、取消、`deadline`、`usage.totalTokens ≥ maxTokens`；判定一旦作出不可撤销 | `:395-407` |
| 工具串行 | `toolRunning` + `toolWaiters` 的 FIFO 续体队列 | `:84-85`、`:460-475` |
| 参数解析与校验 | 上限 64 KB；空串当 `{}`；必须是对象；`schema.coerced` 再 `schema.validate` | `:478-503` |
| 工具超时 | `runBounded(timeout: toolCallTimeout, settleAfterTimeout: 写入类 2 秒)` | `:176-194`、`:290-294` |
| 结果封装 | `ToolResultRenderer.render`：先按字符预算截断再转义，放进 `<amai_tool_data>` 标记 | `ToolResultEnvelope.swift:104-140` |
| 连续无效调用 | 累计到 3 次 → `failed(invalidToolCalls)` | `:414-420` |
| 写入审计 | 每次写入类调用追加 `AgentWriteAudit` | `:434-441` |
| 诊断时间线 | `trace(kind, detail)`，上限 600 条，锁保护，可从任何线程写 | `:57-65`、`:200-213` |
| 结束 | `finish` 幂等；宿主已判停时以宿主为准 | `:333-385` |

工具抛出的错误不交给模型也不进日志，模型只看到"工具内部出错"（`:307-312`）。

### A.6 三种执行器 [已验证]

| 执行器 | 标识 | 文件 | 驱动方式 |
|---|---|---|---|
| `NativeLoopExecutor` | `native-loop` | `Sources/AmaiAgent/NativeLoopExecutor.swift` | 进程内 `ChatModel.stream`；消息列表只追加；默认 `maxOutputTokensPerCall` 4096、`temperature` 0.3、重试 2 次、退避 1 秒起翻倍（`:30-42`） |
| `ClaudeCodeExecutor` | `claude-code` | `Sources/AmaiAgentMCP/ClaudeCodeExecutor.swift` | `claude -p` 子进程，见 F 节 |
| `ScriptedExecutor` | `scripted` | `Sources/AmaiAgent/ScriptedExecutor.swift` | 按脚本发工具调用，测试与评测用；App 不装配它 |

原生循环的结束判定（`NativeLoopExecutor.swift:133-155`）：没有工具调用且有正文、且 `outputTokens < maxTokens` → `completed`。空响应或被长度截断 → 追加占位 assistant 消息与 `stalledNudge`，连续 2 轮则 `failed(noProgress)`。"是否被截断"只能从用量推断，因为 `ChatEvent.finished` 不带结束原因（`:134`）。

引擎与执行器的对应（`MemoryGenerationEngine.swift:43-68`）：

| 来源 | 执行器 | 是否包 `GatedChatModel` |
|---|---|---|
| `.local` | `NativeLoopExecutor(GatedChatModel(MLXChatModel(modelTag:, priority: .background)))` | 是（注释称本机请求原样通过） |
| `.claudeCode` | `ClaudeCodeExecutor(executable:, model:, relay: [relay.path], principalName: "claude-code:<model>")` | 否 |
| `.apiKey` | `NativeLoopExecutor(GatedChatModel(config.apiKeyClient(apiKey:)))` | 是 |
| `.chatgptPlan` | `NativeLoopExecutor(GatedChatModel(ChatGPTPlanClient(...)))` | 是 |

### A.7 工具 → `MemoryWriter` → `AmaiStore`

读取工具直接调用 `database.xxx(..., as: context.principal)`；写入工具只把参数装成 Draft 交给 `MemoryWriter`，由 `perform`（`MemoryWriter.swift:286-339`）走"排队 → 校验 → 提交点 → 不可取消的提交与审计"。详见 B 节。

### A.8 导出（与生成无耦合）[已验证]

`startMemoryExport`（`AppModel.swift:1247-1267`）：`Task.detached(priority: .utility)`，每 600 秒跑一次 `MemoryExporter(database:root:language:ledger:).run()`（实现在 `Sources/AmaiMemoryMigration/MemoryExporter.swift:68`）。它不由记忆生成触发，只按时间轮询。

---

## B. 工具目录、`MemoryWriter` 契约、提示词资产（问题 2、3）

### B.1 工具目录全集 [已验证]

顺序固定（模型看到的顺序与 `ToolCatalog.digest` 都依赖它，`AgentTool.swift:167`、`GenerationTools.swift:42-49`）。共 21 个；`people` 模式用其中 12 个（`PersonTools.swift:13-16`）。

| # | 工具 | 读/写 | 参数（必填加粗） | Store 接口 | 定义位置 |
|---|---|---|---|---|---|
| 1 | `get_perception_overview` | 读 | **from**、**to**、max_characters(800–20000，默认 6000) | `perceptionOverview(from:to:budget:as:)` | `OverviewTools.swift:18-63` |
| 2 | `search_observations` | 读 | keywords、match(all/any)、from、to、app、window_title、limit(1–50，默认 20)、offset | `searchObservations(_:as:)`、`shortObservationIds(_:)` | `ObservationTools.swift:50-125` |
| 3 | `get_observation` | 读 | **id**、offset | `observation(id:as:)` | `ObservationTools.swift:126-192` |
| 4 | `search_activities` | 读 | from、to、keywords、match、limit、offset | `searchActivities(_:as:)` | `ActivityTools.swift:18-67` |
| 5 | `get_activity` | 读 | **id** | `activity(id:as:)` | `ActivityTools.swift:68-98` |
| 6 | `upsert_activity` | 写 | id、**start**、**end**、**title**、summary、status(open/closed)、**privacy_level**、evidence | `MemoryWriter.upsertActivity` → `upsertActivity(_:links:by:)` | `ActivityTools.swift:99-132` |
| 7 | `search_memories` | 读 | keywords、match、categories、section、include_retired、unlinked_only、limit、offset | `searchMemories(_:as:)`、`people(linkedTo:as:)` | `MemoryTools.swift:51-127` |
| 8 | `get_memory` | 读 | **id** | `memory(id:as:)`、`people(linkedTo:as:)` | `MemoryTools.swift:128-162` |
| 9 | `get_memory_evidence` | 读 | **id**（记忆或活动）、offset | `evidence(of:as:)`、`observation(id:as:)`、`activity(id:as:)` | `MemoryTools.swift:163-256` |
| 10 | `create_memory` | 写 | **category**、**section**、**text**、**privacy_level**、**evidence**、people、subject、amount、currency、date、date_type | `MemoryWriter.createMemory` → `createMemory(_:links:by:)` 或 `addLinks`；随后逐人 `linkPerson` | `MemoryTools.swift:283-324` |
| 11 | `update_memory` | 写 | **id**、text、section、**privacy_level**、evidence、事实字段 | `updateMemory(id:_:links:by:)` | `MemoryTools.swift:325-350` |
| 12 | `merge_memories` | 写 | **keep**、**merge**(1–10) | `mergeMemories(keeping:merging:by:)` | `MemoryTools.swift:351-370` |
| 13 | `retire_memory` | 写 | **id**、**evidence** | `addLinks` + `retireMemory(id:by:)` | `MemoryTools.swift:371-389` |
| 14 | `search_person` | 读 | query、match、limit、offset | `searchPeople(_:as:)` | `PersonTools.swift:43-77` |
| 15 | `get_person` | 读 | **id**、offset | `person(id:as:)`、`memories(ofPerson:as:)` | `PersonTools.swift:78-118` |
| 16 | `create_person` | 写 | **name**、aliases、**relationship**、**connection**、organization、role、location、note、**privacy_level**、evidence、memories、distinct_from | `peopleNamed(_:as:)`、`createPerson(_:sources:memories:by:)` | `PersonTools.swift:128-161` |
| 17 | `update_person` | 写 | **id**、name、add_aliases、relationship、属性、**privacy_level**、evidence | `updatePerson(id:_:sources:by:)` | `PersonTools.swift:162-188` |
| 18 | `link_person_memory` | 写 | **person_id**、**memory_ids**(1–20) | `linkPersonMemory(personId:memoryId:by:)` | `PersonTools.swift:189-207` |
| 19 | `unlink_person_memory` | 写 | **person_id**、**memory_id** | `unlinkPersonMemory(personId:memoryId:by:)` | `PersonTools.swift:208-222` |
| 20 | `merge_person` | 写（只提建议） | **keep**、**merge**、**reason** | `proposePersonMerge(keeping:merging:reason:by:)` | `PersonTools.swift:223-243` |
| 21 | `classify_content` | 写 | **items**[{**ref**, **level** 0–3}]，最多 50 | `setBlockPrivacy(ids:level:basis:preservingUserChoice:)`、`setContextPrivacy(observationId:field:level:basis:preservingUserChoice:)` | `MemoryTools.swift:418-449`；`MemoryWriter+Classification.swift:17-136` |

各读取工具的共同行为（Go 端要保持）[已验证]：

- 所有查询带 `context.principal`；`StoreError.accessDenied` 变成 `access_denied` 失败说明。
- "不存在"与"无权读取"给同一句话（例如 `ObservationTools.swift:151-154`）。
- 分页在条目边界上停，并写明 `offset=…` 怎么继续（`ToolText.page`，`GenerationTools.swift:133-148`）。
- 读到的等级记入 `RunReadLedger`；读到的感知数据记入 `RunEvidenceIndex` 与 `RunReadClassifier`。
- 标识容错：`o:` 前缀、方括号、`p:`、全角冒号（`ObservationTools.swift:144`、`MemoryTools.swift:396-400`、`PersonTools.swift:250-256`）。
- 时间解析接受 ISO 8601 与四种本地格式；只给日期时上界取次日 0 点（`ObservationTools.swift:24-39`）。

Schema 方言（`ToolSchema.swift:1-20`）[已验证]：根必须是 object；未声明 `additionalProperties` 时按 false；不支持 `$ref`/`oneOf`/`pattern` 等，遇到未知关键字在定义时报错。有一处放宽：声明为"短字符串数组"的顶层字段收到字符串时，按 JSON 数组或按分隔符切开（`coerced`，`:203-221`）。

### B.2 `MemoryWriter` 的全部校验规则 [已验证]

执行框架（`MemoryWriter.swift:286-339`）：

- 一次只有一个写入在进行（`busy` + `waiters`，`:218-255`）。
- 提交点之前被取消：不写，审计记 `cancelled`。过了提交点：提交、审计在不继承取消的 `Task` 里做完。
- 每次进入校验的写入在 `agent_run_write` 里恰好留一条记录（`recordRunWrite`）。
- 作者固定为 `.agent(run: run.id)`（`:192`）。
- Store 的拒绝经 `translating` 变成代码：`user_protected`、`evidence_not_found`、`not_found`、`store_rejected`（`:383-395`）。

**通用规则**

| 规则 | 拒绝代码 | 位置 |
|---|---|---|
| 等级必须在 0–3 | `invalid_privacy_level` | `MemoryWriter.swift:409-414` |
| 等级继承：声明的等级作为下限 `.inherited(floor:)`，Store 再与关键证据取高；写入后读回实际等级告诉模型 | （不拒绝） | `MemoryWriter.swift:416-435`；`MemoryWriter+Activities.swift:47,60-61` |
| 文字先 `flatten`（换行、制表符变空格，去开头 `- `） | — | `MemoryText.swift:13-29` |
| 文字不得为空 | `empty_text` | `MemoryWriter.swift:448-451` |
| 不得含控制字符、U+2028/2029、双向控制符 | `invalid_text` | `MemoryWriter.swift:452-454`；`MemoryText.swift:33-40` |
| 不得超长（拒绝而不是截断） | `text_too_long` | `MemoryWriter.swift:455-457` |
| 不得含凭据（`SecretRedactor.redact(text).count > 0`） | `contains_secret` | `MemoryWriter.swift:458-460`；`MemoryText.swift:44-46` |
| 不得照抄证据：文字 ≥ 40 字符时，连续 ≥ 12 字符与证据原文相同的部分占比 ≥ 0.7 | `copies_evidence` | `MemoryWriter.swift:465-474`；`MemoryText.swift:107-128`；阈值 `MemoryPolicy.swift:50-52` |
| 没有读取授权 | `access_denied` | `MemoryWriter.swift:298-299` |

**证据规则**（`resolveEvidence`，`MemoryWriter.swift:502-581`）

| 规则 | 拒绝代码 |
|---|---|
| 引用必须解析为 `b:数字`、`o:标识`、`a:UUID`（`EvidenceRef`，`RunEvidence.swift:19-51`） | `invalid_evidence_ref` |
| 感知数据必须以本次主体读得到 | `evidence_not_found` |
| 内容块必须已在 `RunEvidenceIndex` 里（读取工具给过，或同一次调用里带了它所在的 `o:`） | `evidence_unverified` |
| 内容块此刻仍读得到 | `evidence_not_found` |
| 含不可读内容的感知数据不能整条引用 | `evidence_partially_hidden` |
| 活动不能引用活动；占位活动不能当证据 | `evidence_kind_not_allowed` |
| 已同时引用了其中内容块的 `o:` 只作定位，不建关联 | — |
| 长期记忆与人物不得引用输入框草稿（`AttributionMarks.isDraft`） | `evidence_draft`（`MemoryWriter+Memories.swift:512-519`） |

**活动**（`MemoryWriter+Activities.swift`）

| 规则 | 拒绝代码 | 位置 |
|---|---|---|
| 时间可解析 | `invalid_time` | `:13-15` |
| 标题 ≤ 80、摘要 ≤ 600（可空） | `text_too_long` 等 | `:17-18` |
| 更新时目标必须读得到 | `not_found` | `:25-31` |
| `end > start` | `invalid_time_range` | `:90-92` |
| 至少 60 秒 | `too_short` | `:94-96` |
| 范围在 [运行开始 − 12 小时, 运行结束] 内且与运行有交集；被更新的活动原范围同样受限 | `outside_run_range` | `:97-110` |
| 新建必须有证据 | `missing_evidence` | `:35-37` |
| 与已有正式活动的重叠 ÷ 较短一方 ≥ 0.5（占位活动不算） | `overlaps_existing` | `:114-135` |
| 该时段已被用户删除（Store 返回墓碑） | `tombstoned` | `:54-59,74-75` |
| 用户改过的活动：Store 返回 `.userEditKept`，只接受时间延长与新证据 | （接受，附说明） | `:69-73` |
| `day` 由代码按开始时刻的本地日算出 | — | `:138-145` |
| `category` 工具不提供；新建记 `other` | `unknown_activity_category`（仅内部调用可能触发） | `:19-22,46` |

**长期记忆**（`MemoryWriter+Memories.swift`）

| 规则 | 拒绝代码 | 位置 |
|---|---|---|
| 分区是六个之一，且主体在该分区有读取授权 | `unknown_category` / `access_denied` | `:259-269` |
| 文字 ≤ 160 | `text_too_long` | `:15` |
| 新建必须有证据 | `missing_evidence` | `:17-20` |
| 小节：非 work 分区必须是推荐小节（任一语言名或键都认，写入当前语言名） | `unknown_section` | `:300-307`；小节表 `MemoryPolicy.swift:114-151` |
| work 小节 = 项目名：≤ 40 字符、非空、不含凭据、不是"变更记录" | `invalid_project_name` | `:308-317` |
| 一次运行最多新建 3 个 work 项目 | `too_many_new_projects` | `:320-325` |
| `subject == "unclear"` | `unclear_subject` | `:382-387` |
| health 的诊断措辞只能在 `diagnoses` 小节 | `diagnosis_wording` | `:388-396`；正则 `MemoryText.swift:133-136` |
| social 不得有性格、动机、情绪、关系好坏的判断（引号内不算） | `social_inference` | `:397-406`；正则 `MemoryText.swift:185-203` |
| finance 提到金额时必须有 amount、currency(3 大写字母)、date(YYYY-MM-DD)、date_type；文字里补日期与币种，写结构化字段 `amount`/`cur`/`txn` 或 `asof` | `finance_fields_required` | `:411-435` |
| 去重：规范化后同文 → 不新建，证据并入已有条目（受用户保护的也可以） | （接受，operation=`link`） | `:35-44`、`:453-477` |
| 去重：同分区互相覆盖 ≥ 0.8 | `near_duplicate` | `:45-49` |
| 去重：work/goals/social/health/finance 之间互相覆盖 ≥ 0.8（general 不参与） | `duplicate_in_other_category` | `:50-54`；`MemoryPolicy.swift:111` |
| 每小节有效条目 < 40 | `section_full` | `:353-368` |
| 更新：目标读得到、未被合并、仍有效 | `not_found` / `merged` / `not_active` | `:272-283` |
| 更新：既无内容变化也无证据 | `nothing_to_change` | `:116-118` |
| 更新：用户保护的记忆不能改内容，只能补证据 | `user_protected` | `:119-123` |
| 更新：改文字必须有证据 | `missing_evidence` | `:124-127` |
| 更新后与他条重复 | `near_duplicate` / `duplicate_in_other_category` | `:138-151` |
| 合并：keep 与 merge 不重复、非空 | `merge_invalid` | `:188-190` |
| 合并：任何一方受用户保护 | `user_protected` | `:194-196` |
| 合并：必须同分区同小节 | `merge_different_section` | `:198-200` |
| 撤下：受用户保护不行；必须有证据 | `user_protected` / `missing_evidence` | `:228-234` |
| 防大量丢失：一次运行撤下 + 合并总数 ≤ 20；某分区基数 ≥ 4 时，撤下后剩余不得少于一半 | `too_many_removals` | `:482-504` |

去重候选的取法也是契约的一部分 [已验证]：`SearchTerms.queryTerms(text)` 取前 64 个词，`match = .any`，`limit = 40`，再逐条算覆盖率（`:453-463`）。覆盖率 = 相邻"单位"二元组的命中比例，拉丁字母数字整词为一个单位、其他文字逐字，计算前去掉日期与"用户表示"类框架（`MemoryText.swift:56-96`）。

**人物**（`MemoryWriter+People.swift`）

| 规则 | 拒绝代码 | 位置 |
|---|---|---|
| `connection` 必须是 interaction / relationship | `not_a_contact`（content_only）、`invalid_connection` | `:80-90` |
| 名称与别名 ≤ 60；别名 ≤ 8 个 | `text_too_long`、`too_many_aliases` | `:91-95` |
| 属性键只能是 relationship、organization、role、location、note；值 ≤ 80 | `invalid_attribute` | `:346-357` |
| relationship 与 note 里不得有判断 | `social_inference` | `:98,353,360-367` |
| 必须有依据（证据或记忆） | `missing_evidence` | `:108-113` |
| 一次运行新建人物 ≤ 8（people 模式 ≤ 60） | `too_many_new_people` | `:114-119` |
| 有同名或同别名档案且未在 `distinct_from` 里列出 | `possible_duplicate` | `:121-134` |
| 用户删除过这个名字的档案 | `user_deleted` | `:388-392` |
| 更新：受用户保护不能改内容；改内容必须有证据 | `user_protected`、`missing_evidence` | `:178-187` |
| 关联：记忆必须读得到且有效；用户解除过的关联跳过，全部被拒时整体拒绝 | `not_found`、`not_active`、`user_protected` | `:215-255`、`:335-344` |
| 解除关联：用户建立的不能解除；本来没关联 | `user_protected`、`not_linked` | `:257-283` |
| 合并建议：同一份档案；用户否决过的一对 | `same_person`、`user_protected` | `:288-318` |
| 档案已并入别的档案 | `merged` | `:328-330` |

**分类回写**（`MemoryWriter+Classification.swift`）

| 规则 | 拒绝代码 | 位置 |
|---|---|---|
| items 非空、≤ 50 | `classification_empty`、`too_many_items` | `:19-24` |
| ref 只能是 `b:` 或 `o:` | `invalid_evidence_ref`、`evidence_kind_not_allowed` | `:28-39` |
| 同一项多次出现取较高等级 | — | `:76,90` |
| 个别条目读不到时其余照常生效；全部读不到才拒绝 | `evidence_not_found`、`evidence_unverified` | `:57-95` |
| 依据写成 `PrivacyBasis.auto(version: "llm:<模型标识>")`；`preservingUserChoice: true` | — | `:98,109,120` |

### B.3 提示词资产清单（问题 3）[已验证]

全部是 Swift 字符串字面量，正文语言是简体中文。没有英文或日文版本的提示词；随记忆语言变化的只有输出语言一行与小节名。

| 资产 | 位置 | 规模 | 随语言变化 |
|---|---|---|---|
| 工具结果规则（所有执行器的系统提示前缀） | `AgentPrompts.toolResultRules`，`Sources/AmaiAgent/ToolResultEnvelope.swift:152-163` | 12 行 | 否 |
| 记忆生成系统提示 | `GenerationPrompts.system(language:autoClassifiesReads:)`，`Sources/AmaiMemoryAgent/GenerationPrompts.swift:19-118` | 约 100 行；整个文件 16,278 字节 | 仅第 116 行的输出语言 |
| 提示词版本号 | `GenerationPrompts.version = "2026-12-06.4"`，`:12` | — | — |
| 两条分类规则（二选一嵌入系统提示） | `manualClassificationRule` / `autoClassificationRule`，`:14-15` | 各 1 句 | 否 |
| 三种任务说明 | `GenerationPrompts.task(for:timeZone:)`，`:120-168` | people 约 17 行、incremental 约 10 行、dayClose 约 11 行 | 否 |
| 等级含义（嵌入系统提示） | `ToolText.levelMeaning`，`GenerationTools.swift:93` | 1 个长段落 | 否 |
| 六个主题的等级例子 | `ToolText.levelExamples`（取 `PrivacyTopicExamples` 的 `.zh`），`GenerationTools.swift:96-104` | 6 行 | 取中文字段 |
| 21 个工具的说明与参数说明 | B.1 表中各位置 | — | `create_memory` 的小节清单随语言（`MemoryTools.sectionGuide`，`MemoryTools.swift:15-22`） |
| 小节名三语表 | `MemorySections`，`MemoryPolicy.swift:114-151` | 5 个分区 27 个小节 | 是 |
| 空转提醒与占位 | `NativeLoopExecutor.stalledNudge`、`emptyResponsePlaceholder`，`NativeLoopExecutor.swift:82-89` | 2 句 | 否 |
| 宿主提示（截断、图像省略、未执行、超时、取消） | `ToolResultEnvelope.swift:123-145`；`AgentRunHost.swift:252-321,486-500,505-514` | 约 15 句 | 否 |
| 证据标记图例 | `AttributionMarks.legend` 及 `〔AX〕`、`〔输入框〕`、`·焦点`，`ObservationTools.swift:203-204,228-238` | — | 否 |
| 全部拒绝说明 | `MemoryWriter*.swift` 各 `WriteRejection(...)` | 约 60 条 | 仅 finance 追加的日期后缀（`MemoryWriter+Memories.swift:427-429`） |
| 兜底时间线的标题与摘要 | `FallbackTimeline.describe`，`FallbackTimeline.swift:174-206` | 约 8 句 | 是（三语） |
| 隐私分类标准与分类器提示 | `Sources/AmaiPrivacy/PrivacyStandard.swift`、`PrivacyClassifier.swift` | 见 E.2 [子审计] | 见 E.2 |

`promptDigest`（实际系统提示的 SHA-256）与 `toolsDigest` 写进每条运行记录（`MemoryGenerationTask.swift:195`、`AgentRunHost.swift:97`）。Go 端逐字保留后，这两个摘要应当与 Swift 端相同，可以直接用来验收。`toolsDigest` 的算法在 `AgentTool.swift:195-204`：按工具顺序把名称、读写标记、说明、键排序后的 schema 各加一个 0 字节送入 SHA-256。[已验证]

---

## F. Claude 订阅：`ClaudeCodeExecutor`、内部 MCP 入口、转接进程（问题 4 的一部分）[已验证]

### F.1 子进程（`ClaudeCodeExecutor.swift:38-189`）

- 可执行文件由 `ClaudeCodeLocator.locate(configured:)` 找到（`MemoryGenerationEngine.swift:52`，定位逻辑在 AmaiCloud，见 C.4 [子审计]）。
- 参数（`:61-70`）：`-p --output-format stream-json --verbose --model <m> --system-prompt <实际系统提示> --tools "" --mcp-config <JSON> --strict-mcp-config --allowedTools mcp__amai --permission-mode dontAsk --no-session-persistence --setting-sources project --disable-slash-commands`。
- 任务说明经 stdin 写入后关闭（`:95-96`）；系统提示在 argv 里。
- 工作目录是临时目录下新建的 `amai-claude-<UUID>`，结束时删除（`:49-51`）。
- 环境只保留 `HOME USER LOGNAME TMPDIR LANG`，`PATH` 设为可执行文件所在目录加系统目录；不传 `ANTHROPIC_API_KEY`（`:217-225`）。
- 没有传 `--max-turns`；步数上限靠宿主：每条新的 assistant 消息 `beginStep()`，被拒绝就 `process.terminate()`（`:134-140`）。
- 用量：按消息 id 合并，取该消息最后报告的 usage；输入 = `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`（`:379-384`）。
- 看门狗：墙钟到时 `terminate`（`:99-107`）；每 60 秒无进展记一条 `stall`（`:110-122`）；全部调用已回复而 CLI 仍在等结果超过 120 秒，判为 `ToolResultNotDelivered`（`:145-154`）。
- 结局映射（`:177-188`）：`result.subtype == "success"` → completed；`error_max_turns` → maxSteps；其余 → `failed(modelError)`。
- stderr 一直读掉，只计字节数，内容不进任何记录（`:86-94`）。

### F.2 内部 MCP 入口（`InternalMCPEndpoint.swift`）

- 传输：`mkdtemp` 在 `NSTemporaryDirectory()` 下建目录，`chmod 0700`；套接字文件名 `s`，`chmod 0600`；`AF_UNIX`/`SOCK_STREAM`，`listen(fd, 1)`（`:32-52`）。不是 TCP，没有端口。
- 鉴权：令牌是两个 UUID 字符串相连（`:30`）；连接后第一行必须等于令牌，最多读 256 字节，不符即断开（`:67-71`、`:145-155`）。只 `accept` 一次。
- 协议：MCP（`modelcontextprotocol/swift-sdk` 0.12.1，`Package.swift:42`），`Server(name: "amai-internal", version: "1")`，只实现 `ListTools` 与 `CallTool`（`:85-102`）。
- `CallTool` 把参数重新编码成 JSON 字符串，调用 `host.invoke(id: UUID, name:, argumentsJSON:)`，结果是一段 text 加可选的 base64 JPEG；`isError = outcome != .ok`（`:133-142`）。
- 发送缓冲调到 1 MiB（`:79-80`）；用 `SerializedTransport` 保证回复不交错（`SerializedTransport.swift:13-70`，注释记录了 2026-11-28 的交错事故）。
- 令牌与套接字路径作为转接进程的命令行参数写进 `--mcp-config`（`ClaudeCodeExecutor.swift:53-55`）。同一用户的其他进程能在进程列表里看到它们；套接字本身也只对同一用户可达。[已验证事实；风险判断为推测]

### F.3 转接进程（`Sources/AmaiAgentRelay/main.swift`、`InternalMCPRelay.run`，`InternalMCPEndpoint.swift:159-195`）

`amai-agent-relay <套接字> <令牌>`：连接套接字，写一行令牌，然后在 stdin/stdout 与套接字之间用 64 KiB 缓冲原样转发。不解析内容，不写日志。随 App 打包在 `Contents/MacOS`（`MemoryGenerationEngine.swift:37-41`）；不在 bundle 里运行时 Claude 订阅引擎不可用（`:53`）。

### F.4 这条路径不经过外发闸门

`ClaudeCodeExecutor` 直接把 `host.invoke` 的文本交给 MCP，没有 `GatedChatModel`（`MemoryGenerationEngine.swift:55-57`）。L4 由 Store 按 `.cloudEngine` 主体过滤，凭据在 Bridge 入库时已涂掉；闸门在发送前的第二次凭据替换在这条路径上不存在。[已验证代码路径；是否构成实际泄露面未验证]

---

## G. 运行记录、读取账本、兜底时间线、影子合并、通用与专用（问题 10、11、12）

### G.1 运行记录 [已验证]

- `AgentRunRecord`（`AgentRunRecord.swift:42-95`）：运行标识、执行器、模型、主体、三个摘要（系统提示、任务、工具目录）、状态、失败类别、错误类型名、步数、用量、起止时间、工具统计、写入审计、逐步结构 `stepTrace`、诊断时间线 `executorTrace`。按设计不含提示词、参数、结果、模型输出。
- 落库分两处：`beginRun`/`finishRun` 写 `agent_run`（状态、步数、输入输出 token、读到的最高等级、错误类别、`diagnostics` JSON）；`recordRunWrite` 写 `agent_run_write`（`MemoryGenerationTask.swift:192-235`、`MemoryWriter.swift:374-380`）。
- `diagnostics` 的结构：`MemoryGenerationTask.Diagnostics`（`MemoryGenerationTask.swift:262-273`）。

### G.2 `RunEvidenceIndex`（`RunEvidence.swift:81-105`）[已验证]

一次运行内"内容块 → 所在感知数据"的映射，容量 50,000，超出整体清空。作用是防止模型凭印象填一个真实存在的小整数块号：引用前必须先被读取工具给出，或在同一次写入里带上所在的 `o:`。只存对应关系，每次写入仍带主体重读。存在的原因是 Store 没有"按主体读单个内容块"的接口（`:74-75`）。

### G.3 `RunReadLedger`（`RunReadLedger.swift:9-20`）[已验证]

累计本次运行读到的最高等级与是否读到未分类内容，只用于 `agent_run` 的 `read` 字段与事后审计。它不决定派生数据的等级。

### G.4 `RunReadClassifier`（`RunReadClassifier.swift:27-78`）[已验证]

"读到才分类"的队列：只排入工具实际返回给模型的感知数据与概览摘录；去重；同一时间只发一个分类请求，排队期间读到的并进下一批；不阻塞读取；运行结束时 `drain` 最多等 120 秒。App 里注入的是 `PrivacyClassificationService.classify(observations:trigger:principal:)` 与 `classify(blocks:trigger:)`（`AppModel.swift:419-425`），仅当分类器可用时注入；不可用时提示词改为要求模型用 `classify_content`（`MemoryGenerationTask.swift:175,186`）。

### G.5 `FallbackTimeline` 的现状 [已验证]

在用，不是遗留。三个调用点：

1. 没有可用引擎时写占位活动（`MemoryGenerationScheduler.swift:285-289`）。
2. 有引擎但该时段没有采到内容时，只写规则占位（`:298-303`）。
3. 每次完成的 Agent 运行之后写空闲与隐私暂停段（`MemoryGenerationTask.swift:243-244`）。

三种来源：`fallback:overview`、`rule:idle`、`rule:privacy`（`FallbackTimeline.swift:21-24`）。读取主体是 `.onDevice("fallback-timeline")`（`:52`），查已有活动时用 `.owner`（`:75`）。文字三语。

### G.6 `ShadowReconciliation` 的现状 [已验证]

不在日常运行路径上，但也不是死代码：它是 v0.2.x → v0.3.0 升级迁移的一步。调用点：`Sources/AmaiUpgrade/UpgradeMigration.swift:666-667`、`Sources/AmaiStoreCLI/main.swift:135`（恢复归档）、`MemorySwitchCommand.swift`。Go 重写不需要它，除非 Go Host 也要承担旧版本数据的迁移。

### G.7 通用能力与记忆生成专用的划分 [已验证]

| 模块 | 性质 | 依据 |
|---|---|---|
| `Sources/AmaiAgent/` 全部 | 通用 Agent 运行时：执行器协议、预算、工具目录与 schema、结果封装、运行记录、原生循环、脚本执行器 | 只依赖 `AmaiCore`（`Package.swift:101`）；不知道 Store、记忆、活动 |
| `Sources/AmaiAgentMCP/` | 通用：把任意 `ToolCatalog` 投影成 MCP，驱动 Claude Code CLI | 只依赖 `AmaiCore`、`AmaiAgent`、MCP SDK（`Package.swift:198-199`） |
| `Sources/AmaiMemoryAgent/` | 记忆生成专用 | 依赖 `AmaiStore`；工具、写入校验、提示词、调度、游标 |

`AmaiAgent` 里带有记忆生成痕迹的地方只有文字：`AgentPrompts.toolResultRules` 说"你通过工具读取和写入用户的个人数据"，宿主提示是中文。访问主体只有 `.cloudEngine` 与 `.onDevice` 两类，这是为"Amai 自己的引擎"设计的；未来独立的 Agent 调度与执行系统如果要以下游主体身份运行，这里需要扩展。[已验证事实；后半句是推测]

当前的"Agent"能力边界 [已验证]：单任务、单轮对话、无子 Agent、无计划或记忆压缩、无人工审批、工具全部进程内、一次运行一个主体。这与通用的 Agent 调度执行系统相距很远，两者不应在总报告里混为一谈。

---

## H. 并发模型与进程内共享状态（问题 8）、平台依赖（问题 9）

### H.1 并发构件 [已验证]

| 构件 | 类型 | 取消与超时 |
|---|---|---|
| `MemoryGenerationScheduler` | actor；内部一个长循环 `Task` | `stop()` 取消循环并等它结束（`:151-156`） |
| `AgentRunHost` | actor + 两把 `OSAllocatedUnfairLock`（取消标志、诊断） | `cancel()` 是 nonisolated，可从任何线程调用 |
| `BoundedCall` | 锁 + 续体；不等被包住的调用配合 | 超时、取消立即返回，被包住的任务在后台跑完后丢弃结果（`BoundedCall.swift:11-16`） |
| `MemoryWriter` | actor + FIFO 续体队列 | 提交点之后在不继承取消的 `Task` 里完成 |
| `RunEvidenceIndex`、`RunReadLedger`、`RunReadClassifier` | actor | — |
| `InternalMCPEndpoint` | `@unchecked Sendable` + `NSLock`；accept 在专门的 `Thread` 上 | `stop()` 用 `shutdown` 让 accept 返回 |
| `ClaudeCodeExecutor` | struct；一个读 stderr 的 `Thread`、两个监视 `Task` | `process.terminate()`，10 秒后 `SIGKILL` |

Go 端对应物都是标准做法（goroutine、`context`、互斥锁、带缓冲的 channel）。需要特别保留的语义有三条：工具严格串行；写入类工具超时后再等 2 秒取真实结果；提交点之后不可取消。

### H.2 进程内的隐式协调，拆分后会断的地方

| 协调 | 现在怎么做 | 拆分后的影响 |
|---|---|---|
| 记忆生成让位于助手 | `shouldRun` 读 `InferenceGate.shared.interactiveRecentlyActive()`（`AppModel.swift:238`）[已验证] | 助手在 Client、记忆生成在 Host 时，这个信号不再共享。如果推理也不在同一台机器上，让位本身可能不再需要 [推测] |
| 本机模型权重共享 | `LocalModelRuntime` 的静态表按标签存一份（`LocalModelRuntime.swift:15`）[已验证]；记忆生成用 `priority: .background`（`MemoryGenerationEngine.swift:50`）[已验证] | 依赖同一进程。详见 D.1、D.9 [子审计] |
| 定时运行与"识别人物"互斥 | `agentBusy`（actor 状态）[已验证] | Host 上要换成持久的锁或队列 |
| 读后分类去重 | `PrivacyClassificationService` 的进程内表 [子审计，E.3.5] | App、助手、每个 `amai-mcp` 进程各有一份，互不通信 |
| 云端授权同步 | `syncMemoryGeneration` 在设置变化时调用 `CloudEngineGrant.sync`（`AppModel.swift:837-850`）[已验证] | 设置在 Client 改、授权表在 Host，需要显式的协议消息 |
| 配置现取 | `engine`、`language`、`readClassification` 都是每次运行前调用的闭包（`MemoryGenerationScheduler.swift:32-41`）[已验证] | 这一点对拆分友好：换成 RPC 或配置快照即可 |

### H.3 平台依赖清单（我审的部分）[已验证]

| 文件或模块 | 依赖 | 性质 |
|---|---|---|
| `AmaiAgent/*` | Foundation、CryptoKit（SHA-256）、os（`OSAllocatedUnfairLock`、`Logger`） | 纯逻辑，可直接重写 |
| `AmaiMemoryAgent/*` | Foundation（`NSRegularExpression`、`DateFormatter`、`Calendar`）、CryptoKit、os；`AmaiStore`；`AmaiCore.SecretRedactor`、`SearchTerms`、`DraftGeometry` | 纯逻辑，但要注意三点：见下 |
| `AmaiCore/AmaiClock.swift` `SystemSleepTime` | Darwin `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW / CLOCK_UPTIME_RAW)` | macOS 专有；不是 IOKit 通知 |
| `AmaiAgentMCP/InternalMCPEndpoint.swift` | Darwin BSD 套接字、`System.FileDescriptor`、MCP Swift SDK | POSIX，Go 可重写；MCP 要换 Go SDK |
| `AmaiAgentMCP/ClaudeCodeExecutor.swift` | `Foundation.Process`、`Pipe`、`Thread`、`kill` | Go 的 `os/exec` 可替代；前提是 Host 所在机器装有 `claude` 并已登录 |
| `Amai/AppModel.swift` 的装配 | 感知层电源档、`InferenceGate`、`Bundle.main` | 只在 Client 有意义 |

移植 `AmaiMemoryAgent` 时要逐字节对齐的三处 [已验证事实；移植难度为推测]：

1. 字符语义。长度上限按 Swift 的 `Character`（扩展字形簇）计数（`text.count`，例如 `MemoryWriter.swift:455`）；`MemoryText.normalize` 用 `Character.isLetter/isNumber`；`ToolResultEnvelope.escape` 用 Unicode 属性 `isDefaultIgnorableCodePoint` 与 `generalCategory == .format`。Go 的 `len`、`utf8.RuneCountInString` 都不等价。
2. 正则。`socialSources` 里有负向前瞻 `为人(?!民)`（`MemoryText.swift:186`），Go 标准库 `regexp` 不支持；`\b` 在中日文边界上的行为也要核对。
3. 日期。工具接受的时间格式与"只给日期时上界取次日 0 点"的规则（`ObservationTools.swift:24-39`）。

---

## I. 测试覆盖概览（问题 13）

只统计了测试函数名，没有读测试体。数量来自 `grep '@Test|func test'`。

| 测试文件 | 测试数 | 作为 Go 行为规格的价值 |
|---|---|---|
| `Tests/AmaiAgentTests/ExecutorContract.swift` + `ExecutorContractTests.swift` | 16 | 最高。一套与执行器无关的契约（预算、超时、取消、无效调用、边界伪造、截断、主体、审计、只追加、摘要一致），可直接作为 Go 执行器的验收清单 |
| `AgentRunHostTests.swift` | 19 | 高：串行、停止不可撤销、幂等结束、写入超时后的真实结果、拒绝代码清洗 |
| `NativeLoopExecutorTests.swift` | 29 | 高：重试、空转提醒、截断判定、调用标识去重 |
| `ToolSchemaTests.swift` | 26 | 高：schema 方言逐条 |
| `ToolResultEnvelopeTests.swift` | 10 | 高：转义与不可见字符 |
| `AmaiMemoryAgentTests/MemoryWriteTests.swift` | 19 | 高：B.2 记忆规则 |
| `ActivityWriteTests.swift` | 17 | 高：B.2 活动规则 |
| `AccessAndPrivacyTests.swift` | 16 | 高：主体、等级继承、分类回写 |
| `PersonToolsTests.swift` | 13 | 高：人物规则 |
| `ProtectionAndInjectionTests.swift` | 7 | 高：用户保护与提示注入 |
| `MemoryTextTests.swift` | 13 | 高：纯函数，可做表驱动 |
| `GenerationPlannerTests.swift` | 11 | 高：纯函数 |
| `MemoryGenerationSchedulerTests.swift` | 15 | 高：游标、退避、睡眠、授权同步 |
| `MemoryGenerationTaskTests.swift` | 10 | 高：提交点前后取消、重跑不重复 |
| `FallbackTimelineTests.swift` | 7 | 中 |
| `AttributionMarksTests.swift`、`ObservationToolsTests.swift`、`OverviewAndAccessibilityToolTests.swift`、`ShortObservationIdTests.swift` | 6+5+3+2 | 中：输出文本格式 |
| `ShadowReconciliationTests.swift` | 3 | 低（迁移专用） |
| `AmaiAgentMCPTests/*` | 5+4+1 | 中：子进程与套接字行为，Go 需重写而非移植 |
| `AmaiPrivacyTests`、`AmaiCloudTests`、`AmaiInferenceTests` | 见 E.9、C.10、D.11 [子审计] | — |

没有看到针对真实 `claude` CLI 的测试（函数名 `aMissingExecutableFailsCleanly` 等提示用的是替身可执行文件）。[推测]

---

## J. 文档与代码不一致、遗留路径、潜在问题（问题 14）

### J.1 文档或注释与代码不一致 [已验证]

| 位置 | 文档或注释说 | 代码实际 |
|---|---|---|
| `docs/refactor-plan.md` §5.5 | `run` 返回 `AsyncThrowingStream<AgentEvent, Error>` | `run(_:onEvent:) async -> AgentResult`，不抛错（`AgentExecutor.swift:218`） |
| 同上 | 有 `get_observation_image` 工具 | 没有任何返回图像的工具；`supportsImageToolResults` 与图像渲染路径存在但无人使用 |
| 同上 | "工具结果先经过 `EgressGate`" | 原生循环靠包在模型外的 `GatedChatModel`；Claude Code 路径没有闸门（F.4） |
| 同上 §5.6 | 内部入口"回环地址 + 随机端口 + 一次性令牌（或 stdio 转接）" | 只实现了 Unix 套接字 + stdio 转接 |
| 同上 §5.5 | `AmaiAgent` 负责调度、提示词、游标 | 这些在 `AmaiMemoryAgent`；`AmaiAgent` 只有运行时 |
| `AgentTool.swift:7` | "投影二（尚未实现）" | 已在 `AmaiAgentMCP` 实现 |
| `MemoryGenerationScheduler.swift:6` | "P5 影子模式" | 已是 v0.3.0 的正式路径 |
| `ToolSchema.swift:19` | "不做类型转换" | `coerced` 对短字符串数组做字符串到数组的转换（`:203-221`） |
| `classify_content` 的 `level` 参数说明 | "含义见工具说明" | 含义在系统提示里（`MemoryTools.swift:435`） |
| `get_activity` 的说明 | 返回"分类" | 输出里没有分类（`ActivityTools.swift:92-97`） |
| `docs/memory.md` §4.2"重复" | 互相覆盖 ≥ 80% 时拒绝 | 规范化后完全相同时不拒绝，而是把证据并入已有条目；general 不参与跨分区检查 |
| `MemoryWriter.levelNote` 的注释（`MemoryWriter.swift:427`） | "按新规则改过之后不会再走到这里" | 分支仍在 |
| 用户记忆 `eira-reference-project` 提到 mlx-swift-lm fork | — | `Package.swift:34` 是上游 `exact: "3.32.3"` |

### J.2 遗留路径 [已验证]

- `Sources/AmaiMemory/Consolidator.swift`、`Sources/AmaiExtraction/ExtractionPipeline.swift` 仍在源码树里，各自有 `shouldRun` 与轮询循环。`docs/memory.md` 附录 A 称 v0.2.x 的整理管线"应用不再运行，仅开发工具"。我没有追踪它们是否还被 App 目标链接。
- 配置键仍叫 `consolidationModel`，类型 `ConsolidationModelConfiguration`，实际含义是"记忆模型"（`docs/memory.md` §5.1 已说明）。
- `MemoryWriter.declaredLevel` 的 `category` 参数已不参与判断（`MemoryWriter.swift:408-409`）。
- `ActivityDraft.category` 工具不再提供（`MemoryWriter.swift:72-74`）。

### J.3 潜在问题（读代码得出，均未运行验证）

1. **云端模型调用实际不重试**。`MemoryGenerationEngine.swift:62,66` 用默认 `NativeLoopExecutor.Configuration`，其 `isRetryable` 只认 `URLError`；云端客户端抛的是 `CloudError`。结果是 429、5xx、网络抖动直接让运行失败并进入 30 分钟退避。只有"流在 finished 之前关闭"会重试（`NativeLoopExecutor.swift:227`）。[已验证代码路径]
2. **退避不持久、不递增**。`backoffUntil` 在内存里；重启后立即重试同一段。固定 30 分钟。[已验证]
3. **token 预算是事后生效的**。用量在调用结束后才累加，`gate()` 只拦"下一步"（`AgentRunHost.swift:129-131`）。Claude Code 路径上，一条消息的用量要等下一条消息出现才提交（`ClaudeCodeExecutor.swift:135`）。[已验证]
4. **Claude Code 路径没有 `modelCallTimeout`**。单次模型调用卡住时只能等墙钟上限或 120 秒未送达判定。[已验证]
5. **`defer { Task { await endpoint.stop() } }`**（`ClaudeCodeExecutor.swift:47`）不等待清理完成；临时目录与套接字的删除是异步的。[已验证]
6. **`RunEvidenceIndex` 超过 50,000 时整体清空**，之后引用更早的内容块会被 `evidence_unverified` 拒绝，需要模型重新带上 `o:`。日终运行读一整天时有可能触发。[已验证机制；触发概率为推测]
7. **防重复依赖全文检索召回**。`findDuplicate` 只在检索出的前 40 条候选里比对（`MemoryWriter+Memories.swift:462`）；候选没被召回就查不出重复。源码注释也承认换一种说法时认不出（`MemoryGenerationTask.swift:105`）。[已验证]
8. **`maxNewProjectsPerRun` 在并发下不会超，但按"已提交"计数**。`newProjects` 在提交后才插入（`MemoryWriter.swift:352-357`）；写入串行，所以没有竞争。[已验证]
9. **`identifyPeople` 调用了两次 `deps.engine()`**（`MemoryGenerationScheduler.swift:193-194`），两次之间配置可能变化；影响只是返回的原因字符串。[已验证]
10. **`search_memories` 的 `unlinked_only` 在工具层过滤**，一页可能全部被滤掉，模型要靠提示继续翻页（`MemoryTools.swift:104-126`）。[已验证]
11. **系统提示经 argv 传给 `claude`**。系统提示不含用户数据（只有固定文字与输出语言），所以这不是数据泄露；但转接令牌同样在 argv 里。[已验证]
12. **时区取 `.current` 的默认值**。`MemoryGenerationScheduler.Dependencies.timeZone`、`MemoryWriter`、`FallbackTimeline` 都默认 `.current`，App 没有显式传入（`AppModel.swift:405-426` 未设置 `timeZone`）。用户跨时区后"一天"的边界与活动的 `day` 会随进程所在时区变化。[已验证]

---

## K. 对 Host–Client 拆分与 Go 重写的含义

### K.1 可以整体搬到 Go Host 的部分

- `AmaiAgent` 的宿主与契约（A.5、B.1 的 schema 方言、结果封装）。
- `AmaiMemoryAgent` 的规划、任务、写入校验、工具、提示词。前提是 Go 端 Store 提供同样的带主体读接口与写接口。
- 云端 API 客户端（HTTP + 流解析）[子审计，C.9]。
- 隐私分类服务 [子审计，E.8]。

### K.2 必须留在 Client 或需要新协议的部分

| 事项 | 原因 |
|---|---|
| 本机 MLX 推理 | Go 无法调用 MLX Swift；若保留本机模型，需要把 `ChatModel` 接口做成进程间或网络协议，由 Swift 侧提供服务 [子审计 D.8；方案为推测] |
| Claude 订阅 | 依赖本机已登录的 `claude` CLI 与同机 Unix 套接字。Host 要么自己装 `claude` 并登录，要么把"工具调用"反向代理回 Host |
| ChatGPT 订阅登录 | 需要浏览器与 127.0.0.1 回调 [子审计 C.3] |
| 钥匙串凭据 | 在 App 签名下的登录钥匙串里 [子审计 C.5] |
| `shouldRun` 的四个本机信号 | 见 H.2 |

### K.3 需要先做决定的设计问题

1. 游标与"一天"在多设备下的定义（按设备分游标，还是按合并后的时间线；用哪个时区）。
2. 入库水位在多设备下的定义（某台设备离线几天后数据晚到，已经做过日终的那几天怎么办）。当前规划器假设数据只会按时间顺序到达，晚到的数据只靠 `settleDelay` 与入库水位挡住。
3. 访问主体的扩展：现在引擎主体只有 `cloudEngine(<名>)` 与 `onDevice(<名>)`，没有"哪台设备"的维度。
4. `MemoryWriter` 的串行与"先查后写"在 Go 端用什么保证（单写者 goroutine，或数据库事务加唯一约束）。
5. 提示词与拒绝说明作为资产的存放方式（继续写在源码里，还是抽成带版本的资源文件，两端共用）。

---

## L. 没能确认的事项

- 没有运行任何测试，测试是否全部通过未知。
- `Sources/AmaiAgent/JSONValue.swift` 与 `ToolSchema.swift` 的校验主体（`:73-195`、`:230-315`）没有逐行读。
- `AmaiStore` 一侧的行为（等级继承的具体算法、用户保护的判定、墓碑、`perceptionOverview` 的分段算法）不在本次范围内，只按调用点记录了接口名。
- `SecretRedactor`、`SearchTerms.queryTerms`、`DraftGeometry` 的实现没有读，它们是 B.2 若干规则的实际判定者。
- 旧管线（`AmaiMemory.Consolidator`、`AmaiExtraction`）是否仍被 App 目标链接、是否有运行入口，没有追踪。
- `claude` CLI 的各个参数（`--tools ""`、`--strict-mcp-config`、`--setting-sources project` 等）在当前 CLI 版本上的实际效果，只读了调用方，没有核对 CLI 文档。
- C、D、E 三节除 0.1 列出的 6 条外，其余结论未经我复核；各节末尾另有子审计自己列出的未确认事项。

---

## 问题 → 章节索引

| 问题 | 章节 |
|---|---|
| 1 运行路径 | A |
| 2 工具与校验 | B.1、B.2 |
| 3 提示词 | B.3、E.2 |
| 4 四种模型来源 | 本机 D；Claude 订阅 F、C.4；API Key C.2；ChatGPT C.3；凭据 C.5 |
| 5 外发闸门 | C.6、F.4 |
| 6 隐私分类 | E、G.4、B.2 分类回写 |
| 7 嵌入 | D.7 |
| 8 并发与共享状态 | H.1、H.2、C.8、D.9、E.7 |
| 9 平台依赖 | H.3、C.9、D.10、E.8 |
| 10 运行记录等 | G.1–G.4 |
| 11 兜底时间线与影子合并 | G.5、G.6 |
| 12 通用与专用 | G.7 |
| 13 测试 | I、C.10、D.11、E.9 |
| 14 不一致与问题 | J、C.11、D.12、E.10 |

---

# 以下三节为分工子审计的原文


## C. 云端模型客户端、凭据与外发闸门

范围：`Sources/AmaiCloud/`（15 个文件，全部读完）、`Sources/AmaiCore/ChatModel.swift`、`Sources/AmaiCore/EgressGate.swift`、`Sources/Amai/ConsolidationModel.swift`、`Sources/Amai/MemoryGenerationEngine.swift`，以及它们在 `Sources/Amai`、`AmaiAssistant`、`AmaiPrivacy`、`AmaiMCP`、`AmaiAgent`、各 CLI 中的调用点。方法：只读代码与 grep，未运行构建 / 测试 / 应用，未读钥匙串。

标注约定：**[已验证]** = 直接读到代码并追到调用点；**[推测]** = 由代码推断、未实际运行或未对照外部文档。路径相对仓库根。

模块依赖 [已验证]：`AmaiCloud` 只依赖 `AmaiCore`（`Package.swift:170`）。依赖 `AmaiCloud` 的 target：`Amai`、`AmaiPrivacy`、`AmaiMCP`、`AmaiAgentCLI`、`AmaiStoreCLI`、`AmaiMemoryCLI`、`AmaiBenchmark`（`Package.swift:96,155,186,207,223,236,250`）。`AmaiAgentMCP`（含 `ClaudeCodeExecutor`）**不**依赖 `AmaiCloud`（`Package.swift:198-199`）。

---

### C.1 `ChatModel` 契约（上层唯一感知的接口）

文件：`Sources/AmaiCore/ChatModel.swift`。全部 [已验证]。

| 符号 | 行 | 形状 |
|---|---|---|
| `ChatToolSpec` | 10-20 | `name`、`description`、`parametersJSON: String`（JSON Schema object 的序列化字符串） |
| `ChatToolCall` | 23-38 | `id`、`name`、`argumentsJSON: String`；`arguments` 计算属性解析失败返回空字典。`Codable` |
| `ChatImage` | 41-49 | `jpeg: Data`、`perceptualHash: UInt64?`（只有 JPEG 一种格式） |
| `ChatMessage` | 51-95 | `role`（`user` / `assistant` / `tool`）、`text`、`images`、`toolCalls`（仅 assistant）、`toolCallId` / `toolName`（仅 tool）、`providerState: String?`（仅 assistant，Provider 要求原样带回的不透明内容） |
| `ChatRequest` | 97-118 | `system`、`tools`、`messages`、`maxTokens`（默认 2048）、`temperature: Float`（默认 0.3）、`ephemeral: Bool`（默认 false） |
| `ChatUsage` | 120-131 | `inputTokens`、`outputTokens`、`cachedInputTokens` |
| `ChatEvent` | 133-140 | `.text(String)`、`.toolCall(ChatToolCall)`、`.providerState(String)`、`.finished(ChatUsage)` |
| `protocol ChatModel: Sendable` | 142-161 | 见下 |

协议成员（142-161）：

```swift
var identifier: String { get }            // "anthropic:<model>"、"mlx:<tag>" 等
var sendsDataOffDevice: Bool { get }      // 任何联网实现必须为 true
var supportsImages: Bool { get }
var supportsTools: Bool { get }
func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error>
func resetConversation() async            // 默认空实现
func prepare(_ request: ChatRequest) async // 默认空实现
```

扩展 `complete(_:) async throws -> String`（169-175）：拼接 `.text`，忽略工具调用。

契约要点（Go 端必须保留的语义）：

- 请求无状态，每次给全量 `system` + `tools` + `messages`；消息只追加不改写（文件头注释 6-7 行），前缀缓存依赖这一点。
- 取消 = 终止对返回流的迭代（150 行注释）；各实现用 `continuation.onTermination → task.cancel()` 落实（`Sources/AmaiCloud/CloudChat.swift:81`）。
- `.finished` **不带结束原因**。截断 / 拒绝在云端实现里以抛错表达（`CloudError.truncated` / `.refusal`）；`NativeLoopExecutor` 只能靠 `outputTokens >= maxTokens` 推断截断（`Sources/AmaiAgent/NativeLoopExecutor.swift:134-135`）。
- 工具调用在流里是**完整的一次调用**（不暴露参数增量）；`.providerState` 在 `.finished` 之前发出，调用方要把它存回下一轮的 assistant 消息（`NativeLoopExecutor.swift:151,160,201`）。
- 错误类型不在协议里：云端实现抛 `CloudError`（`Sources/AmaiCloud/CloudTextClient.swift:44-94`），`description` 是 `String(localized:)` 的界面文字。上层有按类型分支的地方（见 C.8、C.11）。

各实现对 `ChatRequest` 字段的实际使用 [已验证]：

| 实现 | identifier | images | tools | `maxTokens` | `temperature` | `ephemeral` | `providerState` |
|---|---|---|---|---|---|---|---|
| `AnthropicClient` | `anthropic:<model>` | 是 | 是 | `min(64000, maxTokens+16000)` | 不发送 | 忽略 | 产出并回放 |
| `OpenAIClient` | `openai:<model>` | 是 | 是 | `max_completion_tokens = min(64000, maxTokens+16000)` | 不发送 | 忽略 | 无 |
| `ChatGPTPlanClient` | `chatgpt-plan:<model>` | 是 | 是 | **不发送** | 不发送 | 忽略 | 无 |
| `ClaudeCodeClient` | `claude-code:<model>` | 是（仅最后一条消息的图） | **否** | 不发送 | 不发送 | 忽略 | 无 |
| `ClaudeCodeSchemaChatModel` | 同上 | 否 | 否 | 传入 `CloudRequest` 但 CLI 不用 | 不发送 | 忽略 | 无 |

即：`temperature` 与 `ephemeral` 在所有云端实现里都是空操作，只有本地 MLX 用。

第二套（旧）接口 `CloudTextClient`（`CloudTextClient.swift:96-100`）：`generate(CloudRequest) -> CloudResponse`，单轮、非流式、可带 JSON Schema。四个客户端都同时实现两套接口。生产路径上 `generate` 只剩两处调用：设置页"测试连接"（`Sources/Amai/AppModel.swift:1103`）与 `ClaudeCodeSchemaChatModel`（`Sources/AmaiCloud/ClaudeCodeSchemaChatModel.swift:37`）；其余在评测 CLI（`Sources/AmaiMemoryCLI/main.swift:67`、`QAEvalCommand.swift:103`）。

---

### C.2 API Key 路线（Anthropic、OpenAI 兼容）

共用传输层全部在 `Sources/AmaiCloud/CloudTextClient.swift` 与 `CloudChat.swift`，基于 `URLSession`（默认 `.shared`，可注入）。全部 [已验证]。

**共用部分**

- `HTTPTransport`（`CloudTextClient.swift:105-160`）：`session`、`maxRetries = 2`、可注入的 `sleep`。`send`（121-141）只服务非流式 `generate`：`CloudError.isRetryable`（`.rateLimited` / `.server` / `.network`，88-93）或 `URLError` 时重试，退避 `pow(2, attempt)` = 2 秒、4 秒。
- 错误映射 `standardError`（151-159）：401/403 → `.unauthorized(message)`；429 → `.rateLimited`；5xx → `.server(status)`；其余 → `.badRequest`。`errorMessage`（143-149）只取 `error.message` 前 200 字符。
- SSE：`SSE.events`（`CloudChat.swift:16-60`）用 `session.bytes(for:)` + `bytes.lines`。**不按空行分隔事件**：每个 `data:` 行即一条事件（32 行注释，因为 `bytes.lines` 会丢空行），不支持多行 data。非 2xx 时逐字节读完响应体再 `mapError`。`URLError.cancelled` → `CancellationError`，超时 → `.network("请求超时")`。**流式请求不自动重试**（15 行注释）。
- `CloudChat.stream`（67-83）：把 async 闭包包成 `AsyncThrowingStream`，终止时取消 Task。`jsonString` 用 `.sortedKeys`（85-90）保证确定性。
- 超时：`URLRequest.timeoutInterval = 300`（各客户端 `timeout` 默认值）。这是 URLSession 的空闲超时，不是总时长上限 [推测：按 URLSession 语义]。

**Anthropic**（`AnthropicClient.swift`、`AnthropicChat.swift`）

- 端点：`POST {baseURL}/v1/messages`，`baseURL` 默认 `https://api.anthropic.com`（`AnthropicClient.swift:26`）。App 里没有配置项能改 Anthropic 的 `baseURL`（`ConsolidationModelConfiguration.apiKeyClient`，`ConsolidationModelConfiguration.swift:81-85` 未传）。
- 头：`content-type: application/json`、`x-api-key`、`anthropic-version: 2023-06-01`（`AnthropicChat.swift:24-26`）。
- 默认值：`defaultModel = "claude-opus-5-5"`、`effort` 默认 `"high"`、可选 `["low","medium","high","xhigh","max"]`（`AnthropicClient.swift:10-11,25`）。配置层的推荐模型是 `claude-sonnet-5-5`（`ConsolidationModelConfiguration.swift:32`）。
- 请求体 `chatBody`（`AnthropicChat.swift:40-57`）：`model`、`max_tokens = min(64000, maxTokens + 16000)`（为思考预留）、`stream: true`、**顶层** `cache_control: {type: "ephemeral"}`、`messages`；`system` 是纯字符串，非空才发；`output_config.effort`；`tools[] = {name, description, input_schema}`。不发 `temperature`、不发 `thinking` 字段。
- Prompt caching：只有顶层这一个 `cache_control`（46 行），没有在 system / tools / 消息块上放显式断点；依赖服务端在最后一个可缓存块上自动设点（文件头注释 7-8 行）。非流式 `generate` 不带 `cache_control`（`AnthropicClient.swift:48-55`）。服务端行为未对照官方文档 [推测]。
- 消息编码 `chatMessages`（60-102）：tool 结果是 user 消息里的 `tool_result` 块，相邻 user 块合并到同一条消息；图片 `{type: image, source: {type: base64, media_type: image/jpeg}}`，user 消息图片在文字前，tool 结果图片在文字后；空文本以 `" "` 占位。assistant 消息优先原样回放 `providerState`（JSON 数组，块类型限于 `thinking` / `redacted_thinking` / `text` / `tool_use`，84-91），否则由 `text` + `toolCalls` 重建。
- 流解析 `AnthropicStreamParser`（107-189）：`message_start`（用量）、`content_block_start`、`content_block_delta`（`text_delta` 立即产出；`input_json_delta` / `thinking_delta` / `signature_delta` 累积）、`content_block_stop`（`tool_use` 块此时产出 `.toolCall`，参数解析失败按空对象）、`message_delta`（`stop_reason` 与用量）、`message_stop`（`refusal` → `.refusal`，`max_tokens` → `.truncated`，否则产出 `.providerState(全部内容块)` + `.finished`）、`error`（`overloaded_error` → `.server(529)`，`rate_limit_error` → `.rateLimited`，其余 `.badRequest`）。流未到 `message_stop` 就结束 → `.network("响应流中断")`（36 行）。
- 用量（180-188）：`inputTokens = input_tokens + cache_creation_input_tokens + cache_read_input_tokens`，`cachedInputTokens = cache_read_input_tokens`。
- 非流式 `generate`（`AnthropicClient.swift:38-96`）：结构化输出 `output_config.format = {type: json_schema, schema}`；取第一个 `text` 块；经 `HTTPTransport.send` 重试。

**OpenAI 兼容**（`OpenAIClient.swift`、`OpenAIChat.swift`）

- 端点：`POST {baseURL}/chat/completions`，`defaultBaseURL = https://api.openai.com/v1`（`OpenAIClient.swift:10`），可由配置 `openaiBaseURL` 改（`ConsolidationModelConfiguration.swift:91`）。头：`authorization: Bearer <key>`。
- 没有默认模型（`openaiModel = ""`，用户必填）；`reasoning_effort` 仅在非空时发送，可选 `["", "minimal", "low", "medium", "high"]`。
- 请求体（`OpenAIChat.swift:39-94`）：`stream: true`、`stream_options.include_usage: true`、`max_completion_tokens = min(64000, maxTokens + 16000)`、`tools[] = {type: function, function: {name, description, parameters}}`（未设 `strict`）。system 作为 `role: system` 消息。
- 工具结果的图片：tool 消息只能是文字，图片攒到这一组 tool 消息结束后，以一条 user 消息（文字 `"Images returned by the tool call(s) above."` + `image_url` data URL）发出（42-50、70-75）。
- 流解析 `OpenAIStreamParser`（98-154）：工具调用按 `index` 累积 `id` / `name` / `arguments`，**流结束时**一并产出；缺 id 用 `call_<index>`；`delta.refusal` → `.refusal`；`finish_reason == "length"` → `.truncated`；一个 choice 都没见到 → `.invalidResponse`；用量取 `prompt_tokens` / `completion_tokens` / `prompt_tokens_details.cached_tokens`。
- 非流式 `generate`（`OpenAIClient.swift:38-90`）：`response_format = {type: json_schema, json_schema: {name, strict: true, schema}}`。

**模型 id 的来源** [已验证]：`config.json` 的 `consolidationModel`（记忆模型）与 `assistant.agent.source`（助手，同一个结构，`Sources/Amai/Assistant/AssistantConfiguration.swift:12-15`）。API Key 从钥匙串取（C.5）。

---

### C.3 ChatGPT 订阅（SIWC）

文件：`SIWCProtocol.swift`、`ChatGPTSession.swift`、`LoopbackServer.swift`、`ChatGPTPlanClient.swift`、`SubscriptionChat.swift:1-160`。代码行为 [已验证]；"这是 OpenAI 官方公开机制"仅见于代码注释与 ADR-0005，**未对照外部文档核实**。

**配置常量** `SIWCConfiguration`（`SIWCProtocol.swift:9-26`，全部硬编码、无配置入口）：

| 项 | 值 |
|---|---|
| issuer | `https://auth.openai.com` |
| 授权端点 | `https://auth.openai.com/api/accounts/authorize` |
| 令牌端点 | `https://auth.openai.com/api/accounts/oauth/token` |
| OIDC 发现 | `https://auth.openai.com/.well-known/openid-configuration`（取 `jwks_uri`、`revocation_endpoint`） |
| resource / API base | `https://api.openai.com/v1` |
| scopes | `openid profile email offline_access resource.invoke chatgpt.tokens.use.direct` |
| 首次注册 client id | `dynamic_agent_client` + `agent_name_hint=Amai` |
| 回调 | `http://127.0.0.1:<port>/auth/callback`，首选端口 1455 |

**登录流程** `ChatGPTSession.signIn(timeout: 300)`（`ChatGPTSession.swift:64-133`）：

1. 取 / 生成本机 `hostId`（`urn:uuid:…`，永久保存，52-57）。
2. PKCE：`verifier` 48 字节随机、`state` 与 `nonce` 各 32 字节（`SecRandomCopyBytes`），`challenge = base64url(SHA256(verifier))`（`SIWCProtocol.swift:55-72`）。
3. `LoopbackServer.start`：`Network.framework` 的 `NWListener`，绑定 `127.0.0.1`，首选端口被占时退到系统分配端口（`LoopbackServer.swift:16-21,25-28`）。手写 HTTP：只读一次最多 16 KB，解析请求行，路径匹配返回 200 的 HTML 并把 query 交出，不匹配返回 404（90-109）。一次性：收到回调即关闭监听。
4. 拼授权 URL（`authorizeURL`，`SIWCProtocol.swift:114-138`）：`client_id`、`ext_agent_host_id`、`response_type=code`、`redirect_uri`、`scope`、`resource`、`state`、`nonce`、`code_challenge_method=S256`、`code_challenge`；首次带 `agent_name_hint`，之后带 `id_token_hint` / `login_hint`。
5. 打开浏览器：`openURL` 由 App 注入为 `NSWorkspace.shared.open`（`AppModel.swift:168-170`）。
6. 校验回调：`state` 一致；`error`；`code` 非空；首次必须返回新签发的 `client_id`（不等于 `dynamic_agent_client`），之后返回的 `client_id` 若不同则拒绝（86-103）。
7. 换令牌 `exchange`（`SIWCProtocol.swift:140-149`）：表单 `grant_type=authorization_code`、`client_id`、`code`、`code_verifier`、`redirect_uri`、`resource`，超时 30 秒。
8. 校验 ID token `IDTokenValidator.validate`（270-302）：只接受 RS256；按 `kid` 选 JWK；手工把 `n` / `e` 拼成 PKCS#1 DER 交给 `SecKeyCreateWithData` + `SecKeyVerifySignature`；查 `iss`、`aud`（签发的 client id）、`exp`（60 秒容差）、`nonce`。
9. 保存 `ChatGPTCredential`（`SIWCProtocol.swift:29-45`：`email`、`subject`、`clientId`、`hostId`、`idToken`、`accessToken`、`refreshToken`、`expiresAt`、`scopes`、`savedAt`、`welcomed`）。

**令牌刷新**：`accessTokenForInference`（145-154）——未登录 → `.signInRequired`；scope 不含 `chatgpt.tokens.use.direct` → `.planNotEligible`；剩余有效期 > 300 秒直接返回，否则刷新。`refreshed()`（161-193）用 actor + 共享的 `refreshTask` 保证同一时刻只有一次刷新；`grant_type=refresh_token`，不带 scope；保存轮换后的 refresh token。终止性错误（`invalid_grant` 等 6 种，`SIWCProtocol.swift:218-221`）→ 清空 access / refresh token，保留 `clientId` 与 `hostId`。`expires_in` 缺失按 3600 秒。

**退出**：`signOut`（200-218）调 `revocation_endpoint` 最多 3 次，无论成败都清本地令牌；返回是否确认撤销。

**推理调用**：

- 端点 `POST https://api.openai.com/v1/responses`，头 `authorization: Bearer <access token>`、`accept: text/event-stream`。
- 对话 `chatBody`（`SubscriptionChat.swift:56-106`）：`model`、`instructions`（system）、`input[]`、`store: false`、`stream: true`、可选 `reasoning.effort`；工具 `{type: function, name, description, parameters, strict: false}`（96-103 注释解释为何关闭严格模式）。input 项：user → `{role, content: [input_text, input_image…]}`；assistant 文本 → `output_text`；工具调用 → `{type: function_call, call_id, name, arguments}`；结果 → `{type: function_call_output, call_id, output}`；工具结果图片同样攒成一条 user 消息。不发 `temperature` / `max_output_tokens`。
- 流解析 `ResponsesStreamParser`（110-160）：`response.output_text.delta`、`response.output_item.done`（`function_call` → `.toolCall`）、`response.completed`（必须收到才算成功；没收到增量时从 `response.output` 取全文）、`response.failed` / `error` → `mapCode`、`response.incomplete` → `.truncated`。
- 401：仅当尚未产出任何事件且未刷新过时，强制刷新一次并重发（45-51）；否则 → `.signInRequired`。
- 非流式接口名义上的 `generate`（`ChatGPTPlanClient.swift:37-73`）内部也是流式；可重试错误退避重试 2 次；JSON Schema 被拒（`subscription_sharing_unsupported_capability` 且 `param` 含 text / format / schema）后本次进程内不再带 Schema（标志存在 `ChatGPTSession.structuredOutputUnsupported`）。
- 错误码映射 `mapCode`（156-181）：`subscription_sharing_usage_limit_exceeded` → `.planUsageLimit`；`…_user_not_eligible` → `.planNotEligible`；`…_invalid_user` → `.signInRequired`；`…_unavailable` → `.server(503)`；429 → `.planUsageLimit`。
- 模型列表 `listModels`（223-238）：`GET {apiBase}/models`，兼容 `models` / `data` 两种外层键、`slug` / `id`，过滤 `visibility != "list"`。参数 `session: URLSession` 未使用（实际用 `endpoints.session`）。

**令牌存放**：钥匙串（C.5），名称 `chatgpt.credential`（JSON，日期 ISO 8601）与 `chatgpt.host-id`。`ChatGPTSession.init` 在构造时**同步读钥匙串**（39 行）；App 在 `AppModel.init` 里构造（`AppModel.swift:168`），隔离预览模式改用 `InMemorySecretStore`。

**单实例约束** [已验证]：refresh token 轮换，旁路进程刷新会让 App 的令牌失效，所以 `MemoryEngineClassifierFactory` 在对外 MCP 进程里拒绝 ChatGPT 订阅（`Sources/AmaiPrivacy/MemoryEngineClassifier.swift:11,53`；`Sources/AmaiMCP/AmaiMCPServer.swift:340-341` 不传 `chatGPT`）。

---

### C.4 Claude 订阅在 AmaiCloud 侧

文件：`ClaudeCodeClient.swift`、`SubscriptionChat.swift:162-292`、`ClaudeCodeSchemaChatModel.swift`。全部 [已验证]。

**可执行文件查找** `ClaudeCodeLocator`（`ClaudeCodeClient.swift:197-225`）：配置路径优先（展开 `~`，不可执行则直接返回 nil，不回退）；否则按序 `~/.claude/local/claude`、`~/.local/bin/claude`、`/opt/homebrew/bin/claude`、`/usr/local/bin/claude`、`~/.nvm/versions/node/<版本降序>/bin/claude`。不查 `PATH`。

**环境变量** `ClaudeCodeClient.environment`（282-290）：白名单 `HOME`、`USER`、`LOGNAME`、`TMPDIR`、`LANG`（缺省补 `en_US.UTF-8`），`PATH = <claude 所在目录>:/usr/bin:/bin:/usr/sbin:/sbin`。刻意不传 `ANTHROPIC_API_KEY`。

**三种调用形态**

| 形态 | 入口 | 参数 | stdin | stdout |
|---|---|---|---|---|
| 一次性 `generate` | `ClaudeCodeClient.swift:293-324` | `-p --output-format json --model <m> --system-prompt <s> --tools "" --no-session-persistence --setting-sources project --strict-mcp-config --disable-slash-commands [--json-schema <schema>]` | 用户提示原文 | 取最后一个以 `{` 开头的行；`structured_output` 优先，否则 `result`；`is_error` → `classify`；用量取 `modelUsage` 的第一个键 |
| 流式对话 `stream` | `SubscriptionChat.swift:166-243` | `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages` + 同上隔离参数 | 一行 JSON：`{type: user, message: {role: user, content: [image…, text]}}` | `stream_event` 里的 `content_block_delta/text_delta` → `.text`；`result` 行 → `.finished`（没收到增量时用 `result` 全文） |
| 状态检查 `status` | `ClaudeCodeClient.swift:378-398` | `--version`；`auth status`（各 20 秒超时） | 空 | 解析 `loggedIn`、`authMethod`、`subscriptionType`；`usesSubscription = loggedIn && authMethod == "claude.ai"` |

对话形态的限制（`SubscriptionChat.swift:162-165,231-242`）：CLI 对每条 user 消息各答一次，所以多轮历史被拼成一份文字稿放进**一条**消息（`[User]` / `[Assistant]` / `[Tool result: x]`）；只带最后一条消息的图片；`supportsTools = false`。

**进程管理**：`Foundation.Process` + `Pipe`。

- `SystemProcessRunner.run`（23-74）：`readabilityHandler` 边读边收，`DispatchSource` 定时器到点 `terminate()`，`terminationHandler` 回填结果；启动失败 → `.toolNotFound`。**没有取消处理**（`withCheckedThrowingContinuation` 外没有 `withTaskCancellationHandler`）：调用方 Task 被取消后子进程继续跑到结束或超时。
- `SystemProcessStreamer.lines`（106-171）：按 `\n` 切行；流终止时 `process.terminate()`（152-154）；stdin 放到全局队列写（截图 base64 可能超过管道缓冲）。
- 超时默认 300 秒；隐私分类器用 120 秒（`MemoryEngineClassifier.swift:44`）。
- 工作目录：App 用 `<支持目录>/claude-cli`（`AppModel.swift:203`），分类器用 `$TMPDIR/amai-privacy-classifier`（`MemoryEngineClassifier.swift:40`）。

**错误归类** `classify`（360-373）：对 CLI 的**英文输出做子串匹配**（`not logged in`、`/login`、`usage limit`、`rate limit`、`unrecognized_model` 等）→ `.signInRequired` / `.planUsageLimit` / `.badRequest`。

**`ClaudeCodeSchemaChatModel`**（`ClaudeCodeSchemaChatModel.swift:8-51`）：把一次性 `generate` 包成 `ChatModel`，只取最后一条 user 消息，一次产出全文。生产中唯一的使用点是隐私分类器，且传 `schemaJSON: nil`（`MemoryEngineClassifier.swift:47`）——即生产路径并不使用 `--json-schema`，类型名里的 Schema 只在评测命令里生效（`Sources/AmaiStoreCLI/PrivacyClassEvalCommand.swift:46`）。

**与 `Sources/AmaiAgentMCP/ClaudeCodeExecutor.swift` 的关系**：

- 该文件不 import `AmaiCloud`（文件头 1-4 行），自己用 `Process` 启动 `claude`，并**复制**了一份同样的 `environment`（`ClaudeCodeExecutor.swift:217-225`）；参数集合也是独立写的（61-70，多了 `--mcp-config`、`--allowedTools mcp__amai`、`--permission-mode dontAsk`）。
- AmaiCloud 侧提供给它的只有 `ClaudeCodeLocator`，由 App 的工厂负责串起来（`MemoryGenerationEngine.swift:52-57`）。`ClaudeCodeClient` 本身不参与记忆生成。
- 因此 Claude 订阅有两条互不共享代码的子进程路径：对话 / 分类 / 测试连接走 `ClaudeCodeClient`；记忆生成走 `ClaudeCodeExecutor`。

---

### C.5 `KeychainStore`

文件：`Sources/AmaiCloud/KeychainStore.swift`。全部 [已验证]（未实际访问钥匙串）。

- 抽象 `SecretStore`（5-9）：`data(_:)`、`setData(_:for:)`、`delete(_:)`。实现：`KeychainStore`、`InMemorySecretStore`（83-92）。
- 条目属性（`query`，24-30）：`kSecClassGenericPassword`；`service = "<servicePrefix>.<name>"`；`account = "credential"`（name 以 `chatgpt` 开头）或 `"api-key"`；新增时 `label = "Amai <name>"`。**没有设置** `kSecAttrAccessible`、`kSecAttrAccessGroup`、`kSecUseDataProtectionKeychain`、`kSecAttrSynchronizable`——落在登录钥匙串，访问控制是系统默认 ACL [推测：按 macOS 默认行为]。
- `servicePrefix` 默认 `com.amai.app`；App 里按包标识符取（`com.amai.app.*` 变体包用自己的前缀，`AppModel.swift:143-146`）。

实际条目：

| service | account | 内容 |
|---|---|---|
| `com.amai.app.anthropic` | `api-key` | Anthropic API Key（UTF-8，去首尾空白） |
| `com.amai.app.openai` | `api-key` | OpenAI 兼容 API Key |
| `com.amai.app.chatgpt.credential` | `credential` | `ChatGPTCredential` JSON（含 access / refresh / id token） |
| `com.amai.app.chatgpt.host-id` | `credential` | `urn:uuid:…` |

读写调用点：

| 调用点 | 操作 | 进程 |
|---|---|---|
| `ChatGPTSession.init` / `hostId` / `save`（`ChatGPTSession.swift:39,53-55,258`） | 读写 `chatgpt.*` | App |
| `ConsolidationModelFactory.client`（`ConsolidationModel.swift:43`）→ 助手模型、测试连接 | 读 API Key | App |
| `MemoryGenerationEngineFactory.make`（`MemoryGenerationEngine.swift:59`） | 读 API Key（每次调度取引擎时、设置页求主体名时） | App |
| `MemoryEngineClassifierFactory.make`（`MemoryEngineClassifier.swift:49`） | 读 API Key | App；**对外 MCP 进程**（`AmaiMCPServer.swift:341`）；`amai-agent`（`AmaiAgentCLI/main.swift:202`）；`amai-bench`（`AmaiBenchmark/Common/NewPipeline.swift:224`、`Correctness/Privacy.swift:174`） |
| 设置页 `MemoryModelSections.swift:363,370,381` | 读 / 写 / 删 API Key | App |
| `AssistantSettingsView.swift:84,88` | 读（只判断有无） | App |

要点：

- 设置页把读到的**完整 Key** 放进视图状态 `storedKeys`，再用 `KeychainStore.masked` 显示末 4 位（`MemoryModelSections.swift:156,361-365`）。
- App 之外的进程用 `KeychainStore()`（默认前缀，不跟随变体包前缀）。由另一个二进制读取 App 写入的条目是否弹授权框，取决于签名与 ACL [推测，未实测]。
- `data(_:)` 把一切失败（包括用户拒绝、钥匙串锁定）都折叠成 nil（37 行），上层表现为"未设置 Key"。

---

### C.6 `EgressGate` / `GatedChatModel`

文件：`Sources/AmaiCore/EgressGate.swift`。全部 [已验证]。

**`EgressGate`（纯函数式的内容过滤器，不是授权判定）**

- 成员：`redactor: any TextRedacting`（默认 `RuleTextRedactor`，`Sources/AmaiCore/CaptureBatch.swift:299`）、`detector: any CloudProhibitionDetecting`（默认 `RuleCloudProhibitionDetector`，`Sources/AmaiCore/RuleCloudProhibitionDetector.swift:18`）。`static let standard`（48）。无状态、无持久化。
- `screen(_:)`（51-59）：任何文字只做凭据替换；替换失败抛 `Failure.redactionFailed`（fail closed）。
- `screenData(_:in:)`（68-86）：凭据替换后逐行做 L4 检测，命中的行原位换成 `[withheld by Amai's privacy rules]`，连续多行合并为一行；`PrivacyContext` 指明来源应用（密码管理器整段拦下，由 detector 决定）。
- `screenedData`（62-64）：不抛错版本，失败时整段换成占位行。
- 它**不检查**主体授权、隐私等级 L0–L3、发送范围。ADR-0015 第 39 行所说"所有去往外部主体的内容经过同一个闸门：检查主体的授权、数据的等级与脱敏状态"在代码里是分两处实现的：授权与等级在存储层（`AccessPrincipal` + grants 表），内容过滤在这里。

**`GatedChatModel`（`ChatModel` 装饰器，98-178）**

| 条件 | 行为 |
|---|---|
| `base.sendsDataOffDevice == true` | `system` 做 `screen`；`screensMessageText == true`（默认）时每条消息的 `text` 做 `screen` |
| 任意模型、消息带图 | 每张图过 `imageFilter`；**没有配置过滤器时所有图片一律丢弃**；丢了图就在该消息文字末尾追加 `[A screenshot was withheld by Amai's privacy rules and is not attached.]` |
| 本机模型且（无过滤器或无图片） | 直接透传（`passesThrough`，148-150）。注意：本机模型 + 无过滤器 + 有图 → 图片原样通过 |
| 闸门抛错 | 流以错误结束，请求不发出；`prepare` 时静默不预热（172-177） |

- 只处理 `system`、`message.text`、`message.images`。**不处理** `toolCalls[].argumentsJSON`、`providerState`（回放的思考块与 `tool_use` 输入）、`tools[].description`。
- 只做凭据替换，不做 L4 行检测（到这一层已分不清数据与用户的话，93-94 行注释）；L4 由拼装数据的一方或存储层负责。
- 替换是确定性的，保证前缀缓存命中（97 行）。

**"用户确认发送范围"的表示**（不在闸门里，在配置 + 授权表）[已验证]：

| 对象 | 表示 | 持久化位置 | 判定点 |
|---|---|---|---|
| 记忆生成的云端引擎 | `MemoryGenerationConfiguration.confirmedCloudEngine: String?`，值为主体名（如 `anthropic:claude-sonnet-5-5`、`chatgpt-plan:<slug>`、`claude-code:sonnet`）；换模型即失配、需重新确认 | `config.json` → `memoryGeneration.confirmedCloudEngine`（`Sources/Amai/ConfigStore.swift:122-128`） | `MemoryGenerationEngineFactory.engine`（`MemoryGenerationEngine.swift:82-92`）：外发且主体名 ≠ confirmed → `.fallback("cloud engine not confirmed")`，不给执行器 |
| 同上，存储层授权 | grants 表里 scope = engine、principal = `cloudEngine(<名>)` 的一行，带 `allowsImages` | 主数据库（SQLite） | `CloudEngineGrant.desiredPrincipal` / `sync`（`Sources/AmaiMemoryAgent/MemoryGenerationScheduler.swift:359-384`）：三条同时满足（已开启、是云端、名字 = confirmed）才写，其余云端引擎授权一律撤销；由 `AppModel.syncMemoryGeneration` 在启动与改设置时调用（`AppModel.swift:837-850`） |
| 图像给云端引擎 | `observations.cloudEngineImages: Bool`（默认 false） | `config.json`（`Sources/AmaiBridge/ObservationConfiguration.swift:15`）→ 写进引擎授权的 `allowsImages` | 存储层 |
| 助手用云端模型 | `assistant.cloudAcknowledged: Bool` | `config.json`（`AssistantConfiguration.swift:91`） | `AssistantController`（`Sources/Amai/Assistant/AssistantController.swift:121-124`）：未确认则不构造模型 |
| 助手可读范围 | `assistant.memoryAccess`（每个范围一个等级上限） | `config.json` + grants 表（主体 `assistant`） | 存储层 |
| 按需隐私分类 | 复用引擎授权 | grants 表 | `PrivacyClassificationService`（`Sources/AmaiPrivacy/PrivacyClassificationService.swift:127,255`）每次分类前 `isCloudEngineAuthorized` |

确认界面的文字在 `MemoryModelSections.privacyNote`（`Sources/Amai/MemoryModelSections.swift:315-321`）；保存时的判定在 457-465。

**接入点一览**

| 路径 | 模型如何构造 | 是否经 `GatedChatModel` | 其他过滤 |
|---|---|---|---|
| 记忆生成 · 本机 MLX | `MemoryGenerationEngine.swift:50` | 包了（文字透传；无图像过滤器） | 存储层按主体过滤 |
| 记忆生成 · API Key | 同文件 62 | 包了（默认参数：文字做凭据替换，图片一律不发） | 存储层 |
| 记忆生成 · ChatGPT 订阅 | 同文件 66 | 包了（同上） | 存储层 |
| 记忆生成 · Claude 订阅 | 同文件 55-57，`ClaudeCodeExecutor` | **没有**（不是 `ChatModel`） | 只靠内部 MCP 入口背后的存储层过滤；`AmaiAgentMCP` / `AmaiAgent` 内无 `EgressGate` 引用（grep 结果为空）。system prompt 与任务文本不经凭据替换 |
| 助手（全部来源） | `AssistantController.swift:160-165` | 包了，`screensMessageText: false` + 图像过滤器（`EgressImageScreening`，依赖 Vision OCR 与前台窗口信息） | `ContextBuilder` 逐段 `screenedData`（屏幕文字、窗口标题、记忆块；用户输入受 `screenUserInput` 开关控制，`Sources/AmaiAssistant/ContextBuilder.swift:96,138,140,155,162`） |
| 按需隐私分类（云端三种来源） | `MemoryEngineClassifier.swift:57` | 包了（默认参数） | 授权核对 |
| 测试连接 | `AppModel.swift:1091-1110` | 没有（固定文字 `ping`，不含用户数据；不要求先确认发送范围） | — |
| `ChatGPTSession.listModels` / 登录 / 刷新 / 撤销 | — | 不适用（无用户内容） | — |
| 评测与开发 CLI（`amai-agent`、`amai-bench`、`amai-memory`、`amai-store`） | 直接构造 `ClaudeCodeClient` / `ClaudeCodeExecutor` / `MLXChatModel` | 多数没有 | `amai-agent` 对真实数据库写授权要求显式 `--allow-real-data`（`AmaiAgentCLI/main.swift:174-178`） |

---

### C.7 配置与装配

**`ConsolidationModelConfiguration`**（`Sources/AmaiCloud/ConsolidationModelConfiguration.swift`）[已验证]

- `Mode`（8-25）：`local`、`apiKey`、`chatgptPlan`、`claudeCode`；解码时旧值 `cloud` → `apiKey`，未知值 → `local`。`isCloud = mode != .local`。
- 字段与默认值（27-49）：`mode = .local`、`provider = .anthropic`、`anthropicModel = "claude-sonnet-5-5"`、`anthropicEffort = "high"`、`openaiModel = ""`、`openaiReasoningEffort = ""`、`openaiBaseURL = "https://api.openai.com/v1"`、`chatgptModel = ""`、`chatgptReasoningEffort = "low"`、`claudeCodeModel = "sonnet"`、`claudeCodePath = ""`。推荐的 ChatGPT 模型 `gpt-6.2-sol`（34 行，注释说明尚未经专项评测）。
- 容错解码（61-75）：缺字段补默认，单个字段类型错误不影响其余。
- `apiKeyClient(apiKey:)`（78-94）：按 `provider` 构造 `AnthropicClient` / `OpenAIClient`。

**持久化位置**：不是 UserDefaults。`<支持目录>/config.json`（`Sources/AmaiCore/AmaiPaths.swift:22`），`AppConfiguration.consolidationModel`（`ConfigStore.swift:15,50,67`），`ConfigStore.save` 以 pretty + sortedKeys 原子写（186-193）。同一个结构还嵌在 `assistant.agent.source` 里（助手的模型选择，可与记忆模型不同）。对外 MCP 进程每次按需分类时重新读这份文件的 `consolidationModel` 段（`AmaiMCPServer.swift:52-57,337-341`）。本地模型标签另存在 `extraction.modelTag`（`ConfigStore.swift:86-88`）。

**三个工厂**（同一份配置，三种产物）

| 工厂 | 位置 | 产物 | 使用者 |
|---|---|---|---|
| `ConsolidationModelFactory.client` | `Sources/Amai/ConsolidationModel.swift:37-52` | `Result<any CloudTextClient, CloudError>`；`.local` 返回失败 | 测试连接；`AssistantModelFactory.make`（`AssistantConfiguration.swift:166-186`）把它 `as? any ChatModel` 用于助手 |
| `MemoryGenerationEngineFactory.make` / `engine` / `principal` / `syncGrant` | `Sources/Amai/MemoryGenerationEngine.swift:43-105` | `any AgentExecutor`（或不可用原因） | 记忆生成调度（`AppModel.swift:800-804`），设置页求主体名（783-789） |
| `MemoryEngineClassifierFactory.make` | `Sources/AmaiPrivacy/MemoryEngineClassifier.swift:30-59` | `PrivacyClassificationService.Availability` | App、对外 MCP、CLI |

`MemoryGenerationEngineFactory.make` 的装配表：

| mode | 前置检查 | 执行器 | 主体名 |
|---|---|---|---|
| `local` | `LocalInferenceBackend.isInstalled(tag)` | `NativeLoopExecutor(GatedChatModel(MLXChatModel(tag, priority: .background)))` | 模型 identifier（本机，不需要确认） |
| `claudeCode` | `ClaudeCodeLocator.locate`；App bundle 里有 `Contents/MacOS/amai-agent-relay`（`bundledRelay`，37-41） | `ClaudeCodeExecutor(executable, model, relay: [relay.path], principalName: "claude-code:<model>")` | `claude-code:<model>` |
| `apiKey` | 钥匙串里有 Key | `NativeLoopExecutor(GatedChatModel(config.apiKeyClient(key)))` | `anthropic:<model>` / `openai:<model>` |
| `chatgptPlan` | `chatgptModel` 非空（**不检查是否已登录**，调用时才报错） | `NativeLoopExecutor(GatedChatModel(ChatGPTPlanClient(session, model, effort)))` | `chatgpt-plan:<model>` |

`engine(_:confirmed:context:)`（82-92）在此之上加确认判定；每次调度运行前重新构造一次（无缓存）。`NativeLoopExecutor` 的默认参数：`maxOutputTokensPerCall = 4096`、`temperature = 0.3`、`maxModelRetries = 2`、`retryBackoff = 1s`（`NativeLoopExecutor.swift:31-35`）；单次模型调用上限 `modelCallTimeout = 120s`（`Sources/AmaiAgent/AgentExecutor.swift:52`）。助手的默认 `maxTokens = 2048`、`temperature = 0.3`（`Sources/AmaiAssistant/AssistantSession.swift:23-24`）。

---

### C.8 并发模型与进程内共享状态

全部 [已验证]，除非另注。

- **值类型客户端**：`AnthropicClient`、`OpenAIClient`、`ChatGPTPlanClient`、`ClaudeCodeClient`、`HTTPTransport`、`EgressGate`、`GatedChatModel`、`KeychainStore` 都是 `Sendable` struct，无内部可变状态；每次调用起一个非结构化 `Task`，靠 `AsyncThrowingStream.onTermination` 取消。
- **唯一的 actor**：`ChatGPTSession`。可变状态 `credential`、`refreshTask`、`structuredOutputUnsupported`。App 全程只有一个实例（`AppModel.chatGPT`），被助手、记忆生成、分类器三处共享。跨进程没有任何协调。
- **锁保护的引用类型**：`LoopbackServer`（`NSLock` + 串行 `DispatchQueue`，`@unchecked Sendable`）、`OutputCollector`、`LineSplitter`、`InMemorySecretStore`、`OnceFlag`。
- **静态 / 单例**：`EgressGate.standard`；`URLSession.shared`（所有客户端与 `SIWCEndpoints` 的默认值，App 未注入别的）；`ChatGPTSession` 的静态 `encoder` / `decoder`；各类型的常量（默认模型、别名、`terminalRefreshErrors`）。没有全局可变状态。
- **超时层次**：URLRequest 空闲超时 300 秒（客户端）；令牌端点 30 秒；模型列表 30 秒；登录等待回调 300 秒；Claude CLI 300 秒（分类器 120 秒、状态检查 20 秒）；`NativeLoopExecutor` 每次模型调用 120 秒（外层，先到）。
- **重试层次**：
  - 非流式 `generate`：`HTTPTransport` 2 次，2 秒 / 4 秒。
  - 流式对话：客户端不重试；`ChatGPTPlanClient` 仅对 401 刷新后重发一次。
  - `NativeLoopExecutor.callModel`（`NativeLoopExecutor.swift:191-238`）：超时、流未到 `finished` 即关闭、以及 `isRetryable(error)` 为真时重试最多 2 次。默认的 `isTransientNetworkError`（67-76）**只认 `URLError`**，而云端客户端已把 `URLError` 映射为 `CloudError.network`（`CloudChat.swift:46-53`），429 / 5xx 也是 `CloudError`；全仓库没有调用方覆盖 `isRetryable`。结果：记忆生成走 API Key / ChatGPT 订阅时，网络错误、429、5xx 在这一层不重试，直接以 `modelError` 结束这次运行。
- **取消的缺口**：`ClaudeCodeSchemaChatModel` 取消其 Task 后，底层 `SystemProcessRunner.run` 不响应取消（C.4），`claude` 子进程会跑到结束或 120 秒超时。
- **主线程上的同步 I/O**：`ChatGPTSession.init` 读钥匙串（在 `AppModel.init` 中）；设置页 `refreshStoredKeys` 读钥匙串；`MemoryGenerationEngineFactory.principal` 在求设置页显示内容时读钥匙串并扫描文件系统找 `claude` [推测：这些调用点在 `@MainActor` 的视图 / 模型代码中，未逐一确认隔离域]。

---

### C.9 平台依赖清单

逐文件的 import 与实际用到的平台能力 [已验证]：

| 文件 | import | 平台相关点 | 可否直接用 Go 重写 |
|---|---|---|---|
| `AmaiCore/ChatModel.swift` | Foundation | `AsyncThrowingStream`、`JSONSerialization` | 是（纯数据契约；流 → channel / 回调 / SSE） |
| `AmaiCore/EgressGate.swift` | Foundation | 无 | 是，但依赖的 `RuleTextRedactor` / `RuleCloudProhibitionDetector` 规则必须逐条等价移植 |
| `AnthropicClient.swift` / `AnthropicChat.swift` | Foundation（+ AmaiCore） | `URLSession`、`URLRequest` | 是 |
| `OpenAIClient.swift` / `OpenAIChat.swift` | Foundation（+ AmaiCore） | 同上 | 是 |
| `CloudChat.swift` | Foundation、AmaiCore | `URLSession.bytes(for:)`、`AsyncBytes.lines`（丢空行的行为影响了 SSE 写法） | 是（Go 可按标准 SSE 以空行分隔） |
| `CloudTextClient.swift` | Foundation | `URLSession`、`String(localized:)` | 是；本地化文字应改为错误码，由 Client 翻译 |
| `ChatGPTPlanClient.swift` | Foundation、**os**（`Logger`，子系统 `com.amai.app`） | `URLSession` | 是 |
| `SubscriptionChat.swift` | Foundation、AmaiCore | `FileManager`（建工作目录） | 是 |
| `SIWCProtocol.swift` | **CryptoKit**（SHA256）、**Security**（`SecRandomCopyBytes`、`SecKeyCreateWithData`、`SecKeyVerifySignature`）、Foundation | 手写 DER 编码 RSA 公钥 | 是（`crypto/sha256`、`crypto/rand`、`crypto/rsa`；DER 手写部分可删） |
| `ChatGPTSession.swift` | Foundation | actor；`openURL` 回调（App 注入 `NSWorkspace.shared.open`） | 逻辑可以；**打开浏览器必须在 Client** |
| `LoopbackServer.swift` | **Network**（`NWListener`、`NWConnection`） | 绑定 127.0.0.1 | 是（`net/http`）；但监听必须和浏览器在同一台机器 |
| `KeychainStore.swift` | **Security**（`SecItem*`） | 登录钥匙串 | 否（需 cgo / keychain 库，或改存储方案） |
| `ClaudeCodeClient.swift` | Foundation | `Process`、`Pipe`、`DispatchSource`、`FileManager.homeDirectoryForCurrentUser` | 是（`os/exec`）；依赖本机已安装并登录的 `claude` |
| `ClaudeCodeSchemaChatModel.swift` | Foundation、AmaiCore | 无 | 是 |
| `ConsolidationModelConfiguration.swift` | Foundation | `Codable` | 是 |
| `Amai/ConsolidationModel.swift` | AmaiCloud、AmaiCore、Foundation | `String(localized:)` | 界面文字留在 Client |
| `Amai/MemoryGenerationEngine.swift` | AmaiAgent、AmaiAgentMCP、AmaiCloud、AmaiCore、AmaiInference、AmaiMemoryAgent、AmaiStore、Foundation | `Bundle.main.executableURL`（找 `amai-agent-relay`）、MLX | 装配逻辑可以；MLX 与 bundle 布局不行 |

没有用到 `AuthenticationServices`（登录用系统浏览器 + 回环端口，不是 `ASWebAuthenticationSession`）。

可直接移植为 Go 的纯逻辑：四家的请求体编码、四个流解析器（`AnthropicStreamParser`、`OpenAIStreamParser`、`ResponsesStreamParser`、`ClaudeCodeStreamParser`）、错误码映射、PKCE、ID token 校验、令牌刷新状态机、`ClaudeCodeLocator`、环境变量白名单、`CloudEngineGrant` 的判定、配置的容错解码。

留在 Client 或需要重新设计的：打开浏览器与回环回调；钥匙串；助手截图过滤（`EgressImageScreening` 依赖 Vision OCR 与前台窗口，`AssistantController.swift:158-165`）；本机 MLX 模型；界面文字。

---

### C.10 `Tests/AmaiCloudTests` 覆盖概览

3 个文件、1121 行，Swift Testing。HTTP 用 `URLProtocol` 桩（`MockURLProtocol`、`RoutedURLProtocol`），子进程用 `FakeRunner` / `FakeStreamer`，ID token 用测试内生成的 RSA 密钥签名（`TestSigner`）。以下测试名即行为规格 [已验证：读了测试名与个别用例，未运行]。

`CloudClientTests.swift`（非流式 + 钥匙串）

- Anthropic: headers, structured output and effort in the request; text block parsed
- Anthropic: refusal and max_tokens stop reasons are errors
- Anthropic: 429 and 529 are retried, 401 is not; the key never appears in errors
- Anthropic: retries stop after maxRetries
- missing key or model fails before any request
- OpenAI: bearer auth, strict json_schema response format, no reasoning_effort unless set
- OpenAI: reasoning_effort sent when configured; custom base URL
- OpenAI: refusal and length are errors
- masked key shows only the last four characters
- KeychainStore: set, read, replace and delete an API key —— **访问真实钥匙串**（随机前缀 `com.amai.tests.<UUID>`，213-228），不能直接作为 Go 规格

`CloudChatTests.swift`（流式对话）

- Anthropic chat: streamed text, thinking and tool call; request carries tools, caching and no sampling params
- Anthropic chat: HTTP errors and refusals surface as CloudError without the key
- OpenAI chat: streamed text and a tool call split across chunks; tool images follow as a user message
- Responses API: text deltas, function call items and completion
- Responses API request: function calls and outputs become input items
- OpenAI chat: truncation and refusal are errors
- Claude Code: a single message is sent as is, a conversation as a labelled transcript
- Claude Code chat: streams text deltas; the screenshot goes in as an image block before the text
- Claude Code chat: falls back to the result text when no deltas arrive; errors are classified
- real CLI: reads an image and streams —— 仅在设置环境变量 `AMAI_CLAUDE_CODE_TEST` 时运行，会消耗订阅额度

`SubscriptionTests.swift`

- SIWC：PKCE S256 matches the RFC 7636 example；first authorization registers with dynamic_agent_client, later ones reuse the issued client；ID token validation checks signature, issuer, audience, expiry and nonce
- 会话：sign-in registers, exchanges the code with PKCE, validates the ID token, and stores the credential；a callback with the wrong state is rejected；expiring tokens are refreshed once, serialized, and the rotated refresh token is saved；a terminal refresh error clears tokens but keeps the issued client ID；without the plan scope, inference is refused；sign-out revokes the refresh token and keeps the client and host IDs；model list keeps only visible models
- 套餐客户端：Responses request carries instructions, store:false, stream:true and a strict schema, SSE is assembled；an unsupported schema falls back to plain text for the rest of the run；usage limits map to planUsageLimit, before or during the stream；a stream that ends without response.completed is a failure, incomplete means truncated；a 401 triggers one token refresh and a retry
- Claude Code：runs claude -p text-only and isolated, prompt on stdin, without API key variables；falls back to result text when there is no structured output；errors are classified；status reads only login state from auth status output；locator prefers the configured path and finds nvm installs, newest first

闸门的测试不在这个目录：`Tests/AmaiCoreTests/EgressGateTests.swift`（7 条：指令只丢凭据；数据丢 L4 行；密码管理器整段拦下；redactor 失败即停；云端模型收到替换后的文字且图片只经过滤器；本机模型文字不变但截图仍过滤；本机模型请求原样）与 `Tests/AmaiAssistantTests/AssistantPrivacyTests.swift`。

测试没有覆盖的行为（从测试名清单判断）[推测]：`LoopbackServer` 的端口回退与超时；`SystemProcessRunner` / `SystemProcessStreamer` 的真实进程行为（超时、取消）；三个工厂的装配与确认判定（在 `Sources/Amai`，属于可执行 target）；ChatGPT 流式对话路径的 401 重发；`ClaudeCodeSchemaChatModel`。

---

### C.11 文档与代码不一致、遗留路径、潜在问题

**文档与代码不一致** [已验证]

1. ADR-0004 写"超时 120 秒"（`docs/decisions/0004-cloud-model-provider.md` 云端实现一节）；代码所有客户端默认 300 秒（`AnthropicClient.swift:28`、`OpenAIClient.swift:28`）。
2. ADR-0004 写"提示词缓存……不使用"；流式对话路径发送顶层 `cache_control`（`AnthropicChat.swift:46`），`docs/architecture.md:163` 也写了"云端因此命中前缀缓存"。ADR 未更新。
3. ADR-0004 / 0005 的隐私一节写"只发送记忆文本，不含截图、OCR 原文与观察记录"；现行为是云端引擎读取屏幕文字与窗口标题（`MemoryModelSections.swift:317`）。ADR-0015 头部声明修订了这一条，但 0004 / 0005 正文未改。
4. ADR-0015 第 159 行与 `docs/refactor-plan.md:1156` 说闸门已接入 `CloudLanguageModel`；`Sources` 里已没有这个类型，只剩 `Sources/AmaiMemoryCLI/main.swift:61` 的注释提到它。
5. ADR-0005 写 Claude Code 默认模型 `opus`、Anthropic 默认 `claude-opus-5-5`；`ClaudeCodeClient.defaultModel` / `AnthropicClient.defaultModel` 仍是这两个值，但配置的默认值已改为 `sonnet` / `claude-sonnet-5-5`（`ConsolidationModelConfiguration.swift:32-33,37,47`）。设置页的占位提示仍显示旧默认（`MemoryModelSections.swift:140`、`AssistantSettingsView.swift:83,93`）。
6. 注释过时：`CloudTextClient.swift:3`"只用于记忆整理；抽取层始终本地"；`ConsolidationModelConfiguration.swift:6`"抽取层不受此配置影响"；`Package.swift:169`"由 App 适配到记忆层的 MemoryLanguageModel"（该适配已不存在）。
7. `ChatModel.swift:143` 的示例标识 `mlx:gemma-4-e4b-it-4bit`、`anthropic:claude-opus-5-5` 只是示例，无影响。

**遗留 / 低使用路径** [已验证]

- `CloudTextClient.generate` 整套非流式实现（含 `HTTPTransport.send` 的重试、三家的结构化输出、`ChatGPTSession.structuredOutputUnsupported`）在 App 里只服务"测试连接"；真正带 Schema 的生产调用为零（分类器传 `schemaJSON: nil`）。Go 端可以只实现流式对话 + 一个连通性探测。
- 类型名 `ConsolidationModel*` 来自旧的"记忆整理"，为兼容配置键保留（`ConsolidationModel.swift:5`）。
- `ChatGPTSession.listModels(session:)` 的参数未使用（`ChatGPTSession.swift:223,228`）。
- `environment(executable:)` 在 `ClaudeCodeClient` 与 `ClaudeCodeExecutor` 各有一份，参数列表也各写一份，容易漂移。
- `ChatRequest.temperature` / `ephemeral` 对所有云端实现无效；`maxTokens` 对两条订阅路线无效。

**潜在问题**

| # | 问题 | 依据 | 标注 |
|---|---|---|---|
| 1 | 记忆生成的原生循环对云端的 429 / 5xx / 网络错误不重试（重试判定只认 `URLError`，客户端已转成 `CloudError`） | `NativeLoopExecutor.swift:67-76,227`；`CloudChat.swift:42-53`；无调用方覆盖 `isRetryable` | 已验证（代码路径）；失败后由调度下一轮再跑属推测 |
| 2 | `SystemProcessRunner.run` 不响应 Task 取消，分类器被取消后 `claude` 进程继续占用额度到超时 | `ClaudeCodeClient.swift:26-73` | 已验证 |
| 3 | system prompt 作为命令行参数传给 `claude`（`--system-prompt`），同机其他进程可通过进程列表看到；助手的 system 里若含用户相关内容即暴露 | `ClaudeCodeClient.swift:298`、`SubscriptionChat.swift:206` | 参数传递已验证；可见性与内容敏感度为推测 |
| 4 | Claude 订阅做记忆生成时不经 `GatedChatModel`，也没有任何 `EgressGate` 调用；凭据替换完全依赖入库时已做过 | `MemoryGenerationEngine.swift:55-57`；grep `AmaiAgentMCP`、`AmaiAgent` 无闸门引用 | 已验证；architecture.md:231 对此有明确说明，属已知设计 |
| 5 | `GatedChatModel` 不处理 `toolCalls[].argumentsJSON` 与 `providerState`：模型自己写出的工具参数与思考块在后续轮次原样回传 | `EgressGate.swift:125-145` | 已验证；实际风险低（内容来自模型本身）为推测 |
| 6 | 本机模型 + 未配置图像过滤器 + 请求带图 → 图片不经任何过滤直接给模型；与类型注释"L4 本机模型也不能读"的保证只在配置了过滤器时成立 | `EgressGate.swift:148-150` | 已验证；记忆生成的本机路径是否会带图未追踪 |
| 7 | 钥匙串条目未设可访问性与访问组；对外 MCP 等另一个二进制读取 API Key 时的行为（弹框 / 失败）未定义在代码里；读取失败一律表现为"未设置 Key" | `KeychainStore.swift:24-38`、`AmaiMCPServer.swift:341` | 属性缺失已验证；运行时表现为推测 |
| 8 | 设置页把完整 API Key 读进视图状态 | `MemoryModelSections.swift:361-365` | 已验证 |
| 9 | ChatGPT refresh token 轮换只在单进程内串行；多进程（或 Host + 旧 App 并存）同时刷新会互相作废 | `ChatGPTSession.swift:161-193`；`MemoryEngineClassifier.swift:11` | 已验证（代码承认此约束） |
| 10 | SIWC 端点、`dynamic_agent_client`、scope 名称、错误码全部硬编码且无配置入口；其"官方公开"属性只有注释与 ADR 佐证 | `SIWCProtocol.swift:9-26` | 硬编码已验证；合规性**未能确认** |
| 11 | ID token 校验：`kid` 为空时取第一把 RSA 密钥；JWKS 与 OIDC 配置每次登录现取、不缓存、不校验 HTTP 状态码 | `SIWCProtocol.swift:179-194,284` | 已验证 |
| 12 | `LoopbackServer` 只读一次 `receive`（最多 16 KB）就解析请求行；任何本机进程都能向回调端口发请求，防护只有 `state` 比对 | `LoopbackServer.swift:90-109`；`ChatGPTSession.swift:86` | 已验证 |
| 13 | Claude CLI 的错误归类依赖英文子串，CLI 文案或语言变化即失效；`rate limit` 被归为 `.planUsageLimit` | `ClaudeCodeClient.swift:360-373` | 已验证 |
| 14 | SSE 解析假设每个 `data:` 行是完整事件，不支持多行 data；忽略 `event:` 之外的字段 | `CloudChat.swift:31-40` | 已验证；对当前三家够用为推测 |
| 15 | `chatgptPlan` 模式下工厂不检查登录状态，设置页能"确认发送范围"并写入授权，之后每次运行才在调用时失败 | `MemoryGenerationEngine.swift:63-66` | 已验证 |
| 16 | `ClaudeCodeLocator` 在给了配置路径但该路径不可执行时直接返回 nil，不回退到自动查找 | `ClaudeCodeClient.swift:219-222` | 已验证 |
| 17 | `CloudError.description` 是本地化的界面文字且定义在云端模块里；`NativeLoopExecutor` 只记录错误的类型名（`CloudError`），丢失具体 case | `CloudTextClient.swift:68-86`；`NativeLoopExecutor.swift:226` | 已验证 |
| 18 | `KeychainStoreTests` 会在开发机登录钥匙串里真实增删条目 | `Tests/AmaiCloudTests/CloudClientTests.swift:213-228` | 已验证 |

**对 Host–Client 拆分的含义**（综合，[推测] 为主）

- **凭据归属**：API Key 与 ChatGPT 令牌目前绑定在 App 签名下的登录钥匙串。Go Host 是另一个二进制，需要决定是迁移条目、由 Client 代读后下发，还是换存储；`SecretStore` 协议（三个方法）是现成的抽象缝。
- **ChatGPT 会话必须单一属主**：刷新串行与令牌轮换要求只有 Host 持有 `ChatGPTSession`。登录却需要浏览器与 `127.0.0.1` 回环回调，这两样必须在用户面前的那台机器上——若 Host 与 Client 不同机，流程要拆成"Client 起回环并拿 code，Host 换令牌"，且 `redirect_uri` 在授权与换令牌两步必须一致。
- **Claude 订阅绑定本机**：依赖 Host 所在机器上用户自己安装并登录的 `claude`，以及随 App 打包的 `amai-agent-relay`（`bundledRelay` 从 App bundle 里找）。Host 独立后 relay 的分发位置要重定。
- **闸门拆成两半**：文字规则（凭据替换、L4 行检测）是纯逻辑，可在 Host 里实现，但必须与 Swift 版逐字节一致（确定性关系到前缀缓存，也关系到入库时与外发时结果一致）；助手的截图过滤依赖 Vision OCR 与前台窗口状态，只能在 Client 完成后再把图交给 Host。
- **确认状态现在分散在两处**：`config.json`（`confirmedCloudEngine`、`cloudAcknowledged`、`cloudEngineImages`）与主数据库的 grants 表，由 `AppModel` 在内存里协调并同步。Host 需要成为这两者的唯一写入方，否则"换模型即撤销授权"的不变量守不住。
- **配置读取者不止一个**：对外 MCP 进程自己读 `config.json` 的 `consolidationModel` 段并自己读钥匙串、自己起 `claude`。拆分后这条旁路应改为向 Host 请求分类。
- **`ChatModel` 流要跨进程**：现在的取消语义是"停止迭代"，错误是带类型的 Swift 值。跨进程后需要显式的取消消息与结构化错误码（至少覆盖 `CloudError` 的 15 个 case，上层对 `.signInRequired` / `.planUsageLimit` / `.toolNotFound` 有不同的界面处理）。

**没能确认的事项**

- SIWC 各端点、`dynamic_agent_client` 注册方式、scope 与错误码是否与 OpenAI 当前公开文档一致（未访问外部文档）。
- Anthropic 顶层 `cache_control`、`output_config.effort` / `format` 与代码中模型 id（`claude-opus-5-5`、`claude-sonnet-5-5`、`gpt-6.2-sol`）的线上有效性（未对照官方文档，未发请求）。
- 钥匙串条目在另一个二进制（`amai-mcp`、未来的 Go Host）读取时的实际表现；未读钥匙串。
- 测试是否全部通过（未运行）。
- `RuleTextRedactor` / `RuleCloudProhibitionDetector` 的具体规则只确认了位置，未逐条审读（不在本节范围）。
- `ClaudeCodeExecutor` 与内部 MCP 入口的细节（另有人审）；本节只确认了它不依赖 AmaiCloud、不经闸门。
- 记忆生成的本机路径是否会向模型附带图片（影响问题 6 的实际严重度）。

---

## D. 本地模型运行时（MLX）与嵌入

审计方式：只读。完整阅读 `Sources/AmaiInference/` 全部 12 个文件、`Sources/AmaiCore/ChatModel.swift`、`Sources/AmaiCore/TextEmbedding.swift`、`Package.swift`、`Package.resolved`、`scripts/build-mlx-metallib.sh`，并追踪到 `Sources/Amai`、`AmaiAgent`、`AmaiAssistant`、`AmaiMemory`、`AmaiPrivacy` 的调用点。未运行构建、测试、应用或推理。
标注：**[已验证]** = 直接从代码读到；**[推测]** = 由代码推断的行为或风险，未经运行确认。

先纠正任务书里的一个前提：**App 实际使用的本地对话实现不是 `MLXTextChatModel`，而是 `MLXChatModel`**（`Sources/AmaiInference/MLXModelProvider.swift:43`）。`MLXTextChatModel` 只是开发评测用的纯文本模型入口（见 D.5）。

---

### D.1 LocalModelRuntime / LocalModelHost 的结构

| 事实 | 位置 | 状态 |
|---|---|---|
| `LocalModelRuntime` 是**无实例的 `enum` 命名空间**，不是 actor。内部一张进程级静态表 `hosts: OSAllocatedUnfairLock<[String: LocalModelHost]>` | `LocalModelRuntime.swift:14-15` | 已验证 |
| `host(for:)`：按标签查表，没有就创建并登记。**表项永不移除**（没有删除代码） | `LocalModelRuntime.swift:17-24` | 已验证 |
| `LocalModelHost` 是 **`public actor`**，一个标签一个实例，是该模型权重（`ModelContainer`）与全部 KV cache 的唯一持有者 | `LocalModelRuntime.swift:60, 82` | 已验证 |
| 「标签」= Hugging Face Hub 仓库 id 字符串，如 `mlx-community/gemma-4-e4b-it-4bit`。来源是配置里的 `extraction.modelTag`（记忆生成）与 `AssistantModelChoice.localModelTag`（助手） | `LocalModelCatalog.swift:6`；`AppModel.swift:322`；`AssistantConfiguration.swift:171` | 已验证 |
| 「共享权重」的实现就是这张表：`MLXChatModel.init` 与 `MLXModelProvider.init` 都调 `LocalModelRuntime.host(for: modelTag)`，同标签拿到同一个 actor。**没有引用计数** | `MLXModelProvider.swift:17, 57` | 已验证 |
| 记忆生成：`NativeLoopExecutor(GatedChatModel(MLXChatModel(tag, priority: .background)))` | `Sources/Amai/MemoryGenerationEngine.swift:50` | 已验证 |
| 助手：`MLXChatModel(modelTag:)`，默认 `priority: .interactive` | `Sources/Amai/Assistant/AssistantConfiguration.swift:171`；`MLXModelProvider.swift:53` | 已验证 |

**加载**（`loadContainer`，`LocalModelRuntime.swift:763-796`，已验证）
- 惰性；并发加载用 `loadTask` 去重（`:765`）。
- 只用 `VLMModelFactory.shared.loadContainer(from: #hubDownloader(), using: #huggingFaceTokenizerLoader(), …)`（`:774-778`）。故意不用通用加载函数：后者 VLM 失败会静默改用纯文本模型（`:769-771`）。
- 已知标签映射到 `VLMRegistry` 的预置配置，其他标签用 `ModelConfiguration(id:)`（`:64-69, 160`）。
- 模型未在本地时直接抛 `ModelProviderError.modelNotInstalled`，**绝不自动下载**（`:199, 280, 356, 580`）。
- 加载成功后设 `MLX.Memory.cacheLimit = 1024 MiB`（`:72, 789`）——这是 **MLX 全局设置**，不是每 host 的。

**卸载策略**（已验证）
- 空闲卸载：默认 `idleUnloadAfter = 300` 秒（`:81`），每次请求结束时 `scheduleUnload()` 重新计时（`:798-809`），请求开始时取消。
- 常驻：`setIdleUnload(after: nil)`（`:172-180`）。唯一调用方是 `AssistantController.keepResident`：助手用本地模型时把该标签设为常驻并 `warmUp()`，换模型时把旧标签恢复为 300 秒（`Sources/Amai/Assistant/AssistantController.swift:177-191`）。
- 内存压力：每个 host 在 `init` 里注册 `DispatchSource.makeMemoryPressureSource(eventMask: .critical)`（`:161-166`）；触发时若 120 秒内有交互式对话则暂缓（`chatActivityGrace`，`:74, 755-761`），否则卸载。
- `unload` 同时丢弃 `held / committed / speculative / anchor` 并 `MLX.Memory.clearCache()`（`:741-753`）。

**内存上限**（已验证）
- 没有硬上限。唯一的准入检查是 `LocalModelRuntime.makeRoom(for:)`（`:28-37`）：**仅交互式优先级的加载**触发（`:766`）；若「要加载的模型 + 已加载的其他模型」的目录估算内存（`LocalModelCatalog.memoryGB`，目录外的模型按 8 GB）超过物理内存的 60%，卸载**全部**其他已加载模型。
- 后台优先级的加载不做这项检查；嵌入模型（`MLXTextEmbedder.Host`）不在这张表里，不计入。

---

### D.2 InferenceGate

文件：`Sources/AmaiInference/InferenceGate.swift`（97 行，已验证）。

- **类型**：`final class InferenceGate: Sendable`，状态在 `OSAllocatedUnfairLock<State>` 里；进程级单例 `InferenceGate.shared`（`:15-16`）。`init` 是 public，测试可建独立实例。
- **语义**：全局互斥，同一时刻只有一个持有者（`busy`，`:24, 43-44`）。跨模型、跨标签、跨对话与嵌入**共用这一把锁**。
- **优先级**：两条 FIFO 等待队列 `interactive` / `background`（`:25-26`）。`release` 时先出交互式队列，再出后台队列（`:70-74`）。
- **不抢占**：正在进行的生成不会被打断（注释 `:13`；代码里没有任何取消持有者的路径）。交互式请求最多等一次正在进行的调用——但对记忆生成来说「一次调用」是一整轮生成，最长可达 `maxOutputTokensPerCall = 4096` token（`NativeLoopExecutor.swift:31`）。
- **饥饿**：没有老化机制。交互式请求持续到来时后台请求无限期等待 **[已验证：代码无 aging]**。后台调用方的等待时间计入 `modelCallTimeout`（默认 120 秒，`AgentExecutor.swift:52`），超时后按可重试错误处理（`NativeLoopExecutor.swift:220-222`）**[推测：因此长时间交互会让记忆生成这一步超时重试，而非挂死]**。
- **取消**：`acquire` 在排队期间被取消时从队列移除并抛 `CancellationError`，不占闸门（`:54-61`）。闸门本身无超时。
- **软推迟（第二层机制）**：`interactiveRecentlyActive(within: 30)`（`:90-96`）——有交互式持有者、有交互式等待者、或 30 秒内有过交互式请求时返回 true。唯一的 App 调用方是 `AppModel` 的 `heavyWorkAllowed` 闭包（`Sources/Amai/AppModel.swift:236-244`），它同时被用作记忆生成调度器的 `shouldRun`（`:410`）和旧缓冲排空 / OCR 的 `shouldRun`（`:270, 349`）。即：**用户在用助手时，后台工作整批不开始**，而不是只靠闸门排队。

**谁获取闸门**（已验证）

| 获取方 | 优先级 | 位置 |
|---|---|---|
| `LocalModelHost.generate`（单次调用） | 调用方给定 | `LocalModelRuntime.swift:202-203` |
| `LocalModelHost.chat`（对话，两条路径共用） | 调用方给定 | `:240-245` |
| `LocalModelHost.prefill` | 调用方给定 | `:282-286` |
| `MLXTextEmbedder.Host.embed` | 问题向量 `.interactive`，批量补算 `.background` | `MLXTextEmbedder.swift:53, 99-101` |

不经过闸门的路径：`LocalModelHost.warmUp()`（只加载权重，`:184-192`）；`MLXTextChatModel.Holder`（评测用，`MLXTextChatModel.swift:57-81`）。

---

### D.3 前缀缓存 / KV cache

`LocalModelHost.chat` 按 `usesPrefixCache(request)` 分两条路径（`LocalModelRuntime.swift:246-250, 267-272`，已验证）：

| 请求形态 | 路径 |
|---|---|
| `ephemeral == true` | 会话路径，不读不写任何缓存 |
| 无工具，且最后一条消息无图片 | 前缀缓存 |
| 有工具，且从最近一条 user 消息起的所有消息都无图片 | 前缀缓存 |
| 其余（本轮带图片） | 会话路径（`MLXLMCommon.ChatSession`） |

#### D.3.1 前缀缓存路径（`runPrefixChat`，`:346-518`）

- **缓存什么**：`PrefixCache` = 一份 `[KVCache]`（各层的 KV 状态）+ token 账本 `tokens: [Int]`（`:108-123`）。
- **键是什么**：**没有键**。每次把 `system + messages + tools` 按模型的对话模板完整渲染成 token（`promptTokens`，`:521-528`），与账本做**逐 token 最长公共前缀**比较（`commonPrefix`，`:564-569`）。比较的是 token 而不是消息。
- **每个 host 最多三份**（`:126-137`）：
  - `committed`：上一轮完整结束后的缓存（含模型的原始输出）。
  - `speculative`：在 `committed` 副本上预填充了「下一条消息开头」的缓存（由 `prefill` 产生）。
  - `anchor`：上一个请求**开始生成之前**的缓存副本，停在「以后的提示词一定还以它开头」的位置。
- **选择规则**（`:379-395`）：三份里取公共前缀最长的；账本整个是新提示词的前缀就直接接着算；否则尝试 `trimPromptCache` 回退到公共前缀；回退不了（Gemma 滑动窗口层 `RotatingKVCache` 超过窗口后不能回退，`canTrimPromptCache` 为 false）就换下一个候选；都不行则 `newCache` 从头算。
- **为什么需要 `anchor`**（`:131-137, 399-420`）：模型生成的一轮不一定能被模板原样渲染回来（调用工具前说的话被模板挪位、参数写法、结束符不同；Gemma 4 26B 在「轮到模型」的引导后加一个空思考段）。这时 `committed` 不再是下一份提示词的前缀。`anchor` 的位置通过「假想模型已答了一句 `"A"` 再渲染一遍，取两份的公共前缀再退 3 个 token」确定（`:405-408`）。
- **何时失效**：
  - `resetChat()`（`:256-261`）与 `unload()`（`:741-753`）清空全部。
  - 每次请求开始时三份都置 nil（`:365-367`），生成结束后写回新的 `committed` 与 `anchor`（`:498-499`）。`speculative` 不保留。
  - 账本与缓存实际处理的 token 数对不上时丢弃（`:330, 419, 491-492`）。
  - 被取消的一轮**保留缓存**，账本如实截断，下一个请求按公共前缀处理（`:489-491`）。
  - 不落盘；进程退出即失。
- **容量**：每 host 只有这一组缓存，**不是按会话分的**。同一标签上的两个使用者（例如助手与记忆生成选了同一个模型）交替请求时互相顶掉对方的缓存 **[推测：代码里没有按使用者区分的结构；`heavyWork` 的 30 秒推迟降低了交替的频率，但不消除]**。

#### D.3.2 `prefill`（`:279-344`）

- 只对**无工具**且走前缀缓存的请求生效（`:280`），返回新算进缓存的 token 数。
- 约定：`request.messages` 最后一条若是 user，表示「下一条消息会以这段文字开头」。实现上用两个不同的后缀各渲染一遍取公共前缀再退 3 个 token（`:301-308`），在 `committed` 等的**副本**上计算，结果存入 `speculative`。
- 调用方：`ChatModel.prepare`（`ChatModel.swift:160`）→ `MLXChatModel.prepare`（`MLXModelProvider.swift:68-70`）→ `AssistantSession.prepare`，先预热 system + 历史，再预填屏幕上下文块（`Sources/AmaiAssistant/AssistantSession.swift:173, 183`）。

#### D.3.3 会话路径（`runChat` / `prepare`，`:571-733`）

- 持有一个 `HeldSession`：`key`（`system` 与全部工具定义的哈希，`sessionKey`，`:813-822`）+ `signature`（已进缓存的消息指纹序列，`fingerprint`，`:826-837`，含 role / text / toolCallId / toolCalls，**不含图片**）。
- 复用条件：非 ephemeral、`key` 相同、`signature` 是本次消息指纹的**真前缀**（`:686-688`）。否则重建会话，把最后一条之前的消息作为历史一次性 prefill。
- 图片去重：与上一张的 dHash 汉明距离 ≤ 5 时不重发截图（`:76, 713-725`），依赖 `ChatImage.perceptualHash`（`ChatModel.swift:43`）。
- 失效：取消、出错、上游退回过工具调用（`rejectedUpstream`）都 `invalidate`（`:627-656`）。走前缀缓存路径时也会把 `held` 丢掉（`:354`）。

#### D.3.4 与 Agent 多步循环的配合

- `NativeLoopExecutor` 每一轮重发**完整的** `system + tools + messages`，消息列表只追加（`Sources/AmaiAgent/NativeLoopExecutor.swift:9-11, 108-167`）。重试重发同一份请求（`:192`）。不做上下文压缩。
- 记忆生成的请求带工具、纯文字 → 走前缀缓存路径（工具结果里带图片时除外）。带工具时生成循环交给上游 `generateTask`，用 `RecordingIterator` 记下生成的 token 以维护账本（`LocalModelRuntime.swift:432-464, 536-552`）。
- 集成测试「tool rounds process only the new tokens, and the answer equals a run from scratch」对应这一行为（`Tests/AmaiInferenceTests/MLXIntegrationTests.swift:144`）。

#### D.3.5 上层必须感知的部分（已验证）

写在 `ChatModel` 契约里的要求，不是 MLX 特有的：
1. 请求无状态，每次给完整的 system、工具、消息（`ChatModel.swift:6-7`）。
2. `system` 同一会话内必须字节一致（`ChatModel.swift:98`）。
3. 消息列表只追加、不改写（`ChatModel.swift:6-7`）。
4. `prepare` 之后的真实请求只能在预告的那条 user 消息后面追加（`ChatModel.swift:158-159`）。
5. `ephemeral: true` 的一次性请求不得顶掉对话缓存（`ChatModel.swift:104-105`）。

上层为此做的配合：`ContextBuilder` 把提示词按「越稳定越靠前」排列（`Sources/AmaiAssistant/ContextBuilder.swift:4-9, 35, 148`）；`GatedChatModel` 的凭据替换是确定性的，保证前缀照常命中（`Sources/AmaiCore/EgressGate.swift:97`）；`AssistantSession` 历史超过 80,000 字符时丢最早的轮次，注释明说会让缓存重建一次（`AssistantSession.swift:25-26`）。

---

### D.4 Gemma 工具调用修复与 ThinkingFilter

三者都是**对 mlx-swift-lm 3.32.3 上游行为的补丁**，全部在模型运行时内部，上层看不到。

| 组件 | 解决的问题 | 是否模型专用 | 位置 |
|---|---|---|---|
| `GemmaToolArguments.repairing` | 上游 `GemmaFunctionParser` 只在参数值**整个**是带定界符 `<\|"\|>` 的字符串时去定界符；数组 / 对象里的字符串解析不出来，整个值落回成一段文字。这里把「以 `[` 或 `{` 开头且含定界符」的字符串值重新读成数组 / 对象；读不出来原样保留 | 是，Gemma 4 的写法。无定界符时直接返回（`:17`），对其他模型是空操作 | `GemmaToolArguments.swift:1-76`；调用点 `LocalModelRuntime.swift:878` |
| `GemmaToolCallText.parse` | 模型把整个数组又包进一层定界符时，上游读到第一个内层定界符为止，原文已丢。做法：开启上游的严格 schema 校验（`params.toolCallPolicy.validation = .strict`，`:377, 677`），被退回的调用带原文（`RejectedToolCall.rawTextPreview`），在这里按 `call:name{key:value,…}` 的写法重读 | 是。`marker(forFormat:)` 只认 `gemma4`（`<\|"\|>`）与 `gemma`（FunctionGemma 的 `<escape>`），其他格式返回 nil（`GemmaToolCallText.swift:34-40`） | `GemmaToolCallText.swift:1-188`；调用点 `LocalModelHost.recover`，`LocalModelRuntime.swift:865-872` |
| `ThinkingFilter` | 从流式输出里去掉 `<think>…</think>` 与 Gemma 的 `<\|channel>…<channel\|>` 思考块；处理标记被切在两个分片之间；未闭合的思考块丢弃 | 否。纯字符串处理，两种标记写死（`:6`） | `ThinkingFilter.swift:1-66` |

`recover` 读不出来时的约定（`LocalModelRuntime.swift:859-872`，已验证）：仍然交出一次工具调用，名字保留或用 `"unreadable_tool_call"`，参数是空字符串（非法 JSON）。目的是让工具宿主回给模型「参数不是合法的 JSON」并计入无效调用，否则这一轮看起来只是「没调用工具」。**这是上层可见的行为**：Agent 宿主必须能处理不存在的工具名与非法的 `argumentsJSON`。

背景事实（来自代码注释，未独立验证）：记忆生成的每次写入都带证据数组，没有这些修复时本地 Gemma「一条活动、一条记忆都写不进去」（`GemmaToolArguments.swift:7-8`，引 `eval/experiments/E17`）。

---

### D.5 ChatModel 的本地实现

#### D.5.1 `MLXChatModel`（App 实际使用）

`MLXModelProvider.swift:43-81`，薄封装，全部转给 `LocalModelHost`（已验证）：

| 契约项 | 实现 |
|---|---|
| `identifier` | `"mlx:" + 标签最后一段`，如 `mlx:gemma-4-e4b-it-4bit`（`:20-22`） |
| `sendsDataOffDevice` | `false` |
| `supportsImages` / `supportsTools` | 都写死 `true`（`:47-48`），不看实际模型 |
| `stream` | `host.chat(request, priority:)` |
| `resetConversation` | `host.resetChat()` |
| `prepare` | `host.prefill(request, priority:)` |

- **工具 schema 进提示词**：`toolSpec` 把 `ChatToolSpec` 转成 OpenAI 风格的 `{"type":"function","function":{name, description, parameters}}`（`LocalModelRuntime.swift:884-894`），经 `UserInput(chat:tools:)` 交给 `context.processor.prepare`，由**模型自带的 Jinja 对话模板**渲染（`:526`）。`parametersJSON` 解析失败时退化为空 object schema。Amai 自己不拼工具提示词。
- **system**：作为第一条 `Chat.Message.system`，不用 `ChatSession.instructions`（后者每轮重新插入，`:669-670`）。
- **采样参数**：只设 `maxTokens` 与 `temperature`（`:372-374, 672-674`），其余用 `GenerateParameters()` 的上游默认值。没有 top-p / top-k / 重复惩罚 / seed 的入口。
- **默认值**：`ChatRequest` 默认 `maxTokens 2048, temperature 0.3`（`ChatModel.swift:109`）；记忆生成每次调用上限 4096、temperature 0.3（`NativeLoopExecutor.swift:31-32`）。
- **上下文窗口**：**运行时不做任何处理**——没有截断、没有 token 计数上限检查。约束全在上层：助手按字符数丢旧轮次（`AssistantSession.swift:26`），Agent 靠步数 / token / 墙钟预算（`MemoryGenerationTask.swift:117-120`）。
- **流式**：`AsyncThrowingStream<ChatEvent, Error>`，事件为 `.text` / `.toolCall` / `.finished(ChatUsage)`。本地实现不发 `.providerState`。`ChatUsage.cachedInputTokens` 在前缀缓存路径上是复用的 token 数（`:505-508`）。
- **结束原因**：`ChatEvent.finished` 不带结束原因，上层从 `outputTokens >= maxTokens` 推断截断（`NativeLoopExecutor.swift:134-135`）。
- **取消**：终止对流的迭代 → `continuation.onTermination` 取消内部 Task（`LocalModelRuntime.swift:252`）。无工具时逐 token 检查 `Task.isCancelled`（`:472`）；带工具时显式取消上游任务并 `await task.value` 等它停下后才碰缓存（`:458-463`）。取消后流以 `CancellationError` 结束。
- **错误**：`ModelProviderError.modelNotInstalled / loadFailed / generationFailed`（`ModelProvider.swift:45-49`）。

#### D.5.2 `MLXTextChatModel`（仅评测）

`MLXTextChatModel.swift:15-103`（已验证）：用 `LLMModelFactory` 加载纯文本模型；`supportsImages = false`、`supportsTools = false`；自己的 `actor Holder`，**不进 `LocalModelRuntime` 登记、不经 `InferenceGate`**、无空闲卸载、无 KV cache 复用；不是真流式（整段生成完一次 yield）；tool 消息被丢弃。调用方只有评测：`AmaiAgentCLI/PrivacyClassEval.swift:19`、`AmaiBenchmark/Effectiveness/QARun.swift:65`、`AmaiBenchmark/Legacy/*`、`AmaiMemoryCLI/QAEvalCommand.swift:247`。**App 不使用**。

---

### D.6 模型目录与下载

**目录**（`LocalModelCatalog.all`，`LocalModelCatalog.swift:19-25`，已验证）

| 显示名 | 标签（Hub id） | 量化 | 下载 | 内存估算 | verified |
|---|---|---|---|---|---|
| Gemma 4 E2B | `mlx-community/gemma-4-e2b-it-4bit` | 4bit | 2 GB | 3 GB | false |
| Gemma 4 E4B（默认） | `mlx-community/gemma-4-e4b-it-4bit` | 4bit | 5 GB | 8 GB | true |
| Gemma 3 12B | `mlx-community/gemma-3-12b-it-qat-4bit` | QAT 4bit | 8 GB | 10 GB | false |
| Gemma 4 26B | `mlx-community/gemma-4-26b-a4b-it-4bit` | 4bit | 16 GB | 18 GB | true |

- 大小是手写的整数 GB，不是从 Hub 读的。全部是视觉语言模型。
- `recommended`：内存估算 × 3 ≤ 本机内存的最大已验证模型（`:36-39`）。
- 嵌入模型不在目录里，单独写在 `MLXTextEmbedder.defaultModelTag`（见 D.7）。

**下载**（`LocalModelDownloader.download`，`LocalModelDownloader.swift:21-70`，已验证）
- 来源：mlx-swift-lm 的 `#hubDownloader()` 宏，`download(id: tag, revision: "main", matching: ["*.safetensors", "*.json", "*.jinja"], useLatest: false)`（`:18, 43-44`）。即 **Hugging Face Hub 的 `main` 分支**。
- 镜像：`Sources/AmaiInference` 与 `Sources/Amai` 里没有任何 endpoint / 镜像配置（grep `HF_ENDPOINT|hf-mirror|endpoint` 无结果）。**是否受环境变量 `HF_ENDPOINT` 影响取决于 swift-huggingface 的实现，未确认**。
- 只由用户在设置里发起（`AppModel.downloadLocalModel`，`AppModel.swift:1060-1083`）；取消后已下载部分留在缓存，可续传。
- 进度：自己轮询磁盘字节数（Hub 缓存 + `NSTemporaryDirectory()` 下的 `CFNetworkDownload_*.tmp`），每 500 ms 一次（`:29-39, 79-89`）。

**存放路径**：`~/.cache/huggingface/hub/models--<org>--<name>/snapshots/<revision>/`（`LocalInferenceBackend.hubCacheURL`，`LocalInferenceBackend.swift:13-16, 21-22`）。是 **Hugging Face 的标准共享缓存**，不在 Amai 的数据目录里，与其他使用 HF 缓存的工具共用。

**校验**（`LocalInferenceBackend.isInstalled`，`:20-43`，已验证）：只检查文件存在且非空——单个 `model.safetensors`，或 `model.safetensors.index.json` 的 `weight_map` 列出的全部分片。**没有哈希 / 签名校验，没有固定 revision**（下载 `main`，任何一个 snapshot 目录有权重即算已安装）。

---

### D.7 嵌入

**模型**（`MLXTextEmbedder.swift:19-38`，已验证）
- `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`，下载约 330 MB。
- 维度：**代码里没有写死维度**；ADR-0011 与注释说是 1024 维（`docs/decisions/0011-assistant-qa-pipeline.md:84`）。检索时只校验「存的向量字节数 = 查询向量长度 × 4」（`Sources/AmaiMemory/MemoryHybridSearch.swift:271`）。**1024 这个数字未在代码中验证，标为文档事实**。
- 输入约定：问题加一段英文 `Instruct: … Query:` 前缀，段落不加；末尾补 `<|endoftext|>`；截断到 512 token（`:32-38, 109-113`）。输出经 `context.pooling(…, normalize: true)` 得单位向量（`:123`）。
- `similarityRange = 0.30...0.62`：按该模型实测标定的相似度刻度，属于 `TextEmbedder` 契约的一部分（`TextEmbedding.swift:10-12`）。**换嵌入模型必须重新标定这个区间**。
- `identifier = "mlx:Qwen3-Embedding-0.6B-4bit-DWQ"`，向量按它分开存放（`:42`）。

**运行时**（`MLXTextEmbedder.Host`，`:71-165`，已验证）
- 独立的 `actor`，自己的每标签登记表 `EmbedderHosts`（`NSLock` + 字典，`:169-181`），**不在 `LocalModelRuntime` 里**。
- 经 `InferenceGate.shared`；空闲 300 秒卸载；`setResident(true)` 常驻（助手用本地对话模型时随之常驻，`AssistantController.swift:184`）。
- **没有内存压力处理，不计入 `makeRoom`**（与 `LocalModelHost` 不同）。

**调用链**（已验证）
- 唯一的 App 实例：`AppModel.memoryEmbedder = MLXTextEmbedder()`（`AppModel.swift:112`）→ `AssistantController.Environment.embedder`（`:378`）→ `DatabaseMemorySource`（`AssistantController.swift:143`）。
- 问题向量：`MemoryIndex.search` → `queryVector`，**2 秒超时**后退回纯关键词（`MemoryHybridSearch.swift:44, 300-311`）。
- 段落向量：`AssistantController.embedPendingMemory`（`:203-217`）→ `DatabaseMemorySource.embedPending`（`Sources/AmaiAssistant/DatabaseMemorySource.swift:153-157`）→ `MemoryIndex.embedPending`（`MemoryHybridSearch.swift:134-166`），每批 16 块，每次最多 2000 块。
- **记忆生成 Agent 不使用嵌入**（`AmaiMemoryAgent` 里没有 `TextEmbedder` 的引用）。

**存储位置**（已验证）——**不在 AmaiStore 主数据库里**
- grep `embedding|vector|向量` 在 `Sources/AmaiStore` 无结果。
- 向量在 `AmaiMemory` 的索引数据库：表 `embedding(model TEXT, hash TEXT, vector BLOB, PRIMARY KEY(model, hash))`（`Sources/AmaiMemory/MemoryIndexDatabase.swift:81-86`），`chunk.hash` 关联（`:71-72`）。
- 文件：`<paths.index>/assistant-recall.sqlite`（`AppModel.swift:375-376`），与主数据库分开。
- 编码：`[Float]` 的原始内存字节，本机字节序（`MemoryHybridSearch.swift:391-393`）。
- 检索：全表读出后用 `vDSP_dotpr` 暴力算点积（`:263-277`），无向量索引。

**何时计算**：不是入库时。**惰性、后台、由助手面板触发**——`prepareSession`（面板唤出、换窗口、上一轮结束）时启动一个 `.utility` 优先级的 Task 补算，同一时间只跑一个（`AssistantController.swift:196-217`）。索引本身由 `DatabaseMemorySource.sync` 从主数据库同步，最短间隔 20 秒（`DatabaseMemorySource.swift:52, 77-78`）。

**可重建**：是。`embedPending` 开头就删掉「模型不是当前模型」或「哈希不再对应任何块」的向量（`MemoryHybridSearch.swift:138-140`），缺的重算。符合 AGENTS.md「向量等可重建数据不得成为任何信息的唯一来源」。没有嵌入模型时 `isAvailable == false`，检索只用关键词（`TextEmbedding.swift:8-9`）。

---

### D.8 与 MLX / Apple Silicon / Metal 的绑定程度

**A. 模型运行时的内部细节——Go Host 不必感知，可整体留在 Swift 侧或整体替换**

| 内容 | 位置 |
|---|---|
| 权重加载、`VLMModelFactory` / `VLMRegistry`、Hub 缓存目录布局 | `LocalModelRuntime.swift:64-69, 763-796`；`LocalInferenceBackend.swift` |
| KV cache 三副本、token 账本、`trimPromptCache`、`TokenIterator`、滑动窗口不可回退的处理 | `LocalModelRuntime.swift:107-137, 279-518` |
| `HeldSession`、消息指纹、图片 dHash 去重 | `:91-103, 671-733, 826-837` |
| Gemma 工具调用修复、严格校验 + 重读、ThinkingFilter | D.4 |
| 对话模板渲染（Jinja）、stop token 集合 | `:521-528, 554-562` |
| 空闲卸载、内存压力、`MLX.Memory.cacheLimit / clearCache`、`makeRoom` | `:28-37, 72, 741-809` |
| `mlx.metallib` 的编译与打包 | `scripts/build-mlx-metallib.sh`；`scripts/bundle.sh:108` |
| 嵌入的分词、padding、pooling | `MLXTextEmbedder.swift:98-127` |

换成 llama.cpp / Ollama / 远端服务时，这一整块由对方的等价机制取代（它们各自有 prompt cache、工具调用解析、模型管理）。**但 D.4 的 Gemma 修复在换后端后需要重新验证**：这些补丁针对的是 mlx-swift-lm 3.32.3 的解析器，其他后端对同一模型的工具调用解析是否有同类问题未知。

**B. 上层必须感知的契约——拆分后必须在 Host 与推理服务之间保留**

1. **`ChatModel` 接口本身**（`ChatModel.swift:142-161`）：无状态请求、流式事件、`identifier`、`sendsDataOffDevice`、`supportsImages`、`supportsTools`。`sendsDataOffDevice` 决定访问主体与外发闸门的行为（`MemoryGenerationEngine.swift:14-16`；`EgressGate.swift:129-131`），是隐私边界的一部分。
2. **工具调用格式**：`ChatToolSpec.parametersJSON`（JSON Schema 字符串）、`ChatToolCall{id, name, argumentsJSON}`。运行时保证每个调用有 id（缺失时补 `call_xxxxxxxx`，`LocalModelRuntime.swift:866, 880`）；上层再去重（`NativeLoopExecutor.uniquelyIdentified`，`:240-252`）。
3. **「试过调用但读不出来」的表示**：`unreadable_tool_call` + 空参数（D.4）。
4. **消息稳定性**：system 字节一致、消息只追加、`prepare` 的前缀约定、`ephemeral`（D.3.5）。这对任何带前缀缓存的后端都成立，包括云端。
5. **优先级语义**：交互式先于后台；后台在「最近 30 秒有交互」时整批不开始（D.2）。目前不在 `ChatModel` 接口里——优先级是 `MLXChatModel.init` 的参数，「最近有交互」是直接读 `InferenceGate.shared`。**拆分后这两项都需要变成显式的协议字段或服务端状态**。
6. **会话归属**：`resetConversation()` 没有会话标识参数，隐含「一个 `ChatModel` 实例 = 一个会话」，而本地实现里实际是「一个标签 = 一组缓存」。多 Client 时需要显式的会话 id。
7. **图片**：`ChatImage{jpeg, perceptualHash}`；`perceptualHash` 只为本地去重服务（`ChatModel.swift:40`）。
8. **`TextEmbedder` 契约**：`identifier`（向量的命名空间）、`isAvailable`、`similarityRange`、query / passage 区分、返回单位向量（`TextEmbedding.swift:5-17`）。
9. **模型管理面**：已安装检查、目录、下载进度流、内存估算（设置界面用，`LocalModelSettingsView.swift:15-100`；`AssistantSettingsView.swift:57, 356-389`）。目前是 UI 直接调静态函数读本机文件系统。

**绑定强度结论**：`AmaiInference` 以外的代码对 MLX **零直接依赖**（`import MLX*` 只出现在 `Sources/AmaiInference`）。但 App 层有 9 个文件 `import AmaiInference` 并直接使用具体类型（`MLXChatModel`、`MLXTextEmbedder`、`LocalModelRuntime.host(for:)`、`InferenceGate.shared`、`LocalInferenceBackend.isInstalled`、`LocalModelCatalog`、`LocalModelDownloader`），不是只面向 `ChatModel`。`AssistantController.Environment.embedder` 的类型是具体的 `MLXTextEmbedder?` 而不是 `any TextEmbedder`（`AssistantController.swift:35`），因为要调 `setResident` / `warmUp`。

---

### D.9 并发模型与进程内共享状态；拆分的影响

**并发构件**（已验证）

| 构件 | 类型 | 隔离方式 |
|---|---|---|
| `LocalModelRuntime.hosts` | 静态字典 | `OSAllocatedUnfairLock` |
| `LocalModelHost` | actor | actor 隔离；`chat` 是 `nonisolated`，内部起非结构化 `Task` |
| `InferenceGate` | final class | `OSAllocatedUnfairLock` + `CheckedContinuation` 队列 |
| `MLXTextEmbedder.Host` | actor | actor 隔离 |
| `EmbedderHosts` | final class | `NSLock` |
| `PrefixCache` / `TokenRecorder` | `@unchecked Sendable` class | 约定「只在持有闸门时读写」（`LocalModelRuntime.swift:107, 530`），编译器不检查 |
| `ModelContainer.perform` | 上游 actor | 生成在其中进行 |

- **取消**：全链路靠 Swift 结构化取消 + `AsyncThrowingStream.onTermination`。
- **超时**：运行时内部**没有任何超时**。超时全在上层：Agent 的 `modelCallTimeout` 120 秒（`BoundedCall`，不等被包住的调用配合，超时后那次生成可能继续在后台跑完并占着闸门，`Sources/AmaiAgent/BoundedCall.swift:11-15`）；问题向量 2 秒。
- **actor 重入**：`LocalModelHost` 的方法在 `await container.perform` / `await loadContainer` 处挂起，期间同一 actor 上的 `unload`、`resetChat`、`setIdleUnload` 可以插入执行。

**进程内隐式协调清单**（拆分时每一项都要有去处）

| # | 隐式协调 | 依赖的进程内事实 | 拆分后 |
|---|---|---|---|
| 1 | 同标签共享一份权重 | 静态表 `LocalModelRuntime.hosts` | 推理集中在一个进程时自然保留；若 Host 与某个 Client 各自加载，同一台机器上会有两份权重 |
| 2 | 全局 GPU 互斥 | `InferenceGate.shared` 单例 | 只在单进程内有效。两个进程各跑 MLX 时没有互斥，会同时占用 GPU 与统一内存 |
| 3 | 交互式优先 | 调用方构造 `MLXChatModel` 时传 `priority` | 需要成为请求字段，由推理服务排队 |
| 4 | 后台整批推迟 | `AppModel` 直接读 `InferenceGate.shared.interactiveRecentlyActive()` | 调度器在 Go Host、闸门在推理进程时，需要一个查询接口或由推理服务推送状态；或把推迟逻辑移进推理服务 |
| 5 | 助手模型常驻 + 预热 | `AssistantController` 直接调 `LocalModelRuntime.host(for:).setIdleUnload(after: nil)` / `warmUp()` | 需要模型生命周期的控制接口 |
| 6 | KV cache 跨轮复用 | 缓存在 actor 的内存里，按标签一组 | 推理服务有状态；多 Client 共用一个标签时互相顶缓存（见 D.3.1）；需要按会话分缓存或接受重算 |
| 7 | `prepare` / `prefill` | 与后续 `stream` 落在同一个 host 上 | 需要会话粘性 |
| 8 | 取消 | Swift Task 取消沿调用链传播 | 需要跨进程的取消信号（断流或显式 cancel） |
| 9 | 内存准入 `makeRoom` | 同一进程里能枚举全部已加载模型 | 只在推理进程内有效 |
| 10 | 安装状态 / 下载 | UI 直接读 `~/.cache/huggingface/hub` | Client 与推理不在同一台机器时读到的是 Client 本机的状态 |
| 11 | 隐私图像过滤 | `GatedChatModel` 在调用方进程里包住 `ChatModel`，L4 内容在进入模型前遮挡（`EgressGate.swift:92-95`；`AssistantController.swift:160-165`） | 过滤必须发生在数据离开「可信的一侧」之前；若推理在另一台机器，`sendsDataOffDevice` 的含义需要重新定义 |

**对 Host–Client 拆分的核心约束**
- Go 不能调 MLX Swift，所以 D.8-A 整块必须留在某个 Swift 进程里，或换后端。无论哪种，**Go Host 与推理之间会出现一个进程边界**，上表 1–11 都要跨它。
- `ChatModel` 契约本身（无状态请求 + 流式事件）很适合直接映射成流式 RPC（SSE / gRPC stream）；云端实现已经是这个形态。真正没有被契约覆盖的是**优先级、会话标识、模型生命周期、最近交互状态**四项。
- 如果换成 Ollama / llama.cpp server：失去 `prefill`（两者都没有「只预填不生成」的公开入口）**[推测]**、失去对 KV cache 副本的控制（`anchor` 机制）、Gemma 工具调用的可靠性要重测。ADR-0002 当初拒绝 Ollama 的理由正是「KV cache 不可控；thinking 类模型会破坏前缀缓存」（`docs/decisions/0002-tech-stack.md:58`）。

---

### D.10 平台依赖清单（逐文件）

依赖版本（`Package.swift` + `Package.resolved`，已验证）：
- `mlx-swift-lm` **exact 3.32.3**，上游 `ml-explore/mlx-swift-lm`（revision `3b339ad6`）。**当前不是 fork**——2026-11-11 前用过用户 fork，已切回上游（`Package.swift:28-33`；`docs/decisions/0002-tech-stack.md:27, 80, 95`）。任务书与记忆里「mlx-swift-lm fork」的说法已过时。
- `mlx-swift` from 0.32.3，解析到 0.32.3。
- `swift-huggingface` from 0.9.0，解析到 0.13.0；`swift-transformers` from 1.3.0，解析到 1.3.5。
- `AmaiInference` target 链接 `MLX, MLXLLM, MLXVLM, MLXLMCommon, MLXEmbedders, MLXHuggingFace, HuggingFace, Tokenizers`（`Package.swift:57-70`）。平台 `.macOS(.v15)`。

| 文件 | import | 平台绑定点 |
|---|---|---|
| `LocalModelRuntime.swift` | AmaiCore, **CoreImage**, Foundation, HuggingFace, **MLX**, MLXHuggingFace, MLXLMCommon, **MLXVLM**, **os**, Tokenizers | `OSAllocatedUnfairLock`；`DispatchSource.makeMemoryPressureSource`（Darwin）；`CIImage(data:)` 解 JPEG；`MLX.Memory`；`MLXArray`、`KVCache`、`TokenIterator`、`generateTask`、`ChatSession`、`VLMModelFactory`；`#hubDownloader()` / `#huggingFaceTokenizerLoader()` 宏；`CFGetTypeID` / `CFNumberIsFloatType`（CoreFoundation） |
| `MLXTextEmbedder.swift` | AmaiCore, Foundation, HuggingFace, **MLX**, **MLXEmbedders**, MLXHuggingFace, MLXLMCommon, Tokenizers | `EmbedderModelFactory`、`MLXArray`、`stacked`、`MLX.Memory.clearCache`；`AmaiLog`（os.Logger） |
| `MLXTextChatModel.swift` | AmaiCore, Foundation, HuggingFace, **MLX**, MLXHuggingFace, **MLXLLM**, MLXLMCommon, Tokenizers | `LLMModelFactory`、`ChatSession` |
| `LocalModelDownloader.swift` | AmaiCore, Foundation, HuggingFace, MLXHuggingFace, MLXLMCommon | `#hubDownloader()`；`CFNetworkDownload_*.tmp` 的命名（URLSession 实现细节）；`URLResourceKey` |
| `InferenceGate.swift` | Foundation, **os** | `OSAllocatedUnfairLock`。逻辑本身与平台无关 |
| `MLXModelProvider.swift` | AmaiCore, Foundation | 无直接平台依赖（经 `LocalModelHost`） |
| `LocalInferenceBackend.swift` | Foundation | `FileManager.homeDirectoryForCurrentUser`（macOS）；HF 缓存目录布局 |
| `LocalModelCatalog.swift` | Foundation | `ProcessInfo.physicalMemory` |
| `ModelProvider.swift` | Foundation | 无 |
| `GemmaToolArguments.swift` | Foundation | `NSRegularExpression`、`JSONSerialization`。可直接移植 |
| `GemmaToolCallText.swift` | Foundation | `JSONSerialization`。可直接移植 |
| `ThinkingFilter.swift` | Foundation | 无。可直接移植 |
| `AmaiCore/ChatModel.swift` | Foundation | 无。纯数据契约 |
| `AmaiCore/TextEmbedding.swift` | Foundation | 无 |

未出现：**Metal**（不直接 import，经 MLX 间接使用）、**IOKit**（本模块没有）。
模块外的相关平台依赖：`AmaiMemory/MemoryHybridSearch.swift:1` 的 **Accelerate**（`vDSP_dotpr`）；向量 BLOB 是本机字节序的 `Float32`（跨语言读取时需要约定为小端）。

**Metal 构建**（`scripts/build-mlx-metallib.sh`，已验证）：SwiftPM 不编译 `.metal`，脚本从 `.build/checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal` 用 `xcrun metal` / `metallib` 编出 `mlx.metallib`；kernel 列表从上游的 `tools/fix-metal-includes.sh` 读；需要完整 Xcode 与单独下载的 Metal 工具链组件；产物必须放在可执行文件旁（`Contents/MacOS/mlx.metallib`，`scripts/bundle.sh:107-108`；`scripts/verify-bundle.sh:42-46`）。**任何链接 MLX 的可执行文件都需要它在旁边**——包括拆分后的推理进程。

---

### D.11 测试覆盖（Tests/AmaiInferenceTests，共 842 行）

**不需要权重、可直接作为行为规格的**（`InferenceTests.swift` 311 行、`GemmaUpstreamTests.swift` 77 行）

| Suite | 用例 | 可作为规格的内容 |
|---|---|---|
| Thinking filter | 跨分片的思考块被去掉；只是像标记前缀的文字保留；未闭合的思考块丢弃 | 流式过滤器的完整语义，可原样移植到任何语言 |
| Inference gate | 交互式等待者先于后台；同时只有一个持有者；被取消的等待者让位且不阻塞他人；交互活动在宽限期内被记住 | **闸门的四条语义，重写调度时的直接规格** |
| Local model sessions | 指纹忽略图片但不忽略 text / role / 工具调用；同标签共享一个 host | 会话连续性判断；共享权重的不变量 |
| Prefix cache | 公共 token 前缀决定可复用量；纯文字请求（带不带工具）走前缀缓存，本轮带图片的不走 | `usesPrefixCache` 的路由规则 |
| （嵌入） | 模型未下载时报不可用并拒绝嵌入 | `TextEmbedder.isAvailable` 的降级约定 |
| Gemma tool-call arguments | 4 个用例：定界符数组、字符串内标点、裸键对象、非此写法的值原样保留 | 参数修复的输入输出对 |
| Gemma tool-call text | 7 个用例：普通调用、包了定界符的数组、以括号开头的普通字符串、嵌套对象 / 布尔 / null、标识符原样、不完整调用被拒、FunctionGemma 的 `<escape>` | 文本解析器的完整规格 |
| Gemma tool calls through the upstream processor | 包了定界符的数组被上游退回并从原文恢复；定界符字符串数组无论走哪条路径都以数组到达；读不出来的调用仍然作为一次调用交出 | **「上游 + 修复」端到端的契约**，换后端时最需要重测的三条。是否依赖上游库的解析器但不需要权重——从 suite 无环境变量门控推断，**未打开文件逐行确认** |

**需要权重与 metallib、由 `AMAI_MLX_INTEGRATION=1` 门控的**（默认不跑）

| 文件 | 用例 | 价值 |
|---|---|---|
| `MLXIntegrationTests.swift`（210 行） | 后续轮复用 KV cache、历史分叉时重建；预填下一条消息的开头后提交从缓存开始；模型调用工具并使用结果且工具轮复用缓存；工具轮只处理新增 token 且答案与从头算一致 | **前缀缓存正确性的唯一验证**（「接着缓存算 = 从头算」）。换后端后等价的验收标准 |
| `EmbedderIntegrationTests.swift`（69 行） | 多语言检索把改写后的匹配排第一 | 嵌入模型的质量底线 |
| `RetrievalEvalTests.swift`（175 行） | 混合检索在改写与跨语言问题上胜过纯关键词 | 检索质量回归 |

**没有测试覆盖的**（已验证：测试清单中无对应用例）：`makeRoom` 的内存准入、空闲卸载 / 常驻切换、内存压力卸载与 120 秒宽限、`LocalModelDownloader`、`LocalInferenceBackend.isInstalled`、`LocalModelCatalog.recommended`、`anchor` 机制的单元级行为、同标签两个使用者交替时的缓存行为、闸门下的后台饥饿。

---

### D.12 文档与代码不一致、遗留路径、潜在问题

**文档 / 注释与代码不一致**（已验证）

1. **ADR-0011 的前缀缓存范围已过时**：`docs/decisions/0011-assistant-qa-pipeline.md:105, 109` 写「纯文字、不带工具的请求」「带图片、带工具或一次性的请求仍走 `ChatSession`」。代码自 2026-12-07 起带工具的纯文字请求也走前缀缓存（`LocalModelRuntime.swift:54-59, 265-272`）。`docs/architecture.md:160` 已更新，ADR 正文没有补更新记录（grep `2026-12-0` 在该 ADR 无结果）。
2. **ADR-0007 的模块归属过时**：`docs/decisions/0007-local-model-selection.md:53` 说 `LocalModelCatalog` / `LocalModelDownloader` / `MLXModelProvider` 在 `AmaiExtraction`；实际在 `AmaiInference`（ADR-0010 搬迁，`docs/decisions/0010-assistant-integration.md:31`）。
3. **`ModelProvider` 的文档注释失实**：`ModelProvider.swift:3` 写「所有 LLM / VLM 调用必须经过此协议」。实际 App 的全部模型调用走 `ChatModel`，`ModelProvider` 在 App 里只剩一处开发检查（见下）。
4. **`ModelRequest` 的注释失实**：`ModelProvider.swift:14-15` 说 `cacheable` / `dynamic` 分两段「以便将来复用 KV cache」。`LocalModelHost.generate` 每次新建 `ChatSession`，没有任何复用（`LocalModelRuntime.swift:212-216`）。
5. **向量维度注释过时**：`MemoryHybridSearch.swift:255-256` 写「384 维的暴力扫描」，那是早先 E5-small 的维度；现用模型按文档是 1024 维。
6. **`LocalModelOption.tag` 的注释**：`LocalModelCatalog.swift:6` 说是「配置中的 `extraction.modelTag`」。抽取层在 v0.3.0 已不被 App 链接，但这个配置键仍是记忆生成用的本地模型标签（`AppModel.swift:60, 322, 795`）——命名遗留。
7. **ADR-0002 说 9 个预置 kernel**（`:29`），脚本注释说 0.32.3 为 10 个（`build-mlx-metallib.sh:8`）。
8. **`Package.swift:53-54` 的 target 注释**说「抽取、记忆整理、Agent 都经由它使用本地模型」；App 里抽取与旧整理已不存在。
9. **用户记忆 / 任务书里的「mlx-swift-lm fork」**：当前依赖是上游 exact 3.32.3，不是 fork（D.10）。

**遗留 / 低使用路径**（已验证）

| 符号 | 状态 |
|---|---|
| `LocalInferenceBackend` | **在用**，不是遗留。`isInstalled` 是全仓库判断模型是否可用的唯一入口（App 里 10 余处）；`defaultModelTag` / `largeModelTag` / `hubCacheURL` 都有调用方。`name = "mlx-swift-lm"`（`:5`）未见引用 |
| `ModelProvider` 协议 + `MLXModelProvider` | App 里的生成调用只剩 `MemoryPreviewTour.runInferenceCheck`（开发 / 发布时的推理检查，`Sources/Amai/MemoryPreviewTour.swift:45-47`）。另外被当作**卸载句柄**使用：`MLXModelProvider(modelTag:).unload(reason:)`（`AssistantCheck.swift:211` 及多处 benchmark）。其余调用方是 `AmaiExtraction`（App 不链接）、`AmaiBenchmark/Legacy`、`AmaiMemoryCLI`、`AmaiExtractionCLI`。`docs/architecture.md:158` 的描述与此一致 |
| `LocalModelHost.generate`（单次调用） | 仅经 `MLXModelProvider` 到达，同上 |
| `MLXTextChatModel` | 仅评测（D.5.2） |
| `InferenceGate.run(_:_:)` | `InferenceGate.swift:81-87`，Sources 下未见调用方 |
| `MLXModelProvider.clean` | `:37-39`，Sources 下未见调用方（未 grep Tests） |
| `ChatViewModel.swift:5` 的 `import AmaiInference` | 该文件 grep 不到任何 AmaiInference 符号的使用，疑为多余 import |
| 本机模型的隐私分类 | `MemoryEngineClassifierFactory` 的 `.local` 分支需要 `localClassifier`，App 构造时没传（`AppModel.swift:909-911`）→ 记忆模型选本机时按需分类不可用。属于功能缺口而非死代码，与本节相关是因为它意味着**本地模型目前不承担隐私分类** |

**潜在问题**（除注明外均为推测，来自代码阅读，未复现）

1. **`warmUp` 不持闸门却会触发 `makeRoom`**：`warmUp()` 直接调 `loadContainer(priority: .interactive)`（`LocalModelRuntime.swift:187`），后者调 `makeRoom`（`:766`），其注释前提是「此时闸门在调用方手里，其他模型都没有在生成」（`:27`）。`warmUp` 路径上这个前提不成立：另一个标签正在生成时可能被 `unload`。由于 actor 重入，被卸载的 host 上正在进行的生成会继续（它手里还握着 `container` 的局部引用），结束后把新的 `committed` 写回一个 `container == nil` 的 host——内存没有按预期释放，且该缓存之后会配给重新加载的模型实例。触发条件：助手模型与记忆生成模型是不同标签、合计超过内存六成、记忆生成正在跑时切换助手模型或启动。
2. **内存压力卸载同样可能落在生成中途**：`unloadUnderPressure` 只看交互式的 `lastChatActivity`（`:755-761`），后台生成不受保护，行为同上。
3. **同标签共享一组缓存**：见 D.3.1。助手与记忆生成选同一个模型时（这正是「共享权重」的卖点场景），两者的提示词前缀不同，交替一次就各自从头重算一次。
4. **`BoundedCall` 超时不等配合**：Agent 的模型调用超时后立即返回并重试，而被放弃的那次生成若尚未响应取消，仍占着闸门；重试的请求在闸门后排队（`BoundedCall.swift:11-15`；带工具路径的取消要等到下一个流事件，`LocalModelRuntime.swift:441-442`）。
5. **后台饥饿无上限**（已验证无 aging）：见 D.2。
6. **`MLX.Memory.cacheLimit` 是全局的**，只在 `LocalModelHost` 加载时设置（`:789`）；只加载嵌入模型或 `MLXTextChatModel` 时不设置。
7. **嵌入模型不参与内存管理**：无内存压力处理、不计入 `makeRoom`（D.7）。体量小（约 330 MB 下载），影响有限。
8. **下载无完整性校验、不固定 revision**（已验证）：`revision: "main"` + 只查非空（D.6）。上游仓库更新权重后，不同时间安装的用户拿到不同的模型；评测结论（`verified: true`）绑定的是当时的权重。
9. **模型缓存在共享的 `~/.cache/huggingface/hub`**（已验证）：其他工具可以删改它；卸载 Amai 不会清理它。
10. **`supportsImages` / `supportsTools` 写死 true**（已验证，`MLXModelProvider.swift:47-48`）：用户手填目录外的标签时不反映实际能力；VLM 加载失败会在加载时报错，但工具能力没有检查。
11. **`sessionKey` / `fingerprint` 用 Swift `Hasher`**（已验证，`:813-837`）：每进程随机种子，只能进程内使用（注释已说明）。拆分后若要跨进程判断会话连续性，需要换成稳定哈希。
12. **向量 BLOB 无版本 / 维度 / 字节序标记**（已验证，`MemoryHybridSearch.swift:391-393`）：靠 `model` 列与长度检查兜底。Go 侧读取时需要显式约定。

**未能确认的事项**
- 嵌入维度 1024：仅见于文档，代码不写死，未运行验证。
- `#hubDownloader()` 是否遵循 `HF_ENDPOINT` 等环境变量（镜像）：取决于 swift-huggingface 0.13.0 的实现，未读其源码。
- `GenerateParameters()` 的其余默认值（top-p、重复惩罚等）与 `toolCallPolicy.validation = .strict` 的确切上游语义：未读 mlx-swift-lm 3.32.3 源码。
- `GemmaUpstreamTests` 是否完全不需要权重：按无环境变量门控推断，未逐行确认。
- 潜在问题 1–4 均为静态阅读得出，未复现。
- `Tests/` 下对 `InferenceGate.run`、`MLXModelProvider.clean` 的引用未检查。

---

## E. 隐私分类（AmaiPrivacy）

> 审计方式：只读。完整阅读 `Sources/AmaiPrivacy/`（5 个文件，1490 行）、`Sources/AmaiCore/PrivacyLevel.swift`、`AmaiMemoryAgent` 的 `RunReadClassifier.swift` / `RunReadLedger.swift` / `MemoryWriter+Classification.swift`、`AmaiStore` 的 `AmaiDatabase+OnDemandPrivacy.swift` / `+PrivacyClassification.swift` / `+Access.swift`（前 70 行）/ `+Lifecycle.swift`（隐私等级一段），并 grep 追踪调用点。没有运行构建、测试或模型。
> 标注：**[已验证]** = 直接读到代码；**[推测]** = 由注释、文档或局部代码推断，未追到底。
> 路径均相对 `/Users/huyang/Desktop/Coding/Amai/`。

### E.0 一页结论

- 模块本身是**纯逻辑 + 一个 actor**，没有 macOS 框架依赖；真正的平台/进程耦合在它的**依赖**上：`AmaiStore`（GRDB/SQLite，直接持有 `AmaiDatabase`）、`AmaiCloud`（`claude -p` 子进程、钥匙串、ChatGPT 轮换令牌）。
- 生产路径只有一条：`PrivacyClassificationService`（按需）。`PrivacyClassificationWorker`（后台全量 + 退避）**不在 App 里运行**，只给评测用。
- 分类用**记忆模型本身**（同一个配置 `ConsolidationModelConfiguration`），只支持云端；本机模式**没有任何自动分类**（`localClassifier` 没有调用方传入），退回到 Agent 的 `classify_content` 工具。
- 「未分类不交付」不是本模块保证的，是 Store 的 `Visibility.downstream` 用 `IS NOT NULL AND <= ?` 过滤保证的。本模块失败时什么都不做。
- 「只升不降、用户优先、L4 不动」也在 Store（`modelClassificationGuard`），不在本模块。
- 对 Host–Client 拆分的最大障碍：**今天有 3 个以上互不通信的进程/实例各自持有一份 `PrivacyClassificationService`**（App 记忆生成一份、App 助手一份、每个 `amai-mcp` 进程一份），去重表 `inFlight` 是进程内内存态，一致性完全靠 SQLite 写入的单调性兜底。迁到 Go Host 时应收敛成 Host 内唯一实例。

---

### E.1 PrivacyLevel 的精确定义

文件：`Sources/AmaiCore/PrivacyLevel.swift`（204 行）。

| 项 | 定义 | 位置 | 状态 |
|---|---|---|---|
| 类型 | `enum PrivacyLevel: Int, Codable, Sendable, Comparable, CaseIterable` | `PrivacyLevel.swift:13` | 已验证 |
| 取值 | `shareable=0`、`personal=1`、`sensitive=2`、`restricted=3`、`cloudProhibited=4` | `:14-19` | 已验证 |
| 比较 | 按 `rawValue` 的 `<` | `:21` | 已验证 |
| 未分类 | **没有枚举值**，用 `PrivacyLevel?` 的 `nil` 表示；数据库里是 `NULL` | `:11-12`、`PrivacyVerdict.level` `:150-151` | 已验证 |
| 常量 | `maxDelegated = .sensitive`（下游最高 L2）；`defaultExternalCeiling = .personal`（下游默认 L1）；`maxEngineReadable = .restricted`（引擎可读到 L3）；`semanticLevels = 0...3`（模型/用户语义分类的取值范围） | `:24-30` | 已验证 |
| 依据 | `enum PrivacyBasis { user, auto(version:), inherited, rule(String) }`，存储值 `user` / `auto:<v>` / `inherited` / `rule:<name>` | `:34-59` | 已验证 |
| 依据的派生写法 | `.cloudCheck(version:)` → `auto:l4-<v>`；`.model(id)` → `auto:llm:<id>`；`isCloudCheck` / `isModel` 按前缀判断 | `:187-204` | 已验证 |

注意：**枚举的 case 名仍是 p3 时代的名字**（shareable/personal/sensitive/restricted），与 p6 的语义（Low/Moderate/High/Very high）不一致。Go 端应只认整数 0–4，不要照搬名字。

界面名（p6，ADR-0018）：`Sources/AmaiMemoryUI/ObservationPrivacyLabels.swift:21-32` `PrivacyLabels.name(rawValue:)` → 「L0 低 / L1 中 / L2 高 / L3 极高 / L4 受保护 / 未分类」（`String(localized:)`，英文为 Low / Moderate / High / Very high / Protected，见同文件 `:7` 注释）。**[已验证中文源串；英文译文所在的字符串表未读，推测]**

继承规则（不在本模块，在 Store）：
- 派生数据（活动、记忆）等级 = max(模型写入时声明的下限 `privacy_floor`, 关键证据里**已有等级**的最高值)；未分类的证据不参与。`AmaiDatabase+DerivedPrivacy.swift` 的 `propagatePrivacy(from:in:)` `:144`、`recalculatePrivacy(of:in:)` `:233`、`applyRewritePrivacy` `:393`。**[已验证符号与位置；计算细节未逐行读，推测与 ADR-0015 第二次修订第 6 条一致]**
- 内容块/上下文字段等级变化时，**在同一个写事务里**向派生数据传播：`setBlockPrivacy` `AmaiDatabase+Lifecycle.swift:190-217`、`setContextPrivacy` `:220-240`。**[已验证]**

存储列（`Sources/AmaiStore/AmaiDatabase.swift`，迁移 `v1-observations` / `v2-derived`）**[已验证列名，行号见 grep：168-194、340-343、368-371、401-402]**：

| 表 | 列 |
|---|---|
| `block` | `privacy_level INTEGER`、`privacy_basis TEXT`、`cloud_check TEXT NOT NULL` |
| `context` | `app_level`/`app_basis`、`title_level`/`title_basis`、`cloud_check` |
| `activity`、`memory` | `privacy_level`、`privacy_basis`、`privacy_floor`、`privacy_floor_unclassified` |
| `note` | `privacy_level`、`privacy_basis` |
| `access_grant` | `principal`、`scope`、`max_level`、`sensitive_confirmed`、`allows_images` |

---

### E.2 分级标准与提示词资产（迁移时需逐字保留）

#### E.2.1 资产清单

全部是 **Swift 源码里的字符串字面量**，没有独立的资源文件，没有 bundle 资源。

| # | 资产 | 位置 | 语言 | 用途 |
|---|---|---|---|---|
| 1 | `PrivacyStandard.version = "p6"` | `Sources/AmaiPrivacy/PrivacyStandard.swift:37` | — | 版本号 |
| 2 | `PrivacyStandard.purpose`（3 行） | `:39-43` | 英文 | 标准开头 |
| 3 | `level0`…`level3`（4 行，每行一长句） | `:45-48` | 英文 | 等级定义 |
| 4 | `judging`（14 条规则） | `:50-65` | 英文 | 判断规则 |
| 5 | `examples`（1 行标题 + 6 行，运行时由 #9 拼出） | `:68-78` | 英文 | 按主题的例子 |
| 6 | `definitions` 的拼接顺序：`purpose + ["", "Levels:", l0..l3, "", "How to judge:"] + judging + [""] + examples` | `:81-83` | — | **拼接顺序本身也要保留** |
| 7 | `OrderedPrivacyPrompt.outputRules(values:)`（4 行，含 `\(lowerBound)–\(upperBound)`，是 en dash） | `:152-159` | 英文 | 生产用的输出说明 |
| 8 | `OrderedPrivacyPrompt.render` 里的用户消息模板：`Window N` / `- app:` / `[app]` / `- title:` / `[title]` / `- note: whole-screen capture; lines may come from other windows or notifications` / `N. <text>` / `- <text>` / 末尾两行 `Numbered items to rate: N. …` 与 `Answer with exactly N integers, …: {"levels":[...]}` | `:98-138` | 英文 | 生产用的用户消息 |
| 9 | `PrivacyTopicExamples.table`：6 主题 × 4 等级 × 3 语言（zh/en/ja）= 72 条 | `Sources/AmaiCore/PrivacyTopicExamples.swift`（168 行，9473 字节）；主题顺序 `topics` `:26` | 中/英/日 | 分类提示词取 `.en`；记忆生成提示词取 `.zh`；界面按语言 |
| 10 | 分层二元的三个任务说明 `sensitiveSystem` / `lowSystem` / `highSystem` + `binaryOutputRules()` | `PrivacyStandard.swift:259-283`、`:141-148` | 英文 | **仅评测**（生产是 `.direct`） |
| 11 | 编号格式的 `PrivacyClassificationPrompt.system(includeReasons:version:)`：p4+ 分支（`definitions` + 输出说明）与 **p3 全文**（保留用于复现旧评测） | `Sources/AmaiPrivacy/PrivacyClassifier.swift:183-230` | 英文 | **仅评测** |
| 12 | `PrivacyClassificationPrompt.outputSchemaJSON(includeReasons:)`（JSON Schema） | `PrivacyClassifier.swift:233-238` | — | **仅评测**（`--json-schema`） |
| 13 | `PrivacyClassificationPrompt.render` 的编号格式用户消息（`## Window w1`、`[w1.3]`、`[-]`） | `PrivacyClassifier.swift:247-287` | 英文 | **仅评测** |
| 14 | `PrivacyReason`（13 个理由代码） | `PrivacyClassifier.swift:41-55` | — | **仅评测**，不入库 |
| 15 | 派生数据分类时伪造的窗口名 `"Amai memory (notes Amai keeps about the user)"`，以及上下文串 `memory · <category> / <section>`、`activity · <day>`、`note · <scope>` | `PrivacyClassificationService.swift:180`；`AmaiDatabase+OnDemandPrivacy.swift:313,318,322` | 英文 | 生产（它们会进提示词） |
| 16 | 记忆生成系统提示里的中文版等级说明 `ToolText.levelMeaning`（一长句）与 `ToolText.levelExamples` | `Sources/AmaiMemoryAgent/GenerationTools.swift:93`、`:96-104` | 中文 | Agent 写入 `privacy_level` 与 `classify_content` 的依据 |
| 17 | 记忆生成系统提示「# 隐私等级」一节，`manualClassificationRule` / `autoClassificationRule` 两个互斥句子 | `Sources/AmaiMemoryAgent/GenerationPrompts.swift:96-102`、`:14-15`；版本 `GenerationPrompts.version = "2026-12-06.4"` `:12` | 中文 | 同上 |
| 18 | `classify_content` 的工具说明与参数 schema | `Sources/AmaiMemoryAgent/MemoryTools.swift:423-437` | 中文 | 工具定义 |
| 19 | `MemoryWriter` 写入结果里催促定级的两句话 | `Sources/AmaiMemoryAgent/MemoryWriter.swift:428`、`:440` | 中文 | 仅在没有自动分类时出现（`suggestsClassification`） |
| 20 | 界面等级说明 `PrivacyLabels.audience(rawValue:)` 等 | `Sources/AmaiMemoryUI/ObservationPrivacyLabels.swift:38 起` | 本地化 | Client 侧，不进 Host |

**#16 与 #2–#4 是同一份标准的两种语言的独立手写版本，没有机械同步**（只有 #9 的例子表是共用的）。`OrderedPrivacyClassifierTests.standardP6RatesByHarmAndCarriesTopicExamples`（`Tests/AmaiPrivacyTests/OrderedPrivacyClassifierTests.swift:57`）只校验英文版的若干关键短语。**[已验证]**

#### E.2.2 规模

- 生产用的系统提示 = `OrderedPrivacyClassifier.directSystem()`（`PrivacyStandard.swift:255-257`）= `definitions` + `outputRules(0...3)`，用 `\n` 连接。
- 静态估算（按源码字面量计，**没有运行渲染，[推测]**）：标准正文 26 行约 6,940 字符；例子 1 行标题 + 6 行，英文例子合计约 1,640 字符，加上前缀约 1,900 字符；输出说明 4 行约 480 字符。**合计约 37 行、9,300 字符左右**。
- 代码注释里写的是「约 4000 token」（`PrivacyClassificationService.swift:44`），那是 2026-11-28 的 p4.1 时写下的，p6 加长之后的实际 token 数没有在代码里更新。**[推测：p6 下明显多于 4000]**
- 单语言（英文）。理由写在 `PrivacyStandard.swift:35`：小型本地模型对英文指令更稳定；内容本身中日英混合、不翻译。
- 版本号：有，`"p6"`，进入分类器标识并写进每一条被分类数据的 `privacy_basis`（见 E.2.4）。

#### E.2.3 输出格式与解析

生产路径 = `OrderedPrivacyClassifier(mode: .direct)`（`MemoryEngineClassifier.swift:58`）。**[已验证]**

- **没有 JSON Schema 约束**。`ClaudeCodeSchemaChatModel(…, schemaJSON: nil)`，理由在 `MemoryEngineClassifier.swift:46`：约束与否差别不大。
- 期望输出：恰好一个 JSON 对象 `{"levels":[int, …]}`，数组长度 == 待评条目数，每个值是 0–3 的整数。模型**不抄写任何编号**，靠位置对应。
- 请求参数（`OrderedPrivacyClassifier.complete` `PrivacyStandard.swift:331-336`）：`temperature = 0`；`maxTokens = max(64, items*6 + 16)`；`ephemeral: true`；每块文字截到 300 字符并加 `…`、换行换成空格（`PrivacyClassificationPrompt.clean` `PrivacyClassifier.swift:289-293`）。
- 解析 `OrderedPrivacyPrompt.leadingObject` `PrivacyStandard.swift:164-193`：
  1. 去首尾空白；
  2. 以 `<think>` 开头且有 `</think>` → 丢掉这一段；
  3. 以 ```` ``` ```` 开头 → 丢掉第一行；
  4. 必须以 `{` 开头，否则 `unparseable`（**不在散文里找 JSON**）；
  5. 手写括号配对（识别字符串与转义），取第一个完整对象；其后的文字忽略。
- `OrderedPrivacyPrompt.parse` `:196-207`：`levels` 不是数组 → `unparseable`；长度不符 → `lengthMismatch`；任一值是布尔、非整数、超出范围 → `invalidValue`。**任何一种都整批拒绝，不猜哪一项错位。**
- **失败不回退到任何等级**：没有「默认 L1」「默认 L3」之类的兜底。失败 = 抛 `PrivacyClassificationError`，条目保持 `NULL`。错误种类 `kind`：`unparseable` / `length_mismatch` / `invalid_value` / `timeout` / `model_error`（`PrivacyClassifier.swift:76-98`）。
- 模型层的非分类错误只保留**错误类型名**，不含内容（`PrivacyStandard.swift:353`）。

Swift 特有、Go 端要复现的细节：数值判定用 `NSNumber` + `CFBooleanGetTypeID` 排除布尔，并用 `doubleValue == rounded()` 判整数，所以 `2.0` 被接受、`true` 被拒绝、`2.5` 被拒绝（`PrivacyStandard.swift:201-203`）。Go 的 `encoding/json` 需要显式处理这三种情况。

#### E.2.4 分类器标识（写进 `privacy_basis`）

| 分类器 | `identifier` | 位置 |
|---|---|---|
| `OrderedPrivacyClassifier` | `<model.identifier>#p6-ordered`（分层为 `#p6-hier`） | `PrivacyStandard.swift:250-252` |
| `ChatModelPrivacyClassifier`（评测） | `<model.identifier>#<promptVersion>`，`promptVersion` 默认 **`"p3"`** | `PrivacyClassifier.swift:128,141` |
| `classify_content`（Agent 工具） | `auto:llm:<run.model>`，**不带标准版本** | `MemoryWriter+Classification.swift:98` |
| 复用用户设定 | `auto:llm:reuse-user`（`Self.reuseOfUserChoice`） | `AmaiDatabase+PrivacyClassification.swift:304,322`；常量值见迁移 SQL `AmaiDatabase.swift:507` |

最终落库形如 `auto:llm:claude-code:<模型>#p6-ordered`。迁移 `v7-p6-recheck-l0` 用 `LIKE 'auto:llm:%' AND != 'auto:llm:reuse-user'` 匹配（`AmaiDatabase.swift:505-517`）——**Go 端必须保持这个字符串格式**，否则以后同类迁移认不出旧数据。

---

### E.3 Service / Worker / Factory：触发、批量、并发、去重、重试、写回、失败

#### E.3.1 三个组件的实际地位

| 组件 | 生产中运行？ | 证据 |
|---|---|---|
| `PrivacyClassificationService`（actor，`PrivacyClassificationService.swift:17`） | **是**，唯一的生产路径 | 构造点：`Sources/Amai/AppModel.swift:400`、`:896`；`Sources/AmaiMCP/AmaiMCPServer.swift:335`；另有 CLI/评测 `AmaiAgentCLI/main.swift:208`、`AmaiBenchmark/Common/NewPipeline.swift:228`、`AmaiStoreCLI/MCPCoverageEval.swift:26` |
| `PrivacyClassificationWorker`（actor，`PrivacyClassificationWorker.swift:23`） | **否**。`Sources/Amai` 里没有任何构造点；只被 `AmaiPrivacyEval/PrivacyClassifierEvaluation.swift:168` 与基准用。Service 复用它的三个静态函数 `pack` / `split` / `apply` / `withTimeout` | grep 全仓库；文件头注释 `:7-8` |
| `MemoryEngineClassifierFactory`（`MemoryEngineClassifier.swift:15`） | 是，纯构造函数，无状态 | 调用点：`AppModel.swift:911`、`AmaiMCPServer.swift:341`、`AssistantAccessCheck.swift:241` |

全部 **[已验证]**。

#### E.3.2 「读到才分类」的四个触发点

| # | 谁触发 | 入口 | trigger 串 | 同步/后台 | 位置 |
|---|---|---|---|---|---|
| A | 记忆生成 Agent：`search_observations` 列出的条目 | `RunReadClassifier.noteRead(observations:)` → `service.classify(observations:)` | `memory-agent:read` | **后台**，不阻塞工具返回 | `ObservationTools.swift:118`；装配 `AppModel.swift:419-425` |
| A | 记忆生成 Agent：`get_observation` 读的那一条 | 同上 | `memory-agent:read` | 后台 | `ObservationTools.swift:179` |
| A | 记忆生成 Agent：`get_perception_overview` 给出的摘录 | `noteRead(blocks:)` → `service.classify(blocks:)` | `memory-agent:overview` | 后台 | `OverviewTools.swift:61` |
| B | 对外 MCP：`search_observations` | 有关键词 → `pendingBlocksMatching(neighbors: 2, limit: 400)` 再 `classify(blocks:)`；无关键词 → `classify(observations:, pendingBlocksPerContext: 40)` | `downstream:<工具名>` | **同步**，先分类再按主体检索 | `AmaiMCPServer.swift:287-301` |
| B | 对外 MCP：`get_observation` | `classify(observations: [id])` | `downstream:<工具名>` | 同步 | `AmaiMCPServer.swift:311-313` |
| B | 对外 MCP：`search_memory` / `get_timeline` / `get_memory` | `classifyCandidates` → `classify(derived:)` | `downstream:<工具名>` | 同步 | `AmaiMCPServer+Database.swift:126,162-207` |
| C | 内置助手检索：记忆/活动命中但读不到 | `AssistantClassification.derived` | `assistant:recall` | 同步，`requestTimeout = 30` | `AmaiAssistant/DatabaseMemorySource.swift:189-190,248-252`；装配 `AppModel.swift:892-907` |
| C | 内置助手检索：屏幕文字 | `pendingBlocksMatching` → `AssistantClassification.blocks` | `assistant:recall` | 同步 | `DatabaseMemorySource.swift:287-294` |
| D | Agent 自己调用工具 | `classify_content` → `MemoryWriter.classify` | （不经 Service） | 同步的工具调用 | `MemoryTools.swift:423-446` |

B 与 C 的共同做法值得注意：**先以 `.owner` 身份检索出候选**（`searchObservations(candidates, as: .owner)`、`searchMemories(…, as: .owner)`），只用来决定分类什么，结果不交给下游；分类写回之后再以真实主体检索一次。客户端对该范围没有授权时跳过分类（`hasAccess`，`AmaiDatabase+OnDemandPrivacy.swift:271`）。**[已验证]**

没有任何「预先分类一段时间」的路径；从未被读到的数据永远是 `NULL`。**[已验证：`MemoryGenerationScheduler.classifyInput` 已删除，仓库里 grep 不到]**

#### E.3.3 一次请求的流程（`PrivacyClassificationService.run`，`:214-306`）

1. `pending(store)` 取出还有未分类内容的上下文 id，`prefix(maxContexts = 64)`。
2. `resolve()` 取当前分类器（每次请求重新取，用户可能换了模型）；`.unavailable` → 记事件、返回。
3. 云端分类器（`principalName != nil`）→ `store.isCloudEngineAuthorized(name)`；查不到或抛错按**未授权**处理 → 记 `unauthorized`、返回，**不调用模型**。
4. 去重：`inFlight[contextId]` 有任务的归为 `joined`，其余归 `mine`。
5. `mine` 非空 → 起一个非结构化 `Task` 跑 `Self.work(...)`，登记进 `inFlight`，`bounded(requestTimeout)` 等它。
6. 逐个等 `joined` 的任务（各自再给一个 `requestTimeout`）。
7. **以数据库为准**重新查一次 `pending`，算出 `remaining`，定 `ok` / `partial` / `failed`。
8. `defer` 里 fire-and-forget 写一条 `privacy_classification_event`。

`Self.work`（`:309-367`）：对每个上下文调 `store.privacyClassificationWindow(...)` 读窗口 → `PrivacyClassificationWorker.pack` 组批 → 并发分类 → `PrivacyClassificationWorker.apply` 写回。

#### E.3.4 参数（`PrivacyClassificationService.Options`，`:34-53`）

| 参数 | 默认 | 含义 |
|---|---|---|
| `maxContexts` | 64 | 一次请求最多处理的上下文数 |
| `windowsPerBatch` | 1 | 每批窗口数 |
| `blocksPerBatch` | 40 | 每批待分类块数（超出则拆窗口） |
| `contextBlocksPerWindow` | 8 | 每个窗口附带的已分类块（只作上下文） |
| `maxPendingBlocksPerContext` | 120 | 每个上下文一次最多取的待分类块；MCP 无关键词检索时压到 40 |
| `concurrency` | 3 | 同时进行的批次 |
| `warmCacheFirst` | false；trigger 以 `memory-agent` 开头时强制 true（`:274`） | 先单独做第一批写入提示缓存，再并发其余 |
| `batchTimeout` | 60 s | 单批超时 |
| `requestTimeout` | 90 s；助手改为 30 s（`AppModel.swift:895`） | 整个请求的等待上限 |

Agent 侧另有：`RunReadClassifier.drain` 上限 `readClassificationDrain = 120` s（`MemoryGenerationTask.swift:129`）；`classify_content` 一次最多 `maxClassificationsPerCall = 50` 项（`MemoryPolicy.swift:56`）。ClaudeCode 子进程自身超时 120 s（`MemoryEngineClassifier.swift:44`），被 `batchTimeout` 60 s 先触发。**[已验证]**

组批细节（`PrivacyClassificationWorker.pack` / `split`，`:240-274`）：待分类块超过 `blocksPerBatch` 的窗口先拆段；**应用与标题只在第一段分类**；已分类的上下文块每段都带；段内按块 id 排序。

#### E.3.5 去重

- 粒度：**上下文 id**（感知数据）或 `"memory:<id>"` / `"activity:<id>"` / `"note:<id>"`（派生数据）。`inFlight: [Int64: Task]`、`derivedInFlight: [String: Task]`（`:68-69`）。
- 范围：**同一个 actor 实例内**。注释自己也承认跨进程可能重复（`:13`），靠写回单调保证结果一致。
- 数据层面的幂等：`unclassifiedContextIds` / `privacyClassificationWindow` 只取 `privacy_level IS NULL AND basis != 'user'` 的行（`blockPendingSQL`，`AmaiDatabase+PrivacyClassification.swift:144`），已分类的不会再进提示词。
- `RunReadClassifier` 自己还有一层 run 内去重：`seenObservations` / `seenBlocks`（`RunReadClassifier.swift:31-32,41-42`），并把排队期间读到的合并进下一次请求，**串行**发出。

#### E.3.6 重试 / 退避

| 路径 | 重试 | 位置 |
|---|---|---|
| 按需（生产） | **只有一种**：单窗口批次报 `length_mismatch` 或 `unparseable`、且 `(pending+1)/2 >= 4` 时，对半拆开各试一次，只一层。超时、`invalid_value`、模型错误**不重试**。没有退避，没有持久化的失败状态——下次有人再读到同一数据时自然重来 | `PrivacyClassificationService.swift:326-348` |
| Worker（仅评测） | 持久化到 `privacy_class_retry`（`context_id, attempts, retry_after, last_error, classifier, updated_at`）；第 n 次失败等 `60 * 2^(n-1)` 秒，上限 3600；满 4 次后改为每 6 小时（parked，不放弃）；漏项按 `incomplete` 同样退避；另有 `interval = 120 s`、`maxBatchesPerRun = 5`、`dutyCycle = 0.2`、`batchTimeout = 180 s` | `PrivacyClassificationWorker.swift:43-72,276-317`；表 `AmaiDatabase+PrivacyClassification.swift:104-111` |

**按需路径完全不读写 `privacy_class_retry`**（`recordPrivacyClassificationFailure` 的唯一调用方是 Worker）。该表在生产库里应当一直是空的。**[已验证调用关系；「生产库为空」是推测]**

同理，`reusePrivacyClassifications`（同上下文同文字、同应用的等级复用，不调模型）**只有 Worker 调用**（`PrivacyClassificationWorker.swift:174`），按需路径不复用。**[已验证]**

#### E.3.7 写回路径

| 目标 | Store 接口 | 表.列 | 守卫 |
|---|---|---|---|
| 内容块 | `AmaiDatabase.setBlockPrivacy(ids:level:basis:preservingUserChoice:propagating:)` `AmaiDatabase+Lifecycle.swift:190` | `block.privacy_level`、`block.privacy_basis` | `basis != 'user'` 才改；模型依据再加 `privacy_level IS NULL OR < 新值` |
| 应用字段 | `setContextPrivacy(observationId:field:.app,…)` `:220` | `context.app_level`、`context.app_basis` | 同上 |
| 标题字段 | `setContextPrivacy(…field:.title,…)` | `context.title_level`、`context.title_basis` | 同上 |
| 记忆 / 活动 | `applyDerivedClassification(_:basis:)` `AmaiDatabase+OnDemandPrivacy.swift:332` → `applyRewritePrivacy(.inherited(floor:))` | `memory` / `activity` 的 `privacy_level`、`privacy_floor` | 只处理**仍未分类且非用户设定**的行；活动改完再 `propagatePrivacy` |
| 笔记 | 同一函数里直接 `UPDATE note` | `note.privacy_level`、`note.privacy_basis` | `privacy_level IS NULL AND basis != 'user'` |
| 事件日志 | `recordPrivacyClassificationEvent` `:215` | `privacy_classification_event`（只有数量、耗时、token、结果，无内容；`cached_input_tokens` 是后加的列，`AmaiDatabase.swift:479`） | — |

调用链：`Service.work` → `PrivacyClassificationWorker.apply`（`PrivacyClassificationWorker.swift:208-238`）→ 上述接口。`apply` 先按 `batch.targets` 过滤，**批次之外的目标一律丢弃**。

「只升不降」在 `modelClassificationGuard`（`AmaiDatabase+Lifecycle.swift:242-250`）：依据是 `auto:llm:…` 时，等级必须是 0–3、不能为 nil（否则 `StoreError.invalidWrite`），并在 UPDATE 上追加 `AND (col IS NULL OR col < 新值)`。这同时挡住了对 L4 的覆盖（4 不小于任何 0–3）。**[已验证]**

一个容易漏的点：`setContextPrivacy` 用**感知数据 id** 定位上下文，所以窗口结构里带了「这个上下文最近的一条感知数据」`observationId`（`AmaiDatabase+PrivacyClassification.swift:181`）。Go 端如果直接按 `context_id` 写可以省掉这一跳。

#### E.3.8 失败时的处理

- 本模块在失败时**不做任何写入、不做任何放行**。条目保持 `NULL`。
- 「未分类不向下游开放」由 Store 强制：`Visibility.downstream(level:)` 的 SQL 条件是 `(col IS NOT NULL AND col <= ?)`，内存版 `allows(nil) == false`（`AmaiDatabase+Access.swift:21-22,31`）。
- 对 Amai 自己的引擎没有影响：`Visibility.engine` 是 `(col IS NULL OR col <= 3)`（`:19-20`）。
- `Outcome` 五种：`ok` / `partial` / `failed` / `unauthorized` / `unavailable`（`AmaiDatabase+OnDemandPrivacy.swift:40-51`）。调用方（MCP、助手、Agent）**都不看返回值**（`@discardableResult`、`_ =`），只是随后按主体再读一次。

全部 **[已验证]**。

---

### E.4 用哪个模型；本地 vs 云端；Ledger 与 ReadClassifier

#### E.4.1 模型选择（`MemoryEngineClassifierFactory.make`，`MemoryEngineClassifier.swift:30-59`）

分类器 = **记忆模型**，读同一个 `ConsolidationModelConfiguration`（`AmaiCloud`），没有独立的分类模型配置。

| `config.mode` | 分类器 | 主体名（引擎授权按它核对） | 不可用的原因串 |
|---|---|---|---|
| `.claudeCode` | `ClaudeCodeClient`（`claude -p` 子进程，工作目录 `<tmp>/amai-privacy-classifier`，超时 120）→ `ClaudeCodeSchemaChatModel(schemaJSON: nil)` | `claude-code:<模型>`（`ClaudeCodeClient.swift:262`） | `"claude not found"` |
| `.apiKey` | `config.apiKeyClient(apiKey:)`，密钥来自 `KeychainStore` | 该 `ChatModel.identifier` | `"no api key"` |
| `.chatgptPlan` | `ChatGPTPlanClient(session:…)`，**只在 App 进程里可用** | 同上 | `"chatgpt not available here"` |
| `.local` | `context.localClassifier?()` | `nil`（不需要授权） | `"no qualified local classifier"` |

云端三种都再包一层 `GatedChatModel`（`AmaiCore/EgressGate.swift:98`，system 与消息做凭据替换），然后 `OrderedPrivacyClassifier(model: gated, mode: .direct)`。

- `localClassifier` 在全仓库**没有任何调用方传入**（`AppModel.swift:911`、`AmaiMCPServer.swift:341` 都只传 `keychain` / `chatGPT`）→ 本机模式下 Service 永远 `.unavailable`。**[已验证]**
- 主体名必须与记忆生成引擎的主体名一致，授权才查得到。Claude Code 一侧两边都是 `claude-code:<模型>`（`Sources/Amai/MemoryGenerationEngine.swift:56`）**[已验证]**；API Key / ChatGPT 一侧两边是否逐字相同**没有追到底 [推测一致]**。

#### E.4.2 云端模型 vs 本地模型的两条路径

| | 云端记忆模型 | 本地记忆模型 |
|---|---|---|
| 读到的感知数据 | `RunReadClassifier` 后台自动分类（E.3.2 的 A） | **不自动分类**：`readClassification` 返回 nil（`AppModel.swift:420`） |
| 系统提示里的那一句 | `autoClassificationRule`：「由 Amai 自动定级…只在确信应当更高时才用 classify_content 调高」 | `manualClassificationRule`：「写入之后，用 classify_content 给你引用的、还没有等级的内容块定级」 |
| 写入结果里的催促 | 不出现（`suggestsClassification == false`） | 出现（`MemoryWriter.swift:428,440`） |
| `classify_content` 工具 | **仍在工具目录里**，用途变为只调高 | 在，是唯一的分类手段 |
| 下游（MCP / 助手）按需分类 | 可用 | **不可用**，未分类内容下游永远读不到，直到 Agent 或用户定级 |
| 依据串 | `auto:llm:<模型>#p6-ordered` | `auto:llm:<run.model>`（无标准版本） |
| 所依据的标准文本 | 英文 `PrivacyStandard` | 中文 `ToolText.levelMeaning` |

切换开关是一个布尔：`readClassifier != nil`（`MemoryGenerationTask.swift:170,175,186`）。**[已验证]**

`classify_content` 的校验（`MemoryWriter.classify`，`MemoryWriter+Classification.swift:17-136`）：
- `ref` 只接受 `b:<数字>` 或 `o:<标识>`，`a:` 拒绝；`level` 必须 0–3；格式错误**整次调用拒绝**。
- 只能给**这次运行的主体读得到**的内容定级：`o:` 要能以该主体 `loadObservation`；`b:` 要在 `RunEvidenceIndex` 里确认过所在的感知数据，且确实在该感知数据的 `blocks + axBlocks` 里。因为 Store 的定级接口不带主体，这一步在 Writer 里做。
- `o:` 的含义是「这条感知数据的应用与窗口标题」，两个字段设成同一个等级。
- 同一项多次出现取高；个别项失败其余照常生效并逐条说明。
- 写回走与 Service 相同的 `setBlockPrivacy` / `setContextPrivacy`，所以同样只升不降。

#### E.4.3 `RunReadClassifier`（`RunReadClassifier.swift:27-78`）

一次运行一个实例的 actor，是 Agent 工具与分类 Service 之间的**合并队列**：
- 工具返回前调 `noteRead`，立即返回，不等分类；
- 同一时间只有一个 worker `Task`；排队期间的 id 合并进下一次请求（批次更满、调用更少）；
- 运行结束 `drain(timeout: 120)`：到时不再等，进行中的请求继续、之后照常写回；
- 通过 `ReadClassification`（两个闭包）注入，`AmaiMemoryAgent` 不依赖 `AmaiPrivacy`。

#### E.4.4 `RunReadLedger`（`RunReadLedger.swift:9-20`）

20 行的 actor，只累加两样：`disclosure`（这次运行读到过的最高等级等，`Disclosure.merge`）与 `reads`（读取类工具的调用次数）。**只用于运行记录 `agent_run.read_max_level` 与事后审计，不决定任何等级**（文件头注释 `:5-8`）。**[已验证代码；`read_max_level` 的写入点未追，推测]**

注意它与 ADR-0015 早期「等级继承」一节（「一条写入的等级不低于这次运行在此之前读到过的全部内容的最高等级」）的关系：那条规则已被第二次修订取代，Ledger 是那个设计留下的、降级为审计用途的遗迹。

---

### E.5 L4（Protected）的本地检测：定位与边界

| 项 | 位置 | 状态 |
|---|---|---|
| 协议 `CloudProhibitionDetecting { version; isCloudProhibited(text:in:) }` | `Sources/AmaiCore/PrivacyLevel.swift:181-185` | 已验证 |
| 实现 `RuleCloudProhibitionDetector`，`version = "rules-2"`；两类依据：凭据字样的正则 `credentialPattern`（中/日/英）、密码管理器 bundle id 前缀 `localOnlyApps` + 用户追加的 `additionalApps` | `Sources/AmaiCore/RuleCloudProhibitionDetector.swift`（60 行）`:18-43` | 已验证 |
| 调用点：入库时同步检测，命中 → `PrivacyVerdict(level: .cloudProhibited, basis: .cloudCheck(version:))` | `Sources/AmaiBridge/ObservationBridge.swift:82-86,288-291,296-307` | 已验证 |
| 规则升级后的重新检查 | `ObservationBridge.swift:192-215`（`contextsNeedingCloudCheck` / `blocksNeedingCloudCheck` / `applyCloudCheck`） | 已验证 |
| 没有检测器时全部按 L4 保存（fail-closed）；`cloud_check = 'unchecked'` | `ObservationBridge.swift:47` 注释、`AmaiDatabase.swift:183` 注释 | 已验证注释，未读实现 |
| 外发闸门（数据段逐行 L4 检测、凭据替换） | `Sources/AmaiCore/EgressGate.swift`（178 行） | 仅定位 |

**与本模块的边界 [已验证]：**
- L4 的块**不进入分类输入**：`privacyClassificationWindow` 的待分类块只取 `privacy_level IS NULL`；上下文块只取 `BETWEEN 0 AND 3`（`AmaiDatabase+PrivacyClassification.swift:212`）；标题是 L4 时 `windowTitle` 置 nil（`:221`）。
- 分类输出**不能产生 L4**：解析只接受 0–3；Store 的 `modelClassificationGuard` 再拒绝一次。
- 分类输出**不能覆盖 L4**：UPDATE 条件 `col < 新值` 对 4 恒假。
- 有一处细微的不对称：**应用字段**是 L4 时没有像标题那样被隐藏（`appName` / `bundleId` 原样进提示词，`:219`）。按规则应用字段一般不会被本地检测标成 L4（检测只作用于标题与内容块，`ObservationBridge.swift:200`），但用户手动把应用设为 L4 时，应用名仍会随同一上下文里其他待分类块发给云端分类器。**[已验证代码行为；是否构成问题取决于产品口径，见 E.10]**

L4 检测是纯规则 + 正则，Go 重写没有平台障碍，但 `NSRegularExpression`（ICU）到 Go `regexp`（RE2）要注意：该模式使用了后行断言 `(?<![A-Za-z0-9])`（`RuleCloudProhibitionDetector.swift:38`），**RE2 不支持 lookbehind**，需要改写或换引擎。

---

### E.6 访问主体与等级的访问控制：定位

**在 Store 层执行**，本模块不做访问控制。

| 项 | 位置 |
|---|---|
| 主体 `AccessPrincipal { owner, onDevice(String), cloudEngine(String), external(String), assistant }`，授权表主键 `identifier`：`owner` / `device:<n>` / `engine:<n>` / `external:<n>` / `assistant` | `Sources/AmaiCore/PrivacyLevel.swift:68-114` |
| 范围 `AccessScope { observation, activity, memory(String), engine }`，存储值 `observation` / `activity` / `memory:<分区>` / `engine` | `PrivacyLevel.swift:117-145` |
| 核心规则 `AmaiDatabase.visibility(for:scope:in:)` → `Visibility { everything, engine, downstream(level:) }`；`condition(_ column:)` 变成 SQL，`allows(_:)` 是内存版 | `Sources/AmaiStore/AmaiDatabase+Access.swift:6-62` |
| 下游上限在**读取时再算一次**：`min(grant.max_level, sensitive_confirmed ? 2 : 1)`，授权表被改大也不会越过 | `AmaiDatabase+Access.swift:57-59` |
| 云端引擎没有授权记录 → `StoreError.accessDenied` | `:48-51` |
| 授权管理：`authorizeCloudEngine` `:85`、`revokeCloudEngine` `:92`、`setGrant` `:100`、`removeGrant` `:142`、`grants()` `:151` | 同文件 |
| 只看有无授权（不看等级）：`hasAccess(_:scope:)` | `AmaiDatabase+OnDemandPrivacy.swift:271` |
| 本模块用到的授权检查：`isCloudEngineAuthorized(_:)` | `AmaiDatabase+OnDemandPrivacy.swift:135` |

全部 **[已验证]**。

**绕过主体的内部接口**（`package` 可见性，Swift 包内可调用）：`unclassifiedContextIds(observations:)` / `(blocks:)`、`privacyClassificationWindow`、`unclassifiedDerived`、`applyDerivedClassification`、`pendingPrivacyContexts`，以及 `public` 的 `pendingBlocksMatching`（`AmaiDatabase+OnDemandPrivacy.swift:160`）。它们不带主体，靠「只在分类流程里用、结果不交给外部主体」的约定。`setBlockPrivacy` / `setContextPrivacy` 也不带主体，由调用方（`MemoryWriter.classify`）自己核对。**拆成 Host–Client 后，这些必须是 Host 内部函数，不能出现在任何对 Client 的 RPC 面上。**

---

### E.7 并发模型与进程内共享状态

| 对象 | 类型 | 可变状态 | 备注 |
|---|---|---|---|
| `PrivacyClassificationService` | `actor` | `inFlight`、`derivedInFlight` | 实际工作在**非结构化 `Task`** 里跑静态函数 `work` / `workDerived`，不占 actor |
| `PrivacyClassificationService.Counter` | 嵌套 `actor` | 计数、token、`firstError` | 每次请求一个 |
| `PrivacyClassificationWorker` | `actor` | `loop`、`running`、`options`、`lastReport`、`totals` | 生产中不存在实例 |
| `RunReadClassifier` | `actor` | 两个队列、两个 seen 集合、`worker`、`requests` | 每次运行一个 |
| `RunReadLedger` | `actor` | `disclosure`、`reads` | 每次运行一个 |
| 分类器、Factory、提示词 | `struct` / `enum`，`Sendable` | 无 | 纯函数 |

**取消：**
- `Service.cancelAll()`（`:205-210`）取消全部在飞任务并清空两张表；`work` 在每个上下文前查 `Task.isCancelled`，写回前 `Task.checkCancellation()`（`:331`），所以被取消的批次不写入。
- 调用点只有两处：退出/重启/升级前的 `stopServices`（`AppModel.swift:578`）与**删除时间段之前**（`AppModel.swift:1192`）。
- 分类器内部把 `CancellationError` 原样抛出，其余错误在 `Task.isCancelled` 时也转成取消（`PrivacyStandard.swift:347-354`）。

**超时（两层，语义不同）：**
- `withTimeout(batchTimeout)`（`PrivacyClassificationWorker.swift:332-344`）：`ThrowingTaskGroup` 里模型调用与 sleep 赛跑，超时则 `cancelAll` → **取消模型调用**（注释称 `ChatModel` 实现会终止生成或子进程，**[推测，未读 `ClaudeCodeClient` 的取消实现]**），抛 `timedOut`。
- `bounded(requestTimeout)`（`PrivacyClassificationService.swift:370-377`）：到时**只是不再等**，被等的非结构化任务继续跑、之后照常写回，这次请求不交付。

**进程内共享状态与今天的实例拓扑 [已验证]：**

```
App 进程
 ├─ Service #1  AppModel.privacyClassification      ← 记忆生成用（AppModel.swift:400）
 └─ Service #2  助手的 AssistantClassification 闭包捕获 ← 每次 assistantClassification() 新建（AppModel.swift:896）
amai-mcp 进程（每个外部客户端一个，短命）
 └─ Service #3  AmaiMCPServer.classification          ← 惰性创建，openExistingForWriting（AmaiMCPServer.swift:328-345）
amai-agent / amai-bench / amai-store CLI
 └─ 各自一份
```

- 三份 Service 的 `inFlight` 互不可见；#1 与 #2 **在同一个进程里也不去重**。
- `cancelAll` 只作用于 #1。#2 没有任何句柄可以取消；#3 在另一个进程里，App 根本够不着。
- MCP 进程用 `DatabasePool` + `busyMode = .timeout(5)` 与 App 并发写同一个 SQLite 文件，并要求迁移列表**逐项相同**（`AmaiDatabase+OnDemandPrivacy.swift:116-132`），不替 App 升级。
- MCP 进程自己读 `config.json` 取模型配置、自己读钥匙串取 API Key（`AmaiMCPServer.swift:337-341`）。

---

### E.8 平台依赖：能否直接用 Go 重写

`AmaiPrivacy` 五个文件只 `import AmaiCore / AmaiStore / AmaiCloud / Foundation`（另 `PrivacyClassificationService` 用到 `DispatchTime`、`AmaiLog`）。**没有 AppKit、Vision、ScreenCaptureKit、MLX 等框架依赖。** **[已验证 import 行]**

| 部分 | 性质 | Go 重写难度 |
|---|---|---|
| 标准、提示词渲染、解析 | 纯字符串逻辑 | 低。逐字拷贝字面量；注意 en dash、`…`、`·`、`：` 等非 ASCII 字符，以及 E.2.3 的数值判定 |
| 组批 `pack` / `split`、写回过滤 `apply` | 纯逻辑 | 低 |
| Service 的编排（去重、并发 3、两层超时、warm-cache-first、拆半重试） | actor + TaskGroup | 低到中。Go 里 = 一把 mutex + `singleflight` 风格的 map + `errgroup` + `context.WithTimeout`。注意 `bounded` 的「不等但不取消」语义要用独立的 context |
| Store 查询与写回 | GRDB + 原生 SQL | 中。SQL 可以原样搬（都是标准 SQLite，含 FTS5 `block_fts MATCH`、行值 `IN`、部分索引）。`modelClassificationGuard`、传播逻辑属于 Store 一节 |
| 模型调用 | **平台/环境耦合所在** | 见下 |

模型调用的耦合点：
1. **Claude 订阅**：通过 `claude -p` 子进程（`ClaudeCodeLocator.locate`、`ClaudeCodeClient`）。Go Host 若跑在用户的 Mac 上可以照样起子进程；若 Host 是远端服务，这条路径要重新设计（用户的 Claude Code 登录态在 Client 机器上）。
2. **API Key**：密钥在 macOS 钥匙串（`KeychainStore`）。Host 需要自己的密钥存放方式。
3. **ChatGPT 订阅**：轮换刷新令牌，只能有一个进程刷新（`MemoryEngineClassifier.swift:11` 的注释）。收敛到单一 Host 反而解决了这个限制。
4. **前缀缓存**：`warmCacheFirst` 与 `ephemeral: true` 依赖具体 Provider 的缓存行为，`cachedInputTokens` 的统计也是。Go 端的 Provider 客户端要保留这两个语义才能维持现在的 token 成本。
5. `GatedChatModel` 的凭据替换（`EgressGate`，`AmaiCore`）要一并移植，否则云端分类比现在多发内容。

结论：**分类逻辑本身可以直接 Go 重写，没有需要留在 Client 的部分**；需要决策的是「Host 用什么身份调用云端模型」。

---

### E.9 测试覆盖与可作为 Go 端行为规格的部分

`Tests/AmaiPrivacyTests/`：4 个文件，41 个 `@Test`（`grep -c "@Test"`）。**未运行，只读了清单与辅助代码的签名。**

#### E.9.1 `OrderedPrivacyClassifierTests.swift`（9 个）— **可直接移植为 Go 表驱动测试**

| 测试 | 规格 |
|---|---|
| `itemsAreNumberedInOrderAndContextIsNot` :25 | 用户消息的编号规则：只有待评条目编号，上下文行以 `-` 开头 |
| `parsingRejectsAnyLengthMismatchOrBadValueInsteadOfGuessing` :37 | 解析的全部拒绝情形 |
| `standardP6RatesByHarmAndCarriesTopicExamples` :57 | 标准文本含关键短语与六个主题的例子（防提示词被无意改动） |
| `directOrderedClassificationMapsValuesToTargets` :77 | 位置 → 目标的映射 |
| `hierarchicalAsksSensitivityFirstThenSplitsEachGroup` :86 | 分层二元（仅评测路径） |
| `aFormatErrorInAnyStepFailsTheWholeBatch` :109 | 任一步格式错 → 整批失败 |
| `theP4StandardHasNoCategoryRulesAndLetsAmaiReadL3` :118 | 标准文本的否定断言（名字是 p4，实际测当前标准） |
| `testGoldIsReadFromCSVAndTheSplitIsByWindow` :127、`theLabelingTemplateCoversExactlyTheTestItems` :147 | 评测数据集，不属于 Host 规格 |

#### E.9.2 `OnDemandClassificationTests.swift`（13 个）— **生产路径的行为规格，最有价值**

| 测试 | 规格 |
|---|---|
| `aCloudClassifierIsNotCalledWithoutTheUsersAuthorization` :128 | 无引擎授权 → 不调用、记 `unauthorized` |
| `authorizedClassificationWritesBackAndIsRecorded` :139 | 写回 + 事件记录 |
| `concurrentRequestsForTheSameDataShareOneClassification` :157 | 同实例内去重，`joined` 计数 |
| `failuresTimeoutsAndMissingItemsLeaveTheDataUnclassified` :171 | 失败 / 超时 / 漏项 → 保持未分类 |
| `blocksClassifiesOnlyTheGivenBlocks` :197 | `.blocks` 限定范围 |
| `aMiscountedBatchIsSplitAndRetriedOnce` :216 | 拆半重试一层 |
| `aLocalClassifierNeedsNoAuthorization` :228 | `principalName == nil` 跳过授权 |
| `withoutAClassifierNothingIsCalledAndTheReasonIsRecorded` :236 | `unavailable` + 原因 |
| `backgroundRequestsWarmTheCacheWithTheFirstBatch` :99 | `memory-agent*` 触发先做第一批 |
| `pendingBlocksMatchingFindsTheHitAndItsNeighbours` :112 | Store 的命中 + 邻居查询 |
| `legacyMemoriesAreClassifiedOnDemandThenDeliveredWithinTheGrant` :261 | 派生数据分类后按授权交付 |
| `aFailedOrUnauthorizedClassificationKeepsLegacyMemoriesHidden` :284 | 派生数据失败不交付 |
| `aUserSetLevelIsNeverTouched` :303 | 用户设定不动 |

#### E.9.3 `PrivacyClassificationTests.swift`（19 个）— 混合

- **与 Worker 无关、可作规格**：`l4AndUserSetContentNeverEnterTheClassifierInput` :112；`modelLevelsOnlyFillOrRaiseAndTheMemoryAgentCanStillRaise` :143；`idsOutsideTheBatchAreDiscarded` :163；`strictParsingRejectsProse` :225；`classificationFailureDoesNotAffectIngestOrEngineReads` :315；`reuseNeverCrossesContexts` :365；`userErasureRemovesQueueStateWithTheContext` :417；`batchesRespectWindowAndBlockLimits` :433；`oversizedWindowsAreSplitAcrossBatches` :445。
- **只描述 Worker（生产不运行）**：`retriesOfOtherClassifiersAreClearedOnChange` :97、`parseFailureLeavesContentUnclassifiedAndRetriesWithBackoff` :238、`retriesAreBoundedAndThenParkedNotDropped` :275、`missingItemsCountAsAnIncompleteWindow` :288、`aClassifierThatHangsTimesOut` :301、`sameTextInTheSameContextAndTheSameAppAreReusedWithoutTheModel` :334、`overlappingRunsDoNotDoubleClassifyAndStopCancelsWithoutWriting` :379、`shouldRunFalseDefersTheWholeRun` :406。Go 端是否移植取决于是否保留 Worker。
- **只描述评测用的编号格式**：`theChatModelClassifierMapsLocalRefsAndDropsEverythingElse` :189、`theRuleBaselineEvaluationRunsEndToEnd` :459。

#### E.9.4 模块外的相关测试

- `Tests/AmaiMCPTests/MCPOnDemandClassificationTests.swift`（4 个，90 行）：下游「先分类再交付 / 失败不交付 / 未授权不发送 / 超过上限仍隐藏」的端到端规格。**Host 的对外 API 应直接继承这四条。**
- `Tests/AmaiMemoryAgentTests/AccessAndPrivacyTests.swift`（15 处提及）、`ObservationToolsTests.swift`、`MemoryGenerationTaskTests.swift`：`classify_content` 与 `RunReadClassifier` 的行为。**[只看了 grep 计数，未读内容]**

#### E.9.5 没有测试覆盖的行为（从清单看 **[推测]**）

- 跨进程并发写回（App 与 `amai-mcp` 同时分类同一上下文）。
- `bounded` 超时后任务继续、随后写回的时序。
- `maxContexts = 64` 被截断时的返回值。
- 同一上下文、不同块范围的两个并发请求（见 E.10 第 3 条）。
- `GatedChatModel` 对分类提示词的改写不影响条目计数。

---

### E.10 文档与代码不一致、遗留路径、潜在问题

#### E.10.1 文档 / 注释过期（不影响行为，迁移时别被误导）

| # | 现象 | 位置 |
|---|---|---|
| 1 | ADR-0015 写「标准的原文在 `AmaiBridge.PrivacyStandard`」，实际在 `AmaiPrivacy` | `docs/decisions/0015-privacy-levels-and-egress.md` 「分类标准 p4」一节 |
| 2 | Factory 的表格注释写 Claude 订阅「按顺序输出（p4.1）」，实际是 p6 | `MemoryEngineClassifier.swift:9` |
| 3 | Store 文件头仍写「分类器是 Bridge 的独立后台任务」 | `AmaiDatabase+PrivacyClassification.swift:7-8` |
| 4 | 事件表注释 `trigger: memory-generation \| downstream:<工具>`；实际值是 `memory-agent:read`、`memory-agent:overview`、`assistant:recall`、`eval:coverage`、`downstream:<工具>` | `AmaiDatabase+PrivacyClassification.swift:113` |
| 5 | Worker 的日志分类名仍是 `bridge.privacy-class` | `PrivacyClassificationWorker.swift:114` |
| 6 | `PrivacyLevel` 的 case 名是 p3 的 shareable/personal/sensitive/restricted | `PrivacyLevel.swift:14-17` |
| 7 | `PrivacyLevel` 的文档注释仍说 L0–L3「由负责理解数据的模型在生成活动记录与长期记忆时给出」，没提按需分类 | `PrivacyLevel.swift:8-9` |
| 8 | `ChatModelPrivacyClassifier.Options.promptVersion` 与 `system(version:)` 的默认值仍是 `"p3"` | `PrivacyClassifier.swift:128,183` |
| 9 | 测试名 `theP4StandardHasNoCategoryRulesAndLetsAmaiReadL3` | `OrderedPrivacyClassifierTests.swift:118` |
| 10 | 「系统提示约 4000 token」是 p4.1 时的数字 | `PrivacyClassificationService.swift:44`；`docs/refactor-plan.md:1733` |
| 11 | ADR-0015 正文前半（「分类策略」规则式分类、「等级继承」按运行读到的最高等级、「默认授权」L3 只有用户可读）已被后面的修订逐条取代，但原文未标删除线，只有 L0–L3 名称表加了注 | `docs/decisions/0015-…md` :85-97、:44-50 |
| 12 | `docs/memory.md:234` 与 `docs/architecture.md:230` 对「读到才分类 / 本地模型用 `classify_content`」的描述**与代码一致** | — |

#### E.10.2 遗留路径

- `PrivacyClassificationWorker` 的循环、`privacy_class_retry` 表及其 5 个 Store 接口、`reusePrivacyClassifications`、`pendingPrivacyContexts`、`privacyClassificationStatus`：生产不用，只有评测用。Go Host 可以不实现；但 **`auto:llm:reuse-user` 这个依据串可能存在于历史数据里**，读取与迁移要认得。
- 编号格式分类器 `ChatModelPrivacyClassifier` + p3 全文 + `PrivacyReason` + JSON Schema：只为复现旧评测。
- 分层二元模式 `.hierarchical`：只有评测用。
- `RunReadLedger`：早期「按读到的最高等级继承」设计的遗迹，现在只做审计。

#### E.10.3 潜在问题（均为读代码得出，**未运行验证**）

1. **`bounded` 超时后去重失效。** `run` 在 `bounded` 返回后无条件把 `mine` 从 `inFlight` 里清掉（`:281`），即使任务还在跑。此后对同一上下文的新请求会再起一轮分类，重复调用模型。结果因写回单调而一致，代价是 token。助手 30 s 的上限下更容易触发。**[已验证代码路径]**
2. **超过 64 个上下文时可能报 `ok` 却没分完。** `contexts = prefix(64)`，`remaining` 只与这 64 个求交（`:230,296`）。第 65 个之后的上下文既不分类也不计入结果。调用方不看返回值，所以后果只是那部分数据这次不交付。**[已验证]**
3. **去重粒度是上下文，范围却是块。** 请求 A 在分类上下文 c 里的块集合 X；请求 B 要 c 里的块集合 Y，会被归为 `joined`、等 A 结束，但 A 不会分 Y，B 自己也不再分。B 这次得到 `partial`，Y 保持未分类直到下一次读取。同一 actor 内才会发生；记忆生成因 `RunReadClassifier` 串行而不触发，MCP 进程内两个并发工具调用可以触发。**[已验证逻辑，未见测试覆盖]**
4. **App 内两份 Service 互不去重、只有一份可取消**（E.7）。删除时间段时，助手那份在飞的分类不会被取消；写回的 UPDATE 对已删除的行是空操作，但若删除与写回之间行还在，会写下即将被删的数据的等级（无害），以及一条事件记录。**[已验证装配；影响为推测]**
5. **`amai-mcp` 进程的分类完全不受 App 管控**：App 删除数据、暂停、退出都够不着它；它自己读钥匙串、自己起 `claude` 子进程。这与「访问权限由后端执行」不矛盾，但与「用户能停止处理」的直觉有差距。迁到单一 Host 后自然消失。**[已验证]**
6. **按需路径没有失败退避。** 一个总是让模型数错的窗口，每次被读到都会重新调用（最多 1 + 2 次），没有熔断。**[已验证]**
7. **事件记录是 fire-and-forget。** `defer { Task { try? await store.record… } }`（`:107,225`）：进程随即退出时会丢；`try?` 吞掉写入错误。统计数字因此可能偏低。**[已验证]**
8. **`warmCacheFirst` 由 trigger 字符串前缀决定**（`trigger.hasPrefix("memory-agent")`，`:274`）。trigger 既是日志标签又是行为开关，Go 端应拆成显式参数。**[已验证]**
9. **用户设为 L4 的应用字段仍会把应用名发给分类器**（E.5 末尾）。标题有遮蔽，应用没有。**[已验证代码；是否违反 ADR-0015「L4 不进任何模型」需要产品确认]**
10. **`classify_content` 的依据串不带标准版本**（`auto:llm:<模型>`）。将来再有 `v7` 式的「按旧标准重查」迁移时，无法区分这些等级是按哪版中文说明给出的。**[已验证]**
11. **中英两份标准手工同步。** 英文 `PrivacyStandard` 与中文 `ToolText.levelMeaning` 独立维护，只共享例子表。本地模型用户的等级全部出自中文版。**[已验证]**
12. **分类对云端引擎的外发量没有独立的用户确认**：它复用记忆生成的引擎授权（`access_grant` 里 `engine:<模型>` / `engine`）。这是 ADR-0015 第三次调整的明确决定，不是缺陷；但意味着 MCP 客户端的一次检索可以触发把最多 `min(100, limit*2)` 条感知数据里的命中块（上限 400 块）发给云端模型。**[已验证上限数值：`AmaiMCPServer.swift:291,295`]**
13. **ADR-0018 记录的已知缺口**：旧标准下判为 L1、按 p6 应为 L2 的内容不会自动升级（没有「只升不降的复核」机制）。代码里确实没有这样的任务。**[已验证不存在]**

#### E.10.4 没能确认的事项

- 运行时渲染出的 p6 系统提示的**确切字符数与 token 数**（没有运行代码，E.2.2 是静态估算）。
- API Key / ChatGPT 模式下，分类器的 `principalName` 与记忆生成引擎的主体名是否逐字相同（只验证了 Claude Code）。
- `ClaudeCodeClient` 在任务取消时是否确实终止子进程（只看到 Worker 里的注释这样说）。
- `Disclosure` / `agent_run.read_max_level` 的写入点。
- `AmaiDatabase+DerivedPrivacy.swift` 的传播算法细节（只读了符号清单）。
- 界面等级名的英文、日文译文所在的字符串表。
- `Tests/AmaiMemoryAgentTests` 里与分类相关的测试的具体断言。
- 生产库里 `privacy_class_retry` 是否为空、`auto:llm:reuse-user` 是否存在（没有读任何用户数据）。

---

### E.11 对 Go Host 的迁移建议（供总审计引用）

1. **Host 内只保留一个分类服务实例**，MCP、助手、记忆生成都经它。这一步同时消除 E.10.3 的第 4、5 条与跨进程重复分类，也解决 ChatGPT 令牌只能单进程刷新的限制。
2. **不带主体的内部接口留在 Host 内部**（E.6 末尾的清单），对 Client 的 API 一律带主体。
3. **逐字移植 E.2.1 的 #1–#9、#15–#18**（生产用）；#10–#14 随评测工具走，Host 可不带。把提示词放进带哈希校验的资源文件，并把 `standardP6RatesByHarmAndCarriesTopicExamples` 改成对全文哈希的断言。
4. **保持 `privacy_basis` 的字符串格式**：`auto:llm:<模型标识>#p6-ordered`、`auto:llm:reuse-user`、`auto:l4-rules-2`、`user`、`inherited`、`rule:<名>`。
5. **以 E.9.2 的 13 个测试 + MCP 的 4 个测试作为验收规格**，再补 E.9.5 列出的空白。
6. 借迁移修掉 E.10.3 的第 1、2、3、8 条（都是小改动，且现在没有测试锁定旧行为）。第 9 条需要先问产品口径。
7. L4 正则含 lookbehind，Go 标准库 `regexp` 不支持，需要改写并用 `amai-store privacy-eval`（E9）的数据集回归。
