import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

/// 活动记录的工具：`search_activities`、`get_activity`（读），`upsert_activity`（写）。
///
/// 读取与 `ObservationTools` 同样的做法：带着这次运行的访问主体去查，把披露内容的等级记到 `RunReadLedger`。
/// 写入只负责把参数变成 `ActivityDraft`，校验与写入都在 `MemoryWriter`。
public enum ActivityTools {
    static let categories = ActivityCategory.allCases.map(\.rawValue)
    private static var categoryEnum: String { categories.map { "\"\($0)\"" }.joined(separator: ",") }

    public static func make(_ environment: GenerationToolEnvironment) throws(ToolDefinitionError) -> [AgentTool] {
        let database = environment.database
        let ledger = environment.ledger
        let writer = environment.writer
        let timeZone = environment.timeZone
        return [
            try AgentTool(
                name: "search_activities",
                description: """
                    检索活动记录（用户在什么时间做了什么）。可以按时间范围、关键词、分类任意组合；结果从新到旧。\
                    每条以 [a:标识] 开头，后面是起止时间、分类、状态（"进行中"的可以继续延续）、隐私等级，以及它是否由用户创建或修改过。\
                    摘要较长时只显示开头，全文用 get_activity 读取。结果只包含你有权读取的活动。
                    """,
                parametersJSON: """
                    {"type":"object","properties":{
                      "from":{"type":"string","maxLength":40,"description":"开始时间：返回与这个时间范围有重叠的活动。\(ObservationTools.timeDescription)"},
                      "to":{"type":"string","maxLength":40,"description":"结束时间。\(ObservationTools.timeDescription)"},
                      "keywords":{"type":"string","maxLength":200,"description":"在标题与摘要里找的词，空格分隔。"},
                      "match":{"type":"string","enum":["all","any"],"description":"多个词之间取交集（all，默认）还是并集（any）。"},
                      "category":{"type":"string","enum":[\(categoryEnum)],"description":"只看这个分类。"},
                      "limit":{"type":"integer","minimum":1,"maximum":50,"description":"最多返回多少条，默认 20。"},
                      "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"跳过前多少条（翻页）。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                var query = ActivityQuery()
                query.keywords = arguments.string("keywords")
                query.match = arguments.string("match") == "any" ? .any : .all
                if let category = arguments.string("category") { query.categories = [category] }
                query.limit = arguments.int("limit") ?? 20
                query.offset = arguments.int("offset") ?? 0
                switch ToolText.time(arguments, "from", timeZone: timeZone, upperBound: false) {
                case .success(let date): query.from = date
                case .failure(let failure): return failure.output
                }
                switch ToolText.time(arguments, "to", timeZone: timeZone, upperBound: true) {
                case .success(let date): query.to = date
                case .failure(let failure): return failure.output
                }
                let records: [ActivityRecord]
                do {
                    records = try await database.searchActivities(query, as: context.principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取活动记录的授权。", code: "access_denied")
                }
                guard !records.isEmpty else { return .text("没有符合条件的活动记录。") }
                let entries = records.map { record in
                    var entry = header(record, timeZone: timeZone) + "\n  \(record.title)"
                    if !record.summary.isEmpty { entry += "\n  \(ToolText.excerpt(record.summary, limit: 160))" }
                    return entry
                }
                let page = ToolText.page(entries, offset: query.offset, limit: query.limit, budget: context.resultCharacterBudget)
                var disclosure = Disclosure.nothing
                for record in records.prefix(page.shown) { disclosure.include(record.privacyLevel) }
                await ledger.record(disclosure)
                return .text(page.text)
            },
            try AgentTool(
                name: "get_activity",
                description: "读取一条活动记录的全部内容：起止时间、标题、摘要、分类、状态、涉及的应用、隐私等级。它的证据用 get_memory_evidence 查看。",
                parametersJSON: """
                    {"type":"object","required":["id"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"活动的标识（[a:…] 中的部分）。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                guard let id = activityID(arguments.string("id")) else {
                    return .failure("没有这条活动，或者你无权读取它。", code: "not_found")
                }
                let record: ActivityRecord?
                do {
                    record = try await database.activity(id: id, as: context.principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取活动记录的授权。", code: "access_denied")
                }
                guard let record else {
                    // 不存在与无权读取对模型不可区分。
                    return .failure("没有这条活动，或者你无权读取它。", code: "not_found")
                }
                await ledger.record(ToolText.disclosure(record.privacyLevel))
                var body = header(record, timeZone: timeZone)
                body += "\n标题：\(record.title)"
                body += "\n摘要：\(record.summary.isEmpty ? "（无）" : record.summary)"
                if !record.apps.isEmpty { body += "\n应用：\(record.apps.joined(separator: "、"))" }
                body += "\n来源：\(origin(record.origin))"
                return .text(body)
            },
            try AgentTool(
                name: "upsert_activity",
                description: """
                    新建或更新一条活动记录。写之前先用 search_activities 看这段时间是否已有记录：同一件事在延续，就在 id 里给出它的标识来更新（标识不变）；\
                    不给 id 表示新建。更新时要给出完整的新内容（时间范围、标题、摘要、分类），不是只给变化的部分。\
                    新建必须有证据。时间范围要落在本次运行的时间段附近，不能与已有的另一条活动大段重叠。\
                    用户修改过的活动只接受时间范围的延长与新的证据。被拒绝时会说明原因与怎么改。
                    """,
                parametersJSON: """
                    {"type":"object","required":["start","end","title","category","privacy_level"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"要更新的活动的标识（[a:…] 中的部分）。新建时不要给。"},
                      "start":{"type":"string","maxLength":40,"description":"开始时间。\(ObservationTools.timeDescription)"},
                      "end":{"type":"string","maxLength":40,"description":"结束时间。\(ObservationTools.timeDescription)"},
                      "title":{"type":"string","minLength":1,"maxLength":400,"description":"一句话说明在做什么，具体到项目、文档、对象。最多 \(environment.policy.maxActivityTitleLength) 个字符。"},
                      "summary":{"type":"string","maxLength":4000,"description":"做了什么、涉及什么、得到什么结果；保留名称、数字、期限。最多 \(environment.policy.maxActivitySummaryLength) 个字符。不要照抄屏幕文字。"},
                      "category":{"type":"string","enum":[\(categoryEnum)]},
                      "status":{"type":"string","enum":["open","closed"],"description":"open：到本次运行结束时还在继续，下一次运行可以延续它。closed：已经结束（新建时的默认值）。"},
                      \(ToolText.privacyLevelProperty),
                      \(ToolText.evidenceProperty("内容块 b:…、感知数据 o:…"))
                    }}
                    """,
                access: .write
            ) { arguments, context in
                let draft = ActivityDraft(
                    id: arguments.string("id"),
                    // 认不出的时间留给 `MemoryWriter` 拒绝：每一次被拒绝的写入都要进审计。
                    start: arguments.string("start").flatMap { ObservationTools.parse($0, timeZone: timeZone) },
                    end: arguments.string("end").flatMap { ObservationTools.parse($0, timeZone: timeZone, endOfDay: true) },
                    title: arguments.string("title") ?? "", summary: arguments.string("summary") ?? "",
                    category: arguments.string("category") ?? "",
                    status: arguments.string("status").flatMap(ActivityStatus.init(rawValue:)),
                    privacyLevel: arguments.int("privacy_level") ?? -1,
                    evidence: arguments.strings("evidence") ?? []
                )
                return try await writer.upsertActivity(draft, as: context.principal).toolOutput
            },
        ]
    }

    /// 模型常把方括号里的前缀一起抄过来。不是 UUID 时返回 nil。
    static func activityID(_ raw: String?) -> String? {
        guard var id = raw?.trimmingCharacters(in: .whitespaces) else { return nil }
        if id.hasPrefix("a:") { id.removeFirst(2) }
        return UUID(uuidString: id)?.uuidString
    }

    /// 一条活动的抬头：标识、时间、分类、状态、等级，以及用户是否动过它。
    static func header(_ record: ActivityRecord, timeZone: TimeZone) -> String {
        var parts = [
            "[a:\(record.id)] \(ObservationTools.format(record.start, timeZone: timeZone)) – \(ObservationTools.format(record.end, timeZone: timeZone))",
            record.category,
            record.status == .open ? "进行中" : "已结束",
            ToolText.level(record.privacyLevel),
        ]
        if record.origin == WriteAuthor.user.storageValue {
            parts.append("用户创建")
        } else if record.userEditedAt != nil {
            parts.append("用户修改过")
        }
        return parts.joined(separator: " · ")
    }

    /// 来源的说明。`origin` 是 Amai 自己写的固定取值，不含内容。
    static func origin(_ origin: String) -> String {
        if origin == WriteAuthor.user.storageValue { return "用户创建" }
        if origin.hasPrefix("agent:") { return "记忆整理程序" }
        if origin == WriteAuthor.importer.storageValue { return "从旧数据导入" }
        return origin
    }
}
