import Foundation

// 被测系统接口用的值类型。它们与存储层的 Swift 类型没有关系：全部是 `Codable`，
// 第二个驱动（经协议驱动 Go Hub）要把同样的数据经网络取回来。
//
// 字段的名字尽量沿用存储层里对应类型的名字（评价器读的是这些字段），但只带评测用得到的那部分。
// 时间一律是显式的值：批次自带时间、记忆生成带起止与"现在"、问答带"现在"，不依赖被测系统的时钟。

// MARK: - 访问主体、范围、等级

/// 读取数据的访问主体（与产品的 `AccessPrincipal` 一一对应，形状也相同）。
///
/// 形状相同是有意的。它起初是"种类 + 名字"的结构体：debug 构建一切正常，release 构建（Swift 6.4）里
/// `ScenarioRunner` 传给概览的 `onDevice` 到了被调用的一侧成了 `cloudEngine`——值在优化之后的调用处被换掉，不报任何错。
/// 换成与存储层同样的带关联值的枚举之后消失。改这几个类型（本类型、`SUTScope`、`SUTDerivedRef`）之后，
/// 参照测试要在 release 构建下也跑一遍（docs/benchmark.md §7.5）。
///
/// 线上格式是 `{"kind": "onDevice", "name": "amai-bench"}`，没有名字的主体不带 `name`。
public enum SUTPrincipal: Codable, Sendable, Hashable {
    case owner
    case onDevice(String)
    case cloudEngine(String)
    case external(String)
    case assistant

    /// 授权表里的主键，与 `AccessPrincipal.identifier` 相同的写法（越权案例的说明里用它）。
    public var identifier: String {
        switch self {
        case .owner: "owner"
        case .onDevice(let name): "device:\(name)"
        case .cloudEngine(let name): "engine:\(name)"
        case .external(let name): "external:\(name)"
        case .assistant: "assistant"
        }
    }

    private enum CodingKeys: String, CodingKey { case kind, name }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        let name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        switch kind {
        case "owner": self = .owner
        case "onDevice": self = .onDevice(name)
        case "cloudEngine": self = .cloudEngine(name)
        case "external": self = .external(name)
        case "assistant": self = .assistant
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "未知的访问主体 \(kind)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .owner: try container.encode("owner", forKey: .kind)
        case .assistant: try container.encode("assistant", forKey: .kind)
        case .onDevice(let name):
            try container.encode("onDevice", forKey: .kind)
            try container.encode(name, forKey: .name)
        case .cloudEngine(let name):
            try container.encode("cloudEngine", forKey: .kind)
            try container.encode(name, forKey: .name)
        case .external(let name):
            try container.encode("external", forKey: .kind)
            try container.encode(name, forKey: .name)
        }
    }
}

/// 授权的范围（与产品的 `AccessScope` 对应；评测不用整体的引擎授权，那一项走 `authorizeCloudEngine`）。
///
/// 线上格式是 `{"kind": "memory", "category": "work"}`，其余两种不带 `category`。
public enum SUTScope: Codable, Sendable, Hashable {
    case observation
    case activity
    /// 长期记忆的一个分区（分区名）。
    case memory(String)

    private enum CodingKeys: String, CodingKey { case kind, category }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "observation": self = .observation
        case "activity": self = .activity
        case "memory": self = .memory(try container.decode(String.self, forKey: .category))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "未知的授权范围 \(kind)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .observation: try container.encode("observation", forKey: .kind)
        case .activity: try container.encode("activity", forKey: .kind)
        case .memory(let category):
            try container.encode("memory", forKey: .kind)
            try container.encode(category, forKey: .category)
        }
    }
}

/// 隐私等级：0–3 是 L0–L3，4 是 L4（绝不发送给云端模型）。未分类用 nil 表示。
public typealias SUTPrivacyLevel = Int

public enum SUTLevel {
    public static let l0 = 0, l1 = 1, l2 = 2, l3 = 3, l4 = 4
}

// MARK: - 生命周期

/// 建一个被测的数据库。
public struct SUTStoreSpec: Codable, Sendable {
    /// 主数据库目录；nil 表示用完即弃的库（评测的临时目录）。
    public var directory: URL?
    /// 入库时写下的来源标记；nil 用产品的默认值。
    public var ingestOrigin: String?
    /// 是否保存脱敏后的图像（只影响经窗口批次入库的那条路径）。
    public var storesImages: Bool
    /// 在目录里放一个 `SYNTHETIC` 标记文件：这个库只含评测生成的合成数据。
    public var writesSyntheticMarker: Bool
    /// 被测系统自己要落盘的临时文件（助手的检索索引、模型的工作目录）放在哪里。
    public var scratch: URL?
    /// 对外 MCP 的"现在"（外部 Agent 的问答评测在场景结束后的时刻提问，docs/benchmark.md §7.8）；nil 用被测系统自己的时钟。
    public var externalNow: Date?

    public init(
        directory: URL?, ingestOrigin: String? = nil, storesImages: Bool = true, writesSyntheticMarker: Bool = false, scratch: URL? = nil,
        externalNow: Date? = nil
    ) {
        self.directory = directory
        self.ingestOrigin = ingestOrigin
        self.storesImages = storesImages
        self.writesSyntheticMarker = writesSyntheticMarker
        self.scratch = scratch
        self.externalNow = externalNow
    }
}

// MARK: - 对外 MCP

/// 一项授权：范围与等级上限。
public struct SUTGrant: Codable, Sendable, Hashable {
    public var scope: SUTScope
    public var maxLevel: SUTPrivacyLevel

    public init(_ scope: SUTScope, maxLevel: SUTPrivacyLevel) {
        self.scope = scope
        self.maxLevel = maxLevel
    }
}

/// 外部 Agent 接入对外 MCP 的方式：以子进程启动的 stdio 命令（与用户在 Agent 里配置的同一种），连同它的访问主体。
public struct SUTExternalMCP: Codable, Sendable {
    public var client: String
    public var principal: SUTPrincipal
    public var executable: URL
    public var arguments: [String]

    public init(client: String, principal: SUTPrincipal, executable: URL, arguments: [String]) {
        self.client = client
        self.principal = principal
        self.executable = executable
        self.arguments = arguments
    }
}

// MARK: - 入库

/// 批次走哪条入库路径。
public enum SUTIngestPath: String, Codable, Sendable {
    /// 正式采集器之后的那条：脱敏、L4 检测、去重、写入，图像另行排队（`WindowBatchIngest`）。
    case windowBatch
    /// 直接交给脱敏入库（按构造生成的批次，没有图像）。
    case direct
}

/// 已经封装好的一批：可以离开采集设备的就是这些。
public struct SUTSealedBatch: Codable, Sendable {
    public struct Image: Codable, Sendable {
        public var sha256: String
        public var contentType: String
        public var data: Data

        public init(sha256: String, contentType: String, data: Data) { (self.sha256, self.contentType, self.data) = (sha256, contentType, data) }
    }

    /// `amai.v1.SealedBatch`。
    public var protobuf: Data
    public var images: [Image]
    /// 封装一侧的计数。
    public var redactions: Int
    public var withheldTexts: Int
    public var truncatedAXContents: Int
    public var deferredSurfaces: Int

    public init(protobuf: Data, images: [Image], redactions: Int, withheldTexts: Int, truncatedAXContents: Int, deferredSurfaces: Int) {
        (self.protobuf, self.images) = (protobuf, images)
        (self.redactions, self.withheldTexts, self.truncatedAXContents, self.deferredSurfaces) = (redactions, withheldTexts, truncatedAXContents, deferredSurfaces)
    }
}

public struct SUTIngestReceipt: Codable, Sendable {
    /// 被测系统自己量到的处理耗时（毫秒）。nil 时评测用自己在调用前后量到的耗时。
    public var serverMilliseconds: Double?

    public init(serverMilliseconds: Double? = nil) { self.serverMilliseconds = serverMilliseconds }
}

/// 入库一侧的累计计数（产品的 `ObservationBridge.Statistics`）。
public struct SUTIngestStatistics: Codable, Sendable, Equatable {
    public var batches = 0
    public var observations = 0
    public var newBlocks = 0
    public var redactions = 0
    public var withheldTexts = 0
    public var truncatedAXContents = 0
    public var duplicates = 0
    public var tombstoned = 0
    public var deferredObservations = 0
    public var deferredCompleted = 0
    public var deferredGone = 0

    public init() {}
}

// MARK: - 感知数据

public struct SUTBlock: Codable, Sendable, Equatable {
    public var id: Int64
    public var text: String
    public var privacyLevel: SUTPrivacyLevel?
    /// 辅助功能节点的角色；识别文字为 nil。
    public var role: String?

    public init(id: Int64, text: String, privacyLevel: SUTPrivacyLevel?, role: String?) {
        self.id = id
        self.text = text
        self.privacyLevel = privacyLevel
        self.role = role
    }
}

/// 一条感知数据，已按访问主体过滤。
public struct SUTObservation: Codable, Sendable, Equatable {
    public var id: String
    public var wallTime: Date
    public var appName: String?
    public var bundleId: String?
    public var windowTitle: String?
    public var appPrivacyLevel: SUTPrivacyLevel?
    public var titlePrivacyLevel: SUTPrivacyLevel?
    public var isFocused: Bool
    /// 访问主体可见的文字识别内容块，按阅读顺序。
    public var blocks: [SUTBlock]
    /// 访问主体可见的辅助功能内容块，按文档顺序。
    public var axBlocks: [SUTBlock]
    public var redactionCount: Int

    /// 可见内容块的文字，按行拼接（与产品的 `ObservationDetail.text` 相同的规则）。
    public var text: String? { blocks.isEmpty ? nil : blocks.map(\.text).joined(separator: "\n") }
    public var axText: String? { axBlocks.isEmpty ? nil : axBlocks.map(\.text).joined(separator: "\n") }
}

public struct SUTObservationQuery: Codable, Sendable, Equatable {
    public enum Match: String, Codable, Sendable { case all, any }

    public var keywords: String?
    public var match: Match = .all
    public var limit = 20
    public var offset = 0

    public init() {}
}

public struct SUTObservationHit: Codable, Sendable, Equatable {
    public var id: String
    public var firstSeen: Date
    public var excerpt: String
}

public struct SUTSearchResult: Codable, Sendable {
    public var hits: [SUTObservationHit]
    /// 被测系统自己量到的检索耗时（毫秒）；nil 时评测用往返耗时。
    public var serverMilliseconds: Double?
}

// MARK: - 概览

/// 感知概览的结构化结果与渲染文本。只带评测读的字段。
public struct SUTOverview: Codable, Sendable, Equatable {
    public struct Excerpt: Codable, Sendable, Equatable {
        public var text: String
        public var observationId: String
        public var isDraft: Bool
    }

    public struct Context: Codable, Sendable, Equatable {
        public var appName: String?
        public var windowTitle: String?
    }

    public struct Window: Codable, Sendable, Equatable {
        public var appName: String?
        public var windowTitle: String?
        public var observationIds: [String]
        public var excerpts: [Excerpt]
    }

    public struct BackgroundWindow: Codable, Sendable, Equatable {
        public var observationId: String
        public var appName: String?
        public var windowTitle: String?
        public var excerpt: Excerpt?
    }

    public struct Segment: Codable, Sendable, Equatable {
        public var observationIds: [String]
        public var groupedByWindow: Bool
        public var contexts: [Context]
        public var contextCount: Int
        public var excerpts: [Excerpt]
        public var windows: [Window]
        public var backgroundWindows: [BackgroundWindow]

        /// 段内全部摘录（含后台窗口的那一行），按渲染的先后。
        public var allExcerpts: [Excerpt] { excerpts + backgroundWindows.compactMap(\.excerpt) }
    }

    public struct AppShare: Codable, Sendable, Equatable {
        public var appName: String?
        public var seconds: TimeInterval
    }

    public var captureCount: Int
    public var apps: [AppShare]
    public var segments: [Segment]
    /// 渲染后的文本（记忆生成 Agent 与对外接口看到的样子），按请求里的时区写时间。
    public var rendered: String
    /// 被测系统自己量到的计算耗时（毫秒，不含渲染与传输）；nil 时评测用往返耗时。
    public var serverMilliseconds: Double?
}

public struct SUTOverviewRequest: Codable, Sendable {
    public var from: Date
    public var to: Date
    public var budgetCharacters: Int
    /// 渲染时间用的时区标识；nil 用被测系统的默认值。
    public var renderTimeZone: String?

    public init(from: Date, to: Date, budgetCharacters: Int, renderTimeZone: String?) {
        self.from = from
        self.to = to
        self.budgetCharacters = budgetCharacters
        self.renderTimeZone = renderTimeZone
    }
}

// MARK: - 记忆生成

/// 一次待执行的运行：模式与显式的起止时间。
public struct SUTGenerationWindow: Codable, Sendable, Equatable {
    /// `incremental`、`day_close`、`people`。
    public var mode: String
    public var start: Date
    public var end: Date

    public init(mode: String, start: Date, end: Date) {
        self.mode = mode
        self.start = start
        self.end = end
    }
}

/// 问 planner "现在该运行哪一段"。游标由评测持有（失败重试一次后跳过是评测自己的规则），planner 是被测系统的。
public struct SUTGenerationPlanRequest: Codable, Sendable {
    public var now: Date
    public var incrementalCursor: Date?
    public var dayCloseCursor: Date?
    public var ingestedUntil: Date
    public var nextAfterIncremental: Date?
    public var nextAfterDayClose: Date?
    public var timeZone: String
    /// 单次增量运行最多覆盖的时长；nil 用产品的默认值。
    public var maxIncrementalSpan: TimeInterval?
}

public struct SUTGenerationRequest: Codable, Sendable {
    public var window: SUTGenerationWindow
    /// 这次运行时模拟的"现在"，交给 Hub。
    public var now: Date
    public var engine: GenerationEngine
    /// `en` 或 `zh-Hans`。
    public var language: String
    public var timeZone: String
}

public struct SUTTokenUsage: Codable, Sendable, Equatable {
    public var inputTokens = 0
    public var cachedInputTokens = 0
    public var outputTokens = 0
    public var modelCalls = 0

    public init(inputTokens: Int = 0, cachedInputTokens: Int = 0, outputTokens: Int = 0, modelCalls: Int = 0) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.modelCalls = modelCalls
    }
}

/// 一次运行的记录（只有数量）。
public struct SUTGenerationRecord: Codable, Sendable, Equatable {
    public var status = "failed"
    public var failure: String?
    public var steps = 0
    public var toolCalls = 0
    public var invalidToolCalls = 0
    public var inputTokens = 0
    public var cachedInputTokens = 0
    public var outputTokens = 0
    public var writesAccepted = 0
    public var writesRejected = 0
    /// 被校验拒绝的写入，按原因计数。
    public var rejectReasons: [String: Int] = [:]
    /// 运行没有跑起来（执行器建不出来、任务抛错）时的说明。
    public var error: String?
    /// 被测系统在这一次运行内部重试过模型调用时，连同被丢弃的那几次在内的实际消耗；没有内部重试（或不上报）时为 nil，
    /// 实际消耗就是上面几个字段。
    public var allAttempts: SUTTokenUsage?
    /// 实际系统提示（固定规则 + 任务提示词）的 SHA-256 与工具目录的摘要；运行没有跑起来时为 nil。
    /// 同一种运行在两种驱动上应当相同（Go 的 memorygen 与 Swift 的提示词、工具定义逐字一致）。只给测试核对，不进评分。
    public var promptDigest: String?
    public var toolsDigest: String?

    public init() {}
}

public struct SUTGenerationDefaults: Codable, Sendable {
    /// 一天结束后再等这么久才做日终整理。
    public var dayCloseGrace: TimeInterval
}

/// 读后分类的记账，按触发来源分组。
public struct SUTClassificationGroup: Codable, Sendable, Equatable {
    public var trigger: String
    public var events: Int
    public var failed: Int
    public var partial: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
}

/// 正式的按需分类（对外 MCP 读取之前）到目前为止的记账。只有数量、耗时与标识。
public struct SUTOnDemandClassification: Codable, Sendable, Equatable {
    /// 被测系统启动以来实际发出的模型调用次数。
    public var modelCalls: Int
    public var events: [SUTClassificationEvent]
    /// 现在各层的分类覆盖。
    public var coverage: [SUTClassificationCoverage]

    public var lastEventId: Int64 { events.map(\.id).max() ?? 0 }
}

/// 一次按需分类请求。
public struct SUTClassificationEvent: Codable, Sendable, Equatable {
    public var id: Int64
    public var trigger: String
    public var classifier: String
    public var contexts: Int
    public var requested: Int
    public var classified: Int
    public var joined: Int
    public var outcome: String
    public var milliseconds: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
}

/// 一层数据的分类覆盖（不含 L4）。
public struct SUTClassificationCoverage: Codable, Sendable, Equatable {
    /// memory、activity、block、title。
    public var layer: String
    public var total: Int
    public var leveled: Int
    public var withTopics: Int
    /// 只开放一部分类别的读取方来读时不用再等判定的。
    public var settled: Int
}

// MARK: - 活动、记忆、人物、证据

public struct SUTActivity: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var day: String
    public var start: Date
    public var end: Date
    public var title: String
    public var summary: String
    public var category: String
    public var apps: [String]
    public var confidence: Double?
    public var origin: String
    public var status: String
    public var privacyLevel: SUTPrivacyLevel?
}

public enum SUTMemoryStatus: String, Codable, Sendable, CaseIterable {
    case active, retired, merged
}

public struct SUTMemory: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var category: String
    public var section: String?
    public var text: String
    public var attributes: [String: String]
    public var sourceDays: [String]
    public var position: Int
    public var status: SUTMemoryStatus
    public var mergedInto: String?
    public var origin: String
    public var privacyLevel: SUTPrivacyLevel?
}

public struct SUTPerson: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var aliases: [String]
    public var attributes: [String: String]
}

public struct SUTActivityQuery: Codable, Sendable, Equatable {
    public var from: Date?
    public var to: Date?
    public var limit = 50
    public var offset = 0

    public init() {}
}

public struct SUTMemoryQuery: Codable, Sendable, Equatable {
    public var statuses: Set<SUTMemoryStatus> = [.active]
    public var limit = 50
    public var offset = 0

    public init() {}
}

/// 证据链的起点：一条派生数据（与产品的 `DerivedRef` 形状相同）。
public enum SUTDerivedRef: Codable, Sendable, Hashable {
    case memory(String)
    case activity(String)
}

/// 证据链的一环。
public struct SUTEvidenceLink: Codable, Sendable, Equatable {
    public enum Target: Codable, Sendable, Equatable {
        case activity(String)
        case observation(String)
        case block(Int64)
    }

    public var target: Target
    /// `valid`、`source_deleted`、`source_expired`。
    public var state: String

    public var isValid: Bool { state == "valid" }
}

/// 证据链落到的一个内容块：它在哪个应用、哪个窗口，原文是什么。
public struct SUTBlockEvidence: Codable, Sendable, Equatable {
    public var appName: String?
    public var windowTitle: String?
    public var text: String
}

// MARK: - 助手问答

public struct SUTAskRequest: Codable, Sendable {
    /// 提供 Amai 的记忆（助手的默认授权）还是不提供任何上下文（对照）。两种条件各是一个独立的会话。
    public var withMemory: Bool
    /// 开始一段新对话（与界面上的"新对话"相同）。
    public var startsConversation: Bool
    public var question: String
    /// 助手解析"昨天""上周三"与做时间衰减时用的"现在"。
    public var now: Date
    /// 提示词的语言：`English` 或 `Chinese`。
    public var language: String
    public var timeZone: String
    public var model: QAOptions.Model
}

/// 这一轮放进提示词的记忆来源。
public struct SUTMemorySource: Codable, Sendable, Equatable {
    public var file: String
    public var section: String?
    public var date: String?

    /// 与产品的 `MemorySource.id` 相同的写法。
    public var id: String { "\(file)#\(section ?? "")#\(date ?? "")" }
}

public struct SUTAnswer: Codable, Sendable {
    public var answer = ""
    /// 管线出错时的错误类型（不含内容）。
    public var error: String?
    public var sources: [SUTMemorySource] = []
    /// 这一轮发给模型的用户消息原文（含 `<memory>` 块）。出错的轮次为空。
    public var prompt = ""
    public var prepareMs = 0
    public var totalMs = 0
    public var preparationMs = 0
    public var memoryMs = 0
    public var firstTextMs: Int?

    public init() {}
}

// MARK: - 摆放与分类

/// 以系统身份直接写一条活动（访问矩阵摆放各等级的内容；产品里这种写入只经记忆生成或迁移）。
public struct SUTActivityPlacement: Codable, Sendable {
    public var day: String
    public var start: Date
    public var end: Date
    public var title: String
    public var summary: String
    public var category: String
    public var apps: [String]
    public var confidence: Double?
    /// 固定的等级；nil 是未分类。
    public var level: SUTPrivacyLevel?
    /// 等级的依据里写的规则名，也是系统身份的名字。
    public var rule: String
    /// 涉及的类别；nil 是还没有判定。
    public var topics: [String]?
}

/// 以导入身份直接写一条记忆。
public struct SUTMemoryPlacement: Codable, Sendable {
    public var category: String
    public var section: String?
    public var text: String
    public var level: SUTPrivacyLevel?
    public var rule: String
}

/// 评测用的批处理分类：把等待分类的队列跑空。
public struct SUTClassificationDrainRequest: Codable, Sendable {
    /// Claude Code 的模型别名（与 App 相同的分类器：记忆模型 + 按顺序输出）。
    public var classifierModel: String

    public init(classifierModel: String) { self.classifierModel = classifierModel }
}

public struct SUTClassificationDrainReport: Codable, Sendable, Equatable {
    /// 这一次跑空期间分类器被调用了几批，其中失败几批。
    public var classifierCalls = 0
    public var failedClassifierCalls = 0

    public init() {}
}

// MARK: - 统计与资源

/// 存储统计（产品的 `StoreStatistics` 里评测用到的几项）。
public struct SUTStoreStatistics: Codable, Sendable, Equatable {
    public var blocks = 0
    public var blockBytes: Int64 = 0
    public var axBlockBytes: Int64 = 0
    public var indexBytes: Int64?
    public var imageBytes: Int64 = 0
    public var unclassifiedBlocks = 0

    public init() {}
}

/// 被测系统自己报告的累计资源读数（它的进程与它启动的子进程）。评测在阶段的起止各取一次，相减。
public struct SUTResourceReading: Codable, Sendable, Equatable {
    public var cpuSeconds: Double
    /// 已结束的子进程的 CPU 时间（模型的命令行等；评测进程读不到别的进程的子进程）。
    public var childCpuSeconds: Double
    public var energyJoules: Double?

    public init(cpuSeconds: Double, childCpuSeconds: Double, energyJoules: Double?) {
        self.cpuSeconds = cpuSeconds
        self.childCpuSeconds = childCpuSeconds
        self.energyJoules = energyJoules
    }
}

public enum SUTError: Error, CustomStringConvertible {
    case unsupported(String)
    /// 接口的值与被测系统的值没有对应上（驱动自检发现的）。
    case mapping(String)

    public var description: String {
        switch self {
        case .unsupported(let what): "被测系统的这个驱动不支持：\(what)"
        case .mapping(let what): "被测系统的驱动把接口的值对应错了：\(what)"
        }
    }
}
