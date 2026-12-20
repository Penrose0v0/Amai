# Amai Host–Client 契约（`amai.v1`）

Protobuf 是 Host 与各 Client 之间唯一的契约（ADR-0019，[host-client-architecture.md](../docs/host-client-architecture.md) §5.3、§6.1）。
Host 用 connect-go 提供服务：同一个 handler 同时支持 Connect、gRPC、gRPC-Web。图像走独立的 HTTP 端点。

生成：`buf lint && buf generate`（工具在 `$HOME/go/bin`）。Go 代码生成到 `src/hub/gen/amai/v1`。

- 测试控制服务（`testcontrol.proto`）：`buf generate --template src/proto/buf.gen.testcontrol.yaml`，Go 代码生成到 `src/hub/internal/testcontrol/gen`
  （go_package 在模板里改写），只被带构建标签 `amai_testcontrol` 的代码导入；`src/proto/buf.gen.yaml` 不生成它。
- Swift：`./scripts/generate-swift-protos.sh`。正式契约生成到 target `AmaiProtocol`（`src/node/macos/Sources/AmaiProtocol/Generated`），测试控制服务生成到
  `src/node/macos/Sources/AmaiBenchmark/SUT/Generated`。插件 `protoc-gen-swift` 从 `src/node/macos/Package.swift` 锁定的 `apple/swift-protobuf` 构建（`go install` 装不了它），
  生成代码与运行库版本一致。生成的文件提交进仓库，不手改。

**Swift 一侧为什么用生成代码（2026-12-15）。** 阶段 1 的摄入消息是手写的编解码（`AmaiSealing/ProtobufWire.swift`，与 Go 交叉核对过），
当时只有一族消息、只有编码一个方向。Benchmark 的 Host 驱动要解码约 40 种消息（感知数据、概览、活动、记忆、人物、证据、授权、统计），
阶段 4 的 macOS Client 要用全部约 70 个 RPC 的请求与响应：手写的工作量与出错面随消息数线性增长，而且每改一次契约都要同步改手写代码。
生成代码由 `buf` 从同一份 `.proto` 产出，与 Go 一侧同源；代价是一个依赖（swift-protobuf，Apple 维护，只有运行库，无传递依赖）和约
1.8 万行生成代码（`AmaiProtocol` 的 debug 编译约 40 秒）。`AmaiSealing` 的手写编解码暂不替换（线格式相同，已有交叉核对的参照字节），
阶段 4 接入 Client 时再决定是否统一。

## 服务清单

| 文件 | 服务 | 调用方 | 方法 |
|---|---|---|---|
| `session.proto` | `SessionService` | 所有 Client | `Hello`、`Pair`、`CreateChallenge`、`Login` |
| `ingest.proto` | `IngestService` | 采集端 | `Submit`、`GetStreamState`（图像另走 `PUT /v1/blobs/{sha256}`） |
| `observation.proto` | `ObservationService` | 界面 | `SearchObservations`、`GetObservation`、`ListFrames`、`GetLatestObservationTime`、`SetBlockPrivacy`、`SetContextPrivacy`、`SetObservationPrivacy`、`PreviewErase`、`EraseRange` |
| `activity.proto` | `ActivityService` | 界面 | `ListDayActivities`、`GetActivity`、`SearchActivities`、`SaveActivity`、`DeleteActivity`、`SetActivityPrivacy` |
| `memory.proto` | `MemoryService` | 界面 | `SearchMemories`、`GetMemory`、`CreateMemory`、`UpdateMemory`、`ConfirmMemory`、`RetireMemory`、`DeleteMemory`、`SetMemoryPrivacy`、`ListMemoryRevisions`、`ListMergedMemories` |
| `note.proto` | `NoteService` | 界面 | `ListNotes`、`CreateNote`、`UpdateNote`、`DeleteNote`、`SetNotePrivacy` |
| `evidence.proto` | `EvidenceService` | 界面 | `ListEvidence`、`DescribeEvidence` |
| `people.proto` | `PeopleService` | 界面 | 读 10 个、写 9 个、`IdentifyPeople` |
| `privacy.proto` | `PrivacyService` | 界面 | `ListGrants`、`SetGrant`、`RemoveGrant`、`GetStatistics`、`GetRetention`、`SetRetention`、`SyncAssistantGrants`（整体替换助手的授权） |
| `settings.proto` | `SettingsService` | 界面 | `GetSettings`、`UpdateSettings`、`ListSecrets`、`SetSecret`、`DeleteSecret` |
| `model_accounts.proto` | `ModelAccountService` | 界面（设置页） | `GetChatGPTAccount`、`SignInChatGPT`（服务端流；回调监听在 Host 所在机器的 127.0.0.1，只在 Client 与 Host 同机时可用）、`SignOutChatGPT`、`ListChatGPTModels`、`MarkChatGPTWelcomed`、`DetectClaudeCode`、`TestModelConnection`、`DescribeMemoryEngine` |
| `status.proto` | `StatusService` | 界面 | `GetStatus`（记忆生成含引擎可用性与运行计数）、`ListChanges`、`WatchChanges`（服务端流） |
| `export.proto` | `ExportService` | 界面 | `ExportMarkdown`（服务端流）、`ConfirmMarkdownExport`、`ExportJSON`（服务端流） |
| `assistant.proto` | `AssistantService` | 带助手的 Client | `PrepareTurn`、`Ask`（服务端流；可重新生成）、`ListAssistantSessions`、`GetAssistantTranscript`、`DeleteAssistantSession`、`DeleteAssistantMessage` |
| `testcontrol.proto` | `TestControlService` | 只有 amai-bench 的 Host 驱动 | **只在测试构建里存在**（构建标签 `amai_testcontrol`）：结构化概览、以系统 / 导入身份摆放、计数与字节、资源读数，以及记忆生成、助手问答与隐私分类的测试入口（按显式起止时间运行、工具调用的转录、E11 的批处理驱动）。见 `docs/benchmark.md` §7.4 |
| `records.proto` | — | — | 共用的记录类型：`ActivityRecord`、`MemoryRecord`、`PersonRecord`、`EvidenceLink`、`EvidenceTarget`、`Disclosure`、`MatchMode` 等 |

图像：`GET /v1/observations/{id}/image?max_height=<像素>`，返回已按访问主体遮挡、缩放后的图像字节；
响应头 `X-Amai-Masked-Regions` 是涂黑的区域数。没有图像、无权读取、已过期一律 404；只有 owner 的 404 带原因
（`X-Amai-Image-Unavailable`：none、withheld、expired、fileMissing、unreadable；`X-Amai-Image-Denied`），界面据此区分"没有保存""已过期""损坏"。

## 与 Swift 界面闭包的对照

界面今天经闭包直接调用 `AmaiDatabase`（审计 audit-app-assistant-mcp.md §3.1）。阶段 4 把每个闭包换成下表的 RPC。

### `MemoryManagementEnvironment`

| 闭包 | RPC |
|---|---|
| `searchMemories(MemoryQuery)` | `MemoryService.SearchMemories` |
| `memory(id)` | `MemoryService.GetMemory` |
| `createMemory(MemoryWrite)` | `MemoryService.CreateMemory` |
| `updateMemory(id, MemoryChange)` | `MemoryService.UpdateMemory` |
| `confirmMemory(id)` | `MemoryService.ConfirmMemory` |
| `retireMemory(id)` | `MemoryService.RetireMemory` |
| `deleteMemory(id)` | `MemoryService.DeleteMemory` |
| `setMemoryPrivacy(id, level)` | `MemoryService.SetMemoryPrivacy` |
| `memoryRevisions(id)` | `MemoryService.ListMemoryRevisions` |
| `mergedMemories(id)` | `MemoryService.ListMergedMemories` |
| `activities(day)` | `ActivityService.ListDayActivities` |
| `activity(id)` | `ActivityService.GetActivity` |
| `saveActivity(ActivityWrite)` | `ActivityService.SaveActivity` |
| `deleteActivity(id)` | `ActivityService.DeleteActivity` |
| `setActivityPrivacy(id, level)` | `ActivityService.SetActivityPrivacy` |
| `searchActivities(keywords)` | `ActivityService.SearchActivities` |
| `notes(scope)` | `NoteService.ListNotes` |
| `createNote(scope, body, level)` | `NoteService.CreateNote` |
| `updateNote(id, body)` | `NoteService.UpdateNote` |
| `deleteNote(id)` | `NoteService.DeleteNote` |
| `setNotePrivacy(id, level)` | `NoteService.SetNotePrivacy` |
| `evidence(DerivedRef)` | `EvidenceService.ListEvidence` |
| `describeEvidence(EvidenceTarget)` | `EvidenceService.DescribeEvidence`（批量） |
| `openEvidence` | 不经 Host（Client 内部跳转） |
| `exportMarkdown(directory, replacing)` | `ExportService.ExportMarkdown` + Client 落盘与冲突处理 + `ConfirmMarkdownExport` |
| `exportJSON(directory)` | `ExportService.ExportJSON` + Client 落盘 |
| `reservedExportDirectories`、`now`、`isPreview` | 不经 Host（Client 本地） |
| `frames(from, to, limit)` | `ObservationService.ListFrames` |
| `image(observationId, maxHeight)` | `GET /v1/observations/{id}/image` |
| `latestObservation(from, to)` | `ObservationService.GetLatestObservationTime` |
| `recordingStatus()` | `StatusService.GetStatus`（`memory_generation`）+ Client 本机的采集状态 |
| 删除后的 `cleaningUpAfterDeletion`（助手检索索引） | Host 内部（检索索引在 Host） |

### `PeopleEnvironment`

| 闭包 | RPC |
|---|---|
| `overview()` | `PeopleService.ListPeopleOverview` |
| `person(id)` | `PeopleService.GetPerson` |
| `memories(personId)` | `PeopleService.ListPersonMemories` |
| `linkedPeople(memoryIds)` | `PeopleService.ListLinkedPeople` |
| `links()` | `PeopleService.ListPersonLinks` |
| `sources(personId)` | `PeopleService.ListPersonSources` |
| `revisions(personId)` | `PeopleService.ListPersonRevisions` |
| `search(keywords)` | `PeopleService.SearchPeople` |
| `merges(statuses, involving)` | `PeopleService.ListPersonMerges` |
| `mergedProfiles(personId)` | `PeopleService.ListMergedProfiles` |
| `create(PersonWrite, memories)` | `PeopleService.CreatePerson` |
| `update(id, PersonChange)` | `PeopleService.UpdatePerson` |
| `delete(id)` | `PeopleService.DeletePerson` |
| `setPrivacy(id, level)` | `PeopleService.SetPersonPrivacy` |
| `link(personId, memoryId)` | `PeopleService.LinkPersonMemory` |
| `unlink(personId, memoryId)` | `PeopleService.UnlinkPersonMemory` |
| `merge(keeping, merging, proposal)` | `PeopleService.MergePeople` |
| `undoMerge(mergeId)` | `PeopleService.UndoPersonMerge` |
| `rejectMerge(mergeId)` | `PeopleService.RejectPersonMerge` |
| `identify()` | `PeopleService.IdentifyPeople`（返回结果枚举，界面文字由 Client 本地化） |

### `ObservationBrowserEnvironment`

| 闭包 | RPC |
|---|---|
| `search(ObservationQuery)` | `ObservationService.SearchObservations` |
| `detail(id)` | `ObservationService.GetObservation` |
| `setBlockPrivacy(blockIds, level)` | `ObservationService.SetBlockPrivacy` |
| `setContextPrivacy(observationId, field, level)` | `ObservationService.SetContextPrivacy` |
| `setObservationPrivacy(observationId, level)` | `ObservationService.SetObservationPrivacy` |
| `erase(from, to)`（App 的 `eraseEverything`） | `ObservationService.EraseRange`（Host 部分）；设备上的原始缓冲由墓碑下发后清除 |
| `derivedImpact(from, to)`（`previewErase`） | `ObservationService.PreviewErase` |
| `image(id, maxHeight)` | `GET /v1/observations/{id}/image` |

### `PrivacySettingsEnvironment`

| 闭包 | RPC |
|---|---|
| `grants()` | `PrivacyService.ListGrants` |
| `setGrant(principal, scope, level, sensitiveConfirmed, allowsImages)` | `PrivacyService.SetGrant` |
| `removeGrant(principal, scope)` | `PrivacyService.RemoveGrant` |
| `statistics()` | `PrivacyService.GetStatistics` |
| `loadTextRetentionDays` / `saveTextRetentionDays` | `PrivacyService.GetRetention` / `SetRetention`（与 `SettingsService` 同一份设置） |
| `imageRetention` | `PrivacyService.GetRetention` |
| `memoryEngine()` | `SettingsService.GetSettings` 的 `memory_engine` |
| `loadCloudEngineImages` / `saveCloudEngineImages` | `SettingsService.GetSettings` / `UpdateSettings`（`cloud_engine_images`） |

### App 的其他入口

| Swift | RPC |
|---|---|
| `AppModel` 的 2 秒轮询（`status`、`memoryGenerationState`、`issues`） | `StatusService.GetStatus` + `WatchChanges` |
| 设置视图直接读写钥匙串（`MemoryModelSections`、`AssistantSettingsView`） | `SettingsService.ListSecrets` / `SetSecret` / `DeleteSecret`（只返回掩码） |
| `applyXxx` 写 `config.json` 的 Host 侧键（`consolidationModel`、`memory.language`、`observations.*Retention*`、`observations.cloudEngineImages`、`memoryGeneration.*`） | `SettingsService.UpdateSettings` |
| `AssistantSession.prepare` / `send`、`ChatSessionStore` | `AssistantService` |

还没有覆盖的：助手的访问授权（`assistant.memoryAccess`）目前经 `PrivacyService.SetGrant` 以主体 `assistant` 逐范围写入，
没有"整体同步"的方法；排除名单与窗口规则的下发、`mcp.enabled` 不在本次的契约里。

## 访问主体与错误

- 主体由连接的认证得出（同机：对端凭据加引导令牌；其他：设备密钥），**请求里没有主体字段**。
- 读取按主体过滤，规则与存储层相同。写入与管理类方法只有 owner 能调用，其他主体 `PERMISSION_DENIED`。
- 按标识读取一条记录时，不存在与无权读取都返回 `NOT_FOUND`（对非 owner 不可区分）。
- 错误码：未认证 `UNAUTHENTICATED`；参数错误 `INVALID_ARGUMENT`；版本冲突 `ABORTED`；前置条件不满足 `FAILED_PRECONDITION`；
  数据库不可用 `UNAVAILABLE`；其余 `INTERNAL`。错误说明只有字段名、标识与原因类别，不含内容。

## 兼容性规则

- 包名带主版本（`amai.v1`）。只追加字段、枚举值、消息与方法；不改变已有字段的编号、类型与含义，不删除、不改名。
  破坏兼容的修改进入 `amai.v2`。
- CI 跑 `buf breaking`（`WIRE_JSON` 档），以合并目标分支为基准。
- 枚举的零值都是 `*_UNSPECIFIED`；读到不认识的枚举值按零值处理。
- 分页用不透明游标（`page_token` / `next_page_token`，变更流用 `cursor`）。Client 不得解析游标。
- 时间一律 `google.protobuf.Timestamp`；隐私等级一律 `PrivacyLevel`（`UNSPECIFIED` 表示尚未分类）。

## 版本握手

连接建立后 Client 先调用 `SessionService.Hello`：带上协议版本整数、能接受的最低 Host 版本与能力列表；Host 回自己的协议版本、
接受的最低 Client 版本与能力。Host 先升级并向后兼容旧 Client（§6.5）。Client 低于 Host 的最低版本时继续本地采集与缓冲，
暂停上传并提示升级。新增的服务以能力名声明（例如 `query-v1`、`changes-v1`、`assistant-v1`），Client 只调用 Host 声明了的服务。
