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

    /// 等级的含义（分类标准 p6，与 `AmaiPrivacy.PrivacyStandard` 一致）。等级只决定下游 Agent（含内置助手）能读什么，不限制 Amai 自己。
    static let levelMeaning = "按泄露后合理可预见的伤害及其发生概率定级，信息是否公开不改变等级。0 低：几乎不会造成伤害，例如界面文字、不涉及具体某个人敏感信息的一般内容、用户的偏好与兴趣、工具与技能、职业与领域、所在城市、作息与运动习惯、一般的目标与学习计划、自己工作的主题与进度；1 中：可能造成有限、可以挽回的伤害，例如姓名、账号与联系方式、具体的所属机构与研究室或团队、合作者是谁、带时间地点的日程与行踪、私信与邮件的内容、他人的普通非公开信息、非公开工作的具体内容、具体的购买记录、普通的身体状态（疲劳、睡眠、体重、感冒）、在用交友应用；2 高：可能造成严重伤害，例如医疗信息（诊断、正在检查的症状、血压血糖心率等指标、检查结果、用药与治疗、就诊）、心理健康方面的迹象（如搜索抑郁症自测）、具体的财务数字、证件号、完整出生日期、在留资格、住址与精确位置或能找到某个人的时间地点规律、宗教与政治观点、民族、私人的家庭与感情事务、求职与人事、机密的商务信息；3 极高：可能造成严重且难以挽回的伤害，例如心理健康与咨询、性、性取向与性别认同、私密的个人书写（如日记）、严重诊断、法律程序、离婚、刑事、犯罪受害经历。几条信息合起来透露更多时按合起来的内容定级；关于他人的信息不低于同样的事发生在用户身上时的等级。等级只限制下游 Agent 与助手能读什么，你自己可以读 L4 以外的全部"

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
