import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

/// 长期记忆的工具：`search_memories`、`get_memory`、`get_memory_evidence`（读），
/// `create_memory`、`update_memory`、`merge_memories`、`retire_memory`（写）。
///
/// 写入工具只把参数变成写入意图交给 `MemoryWriter`；模型在参数里给不出写入者与访问主体，
/// 等级只能在 L0–L3 里声明，并且不会低于证据的等级（存储层取高）。
public enum MemoryTools {
    private static var categoryEnum: String { MemorySections.categories.map { "\"\($0)\"" }.joined(separator: ",") }

    /// 各分区可用的小节，写进工具说明。
    static func sectionGuide(_ language: MemoryLanguage) -> String {
        MemorySections.categories.map { category in
            if let names = MemorySections.names(for: category, language: language) {
                return "\(category)：\(names.joined(separator: "、"))"
            }
            return "\(category)：项目或研究方向的名称（已有的项目沿用原来的名称）"
        }.joined(separator: "；")
    }

    private static let factProperties = """
        "subject":{"type":"string","enum":["self","third_party","unclear"],"description":"说的是谁（unclear 会被拒绝）。"},
        "amount":{"type":"string","maxLength":40,"description":"finance 提到金额时：数值。"},
        "currency":{"type":"string","maxLength":8,"description":"币种代码，如 JPY。"},
        "date":{"type":"string","maxLength":10,"description":"YYYY-MM-DD。"},
        "date_type":{"type":"string","enum":["transaction","as_of"],"description":"交易日或截至日。"}
        """

    private static func facts(_ arguments: ToolArguments) -> MemoryFacts {
        MemoryFacts(
            subject: arguments.string("subject"), amount: arguments.string("amount"), currency: arguments.string("currency"),
            date: arguments.string("date"), dateType: arguments.string("date_type")
        )
    }

    public static func make(_ environment: GenerationToolEnvironment) throws(ToolDefinitionError) -> [AgentTool] {
        try readTools(environment) + writeTools(environment)
    }

    // MARK: - 读

    static func readTools(_ environment: GenerationToolEnvironment) throws(ToolDefinitionError) -> [AgentTool] {
        let database = environment.database
        let ledger = environment.ledger
        let evidence = environment.evidence
        let timeZone = environment.timeZone
        return [
            try AgentTool(
                name: "search_memories",
                description: """
                    检索长期记忆。可以按关键词、分区、小节任意组合；带关键词时按相关度排序，否则按分区与小节的顺序。\
                    每条以 [标识] 开头，后面是分区 / 小节、隐私等级，以及它是否由用户创建、修改或确认过（这样的记忆你不能改写、撤下或合并）；\
                    已经关联了人物的，末尾列出人物与标识（p:…）。\
                    默认只返回有效的记忆。结果只包含你有权读取的内容。
                    """,
                parametersJSON: """
                    {"type":"object","properties":{
                      "keywords":{"type":"string","maxLength":200,"description":"要找的词，空格分隔。"},
                      "match":{"type":"string","enum":["all","any"],"description":"多个词之间取交集（all，默认）还是并集（any）。"},
                      "categories":{"type":"array","maxItems":6,"items":{"type":"string","enum":[\(categoryEnum)]},"description":"只看这些分区；不给表示全部。"},
                      "section":{"type":"string","maxLength":80,"description":"只看这个小节（名称要完全一致）。"},
                      "include_retired":{"type":"boolean","description":"是否包括已经撤下的记忆，默认不包括。"},
                      "unlinked_only":{"type":"boolean","description":"只列出还没有关联任何人物的记忆，默认否。"},
                      "limit":{"type":"integer","minimum":1,"maximum":50,"description":"最多返回多少条，默认 20。"},
                      "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"跳过前多少条（翻页）。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                var query = MemoryQuery()
                query.keywords = arguments.string("keywords")
                query.match = arguments.string("match") == "any" ? .any : .all
                query.categories = arguments.strings("categories") ?? []
                query.section = arguments.string("section")
                if arguments.bool("include_retired") == true { query.statuses = [.active, .retired] }
                query.limit = arguments.int("limit") ?? 20
                query.offset = arguments.int("offset") ?? 0
                let records: [MemoryRecord]
                do {
                    records = try await database.searchMemories(query, as: context.principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取长期记忆的授权。", code: "access_denied")
                }
                guard !records.isEmpty else { return .text("没有符合条件的记忆。") }
                // 关联的人物：没有读取人物档案的授权时不显示，不影响记忆的检索。
                let people = (try? await database.people(linkedTo: records.map(\.id), as: context.principal)) ?? [:]
                func entry(_ record: MemoryRecord) -> String {
                    header(record) + PersonTools.linkedPeopleNote(people[record.id] ?? []) + "\n  \(record.text)"
                }
                var disclosure = Disclosure.nothing
                func disclose(_ record: MemoryRecord) {
                    disclosure.include(record.privacyLevel)
                    for person in people[record.id] ?? [] { disclosure.include(person.privacyLevel) }
                }
                guard arguments.bool("unlinked_only") == true else {
                    let page = ToolText.page(records.map(entry), offset: query.offset, limit: query.limit, budget: context.resultCharacterBudget)
                    records.prefix(page.shown).forEach(disclose)
                    await ledger.record(disclosure)
                    return .text(page.text)
                }
                // 只列还没有关联人物的。翻页仍按没有过滤的位置算，所以这里自己排版，并告诉模型下一页从哪里开始。
                var lines: [String] = []
                var used = 0
                var next = query.offset + records.count
                for (index, record) in records.enumerated() where people[record.id] == nil {
                    let text = entry(record)
                    if used + text.count > context.resultCharacterBudget - 160, !lines.isEmpty {
                        next = query.offset + index
                        break
                    }
                    lines.append(text)
                    used += text.count + 1
                    disclose(record)
                }
                await ledger.record(disclosure)
                let mayHaveMore = next < query.offset + records.count || records.count == query.limit
                lines.append(
                    lines.isEmpty
                        ? "这一页的 \(records.count) 条记忆都已经关联了人物。"
                        : "（已经关联了人物的没有列出。）"
                )
                if mayHaveMore { lines.append("（后面可能还有：用 offset=\(next) 继续。）") }
                return .text(lines.joined(separator: "\n"))
            },
            try AgentTool(
                name: "get_memory",
                description: "读取一条长期记忆：分区、小节、文字、结构化字段、状态、隐私等级、创建与修改时间。它的证据用 get_memory_evidence 查看。",
                parametersJSON: """
                    {"type":"object","required":["id"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（search_memories 结果里方括号中的部分，形如 m-1a2b3c4d）。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                let id = memoryID(arguments.string("id"))
                let record: MemoryRecord?
                do {
                    record = try await database.memory(id: id, as: context.principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取这个分区的授权。", code: "access_denied")
                }
                guard let record else {
                    return .failure("没有这条记忆，或者你无权读取它。", code: "not_found")
                }
                var disclosure = ToolText.disclosure(record.privacyLevel)
                let people = ((try? await database.people(linkedTo: [record.id], as: context.principal)) ?? [:])[record.id] ?? []
                for person in people { disclosure.include(person.privacyLevel) }
                await ledger.record(disclosure)
                var body = header(record) + PersonTools.linkedPeopleNote(people)
                if record.id != id { body += "\n（你给的标识已经并入这一条。）" }
                body += "\n文字：\(record.text)"
                if !record.attributes.isEmpty {
                    let fields = record.attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "，")
                    body += "\n字段：\(fields)"
                }
                body += "\n创建：\(ObservationTools.format(record.createdAt, timeZone: timeZone))"
                body += "\n最近修改：\(ObservationTools.format(record.updatedAt, timeZone: timeZone))"
                return .text(body)
            },
            try AgentTool(
                name: "get_memory_evidence",
                description: """
                    查看一条长期记忆或一条活动记录的证据：它引用了哪些内容块（b:…）、感知数据（o:…）、活动记录（a:…）。\
                    只列出你有权读取的证据。来源已被删除或过期的证据会标明"已失效"。
                    """,
                parametersJSON: """
                    {"type":"object","required":["id"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（m-…），或活动的标识（a:…）。"},
                      "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"从第几条证据开始，默认 0。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                let raw = (arguments.string("id") ?? "").trimmingCharacters(in: .whitespaces)
                let source: DerivedRef
                if let activity = ActivityTools.activityID(raw) {
                    source = .activity(activity)
                } else {
                    source = .memory(memoryID(raw))
                }
                let principal = context.principal
                let list: EvidenceList?
                do {
                    list = try await database.evidence(of: source, as: principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取它的授权。", code: "access_denied")
                }
                guard let list else {
                    return .failure("没有这条记忆或活动，或者你无权读取它。", code: "not_found")
                }
                guard !list.links.isEmpty else {
                    let hidden = (list.hiddenCount ?? 0) > 0 ? "（另有 \(list.hiddenCount ?? 0) 条你无权读取。）" : ""
                    return .text("它没有可以列出的证据。\(hidden)")
                }
                let offset = min(arguments.int("offset") ?? 0, list.links.count)
                var disclosure = Disclosure.nothing
                var lines: [String] = []
                var used = 0
                var observations: [String: ObservationDetail?] = [:]
                let page = list.links.dropFirst(offset).prefix(evidencePageSize)
                let labels = (try? await database.shortObservationIds(page.compactMap {
                    if case .observation(let id) = $0.target { id } else { nil }
                })) ?? [:]
                for link in page {
                    var line: String
                    let role = link.role == .key ? "关键证据" : "覆盖范围"
                    switch link.target {
                    case .block(let id):
                        line = "[b:\(id)] 内容块 · \(role)"
                        if link.state == .valid, let home = await evidence.observation(containing: id),
                           let block = await observation(home, database: database, principal: principal, evidence: evidence, cache: &observations)?
                               .blocks.first(where: { $0.id == id }) {
                            line += " · \(ToolText.level(block.privacyLevel))\n  \(ToolText.excerpt(block.text, limit: 200))"
                            disclosure.include(block.privacyLevel)
                        } else if link.state == .valid {
                            line += "\n  （原文不在这次运行读过的感知数据里。）"
                        }
                    case .observation(let id):
                        line = "[o:\(labels[id] ?? id)] 感知数据 · \(role)"
                        if link.state == .valid,
                           let detail = await observation(id, database: database, principal: principal, evidence: evidence, cache: &observations) {
                            line += " · \(ObservationTools.format(detail.wallTime, timeZone: timeZone))"
                            if let app = detail.appName {
                                line += " · \(app)"
                                disclosure.include(detail.appPrivacyLevel)
                            }
                            if let title = detail.windowTitle {
                                line += " · \(title)"
                                disclosure.include(detail.titlePrivacyLevel)
                            }
                        }
                    case .activity(let id):
                        line = "[a:\(id)] 活动 · \(role)"
                        if link.state == .valid, let activity = try? await database.activity(id: id, as: principal) {
                            line += " · \(ObservationTools.format(activity.start, timeZone: timeZone)) – \(ObservationTools.format(activity.end, timeZone: timeZone))\n  \(activity.title)"
                            disclosure.include(activity.privacyLevel)
                        }
                    }
                    switch link.state {
                    case .valid: break
                    case .sourceDeleted: line += " · 已失效（来源已被用户删除）"
                    case .sourceExpired: line += " · 已失效（来源已过保留期限）"
                    }
                    if used + line.count > context.resultCharacterBudget - 160, !lines.isEmpty { break }
                    lines.append(line)
                    used += line.count + 1
                }
                await ledger.record(disclosure)
                var body = "证据（第 \(offset + 1)–\(offset + lines.count) 条，共 \(list.links.count) 条）：\n" + lines.joined(separator: "\n")
                if offset + lines.count < list.links.count { body += "\n（后面还有：用 offset=\(offset + lines.count) 继续。）" }
                if let hidden = list.hiddenCount, hidden > 0 { body += "\n（另有 \(hidden) 条证据你无权读取。）" }
                return .text(body)
            },
        ]
    }

    /// 带着访问主体读一条被引用的感知数据（一次调用里同一条只读一次）。读不到时为 nil：
    /// 不存在、无权读取，或者外部主体没有感知数据的授权，都按"不可读"显示。
    private static func observation(
        _ id: String, database: AmaiDatabase, principal: AccessPrincipal, evidence: RunEvidenceIndex,
        cache: inout [String: ObservationDetail?]
    ) async -> ObservationDetail? {
        if let known = cache[id] { return known }
        let detail = try? await database.observation(id: id, as: principal)
        cache[id] = .some(detail)
        if let detail { await evidence.note(detail) }
        return detail
    }

    /// 一页最多列出的证据条数：每条都可能要读一次它指向的对象。
    static let evidencePageSize = 20

    // MARK: - 写

    static func writeTools(_ environment: GenerationToolEnvironment) throws(ToolDefinitionError) -> [AgentTool] {
        let writer = environment.writer
        let limit = environment.policy.maxMemoryTextLength
        let sections = sectionGuide(environment.language)
        return [
            try AgentTool(
                name: "create_memory",
                description: """
                    新建一条长期记忆。写之前先用 search_memories 看是否已有同样或相关的条目：有就更新或合并，没有才新建。\
                    一条记忆只说一件事，是整理后的陈述，不是屏幕文字的副本；必须有证据。\
                    各分区的小节——\(sections)。\
                    social 不记录对他人性格、动机、情绪、关系好坏的判断。finance 提到金额时填 amount、currency、date、date_type。\
                    记忆涉及已有档案的人时，在 people 里列出他们的标识，新建后立即关联（规则同 link_person_memory）。\
                    已有相同的记忆时不会新建，证据并入已有的那条。被拒绝时会说明原因与怎么改。
                    """,
                parametersJSON: """
                    {"type":"object","required":["category","section","text","privacy_level","evidence"],"properties":{
                      "category":{"type":"string","enum":[\(categoryEnum)]},
                      "section":{"type":"string","minLength":1,"maxLength":200,"description":"小节名（见工具说明）；work 填项目名。"},
                      "text":{"type":"string","minLength":1,"maxLength":2000,"description":"记忆的文字，一句话说清一件事。最多 \(limit) 个字符。"},
                      \(ToolText.privacyLevelProperty),
                      \(ToolText.evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…")),
                      "people":{"type":"array","maxItems":6,"items":{"type":"string","minLength":1,"maxLength":64},"description":"这条记忆涉及的人物（p:…），只列已有档案、你确定是同一个人的。"},
                      \(factProperties)
                    }}
                    """,
                access: .write
            ) { arguments, context in
                let draft = MemoryDraft(
                    category: arguments.string("category") ?? "", section: arguments.string("section") ?? "",
                    text: arguments.string("text") ?? "", privacyLevel: arguments.int("privacy_level") ?? -1,
                    evidence: arguments.strings("evidence") ?? [], facts: facts(arguments)
                )
                let outcome = try await writer.createMemory(draft, as: context.principal)
                // 记忆写好之后再关联人物：各是一次独立的、单独审计的写入；关联被拒绝不影响已经写下的记忆。
                guard case .accepted(let target, let message) = outcome, let id = target.id,
                      let people = arguments.strings("people"), !people.isEmpty
                else { return outcome.toolOutput }
                var notes: [String] = []
                for person in people {
                    switch try await writer.linkPerson(person, memories: [id], as: context.principal) {
                    case .accepted(_, let note): notes.append(note)
                    case .rejected(_, let rejection): notes.append("没有关联到 \(person)：\(rejection.message)")
                    }
                }
                return .text(([message] + notes).joined(separator: "\n"), writeTarget: target)
            },
            try AgentTool(
                name: "update_memory",
                description: """
                    修改一条已有的长期记忆：改写文字、换小节，或者只补充证据。没有给出的部分保持不变；修改前的版本会保留。\
                    改写文字时必须给出支持新说法的证据，并在文字里写明变化（例如"原计划 X，11 月 20 日改为 Y"）。\
                    用户创建、修改或确认过的记忆不能改写——只能补充证据（只给 id、privacy_level 与 evidence）。
                    """,
                parametersJSON: """
                    {"type":"object","required":["id","privacy_level"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（m-…）。"},
                      "text":{"type":"string","minLength":1,"maxLength":2000,"description":"新的文字。最多 \(limit) 个字符。不改文字时不要给。"},
                      "section":{"type":"string","minLength":1,"maxLength":200,"description":"移到这个小节。不换小节时不要给。"},
                      \(ToolText.privacyLevelProperty),
                      \(ToolText.evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…")),
                      \(factProperties)
                    }}
                    """,
                access: .write
            ) { arguments, context in
                let draft = MemoryRevisionDraft(
                    id: memoryID(arguments.string("id")), text: arguments.string("text"), section: arguments.string("section"),
                    privacyLevel: arguments.int("privacy_level") ?? -1, evidence: arguments.strings("evidence") ?? [],
                    facts: facts(arguments)
                )
                return try await writer.updateMemory(draft, as: context.principal).toolOutput
            },
            try AgentTool(
                name: "merge_memories",
                description: """
                    合并说同一件事的几条记忆：保留 keep，把 merge 里的并入它（证据合在一起，被并入的不再单独出现）。\
                    只能合并同一分区、同一小节里的记忆；保留的那条文字不变，需要改写时之后再调用 update_memory。\
                    用户创建、修改或确认过的记忆不能参与合并。一次运行里撤下与合并掉的记忆数量有上限。
                    """,
                parametersJSON: """
                    {"type":"object","required":["keep","merge"],"properties":{
                      "keep":{"type":"string","minLength":1,"maxLength":64,"description":"保留的那条记忆的标识。"},
                      "merge":{"type":"array","minItems":1,"maxItems":10,"items":{"type":"string","minLength":1,"maxLength":64},"description":"并入 keep 的记忆的标识。"}
                    }}
                    """,
                access: .write
            ) { arguments, context in
                try await writer.mergeMemories(
                    keeping: memoryID(arguments.string("keep")), merging: (arguments.strings("merge") ?? []).map(memoryID),
                    as: context.principal
                ).toolOutput
            },
            try AgentTool(
                name: "retire_memory",
                description: """
                    撤下一条已经不成立的长期记忆（内容与历史保留，用户可以恢复）。必须给出说明它不再成立的证据。\
                    只是有了新进展时应当用 update_memory 更新，而不是撤下。用户创建、修改或确认过的记忆不能撤下。\
                    一次运行里撤下与合并掉的记忆数量有上限。
                    """,
                parametersJSON: """
                    {"type":"object","required":["id","evidence"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（m-…）。"},
                      \(ToolText.evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…"))
                    }}
                    """,
                access: .write
            ) { arguments, context in
                try await writer.retireMemory(
                    id: memoryID(arguments.string("id")), evidence: arguments.strings("evidence") ?? [], as: context.principal
                ).toolOutput
            },
        ]
    }

    // MARK: - 显示

    /// 模型常把方括号一起抄过来。标识原样交给存储层查询（参数化查询，写错的只会查不到）。
    static func memoryID(_ raw: String?) -> String {
        var id = (raw ?? "").trimmingCharacters(in: .whitespaces)
        if id.hasPrefix("["), id.hasSuffix("]"), id.count >= 2 { id = String(id.dropFirst().dropLast()) }
        return id
    }

    /// 一条记忆的抬头：标识、分区 / 小节、等级、状态，以及用户是否动过它。
    static func header(_ record: MemoryRecord) -> String {
        var parts = ["[\(record.id)] \(record.category)" + (record.section.map { " / \($0)" } ?? ""), ToolText.level(record.privacyLevel)]
        if record.status == .retired { parts.append("已撤下") }
        if record.origin == WriteAuthor.user.storageValue {
            parts.append("用户创建")
        } else if record.userEditedAt != nil {
            parts.append("用户修改过")
        } else if record.confirmedAt != nil {
            parts.append("用户确认过")
        }
        return parts.joined(separator: " · ")
    }
}

/// 给感知数据定级的工具：`classify_content`。
public enum ClassificationTools {
    public static func make(_ environment: GenerationToolEnvironment) throws(ToolDefinitionError) -> [AgentTool] {
        let writer = environment.writer
        let limit = environment.policy.maxClassificationsPerCall
        return [
            try AgentTool(
                name: "classify_content",
                description: """
                    给你读到的感知数据定隐私等级（0–3，见系统说明）。\
                    ref 是内容块（b:数字），或一条感知数据（o:标识，表示它的应用与窗口标题）。\
                    只能给你读到过的内容定级：内容块要是这次运行里用 get_observation 读到过的，或者在同一次调用里连同它所在的感知数据一起给出。\
                    已有的等级不低于你给的、或由用户设定时保持原样。一次最多 \(limit) 项。
                    """,
                parametersJSON: """
                    {"type":"object","required":["items"],"properties":{
                      "items":{"type":"array","minItems":1,"maxItems":\(limit),"items":{"type":"object","required":["ref","level"],"properties":{
                        "ref":{"type":"string","minLength":3,"maxLength":70,"description":"b:数字 或 o:标识。"},
                        "level":{"type":"integer","minimum":0,"maximum":3,"description":"0–3，含义见工具说明。"}
                      }}}
                    }}
                    """,
                access: .write
            ) { arguments, context in
                var items: [ClassificationItem] = []
                for value in arguments["items"]?.arrayValue ?? [] {
                    let fields = value.objectValue ?? [:]
                    items.append(ClassificationItem(ref: fields["ref"]?.stringValue ?? "", level: fields["level"]?.intValue ?? -1))
                }
                return try await writer.classify(items, as: context.principal).toolOutput
            },
        ]
    }
}
