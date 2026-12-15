# 审计：App 装配根 / 内置助手 / 对外 MCP / 主窗口数据访问 / 升级迁移 / 导出与旧记忆模块 / 配置

- 仓库：`/Users/huyang/Desktop/Coding/Amai`，HEAD `46af608`（工作区另有 iOS PoC 的未提交改动，不在本次范围）。
- 方法：只读；逐文件读代码并 grep 调用路径。没有构建、没有运行。
- 标注：**【已验证】**= 读到了实现代码并追到调用点；**【注释】**= 只有代码注释/文档这样说，没有逐行核对实现；**【推测】**= 由已验证事实推出的判断。
- 行号均为当前工作区文件的行号。路径省略前缀 `Sources/`。

---

## 0. 最重要的结论（先读这段）

1. **`AppModel` 不是"不含业务逻辑"的装配根**。它 1631 行，除了装配，还自己实现了：能否做重活的策略、跨存储删除的编排顺序、云端引擎授权的同步与调度器启停、保留期限清理循环、Markdown 导出循环、启动维护、记忆生成引擎状态的推导、采集意图的持久化。拆 Host/Client 时这些必须重新归属，不能整体搬到任何一侧（§1.4）。
2. **对外 MCP（`amai-mcp`）是独立进程，直接打开主数据库文件**：每次调用只读打开一次，并且在需要按需分类时**另开一个可写连接**，在自己的进程里调用云端模型（API Key 从钥匙串读，或再起一个 `claude -p` 子进程），把隐私等级写回主数据库。它不连 App。这是最硬的"共享数据库 + 共享配置文件 + 共享钥匙串"耦合（§5、§7）。
3. **UI 的数据访问面是三个闭包结构体，共约 70 个方法**，全部是 `async throws` 的请求/响应式调用，没有 `ValueObservation`、没有跨层 `NotificationCenter`，UI 靠"自己写完后重读 + 少量轮询"刷新。这一点对远程化很友好。但签名里直接用了 `AmaiStore` 的类型，图像以 **`CGImage`** 交付（进程内对象，不可序列化），导出闭包接收**本机目录 URL** 并在同进程写文件（§3）。
4. **助手的检索索引 `assistant-recall.sqlite` 在设备侧由助手自己建、自己同步**：每次检索前（20 秒节流）把主体能读的全部记忆（分页 500）和全部活动（上限 100000 条）从主数据库读出来做差量同步；命中后再逐条回主数据库按主体重读。主数据库在远端时这是 N+1 往返加全量拉取（§4）。
5. **配置是一个单一的 `config.json`，App 整文件读写；`amai-mcp` 每次调用重新读其中三段**。设备侧与 Host 侧的键混在同一个文件、同一个 `AppConfiguration` 里，还有一部分授权状态是"配置为源、启动时同步进数据库授权表"（§6）。
6. `AmaiUpgrade` 的流程（日志先行、演练库、提交点、提交前可完整回滚、提交后只前滚）是 Swift→Go 数据迁移可以直接照搬的流程先例（§9）。

---

## 1. AppModel 作为装配根

### 1.1 启动顺序【已验证】

入口 `Amai/AmaiApp.swift:17-21`：先 `AppModel.applyInterfaceLanguageAtLaunch()`，再 `AppModel()`。`AppModel.init` 在 `Amai/AppModel.swift:154-494`，全部同步执行在主线程，耗时项用 `Task` 推到后面。

| 步 | 行 | 做什么 |
|---|---|---|
| 0 | AmaiApp.swift:19 → AppModel.swift:990-996 | 替换主 bundle 的类（`InterfaceLanguageBundle.install`），设定界面语言 |
| 1 | 166-170 | `KeychainStore(servicePrefix:)`、`ChatGPTSession`（预览时换成 `InMemorySecretStore`） |
| 2 | 179-192 | 预览分支：独立目录、独立主数据库、`MemoryIndex`，`throw Startup.preview` |
| 3 | 193-203 | `AmaiPaths.standard()` + `ensureDirectories()`；`ConfigStore.load(rewrite: false)`；首次启动按系统语言定记忆语言 |
| 4 | 206-220 | `UpgradePaths`；`UpgradeMigration.lastRun(...).state == .interrupted` → 直接进升级；否则 `InstallationState.detect`（**这里就会打开已存在的主数据库并执行 schema 迁移**，`AmaiUpgrade/InstallationState.swift:92-106`）；`.needsMigration` / `.databaseUnusable` 到此为止 |
| 5 | 223 | 按当前格式重写 `config.json`（只在读取无错时） |
| 6 | 224-227 | 建库或沿用 detect 返回的库；`markMemoryTruthDatabaseIfUnset()`（先于任何写记忆目录的流程） |
| 7 | 229-232 | `PerceptionCoordinator`、`SpoolReader` |
| 8 | 235-244 | `heavyWorkAllowed` 闭包（见 1.4） |
| 9 | 248-256 | `ObservationBridge`、`WindowBatchIngest`、旧缓冲读取选项 |
| 10 | 259-280 | `DeferredRecognizer`（事后识别） |
| 11 | 295-306 | `UpgradeController`（只在 `.needsMigration` 或预览的 `--upgrade-tour`） |
| 12 | 331-333 | `deferredRecognizer.start()` |
| 13 | 334-336 | `startMemoryExport`（导出循环） |
| 14 | 338-340 | `startObservationMaintenance`（一次性维护 + 两个保留期限循环） |
| 15 | 345-366 | 感知启动任务：`recoverInterruptedSegments` → `ObservationSourceHandoff.beginWindowsSource` → `setBatchSink` → `restoreCaptureState` → `drainSpool` |
| 16 | 367-395 | `AssistantController`（要求 `startupError == nil` 且主数据库可用）；`registerHotKeys`；`startInteractiveTracking` |
| 17 | 397-442 | `PrivacyClassificationService`、`MemoryGenerationRunner`（= `MemoryGenerationScheduler`）；任务：`closeInterruptedRuns` → `syncMemoryGeneration`；`syncAssistantAccess` |
| 18 | 443 | `startPolling()`（无条件） |
| 19 | 445-449 | `updates.start()`（非预览时无条件，等待升级时也检查更新） |
| 20 | 452 | `VerifyRun.runIfRequested` |
| 21 | 454-493 | 预览的各种 tour / check |

与任务书里写的顺序的差别：**导出循环早于助手与调度器启动**；调度器晚于助手创建；更新检查不依赖任何前置条件。

### 1.2 直接持有的对象【已验证】（AppModel.swift:32-121）

`keychain`(49)、`chatGPT`(51)、`configuration: AppConfiguration`(54)、`assistant: AssistantController?`(72)、`updates: UpdateController`(76)、`installation`(80)、`upgrade: UpgradeController?`(82)、`paths`/`upgradePaths`(84-85)、`coordinator: PerceptionCoordinator?`(86)、`reader`(88)、`observationStore: AmaiDatabase?`(90，**非 private，`let`**)、`windowIngest`(92)、`spoolDrain: LegacySpoolFeeder?`(94)、`deferredRecognizer`(96)、`memoryGeneration`(98)、`privacyClassification`(104)、`memoryExportTask`/`retentionTask`/`imageRetentionTask`/`pollTask`(106-113)、`memoryIndex`(110，只预览)、`memoryEmbedder = MLXTextEmbedder()`(112)、`downloadTasks`(66)、`onboarding`(651)；懒加载的 UI 模型：`mainWindow`(734)、`observationBrowser`(1223)、`memoryManagementEnvironment`(1269)、`memoryItems`/`activityRecords`(1298-1299)、`privacySettings`(1334)。

### 1.3 AppModel 里的定时器与后台 Task（逐个）【已验证】

| # | 行 | 间隔 | 做什么 |
|---|---|---|---|
| A1 | 1462-1469 `startPolling` | 2 s | `refresh()`（1560-1571）：`scanMemoryUpdate`（≤15 s 一次，枚举记忆目录 `.md` 的修改时间，1518-1533）；`coordinator.status()`；`scanMemoryGeneration`（≤10 s 一次，读两个游标与调度器状态，1536-1558）；`observationStore.statistics()`（≤30 s 一次，1565-1568）；`chatGPT.status`（每 2 s） |
| A2 | 1247-1267 `startMemoryExport` | 600 s | `Task.detached(.utility)`；首轮前 `UpgradeController.finishInterruptedUpgrade`；每轮现取记忆语言，跑 `MemoryExporter.run()` |
| A3 | 1439-1458 `startRetention` | 3600 s | `store.purgeObservations(before: now − textRetentionDays)`；期限为 nil 时不启动 |
| A4 | 1417-1436 `startImageRetention` | 3600 s | `store.purgeImages(olderThan:)`；期限为 nil 时不启动 |
| A5 | 1386-1411 `startObservationMaintenance` | 启动时一次 | `integrityProblems()`（quick_check）→ `bridge.recheckCloudProhibition()`（L4 规则升级后的重检）→ `store.sweepBlobs()`（孤儿图像清扫） |
| A6 | 499-519 `drainSpool` | `options.interval`（`LegacySpoolFeeder.Options.interval` 默认 30 s，`AmaiBridge/LegacySpoolFeeder.swift:36`） | 读完升级前留在原始缓冲里的整屏画面，读完即结束 |
| A7 | 345-366 | 启动时一次 | 见 1.1 第 15 步 |
| A8 | 431-441 | 启动时一次 | `closeInterruptedRuns(startedBefore:)` → `syncMemoryGeneration()`；另一个任务 `syncAssistantAccess()` |
| A9 | 1064-1082 `downloadLocalModel` | 用户触发 | `LocalModelDownloader.download(tag:)` 的事件流 |
| A10 | 342 | 预览一次 | `preparePreviewDatabase` |
| A11 | 606-619 / 626-633 | 用户触发 | `installUpdate` / `relaunch`：`stopServices()` 后起一个 `/bin/sh` 再退出 |

`stopServices()`（573-587）的停止顺序：调度器 → 分类 → 事后识别 → 旧缓冲读取 → 导出任务 → 采集 → 图像队列。**没有取消 `retentionTask`、`imageRetentionTask`、`pollTask`**（进程随即退出，实际无影响）。

### 1.4 AppModel 里的业务逻辑【已验证】

文档与注释的说法：`Package.swift:181`"只通过各层公开接口工作，不含业务逻辑"；`docs/architecture.md` §2.4 末尾"不包含业务逻辑"；`AppModel.swift:24`"只调用各层的公开接口"。实际在 AppModel 里实现的策略与编排：

| 逻辑 | 行 | Host–Client 下的归属问题 |
|---|---|---|
| "能否做重活"：省电档 / 助手最近活跃时为 false；事后识别、旧缓冲读取、记忆生成共用 | 235-244 | 依据是**本机**电源档位与**本进程**的 `InferenceGate.shared`；Host 上的记忆生成不能再用它 |
| 事后识别的窗口排除判定（按当前配置重算） | 261-275 | 设备侧 |
| 记忆生成的"已入库到哪里"（`ingestedUntil`）：正常时返回 `Date()` | 411-416 | **假设采集与调度在同一进程、入库是实时的**；多设备时每个设备的水位不同，返回"现在"不成立 |
| 读到才分类的接线与"无分类器则不分类" | 419-425 | Host 侧 |
| 云端引擎授权同步 + 调度器启停 + 引导期间不运行 | 837-861 `syncMemoryGeneration` | 授权表在主数据库，条件里有设备侧的 UI 状态 `showsOnboarding` |
| **跨存储删除的编排**：先删原始缓冲视频分段 → 停调度器 → 取消分类 → `spoolDrain.forget()` / `windowIngest.forget()` → `observationStore.erase` → 恢复调度 | 1179-1202 `eraseEverything` | 一次用户操作同时改设备侧（原始缓冲、内存里的识别结果）与 Host 侧（主数据库、调度器）；顺序有正确性含义 |
| 文本 / 图像保留期限的清理循环与截止时间计算 | 1417-1458 | Host 侧 |
| 导出循环 | 1247-1267 | 见 §8 |
| 启动维护（完整性、L4 重检、孤儿清扫） | 1386-1411 | Host 侧 |
| 记忆生成引擎状态推导（ready / localModelMissing / cloudNotConfirmed / unavailable） | 1536-1558 | Host 侧 |
| 菜单问题列表的推导 | 1472-1515 | 设备侧呈现，输入来自两侧 |
| 活动页运行状态（暂停 / 未开启 / 整理到哪） | 1308-1327 | 输入来自两侧 |
| 助手按需分类的装配、30 s 超时、授权核对 | 884-907 | Host 侧 |
| 采集意图的持久化与恢复、引导判定 | 523-544、638-649 | 设备侧 |
| 人物识别的入口与结果文案 | 866-880 | Host 侧执行 |
| 连接测试（发一个 "ping" 请求） | 1091-1110 | 跟模型在哪一侧走 |

`AssistantController.swift:21` 同样自称"不含业务逻辑"，但 `rebuild()`（116-173）里有：云端未确认时不建会话、按授权推导 `recallCategories`、截图外发前的本地脱敏闭包（160-165）、本地模型常驻策略（177-191）。

---

## 2. 全部定时任务与后台任务清单【已验证，grep 范围：Sources 下除评测 / CLI / 预览工具外的全部模块】

| 任务 | 位置 | 间隔 | 驱动方 |
|---|---|---|---|
| 状态轮询 | Amai/AppModel.swift:1462 | 2 s | AppModel |
| Markdown 导出 | Amai/AppModel.swift:1247 | 600 s | AppModel |
| 文本保留清理 | Amai/AppModel.swift:1439 | 3600 s | AppModel |
| 图像保留清理 | Amai/AppModel.swift:1417 | 3600 s | AppModel |
| 完整性检查 / L4 重检 / 孤儿图像清扫 | Amai/AppModel.swift:1386 | 启动一次 | AppModel |
| 旧缓冲读完 | Amai/AppModel.swift:499；AmaiBridge/LegacySpoolFeeder.swift:105 | 30 s（有积压时 1 s） | AppModel |
| 记忆生成调度 | AmaiMemoryAgent/MemoryGenerationScheduler.swift:136-147 | 120 s；刚跑完一段后 1 s；失败退避 30 min（Options，65-67） | AppModel 调 `start()/stop()`（855/858） |
| 事后识别 | AmaiBridge/DeferredRecognizer.swift:139-149 | 30 s；达到单轮预算后 1 s | AppModel:332 |
| 隐私分类 | AmaiPrivacy/PrivacyClassificationService | **没有循环**，纯按需：记忆生成读到时（AppModel:419-425）、助手检索命中时（AppModel:891-907）、MCP 调用时（AmaiMCP/AmaiMCPServer.swift:348-365） | 调用方 |
| `PrivacyClassificationWorker`（后台批量分类循环） | AmaiPrivacy/PrivacyClassificationWorker.swift:132 | — | **App 不使用**；唯一构造点在 `AmaiPrivacyEval/PrivacyClassifierEvaluation.swift:168` |
| 向量补算 | Amai/Assistant/AssistantController.swift:204-224 | 无定时；每次面板唤出（`prepareSession`，197-201）触发一次，同时只跑一个 | AssistantController |
| 助手检索索引同步 | AmaiAssistant/DatabaseMemorySource.swift:77-125 | 无定时；每次 `prepare` / 检索前，20 s 节流（52） | 助手会话 |
| 更新检查 | Amai/UpdateController.swift:33-43 | 启动后 15 s，然后 6 h（21-22） | AppModel:446 |
| 模型空闲卸载 | AmaiInference/MLXTextEmbedder.swift:159-163（300 s）；LocalModelRuntime（空闲 5 min，内存压力源在 :161） | — | 模型运行时 |
| 原始缓冲 TTL 清理 | AmaiPerception/PerceptionCoordinator.swift:217-222 | 3600 s | 采集启动时 |
| 暂停占位 | AmaiPerception/PerceptionCoordinator.swift:286-293 | `screen.interval` | 感知层 |
| 电源档位刷新 | AmaiPerception/PowerProfile.swift:111-119 | 30 s | 采集启动时（`power.start()`，PerceptionCoordinator.swift:207） |
| 采集触发 / 定时截图 | AmaiPerception/Trigger/CaptureTriggerLoop.swift:323；ScreenCapturer.swift:158-161 | 配置 | 感知层 |
| 聊天面板上下文刷新 | Amai/Assistant/ChatWindowController.swift:229-240 | 1.5 s，面板可见且在当前 Space 时 | 聊天面板 |
| 活动页"今天"刷新 | AmaiMemoryUI/ActivityDayView.swift:81-88 | 60 s，正在编辑或搜索时跳过 | 视图 |
| 助手设置页辅助功能权限轮询 | Amai/Assistant/AssistantSettingsView.swift:346-351 | 1 s，设置页打开时 | 视图 |
| 旧整理 / 旧同步 / 旧抽取循环 | AmaiMemory/Consolidator.swift:230、AmaiMemory/MemorySync.swift:67、AmaiExtraction/ExtractionPipeline.swift:138 | — | **App 不调用**（§11） |

注意：记忆生成调度器的 `shouldRun` 依赖电源档位，而电源档位的监测只在采集 `start()` 时才启动（`VerifyRun.swift:14-16` 的注释与 PerceptionCoordinator.swift:207 一致）。即"记忆生成能否运行"今天隐含依赖"本机采集器是否启动过"。

---

## 3. UI 数据访问面

### 3.1 接口清单【已验证】

**`MemoryManagementEnvironment`**（AmaiMemoryUI/MemoryManagementEnvironment.swift:19-83，真实实现 90-178）

- 标志：`isPreview`(22)、`reservedExportDirectories: [URL]`(65)、`now`(67)
- 记忆（10）：`searchMemories(MemoryQuery)`、`memory(id)`、`createMemory(MemoryWrite)`、`updateMemory(id, MemoryChange)`、`confirmMemory(id)`、`retireMemory(id)`、`deleteMemory(id)`、`setMemoryPrivacy(id, level)`、`memoryRevisions(id)`、`mergedMemories(id)`（25-36）
- 活动（5+1）：`activities(day)`、`activity(id)`、`saveActivity(ActivityWrite)`、`deleteActivity(id)`、`setActivityPrivacy(id, level)`（40-44）；可选 `searchActivities(keywords)`(72)
- 笔记（5）：`notes(NoteScope)`、`createNote(scope, body, level)`、`updateNote(id, body)`、`deleteNote(id)`、`setNotePrivacy(id, level)`（47-51）
- 证据（2+1）：`evidence(DerivedRef)`、`describeEvidence(EvidenceTarget)`（54-56）；`openEvidence`（58，UI 内部跳转回调，`@MainActor`）
- 导出（2）：`exportMarkdown(directory: URL, replacing: Set<String>)`、`exportJSON(directory: URL)`（62-63）
- 屏幕画面（可选 3）：`frames(from, to, limit)`(74)、`image(observationId, maxHeight) -> ObservationImage?`(76)、`latestObservation(from, to)`(78)
- 运行状态（可选 1）：`recordingStatus() -> RecordingStatus?`(80，由 AppModel 注入，AppModel.swift:1276)
- `people: PeopleEnvironment?`(83)

**`PeopleEnvironment`**（AmaiMemoryUI/PeopleEnvironment.swift:10-49，真实实现 96-124）

- 读（10）：`overview()`、`person(id)`、`memories(personId)`、`linkedPeople(memoryIds)`、`links()`、`sources(personId)`、`revisions(personId)`、`search(keywords)`、`merges(statuses, involving)`、`mergedProfiles(personId)`
- 写（9）：`create(PersonWrite, memories)`、`update(id, PersonChange)`、`delete(id)`、`setPrivacy(id, level)`、`link(personId, memoryId)`、`unlink(personId, memoryId)`、`merge(keeping, merging, proposal)`、`undoMerge(mergeId)`、`rejectMerge(mergeId)`
- `identify: (() async -> String?)?`(49)：由 AppModel 接到记忆生成的 Agent（AppModel.swift:1282 → 866）；返回值是给用户看的本地化字符串

**`ObservationBrowserEnvironment`**（AmaiMemoryUI/ObservationBrowserModel.swift:13-48，真实实现 50-62）

- `search(ObservationQuery)`、`detail(id)`、`setBlockPrivacy(blockIds, level)`、`setContextPrivacy(observationId, AmaiDatabase.ContextField, level)`、`setObservationPrivacy(observationId, level)`、`erase(from, to) -> EraseReport`、可选 `derivedImpact(from, to)`、可选 `image(id, maxHeight)`、`now`
- AppModel 覆盖了 `erase`（→ `eraseEverything`）与 `derivedImpact`（→ `database.previewErase`），AppModel.swift:1225-1238

**`PrivacySettingsEnvironment`**（AmaiMemoryUI/PrivacySettingsModel.swift，结构体定义处）

- 数据库：`grants()`、`setGrant(principal, scope, level, sensitiveConfirmed, allowsImages)`、`removeGrant(principal, scope)`、`statistics()`
- 配置（AppModel 注入，AppModel.swift:1335-1339）：`loadTextRetentionDays` / `saveTextRetentionDays`、`loadCloudEngineImages` / `saveCloudEngineImages`、`memoryEngine()`；只读属性 `imageRetention`

合计：约 31 + 20 + 8 + 9 ≈ 70 个方法。**全部以 `AccessPrincipal.owner` 读、以 `WriteAuthor.user` 写**（MemoryManagementEnvironment.swift:96-142）。也就是 UI 这条路没有访问控制——在单机上成立；Host 化之后"哪个 Client 可以充当 owner"需要新的鉴权（今天不存在）。

### 3.2 UI 是否绕过接口【已验证】

对 `AmaiMemoryUI/*.swift` grep `AmaiDatabase|FileManager|NotificationCenter|ValueObservation|Timer|UserDefaults|contentsOf|NSOpenPanel`：

- 视图与视图模型没有持有 `AmaiDatabase` 实例。`AmaiDatabase` 只出现在 `.database(_:)` 工厂（MemoryManagementEnvironment.swift:90、PeopleEnvironment.swift:96、ObservationBrowserModel.swift:50、PrivacySettingsModel.swift:75）和类型 / 常量引用里：`AmaiDatabase.ContextField`（ObservationBrowserModel.swift:17、435；ObservationInspector.swift:216）、`AmaiDatabase.memoryCategories`（MemoryManagementEnvironment.swift:424；PrivacySettingsModel.swift:145）。
- 接口签名直接使用存储层的模型类型（`MemoryQuery`、`MemoryRecord`、`MemoryWrite`、`ActivityRecord`、`ObservationHit`、`ObservationDetail`、`EvidenceList`、`AccessGrant`、`StoreStatistics`、`EraseReport` 等）。`Package.swift` 里 `AmaiMemoryUI` 依赖 `AmaiStore` 与 `AmaiMemoryMigration`。**这些类型就是将来线上协议的事实模式**，目前没有独立的 DTO 层，是否 `Codable` 未核对（【未确认】）。
- 直接碰本机文件 / 系统的地方：
  - 导出目录用 `.fileImporter` 选本机目录（AmaiMemoryUI/MemoryManagementComponents.swift:254），URL 传进 `exportMarkdown` / `exportJSON`，由**同进程**的 `MemoryExporter` / `MemoryJSONExporter` 写文件（MemoryManagementEnvironment.swift:146-155）。
  - 应用图标与名称按 bundleId 从本机 `NSWorkspace` 取（AmaiMemoryUI/MainWindowStyle.swift:666-696）。多设备时别的设备上的 bundleId 在本机可能解析不到（【推测】）。
- `Sources/Amai` 的设置视图**绕过 AppModel 直接读写钥匙串**：`MemoryModelSections.swift:363、370、381`，`AssistantSettingsView.swift:84、88`（`model.keychain` 是公开属性，AppModel.swift:49）。
- `AppModel.observationStore` 是公开的 `let`（AppModel.swift:90），被 `VerifyRun.swift:63` 与预览 / 检查工具直接使用；正式的设置视图没有用它（grep 无命中）。

### 3.3 实时通知依赖【已验证】

- 全部运行时代码里没有 `ValueObservation`（grep 无命中）。
- `NotificationCenter` 只在 `Amai/Assistant/ChatWindowController.swift:91、100、113`（窗口 / 应用激活事件）与 `AmaiPerception/SystemStateMonitor.swift:47`（系统的分布式通知：锁屏等）。没有跨层的数据变更通知。
- UI 刷新方式：视图模型自己写完后重读；活动页"今天"60 s 轮询（ActivityDayView.swift:81-88）；删除时间段后 `MainWindowModel.reloadAfterErase()`（MainWindowModel.swift:102）。记忆页与屏幕记录页**没有**后台刷新：记忆生成写入的新记忆要等用户切换 / 重新进入才出现（【推测】，依据是这两个页面没有轮询代码）。
- 跨层的 `@Observable`：`AppModel` 被菜单 / 设置 / 引导直接观察（`status`、`memoryGenerationState`、`issues`、`updates.availableVersion` 等），数据来自 2 s 轮询，不是推送。`mainWindowRequests` / `settingsRequests` 计数器用于让非 SwiftUI 的面板请求打开窗口（AppModel.swift:68-70，AmaiApp.swift:121-137）。

### 3.4 图像如何给到 UI【已验证】

- `ObservationImage`（AmaiStore/ImageModels.swift:83-92）：`.image(CGImage, masked: Int, disclosure:)` / `.denied` / `.unavailable`。由 `AmaiDatabase.observationImage(id:as:maxHeight:)`（AmaiStore/AmaiDatabase+Images.swift:237）在**存储层进程内解码、按主体权限涂黑、缩放**后返回 `CGImage`。
- UI：`ScreenshotCache.load`（AmaiMemoryUI/MainWindowStyle.swift:816-833）把 `CGImage` 包成 `NSImage`，`NSCache` 上限 240 张，键是 `id#maxHeight`。
- 不是文件路径，也不是 `Data`。Host 化需要：一个返回已涂黑图像字节（HEIC/JPEG）的端点、`maxHeight` 参数保留、缓存失效信号（今天删除后是 `removeAll()`）。

---

## 4. 内置助手

### 4.1 装配【已验证】

`AppModel.swift:367-389` 构造 `AssistantController.Environment`：`live: coordinator?.live`（感知层的 `LiveContextReader`）、`database: observationStore`、`recallIndex: MemoryIndex(MemoryIndexDatabase(index/assistant-recall.sqlite))`(376-377)、`embedder: memoryEmbedder`、`classification`、`keychain`、`chatGPT`、`claudeWorkdir`、`storeURL: index/assistant.sqlite`(383)、三个回到 AppModel 的 UI 闭包。

`AssistantController.rebuild()`（Amai/Assistant/AssistantController.swift:116-173）：
1. 没选模型 → 不可用；云端且未 `cloudAcknowledged` → 不可用（120-124）。
2. `AssistantModelFactory.make`（Amai/Assistant/AssistantConfiguration.swift:166-186）：本地 → `MLXChatModel`；云端 → 与记忆模型共用 `ConsolidationModelFactory.client`（Amai/ConsolidationModel.swift:38-52），即 API Key 客户端 / `ChatGPTPlanClient` / `ClaudeCodeClient`（**起 `claude` 子进程**，工作目录 `Application Support/Amai/claude-cli`，AppModel.swift:203）。
3. 记忆来源：`DatabaseMemorySource(principal: .assistant, ...)`（139-146）；没有主数据库时退回 Markdown 上的 `MemoryAPI`（149-152，只预览）。
4. `GatedChatModel`（外发闸门）+ 截图过滤闭包：读当前焦点 → `EgressImageScreening.screen`（本地 OCR、涂黑凭据与 L4 行，密码管理器在前台时整张不发）（158-165）。
5. 本地模型常驻与预热（167、177-191）。
6. `AssistantSession(model:memorySource:live:builder:)`（168-171）。

### 4.2 `AssistantSession` 流水线【已验证】（AmaiAssistant/AssistantSession.swift）

- `prepare(focus:)`（167-185）三件事并行：`model.prepare(history)`（预热 / 预填充）、`recall.prepare()`（同步检索索引、预热向量模型）、`collect()`（读焦点 + 前台窗口截图 OCR + 最近状态）；读完再把上下文块预填充进模型缓存。
- `send` → `turn`（231-320）：记忆检索与屏幕确认并行；屏幕没变且 ≤ `preparedContextMaxAge`(600 s) 时沿用准备好的那份；可选截图（`ScreenLook.look`，AmaiAssistant/ScreenLook.swift:15-28，`maxAge: 2, maxHeight: 1080`）；`model.stream` 流式输出；出错 / 取消时整轮撤回（221-228）。
- 状态全在这个 actor 的内存里：`transcript`、`lastScreenText`、`shownMemory`、`lastDays`、`prepared`（76-99）。会话恢复只恢复文字（136-140）。

### 4.3 检索【已验证】

`MemoryRecall.recall`（AmaiAssistant/MemoryRecall.swift:105 起）：`DateMentions.parse` 认日期 → `source.searchForRecall` 混合检索 → 对提到的每一天 `source.timeline(on:)` + 当天范围内再检索一次 → 屏幕文字 `source.observations(matching:)` → 按 token 预算（默认 4096，:42）装入。

`DatabaseMemorySource`（AmaiAssistant/DatabaseMemorySource.swift）：
- **索引同步 `sync()`（77-125）**：以助手主体分页读全部有授权分类的记忆（`limit 500` 循环，128-137）与全部活动（`query.limit = 100_000`，105-113）；分类器可用时再以 **`.owner` 主体**读未分类的记忆 / 活动作为候选（93-101、115-117）；交给 `MemoryIndex.syncRecords`（AmaiMemory/MemoryIndex.swift:117-153）做差量。节流 20 s（52、78）。
- **混合检索**：`MemoryIndex.search`（AmaiMemory/MemoryHybridSearch.swift:60 起）——FTS5 BM25（`chunk_fts`，233-245）+ 向量暴力余弦（259-280）；权重向量 0.7 / 关键词 0.3，MMR λ=0.7，时间衰减半衰期 30 天、下限 0.6（28-38）；问题向量 2 s 超时后只用关键词（44、300-318）。
- **回读**：每个命中 `resolve`（206-227）按助手主体 `database.memory(id:as:)` / `database.activity(id:as:)` 重读，每条记忆再 `evidence(of:)` + 逐条 `activity(id:)`（230-240）。读不到的命中交给按需分类后重试一次（188-194）。
- **时间线**：按天 `searchActivities` + `notes`（242-270）。
- **屏幕文字**：`SearchTerms.queryTerms` 取词 → 以 owner 找候选并 `pendingBlocksMatching` → 分类 → 以助手主体 `searchObservations`（272-307）。
- 索引文件 `index/assistant-recall.sqlite` **由助手进程创建（AppModel.swift:376）、只由 `DatabaseMemorySource.sync` 更新**；向量由 `embedPending`（152-157）补算，触发点是面板唤出（AssistantController.swift:197-224）。
- 索引里存的是**正文**（`chunk.content`，MemoryIndex.swift:139-146），包括为按需分类准备的、助手主体本来读不到的未分类条目。索引库没有 `secure_delete`（AmaiMemory/MemoryIndexDatabase.swift:14），删除记忆后要等下一次 `sync` 才从索引里去掉，`eraseEverything` 不碰它（AppModel.swift:1179-1202）。【已验证事实】；是否构成需要修的隐私问题由你判断。

### 4.4 `LiveContextReading`【已验证】

契约在 `AmaiCore/LiveContext.swift:93-105`：`focus()`、`screen(scope, maxAge, maxHeight)`、`screenText(scope, maxAge)`、`recentStates()`。实现 `AmaiPerception/LiveContextReader.swift`，实例来自 `PerceptionCoordinator.live`。助手调用点：`collect()` 用 `screenText(.focusedWindow, maxAge: 2)`（AssistantSession.swift:337）、`focus()`(345)、`recentStates()`(370)；快捷键打开前 `focusForChatOpening()`（AssistantController.swift:253）；面板可见时每 1.5 s `focus()`（ChatWindowController.swift:229-240 → ChatViewModel.swift:96-99）。延迟预算在代码里的体现：截图复用窗口 2 s；辅助功能单条消息 250 ms、整次 800 ms（architecture.md §2.6 的说法，【注释】未逐行核对 `AccessibilityReader`）。这些都要求与被读的屏幕同机。

### 4.5 `ChatSessionStore`【已验证】（AmaiAssistant/ChatSessionStore.swift）

独立的 SQLite（GRDB `DatabaseQueue`，:23），路径 `Application Support/Amai/index/assistant.sqlite`（AppModel.swift:383）。表 `sessions`、`messages`（39-53），只存问题、回答与来源，不存屏幕上下文。上限 200 段对话（:18，`prune` 126-137）。不在主数据库里，不参与记忆生成，`eraseEverything` 不清它。

### 4.6 助手访问授权【已验证】

- 设置：`config.json` 的 `assistant.memoryAccess`（`AssistantAccess`，AmaiStore/AssistantAccess.swift:10-50）：八个范围（六个记忆主题 + `activity` + `observation`）各一个上限，最高 L2；默认综合 / 工作 / 目标 / 活动 / 屏幕历史开到 L1（24-27）。
- 生效：`AppModel.syncAssistantAccess`（AppModel.swift:935-942）→ `AmaiDatabase.syncAssistantGrants`（AssistantAccess.swift:93-115）写进 `access_grant` 表，主体 `assistant`。启动时与保存设置时各同步一次。**配置文件是源，数据库授权表是派生**。
- 执行：读取时由存储层按主体过滤（`database.xxx(as: .assistant)`）。
- 例外路径：为了按需分类，`DatabaseMemorySource` 在同进程里以 `.owner` 读候选（93-101、115-117、250-251、290）。这依赖"助手代码与存储层同进程且可信"。

### 4.7 归属判断【推测，基于以上已验证事实】

| 部分 | 侧 | 依据 |
|---|---|---|
| 全局快捷键（`HotKeyManager`）、聊天面板、选区复制、焦点 / 截图 / OCR / 最近状态 | 必须设备侧 | 4.4；Carbon 热键与 AX 都是本机 API |
| 截图外发前的脱敏（`EgressImageScreening`） | 必须设备侧 | 未脱敏画面不应离开设备（AssistantController.swift:160-165） |
| `ContextBuilder` 对屏幕上下文与用户输入的 L4 闸门 | 设备侧（屏幕上下文离开设备之前） | AmaiAssistant/ContextBuilder.swift:18-21 |
| 记忆检索（索引、混合检索、回读、按需分类） | 天然属于 Host | 4.3；数据与授权表都在主数据库 |
| 向量模型（`MLXTextEmbedder`） | 今天绑死在 MLX / Apple Silicon | Go Host 需要另一个向量实现；且查询向量与库内向量必须同一模型（`embedding` 表按 model 分，MemoryHybridSearch.swift:139） |
| 模型调用 | 两种都存在：本地 MLX 只能在设备侧；云端 API Key 两侧皆可；`ChatGPTSession` 的令牌是轮换的、只能有一个持有者（AmaiPrivacy/MemoryEngineClassifier.swift:11）；Claude Code 需要本机 CLI 登录 | — |
| 会话状态（`AssistantSession` actor）与对话记录 | 今天在设备侧；是否跨设备同步是产品决定 | 4.2、4.5 |
| 本地模型的 KV cache 预填充 | 只有模型在设备侧才有意义 | AssistantSession.swift:173、183 |

---

## 5. 对外 MCP（`amai-mcp`）

【全部已验证】

- **独立进程、stdio**：`AmaiMCPServer/main.swift:49`（`StdioTransport`）。由外部 Agent 以子进程启动；随 App 打包在 `Contents/MacOS/amai-mcp`（scripts/bundle.sh:60）。
- **不连 App，直接开主数据库文件**：
  - 每次工具调用 `openDatabase()`（AmaiMCP/AmaiMCPServer.swift:368-375）→ `AmaiDatabase.openReadOnly(directory:)`（AmaiStore/AmaiDatabase.swift:59-74）：只读、不迁移、schema 的已应用迁移集合必须与本二进制**完全相等**（:67），否则 `StoreError.unusable`。
  - 数据库路径：`--store` 或 `AmaiPaths.standard().store`（main.swift:36-37）。
- **会写主数据库**：`onDemandClassification()`（AmaiMCPServer.swift:328-345）用 `AmaiDatabase.openExistingForWriting`（AmaiStore/AmaiDatabase+OnDemandPrivacy.swift:116-132，`busyMode = .timeout(5)`、不迁移、schema 必须一致）建一个长期持有的可写连接，交给 `PrivacyClassificationService`。写入内容：分类结果（`applyDerivedClassification` 等，AmaiPrivacy/PrivacyClassificationService.swift:196）与只有数量的事件记录（`recordPrivacyClassificationEvent`，:107、:225）。
- **在 `amai-mcp` 进程里调用云端模型**：`MemoryEngineClassifierFactory.make(settings.consolidationModel, context: .init(keychain: KeychainStore()))`（AmaiMCPServer.swift:341）：
  - `claudeCode` → 在 `$TMPDIR/amai-privacy-classifier` 里起 `claude` 子进程（AmaiPrivacy/MemoryEngineClassifier.swift:36-47）；
  - `apiKey` → 从钥匙串读 Key（服务名前缀默认 `com.amai.app`，AmaiCloud/KeychainStore.swift:16）直接发 HTTP（:48-51）；
  - `chatgptPlan` → 不可用（:52-53，传入的 `chatGPT` 为 nil）；`local` → 不可用（:33-35）。
  - 调用前核对授权：`store.isCloudEngineAuthorized(name)`（PrivacyClassificationService.swift:127、255）。
- **触发点**：`search_observations`（AmaiMCPServer.swift:288-301）、`get_observation`（311-313）、数据库来源的 `search_memory` / `get_timeline` / `get_memory`（AmaiMCPServer+Database.swift:126、162-207）。候选都以 `.owner` 主体在 `amai-mcp` 进程内读取。
- **客户端身份**：启动参数 `--client <名称>`，过滤为字母数字与 `-_.`、截断 64 字符，缺省 `default`（main.swift:39）；主体 `AccessPrincipal.external("mcp:<名称>")`（AmaiMCPServer.swift:48）。**自报，无任何校验**（类注释 :11-13 与 docs/mcp.md:104 都如实写了）。
- **总开关**：每次调用重读 `config.json` 的 `mcp.enabled`（AmaiMCPServer.swift:369-372、388-392）；只解析 `memory`、`mcp`、`consolidationModel` 三段（52-57）。
- **工具清单**：`search_memory`、`get_timeline`、`get_memory`、`search_observations`、`get_observation`（AmaiMCPServer.swift:106-181）；数据库来源时多一个 `get_evidence`（AmaiMCPServer+Database.swift:28-45）。全部标 `readOnlyHint: true`。
- **记忆来源在启动时定死**：`MCPMemorySource.following(store:)`（AmaiMCPServer+Database.swift:18-23）在 main.swift:42 求值一次，存进 `let memorySource`（AmaiMCPServer.swift:26）。长连接的客户端在用户完成迁移之后仍会按 Markdown 来源工作，直到重启 `amai-mcp`。【推测为潜在问题】
- **检索实现与助手不同**：数据库来源的 `search_memory` 用存储层的关键词检索，记忆与活动各查一次后交替合并（AmaiMCPServer+Database.swift:220-257），没有向量、没有 MMR。Markdown 来源用进程内内存 `MemoryIndex`（AmaiMCPServer.swift:387-398）。
- 人物档案不经 MCP 暴露（没有相关工具；docs/mcp.md:19）。

---

## 6. 配置

### 6.1 `config.json`（`Application Support/Amai/config.json`）全部键【已验证】

顶层键见 `Amai/ConfigStore.swift:41-43`：`screen`、`exclusions`、`spool`、`extraction`、`memory`、`consolidationModel`、`mcp`、`assistant`、`observations`、`memoryGeneration`。

| 段 | 键 | 定义处 | 建议归属 |
|---|---|---|---|
| `screen` | `interval`、`targetHeight`、`encodeQuality`、`trigger`、`recognitionHeight` | AmaiPerception/ScreenCaptureConfiguration.swift:4-19 | 设备 |
| `exclusions` | `bundleIds`、`appNames`、`defaultsRevision`、`windowRules`、`excludePrivateBrowsing` | AmaiPerception/PerceptionConfiguration.swift:42-51 | 设备执行；用户可能希望跨设备一致（两者皆需） |
| `spool` | `maxBytes`、`maxAge` | 同上 :113-115 | 设备 |
| `extraction` | `enabled`、`modelTag`、`maxFramesPerBatch`（只有 `modelTag` 还在用） | Amai/ConfigStore.swift:86-107 | 跟本地模型跑在哪一侧 |
| `memory` | `root`、`language` | AmaiMemory/MemoryDirectory.swift:118-151 | `language` → Host；`root` → 跟导出在哪一侧（§8） |
| `consolidationModel` | `mode`(local/apiKey/chatgptPlan/claudeCode)、`provider`、`anthropicModel`、`anthropicEffort`、`openaiModel`、`openaiReasoningEffort`、`openaiBaseURL`、`chatgptModel`、`chatgptReasoningEffort`、`claudeCodeModel`、`claudeCodePath` | AmaiCloud/ConsolidationModelConfiguration.swift:8-49 | Host；`claudeCodePath` 是执行机上的路径 |
| `mcp` | `enabled`、`categories`（后者在数据库来源下不起作用） | AmaiMemory/MemoryAPI.swift:19-41 | Host |
| `assistant` | `agent{source, localModelTag}`、`memoryAccess`、`cloudAcknowledged`、`chatHotKey{keyCode, modifiers}`、`screenUserInput`；旧键 `memoryCategories` 只读不写 | Amai/Assistant/AssistantConfiguration.swift:88-155 | `chatHotKey` 设备；`memoryAccess`、`cloudAcknowledged` Host（授权）；`agent` 两者皆需 |
| `observations` | `enabled`、`source`（两者已不读，解码时强制覆盖，ConfigStore.swift:56-57）、`textRetentionDays`、`backfillHours`、`ocrDutyCycle`、`cloudEngineImages`、`storesImages`、`imageRetentionDays` | AmaiBridge/ObservationConfiguration.swift:4-22 | `textRetentionDays`、`imageRetentionDays`、`cloudEngineImages` → Host；`ocrDutyCycle`、`backfillHours` → 设备；`storesImages` → 两者皆需（设备决定是否上传，Host 决定是否保存） |
| `memoryGeneration` | `enabled`、`confirmedCloudEngine`、`initialBackfillHours` | Amai/ConfigStore.swift:122-144 | Host |

读写特点：`ConfigStore.load/save` 整文件读写、原子替换（166-193）；每个 `applyXxx` 都是"改内存里的副本 → 整文件保存"（AppModel.swift:764-773 等），**没有文件锁、没有跨进程协调**；`amai-mcp` 只读。采集参数与排除名单在设置页只读展示、改文件后重启生效（AppModel.swift:55-56）。

### 6.2 UserDefaults【已验证】

| 键 | 位置 | 用途 | 归属 |
|---|---|---|---|
| `amai.captureIntent` | AppModel.swift:529-534 | 用户最后一次选的采集状态（running / paused），重启后恢复 | 设备 |
| `amai.onboardingCompleted` | AppModel.swift:638-648、680 | 引导是否完成 | 设备 |
| `AppleLanguages`（本应用域） | AppModel.swift:998-1020 | 界面语言 | 设备 |
| `settings.tab` | SettingsView.swift:11、18；AppModel.swift:958；AmaiApp.swift:368 | 设置窗口的当前页 | 设备 |
| `Amai.ChatWindow.AttachScreen` | Assistant/ChatViewModel.swift:47-50 | "带上屏幕"开关 | 设备 |
| `Amai.ChatWindow.Pinned` | Assistant/ChatViewModel.swift:57-60 | 面板置顶 | 设备 |
| `Amai.ChatWindow.Frame` | Assistant/ChatWindowController.swift:15、396-403 | 面板位置 | 设备 |
| `tour-expand-examples`、`-preview-*`（参数域） | AssistantSettingsView.swift:217；MemoryModelSections.swift:329 | 只预览 | — |

### 6.3 钥匙串【已验证】（AmaiCloud/KeychainStore.swift:13-60）

通用密码条目，服务名 `<前缀>.<名称>`，前缀正式包固定 `com.amai.app`（AppModel.swift:143-146；变体包用自己的标识符）。条目：`anthropic` / `openai`（API Key，账户名 `api-key`，:62-74）、`chatgpt.credential`（ChatGPT 令牌记录）、`chatgpt.host-id`（AmaiCloud/ChatGPTSession.swift:7-8）。读它的进程：App 与 `amai-mcp`（`KeychainStore()` 用默认前缀，AmaiMCPServer.swift:341）。

### 6.4 其他持久状态（不在 config.json 里，但行为上是配置）【已验证】

- 主数据库 `access_grant` 表：外部 Agent 的授权（真相就在库里，设置页直接改，PrivacySettingsModel 的 `setGrant`）、助手授权（从 config 同步）、云端引擎授权（从 config 同步，`CloudEngineGrant.sync`，Amai/MemoryGenerationEngine.swift:97-105）。**同一张表有三种"谁是源"的规则**。
- 主数据库里的真相标记 `memoryTruthSwitchedAt` 与各游标（`MemoryGenerationRunner.incrementalCursor` 等）。
- `$TMPDIR/amai-update/`：应用内升级的记录（UpdateController.swift:28-31）。
- `Application Support/Amai/upgrade-journal.json`。

---

## 7. 进程模型与阻碍解耦的耦合点

### 7.1 进程与通信【已验证】

```
外部 Agent ──stdio(MCP)──> amai-mcp ──直接打开──> store/amai.sqlite（只读连接 + 可写连接）
                              ├─ 读 config.json（每次调用）
                              ├─ 读钥匙串（API Key）
                              └─ 可能再起 claude -p（按需分类）

Amai.app（单进程：采集、Bridge、主数据库、调度、导出、助手、UI）
   ├─ 记忆模型 = Claude 订阅时：起 claude -p …（AmaiAgentMCP/ClaudeCodeExecutor.swift:59-69）
   │      └─ claude 按 --mcp-config 起 amai-agent-relay <套接字> <令牌>
   │             └─ Unix 套接字 ──> App 进程里的 InternalMCPEndpoint
   ├─ 助手 / 连接测试 / 状态检查 = Claude 订阅时：起 claude 子进程（ClaudeCodeClient，工作目录 claude-cli/）
   ├─ ChatGPT 登录：本机回环 HTTP 监听（AmaiCloud/LoopbackServer.swift）+ 系统浏览器
   └─ 更新 / 重启：起 /bin/sh（UpdateController.swift:75-88；AppModel.swift:613-616、628-631）
```

- **内部 MCP 入口**（AmaiAgentMCP/InternalMCPEndpoint.swift）：每次运行新建；`mkdtemp($TMPDIR/amai-mcp-XXXXXX)`，目录 0700，套接字 `s` 0600（:31-51）；令牌是两个 UUID 拼接（:30）；只 `accept` 一次，第一行令牌不对即断开（:60-71）；发现机制是**把套接字路径与令牌作为命令行参数写进 `--mcp-config`**（ClaudeCodeExecutor.swift:54），因此同用户可见的进程参数里有令牌（【推测】：单次、单连接、本机同用户，风险有限）。
- `amai-agent-relay`（AmaiAgentRelay/main.swift，16 行）只做字节转发。
- `claude` 的启动参数：`-p --output-format stream-json --verbose --model … --system-prompt … --tools "" --mcp-config … --strict-mcp-config --allowedTools mcp__amai --permission-mode dontAsk --no-session-persistence --setting-sources project --disable-slash-commands`（ClaudeCodeExecutor.swift:61-69），工作目录是每次新建的临时目录（:49）。
- 转接进程的定位：与 App 可执行文件同目录（Amai/MemoryGenerationEngine.swift:37-41）；不在 bundle 里运行时为 nil，Claude 订阅引擎不可用（:53）。

### 7.2 阻碍 Host–Client 解耦的耦合点（逐条）

| # | 耦合 | 证据 | 类别 |
|---|---|---|---|
| C1 | `amai-mcp` 与 App 共享主数据库文件（读 + 写） | AmaiMCPServer.swift:330、374；AmaiDatabase+OnDemandPrivacy.swift:116 | 共享数据库 |
| C2 | `amai-mcp` 要求 schema 的迁移集合与自身二进制完全一致 | AmaiDatabase.swift:66-67；+OnDemandPrivacy.swift:124-125 | 隐式版本锁；Go Host 接管 schema 后 Swift 的 `amai-mcp` 立即不可用 |
| C3 | 用户删除后的 WAL 截断会被 `amai-mcp` 的读事务挡住，只能重试 | AmaiStore/AmaiDatabase+Lifecycle.swift:154-164 | 共享数据库的副作用 |
| C4 | `amai-mcp` 与 App 共享 `config.json`（开关、记忆目录、记忆模型） | AmaiMCPServer.swift:52-57、337、369、388 | 共享文件 |
| C5 | `amai-mcp` 与 App 共享钥匙串条目 | AmaiMCPServer.swift:341；KeychainStore.swift:16 | 共享凭据 |
| C6 | 路径约定硬编码：`AmaiPaths.standard()` = 当前用户的 Application Support | AmaiCore/AmaiPaths.swift:12-20；main.swift:24、37 | 隐式发现 |
| C7 | UI 闭包直接绑定 `AmaiDatabase` 实例，以 `.owner` 读写 | MemoryManagementEnvironment.swift:90-178；PeopleEnvironment.swift:96-124；ObservationBrowserModel.swift:50-62 | 同进程调用 |
| C8 | 图像以 `CGImage` 交付 | AmaiStore/ImageModels.swift:87 | 进程内对象 |
| C9 | 导出由 UI 进程把文件写到用户选的本机目录 | MemoryManagementEnvironment.swift:146-155 | 同机文件 |
| C10 | 助手检索索引在设备侧，靠全量读主数据库同步，命中后逐条回读 | DatabaseMemorySource.swift:77-125、206-240 | 同进程 / 低延迟假设 |
| C11 | 助手与 MCP 为了按需分类，在自己的进程里以 `.owner` 读候选 | DatabaseMemorySource.swift:93-101、115-117、250-251、290；AmaiMCPServer.swift:291；+Database.swift:174-198 | 进程内的信任边界 |
| C12 | 按需分类有三个各自独立的 `PrivacyClassificationService` 实例（记忆生成、助手、每个 `amai-mcp` 进程），并发写同一个库的等级 | AppModel.swift:400、896；AmaiMCPServer.swift:335 | 共享数据库的并发写 |
| C13 | "能否做重活"读本机电源档位与本进程的 `InferenceGate.shared` | AppModel.swift:236-243 | 共享进程状态 |
| C14 | `ingestedUntil` 返回 `Date()` | AppModel.swift:411-416 | 采集与调度同进程的假设 |
| C15 | 删除时间段的编排同时操作原始缓冲、内存里的识别结果、图像队列、主数据库、调度器 | AppModel.swift:1179-1202 | 跨侧事务 |
| C16 | 记忆生成（Claude 订阅）依赖 App bundle 里的 relay 可执行文件、本机 Unix 套接字、本机已登录的 `claude` CLI | MemoryGenerationEngine.swift:37-57；InternalMCPEndpoint.swift:31-51 | 本机进程拓扑 |
| C17 | ChatGPT 订阅的令牌轮换，只能有一个持有进程 | AmaiPrivacy/MemoryEngineClassifier.swift:11、52-53；AmaiMCPServer.swift:340 | 凭据独占 |
| C18 | 本地模型权重在进程内共享（记忆生成与助手同标签时一份权重），向量模型同理 | MemoryGenerationEngine.swift:14、50；AssistantController.swift:177-191 | 共享进程状态 |
| C19 | 授权"配置为源、启动时同步进数据库" | AppModel.swift:837-861、935-942 | 两处状态，单进程下靠启动同步保持一致 |
| C20 | `MemoryMigrationLedger` 经 package 级的 `databaseWriter` 直接读写主数据库的三张表，绕过带访问主体的公开接口 | AmaiStore/AmaiDatabase.swift:36-37；AmaiMemoryMigration/MemoryMigrationLedger.swift:48-50 | 绕过存储接口 |
| C21 | `AppModel` 每 2 s 轮询采集状态、每 10–30 s 读游标与统计 | AppModel.swift:1560-1571 | 同进程廉价轮询的假设 |
| C22 | `InstallationState.detect` 在 App 启动路径上打开并迁移主数据库 | AmaiUpgrade/InstallationState.swift:92-94 | Client 启动即拥有 schema |
| C23 | 时区取进程的 `TimeZone.current`（活动的"天"、导出的分日、MCP 的 `today`） | DatabaseMemorySource.swift:61；MemoryManagementEnvironment.swift:91；AmaiMCPServer+Database.swift:326 | Host 与 Client 时区不同时"哪一天"会不一致（【推测】） |

---

## 8. Markdown 导出

【已验证】

- **实现**：`MemoryExporter`（AmaiMemoryMigration/MemoryExporter.swift，648 行）。以 `.owner` 读全部有效记忆、活动（空闲与隐私跳过的不写）、笔记，写 `general.md`、`work.md`、`goals.md`、`social.md`、`health.md`、`finance.md`、`daily/yyyy-MM-dd.md`（类注释 53-67）。渲染复用旧模块的格式代码：`Consolidator.digestBlock` / `digestHeading` / `memoryBlock`（MemoryExporter.swift:545-547；MemoryMigrationDocument.swift:65-88）、`SystemBlock`、`TimelineBlock`、`MemoryItems`、`MemorySchema`。
- **触发**：
  1. 定时：App 启动后立即一轮，之后每 600 s（AppModel.swift:1247-1267），目标是 `memory.root`（默认 `~/.amai/memory`）。
  2. 手动：主窗口"更多 → 导出 Markdown / JSON"，用户选目录（MemoryManagementComponents.swift:254 → MemoryManagementEnvironment.swift:146-155）；`reservedExportDirectories: [memoryRoot]` 用来不让手动导出选中记忆目录（AppModel.swift:1273）。
  3. 升级迁移的第 8 步，以及被中断后的补做（`UpgradeController.finishInterruptedUpgrade`，Amai/UpgradeController.swift:224-232）。
- **冲突处理**：写入前比对目标文件与上次导出的哈希（存在**主数据库**的 `export_file` 表，经 `MemoryMigrationLedger`）。被外部改过（`modifiedExternally`）、不是导出生成的（`notCreatedByExport`）、读不出（`unreadable`）都不覆盖，把本次内容放到 `<目录>/.conflicts/<相对路径>`；用户同意替换（`run(replacing:)`）时先把用户版本另存为 `.conflicts/<文件名>.user-<时间>.md` 再写（类注释 62-67；`ExportReport` 9-47）。定时导出只记日志（数量），不向用户提示冲突（AppModel.swift:1258-1260）。
- **版式依赖台账**：导入来的笔记按 `import_file.layout` 放回原位置（MemoryMigrationLedger.swift:7-11）。台账不可重建，在主数据库里。
- **语言**：每轮现取记忆语言（AppModel.swift:1255）。
- **JSON 导出**：`MemoryJSONExporter`（格式名 `amai-memory-export` v1，不含感知数据原文，不覆盖已有文件）。

**归属（【推测】）**：导出的输入全在 Host（主数据库 + 台账 + 哈希表），输出是"用户想在哪台机器的文件系统里看到的目录"。两种可行形态：(a) Host 渲染并写到 Host 上的目录；(b) Host 渲染成文件集合，由 Client 落盘并做冲突检测。今天的冲突检测把"上次写了什么"记在主数据库里并假设只有一个导出目标——多个 Client 各自落盘时，`export_file` 需要按目标（设备 + 目录）分开记。另外 `scanMemoryUpdate`（AppModel.swift:1518-1533）靠枚举本机记忆目录的 mtime 显示"上次导出时间"，这也假设导出目录在本机。

---

## 9. AmaiUpgrade：机制与可借鉴的流程

【已验证：InstallationState、UpgradeJournal、UpgradeFiles 全文，UpgradeRollback 前 70 行，UpgradeMigration 的结构与文档注释；`perform()`（482-735）的正文没有逐行读，标【注释】的来自它的文档注释】

- **状态判定**（AmaiUpgrade/InstallationState.swift:70-106）：只看两件事——主数据库里的真相标记、磁盘上有没有旧数据（记忆目录里的 `.md` 数、`extracted/*/segments.json` 的天数）。四种状态：`fresh`、`needsMigration`、`current(since:)`、`databaseUnusable`。"库存在但打不开"单独成状态，既不当全新也不迁移（:85）。
- **八步**【注释，UpgradeMigration.swift:11-21】：preflight → backup → rehearsal → importing → verifying → reconciling → committing（**提交点**：写真相标记）→ exporting。
- **日志先行**（UpgradeJournal.swift）：`upgrade-journal.json`，每步**开始前**原子写（:79-88；`begin`，UpgradeMigration.swift:445-446）；记录 `phase`（running / rollingBack / rolledBack / committed / completed）、`databaseExisted`、`storeDirectoryExisted`、`snapshotTaken`、备份与归档目录名、时区、摘要、诊断。日志读不懂时抛错而不是当作"没迁移过"（:66-76）。日志里没有任何内容，只有步骤、数量、文件名。
- **备份**【注释】：配置副本、已有主数据库的 `VACUUM INTO` 快照、记忆目录与 `extracted/` 的逐文件 SHA-256 清单（`UpgradeManifest`，UpgradeJournal.swift:107-125）、记忆目录的归档 `.archive/pre-sqlite-<时间>/`。
- **演练**【注释】：先在全新的临时库里导入 + 往返校验（`MemoryMigrationVerifier`，导入再导出、逐项比对）；有任何"丢失或改变"类差异就停，正式库不动。正式导入的数量必须与演练一致。
- **源未被改动的证明**：切换前重算清单，与备份时的不一致即 `sourceChanged`（UpgradeMigration.swift:785 `requireSourcesUnchanged`）。
- **回滚**（UpgradeRollback.swift:38-70）：只需要恢复主数据库（迁移对其他源只读）。原来有库 → 换回快照（且只在已经开始写正式库之后才需要，`databaseMayBeModified`，UpgradeJournal.swift:95-99）；原来没有库 → 删掉迁移建的库与空目录。拒绝回滚带真相标记的库（`markerPresent`，:28-29）。每一步可重复执行，回滚被打断后下次从头再做。
- **提交点之后只前滚**：导出没做完记 `exportPending`，下次启动由 `recoverInterrupted` 补（UpgradeMigration.swift:269、310）。
- **恢复入口**：App 启动时在 `InstallationState.detect` **之前**看 `lastRun`（AppModel.swift:210）；升级窗口开始迁移前 `recoverInterrupted`（UpgradeController.swift:113）；正常启动的第一次导出前再调一次（AppModel.swift:1251）。
- **故障注入点**：`HookPoint`（before / after 每一步、每次导入写、标记写入后、回滚的四个阶段）+ `SimulatedCrash`（UpgradeMigration.swift:206-220）。
- **磁盘空间预检**：按卷分摊，记忆目录 ×3 + 主数据库 ×2 + 200 MB 余量（UpgradeFiles.swift:133-174）。
- **不归迁移管的文件**：列给用户确认，不迁入也不改动（`unmanagedFiles`；符号链接单独识别，UpgradeFiles.swift:36-52）。
- **不自动删旧数据**：`UpgradeRemnants` 列出占用，用户确认后删（AppModel.swift:1207-1218）。
- **迁移后的业务对齐**：把记忆生成的游标对齐到导入的旧时间线末尾，避免重复处理（`alignGenerationCursors`，UpgradeMigration.swift:227-237）；迁移成功后先关闭记忆生成，等用户重新确认发送范围（UpgradeController.swift:104-106；VerifyRun.swift:71）。
- **等待迁移期间不改旧版能读的东西**：`config.json` 不重写（AppModel.swift:195-196、223）。

**对 Swift→Go 迁移可复用的流程经验（【推测】）**：
1. 用数据里的一个标记而不是版本号判定"这份数据归谁管"；"打不开"单独处理。
2. 新旧存储之间设唯一的提交点；提交点之前只动新库 + 新增归档，旧数据只读，所以回滚只是"丢掉新库"。Swift SQLite → Go Host 的存储同样可以做到"旧库只读"。
3. 先演练再正式；演练与正式的数量必须一致；往返校验（导入后再导出、与源比对）作为不丢数据的证明。Go 侧需要一个等价的"从 Go 存储导出回可比对形式"的校验器。
4. 日志先行 + 每步幂等 + 注入式中断测试。
5. 源文件哈希清单证明迁移期间源没变。
6. 迁移后对齐游标、重新确认授权边界（这次同样会有：数据离开设备去 Host，发送范围变了）。
7. 诊断信息零内容。
8. 旧 Client 与新 Host 并存期的降级语义要事先写清（docs/release.md"降级回 0.2.1"一节是先例：降级期间的改动不会再导入）。

不可照搬之处：这次迁移是单机、单进程、应用已停止采集的前提下做的；Host–Client 迁移要处理"设备上还有没上传的缓冲""多台设备先后升级""图像 blobs 的传输与校验（现在的清单只覆盖记忆目录与 `extracted/`）"。

---

## 10. 更新与分发

【已验证】

- **检查**：`UpdateController.start()`（Amai/UpdateController.swift:33-43）启动后 15 s、之后每 6 h 请求 `https://api.github.com/repos/Penrose0v0/Amai/releases/latest`（AmaiCore/AppUpdate.swift:10），只带 `Accept` 头（:47-48）；`AppUpdate.isNewer` 比版本。失败静默。
- **安装**：`AppModel.installUpdate`（AppModel.swift:591-620）。判定是否 Homebrew 安装（`AppUpdate.brewPath` + `isHomebrewInstall`，UpdateController.swift:60-65）；是 → 确认框 → `stopServices()` → 起独立的 `/bin/sh` 跑 `brew upgrade --cask amai`，输出与退出码写到 `$TMPDIR/amai-update/`，结束后 `open` App（AppUpdate.swift:64-69；UpdateController.swift:68-90）→ 退出。否 → 打开 Releases 页面。重启后 `readPreviousUpgrade` 读结果（93-109）。
- **打包**：`scripts/bundle.sh`：`swift build` → 组装 `.app`，复制 `Amai`、`amai-mcp`、`amai-agent-relay`（:58-62）、`Info.plist`、图标、各语言 `.lproj`、SwiftPM 资源 bundle、`mlx.metallib`（:108）、Swift 运行库（:112-118）、修 rpath（:120-127）→ 由内到外签名（:155-160）。
- **签名**：身份优先级 `AMAI_SIGN_IDENTITY` → "Apple Development: …" → 自建开发证书 → ad-hoc（bundle.sh:132-151）。**脚本里没有 entitlements、没有 hardened runtime 选项**（grep `entitlements|options runtime|hardened` 无命中）。
- **公证**：没有（docs/release.md"签名与公证"；cask 模板的 `postflight_steps` 用 `xattr -dr com.apple.quarantine` 去隔离属性，packaging/homebrew/amai.rb.template:15-21）。
- **发布**：`scripts/release.sh` 要求工作区干净 → `bundle.sh release` → `verify-bundle.sh` → `ditto` 打 zip → 算 sha256 → 生成 `dist/amai.rb` 与发布说明 → **只打印**发布命令（tag、`gh release create`、复制 cask 到 `Penrose0v0/homebrew-tap`），不执行（release.sh:22、37、52、58-60、103-112）。
- **cask**：`depends_on arch: :arm64`、`macos: :sequoia`；`uninstall quit: "com.amai.app"`；`zap` 会把 `~/Library/Application Support/Amai`（含主数据库）移到废纸篓（amai.rb.template:10-36）。
- 版本号唯一来源 `Resources/Info.plist`；`amai-mcp` 从 `Bundle.main` 读同一个版本（AmaiMCPServer.swift:21）。

对 Host–Client 的含义（【推测】）：今天"一个 cask = 一个 App bundle = 三个可执行文件 + 同一版本号 + 同一份 schema"。Go Host 需要另一条分发与更新通道，以及 Host/Client 的版本兼容协商——今天完全没有协议版本的概念（`amai-mcp` 靠"schema 迁移集合完全相等"当版本检查，C2）。

---

## 11. AmaiMemory 模块：运行时用到的与不用的

方法：列出 `AmaiMemory` 的全部 public 顶层类型，逐个在运行时模块（Amai、AmaiAssistant、AmaiMCP、AmaiMemoryUI、AmaiMemoryMigration、AmaiUpgrade、AmaiMemoryAgent）里 grep，排除预览 / 检查工具文件。【已验证】

**运行时在用**

| 符号 | 文件 | 谁在用 |
|---|---|---|
| `MemoryIndex`（`syncRecords`、`search`、`embedPending`、`refresh`） | MemoryIndex.swift、MemoryHybridSearch.swift | 助手的检索索引（DatabaseMemorySource.swift:119、156、178）；`amai-mcp` 的 Markdown 来源（AmaiMCPServer.swift:395） |
| `MemoryIndexDatabase` | MemoryIndexDatabase.swift | AppModel.swift:187、376；AmaiMCPServer.swift:395（内存库） |
| `MemorySearchOptions`、内部的 `MemoryChunker`、`MemoryTerms` | MemoryHybridSearch.swift、MemorySearchText.swift | DatabaseMemorySource.swift:170；MemoryIndex 内部 |
| `MemoryAPI`、`MemoryAccess`、`MemoryAPIError`、`MemorySearchResult`、`DayTimeline`、`TimelineEntry` | MemoryAPI.swift | `amai-mcp` 的 Markdown 来源（AmaiMCPServer.swift:192-209、397）；助手在预览里的来源（AssistantController.swift:149）；`DayTimeline` / `TimelineEntry` 被 `DatabaseMemorySource.timeline` 当返回类型（:257-269）；`MemoryAPI.maxSearchLimit` 被当常量用（DatabaseMemorySource.swift:171；MemoryRecall.swift:44；AmaiMCPServer.swift:115） |
| `MCPConfiguration` | MemoryAPI.swift:19 | ConfigStore.swift:17；AmaiMCPServer.swift:54 |
| `MemoryCategory`、`MemoryConfiguration`、`MemoryDirectory` | MemoryDirectory.swift | 到处（配置、分类枚举、daily 文件名与日期换算） |
| `MemorySchema`、`MemoryItems` / `MemoryItem`、`SystemBlock`、`TimelineBlock`、`MarkdownSections` | 同名文件 | 导入 / 导出 / 往返校验（AmaiMemoryMigration）；`TimelineBlock.lowConfidenceThreshold` 被助手与 MCP 当常量用（DatabaseMemorySource.swift:264；AmaiMCPServer+Database.swift:282） |
| `SchemaMigration` | SchemaMigration.swift | 升级预检把旧布局迁到 Schema v1（AmaiMemoryMigration ×3、AmaiUpgrade ×1） |
| `Consolidator` 的**静态格式定义**：`memoryBlock`、`digestBlock`、`digestHeading`、`allDigestHeadings` | Consolidator.swift | MemoryExporter.swift:545-547；MemoryMigrationDocument.swift:65-88 |

**App 运行时不调用（只剩开发工具 / 评测，或完全无引用）**

| 符号 | 说明 |
|---|---|
| `Consolidator` 的整理逻辑（含 :230 的循环）、`MemoryLanguageModel`、`OutputSchema`、`CategoryConsolidation.swift`、`ConsolidationPrompts.swift` | 运行时模块里无调用；`AmaiMemoryAgent` 只在注释里引用出处（MemoryPolicy.swift:20-23、109、174；MemoryText.swift:55-78） |
| `MemorySync`、`SegmentSource`（旧的"抽取结果 → daily 时间线"同步） | 运行时无引用 |
| `MemoryStore`（Markdown 写入） | 运行时无引用 |
| `SnapshotStore` | 运行时无引用 |
| `EvidenceLedger`、`EvidenceEntry` | 运行时只有注释引用 |
| `MemoryLibrary`、`MemoryDocument`、`CategoryMemory`、`MemorySectionView`、`MemoryEntryView`、`MemoryHit`、`MemoryChunkHit` | 运行时模块里没有按名字引用；其中 `MemoryLibrary` 等是 `MemoryAPI` 的内部依赖，所以随 Markdown 来源间接存活 |

注意两点：
1. `Package.swift:8` 说"AmaiMemory 里的旧整理只被开发用的评测工具链接"——准确地说是**只被它们调用**；`AmaiMemory` 整个 target 被 App 链接（Package.swift 的 `Amai` 依赖里有它），旧整理的代码编译进了 App 的二进制。
2. `Amai/ConsolidationModel.swift`、类型名 `ConsolidationModelConfiguration`、配置键 `consolidationModel`、`extraction` 都是旧架构的名字，现在表示"记忆模型"（AppModel.swift:46-48；ConfigStore.swift:83-85）。Go 侧重新定模式时可以改名，但要读旧文件。

---

## 12. 多语言

【已验证】

- **界面语言**（三种：zh-Hans / en / ja + 跟随系统；`AppModel.InterfaceLanguage`，AppModel.swift:966-977）
  - 存储：本应用偏好域的 `AppleLanguages`（998-1020），与系统"按 App 设置语言"是同一个设置。
  - 即时切换：`InterfaceLanguageBundle`（Amai/InterfaceLanguageBundle.swift）用 `object_setClass` 把 `Bundle.main` 换成子类（:17-19），转发三个查找入口，其中一个是**非公开**的 `_localizedStringForKey:value:table:localizations:`（:46-60，注释说明失效时退回"重启才生效"）。`InterfaceLanguageState`（:68-88）可观察，`followsInterfaceLanguage()` 给每个界面入口套 `.environment(\.locale)` + `.id(localization)` 重建视图（:91-103）。
  - 文案来源：`Resources/Localizable.xcstrings`（String Catalog，源语言简体中文）。`scripts/localize.sh` 用 `-emit-localized-strings` 构建并只收集 `Amai|AmaiMemoryUI|AmaiMemory|AmaiCloud|AmaiExtraction|AmaiInference|AmaiPerception` 这几个模块的字符串（localize.sh:29-37）。`bundle.sh` 把它编译成 `.lproj` 放进主 bundle（:71-76）。
  - **`AmaiStore`、`AmaiAssistant`、`AmaiMemoryAgent`、`AmaiPrivacy`、`AmaiUpgrade`、`AmaiMemoryMigration` 不在收集范围**。含义：这些模块目前不产出本地化的用户可见字符串，错误由 App / UI 层按类型翻译（例如 Amai/UpgradeController.swift:175-199、ConfigStore.swift:195-224）。这对 Host 化是好的先例：Host 返回错误类型，Client 负责文案。反例：`AppModel.identifyPeople()` 与 `PeopleEnvironment.identify` 直接返回本地化字符串（AppModel.swift:866-880）。
- **记忆语言**（`MemoryLanguage`，AmaiCore/MemoryLanguage.swift:6-46）
  - 三种取值；首次启动按系统首选语言定一次（:24-26；AppModel.swift:199-201），之后存在 `config.json` 的 `memory.language`。
  - 切换：`AppModel.setMemoryLanguage`（1028-1041）只改配置；对之后生成的活动 / 记忆与下一次 Markdown 导出生效，已写入的不变。
  - 使用方：记忆生成调度器每次取（AppModel.swift:407）；导出每轮取（1255）；助手用它定回答语言的英文名（AssistantController.swift:91-97，注意助手实际按用户消息的语言回答，这只是兜底，ContextBuilder.swift 的 system 提示）；升级迁移（UpgradeController.swift:57-61）。
  - 归属：Host 侧（它决定写进主数据库的内容用什么语言）。界面语言是设备侧。两者独立。
- 另有硬编码的多语言规则：`MemoryRecall.sameDayWords`（MemoryRecall.swift:72）、`DateMentions`（中英日日期规则）、`MemoryOrganizer.knownSections`（按三种语言的小节名识别，architecture.md §2.4）。

---

## 13. 文档与代码不一致、遗留路径、潜在问题

| # | 问题 | 证据 | 性质 |
|---|---|---|---|
| D1 | "App / AppModel 不含业务逻辑" | Package.swift:181；architecture.md §2.4 末；AppModel.swift:24 ↔ §1.4 的清单 | 文档不实 |
| D2 | `AmaiMCPServer` 的类注释写"只读，不联网""检索用本进程内存中的 `MemoryIndex`，从 Markdown 原文增量构建" | AmaiMCPServer.swift:16-17 ↔ 同文件 328-365（写库、调云端模型）与 +Database.swift（读主数据库） | 注释过期（docs/mcp.md:21、38-43 是对的） |
| D3 | `Package.swift:246` 把 `AmaiMCP` 描述成"把 MemoryAPI 暴露为 MCP Tools"；`ConfigStore.swift:16` 说 `mcp` 段是"可读分区" | 数据库来源下 `mcp.categories` 不起作用（docs/mcp.md:84） | 注释过期 |
| D4 | ADR-0008 的"只读、不联网、不读 App 的数据库、两个进程之间没有锁竞争"已被后续实现推翻，ADR 正文没有标注被取代的部分 | docs/decisions/0008-…md:20、25 ↔ §5 | ADR 未更新 |
| D5 | architecture.md §4 把 `index/` 描述为"可重建的索引与本地状态"，其中的 `assistant.sqlite` 是对话记录，不可重建；`AmaiPaths.index` 的注释是"记忆派生索引，可删除重建" | architecture.md:326；AmaiCore/AmaiPaths.swift:29-30；ChatSessionStore.swift | 目录语义混放；按"可重建"清理会丢对话记录 |
| D6 | `amai-mcp` 的记忆来源在进程启动时定死 | main.swift:42；AmaiMCPServer.swift:26 | 潜在问题（§5） |
| D7 | 检索索引 `assistant-recall.sqlite` 存正文（含未分类候选），删除后不即时清除，无 `secure_delete` | §4.3 | 潜在隐私问题，待判断 |
| D8 | `eraseEverything` 不清 `assistant.sqlite`（对话里可能引用被删时段的内容）与检索索引 | AppModel.swift:1179-1202 | 设计如此还是遗漏，未确认 |
| D9 | 定时导出发现冲突只写日志，不提示用户 | AppModel.swift:1258-1260 | 行为与 `ExportReport.conflicts` 的注释"调用方据此提示用户"不完全一致（手动导出会提示） |
| D10 | `AppModel.init` 的顺序里导出循环早于助手与调度器；architecture.md §2.8 的表只说"先于第一次 Markdown 导出写标记"，这一点代码满足（226 在 335 之前） | — | 一致，仅记录 |
| D11 | 预览 / 检查 / 截图工具编译进正式 App：`PreviewDatabaseSeed.swift`(1835 行)、`MainWindowTour.swift`(745)、`MemoryPreviewTour.swift`(274)、`AssistantCheck.swift`(228)、`AssistantAccessCheck.swift`(412)、`VerifyRun.swift`；`AppModel.init` 里有约 40 行命令行参数分支（454-493） | Sources/Amai；Package.swift 的 `Amai` target 没有 exclude | 约 3500 行开发代码在装配根里，占 `Sources/Amai` 近三成 |
| D12 | 旧名称大量保留：`consolidationModel`、`extraction.modelTag`、`ConsolidationModelFactory`、`observations.enabled/source`（解码时强制覆盖） | ConfigStore.swift:55-57、83-85 | 遗留 |
| D13 | 设置视图直接操作钥匙串 | MemoryModelSections.swift:363-381；AssistantSettingsView.swift:84-88 | 绕过装配根 |
| D14 | `stopServices()` 不取消保留期限任务与轮询任务 | AppModel.swift:573-587 | 无实际影响（随即退出） |
| D15 | 记忆生成是否能跑隐含依赖采集器启动过（电源监测在采集 `start()` 里） | §2 末 | 隐式依赖 |
| D16 | `ObservationBrowserEnvironment` 的默认 `erase` 只删主数据库（ObservationBrowserModel.swift:59）；完整的跨存储删除靠 AppModel 覆盖（AppModel.swift:1226-1229）。任何不经 AppModel 构造的调用方得到的是不完整的删除 | — | 易错的默认实现 |
| D17 | docs/release.md 说 `verify-bundle.sh` 检查"列出五个工具"；数据库来源下是六个 | release.md"verify-bundle.sh 检查的内容" ↔ AmaiMCPServer+Database.swift:43-45 | 不算错（校验用临时配置、无主数据库，走 Markdown 来源），但容易误读 |
| D18 | AGENTS.md §2.1 说音频"尚未实现"；本次范围内没有任何音频相关的装配代码 | AppModel.swift 全文 | 一致 |

---

## 14. 没能确认的事项

1. `UpgradeMigration.perform()`（UpgradeMigration.swift:482-735）与 `MemoryImporter` / `MemoryMigrationVerifier` / `MemoryExporter.run` 的正文没有逐行读；§9 里的八步细节来自它们的文档注释与结构，标了【注释】。
2. `PrivacyClassificationService` 只核对了授权检查与写回的调用点（:107、127、196、225、255），没有读完整的并发与去重逻辑；三个实例并发分类同一批内容时是否会重复调用模型，未确认。
3. 存储层模型类型（`MemoryRecord`、`ObservationDetail` 等）是否 `Codable`、能否直接当线上协议，未核对（属于 `AmaiStore` 的审计范围）。
4. `LiveContextReader` / `AccessibilityReader` 的具体超时数值来自 architecture.md，没有逐行核对实现。
5. `scripts/verify-bundle.sh`、`verify-instance.sh`、`setup-dev-cert.sh`、`build-mlx-metallib.sh` 只看了文档描述与 bundle / release 两个脚本的关键行。
6. 记忆页与屏幕记录页"没有后台刷新"是由没有找到轮询代码推出的，没有逐个视图模型读完。
7. 没有运行任何东西：所有"会发生什么"的判断都来自读代码。
