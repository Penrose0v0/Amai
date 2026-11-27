import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

// 长期记忆的四种写入：新建、修改、合并、撤下。

extension MemoryWriter {
    // MARK: - 新建

    public func createMemory(_ draft: MemoryDraft, as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "memory", id: nil, operation: "create")) {
            let category = try await writableCategory(draft.category, as: principal)
            let level = try declaredLevel(draft.privacyLevel, category: category)
            var text = try checkedText(draft.text, field: "text", limit: policy.maxMemoryTextLength)

            let cited = try await resolveEvidence(draft.evidence, as: principal, citingActivities: true)
            guard !cited.isEmpty else {
                throw WriteRejection("missing_evidence", "每条记忆都必须有证据：在 evidence 里列出支持它的内容块（b:…）、感知数据（o:…）或活动记录（a:…）。没有证据的内容不要写。")
            }
            try checkNoDrafts(cited)
            let section = try await resolveSection(draft.section, category: category, as: principal)
            try checkCategoryRules(text: text, category: category, section: section, facts: draft.facts, evidence: cited)
            var attributes: [String: String] = [:]
            if category == "finance" {
                (text, attributes) = try financeEntry(text: text, facts: draft.facts)
            }
            try checkNotCopied(text, field: "text", from: cited.sourceTexts)

            let database = database
            let author = author
            let hint = classificationHint(cited.unclassifiedBlocks)
            let links = cited.links

            switch try await findDuplicate(of: text, category: category, excluding: nil, as: principal) {
            case .sameText(let existing):
                // 规范化后与已有的一条相同：只并入证据，不新建（旧实现的"add(合并来源)"）。受用户修改保护的记忆也可以补充证据。
                return Plan {
                    _ = try await Self.translating { try await database.addLinks(from: .memory(existing.id), links, by: author) }
                    return Committed(
                        target: WriteTarget(kind: "memory", id: existing.id, operation: "link"),
                        message: "已有一条相同的记忆 [\(existing.id)]：没有新建，你给出的证据已并入它。\(hint)"
                    )
                }
            case .nearlySame(let existing):
                throw WriteRejection(
                    "near_duplicate",
                    "同一分区里的 [\(existing.id)] 与这条内容几乎相同。有新的信息就用 update_memory 更新它；没有就不必再写。"
                )
            case .elsewhere(let existing):
                throw WriteRejection(
                    "duplicate_in_other_category",
                    "这条内容已经记在 \(existing.category) 分区（[\(existing.id)]）。同一件事只记在一个分区，不要重复写入。"
                )
            case .none:
                break
            }
            try await checkSectionCapacity(category: category, section: section, as: principal)

            let write = MemoryWrite(
                category: category, section: section.name, text: text, attributes: attributes,
                privacy: .inherited(floor: Self.floor(level))
            )
            let isWork = category == "work"
            return Plan {
                let creation = try await Self.translating { try await database.createMemory(write, links: links, by: author) }
                let stored = (try? await database.memory(id: creation.id, as: principal)).map(\.privacyLevel)
                let note = Self.levelNote(declared: level, stored: stored)
                if creation.alreadyExisted {
                    return Committed(
                        target: WriteTarget(kind: "memory", id: creation.id, operation: "link"),
                        message: "已有一条相同的记忆 [\(creation.id)]：没有新建，你给出的证据已并入它。\(hint)"
                    )
                }
                return Committed(
                    target: WriteTarget(kind: "memory", id: creation.id, operation: "create"),
                    message: "已新建记忆 [\(creation.id)]（\(category) / \(section.name)）。\(note)\(hint)",
                    effects: isWork ? [.workProject(name: section.name)] : []
                )
            }
        }
    }

    // MARK: - 修改

    public func updateMemory(_ draft: MemoryRevisionDraft, as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "memory", id: draft.id, operation: "update")) {
            let record = try await writableMemory(draft.id, as: principal)
            let category = record.category
            let level = try declaredLevel(draft.privacyLevel, category: category)

            var text = record.text
            if let raw = draft.text {
                text = try checkedText(raw, field: "text", limit: policy.maxMemoryTextLength)
            }
            var section = ResolvedSection(name: record.section ?? "", key: MemorySections.list(for: category)?.first { $0.matches(record.section ?? "") }?.key, variants: [record.section ?? ""])
            var sectionChanged = false
            if let raw = draft.section {
                section = try await resolveSection(raw, category: category, as: principal)
                sectionChanged = section.name != record.section
            }
            let cited = try await resolveEvidence(draft.evidence, as: principal, citingActivities: true)

            var attributes = record.attributes
            var textChanged = text != record.text
            if category == "finance", textChanged || draft.facts.hasFinanceFields {
                let (annotated, fields) = try financeEntry(text: text, facts: draft.facts)
                text = annotated
                // 出处：`CategoryUpdater.apply` 的 update 分支——保留原有字段，新给出的覆盖同名的。
                attributes = record.attributes.merging(fields) { _, new in new }
                textChanged = text != record.text
            }
            let attributesChanged = attributes != record.attributes
            let contentChanged = textChanged || sectionChanged || attributesChanged

            guard contentChanged || !cited.isEmpty else {
                throw WriteRejection("nothing_to_change", "这次调用没有改动任何内容，也没有给出新的证据。")
            }
            if contentChanged {
                // 存储层同样会拒绝；在这里先拦下，是为了在任何其他检查之前给出最有用的说明。只补充证据不受此限。
                if record.isUserProtected {
                    throw WriteRejection("user_protected", Self.userProtectedMessage(id: record.id))
                }
                if textChanged, cited.isEmpty {
                    // 出处：docs/memory.md §5.3——update 必须引用可采纳的依据。
                    throw WriteRejection("missing_evidence", "改写一条记忆必须给出支持新说法的证据：在 evidence 里列出内容块（b:…）、感知数据（o:…）或活动记录（a:…）。")
                }
                if textChanged || sectionChanged {
                    // 只换小节、没有改文字时，不再要求重新证明"本人原话"，但诊断措辞与小节的对应关系仍要成立。
                    try checkCategoryRules(
                        text: text, category: category, section: section, facts: draft.facts, evidence: cited,
                        textChanged: textChanged
                    )
                }
                if textChanged {
                    try checkNoDrafts(cited)
                    try checkNotCopied(text, field: "text", from: cited.sourceTexts)
                    switch try await findDuplicate(of: text, category: category, excluding: record.id, as: principal) {
                    case .sameText(let other), .nearlySame(let other):
                        throw WriteRejection(
                            "near_duplicate",
                            "改写后的文字与同一分区里的 [\(other.id)] 几乎相同。两条说的是同一件事时用 merge_memories 合并，不要改成重复的两条。"
                        )
                    case .elsewhere(let other):
                        throw WriteRejection(
                            "duplicate_in_other_category",
                            "改写后的内容已经记在 \(other.category) 分区（[\(other.id)]）。同一件事只记在一个分区。"
                        )
                    case .none:
                        break
                    }
                }
                if sectionChanged { try await checkSectionCapacity(category: category, section: section, as: principal) }
            }

            let change = MemoryChange(
                text: textChanged ? text : nil,
                section: sectionChanged ? .moved(to: section.name) : .unchanged,
                attributes: attributesChanged ? attributes : nil,
                floor: Self.floor(level)
            )
            let database = database
            let author = author
            let id = record.id
            let links = cited.links
            let hint = classificationHint(cited.unclassifiedBlocks)
            let movedToProject = sectionChanged && category == "work" ? section.name : nil
            return Plan {
                let changed = try await Self.translating { try await database.updateMemory(id: id, change, links: links, by: author) }
                let stored = (try? await database.memory(id: id, as: principal)).map(\.privacyLevel)
                let note = Self.levelNote(declared: level, stored: stored)
                return Committed(
                    target: WriteTarget(kind: "memory", id: id, operation: changed ? "update" : "link"),
                    message: (changed ? "已更新记忆 [\(id)]，修改前的版本已保留。" : "已为记忆 [\(id)] 补充证据，内容没有改动。") + note + hint,
                    effects: movedToProject.map { [.workProject(name: $0)] } ?? []
                )
            }
        }
    }

    // MARK: - 合并

    /// 合并：保留 `keeping`，把 `merging` 并入它（证据并入，被并入的条目标记为已合并）。
    /// 合并不改保留的那条的文字，所以旧实现"合并后的文字不能超出原条目内容"的检查在这里不需要：
    /// 要改写时另外调用 `update_memory`，那一次照常校验并要求证据。
    public func mergeMemories(keeping: String, merging: [String], as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "memory", id: keeping, operation: "merge")) {
            guard !merging.isEmpty, Set(merging).count == merging.count, !merging.contains(keeping) else {
                throw WriteRejection("merge_invalid", "合并需要一条保留的记忆（keep）和至少一条并入它的其他记忆（merge），标识不能重复。")
            }
            let kept = try await writableMemory(keeping, as: principal)
            var others: [MemoryRecord] = []
            for id in merging { others.append(try await writableMemory(id, as: principal)) }
            for record in [kept] + others where record.isUserProtected {
                throw WriteRejection("user_protected", Self.userProtectedMessage(id: record.id))
            }
            // 出处：`CategoryUpdater.apply` 的 merge 分支——只合并同一小节的条目（分区不同自然也不行）。
            guard others.allSatisfy({ $0.category == kept.category && $0.section == kept.section }) else {
                throw WriteRejection("merge_different_section", "只能合并同一分区、同一小节里的记忆。")
            }
            try await checkRemoval(category: kept.category, count: others.count)

            let database = database
            let author = author
            let keptID = kept.id
            let otherIDs = others.map(\.id)
            let category = kept.category
            return Plan {
                try await Self.translating { try await database.mergeMemories(keeping: keptID, merging: otherIDs, by: author) }
                let listed = otherIDs.map { "[\($0)]" }.joined(separator: "、")
                return Committed(
                    target: WriteTarget(kind: "memory", id: keptID, operation: "merge"),
                    message: "已把 \(listed) 并入 [\(keptID)]：证据已合在一起，保留的那条文字没有变。需要改写文字时再调用 update_memory。",
                    effects: [.removed(category: category, count: otherIDs.count)]
                )
            }
        }
    }

    // MARK: - 撤下

    /// 撤下一条已经不成立的记忆。必须给出证据（出处：docs/memory.md §5.3——retire 必须引用可采纳的依据）；
    /// 证据作为来源关联留在被撤下的那条上，之后可以回看为什么撤下。
    /// 旧实现还要求写明原因并记入"变更记录"；新库的历史版本里没有放原因的地方，所以这里不要求。
    public func retireMemory(id: String, evidence refs: [String], as principal: AccessPrincipal) async throws -> MemoryWriteOutcome {
        try await perform(WriteTarget(kind: "memory", id: id, operation: "retire")) {
            let record = try await writableMemory(id, as: principal)
            if record.isUserProtected {
                throw WriteRejection("user_protected", Self.userProtectedMessage(id: record.id))
            }
            let cited = try await resolveEvidence(refs, as: principal, citingActivities: true)
            guard !cited.isEmpty else {
                throw WriteRejection("missing_evidence", "撤下一条记忆必须给出说明它已经不成立的证据：在 evidence 里列出内容块（b:…）、感知数据（o:…）或活动记录（a:…）。")
            }
            try await checkRemoval(category: record.category, count: 1)

            let database = database
            let author = author
            let memoryID = record.id
            let category = record.category
            let links = cited.links
            return Plan {
                try await Self.translating {
                    try await database.addLinks(from: .memory(memoryID), links, by: author)
                    try await database.retireMemory(id: memoryID, by: author)
                }
                return Committed(
                    target: WriteTarget(kind: "memory", id: memoryID, operation: "retire"),
                    message: "已撤下记忆 [\(memoryID)]。它的内容与历史仍然保留，用户可以恢复。",
                    effects: [.removed(category: category, count: 1)]
                )
            }
        }
    }

    // MARK: - 对象与分区

    /// 分区必须是六个之一，并且这个主体在该分区有读取的授权：读不到的分区不能写。
    func writableCategory(_ raw: String, as principal: AccessPrincipal) async throws -> String {
        guard MemorySections.categories.contains(raw) else {
            throw WriteRejection("unknown_category", "category 必须是以下之一：\(MemorySections.categories.joined(separator: "、"))。")
        }
        var probe = MemoryQuery()
        probe.categories = [raw]
        probe.limit = 1
        // 外部主体没有授权时抛 `StoreError.accessDenied`，由 `perform` 变成拒绝。
        _ = try await database.searchMemories(probe, as: principal)
        return raw
    }

    /// 要修改的记忆：这个主体读得到、没有被合并掉、仍然有效。
    func writableMemory(_ raw: String, as principal: AccessPrincipal) async throws -> MemoryRecord {
        guard let record = try await database.memory(id: raw, as: principal) else {
            throw WriteRejection("not_found", "没有这条记忆，或者你无权读取它。使用 search_memories 结果里的标识。")
        }
        guard record.id == raw else {
            throw WriteRejection("merged", "这条记忆已经并入 [\(record.id)]。请对 [\(record.id)] 操作。")
        }
        guard record.status == .active else {
            throw WriteRejection("not_active", "记忆 [\(record.id)] 已经被撤下，不能再修改、合并或撤下。")
        }
        return record
    }

    // MARK: - 小节

    struct ResolvedSection: Sendable {
        /// 写入的小节名（推荐小节为当前记忆语言的名称，Work 为项目名）。
        var name: String
        /// 推荐小节的键；Work 的项目为 nil。
        var key: String?
        /// 同一个小节的全部写法（三种语言），计数时都算。
        var variants: [String]
    }

    /// 小节：General / Goals / Social / Health / Finance 必须是推荐小节之一（任一语言的名称或键都认，写入当前语言的名称）；
    /// Work 按项目分节，名称与已有项目规范化后相同时并入已有项目，否则在本次运行的上限内新建。
    /// 出处：`CategoryUpdater.validSection`、`resolveProject`、`matchProject`。
    /// 旧实现的项目有稳定 ID、别名与改名操作，新库的小节只是一个名字，这三样没有搬过来。
    func resolveSection(_ raw: String, category: String, as principal: AccessPrincipal) async throws -> ResolvedSection {
        if let list = MemorySections.list(for: category) {
            guard let section = list.first(where: { $0.matches(raw) }) else {
                let names = list.map { $0.name(language) }.joined(separator: "、")
                throw WriteRejection("unknown_section", "\(category) 分区的 section 必须是以下之一：\(names)。")
            }
            return ResolvedSection(name: section.name(language), key: section.key, variants: section.allNames)
        }
        let name = MemorySections.clean(MemoryText.flatten(raw))
        let key = MemoryText.normalize(name)
        guard !key.isEmpty, name.count <= policy.maxProjectNameLength, !MemoryText.hasForbiddenCharacters(name),
              !MemorySections.historyNames.contains(name), !MemoryText.containsSecret(name)
        else {
            throw WriteRejection(
                "invalid_project_name",
                "work 分区的 section 填项目或研究方向的名称：不能为空，最多 \(policy.maxProjectNameLength) 个字符。已有的项目沿用 search_memories 结果里的名称。"
            )
        }
        let projects = try await knownWorkProjects(as: principal)
        if let existing = projects[key] { return ResolvedSection(name: existing, key: nil, variants: [existing]) }
        guard newProjects.count < policy.maxNewProjectsPerRun else {
            throw WriteRejection(
                "too_many_new_projects",
                "这次运行已经新建了 \(policy.maxNewProjectsPerRun) 个项目，不能再新建。把这条内容归到已有的项目下，或留到下一次运行。"
            )
        }
        return ResolvedSection(name: name, key: nil, variants: [name])
    }

    /// 已有的 Work 项目（有效记忆里出现过的小节名）。一次运行读一次，之后随自己的写入更新。
    private func knownWorkProjects(as principal: AccessPrincipal) async throws -> [String: String] {
        if let workProjects { return workProjects }
        var projects: [String: String] = [:]
        var query = MemoryQuery()
        query.categories = ["work"]
        query.limit = 500
        // 上限：项目数 × 每个项目的条目上限远小于它；数据异常时不无限读下去。
        while query.offset < 20_000 {
            let page = try await database.searchMemories(query, as: principal)
            for record in page {
                guard let section = record.section else { continue }
                let key = MemoryText.normalize(section)
                if projects[key] == nil { projects[key] = section }
            }
            if page.count < query.limit { break }
            query.offset += query.limit
        }
        workProjects = projects
        return projects
    }

    /// 每个小节（Work 为每个项目）的有效条目不超过上限。
    /// 与其他检查一样带着这次运行的访问主体去数：这个主体读不到的条目不计入（它也无从整理它们）。
    func checkSectionCapacity(category: String, section: ResolvedSection, as principal: AccessPrincipal) async throws {
        var count = 0
        for name in section.variants {
            var query = MemoryQuery()
            query.categories = [category]
            query.section = name
            query.limit = policy.maxItemsPerSection + 1
            count += try await database.searchMemories(query, as: principal).count
        }
        guard count < policy.maxItemsPerSection else {
            throw WriteRejection(
                "section_full",
                "\(category) / \(section.name) 已经有 \(policy.maxItemsPerSection) 条记忆，不能再新增。先更新或合并已有的条目（update_memory、merge_memories），或撤下已经不成立的。"
            )
        }
    }

    // MARK: - 分区专属规则

    /// 信息归属、诊断措辞、Social 不接受的判断。
    ///
    /// 记忆分区与隐私等级正交（2026-11-27 确认）：Health / Finance 不再有类别级的写入限制（本人原话证据、最低等级），
    /// 与其他分区一样按证据、归属与时效判断。归属由模型在 `subject` 里声明；看不出说的是谁的内容不形成记忆。
    /// "用户读到的内容不是用户自己的情况"这一条代码判断不了，由提示词约束、由评测检验。
    /// - Parameter textChanged: 文字没有变（只换了小节）时为 false，不重新检查归属。
    func checkCategoryRules(
        text: String, category: String, section: ResolvedSection, facts: MemoryFacts, evidence cited: ResolvedEvidence,
        textChanged: Bool = true
    ) throws {
        if textChanged, facts.subject == "unclear" {
            throw WriteRejection(
                "unclear_subject",
                "看不出这条内容说的是谁时不要写成记忆。屏幕上读到的文章、搜索结果、别人的消息说的不是用户本人；确实是用户自己的情况，把 subject 设为 self 并引用能说明这一点的证据。"
            )
        }
        if category == "health", section.key != "diagnoses", MemoryText.matches(MemoryText.diagnosisPattern, text) {
            // 出处：`CategoryUpdater.candidate` 的 health 分支。
            let diagnoses = MemorySections.health.first { $0.key == "diagnoses" }?.name(language) ?? "diagnoses"
            let concerns = MemorySections.health.first { $0.key == "concerns" }?.name(language) ?? "concerns"
            throw WriteRejection(
                "diagnosis_wording",
                "诊断性的措辞（确诊、患有……）只能出现在「\(diagnoses)」小节，而且只记录用户明确说过的、由医生给出的诊断。健康方面的担心写成\"关注 / 担心……\"，放在「\(concerns)」。"
            )
        }
        if category == "social" {
            let judgements = MemoryText.socialJudgements(in: text)
            if !judgements.isEmpty {
                let kinds = judgements.map(\.rawValue).joined(separator: "、")
                throw WriteRejection(
                    "social_inference",
                    "social 分区不记录对他人\(kinds)的判断。只写有明确依据的事实：这个人是谁、与用户是什么关系、谈了什么、约定了什么。确实是对方或用户写下的原话时，用引号引述。"
                )
            }
        }
    }

    /// 财务条目：提到金额时必须带数值、币种、日期与日期类型，写进结构化字段，并保证文字里看得到日期与币种。
    /// 出处：`CategoryUpdater.candidate` 的 finance 分支（docs/memory.md §4.2 第 7 条：财务数据必须带时间、币种和来源；来源即证据）。
    func financeEntry(text: String, facts: MemoryFacts) throws -> (text: String, attributes: [String: String]) {
        let mentionsMoney = !(facts.amount ?? "").isEmpty || MemoryText.matches(MemoryText.moneyPattern, text)
        guard mentionsMoney else { return (text, [:]) }
        let currency = (facts.currency ?? "").uppercased()
        let date = facts.date ?? ""
        let dateType = facts.dateType ?? ""
        guard let amount = MemoryText.amount(facts.amount ?? ""), MemoryText.isCurrency(currency), MemoryText.isDate(date),
              dateType == "transaction" || dateType == "as_of"
        else {
            throw WriteRejection(
                "finance_fields_required",
                "提到金额的财务条目必须同时给出 amount（数字）、currency（三个大写字母的币种代码，如 JPY、CNY、USD）、date（YYYY-MM-DD）与 date_type（transaction 表示交易发生日，as_of 表示余额或持仓的截至日）。缺任何一项都不写入。"
            )
        }
        var annotated = text
        if !annotated.contains(date) {
            annotated += dateType == "transaction"
                ? language.pick("（交易日 \(date)）", " (transaction date \(date))", "（取引日 \(date)）")
                : language.pick("（截至 \(date)）", " (as of \(date))", "（\(date) 時点）")
        }
        if !annotated.uppercased().contains(currency) { annotated += "〔\(amount) \(currency)〕" }
        let attributes = ["amount": amount, "cur": currency, dateType == "transaction" ? "txn" : "asof": date]
        assert(attributes.keys.allSatisfy(MemoryText.isAttributeKey))
        return (annotated, attributes)
    }

    // MARK: - 重复

    enum Duplicate: Sendable {
        case none
        /// 同一分区里规范化后文字相同。
        case sameText(MemoryRecord)
        /// 同一分区里几乎相同。
        case nearlySame(MemoryRecord)
        /// 另一个分区里几乎相同。
        case elsewhere(MemoryRecord)
    }

    /// 重复检查。存储层只挡逐字节相同的；这里处理规范化后相同与近似重复。
    ///
    /// 先用全文索引取候选（文字的检索词取并集，按相关度取前若干条），再逐条算互相覆盖率——不与全部记忆逐一比较。
    /// 跨分区只在 Work / Goals / Social / Health / Finance 之间检查；General 是汇总，可以与各分区的内容相近。
    func findDuplicate(of text: String, category: String, excluding: String?, as principal: AccessPrincipal) async throws -> Duplicate {
        let terms = SearchTerms.queryTerms(text)
        guard !terms.isEmpty else { return .none }
        var query = MemoryQuery()
        query.categories = MemorySections.topicalCategories.contains(category)
            ? MemorySections.categories.filter { MemorySections.topicalCategories.contains($0) }
            : [category]
        query.keywords = terms.prefix(64).joined(separator: " ")
        query.match = .any
        query.limit = 40
        let candidates = try await database.searchMemories(query, as: principal).filter { $0.id != excluding }

        let normalized = MemoryText.normalize(text)
        let sameCategory = candidates.filter { $0.category == category }
        if let same = sameCategory.first(where: { MemoryText.normalize($0.text) == normalized }) { return .sameText(same) }
        if let near = sameCategory.first(where: { MemoryText.nearlySame(text, $0.text, threshold: policy.duplicateCoverage) }) {
            return .nearlySame(near)
        }
        if let other = candidates.first(where: {
            $0.category != category && MemoryText.nearlySame(text, $0.text, threshold: policy.duplicateCoverage)
        }) {
            return .elsewhere(other)
        }
        return .none
    }

    // MARK: - 防大量丢失

    /// 一次运行里撤下 / 合并掉的记忆数量有上限：总数的绝对上限，加上按分区的比例（见 `MemoryPolicy.minRetainedFraction`）。
    func checkRemoval(category: String, count: Int) async throws {
        let total = removedByCategory.values.reduce(0, +)
        guard total + count <= policy.maxRemovalsPerRun else {
            throw WriteRejection(
                "too_many_removals",
                "这次运行已经撤下 / 合并了 \(total) 条记忆，达到上限（\(policy.maxRemovalsPerRun)）。不要再撤下或合并；其余的留到之后的运行。"
            )
        }
        let baseline: Int
        if let known = removalBaseline[category] {
            baseline = known
        } else {
            baseline = try await database.derivedStatistics().activeMemoriesByCategory[category] ?? 0
            removalBaseline[category] = baseline
        }
        let removed = removedByCategory[category, default: 0] + count
        if baseline >= policy.lossGuardMinimumItems, Double(baseline - removed) < Double(baseline) * policy.minRetainedFraction {
            throw WriteRejection(
                "too_many_removals",
                "\(category) 分区在这次运行开始时有 \(baseline) 条记忆，一次运行撤下 / 合并掉的不能超过一半。这一条先保留。"
            )
        }
    }
}

extension MemoryWriter {
    /// 长期记忆不引用输入框里的草稿：草稿可能被改掉、删掉、从没发出。E11 里增量运行的边界落在打字中途时，
    /// 只看到草稿的运行把它写成了用户的决定，引用的是"助手的提问 + 草稿"——草稿之外的证据只是上下文，
    /// 所以"还有别的证据就放行"拦不住它。引用发出之后的那条消息（列表里的内容）即可；活动记录可以照常提到草稿。
    /// 只有辅助功能报告了输入框时才认得出草稿；只有整屏识别的数据不受影响（那里草稿与消息无从区分）。
    func checkNoDrafts(_ cited: ResolvedEvidence) throws {
        guard cited.draftBlocks > 0 else { return }
        throw WriteRejection(
            "evidence_draft",
            "evidence 里有输入框里尚未发送的草稿（〔输入框〕）。草稿可能被改掉或没有发出，不能作为长期记忆的证据。"
                + "改为引用发出之后的那条消息；这次运行里还没有发出的，留给之后的运行。"
        )
    }
}

