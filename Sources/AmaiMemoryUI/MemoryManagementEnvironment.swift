// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import enum AmaiCore.MemoryLanguage
import enum AmaiCore.PrivacyBasis
import enum AmaiCore.PrivacyLevel
import struct AmaiCore.PrivacyVerdict
import AmaiMemoryMigration
import AmaiStore
import Foundation

// MARK: - 与 App 之间的接口

/// 记忆页、活动页与导出用到的主数据库操作（refactor-plan P6）。
///
/// 这是用户本人的界面：读取一律以 `AccessPrincipal.owner` 进行，写入一律记为 `WriteAuthor.user` / `NoteAuthor.user`，
/// 调整的等级一律记为用户设定（basis `user`）。用户修改保护与墓碑规则都由存储层执行，这里不绕过。
///
/// 和感知数据页一样用闭包注入：App 可以在写入之后接上自己的步骤（例如切换之后重新生成 Markdown 导出），
/// 数据库没打开时换成 `unavailable`，测试里可以换成会失败的实现。
public struct MemoryManagementEnvironment: Sendable {
    /// 切换到"主数据库是真相"之前为 true：页面只能预览，所有编辑类操作被拒绝（refactor-plan §9 第 5 步）。
    /// 切换之后由 App 以 false 重建视图模型。
    public var isPreview: Bool

    // 记忆
    public var searchMemories: @Sendable (MemoryQuery) async throws -> [MemoryRecord]
    public var memory: @Sendable (_ id: String) async throws -> MemoryRecord?
    public var createMemory: @Sendable (MemoryWrite) async throws -> MemoryCreation
    public var updateMemory: @Sendable (_ id: String, MemoryChange) async throws -> Bool
    public var confirmMemory: @Sendable (_ id: String) async throws -> Void
    public var retireMemory: @Sendable (_ id: String) async throws -> Bool
    public var deleteMemory: @Sendable (_ id: String) async throws -> Bool
    public var setMemoryPrivacy: @Sendable (_ id: String, PrivacyLevel) async throws -> Void
    /// 历史版本，从旧到新。只有用户本人可读。
    public var memoryRevisions: @Sendable (_ id: String) async throws -> [MemoryRevision]
    /// 此前被合并进这条记忆的旧条目（删除时一并删除）。
    public var mergedMemories: @Sendable (_ id: String) async throws -> [MemoryRecord]

    // 活动
    /// 某一天（yyyy-MM-dd）的全部活动，顺序不限。
    public var activities: @Sendable (_ day: String) async throws -> [ActivityRecord]
    public var activity: @Sendable (_ id: String) async throws -> ActivityRecord?
    public var saveActivity: @Sendable (ActivityWrite) async throws -> ActivityWriteOutcome
    public var deleteActivity: @Sendable (_ id: String) async throws -> Bool
    public var setActivityPrivacy: @Sendable (_ id: String, PrivacyLevel) async throws -> Void

    // 笔记
    public var notes: @Sendable (NoteScope) async throws -> [NoteRecord]
    public var createNote: @Sendable (NoteScope, _ body: String, PrivacyLevel) async throws -> String
    public var updateNote: @Sendable (_ id: String, _ body: String) async throws -> Void
    public var deleteNote: @Sendable (_ id: String) async throws -> Bool
    public var setNotePrivacy: @Sendable (_ id: String, PrivacyLevel) async throws -> Void

    // 证据
    public var evidence: @Sendable (DerivedRef) async throws -> EvidenceList?
    /// 把一条证据的终点读成界面上能显示的样子。终点已不存在时返回 nil。
    public var describeEvidence: @Sendable (EvidenceTarget) async throws -> EvidenceDescription?
    /// 跳到证据对应的活动或感知数据。由 App 实现（切换侧栏页面并选中）；为 nil 时界面不显示跳转按钮。
    public var openEvidence: (@MainActor @Sendable (EvidenceDestination) -> Void)?

    // 导出
    /// 把记忆、活动与笔记导出为 Markdown 到用户选择的目录；`replacing` 是用户同意替换的冲突文件（相对路径）。
    public var exportMarkdown: @Sendable (_ directory: URL, _ replacing: Set<String>) async throws -> ExportReport
    public var exportJSON: @Sendable (_ directory: URL) async throws -> JSONExportReport
    /// 不允许导出到这些目录或它们里面（Amai 自己的记忆目录）：导出的冲突副本、JSON 文件不应混进正在使用的记忆。
    public var reservedExportDirectories: [URL]

    public var now: @Sendable () -> Date

    // 活动页的截图、检索与状态。都是可选的：没有提供时（主数据库不可用、测试里不关心）界面不显示对应的内容，
    // 不会把"没有提供"表现成"没有数据"。
    /// 按关键词检索全部日期的活动，新的在前。
    public var searchActivities: (@Sendable (_ keywords: String) async throws -> [ActivityRecord])? = nil
    /// 这段时间里保存了截图的屏幕记录，均匀抽取至多 `limit` 条。
    public var frames: (@Sendable (_ from: Date, _ to: Date, _ limit: Int) async throws -> [ObservationFrame])? = nil
    /// 读一条屏幕记录保存的截图（已脱敏）。
    public var image: (@Sendable (_ observationId: String, _ maxHeight: Int) async throws -> ObservationImage?)? = nil
    /// 这段时间里最新一条屏幕记录的时刻；没有时为 nil。用来判断"有屏幕记录、还没整理成活动"。
    public var latestObservation: (@Sendable (_ from: Date, _ to: Date) async throws -> Date?)? = nil
    /// 采集与记忆生成的运行状态，由 App 提供。为 nil 时活动页只按数据本身判断。
    public var recordingStatus: (@Sendable () async -> RecordingStatus?)? = nil

    /// 人物（ADR-0016）的读写。为 nil 时社交分类按小节显示，记忆详情里没有"相关人物"。
    public var people: PeopleEnvironment? = nil

    /// 真实实现：包一层主数据库。
    /// - Parameters:
    ///   - markdownLanguage: Markdown 导出的标题与小节用哪种语言写出（与记忆语言设置相同）。
    ///   - timeZone: daily 文件按哪个时区分日。
    ///   - reservedExportDirectories: Amai 的记忆目录。
    public static func database(
        _ database: AmaiDatabase, isPreview: Bool, markdownLanguage: MemoryLanguage, timeZone: TimeZone = .current,
        reservedExportDirectories: [URL] = [], openEvidence: (@MainActor @Sendable (EvidenceDestination) -> Void)? = nil
    ) -> MemoryManagementEnvironment {
        var env = MemoryManagementEnvironment(
            isPreview: isPreview,
            searchMemories: { try await database.searchMemories($0, as: .owner) },
            memory: { try await database.memory(id: $0, as: .owner) },
            createMemory: { try await database.createMemory($0, by: .user) },
            updateMemory: { id, change in try await database.updateMemory(id: id, change, by: .user) },
            confirmMemory: { try await database.confirmMemory(id: $0) },
            retireMemory: { try await database.retireMemory(id: $0, by: .user) },
            deleteMemory: { try await database.deleteMemory(id: $0, by: .user) },
            setMemoryPrivacy: { id, level in try await database.setMemoryPrivacy(id: id, level: level) },
            memoryRevisions: { try await database.memoryRevisions(id: $0, as: .owner) },
            mergedMemories: { try await database.memoriesMerged(into: $0, as: .owner) },
            activities: { day in
                var query = ActivityQuery()
                query.day = day
                query.limit = 500
                var all: [ActivityRecord] = []
                while true {
                    query.offset = all.count
                    let page = try await database.searchActivities(query, as: .owner)
                    all += page
                    if page.count < query.limit { return all }
                }
            },
            activity: { try await database.activity(id: $0, as: .owner) },
            saveActivity: { try await database.upsertActivity($0, by: .user) },
            deleteActivity: { try await database.deleteActivity(id: $0, by: .user) },
            setActivityPrivacy: { id, level in try await database.setActivityPrivacy(id: id, level: level) },
            notes: { try await database.notes(scope: $0, as: .owner) },
            createNote: { scope, body, level in
                try await database.createNote(scope: scope, body: body, privacy: PrivacyVerdict(level: level, basis: .user), by: .user)
            },
            updateNote: { id, body in try await database.updateNote(id: id, body: body, by: .user) },
            deleteNote: { try await database.deleteNote(id: $0, by: .user) },
            setNotePrivacy: { id, level in try await database.setNotePrivacy(id: id, level: level) },
            evidence: { try await database.evidence(of: $0, as: .owner) },
            describeEvidence: { target in
                switch target {
                case .activity(let id):
                    return try await database.activity(id: id, as: .owner).map(EvidenceDescription.activity)
                case .observation(let id):
                    guard let detail = try await database.observation(id: id, as: .owner) else { return nil }
                    let lines = (detail.blocks.isEmpty ? detail.axBlocks : detail.blocks).prefix(3).map(\.text)
                    return .observation(ObservationEvidence(
                        id: detail.id, wallTime: detail.wallTime, appName: detail.appName ?? detail.bundleId,
                        windowTitle: detail.windowTitle, excerpt: lines.joined(separator: " · ")
                    ))
                case .block(let id):
                    return try await database.blockEvidence(id: id, as: .owner).map(EvidenceDescription.block)
                }
            },
            openEvidence: openEvidence,
            exportMarkdown: { directory, replacing in
                let exporter = MemoryExporter(
                    database: database, root: directory, language: markdownLanguage,
                    ledger: MemoryMigrationLedger(database: database), timeZone: timeZone
                )
                return try await exporter.run(replacing: replacing)
            },
            exportJSON: { directory in
                try await MemoryJSONExporter(database: database).write(to: directory, timeZone: timeZone)
            },
            reservedExportDirectories: reservedExportDirectories,
            now: { Date() }
        )
        env.searchActivities = { keywords in
            var query = ActivityQuery()
            query.keywords = keywords
            query.limit = 100
            return try await database.searchActivities(query, as: .owner)
        }
        env.frames = { from, to, limit in try await database.observationFrames(from: from, to: to, limit: limit, as: .owner) }
        env.image = { id, maxHeight in try await database.observationImage(id: id, as: .owner, maxHeight: maxHeight) }
        env.latestObservation = { from, to in
            var query = ObservationQuery()
            query.from = from
            query.to = to
            query.limit = 1
            // 检索结果按末次出现时间从新到旧。
            return try await database.searchObservations(query, as: .owner).first?.lastSeen
        }
        env.people = .database(database)
        return env
    }

    /// 在删除记忆、删除活动之后接上 App 的清理步骤（助手的检索索引里有它们的正文，要一并清掉）。
    ///
    /// 清理在主数据库的删除完成之后进行：它失败时错误照样报给界面，但删除已经生效，不会回滚。
    /// 笔记与人物不进检索索引，删除它们不需要这一步；撤下不是删除，也不需要。
    public func cleaningUpAfterDeletion(_ cleanup: @escaping @Sendable () async throws -> Void) -> MemoryManagementEnvironment {
        var env = self
        let deleteMemory = self.deleteMemory
        let deleteActivity = self.deleteActivity
        env.deleteMemory = { id in
            let deleted = try await deleteMemory(id)
            try await cleanup()
            return deleted
        }
        env.deleteActivity = { id in
            let deleted = try await deleteActivity(id)
            try await cleanup()
            return deleted
        }
        return env
    }

    /// 主数据库没有打开时使用：每个操作都报同一个错误，界面显示"不可用"而不是"没有数据"。
    public static func unavailable(_ reason: ObservationStoreUnavailable, isPreview: Bool) -> MemoryManagementEnvironment {
        MemoryManagementEnvironment(
            isPreview: isPreview,
            searchMemories: { _ in throw reason }, memory: { _ in throw reason }, createMemory: { _ in throw reason },
            updateMemory: { _, _ in throw reason }, confirmMemory: { _ in throw reason }, retireMemory: { _ in throw reason },
            deleteMemory: { _ in throw reason }, setMemoryPrivacy: { _, _ in throw reason }, memoryRevisions: { _ in throw reason },
            mergedMemories: { _ in throw reason },
            activities: { _ in throw reason }, activity: { _ in throw reason }, saveActivity: { _ in throw reason },
            deleteActivity: { _ in throw reason }, setActivityPrivacy: { _, _ in throw reason },
            notes: { _ in throw reason }, createNote: { _, _, _ in throw reason }, updateNote: { _, _ in throw reason },
            deleteNote: { _ in throw reason }, setNotePrivacy: { _, _ in throw reason },
            evidence: { _ in throw reason }, describeEvidence: { _ in throw reason }, openEvidence: nil,
            exportMarkdown: { _, _ in throw reason }, exportJSON: { _ in throw reason }, reservedExportDirectories: [],
            now: { Date() }
        )
    }
}

// MARK: - 运行状态

/// 活动页用来区分"没有活动""已暂停记录""还没整理完"的运行状态。只有状态，没有内容。
public struct RecordingStatus: Sendable, Equatable {
    /// 现在没有在记录屏幕（用户暂停，或采集没有运行）。
    public var isPaused: Bool
    /// 记忆生成是否开启：关闭时屏幕记录不会被整理成活动。
    public var generationEnabled: Bool
    /// 记忆生成已经整理到的时刻；不知道时为 nil。
    public var processedUntil: Date?

    public init(isPaused: Bool, generationEnabled: Bool, processedUntil: Date? = nil) {
        self.isPaused = isPaused
        self.generationEnabled = generationEnabled
        self.processedUntil = processedUntil
    }
}

// MARK: - 证据

/// 一条感知数据作为证据时显示的内容。
public struct ObservationEvidence: Sendable, Equatable {
    public let id: String
    public let wallTime: Date
    public let appName: String?
    public let windowTitle: String?
    /// 前几个内容块的文字。这是用户本人的界面，可以显示原文。
    public let excerpt: String

    public init(id: String, wallTime: Date, appName: String?, windowTitle: String?, excerpt: String) {
        self.id = id
        self.wallTime = wallTime
        self.appName = appName
        self.windowTitle = windowTitle
        self.excerpt = excerpt
    }
}

/// 证据终点在界面上的样子。
public enum EvidenceDescription: Sendable, Equatable {
    case activity(ActivityRecord)
    case observation(ObservationEvidence)
    case block(BlockEvidence)

    /// 点击后跳到哪里。内容块跳到它最近出现的那条感知数据；已经没有感知数据引用它时不能跳。
    var destination: EvidenceDestination? {
        switch self {
        case .activity(let record): .activity(id: record.id, day: record.day)
        case .observation(let observation): .observation(id: observation.id, wallTime: observation.wallTime)
        case .block(let block):
            if let id = block.observationId, let time = block.wallTime { .observation(id: id, wallTime: time) } else { nil }
        }
    }
}

/// 证据跳转的目标，交给 App 的 `openEvidence`。
public enum EvidenceDestination: Sendable, Equatable {
    /// 活动页的某一天里的某条活动。
    case activity(id: String, day: String)
    /// 感知数据页里的某条感知数据，以及它被记录的时刻（便于按时间定位）。
    case observation(id: String, wallTime: Date)
}

/// 证据列表里的一行：关联本身，加上终点的内容。
public struct EvidenceItem: Sendable, Equatable, Identifiable {
    public let link: EvidenceLink
    /// 关联仍然有效、终点也还在时才有；来源已删除或过期的关联、读不到的终点为 nil。
    public let description: EvidenceDescription?

    public var id: String {
        switch link.target {
        case .activity(let id): "activity:\(id)"
        case .observation(let id): "observation:\(id)"
        case .block(let id): "block:\(id)"
        }
    }

    public var destination: EvidenceDestination? { link.state == .valid ? description?.destination : nil }
}

public enum EvidencePhase: Sendable, Equatable {
    case none, loading
    /// `hidden`：因权限没有返回的条数（用户本人一般为 0）。
    case loaded([EvidenceItem], hidden: Int)
    case failed(MemoryUIError)
}

enum EvidenceLoader {
    /// 读出一条活动或记忆的证据，并逐条读出有效关联的终点。起点不存在时返回 nil。
    static func load(_ source: DerivedRef, env: MemoryManagementEnvironment) async throws -> EvidencePhase? {
        guard let list = try await env.evidence(source) else { return nil }
        var items: [EvidenceItem] = []
        for link in list.links {
            let description = link.state == .valid ? try await env.describeEvidence(link.target) : nil
            items.append(EvidenceItem(link: link, description: description))
        }
        return .loaded(items, hidden: list.hiddenCount ?? 0)
    }
}

// MARK: - 错误

/// 记忆页与活动页呈现给用户的错误。不带底层错误的描述：那里面可能有查询语句与内容。
public enum MemoryUIError: Error, Equatable, Sendable {
    case storeDisabled
    case storeUnusable
    case accessDenied
    /// 切换之前只能预览。
    case readOnly
    /// 要操作的条目已经不存在（可能刚被删除）。
    case notFound
    /// 同一分区里已经有一条文字完全相同的有效记忆。
    case duplicateText
    case emptyText
    /// 两个字段用了同一个名字。
    case duplicateField
    /// 这条记忆已被合并进另一条。
    case merged
    /// 结束时间早于开始时间。
    case invalidRange
    /// 受用户修改保护（用户界面上不应出现：用户自己的写入不受此限）。
    case userProtected
    /// 导出目录是 Amai 自己的记忆目录。
    case reservedDirectory
    /// 人物的名称是空的。
    case personNameEmpty
    /// 人物的名称或某个别名太长。
    case personNameTooLong
    case personTooManyAliases
    /// 人物的某一项信息太长。
    case personAttributeTooLong
    case personTooManyAttributes
    /// 这份人物档案已经并入另一份。
    case personMerged
    /// 存储层拒绝了这次写入（其余不合规的情况）。
    case rejected
    /// 其余错误；只保留错误类型的名字，便于反馈问题。
    case failed(String)

    public init(_ error: any Error) {
        switch error {
        case let known as MemoryUIError: self = known
        case ObservationStoreUnavailable.disabled: self = .storeDisabled
        case ObservationStoreUnavailable.unusable, StoreError.unusable: self = .storeUnusable
        case StoreError.accessDenied: self = .accessDenied
        case StoreError.notFound: self = .notFound
        case StoreError.userProtected: self = .userProtected
        case StoreError.invalidWrite(let reason):
            // 存储层的说明只含字段名与标识，按固定的几种说法认出常见的情况。
            if reason.contains("person name is empty") {
                self = .personNameEmpty
            } else if reason.contains("person name is too long") || reason.contains("an alias is too long") {
                self = .personNameTooLong
            } else if reason.contains("too many aliases") {
                self = .personTooManyAliases
            } else if reason.contains("a person attribute is too long") {
                self = .personAttributeTooLong
            } else if reason.contains("too many person attributes") {
                self = .personTooManyAttributes
            } else if reason.hasPrefix("person "), reason.contains("was merged into") {
                self = .personMerged
            } else if reason.contains("already has exactly this text") {
                self = .duplicateText
            } else if reason.contains("text is empty") {
                self = .emptyText
            } else if reason.contains("was merged into") {
                self = .merged
            } else if reason.contains("ends before it starts") {
                self = .invalidRange
            } else {
                self = .rejected
            }
        default: self = .failed(String(describing: type(of: error)))
        }
    }

    public var message: String {
        switch self {
        case .storeDisabled:
            String(localized: "屏幕记录的保存已在配置文件中关闭，这里暂时没有内容可以显示。")
        case .storeUnusable:
            String(localized: "Amai 的数据文件无法打开。原文件已原样保留，没有被删除或重建。")
        case .accessDenied:
            String(localized: "没有读取这些数据的授权。")
        case .readOnly:
            String(localized: "切换之前只能预览，不能修改。")
        case .notFound:
            String(localized: "这一条已经不存在，可能刚被删除。")
        case .duplicateText:
            String(localized: "同一分类里已经有一条文字完全相同的记忆。")
        case .emptyText:
            String(localized: "文字不能为空。")
        case .duplicateField:
            String(localized: "有两个字段用了同一个名字。")
        case .merged:
            String(localized: "这条记忆已经被合并进另一条，请修改保留下来的那条。")
        case .invalidRange:
            String(localized: "结束时间不能早于开始时间。")
        case .userProtected:
            String(localized: "这一条受用户修改保护，不能由自动流程修改。")
        case .reservedDirectory:
            String(localized: "不能导出到 Amai 正在使用的记忆目录，请选择其他文件夹。")
        case .personNameEmpty:
            String(localized: "名称不能为空。")
        case .personNameTooLong:
            String(localized: "名称或别名太长了，请控制在 120 个字以内。")
        case .personTooManyAliases:
            String(localized: "别名太多了，最多 20 个。")
        case .personAttributeTooLong:
            String(localized: "有一项信息太长了，请控制在 400 个字以内。")
        case .personTooManyAttributes:
            String(localized: "信息的项数太多了，最多 20 项。")
        case .personMerged:
            String(localized: "这份档案已经并入另一份，请修改保留下来的那份。")
        case .rejected:
            String(localized: "这次修改没有被接受。")
        case .failed(let kind):
            String(localized: "操作没有完成（\(kind)）。")
        }
    }
}

// MARK: - 共用的写法

/// 记忆分区、由来、证据的界面文案。等级名称与说明沿用 `PrivacyLabels`。
enum MemoryLabels {
    static let categories = AmaiDatabase.memoryCategories

    static func categoryName(_ category: String) -> String {
        switch category {
        case "general": String(localized: "综合")
        case "work": String(localized: "工作")
        case "goals": String(localized: "目标")
        case "social": String(localized: "社交")
        case "health": String(localized: "健康")
        case "finance": String(localized: "财务")
        default: category
        }
    }

    /// 活动的分类（`ActivityCategory` 的取值）。认不出的原样显示。
    static func activityCategoryName(_ category: String) -> String {
        switch category {
        case "work": String(localized: "工作")
        case "research": String(localized: "研究")
        case "communication": String(localized: "沟通")
        case "reading": String(localized: "阅读")
        case "entertainment": String(localized: "娱乐")
        case "idle": String(localized: "空闲")
        case "other": String(localized: "其他")
        default: category
        }
    }

    static func categorySymbol(_ category: String) -> String {
        switch category {
        case "general": "person.crop.circle"
        case "work": "briefcase"
        case "goals": "target"
        case "social": "person.2"
        case "health": "heart"
        case "finance": "banknote"
        default: "folder"
        }
    }

    /// 等级的由来：模型给的、用户定的、迁移初值、继承，以及本地检测。没有等级也没有由来时为 nil。
    static func privacyBasis(_ basis: PrivacyBasis?, level: PrivacyLevel?) -> String? {
        switch basis {
        case .user: return String(localized: "用户设定")
        case .inherited: return String(localized: "继承自来源")
        case .rule(let name):
            return name == "migration" ? String(localized: "迁移时的初值") : String(localized: "预设规则")
        case .auto(let version):
            if version.hasPrefix("llm:") {
                return level == nil ? String(localized: "模型未能判断") : String(localized: "由模型分类")
            }
            if version.hasPrefix("l4-") { return String(localized: "本地检测") }
            return String(localized: "自动分类")
        case nil:
            return nil
        }
    }

    /// 一条活动或记忆是谁写下的（`origin`）。
    static func origin(_ origin: String) -> String {
        if origin == WriteAuthor.user.storageValue { return String(localized: "你写的") }
        if origin == WriteAuthor.importer.storageValue { return String(localized: "从 Markdown 记忆导入") }
        if origin.hasPrefix("agent:") { return String(localized: "Amai 整理生成") }
        if origin.hasPrefix("legacy:") { return String(localized: "旧版时间线导入") }
        if origin.hasPrefix("rule:") || origin.hasPrefix("fallback:") { return String(localized: "按规则生成") }
        return origin
    }

    /// 受用户保护的原因，按优先顺序；不受保护时为空。
    static func protectionReasons(_ record: MemoryRecord) -> [String] {
        var reasons: [String] = []
        if record.origin == WriteAuthor.user.storageValue { reasons.append(String(localized: "你写的")) }
        if record.userEditedAt != nil { reasons.append(String(localized: "你改过")) }
        if record.confirmedAt != nil { reasons.append(String(localized: "你确认过")) }
        return reasons
    }

    static func status(_ status: MemoryStatus) -> String {
        switch status {
        case .active: String(localized: "有效")
        case .retired: String(localized: "已撤下")
        case .merged: String(localized: "已合并")
        }
    }

    static func linkState(_ state: LinkState) -> String? {
        switch state {
        case .valid: nil
        case .sourceDeleted: String(localized: "来源已删除")
        case .sourceExpired: String(localized: "来源已过期")
        }
    }

    static func linkRole(_ role: LinkRole) -> String {
        switch role {
        case .key: String(localized: "关键证据")
        case .coverage: String(localized: "覆盖范围")
        }
    }

    static func targetKind(_ target: EvidenceTarget) -> String {
        switch target {
        case .activity: String(localized: "活动")
        case .observation: String(localized: "屏幕记录")
        case .block: String(localized: "屏幕文字片段")
        }
    }

    static var previewNotice: String {
        String(localized: "切换之前，你的记忆仍以 Markdown 为准，这里是导入后的预览。")
    }

    static var previewDetail: String {
        String(localized: "预览是只读的：新建、编辑、确认、撤下、删除与调整等级都要等你确认切换之后才能使用。")
    }

    /// yyyy-MM-dd，按给定日历的时区。
    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// yyyy-MM-dd 对应那一天的零点；不合法时为 nil。
    static func day(fromKey key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}
