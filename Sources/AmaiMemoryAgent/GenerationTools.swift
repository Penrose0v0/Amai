import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

/// 一次运行里各组工具共用的东西：同一个数据库、同一份读取记录、同一个 `MemoryWriter`。
public struct GenerationToolEnvironment: Sendable {
    public let database: AmaiDatabase
    /// 这次运行读到过什么等级的内容（只用于运行记录的统计）。
    public let ledger: RunReadLedger
    /// 这次运行确认过位置的内容块（引用证据与定级时用）。
    public let evidence: RunEvidenceIndex
    public let writer: MemoryWriter
    public let timeZone: TimeZone
    public let language: MemoryLanguage
    public let policy: MemoryPolicy
    /// 读到的未分类感知数据交给谁分类；nil 表示这次运行不自动分类（没有可用的分类器），由模型用 `classify_content` 定级。
    public let readClassifier: RunReadClassifier?

    public init(
        database: AmaiDatabase, ledger: RunReadLedger, evidence: RunEvidenceIndex, writer: MemoryWriter,
        timeZone: TimeZone, language: MemoryLanguage, policy: MemoryPolicy = MemoryPolicy(), readClassifier: RunReadClassifier? = nil
    ) {
        self.readClassifier = readClassifier
        self.database = database
        self.ledger = ledger
        self.evidence = evidence
        self.writer = writer
        self.timeZone = timeZone
        self.language = language
        self.policy = policy
    }
}

/// 记忆生成 Agent 的工具目录（方案 §5.5）。
public enum GenerationTools {
    /// 一组工具：拿到共用的环境，给出若干工具定义。抛出的是 `ToolDefinitionError`（工具定义不合格，属于编程错误）。
    /// 这里用不带类型的 throws：带类型化 throws 的函数值放进数组，会让当前的编译器（Swift 6.4.2）在生成 SIL 时崩溃。
    public typealias Group = @Sendable (GenerationToolEnvironment) throws -> [AgentTool]

    /// 标准的几组，按模型看到的顺序。再加一组工具就是在这里加一行，或者由调用方在 `catalog(_:groups:)` 里追加。
    public static let standardGroups: [Group] = [
        { try OverviewTools.make(database: $0.database, evidence: $0.evidence, readClassifier: $0.readClassifier, timeZone: $0.timeZone) },
        observationTools,
        { try ActivityTools.make($0) },
        { try MemoryTools.make($0) },
        { try PersonTools.make($0) },
        { try ClassificationTools.make($0) },
    ]

    /// 读取感知数据的工具（已有的 `ObservationTools`）。
    static func observationTools(_ environment: GenerationToolEnvironment) throws -> [AgentTool] {
        try ObservationTools.make(
            database: environment.database, ledger: environment.ledger, evidence: environment.evidence,
            readClassifier: environment.readClassifier, timeZone: environment.timeZone
        )
    }

    /// - Parameter only: 只保留这些名字的工具（"识别人物"运行只读记忆与证据、读写人物）；nil 表示全部。
    public static func catalog(
        _ environment: GenerationToolEnvironment, groups: [Group] = standardGroups, only: Set<String>? = nil
    ) throws -> ToolCatalog {
        var tools: [AgentTool] = []
        for group in groups { tools += try group(environment) }
        if let only { tools.removeAll { !only.contains($0.name) } }
        return try ToolCatalog(tools)
    }
}

/// 各工具共用的文字与参数片段。
enum ToolText {
    static func level(_ level: PrivacyLevel?) -> String {
        level.map { "L\($0.rawValue)" } ?? "未分级"
    }

    /// 一条活动或记忆的等级算作一次披露。
    static func disclosure(_ level: PrivacyLevel?) -> Disclosure {
        var disclosure = Disclosure.nothing
        disclosure.include(level)
        return disclosure
    }

    /// 列表里的摘录：超过上限时截断并标出，全文用对应的 get_ 工具读取。
    static func excerpt(_ text: String, limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    /// 隐私等级的含义。只在系统提示里出现一次（`GenerationPrompts` 的"隐私等级"），工具说明里只引用，不再重复。
    /// 时间写错时回给模型的完整格式（参数说明里只写"本地时间。"，完整格式在系统提示里）。
    static let timeFormatHint = "请写本地时间 YYYY-MM-DD HH:MM:SS（也接受 YYYY-MM-DD）。"

    /// 等级的含义（分类标准 p5，与 `AmaiPrivacy.PrivacyStandard` 一致）。等级只决定下游 Agent（含内置助手）能读什么，不限制 Amai 自己。
    static let levelMeaning = "0 公开：不涉及任何具体的人，也不透露任何非公开的信息，例如界面文字、公开发表的内容、通用知识；唯一的例外是关于具体某个人的信息有明确的公开依据（公开主页、已发表的论文与署名、机构官网、公开的成绩）或用户确认可以公开，这时也是 0，能在某处查到不算依据；1 个人：关于某个人（用户或他人）的普通、不敏感的信息，以及普通的非公开工作内容；2 敏感：关于某个人的具体敏感事实（健康细节、具体的财务数字、证件号、住址与精确位置、私人的家庭与感情事务、求职与人事），或机密的商务信息；3 高度敏感：心理健康与咨询、性、私密的个人书写（如日记）、严重诊断、法律程序、离婚、刑事。等级只限制下游 Agent 与助手能读什么，你自己可以读 L4 以外的全部"

    /// 六个记忆主题的例子（`PrivacyTopicExamples`），每个主题一行。主题不决定等级。
    static var levelExamples: String {
        let names = ["general": "综合", "work": "工作", "goals": "目标", "social": "社交", "health": "健康", "finance": "财务"]
        return PrivacyTopicExamples.topics.map { topic in
            let parts = (0...3).compactMap { raw in
                PrivacyLevel(rawValue: raw).flatMap { PrivacyTopicExamples.example(topic: topic, level: $0) }.map { "\(raw) \($0.zh)" }
            }
            return "- \(names[topic] ?? topic)：" + parts.joined(separator: "；")
        }.joined(separator: "\n")
    }

    /// 写入工具的 `privacy_level` 参数。
    static let privacyLevelProperty = """
        "privacy_level":{"type":"integer","minimum":0,"maximum":3,"description":"隐私等级 0–3（见系统说明）。"}
        """

    /// 写入工具的 `evidence` 参数。
    static func evidenceProperty(_ kinds: String) -> String {
        """
        "evidence":{"type":"array","maxItems":40,"items":{"type":"string","minLength":3,"maxLength":70},"description":"证据标识：\(kinds)（写法见系统说明）。"}
        """
    }


    /// 给时间范围的两端。只给日期时，上界取那一天的结束。
    static func time(_ arguments: ToolArguments, _ key: String, timeZone: TimeZone, upperBound: Bool) -> Result<Date?, ToolFailure> {
        guard let text = arguments.string(key) else { return .success(nil) }
        guard let date = ObservationTools.parse(text, timeZone: timeZone, endOfDay: upperBound) else {
            return .failure(ToolFailure(output: .failure("\(key) 不是可识别的时间。\(ToolText.timeFormatHint)", code: "invalid_time")))
        }
        return .success(date)
    }

    struct ToolFailure: Error {
        let output: ToolOutput
    }

    /// 把若干条目排进结果：在条目的边界上停，并告诉模型怎么继续。返回文本与实际列出的条数。
    static func page(_ entries: [String], offset: Int, limit: Int, budget: Int) -> (text: String, shown: Int) {
        var lines: [String] = []
        var used = 0
        for entry in entries {
            if used + entry.count > budget - 120, !lines.isEmpty { break }
            lines.append(entry)
            used += entry.count + 1
        }
        let shown = lines.count
        if shown < entries.count {
            lines.append("（还有结果没有列出：用 offset=\(offset + shown) 继续。）")
        } else if entries.count == limit {
            lines.append("（可能还有更多：用 offset=\(offset + shown) 继续。）")
        }
        return (lines.joined(separator: "\n"), shown)
    }
}
