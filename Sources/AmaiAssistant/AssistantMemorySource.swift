import AmaiCore
import AmaiMemory
import Foundation

/// 助手检索记忆的来源。正式运行时是主数据库（`DatabaseMemorySource`，ADR-0014 之后的唯一真相）；
/// 隔离预览、评测等没有主数据库的场合用记忆目录（`MemoryAPI`）。
public protocol AssistantMemorySource: Sendable {
    /// 用户允许助手读的分区（设置 → 助手）。
    var categories: Set<MemoryCategory> { get }
    /// 用户是否允许助手读屏幕历史（感知数据）。只开放了屏幕历史、没有开放任何分区时，检索也要进行。
    var readsScreenHistory: Bool { get }
    /// 面板唤出时调用：让索引与向量模型准备好，提交问题后检索就不用等。
    func prepare() async
    /// 混合检索（关键词 + 语义）。`days` 给出时只在这几天的活动里找，长期记忆不参与。按得分从高到低。
    func searchForRecall(_ query: String, limit: Int, now: Date, days: ClosedRange<Date>?) async throws -> [RecallHit]
    /// 某一天的时间线（YYYY-MM-DD）。
    func timeline(on date: String) async throws -> DayTimeline
    /// 屏幕上出现过、与问题相关的文字（感知数据）。没有感知数据的来源返回空。
    func observations(matching query: String, days: ClosedRange<Date>?, limit: Int) async -> [RecalledObservation]
}

/// 一条检索结果。
public struct RecallHit: Sendable, Equatable {
    public enum Kind: String, Sendable { case memory, activity, markdown }

    public var kind: Kind
    /// 主数据库里的标识；Markdown 来源为 nil。
    public var id: String?
    public var category: MemoryCategory
    /// 记忆目录下对应的路径（界面据此打开来源），例如 `work.md`、`daily/2026-11-28.md`。
    public var file: String
    public var section: String
    public var content: String
    /// 内容对应的日期（YYYY-MM-DD）：活动为当天，长期记忆为最近的来源日期。
    public var date: String?
    public var sources: [String]
    public var score: Double
    /// 隐私等级（L0–L3）；未分类或 Markdown 来源为 nil。
    public var privacyLevel: PrivacyLevel?
    /// 这条记忆的依据（来源关联）：依据的活动的日期、时间与标题，最多几条。Markdown 来源为空。
    public var evidence: [String]

    public init(
        kind: Kind, id: String? = nil, category: MemoryCategory, file: String, section: String, content: String,
        date: String?, sources: [String], score: Double, privacyLevel: PrivacyLevel? = nil, evidence: [String] = []
    ) {
        self.kind = kind
        self.id = id
        self.category = category
        self.file = file
        self.section = section
        self.content = content
        self.date = date
        self.sources = sources
        self.score = score
        self.privacyLevel = privacyLevel
        self.evidence = evidence
    }
}

/// 屏幕上出现过的一段文字（感知数据的摘录）。
public struct RecalledObservation: Sendable, Equatable {
    public var id: String
    public var firstSeen: Date
    public var lastSeen: Date
    public var app: String?
    public var windowTitle: String?
    public var excerpt: String

    public init(id: String, firstSeen: Date, lastSeen: Date, app: String?, windowTitle: String?, excerpt: String) {
        self.id = id
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.app = app
        self.windowTitle = windowTitle
        self.excerpt = excerpt
    }
}

/// 记忆目录（Markdown）作为来源：隔离预览与评测用。没有感知数据，没有隐私等级与来源关联。
extension MemoryAPI: AssistantMemorySource {
    public var categories: Set<MemoryCategory> { access.categories }
    public var readsScreenHistory: Bool { false }

    public func prepare() async {
        await prepareSearch()
    }

    public func searchForRecall(_ query: String, limit: Int, now: Date, days: ClosedRange<Date>?) async throws -> [RecallHit] {
        try await search(query, limit: limit, now: now, days: days).map { result in
            RecallHit(
                kind: .markdown, category: result.category, file: result.file, section: result.section, content: result.content,
                date: result.date, sources: result.sources, score: result.score
            )
        }
    }

    public func observations(matching query: String, days: ClosedRange<Date>?, limit: Int) async -> [RecalledObservation] { [] }
}
