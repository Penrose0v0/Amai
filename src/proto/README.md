# Amai Hub–Node 契约（`amai.v1`）

Protobuf 是 Hub 与各 Node 之间唯一的契约（ADR-0019，[host-client-architecture.md](../../docs/host-client-architecture.md) §5.3、§6.1；那份文档写于改名之前，Hub 叫 Host、Node 叫 Client，ADR-0022）。
Hub 用 connect-go 提供服务：同一个 handler 同时支持 Connect、gRPC、gRPC-Web。图像走独立的 HTTP 端点。

**名字不改**：契约里的字段名与类型全名保持改名之前的样子（`HostSettings`、`host_version`、`client_name`、`min_host_protocol_version` 等）——JSON 名在线上可见，
`buf breaking` 按类型全名比较。改名只发生在注释里（持久化名称的对照见 [docs/architecture.md](../../docs/architecture.md) §11.6）。

生成（在仓库根目录运行，工具在 `$HOME/go/bin`）：`buf lint src/proto && buf generate --template src/proto/buf.gen.yaml`。Go 代码生成到 `src/hub/gen/amai/v1`。

- `conformance/`：Node 与 Hub 都要满足的一致性向量（`textrules/`：凭据脱敏、L4 规则、分词），不是契约的一部分（`buf.yaml` 排除了它）。
  向量由 Swift 的 `AmaiCore` 生成（生成器在 `eval/experiments/E18-host-client-phase0/`），Go 的 `internal/textrules` 逐条校验，Swift 的 `AmaiSealingTests`
  也读 `redaction.jsonl`；来源与已知差异见 `src/hub/testdata/spec/README.md`。`l4apps.json` 是手写的：L4 规则的版本、各平台共用的应用名单与逐条判定，
  所有实现（Go、Swift、Rust）都必须与它一致。升级规则版本时先升级 Hub、再升级 Node：Hub 不接受比自己新的规则（ADR-0021）。

- `conformance/pairing/proofs.json`：配对证明的向量（ADR-0027），由 Python 标准库独立算出，Go 的 `internal/auth` 与 Swift 的 `AmaiHubClientTests` 逐项核对。

- 测试控制服务（`testcontrol.proto`）：`buf generate --template src/proto/buf.gen.testcontrol.yaml`（同样在仓库根目录），Go 代码生成到 `src/hub/internal/testcontrol/gen`
  （go_package 在模板里改写），只被带构建标签 `amai_testcontrol` 的代码导入；`src/proto/buf.gen.yaml` 不生成它。
- Swift：`./scripts/generate-swift-protos.sh`。正式契约生成到 target `AmaiProtocol`（`src/node/macos/Sources/AmaiProtocol/Generated`），测试控制服务生成到
  `src/node/macos/Sources/AmaiBenchmark/SUT/Generated`。插件 `protoc-gen-swift` 从 `src/node/macos/Package.swift` 锁定的 `apple/swift-protobuf` 构建（`go install` 装不了它），
  生成代码与运行库版本一致。生成的文件提交进仓库，不手改。

**Swift 一侧为什么用生成代码（2026-12-15）。** 阶段 1 的摄入消息是手写的编解码（`AmaiSealing/ProtobufWire.swift`，与 Go 交叉核对过），
当时只有一族消息、只有编码一个方向。Benchmark 的 Hub 驱动要解码约 40 种消息（感知数据、概览、活动、记忆、人物、证据、授权、统计），
阶段 4 的 macOS Node 要用全部约 70 个 RPC 的请求与响应：手写的工作量与出错面随消息数线性增长，而且每改一次契约都要同步改手写代码。
生成代码由 `buf` 从同一份 `.proto` 产出，与 Go 一侧同源；代价是一个依赖（swift-protobuf，Apple 维护，只有运行库，无传递依赖）和约
1.8 万行生成代码（`AmaiProtocol` 的 debug 编译约 40 秒）。`AmaiSealing` 的手写编解码暂不替换（线格式相同，已有交叉核对的参照字节），
阶段 4 接入 Node 时再决定是否统一。（现状：`AmaiSealing` 的手写编解码仍然保留。）

## 服务清单

| 文件 | 服务 | 调用方 | 方法 |
|---|---|---|---|
| `session.proto` | `SessionService` | 所有 Node | `Hello`、`Pair`、`CreateChallenge`、`Login`、`ReportRuntimeHints`（同机的 Node 上报电源档位与助手的使用，Hub 据此推迟记忆生成） |
| `pairing.proto` | `PairingService` | 新设备（前三个，不需要令牌）；界面 | `RequestPairing`、`GetPairingRequest`、`CompletePairing`；`ListPairingRequests`、`ApprovePairingRequest`、`DenyPairingRequest`、`ListDevices`、`RevokeDevice`（ADR-0027） |
| `ingest.proto` | `IngestService` | 采集端 | `Submit`、`GetStreamState`、`EraseDeviceRange`（只删调用方自己上报的；图像另走 `PUT /v1/blobs/{sha256}`） |
| `observation.proto` | `ObservationService` | 界面 | `SearchObservations`、`GetObservation`、`ListFrames`、`GetLatestObservationTime`、`SetBlockPrivacy`、`SetContextPrivacy`、`SetObservationPrivacy`、`PreviewErase`、`EraseRange` |
| `activity.proto` | `ActivityService` | 界面 | `ListDayActivities`、`GetActivity`、`SearchActivities`、`SaveActivity`、`DeleteActivity`、`SetActivityPrivacy` |
| `memory.proto` | `MemoryService` | 界面 | `SearchMemories`、`GetMemory`、`CreateMemory`、`UpdateMemory`、`ConfirmMemory`、`RetireMemory`、`DeleteMemory`、`SetMemoryPrivacy`、`ListMemoryRevisions`、`ListMergedMemories` |
| `note.proto` | `NoteService` | 界面 | `ListNotes`、`CreateNote`、`UpdateNote`、`DeleteNote`、`SetNotePrivacy` |
| `evidence.proto` | `EvidenceService` | 界面 | `ListEvidence`、`DescribeEvidence` |
| `people.proto` | `PeopleService` | 界面 | 读 10 个、写 9 个、`IdentifyPeople` |
| `privacy.proto` | `PrivacyService` | 界面 | `ListGrants`、`SetGrant`、`RemoveGrant`、`GetStatistics`、`GetRetention`、`SetRetention`、`SyncAssistantGrants`（整体替换助手的授权） |
| `settings.proto` | `SettingsService` | 界面 | `GetSettings`、`UpdateSettings`、`ListSecrets`、`SetSecret`、`DeleteSecret` |
| `model_accounts.proto` | `ModelAccountService` | 界面（设置页） | `GetChatGPTAccount`、`SignInChatGPT`（服务端流；回调监听在 Hub 所在机器的 127.0.0.1，只在 Node 与 Hub 同机时可用）、`SignOutChatGPT`、`ListChatGPTModels`、`MarkChatGPTWelcomed`、`DetectClaudeCode`、`TestModelConnection`、`DescribeMemoryEngine` |
| `status.proto` | `StatusService` | 界面 | `GetStatus`（记忆生成含引擎可用性与运行计数）、`ListChanges`、`WatchChanges`（服务端流） |
| `export.proto` | `ExportService` | 界面 | `ExportMarkdown`（服务端流）、`ConfirmMarkdownExport`、`ExportJSON`（服务端流） |
| `assistant.proto` | `AssistantService` | 带助手的 Node | `PrepareTurn`、`Ask`（服务端流；可重新生成）、`ListAssistantSessions`、`GetAssistantTranscript`、`DeleteAssistantSession`、`DeleteAssistantMessage` |
| `testcontrol.proto` | `TestControlService` | 只有 amai-bench 的 Hub 驱动 | **只在测试构建里存在**（构建标签 `amai_testcontrol`）：结构化概览、以系统 / 导入身份摆放、计数与字节、资源读数，以及记忆生成、助手问答与隐私分类的测试入口（按显式起止时间运行、工具调用的转录、E11 的批处理驱动）。见 `docs/benchmark.md` §7.4 |
| `records.proto` | — | — | 共用的记录类型：`ActivityRecord`、`MemoryRecord`、`PersonRecord`、`EvidenceLink`、`EvidenceTarget`、`Disclosure`、`MatchMode` 等 |

图像：`GET /v1/observations/{id}/image?max_height=<像素>`，返回已按访问主体遮挡、缩放后的图像字节；
响应头 `X-Amai-Masked-Regions` 是涂黑的区域数。没有图像、无权读取、已过期一律 404；只有 owner 的 404 带原因
（`X-Amai-Image-Unavailable`：none、withheld、expired、fileMissing、unreadable；`X-Amai-Image-Denied`），界面据此区分"没有保存""已过期""损坏"。

图像的格式以响应的 `Content-Type` 为准：不需要遮挡与缩小时是设备上传时的原样字节（macOS 是 HEIC），否则是 JPEG。
显示不了 HEIC 的读取方（例如 Windows 的网页视图）发 `Accept: image/jpeg`，得到的总是 JPEG；不发 `Accept` 时行为不变。
各平台的 Hub 都能解码 HEIC（纯 Go 的解码器）。转码每次现做、不留缓存（遮挡取决于访问主体与当前的等级），
1080 高的画面约 25 ms、20 MB 临时内存；同时进行的解码不超过 4 个，每次至多 20 秒。

## 与 Swift 界面闭包的对照

界面（`AmaiMemoryUI`）经闭包取数。App 里由 `AmaiHubReadPath` 把每个闭包实现为下表的 RPC；隔离预览与界面测试里由 `AmaiPreviewStore` 的内存数据实现。
（这张表是 Host–Client 阶段 4 定下的对照，当时闭包直接调用进程内的 `AmaiDatabase`，见审计 audit-app-assistant-mcp.md §3.1；进程内的实现已经删除。）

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
| `openEvidence` | 不经 Hub（Node 内部跳转） |
| `exportMarkdown(directory, replacing)` | `ExportService.ExportMarkdown` + Node 落盘与冲突处理 + `ConfirmMarkdownExport` |
| `exportJSON(directory)` | `ExportService.ExportJSON` + Node 落盘 |
| `reservedExportDirectories`、`now`、`isPreview` | 不经 Hub（Node 本地） |
| `frames(from, to, limit)` | `ObservationService.ListFrames` |
| `image(observationId, maxHeight)` | `GET /v1/observations/{id}/image` |
| `latestObservation(from, to)` | `ObservationService.GetLatestObservationTime` |
| `recordingStatus()` | `StatusService.GetStatus`（`memory_generation`）+ Node 本机的采集状态 |
| 删除后的 `cleaningUpAfterDeletion`（检索索引） | Hub 内部（检索索引在 Hub） |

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
| `identify()` | `PeopleService.IdentifyPeople`（返回结果枚举，界面文字由 Node 本地化） |

### `ObservationBrowserEnvironment`

| 闭包 | RPC |
|---|---|
| `search(ObservationQuery)` | `ObservationService.SearchObservations` |
| `detail(id)` | `ObservationService.GetObservation` |
| `setBlockPrivacy(blockIds, level)` | `ObservationService.SetBlockPrivacy` |
| `setContextPrivacy(observationId, field, level)` | `ObservationService.SetContextPrivacy` |
| `setObservationPrivacy(observationId, level)` | `ObservationService.SetObservationPrivacy` |
| `erase(from, to)`（App 的 `eraseEverything`） | `ObservationService.EraseRange`（Hub 部分）；这台设备的原始缓冲与发件箱由 App 先删 |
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

阶段 4 时 App 里的进程内入口（左列多已随 Swift 后端删除）与取代它们的 RPC：

| 原来的 Swift 入口 | RPC |
|---|---|
| `AppModel` 的 2 秒轮询（`status`、`memoryGenerationState`、`issues`） | `StatusService.GetStatus` + `WatchChanges` |
| 设置视图直接读写钥匙串（`MemoryModelSections`、`AssistantSettingsView`） | `SettingsService.ListSecrets` / `SetSecret` / `DeleteSecret`（只返回掩码） |
| `applyXxx` 写 `config.json` 的 Hub 侧键（`consolidationModel`、`memory.language`、`observations.*Retention*`、`observations.cloudEngineImages`、`memoryGeneration.*`） | `SettingsService.UpdateSettings` |
| `AssistantSession.prepare` / `send`、`ChatSessionStore` | `AssistantService` |

助手的访问授权（`assistant.memoryAccess`）经 `PrivacyService.SyncAssistantGrants` 整体同步。还不在契约里的：排除名单与窗口规则的下发；
对外 MCP 的总开关与 Hub 本机的导出目录经管理接口 `/v1/admin/host-settings`（`amai-hub settings`）。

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
- 分页用不透明游标（`page_token` / `next_page_token`，变更流用 `cursor`）。Node 不得解析游标。
- 时间一律 `google.protobuf.Timestamp`；隐私等级一律 `PrivacyLevel`（`UNSPECIFIED` 表示尚未分类）。

## 版本握手

连接建立后 Node 先调用 `SessionService.Hello`：带上协议版本整数、能接受的最低 Hub 版本与能力列表；Hub 回自己的协议版本、
接受的最低 Node 版本与能力（字段名仍是 `min_host_protocol_version`、`min_client_protocol_version`、`host_version`）。Hub 先升级并向后兼容旧 Node（host-client-architecture §6.5）。Node 低于 Hub 的最低版本时继续本地采集与缓冲，
暂停上传并提示升级。新增的服务以能力名声明（例如 `query-v1`、`changes-v1`、`assistant-v1`），Node 只调用 Hub 声明了的服务。
