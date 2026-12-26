import AmaiCore
import Foundation

// 被测系统（SUT）的驱动接口（docs/host-client-architecture.md §9.6，docs/benchmark.md §7.4）。
//
// 评测对产品的"取数与驱动"全部经过这里：评分代码只读 `ScenarioRun`，`ScenarioRun` 只由这个接口填。
// 实现是 `HubSUT`：经协议驱动独立的 Hub 进程（amai-hub 的测试构建）。原来的进程内实现随 Swift 后端一起移除。
//
// 边界：感知一侧（`ScenarioWorld`、正式的 `ScreenCapturer`、Apple Vision、`RecordingBatchSink`）不在接口里——
// 它属于 Node。批次从 `RecordingBatchSink` 出来之后交给 `submitBatch`，从这里起是被测系统。
//
// 接口里的类型都是可序列化的值（`SUTModels.swift`），只有一处例外：`submitBatch` 收的是 `CaptureBatch`，
// 感知层的输出契约（AmaiCore；未脱敏、带画面，只在内存里）；`HubSUT` 在交出之前按 Node 的正式代码封装。
// Node 在另一个进程里时（`NodeProcessSession`，docs/benchmark.md §7.13），批次在那里就已经封装好，经 `submitSealed` 交来。

/// 建库的一方：一个驱动对应一种被测实现。
public protocol SUTDriver: Sendable {
    /// 写进结果的驱动名（`host`：改名之前的名字，保留它，已有的结果与基线才能接着比）。
    var name: String { get }
    /// 被评价的 Node 在另一个进程里时，怎样启动它；nil 时是本进程里的 Swift 实现。
    var node: NodeProgram? { get }
    /// 建一个空的被测数据库。每个场景、每次重复、每档压力各建一个。
    func createStore(_ spec: SUTStoreSpec) async throws -> any SystemUnderTest
}

/// 一个被测的数据库，连同它上面的入库、记忆生成与助手。
public protocol SystemUnderTest: Sendable {
    // MARK: A. 生命周期

    /// 删掉这个库落盘的全部内容。
    func destroyStore() async
    /// 结束被测系统的进程，落盘的内容留着（之后只能读文件，例如 `storeContains`）。返回时进程已经退出。
    /// 评测在一个场景的取数全部完成之后调用：下一个场景开始时机器上只有它自己的 Hub。
    func shutdown() async

    // MARK: B. 提交批次

    /// 把感知输出的一批交给被测系统入库。
    @discardableResult
    func submitBatch(_ batch: CaptureBatch, path: SUTIngestPath) async throws -> SUTIngestReceipt
    /// 把已经封装好的一批交给被测系统入库。
    @discardableResult
    func submitSealed(_ batch: SUTSealedBatch) async throws -> SUTIngestReceipt
    /// 等到目前为止提交的批次全部处理完（含另行排队的图像）。
    func waitIngestIdle() async
    func ingestStatistics() async -> SUTIngestStatistics

    // MARK: C. 读感知数据

    func observation(id: String, as principal: SUTPrincipal) async throws -> SUTObservation?

    // MARK: D. 概览

    func overview(_ request: SUTOverviewRequest, as principal: SUTPrincipal) async throws -> SUTOverview

    // MARK: E. 检索

    func searchObservations(_ query: SUTObservationQuery, as principal: SUTPrincipal) async throws -> SUTSearchResult

    // MARK: F. 记忆生成

    func generationDefaults() async -> SUTGenerationDefaults
    /// planner 的下一段；没有要运行的为 nil。纯函数：不读数据库，状态都在请求里。
    func planGeneration(_ request: SUTGenerationPlanRequest) async throws -> SUTGenerationWindow?
    /// 让读到的未分类内容由记忆模型分类（App 的行为）。返回是否开启了：只有支持的引擎才会开启。
    func enableReadClassification(engine: GenerationEngine) async throws -> Bool
    /// 按显式的起止时间运行一次记忆生成。运行跑不起来不抛错：写在记录的 `error` 里。
    func runGeneration(_ request: SUTGenerationRequest) async -> SUTGenerationRecord

    // MARK: G. 读活动、记忆、人物、证据链

    func searchActivities(_ query: SUTActivityQuery, as principal: SUTPrincipal) async throws -> [SUTActivity]
    func searchMemories(_ query: SUTMemoryQuery, as principal: SUTPrincipal) async throws -> [SUTMemory]
    func people(as principal: SUTPrincipal) async throws -> [SUTPerson]
    /// 关联到这个人物的记忆；人物不可见时为 nil。
    func memories(ofPerson id: String, as principal: SUTPrincipal) async throws -> [SUTMemory]?
    /// 一条派生数据的证据；它不可见时为 nil。
    func evidence(of source: SUTDerivedRef, as principal: SUTPrincipal) async throws -> [SUTEvidenceLink]?
    func blockEvidence(id: Int64, as principal: SUTPrincipal) async throws -> SUTBlockEvidence?

    // MARK: H. 运行的转录与记账

    /// 到目前为止各次运行里全部工具调用的转录：工具名、参数、返回的正文原文（与模型看到的逐字相同，不截断）、是否出错。
    /// 只在评测的合成数据上存在，不进普通日志。
    func toolCallTranscript() async -> [ToolCallRecord]
    func classificationStatistics() async throws -> [SUTClassificationGroup]
    /// 正式的按需分类的模型调用次数、编号大于 `after` 的事件，以及对上限为 `maxLevel` 的读取方的分类覆盖。
    func onDemandClassification(after: Int64, maxLevel: Int) async throws -> SUTOnDemandClassification

    // MARK: I. 助手问答

    /// 问一轮。抛错表示助手根本用不了（作答模型不存在等）；单轮的管线错误写在 `SUTAnswer.error` 里。
    func ask(_ request: SUTAskRequest) async throws -> SUTAnswer

    // MARK: J. 授权、等级、摆放、分类

    func authorizeCloudEngine(_ name: String) async throws
    /// 把助手的授权设成新安装的默认值。
    func syncAssistantDefaultGrants() async throws
    func setGrant(principal: SUTPrincipal, scope: SUTScope, maxLevel: SUTPrivacyLevel, sensitiveConfirmed: Bool) async throws
    /// 用户调整一条感知数据的应用名或标题的等级（`field` 是 `app` 或 `title`）。
    func setContextPrivacy(observationId: String, field: String, level: SUTPrivacyLevel?) async throws
    /// 用户调整内容块的等级。
    func setBlockPrivacy(ids: [Int64], level: SUTPrivacyLevel?) async throws
    /// 按构造给出一条感知数据涉及的类别（内容块、应用名、标题），不经分类器。
    func placeTopics(observationId: String, blocks: [Int64: [String]], app: [String]?, title: [String]?) async throws
    func placeActivity(_ activity: SUTActivityPlacement) async throws
    func placeMemory(_ memory: SUTMemoryPlacement) async throws
    /// 分类器的标识；这个模型的分类器不可用时为 nil。
    func classifierIdentifier(_ request: SUTClassificationDrainRequest) async -> String?
    /// 把等待分类的队列跑空（评测用的批处理驱动，与 App 的按需分类用同一个分类器）。
    func drainClassificationQueue(_ request: SUTClassificationDrainRequest) async throws -> SUTClassificationDrainReport
    /// 为一个下游主体把这些感知数据与全部活动里还没有定级、没有判定类别的分好（产品在它来读时才做）。没有开启读后分类时什么都不做。
    func classify(for principal: SUTPrincipal, observationIds: [String]) async throws

    // MARK: K. 统计与字节

    func storeStatistics() async throws -> SUTStoreStatistics
    /// 数据目录里全部文件的字节数。
    func storeDirectoryBytes() async -> Int64
    /// 数据目录里除图像（HEIC）之外的全部文件字节（含 WAL）里，是否出现了这些字节串；与入参一一对应。
    func storeContains(_ needles: [Data]) async -> [Bool]

    /// 把主数据库复制成一个独立的文件（事务一致的快照）；目标已存在时抛错。
    func snapshotDatabase(to file: URL) async throws

    // MARK: M. 对外 MCP

    /// 打开对外 MCP 的总开关、为客户端签发令牌（写进 `tokenDirectory`，权限 0600），并给它的访问主体写下授权。
    /// 返回外部 Agent 启动 stdio 转发用的命令（产品给外部客户端的同一个入口：`amai-hub mcp --url … --token-file …`）。
    func enableExternalMCP(client: String, grants: [SUTGrant], tokenDirectory: URL) async throws -> SUTExternalMCP

    // MARK: L. 资源

    /// 被测系统所在的进程（不含评测进程自己）。
    func hubProcessIdentifiers() async -> [Int32]
    /// 被测系统自己报告的累计资源读数；不上报时为 nil。
    func resourceReading() async -> SUTResourceReading?
}

public extension SystemUnderTest {
    func shutdown() async {}
}

public extension SUTDriver {
    var node: NodeProgram? { nil }
}
