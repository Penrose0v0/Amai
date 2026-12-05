import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

/// 人物的工具（ADR-0016）：`search_person`、`get_person`（读），
/// `create_person`、`update_person`、`link_person_memory`、`unlink_person_memory`、`merge_person`（写）。
///
/// 人物档案是身份记录：名称、别名、与用户的关系、所在机构。关于这个人的事仍然是长期记忆，经关联挂到人物上。
/// 写入工具只把参数变成写入意图交给 `MemoryWriter`；`merge_person` 只产生建议，合并由用户确认。
public enum PersonTools {
    /// "识别人物"运行可以用的工具：读记忆与证据、读写人物。没有写活动与写记忆的工具。
    public static let identificationToolNames: Set<String> = [
        "search_memories", "get_memory", "get_memory_evidence", "search_observations", "get_observation",
        "search_person", "get_person", "create_person", "update_person", "link_person_memory", "unlink_person_memory", "merge_person",
    ]

    private static let attributeProperties = """
        "organization":{"type":"string","maxLength":120,"description":"所在的机构、公司、学校。"},
        "role":{"type":"string","maxLength":120,"description":"职务或身份（教授、产品经理）。"},
        "location":{"type":"string","maxLength":120,"description":"所在地。"},
        "note":{"type":"string","maxLength":120,"description":"区分同名的人用的一句说明（哪个项目里的、哪个场合认识的）。不写评价。"}
        """

    private static func attributes(_ arguments: ToolArguments) -> [String: String] {
        var result: [String: String] = [:]
        for key in [PersonAttribute.organization, PersonAttribute.role, PersonAttribute.location, PersonAttribute.note] {
            if let value = arguments.string(key) { result[key] = value }
        }
        return result
    }

    public static func make(_ environment: GenerationToolEnvironment) throws(ToolDefinitionError) -> [AgentTool] {
        try readTools(environment) + writeTools(environment)
    }

    // MARK: - 读

    static func readTools(_ environment: GenerationToolEnvironment) throws(ToolDefinitionError) -> [AgentTool] {
        let database = environment.database
        let ledger = environment.ledger
        return [
            try AgentTool(
                name: "search_person",
                description: """
                    检索人物档案：按名字、别名、称呼，或关系、机构里的词。不给 query 时列出最近有变化的。\
                    每个人以 [p:标识] 开头，后面是名称、别名、与用户的关系、隐私等级，以及档案是否由用户创建或修改过。\
                    名字相同的可能是不同的人：结果里可能有几个同名的档案，用 get_person 看各自关联的记忆再判断。
                    """,
                parametersJSON: """
                    {"type":"object","properties":{
                      "query":{"type":"string","maxLength":120,"description":"名字、称呼或其他要找的词，空格分隔。"},
                      "match":{"type":"string","enum":["all","any"],"description":"多个词之间取交集（all，默认）还是并集（any）。"},
                      "limit":{"type":"integer","minimum":1,"maximum":50,"description":"最多返回多少个，默认 20。"},
                      "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"跳过前多少个（翻页）。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                var query = PersonQuery()
                query.keywords = arguments.string("query")
                query.match = arguments.string("match") == "any" ? .any : .all
                query.limit = arguments.int("limit") ?? 20
                query.offset = arguments.int("offset") ?? 0
                let people: [PersonRecord]
                do {
                    people = try await database.searchPeople(query, as: context.principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取人物档案的授权。", code: "access_denied")
                }
                guard !people.isEmpty else { return .text("没有符合条件的人物。") }
                let page = ToolText.page(people.map(summary), offset: query.offset, limit: query.limit, budget: context.resultCharacterBudget)
                var disclosure = Disclosure.nothing
                for person in people.prefix(page.shown) { disclosure.include(person.privacyLevel) }
                await ledger.record(disclosure)
                return .text(page.text)
            },
            try AgentTool(
                name: "get_person",
                description: "读取一份人物档案：名称、别名、属性，以及关联到这个人的记忆（各自的标识、分区与文字）。只列出你有权读取的记忆。",
                parametersJSON: """
                    {"type":"object","required":["id"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"人物的标识（search_person 结果里方括号中的部分，形如 p:…）。"},
                      "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"从第几条关联的记忆开始，默认 0。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                let id = personID(arguments.string("id"))
                let person: PersonRecord?
                let memories: [MemoryRecord]
                do {
                    person = UUID(uuidString: id) == nil ? nil : try await database.person(id: id, as: context.principal)
                    memories = try await person.asyncFlatMap { try await database.memories(ofPerson: $0.id, as: context.principal) } ?? []
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取人物档案的授权。", code: "access_denied")
                }
                guard let person else {
                    return .failure("没有这个人物，或者你无权读取它。", code: "not_found")
                }
                var disclosure = ToolText.disclosure(person.privacyLevel)
                var body = summary(person)
                if person.id.caseInsensitiveCompare(id) != .orderedSame { body += "\n（你给的标识已经并入这一份。）" }
                let extra = person.attributes.filter { $0.key != PersonAttribute.relationship }.sorted { $0.key < $1.key }
                if !extra.isEmpty { body += "\n属性：" + extra.map { "\($0.key)=\($0.value)" }.joined(separator: "，") }
                let active = memories.filter { $0.status == .active }
                if active.isEmpty {
                    body += "\n还没有关联的记忆。"
                } else {
                    let offset = min(arguments.int("offset") ?? 0, active.count)
                    let entries = active.dropFirst(offset).map { MemoryTools.header($0) + "\n  \(ToolText.excerpt($0.text, limit: 200))" }
                    let page = ToolText.page(Array(entries), offset: offset, limit: Int.max, budget: context.resultCharacterBudget - body.count)
                    for memory in active.dropFirst(offset).prefix(page.shown) { disclosure.include(memory.privacyLevel) }
                    body += "\n关联的记忆（共 \(active.count) 条）：\n" + page.text
                }
                await ledger.record(disclosure)
                return .text(body)
            },
        ]
    }

    // MARK: - 写

    static func writeTools(_ environment: GenerationToolEnvironment) throws(ToolDefinitionError) -> [AgentTool] {
        let writer = environment.writer
        let policy = environment.policy
        return [
            try AgentTool(
                name: "create_person",
                description: """
                    新建一份人物档案。**先用 search_person 查这个名字与称呼**：已经有档案的人不要再建。\
                    只为与用户有实际关系或交流的人建档案；只在网页、新闻、文章、视频里出现的人不建（connection 如实填写）。\
                    已有同名或同别名的档案时这次调用会被拒绝并列出它们：是同一个人就改为关联已有档案，\
                    确定是不同的人就在 distinct_from 里列出它们再试，判断不了就不要建。\
                    必须有依据：evidence 里的证据，或 memories 里提到这个人的记忆（会同时关联到新档案）。\
                    档案只放稳定的身份信息；发生过的事写成记忆。不写性格、动机、情绪、关系好坏的判断。
                    """,
                parametersJSON: """
                    {"type":"object","required":["name","relationship","connection","privacy_level"],"properties":{
                      "name":{"type":"string","minLength":1,"maxLength":120,"description":"这个人最常用的名称。"},
                      "aliases":{"type":"array","maxItems":\(policy.maxPersonAliasesPerCall),"items":{"type":"string","minLength":1,"maxLength":120},"description":"其他称呼：全名、昵称、英文名、账号名。"},
                      "relationship":{"type":"string","minLength":1,"maxLength":120,"description":"与用户的关系：导师、同事、妹妹、房东、合作者……"},
                      "connection":{"type":"string","enum":["interaction","relationship","content_only"],"description":"interaction：与用户直接交流过（消息、邮件、会议）；relationship：用户生活或工作中的人；content_only：只在用户看到的内容里出现（这种不建档案）。"},
                      \(attributeProperties),
                      \(ToolText.privacyLevelProperty),
                      \(ToolText.evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…")),
                      "memories":{"type":"array","maxItems":\(policy.maxPersonLinksPerCall),"items":{"type":"string","minLength":1,"maxLength":64},"description":"提到这个人的记忆（m-…），新建后立即关联。"},
                      "distinct_from":{"type":"array","maxItems":10,"items":{"type":"string","minLength":1,"maxLength":64},"description":"同名的已有档案里，你确认不是同一个人的那些（p:…）。"}
                    }}
                    """,
                access: .write
            ) { arguments, context in
                let draft = PersonDraft(
                    name: arguments.string("name") ?? "", aliases: arguments.strings("aliases") ?? [],
                    relationship: arguments.string("relationship") ?? "", connection: arguments.string("connection") ?? "",
                    attributes: attributes(arguments), privacyLevel: arguments.int("privacy_level") ?? -1,
                    evidence: arguments.strings("evidence") ?? [], memories: arguments.strings("memories") ?? [],
                    distinctFrom: arguments.strings("distinct_from") ?? []
                )
                return try await writer.createPerson(draft, as: context.principal).toolOutput
            },
            try AgentTool(
                name: "update_person",
                description: """
                    修改一份人物档案：改名称、加别名、补充或更正关系与其他属性，或者只补充依据。没有给出的部分保持不变；修改前的档案会保留。\
                    修改内容必须给出依据。用户创建或修改过的档案不能改写——只能补充依据（只给 id、privacy_level 与 evidence）。
                    """,
                parametersJSON: """
                    {"type":"object","required":["id","privacy_level"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"人物的标识（p:…）。"},
                      "name":{"type":"string","minLength":1,"maxLength":120,"description":"新的名称；原来的名称自动留作别名。不改时不要给。"},
                      "add_aliases":{"type":"array","maxItems":\(policy.maxPersonAliasesPerCall),"items":{"type":"string","minLength":1,"maxLength":120},"description":"要加上的称呼。"},
                      "relationship":{"type":"string","minLength":1,"maxLength":120,"description":"与用户的关系。不改时不要给。"},
                      \(attributeProperties),
                      \(ToolText.privacyLevelProperty),
                      \(ToolText.evidenceProperty("内容块 b:…、感知数据 o:…、活动记录 a:…"))
                    }}
                    """,
                access: .write
            ) { arguments, context in
                var changed = attributes(arguments)
                if let relationship = arguments.string("relationship") { changed[PersonAttribute.relationship] = relationship }
                let draft = PersonRevisionDraft(
                    id: personID(arguments.string("id")), name: arguments.string("name"), addAliases: arguments.strings("add_aliases") ?? [],
                    attributes: changed, privacyLevel: arguments.int("privacy_level") ?? -1, evidence: arguments.strings("evidence") ?? []
                )
                return try await writer.updatePerson(draft, as: context.principal).toolOutput
            },
            try AgentTool(
                name: "link_person_memory",
                description: """
                    把记忆关联到一个人。一条记忆涉及几个人就关联几个人（分别调用）；任何分区的记忆都可以关联。\
                    只在你确定这条记忆说的就是这个人时关联——同名不够，要结合上下文；判断不了就不关联。\
                    用户亲手解除过的关联不能再建立。
                    """,
                parametersJSON: """
                    {"type":"object","required":["person_id","memory_ids"],"properties":{
                      "person_id":{"type":"string","minLength":1,"maxLength":64,"description":"人物的标识（p:…）。"},
                      "memory_ids":{"type":"array","minItems":1,"maxItems":\(policy.maxPersonLinksPerCall),"items":{"type":"string","minLength":1,"maxLength":64},"description":"要关联的记忆（m-…）。"}
                    }}
                    """,
                access: .write
            ) { arguments, context in
                try await writer.linkPerson(
                    arguments.string("person_id") ?? "", memories: arguments.strings("memory_ids") ?? [], as: context.principal
                ).toolOutput
            },
            try AgentTool(
                name: "unlink_person_memory",
                description: "解除一条记忆与一个人的关联（关联错了人时用）。记忆本身不变。用户亲手建立的关联不能解除。",
                parametersJSON: """
                    {"type":"object","required":["person_id","memory_id"],"properties":{
                      "person_id":{"type":"string","minLength":1,"maxLength":64,"description":"人物的标识（p:…）。"},
                      "memory_id":{"type":"string","minLength":1,"maxLength":64,"description":"记忆的标识（m-…）。"}
                    }}
                    """,
                access: .write
            ) { arguments, context in
                try await writer.unlinkPerson(
                    arguments.string("person_id") ?? "", memory: MemoryTools.memoryID(arguments.string("memory_id")), as: context.principal
                ).toolOutput
            },
            try AgentTool(
                name: "merge_person",
                description: """
                    你认为两份档案是同一个人时，提出合并建议。**这个工具不合并**：建议交给用户确认，确认之前两份档案保持独立。\
                    只在有具体依据时提出（同一个邮箱或账号、同一场对话里两种称呼指同一个人）；只是名字相同或相近不算依据。\
                    用户否决过的一对不要再提。
                    """,
                parametersJSON: """
                    {"type":"object","required":["keep","merge","reason"],"properties":{
                      "keep":{"type":"string","minLength":1,"maxLength":64,"description":"建议保留的那份档案（p:…）。"},
                      "merge":{"type":"string","minLength":1,"maxLength":64,"description":"建议并入 keep 的那份档案（p:…）。"},
                      "reason":{"type":"string","minLength":1,"maxLength":400,"description":"一句话说明依据，给用户看。最多 \(policy.maxMergeReasonLength) 个字符。"}
                    }}
                    """,
                access: .write
            ) { arguments, context in
                try await writer.proposeMerge(
                    keeping: arguments.string("keep") ?? "", merging: arguments.string("merge") ?? "",
                    reason: arguments.string("reason") ?? "", as: context.principal
                ).toolOutput
            },
        ]
    }

    // MARK: - 显示

    /// 模型常把方括号与前缀一起抄过来：`[p:UUID]`、`p:UUID`、`P: UUID` 都认。
    static func personID(_ raw: String?) -> String {
        var id = (raw ?? "").trimmingCharacters(in: .whitespaces)
        if id.hasPrefix("["), id.hasSuffix("]"), id.count >= 2 { id = String(id.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces) }
        id = id.replacingOccurrences(of: "：", with: ":")
        if id.lowercased().hasPrefix("p:") { id = String(id.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        return UUID(uuidString: id)?.uuidString ?? id
    }

    /// 一个人的一行：标识、名称、别名、关系、等级，以及用户是否动过这份档案。
    static func summary(_ person: PersonRecord) -> String {
        var parts = ["[p:\(person.id)] \(person.displayName)"]
        if !person.aliases.isEmpty { parts.append("别名：" + person.aliases.joined(separator: "、")) }
        if let relationship = person.attributes[PersonAttribute.relationship] { parts.append("关系：\(relationship)") }
        if let organization = person.attributes[PersonAttribute.organization] { parts.append(organization) }
        parts.append(ToolText.level(person.privacyLevel))
        if person.origin == WriteAuthor.user.storageValue {
            parts.append("用户创建")
        } else if person.userEditedAt != nil {
            parts.append("用户修改过")
        }
        return parts.joined(separator: " · ")
    }

    /// 记忆抬头后面附的人物：`人物：名称[p:标识]、…`。没有关联时为空。
    static func linkedPeopleNote(_ people: [PersonRecord]) -> String {
        guard !people.isEmpty else { return "" }
        return " · 人物：" + people.map { "\($0.displayName)[p:\($0.id)]" }.joined(separator: "、")
    }
}

extension Optional {
    fileprivate func asyncFlatMap<Value>(_ transform: (Wrapped) async throws -> Value?) async rethrows -> Value? {
        guard let self else { return nil }
        return try await transform(self)
    }
}
