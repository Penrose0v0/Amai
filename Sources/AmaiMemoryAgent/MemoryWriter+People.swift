import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

// 人物档案的写入（ADR-0016）：新建、修改、关联记忆、解除关联、提出合并建议。
//
// 这里校验的是"能不能写"，不是"是不是同一个人"——身份由模型结合上下文判断，代码只保证三件事不会悄悄发生：
// - 同名的档案已经存在时，不表态就新建（`possible_duplicate`：必须明确说是不同的人）；
// - 为只在内容里出现的人建档案（`not_a_contact`）；
// - 合并（Agent 只能提出建议，由用户确认）。

/// 新建人物的意图。
public struct PersonDraft: Sendable, Equatable {
    public var name: String
    public var aliases: [String]
    /// 与用户的关系（"导师""同事""妹妹"）。
    public var relationship: String
    /// 这个人与用户是怎样联系起来的：interaction | relationship | content_only。
    public var connection: String
    /// 其余属性（organization、role、location、note）。
    public var attributes: [String: String]
    public var privacyLevel: Int
    public var evidence: [String]
    /// 新建之后立即关联的记忆（同时也是这份档案的依据）。
    public var memories: [String]
    /// 同名的已有档案里，模型确认"不是同一个人"的那些。
    public var distinctFrom: [String]

    public init(
        name: String, aliases: [String] = [], relationship: String, connection: String, attributes: [String: String] = [:],
        privacyLevel: Int, evidence: [String] = [], memories: [String] = [], distinctFrom: [String] = []
    ) {
        self.name = name
        self.aliases = aliases
        self.relationship = relationship
        self.connection = connection
        self.attributes = attributes
        self.privacyLevel = privacyLevel
        self.evidence = evidence
        self.memories = memories
        self.distinctFrom = distinctFrom
    }
}

/// 修改人物的意图。没有给出的部分保持不变。
public struct PersonRevisionDraft: Sendable, Equatable {
    public var id: String
    public var name: String?
    public var addAliases: [String]
    /// 要写入或覆盖的属性（relationship、organization、role、location、note）。
    public var attributes: [String: String]
    public var privacyLevel: Int
    public var evidence: [String]

    public init(
        id: String, name: String? = nil, addAliases: [String] = [], attributes: [String: String] = [:],
        privacyLevel: Int, evidence: [String] = []
    ) {
        self.id = id
        self.name = name
        self.addAliases = addAliases
        self.attributes = attributes
        self.privacyLevel = privacyLevel
        self.evidence = evidence
    }
}

extension MemoryWriter {
    /// 模型可以写的属性键。其余的键只有用户能在界面上加。
    static let personAttributeKeys: Set<String> = [
        PersonAttribute.relationship, PersonAttribute.organization, PersonAttribute.role, PersonAttribute.location, PersonAttribute.note,
    ]

    // MARK: - 新建

    public func createPerson(_ draft: PersonDraft, as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "person", id: nil, operation: "create")) {
            let level = try declaredLevel(draft.privacyLevel)
            switch draft.connection {
            case "interaction", "relationship":
                break
            case "content_only":
                throw WriteRejection(
                    "not_a_contact",
                    "不为只在网页、新闻、文章、视频或公开帖子里出现的人建档案。人物档案只记与用户有实际关系或交流的人。相关的记忆照常保留，不需要关联人物。"
                )
            default:
                throw WriteRejection("invalid_connection", "connection 必须是 interaction、relationship、content_only 之一。")
            }
            let name = try checkedText(draft.name, field: "name", limit: policy.maxPersonNameLength)
            guard draft.aliases.count <= policy.maxPersonAliasesPerCall else {
                throw WriteRejection("too_many_aliases", "一次最多给 \(policy.maxPersonAliasesPerCall) 个别名。")
            }
            let aliases = try draft.aliases.map { try checkedText($0, field: "aliases", limit: policy.maxPersonNameLength) }
            var attributes = try checkedPersonAttributes(draft.attributes)
            let relationship = try checkedText(draft.relationship, field: "relationship", limit: policy.maxPersonAttributeLength)
            try checkNoJudgement(relationship, field: "relationship")
            attributes[PersonAttribute.relationship] = relationship

            let cited = try await resolveEvidence(draft.evidence, as: principal, citingActivities: true)
            try checkNoDrafts(cited)
            var memories: [String] = []
            for raw in draft.memories {
                let memory = try await linkableMemory(raw, as: principal)
                if !memories.contains(memory.id) { memories.append(memory.id) }
            }
            guard !cited.isEmpty || !memories.isEmpty else {
                throw WriteRejection(
                    "missing_evidence",
                    "新建人物必须有依据：在 evidence 里列出内容块（b:…）、感知数据（o:…）或活动记录（a:…），或者在 memories 里列出提到这个人的记忆（m-…）。"
                )
            }
            if newPeople >= policy.maxNewPeoplePerRun {
                throw WriteRejection(
                    "too_many_new_people",
                    "这次运行新建的人物已经到上限（\(policy.maxNewPeoplePerRun) 个）。其余的留给之后的运行；已有档案的人可以继续关联。"
                )
            }
            // 同名（或同别名）的已有档案：不表态就不能新建。是不是同一个人由模型判断，这里只要求它判断过。
            let acknowledged = Set(draft.distinctFrom.map(PersonTools.personID))
            let namesakes = try await database.peopleNamed([name] + aliases, as: principal).filter { !acknowledged.contains($0.id) }
            if !namesakes.isEmpty {
                let listed = namesakes.prefix(6).map { PersonTools.summary($0) }.joined(separator: "；")
                throw WriteRejection(
                    "possible_duplicate",
                    """
                    已经有同名或同别名的人物档案：\(listed)。名字相同不等于同一个人，请先判断：\
                    是同一个人——不要新建，用 link_person_memory 把记忆关联到已有的档案（需要补充称呼时用 update_person）；\
                    确定是不同的人——在 distinct_from 里列出这些档案的标识后重试；\
                    判断不了——不要新建，也不要关联，这条记忆照常保留。
                    """
                )
            }
            let write = PersonWrite(
                displayName: name, aliases: aliases, attributes: attributes, privacy: .inherited(floor: Self.floor(level))
            )
            let database = database
            let author = author
            let sources = cited.links.map(\.target)
            let linked = memories
            return Plan {
                let person = try await Self.translatingPerson {
                    try await database.createPerson(write, sources: sources, memories: linked, by: author)
                }
                let note = linked.isEmpty ? "" : "已关联 \(linked.count) 条记忆。"
                return Committed(
                    target: WriteTarget(kind: "person", id: person.id, operation: "create"),
                    message: "已新建人物 [p:\(person.id)]（\(person.displayName)）。\(note)\(Self.personLevelNote(declared: level, stored: person.privacyLevel))",
                    effects: [.personCreated]
                )
            }
        }
    }

    // MARK: - 修改

    public func updatePerson(_ draft: PersonRevisionDraft, as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "person", id: draft.id, operation: "update")) {
            let record = try await writablePerson(draft.id, as: principal)
            let level = try declaredLevel(draft.privacyLevel)
            let name = try draft.name.map { try checkedText($0, field: "name", limit: policy.maxPersonNameLength) }
            guard draft.addAliases.count <= policy.maxPersonAliasesPerCall else {
                throw WriteRejection("too_many_aliases", "一次最多加 \(policy.maxPersonAliasesPerCall) 个别名。")
            }
            let known = Set(record.names.map(PersonName.key))
            let addAliases = try draft.addAliases
                .map { try checkedText($0, field: "add_aliases", limit: policy.maxPersonNameLength) }
                .filter { !known.contains(PersonName.key($0)) }
            let attributes = try checkedPersonAttributes(draft.attributes).filter { record.attributes[$0.key] != $0.value }
            if let relationship = attributes[PersonAttribute.relationship] { try checkNoJudgement(relationship, field: "relationship") }
            let nameChanged = name.map { $0 != record.displayName } ?? false
            let contentChanged = nameChanged || !addAliases.isEmpty || !attributes.isEmpty
            let cited = try await resolveEvidence(draft.evidence, as: principal, citingActivities: true)
            guard contentChanged || !cited.isEmpty else {
                throw WriteRejection("nothing_to_change", "这次调用没有改动任何内容，也没有给出新的证据。")
            }
            if contentChanged {
                if record.isUserProtected {
                    throw WriteRejection("user_protected", Self.personProtectedMessage(id: record.id))
                }
                guard !cited.isEmpty else {
                    throw WriteRejection(
                        "missing_evidence",
                        "修改人物档案必须给出依据：在 evidence 里列出支持这次修改的内容块（b:…）、感知数据（o:…）或活动记录（a:…）。"
                    )
                }
                try checkNoDrafts(cited)
            }
            let change = PersonChange(
                displayName: nameChanged ? name : nil, addAliases: addAliases, mergeAttributes: attributes, floor: Self.floor(level)
            )
            let database = database
            let author = author
            let sources = cited.links.map(\.target)
            let id = record.id
            return Plan {
                let changed = try await Self.translatingPerson {
                    try await database.updatePerson(id: id, change, sources: sources, by: author)
                }
                let stored = try? await database.person(id: id, as: principal)
                let note = stored.map { Self.personLevelNote(declared: level, stored: $0.privacyLevel) }
                    ?? "它的实际等级高于你可以读取的范围，之后你读不到它。"
                return Committed(
                    target: WriteTarget(kind: "person", id: id, operation: changed ? "update" : "link"),
                    message: changed ? "已更新人物 [p:\(id)]。\(note)" : "已为人物 [p:\(id)] 补充依据，档案内容没有变化。"
                )
            }
        }
    }

    // MARK: - 关联

    /// 把若干条记忆关联到一个人。用户解除过的关联跳过并说明；其余的任何一条不合格时整次不写。
    public func linkPerson(_ rawPerson: String, memories raws: [String], as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "person", id: rawPerson, operation: "link")) {
            let person = try await writablePerson(rawPerson, as: principal)
            guard !raws.isEmpty else { throw WriteRejection("nothing_to_change", "memory_ids 是空的。") }
            var memories: [String] = []
            for raw in raws {
                let memory = try await linkableMemory(raw, as: principal)
                if !memories.contains(memory.id) { memories.append(memory.id) }
            }
            let database = database
            let author = author
            let ids = memories
            return Plan {
                var linked = 0
                var already = 0
                var refused: [String] = []
                for memory in ids {
                    do {
                        switch try await database.linkPersonMemory(personId: person.id, memoryId: memory, by: author) {
                        case .linked: linked += 1
                        case .alreadyLinked: already += 1
                        }
                    } catch StoreError.userProtected {
                        refused.append(memory)
                    }
                }
                if linked == 0, already == 0 {
                    throw WriteRejection(
                        "user_protected",
                        "用户亲手解除了这些记忆与 [p:\(person.id)] 的关联，你不能再把它们关联到这个人。不要重试，也不要换一种方式关联。"
                    )
                }
                var message = "已把 \(linked) 条记忆关联到 [p:\(person.id)]（\(person.displayName)）。"
                if already > 0 { message += "另有 \(already) 条之前已经关联。" }
                if !refused.isEmpty {
                    message += "没有关联的：\(refused.map { "[\($0)]" }.joined(separator: "、"))——用户亲手解除过它们与这个人的关联，不要重试。"
                }
                return Committed(target: WriteTarget(kind: "person", id: person.id, operation: "link"), message: message)
            }
        }
    }

    public func unlinkPerson(_ rawPerson: String, memory rawMemory: String, as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "person", id: rawPerson, operation: "unlink")) {
            let person = try await writablePerson(rawPerson, as: principal)
            guard let memory = try await database.memory(id: rawMemory, as: principal) else {
                throw WriteRejection("not_found", "没有这条记忆，或者你无权读取它。")
            }
            let database = database
            let author = author
            return Plan {
                let removed: Bool
                do {
                    removed = try await database.unlinkPersonMemory(personId: person.id, memoryId: memory.id, by: author)
                } catch StoreError.userProtected {
                    throw WriteRejection(
                        "user_protected", "[\(memory.id)] 与 [p:\(person.id)] 的关联是用户亲手建立的，你不能解除它。不要重试。"
                    )
                }
                guard removed else {
                    throw WriteRejection("not_linked", "[\(memory.id)] 本来就没有关联到 [p:\(person.id)]。")
                }
                return Committed(
                    target: WriteTarget(kind: "person", id: person.id, operation: "unlink"),
                    message: "已解除 [\(memory.id)] 与 [p:\(person.id)]（\(person.displayName)）的关联。记忆本身没有变化。"
                )
            }
        }
    }

    // MARK: - 合并建议

    /// 提出把一份档案并入另一份。**不合并**：记下建议，等用户在界面上确认。
    public func proposeMerge(
        keeping rawKeep: String, merging rawMerge: String, reason rawReason: String, as principal: AccessPrincipal
    ) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "person", id: rawKeep, operation: "propose_merge")) {
            let keep = try await writablePerson(rawKeep, as: principal)
            let merge = try await writablePerson(rawMerge, as: principal)
            guard keep.id != merge.id else {
                throw WriteRejection("same_person", "keep 与 merge 是同一份档案。")
            }
            let reason = try checkedText(rawReason, field: "reason", limit: policy.maxMergeReasonLength)
            let database = database
            let author = author
            return Plan {
                do {
                    _ = try await database.proposePersonMerge(keeping: keep.id, merging: merge.id, reason: reason, by: author)
                } catch StoreError.userProtected {
                    throw WriteRejection(
                        "user_protected",
                        "用户已经判断 [p:\(keep.id)] 与 [p:\(merge.id)] 不是同一个人。不要再提出合并，也不要把一方的记忆关联到另一方。"
                    )
                }
                return Committed(
                    target: WriteTarget(kind: "person", id: keep.id, operation: "propose_merge"),
                    message: """
                        已记下合并建议（[p:\(merge.id)] → [p:\(keep.id)]），等用户确认。在用户确认之前这两份档案保持独立：\
                        不要把一方的记忆改关联到另一方，新的记忆关联到你认为正确的那一份即可。
                        """
                )
            }
        }
    }

    // MARK: - 校验

    /// 带着访问主体读一份档案：读不到的不能修改；被并入别的档案时指出去向。
    func writablePerson(_ raw: String, as principal: AccessPrincipal) async throws -> PersonRecord {
        let id = PersonTools.personID(raw)
        guard UUID(uuidString: id) != nil, let record = try await database.person(id: id, as: principal) else {
            throw WriteRejection("not_found", "没有这个人物，或者你无权读取它。使用 search_person 结果里的标识（p:…）。")
        }
        guard record.id.caseInsensitiveCompare(id) == .orderedSame else {
            throw WriteRejection("merged", "这份档案已经并入 [p:\(record.id)]。请对 [p:\(record.id)] 操作。")
        }
        return record
    }

    /// 可以关联到人物的记忆：这个主体读得到、仍然有效。被合并掉的换成保留的那条。
    func linkableMemory(_ raw: String, as principal: AccessPrincipal) async throws -> MemoryRecord {
        let id = MemoryTools.memoryID(raw)
        guard let record = try await database.memory(id: id, as: principal) else {
            throw WriteRejection("not_found", "没有记忆 [\(id)]，或者你无权读取它。使用 search_memories 结果里的标识。")
        }
        guard record.status == .active else {
            throw WriteRejection("not_active", "记忆 [\(record.id)] 已经被撤下，不能再关联人物。")
        }
        return record
    }

    func checkedPersonAttributes(_ raw: [String: String]) throws -> [String: String] {
        var attributes: [String: String] = [:]
        for (key, value) in raw where !MemoryText.flatten(value).isEmpty {
            guard Self.personAttributeKeys.contains(key) else {
                throw WriteRejection("invalid_attribute", "人物档案只接受这些属性：relationship、organization、role、location、note。")
            }
            let text = try checkedText(value, field: key, limit: policy.maxPersonAttributeLength)
            if key == PersonAttribute.note { try checkNoJudgement(text, field: key) }
            attributes[key] = text
        }
        return attributes
    }

    /// 与 social 分区相同：档案里不写对他人性格、动机、情绪、关系好坏的判断。
    func checkNoJudgement(_ text: String, field: String) throws {
        let judgements = MemoryText.socialJudgements(in: text)
        guard !judgements.isEmpty else { return }
        throw WriteRejection(
            "social_inference",
            "\(field) 里有对他人性格、动机、情绪或关系好坏的判断。人物档案只写有明确依据的身份信息：这个人是谁、与用户是什么关系、在哪里任职。"
        )
    }

    static func personProtectedMessage(id: String) -> String {
        """
        人物 [p:\(id)] 的档案是用户亲手建的或改过的，你不能改写它。不要重试。\
        仍然可以用 link_person_memory 给它关联记忆；只想补充依据时，调用 update_person 并且只给 id、privacy_level 与 evidence。
        """
    }

    static func personLevelNote(declared: PrivacyLevel, stored: PrivacyLevel?) -> String {
        guard let stored else { return "" }
        if stored == declared { return "等级 L\(stored.rawValue)。" }
        if stored > declared { return "实际生效的等级是 L\(stored.rawValue)，高于你声明的 L\(declared.rawValue)：依据或原有内容的等级更高。" }
        return "等级保持 L\(stored.rawValue)。"
    }

    /// 把存储层的拒绝变成给模型的说明（人物版）。
    static func translatingPerson<Value>(_ body: () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch StoreError.userProtected(let id, _) {
            if id.isEmpty {
                throw WriteRejection(
                    "user_deleted", "用户删除过这个名字的人物档案，你不能再用这个名字新建。不要重试；相关的记忆照常保留，不需要关联人物。"
                )
            }
            throw WriteRejection("user_protected", personProtectedMessage(id: id))
        } catch StoreError.linkTargetMissing(let kind, _) {
            throw WriteRejection("evidence_not_found", "引用的证据（\(kind)）已经不存在，可能刚被删除。去掉它，或换成仍然存在的证据。")
        } catch StoreError.notFound(let kind, _) {
            throw WriteRejection("not_found", "要操作的对象（\(kind)）已经不存在。")
        } catch StoreError.invalidWrite(let reason) {
            throw WriteRejection("store_rejected", "存储层拒绝了这次写入：\(reason)。")
        }
    }
}
