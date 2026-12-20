import AmaiCore
import Foundation

// 派生数据（活动记录、长期记忆）、用户笔记、来源关联与运行记录的数据契约。
// 感知数据的契约在 StoreModels.swift。

// MARK: - 写入者

/// 一次写入是谁做的。写进 `origin` / `changed_by` / `created_by`，并决定用户修改保护是否生效：
/// 只有 `.user` 能改写用户创建、修改或确认过的内容，其余写入者一律按"非用户"对待。
public enum WriteAuthor: Sendable, Hashable {
    /// 用户本人（界面上的创建、编辑、删除）。
    case user
    /// 某次 Agent 运行。
    case agent(run: String)
    /// 从旧的 Markdown 记忆导入。
    case importer
    /// 不经模型的代码路径，标识原样写入：`rule:idle`、`rule:privacy`、`fallback:overview`、`legacy:extraction`。
    /// 只用于活动记录与来源关联；长期记忆的来源只有用户、Agent 与导入。
    case system(String)

    public var storageValue: String {
        switch self {
        case .user: "user"
        case .agent(let run): "agent:\(run)"
        case .importer: "import"
        case .system(let name): name
        }
    }

    var isUser: Bool { self == .user }
}

/// 笔记的写入者。Agent 不能写笔记，所以类型上就没有这个选项。
public enum NoteAuthor: String, Sendable {
    case user
    case importer = "import"
    /// 导入的日终摘要：旧 daily 文件里 `amai:digest` 区块的正文。它由系统生成，不是用户写下的内容，
    /// 只能放在某一天的范围里（`NoteScope.day`）。读取方用 `NoteRecord.isDayDigest` 把它与当天的用户笔记分开。
    case importedDigest = "import:digest"

    /// 日终摘要的 `origin` 是 `digest`，或以 `:digest` 结尾（`import:digest`；之后由日终 Agent 生成的摘要用另一个前缀）。
    public static let digestOriginSuffix = "digest"

    /// 这个 `origin` 是不是日终摘要。
    public static func isDigestOrigin(_ origin: String) -> Bool {
        origin == digestOriginSuffix || origin.hasSuffix(":" + digestOriginSuffix)
    }
}

// MARK: - 隐私等级

/// 写入方给出的等级（方案 §4.9）：记忆生成的模型为它写下的活动或记忆声明的 L0–L3 分类。
/// 存储层把它存为下限，再与关键证据里已有的等级取高，所以最终的等级不会低于它，也不会低于证据。
public struct PrivacyFloor: Sendable, Equatable {
    /// 声明的等级（L0–L3）；没有声明时为 nil。
    public var level: PrivacyLevel?
    /// 保留字段，不再起作用：早先的设计用它表示"运行期间读到过未分类的内容"并让派生数据也成为未分类。
    public var unclassified: Bool

    public init(level: PrivacyLevel? = nil, unclassified: Bool = false) {
        self.level = level
        self.unclassified = unclassified
    }

    /// 写入之前什么都没有读过。
    public static let none = PrivacyFloor()
}

/// 写入一条派生数据时它的等级从哪里来。
public enum DerivedPrivacy: Sendable, Equatable {
    /// 继承：等级 = 下限与全部有效关键证据的最高者，由存储层在写入时算出，并在来源的等级变化时重新计算。
    /// Agent 的写入只能用这一种：调用方给出的是模型声明的等级（作为下限），存储层再与证据取高，所以无法写出比证据更低的等级。
    case inherited(floor: PrivacyFloor)
    /// 明确给定，不随来源变化：导入时按规则给的初值（`rule:migration`）、用户新建时自己选的（`user`）。
    case fixed(PrivacyVerdict)
}

// MARK: - 活动记录

public enum ActivityStatus: String, Sendable {
    /// 还在进行，后续的运行可以延续它（改时间范围、标题、摘要），标识不变。
    case open
    case closed
}

public struct ActivityWrite: Sendable, Equatable {
    /// 稳定标识（UUID）。nil 表示新建并由存储层生成；导入旧片段时传入原 UUID。
    public var id: String?
    /// 所属的日期（yyyy-MM-dd）。跨时区与跨午夜怎么归属由调用方决定。
    public var day: String
    public var start: Date
    public var end: Date
    public var title: String
    public var summary: String
    public var category: String
    /// 涉及的应用 bundle id，按首次出现顺序。
    public var apps: [String]
    public var confidence: Double?
    public var status: ActivityStatus
    /// 新建时生效；非用户的更新只会并入下限，不会让等级降低；用户自己的更新不改变等级。
    public var privacy: DerivedPrivacy

    public init(
        id: String? = nil, day: String, start: Date, end: Date, title: String, summary: String, category: String,
        apps: [String] = [], confidence: Double? = nil, status: ActivityStatus = .closed, privacy: DerivedPrivacy
    ) {
        self.id = id
        self.day = day
        self.start = start
        self.end = end
        self.title = title
        self.summary = summary
        self.category = category
        self.apps = apps
        self.confidence = confidence
        self.status = status
        self.privacy = privacy
    }
}

public enum ActivityWriteOutcome: Sendable, Equatable {
    case created(id: String)
    case updated(id: String)
    /// 与已有的记录完全相同，没有任何改动。
    case unchanged(id: String)
    /// 这条活动被用户修改过：只接受了时间范围的延长与新的来源关联，标题、摘要等保持用户的版本。
    /// `reason` 可以原样回给模型。
    case userEditKept(id: String, reason: String)
    /// 时间范围与用户已删除的时间段重叠，没有写入。
    case tombstoned

    /// 写入（或保留）的活动的标识；被墓碑挡下时为 nil。
    public var id: String? {
        switch self {
        case .created(let id), .updated(let id), .unchanged(let id), .userEditKept(let id, _): id
        case .tombstoned: nil
        }
    }
}

public struct ActivityQuery: Sendable, Equatable {
    /// 与 [from, to] 有重叠的活动。
    public var from: Date?
    public var to: Date?
    public var day: String?
    public var categories: [String] = []
    public var keywords: String?
    public var match: ObservationQuery.Match = .all
    public var limit = 50
    public var offset = 0

    public init() {}
}

public struct ActivityRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let day: String
    public let start: Date
    public let end: Date
    public let title: String
    public let summary: String
    public let category: String
    public let apps: [String]
    public let confidence: Double?
    public let origin: String
    public let status: ActivityStatus
    public let userEditedAt: Date?
    public let privacyLevel: PrivacyLevel?
    public let privacyBasis: PrivacyBasis?
    public let createdAt: Date
    public let updatedAt: Date
}

// MARK: - 长期记忆

public enum MemoryStatus: String, Sendable, CaseIterable {
    case active
    /// 撤下：不再有效，行保留。
    case retired
    /// 被合并进另一条，`mergedInto` 指向保留的那条。
    case merged
}

public struct MemoryWrite: Sendable, Equatable {
    /// 分区名：general | work | goals | social | health | finance。
    public var category: String
    public var section: String?
    public var text: String
    /// 结构化字段（如财务的金额与币种）。
    public var attributes: [String: String]
    /// 旧数据只有来源日期，没有可解析的来源关联。
    public var sourceDays: [String]
    public var privacy: DerivedPrivacy

    public init(
        category: String, section: String? = nil, text: String, attributes: [String: String] = [:],
        sourceDays: [String] = [], privacy: DerivedPrivacy
    ) {
        self.category = category
        self.section = section
        self.text = text
        self.attributes = attributes
        self.sourceDays = sourceDays
        self.privacy = privacy
    }
}

public struct MemoryCreation: Sendable, Equatable {
    public let id: String
    /// 同一分区里已经有一条文字完全相同的有效记忆：没有新建，返回的是它的标识，新的来源已并入。
    public let alreadyExisted: Bool
}

/// 对一条记忆的修改。没有给出的字段保持不变。
public struct MemoryChange: Sendable, Equatable {
    public enum Section: Sendable, Equatable {
        case unchanged
        /// 移到另一个小节（nil 表示不属于任何小节），排在该小节的末尾。
        case moved(to: String?)
    }

    public var text: String?
    public var section: Section
    public var attributes: [String: String]?
    /// 非用户的改写并入这条记忆的下限（等级只升不降）；用户自己的修改不改变等级。
    public var floor: PrivacyFloor

    public init(text: String? = nil, section: Section = .unchanged, attributes: [String: String]? = nil, floor: PrivacyFloor = .none) {
        self.text = text
        self.section = section
        self.attributes = attributes
        self.floor = floor
    }
}

public struct MemoryQuery: Sendable, Equatable {
    /// 不带关键词时结果的顺序。带关键词时一律按相关度。
    public enum Order: Sendable, Equatable {
        /// 按分区、小节与小节内的顺序（默认）。
        case structure
        /// 按最近一次内容变化的时间，新的在前（界面上的"最近的变化"）。
        case recentlyUpdated
    }

    /// 空表示全部分区。下游 Agent 只会得到有授权的分区；一个都没有授权时抛 `StoreError.accessDenied`。
    public var categories: [String] = []
    /// 小节名，精确匹配；nil 表示不限。
    public var section: String?
    public var statuses: Set<MemoryStatus> = [.active]
    public var keywords: String?
    public var match: ObservationQuery.Match = .all
    public var order: Order = .structure
    public var limit = 50
    public var offset = 0

    public init() {}
}

public struct MemoryRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let category: String
    public let section: String?
    public let text: String
    public let attributes: [String: String]
    public let sourceDays: [String]
    public let position: Int
    public let status: MemoryStatus
    public let mergedInto: String?
    public let origin: String
    public let confirmedAt: Date?
    public let userEditedAt: Date?
    public let privacyLevel: PrivacyLevel?
    public let privacyBasis: PrivacyBasis?
    public let createdAt: Date
    public let updatedAt: Date

    /// 受用户修改保护：非用户的写入不能改写、撤下、删除或合并它。
    public var isUserProtected: Bool {
        origin == WriteAuthor.user.storageValue || userEditedAt != nil || confirmedAt != nil
    }
}

/// 一次修改**之前**的版本。`changedBy` 与 `changedAt` 是把它替换掉的那次修改。
public struct MemoryRevision: Sendable, Equatable {
    public let memoryId: String
    public let text: String
    public let attributes: [String: String]
    public let section: String?
    public let status: MemoryStatus
    public let changedBy: String
    public let changedAt: Date
}

// MARK: - 笔记

/// 笔记所在的位置：某个分区，或某一天。访问范围与所在位置相同（分区的笔记按该分区授权，某一天的按活动记录授权）。
public enum NoteScope: Sendable, Hashable {
    case category(String)
    /// yyyy-MM-dd
    case day(String)

    public var storageValue: String {
        switch self {
        case .category(let name): name
        case .day(let day): "daily:\(day)"
        }
    }

    public init?(storageValue: String) {
        if storageValue.hasPrefix("daily:") {
            self = .day(String(storageValue.dropFirst(6)))
        } else if !storageValue.isEmpty {
            self = .category(storageValue)
        } else {
            return nil
        }
    }

    var accessScope: AccessScope {
        switch self {
        case .category(let name): .memory(name)
        case .day: .activity
        }
    }
}

public struct NoteRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let scope: NoteScope
    /// 用户写下的原文，逐字节保存。
    public let body: String
    public let position: Int
    public let origin: String
    public let privacyLevel: PrivacyLevel?
    public let privacyBasis: PrivacyBasis?
    public let createdAt: Date
    public let updatedAt: Date

    /// 这条笔记是某一天的日终摘要，不是用户手写的内容。只凭主数据库里的 `scope` 与 `origin` 判断。
    public var isDayDigest: Bool {
        if case .day = scope { return NoteAuthor.isDigestOrigin(origin) }
        return false
    }
}

// MARK: - 来源关联

public enum LinkRole: String, Sendable {
    /// Agent 明确引用的关键证据。决定派生数据的等级，也决定来源被用户删除时它是否一并删除。
    case key
    /// 由代码按"时间范围 + 窗口"解析出的覆盖范围。
    case coverage
}

public enum LinkState: String, Sendable {
    case valid
    /// 来源被用户主动删除。
    case sourceDeleted = "source_deleted"
    /// 来源到了保留期限。
    case sourceExpired = "source_expired"
}

/// 关联的起点：一条派生数据。
public enum DerivedRef: Sendable, Hashable {
    case memory(String)
    case activity(String)

    var kind: String {
        switch self {
        case .memory: "memory"
        case .activity: "activity"
        }
    }

    public var id: String {
        switch self {
        case .memory(let id), .activity(let id): id
        }
    }
}

/// 关联的终点：证据。允许的方向只有 记忆 → 活动、记忆 → 感知数据 / 内容块、活动 → 感知数据 / 内容块。
public enum EvidenceTarget: Sendable, Hashable {
    case activity(String)
    /// `observation.id`
    case observation(String)
    /// `block.id`
    case block(Int64)

    public var kind: String {
        switch self {
        case .activity: "activity"
        case .observation: "observation"
        case .block: "block"
        }
    }

    public var storageId: String {
        switch self {
        case .activity(let id), .observation(let id): id
        case .block(let id): String(id)
        }
    }

    public init?(kind: String, storageId: String) {
        switch kind {
        case "activity": self = .activity(storageId)
        case "observation": self = .observation(storageId)
        case "block":
            guard let id = Int64(storageId) else { return nil }
            self = .block(id)
        default: return nil
        }
    }
}

public struct LinkWrite: Sendable, Hashable {
    public var target: EvidenceTarget
    public var role: LinkRole

    public init(_ target: EvidenceTarget, role: LinkRole = .key) {
        self.target = target
        self.role = role
    }
}

public struct EvidenceLink: Sendable, Equatable {
    public let target: EvidenceTarget
    public let role: LinkRole
    public let state: LinkState
    public let createdBy: String
    public let createdAt: Date
}

public struct EvidenceList: Sendable, Equatable {
    /// 访问主体可以看到的证据：关键证据在前。
    public let links: [EvidenceLink]
    /// 还有多少条证据因权限没有返回。只告诉用户本人与 Amai 自己的引擎；对下游 Agent 为 nil，不透露还有多少看不到的东西。
    public let hiddenCount: Int?
}

/// 反向查询的一条结果：谁引用了某个证据。
public struct DerivedReference: Sendable, Equatable {
    public let source: DerivedRef
    /// 它实际指向的终点。查询一条感知数据时，也会返回指向其中某个内容块的关联。
    public let target: EvidenceTarget
    public let role: LinkRole
    public let state: LinkState
}

// MARK: - 生命周期

/// 删除或过期感知数据时，派生数据受到的影响（只有数量）。
public struct DerivedErasure: Sendable, Equatable {
    /// 状态被改为 `source_deleted` / `source_expired` 的关联数。
    public var links = 0
    /// 全部关键证据都被删除、因而一并删除的活动与记忆（只在用户主动删除时发生）。
    public var deletedActivities = 0
    public var deletedMemories = 0
    /// 失去了一部分证据但保留下来的活动与记忆。
    public var retainedActivities = 0
    public var retainedMemories = 0
    /// 只来自被删内容、因而一并删除的人物档案（只在用户主动删除时发生）。
    public var deletedPeople = 0

    public init() {}
}

/// `erase` 与 `purgeObservations` 的结果：感知数据部分（原有的 `EraseReport`）加上派生数据受到的影响。
/// `EraseReport` 定义在 StoreModels.swift；之后可以把 `derived` 直接并进 `EraseReport`，取消这一层。
public struct EraseOutcome: Sendable, Equatable {
    public var report: EraseReport
    public var derived: DerivedErasure

    public init(report: EraseReport = EraseReport(), derived: DerivedErasure = DerivedErasure()) {
        self.report = report
        self.derived = derived
    }

    public var captures: Int { report.captures }
    public var observations: Int { report.observations }
    public var blocks: Int { report.blocks }
}

/// 用户确认删除一个时间段之前看到的预览。与实际删除走同一段代码，结果一致。
public struct ErasePreview: Sendable, Equatable {
    public struct Item: Sendable, Hashable, Identifiable {
        public let id: String
        /// 活动的标题，或记忆的文字。
        public let text: String
    }

    /// 将被删除的感知数据（数量与 `erase` 的返回值相同）。
    public var report = EraseReport()
    public var deletedActivities: [Item] = []
    public var deletedMemories: [Item] = []
    public var retainedActivities: [Item] = []
    public var retainedMemories: [Item] = []
    /// 将被一并删除的人物档案（标识与名称）：全部来源都在被删的时间段里，名下也没有保留下来的记忆。
    public var deletedPeople: [Item] = []

    public init() {}
}

// MARK: - 运行记录

public enum AgentRunStatus: String, Sendable {
    case running
    case completed
    case maxSteps = "max_steps"
    case budget
    case timeout
    case cancelled
    case failed
}

public struct AgentRunStart: Sendable, Equatable {
    public var id: String
    /// 运行模式，如 incremental | daily。
    public var mode: String
    public var rangeStart: Date?
    public var rangeEnd: Date?
    public var executor: String
    public var model: String?
    public var promptDigest: String?
    public var toolsDigest: String?

    public init(
        id: String, mode: String, rangeStart: Date? = nil, rangeEnd: Date? = nil, executor: String,
        model: String? = nil, promptDigest: String? = nil, toolsDigest: String? = nil
    ) {
        self.id = id
        self.mode = mode
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.executor = executor
        self.model = model
        self.promptDigest = promptDigest
        self.toolsDigest = toolsDigest
    }
}

public struct AgentRunFinish: Sendable, Equatable {
    public var status: AgentRunStatus
    public var steps: Int
    public var inputTokens: Int
    public var outputTokens: Int
    /// 这次运行读到过的内容的最高等级（只用于审计，不再决定派生数据的等级）。不记录读到的内容本身。
    public var read: PrivacyFloor
    /// 失败的类别或状态说明。不得包含屏幕文字、记忆内容或模型输出。
    public var error: String?
    /// 诊断记录（JSON）：逐步用量、工具调用与执行器事件的时间线。与 `error` 相同，不得包含内容。
    public var diagnostics: String?

    public init(
        status: AgentRunStatus, steps: Int = 0, inputTokens: Int = 0, outputTokens: Int = 0,
        read: PrivacyFloor = .none, error: String? = nil, diagnostics: String? = nil
    ) {
        self.status = status
        self.steps = steps
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.read = read
        self.error = error
        self.diagnostics = diagnostics
    }
}

public struct AgentRunRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let mode: String
    public let rangeStart: Date?
    public let rangeEnd: Date?
    public let executor: String
    public let model: String?
    public let promptDigest: String?
    public let toolsDigest: String?
    public let status: AgentRunStatus
    public let steps: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let read: PrivacyFloor
    public let startedAt: Date
    public let finishedAt: Date?
    public let error: String?
    public var diagnostics: String? = nil
}

/// 一次写入类操作的结果：接受了，还是被拒绝以及原因。
public struct AgentRunWrite: Sendable, Equatable {
    /// memory | activity | link
    public var targetKind: String
    /// 被拒绝的新建没有标识。
    public var targetId: String?
    /// create | update | retire | delete | merge | link …
    public var operation: String
    public var accepted: Bool
    /// 拒绝的原因（规则名与标识）。不得包含被拒绝的内容本身：删除时间段时这里不会被清理。
    public var rejectReason: String?

    public init(targetKind: String, targetId: String?, operation: String, accepted: Bool, rejectReason: String? = nil) {
        self.targetKind = targetKind
        self.targetId = targetId
        self.operation = operation
        self.accepted = accepted
        self.rejectReason = rejectReason
    }
}

// MARK: - 统计

/// 派生数据的数量统计。只有数量。
public struct DerivedStatistics: Sendable, Equatable {
    public var activities = 0
    /// 各分区有效（active）的记忆数。
    public var activeMemoriesByCategory: [String: Int] = [:]
    /// 全部状态的记忆行数（含撤下与被合并的）。
    public var memories = 0
    public var notes = 0
    public var links = 0
    public var validLinks = 0
    public var sourceDeletedLinks = 0
    public var sourceExpiredLinks = 0
    /// 没有等级的派生数据：对下游 Agent 不可见。
    public var unclassifiedActivities = 0
    public var unclassifiedMemories = 0
    /// 有效的人物档案数，与它们同记忆之间的有效关联数。
    public var people = 0
    public var personLinks = 0

    public init() {}
}
