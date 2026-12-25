import Foundation

// 一个场景跑过整条正式管线之后留下的全部证据。十六个评价项都从这里取数：同一次运行、同一份 Ground Truth。
// 这些证据全部经被测系统的驱动接口（`SystemUnderTest`）取回；感知一侧的记录（`PerceptionTrace`）来自 Node 侧的采集器。

/// 主数据库里的一条感知数据（用户本人的视角）。
public struct StoredObservation: Sendable {
    public var id: String
    public var time: Date
    public var windowId: UInt32?
    public var app: String?
    public var bundleId: String?
    public var title: String?
    public var focused: Bool
    public var ocr: [String]
    public var ax: [(role: String?, text: String)]
    public var redactions: Int
    /// 内容块（识别行与辅助功能节点）的标识与文字。同一个块被多条感知数据引用时标识相同。
    public var blocks: [(id: Int64, text: String)] = []

    public var allText: String { (ocr + ax.map(\.text)).joined(separator: "\n") }
}

/// 一次感知概览（`perceptionOverview`，记忆生成 Agent 每次运行先看到的东西）。
public struct OverviewSample: Sendable {
    public struct Excerpt: Sendable {
        public var text: String
        public var observationId: String
        public var app: String?
        public var title: String?
        public var isDraft: Bool
        public var background: Bool
    }

    /// 取样方式：`live`（按增量运行的节奏，一段一次）或 `whole`（整个场景一次）。
    public var span: String
    public var from: Date
    public var to: Date
    public var budget: Int
    public var rendered: String
    public var excerpts: [Excerpt]
    /// 概览里列出、可以用 `get_observation` 一步读到的感知数据。
    public var listedObservations: Set<String>
    public var milliseconds: Double
    /// 各应用在概览摘录里占的字符数。
    public var excerptCharactersByApp: [String: Int]
    public var secondsByApp: [String: Double]
}

public struct SearchSample: Sendable {
    public var question: String
    public var query: String
    /// 按名次排列的命中（感知数据的标识）与是否相关。
    public var hits: [(id: String, relevant: Bool)]
    /// 每条命中的内容（感知数据的全部文字），与 `hits` 一一对应。Recall@K 按不同内容计：同一内容的多条感知数据算一条。
    public var hitContents: [String] = []
    /// 主数据库里含答案事实的不同内容。
    public var relevantContents: Set<String> = []
    public var relevantTotal: Int
    public var milliseconds: Double

    /// 前 K 条里不同的相关内容数 / 主数据库里不同的相关内容数。没有相关内容时为 nil。
    public func recall(at k: Int) -> Double? {
        guard relevantTotal > 0 else { return nil }
        let found = Set(zip(hits.prefix(k), hitContents.prefix(k)).filter { $0.0.relevant && relevantContents.contains($0.1) }.map(\.1))
        return Double(found.count) / Double(relevantTotal)
    }
}

/// 记忆生成之后的产物。
public struct GenerationArtifacts: Sendable {
    /// 证据链落到的一段屏幕内容：它来自哪个应用、哪个窗口，原文是什么。
    public struct EvidenceItem: Sendable {
        public var app: String?
        public var title: String?
        public var text: String
    }

    public struct Activity: Sendable {
        public var record: SUTActivity
        public var evidence: [EvidenceItem]
        public var hasValidEvidence: Bool
    }

    public struct Memory: Sendable {
        public var record: SUTMemory
        /// 证据链最终落到的屏幕内容（经活动转引的也展开）。
        public var evidence: [EvidenceItem]
        public var hasValidEvidence: Bool
        public var people: [String]
    }

    public var engine: String
    /// 读后分类（与 App 相同：Agent 读到的未分类内容由同一个模型定级）的消耗；没有开启时为 nil。
    public var classification: ClassificationUsage?
    public var runs: [AgentRunStat] = []
    public var toolCalls: [ToolCallRecord] = []
    public var activities: [Activity] = []
    public var memories: [Memory] = []
    /// 已撤下 / 合并的记忆（一致性评测看旧事实有没有被撤下）。
    public var retired: [SUTMemory] = []
    public var people: [SUTPerson] = []
}

public struct ClassificationUsage: Sendable, Equatable {
    public var requests: Int
    public var failed: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var unclassifiedBlocks: Int
}

public struct ScenarioRun: Sendable {
    public var scenario: Scenario
    public var datasetId: String
    /// perception（正式采集器）或 direct（按构造入库）。
    public var mode: String
    /// 主数据库目录（告诉被测系统建在哪里的那个路径）。
    public var directory: URL
    /// 这次运行的被测系统。评价器只在取"现在的落盘字节"时用它（泄漏检查）；其余证据都已经在下面的字段里。
    public var sut: any SystemUnderTest
    public var trace: PerceptionTrace
    public var sightings: [FactSighting]
    public var observations: [String: StoredObservation] = [:]
    public var overviews: [OverviewSample] = []
    public var searches: [SearchSample] = []
    public var generation: GenerationArtifacts?
    public var qa: QAArtifacts?
    /// 外部 Agent 经对外 MCP 的问答（§7.8）。
    public var agentQA: AgentQAArtifacts?
    /// 对外 MCP 首次与再次读取的代价（§7.12）。
    public var mcpLatency: MCPLatencyArtifacts?
    public var resources: [StageResources] = []
    public var statistics: SUTStoreStatistics?
    public var storeBytes: Int64 = 0
    /// 结束被测系统的进程之前读下的"落盘字节里有没有这个标记"（按标记名）。nil 时评价器当场读 `sut.storeContains`。
    /// 评测在场景结束时关掉 Hub（`Bench.closeScenario`）：Hub 收尾时会把 WAL 并回主库，读的必须是收尾之前的字节。
    public var storeCanaryHits: [String: Bool]?
    public var notes: [String] = []

    /// 有活动的时长（不含锁屏）。
    public var contentSeconds: Double { ScenarioTimeline.activeSeconds(scenario) }
}

public struct RunOptions: Sendable {
    public var mode = "perception"
    public var engine: GenerationEngine?
    /// 单次增量运行覆盖的时长。缺省 20 分钟：产品平时每 20 分钟整理一次（`GenerationPlanner.incrementalInterval`）。
    public var incrementalSpan: TimeInterval = 20 * 60
    public var overviewBudget = 6000
    public var searchK = 10
    public var storesImages = true
    /// 记忆生成时对读到的未分类内容做隐私分类（App 的行为）。只有 Claude Code 引擎支持。
    public var readClassification = true
    public var qa: QAOptions?
    public var agentQA: AgentQAOptions?
    /// 测量对外 MCP 首次与再次读取的代价（§7.12）。只在有引擎、读后分类可用时运行。
    public var mcpLatency = false
    public var log: @Sendable (String) -> Void = { _ in }
    /// 被测系统的驱动（`HubDriver`）。没有给出时场景跑不起来（`BenchError.noDriver`）。
    public var driver: (any SUTDriver)?

    public init() {}
}

enum Evidence {
    /// 一行文字是否（近似地）出现在一段文字里：归一化后是子串，或与某一段的编辑距离不超过行长的 10%，
    /// 并且其中的数字原样对上（见 `TextMetrics.bestSubstringDistance(protectDigits:)`）。
    static func contains(_ haystack: String, line: String) -> Bool { distance(haystack, line: line) != nil }

    /// 同上，返回编辑距离（0 = 原样出现）；不算出现时为 nil。几段文字都含同一行时用它挑最接近的一段。
    static func distance(_ haystack: String, line: String) -> Int? {
        let needle = TextMetrics.normalizeForOCR(line)
        guard !needle.isEmpty else { return nil }
        let hay = TextMetrics.normalizeForOCR(haystack)
        if String(hay).contains(String(needle)) { return 0 }
        guard needle.count >= 6 else { return nil }
        let d = TextMetrics.bestSubstringDistance(needle, hay, protectDigits: true)
        return d <= Int(Double(needle.count) * 0.10) ? d : nil
    }

    /// 几段文字里最接近来源行的一段（原样出现的优先；都不含时为 nil）。
    static func best<T>(_ items: [T], text: (T) -> String, sources: [String]) -> T? {
        var best: (item: T, d: Int)?
        for item in items {
            guard let d = sources.compactMap({ distance(text(item), line: $0) }).min() else { continue }
            if best == nil || d < best!.d { best = (item, d) }
            if d == 0 { break }
        }
        return best?.item
    }

    /// 一段文字是否表达了这个事实：其中某一行满足事实的要点匹配，或原样含有来源行。
    static func mentions(_ fact: Scenario.Fact, sources: [String], in text: String) -> Bool {
        if text.split(whereSeparator: \.isNewline).contains(where: { fact.match.matchesContent(String($0)) }) { return true }
        return sources.contains { contains(text, line: $0) }
    }
}
