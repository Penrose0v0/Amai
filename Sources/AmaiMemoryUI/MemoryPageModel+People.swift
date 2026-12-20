// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import enum AmaiCore.PrivacyLevel
import struct AmaiCore.PrivacyVerdict
import AmaiModels
import Foundation

/// 记忆页里与人物（ADR-0016）有关的读取与操作。
///
/// 社交分类按人物组织：人物列表（最近有动静的在前）、待确认的合并建议、还没有关联到任何人的社交记忆；
/// 点一个人打开人物页，里面是这个人在各个分类里关联的记忆。每条记忆的详情里列出它关联的人物。
///
/// 和记忆的操作一样：每次写入之后整页重新读取，界面上的内容以存储层为准，不在这里自己改数。
/// 合并只在用户确认之后进行、可以撤销；用户解除的关联、删除的档案，存储层会记住，自动流程不会再建回来。
extension MemoryPageModel {
    // MARK: 状态

    /// 有没有注入人物的读写。没有时社交分类仍按小节显示。
    public var peopleAvailable: Bool { env.people != nil }

    /// 社交分类正按人物显示。
    public var showsPeople: Bool { peopleAvailable && category == "social" }

    /// 正在看的人物页；没有或还在读取时为 nil。
    public var personPage: PersonPage? {
        if case .loaded(let page) = people.page { return page }
        return nil
    }

    /// 还没有关联到任何人的社交记忆（只在社交分类、没有关键词时有内容）。这些记忆不能因为按人物组织就看不到了。
    public var unlinkedSocial: [MemoryRecord] {
        guard showsPeople, !isSearchResult else { return [] }
        return memories.filter { people.links[$0.id]?.isEmpty ?? true }
    }

    /// 界面是否提供"识别人物"：App 接上了识别、不是只读预览、确实有没关联的社交记忆。
    public var canIdentifyPeople: Bool {
        env.people?.identify != nil && !isReadOnly && (!unlinkedSocial.isEmpty || people.identification != .idle)
    }

    // MARK: 读取

    struct PeopleSnapshot {
        var overview: [PersonOverview] = []
        var links: [String: [String]] = [:]
        var suggestions: [PersonMergeSuggestion] = []
        var matches: [PersonOverview] = []
        var selectedId: String?
        var page: PersonPage?
    }

    /// 读出人物列表、关联与（社交分类里的）合并建议、检索结果，以及正在看的人物页。没有注入人物的读写时为 nil。
    func loadPeople(category: String?, keywords: String?) async throws -> PeopleSnapshot? {
        guard let source = env.people else { return nil }
        var snapshot = PeopleSnapshot()
        snapshot.overview = try await source.overview()
        snapshot.links = try await source.links()
        let byId = Dictionary(snapshot.overview.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if category == "social" {
            // 建议里的两份档案都还有效、而且确实是两份时才显示：其中一份被删除或已经并走之后，这条建议就没有意义了。
            for merge in try await source.merges([.proposed], nil) {
                guard merge.keptId != merge.mergedId, let kept = byId[merge.keptId], let merged = byId[merge.mergedId] else { continue }
                snapshot.suggestions.append(PersonMergeSuggestion(merge: merge, kept: kept.person, merged: merged.person))
            }
            if let id = people.selectedId, let page = try await loadPersonPage(id, source: source) {
                // 被并入别的档案之后，旧标识读到的是保留的那份：跟过去。
                snapshot.selectedId = page.person.id
                snapshot.page = page
            }
        }
        // 检索不限分区，人物也一样：在哪个分类里搜都能找到人。
        if let keywords {
            snapshot.matches = try await source.search(keywords).map { person in
                byId[person.id] ?? PersonOverview(person: person, memoryCount: 0, lastMemoryAt: nil)
            }
        }
        return snapshot
    }

    private func loadPersonPage(_ id: String, source: PeopleEnvironment) async throws -> PersonPage? {
        guard let person = try await source.person(id), let memories = try await source.memories(person.id) else { return nil }
        var evidence: [EvidenceItem] = []
        for link in try await source.sources(person.id) {
            let description = link.state == .valid ? try await env.describeEvidence(link.target) : nil
            evidence.append(EvidenceItem(link: link, description: description))
        }
        let revisions = try await source.revisions(person.id)
        let names = Dictionary(
            try await source.mergedProfiles(person.id).map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first }
        )
        let merges = try await source.merges([.merged], person.id).filter { $0.keptId == person.id }
            .map { PersonMergeEntry(merge: $0, name: names[$0.mergedId]) }
        return PersonPage(person: person, memories: memories, evidence: evidence, revisions: revisions, merges: merges)
    }

    func apply(_ snapshot: PeopleSnapshot?) {
        people.overview = snapshot?.overview ?? []
        people.links = snapshot?.links ?? [:]
        people.suggestions = snapshot?.suggestions ?? []
        people.matches = snapshot?.matches ?? []
        people.selectedId = snapshot?.selectedId
        people.page = snapshot?.page.map(PersonPagePhase.loaded) ?? .none
    }

    /// 详情里选中的那条记忆关联了哪些人。读不出来时当作没有，不挡住详情的其余部分。
    func reloadLinkedPeople() async {
        guard let source = env.people, let id = selectedMemory?.id else {
            people.linked = []
            return
        }
        let linked = (try? await source.linkedPeople([id]))?[id] ?? []
        guard selectedMemory?.id == id else { return }
        people.linked = linked
    }

    // MARK: 导航

    /// 打开一个人的人物页（切到社交分类）。标识是被并入的旧档案时打开保留的那份；已经不存在时回到列表并说明。
    public func showPerson(id: String) async {
        guard peopleAvailable else { return }
        if selection != nil { await select(nil) }
        actionError = nil
        notice = nil
        // 从别的分类过来：那里的关键词不带到社交分类里。
        if category != "social" { keywords = "" }
        category = "social"
        people.selectedId = id
        if personPage?.person.id != id {
            people.page = .loading
            people.showsHistory = false
            people.showsRevisions = false
            people.showsEvidence = false
        }
        await load()
        if people.selectedId == nil, phase == .loaded { actionError = .notFound }
    }

    /// 从人物页回到人物列表。
    public func closePerson() async {
        guard people.selectedId != nil else { return }
        if selection != nil { await select(nil) }
        people.selectedId = nil
        people.page = .none
    }

    // MARK: 新建与编辑

    /// 开始新建一份人物档案。`memoryId` 是新建之后顺手关联的记忆（从记忆详情里新建时）。
    public func beginCreatePerson(linking memoryId: String? = nil) {
        guard peopleAvailable, writable() else { return }
        people.editor = PersonEditor(creatingLinkedTo: memoryId)
    }

    public func beginEditPerson() {
        guard writable(), let person = personPage?.person else { return }
        people.editor = PersonEditor(editing: person)
    }

    public func cancelPersonEditor() {
        guard people.editor?.isSaving != true else { return }
        people.editor = nil
    }

    public func addPersonAlias() {
        people.editor?.aliases.append(PersonEditor.Alias())
    }

    public func removePersonAlias(_ id: UUID) {
        people.editor?.aliases.removeAll { $0.id == id }
    }

    public func addPersonField() {
        people.editor?.custom.append(MemoryEditor.Field())
    }

    public func removePersonField(_ id: UUID) {
        people.editor?.custom.removeAll { $0.id == id }
    }

    /// 草稿里的名称是否与一份已有的档案同名（或与它的某个别名相同）。只用来提醒：同名不代表是同一个人，
    /// 保存之后仍然是两份独立的档案。
    public var personEditorNameIsTaken: Bool {
        guard let editor = people.editor else { return false }
        let key = PersonName.key(editor.name)
        guard !key.isEmpty else { return false }
        return people.overview.contains { overview in
            if case .edit(let id) = editor.mode, id == overview.id { return false }
            return overview.person.names.contains { PersonName.key($0) == key }
        }
    }

    /// 写入草稿。新建记为用户建的，等级为用户选的；编辑只写入改动过的部分。存储层拒绝时把原因留在草稿上。
    public func savePersonEditor() async {
        guard var draft = people.editor, !draft.isSaving else { return }
        guard let source = env.people, writable() else {
            people.editor?.error = .readOnly
            return
        }
        let name = PersonName.clean(draft.name)
        let aliases = draft.aliasList()
        let attributes: [String: String]
        do {
            guard !name.isEmpty else { throw MemoryUIError.personNameEmpty }
            attributes = try draft.attributes()
        } catch {
            people.editor?.error = MemoryUIError(error)
            return
        }
        draft.isSaving = true
        draft.error = nil
        people.editor = draft
        do {
            switch draft.mode {
            case .create(let memoryId):
                let created = try await source.create(
                    PersonWrite(
                        displayName: name, aliases: aliases, attributes: attributes,
                        privacy: .fixed(PrivacyVerdict(level: draft.level, basis: .user))
                    ),
                    memoryId.map { [$0] } ?? []
                )
                people.editor = nil
                if memoryId != nil {
                    // 从记忆详情里新建的：留在原地，详情里多出这个人。
                    await load()
                    await reloadLinkedPeople()
                } else {
                    await showPerson(id: created.id)
                }
            case .edit(let id):
                var change = PersonChange()
                if let original = draft.original {
                    if !Self.identical(original.displayName, name) { change.displayName = name }
                    if original.aliases != aliases { change.aliases = aliases }
                    if original.attributes != attributes { change.attributes = attributes }
                } else {
                    change = PersonChange(displayName: name, aliases: aliases, attributes: attributes)
                }
                if change.displayName != nil || change.aliases != nil || change.attributes != nil {
                    _ = try await source.update(id, change)
                }
                people.editor = nil
                await load()
                await reloadLinkedPeople()
            }
        } catch {
            people.editor?.isSaving = false
            people.editor?.error = MemoryUIError(error)
        }
    }

    // MARK: 等级、关联

    /// 用户手动设定这份档案的等级（L0–L4）。之后不再随来源变化。
    public func setPersonLevel(_ level: PrivacyLevel) async {
        guard let person = personPage?.person else { return }
        await performPeople { try await $0.setPrivacy(person.id, level) }
    }

    /// 把详情里选中的那条记忆关联到一个人。
    public func linkSelectedMemory(to personId: String) async {
        guard let memory = selectedMemory else { return }
        await performPeople { _ = try await $0.link(personId, memory.id) }
    }

    /// 可以关联到选中的那条记忆的人物：还没有关联它的。
    public var linkablePeople: [PersonOverview] {
        let linked = Set(people.linked.map(\.id))
        return people.overview.filter { !linked.contains($0.id) }
    }

    // MARK: 需要确认的操作

    /// 第一步：说明合并会发生什么，等用户确认（并决定合并之后用哪个名称）。
    public func requestMerge(_ suggestion: PersonMergeSuggestion) {
        guard writable() else { return }
        people.prompt = .merge(suggestion)
    }

    public func requestUndoMerge(_ entry: PersonMergeEntry) {
        guard writable(), let person = personPage?.person else { return }
        people.prompt = .undoMerge(entry, person: person)
    }

    public func requestUnlink(person: PersonRecord, memory: MemoryRecord) {
        guard writable() else { return }
        people.prompt = .unlink(person: person, memory: memory)
    }

    public func requestDeletePerson() {
        guard writable(), let page = personPage else { return }
        people.prompt = .delete(page.person, memoryCount: page.memories.count)
    }

    public func requestIdentifyPeople() {
        guard canIdentifyPeople, people.identification != .running, !unlinkedSocial.isEmpty else { return }
        people.prompt = .identify(count: unlinkedSocial.count)
    }

    public func cancelPersonPrompt() {
        people.prompt = nil
    }

    /// 第二步：确认之后才执行。没有经过对应的 `request…` 时什么都不做。
    /// - Parameter keeping: 只用于合并建议：合并之后保留哪一份（它的名称不变，另一份的名称成为别名）；不给时按建议里的。
    public func confirmPersonPrompt(keeping: String? = nil) async {
        guard let prompt = people.prompt else { return }
        people.prompt = nil
        switch prompt {
        case .merge(let suggestion):
            let ids = [suggestion.kept.id, suggestion.merged.id]
            let kept = keeping.flatMap { ids.contains($0) ? $0 : nil } ?? suggestion.kept.id
            let merged = ids.first { $0 != kept } ?? suggestion.merged.id
            await performPeople { _ = try await $0.merge(kept, merged, suggestion.merge.id) }
        case .undoMerge(let entry, _):
            await performPeople { try await $0.undoMerge(entry.merge.id) }
        case .unlink(let person, let memory):
            // 在这个人的页面上解除：这条记忆随即从页面上消失，详情也一并收起。
            if people.selectedId == person.id, selection == memory.id { await select(nil) }
            await performPeople { _ = try await $0.unlink(person.id, memory.id) }
        case .delete(let person, _):
            let deleted = await performPeople { _ = try await $0.delete(person.id) }
            if deleted, people.selectedId == person.id { await closePerson() }
        case .identify:
            await identifyPeople()
        }
    }

    /// 否决一条合并建议：这两份档案是不同的人，之后不会再提出。
    public func rejectMerge(_ suggestion: PersonMergeSuggestion) async {
        await performPeople { try await $0.rejectMerge(suggestion.merge.id) }
    }

    /// 让记忆生成的模型读一遍已有的记忆、识别人物并关联。界面不调用模型：这一步整个交给 App 注入的 `identify`。
    private func identifyPeople() async {
        guard let identify = env.people?.identify, writable(), people.identification != .running else { return }
        let before = showsPeople ? unlinkedSocial.count : nil
        people.identification = .running
        actionError = nil
        notice = nil
        let failure = await identify()
        await load()
        if let failure {
            people.identification = .failed(failure)
            return
        }
        guard let before, showsPeople else {
            people.identification = .idle
            return
        }
        let linked = max(0, before - unlinkedSocial.count)
        people.identification = .finished(
            linked > 0
                ? String(localized: "已经为 \(linked) 条社交记忆关联了人物。")
                : String(localized: "识别完成，没有找到可以关联的人物。")
        )
    }

    // MARK: 合并其他人物

    /// 人物页上的"合并其他人物…"：先选另一份档案。
    public func beginMergePicker() {
        guard writable(), let person = personPage?.person else { return }
        people.mergePicker = PersonMergePicker(person: person)
    }

    /// 可以并在一起的其他人物，按面板里输入的文字筛选。
    public var mergeCandidates: [PersonOverview] {
        guard let picker = people.mergePicker else { return [] }
        return PersonOrganizer.filter(people.overview.filter { $0.id != picker.person.id }, query: picker.query)
    }

    /// 选中另一份档案（nil 回到列表重新选）。
    public func chooseMergeTarget(_ id: String?) {
        guard people.mergePicker?.isWorking == false else { return }
        // 先读出来再写：读与写都经过 `people`，写在一个表达式里会同时访问它。
        let target = id.flatMap { id in people.overview.first { $0.id == id }?.person }
        people.mergePicker?.target = target
        people.mergePicker?.keepsCurrentName = true
        people.mergePicker?.error = nil
    }

    public func cancelMergePicker() {
        guard people.mergePicker?.isWorking != true else { return }
        people.mergePicker = nil
    }

    /// 合并：保留用户选的那一份（名称不变），另一份并进去。合并之后人物页跟到保留的那份上。
    public func confirmMergePicker() async {
        guard let picker = people.mergePicker, let target = picker.target, !picker.isWorking else { return }
        guard let source = env.people, writable() else {
            people.mergePicker?.error = .readOnly
            return
        }
        people.mergePicker?.isWorking = true
        people.mergePicker?.error = nil
        let kept = picker.keepsCurrentName ? picker.person.id : target.id
        let merged = picker.keepsCurrentName ? target.id : picker.person.id
        do {
            _ = try await source.merge(kept, merged, nil)
            people.mergePicker = nil
            if selection != nil { await select(nil) }
            await load()
        } catch {
            people.mergePicker?.isWorking = false
            people.mergePicker?.error = MemoryUIError(error)
        }
    }

    // MARK: 内部

    /// 做一次人物的写入，然后整页重新读取。返回是否成功；失败的原因留在 `actionError`。
    @discardableResult
    private func performPeople(_ work: @Sendable (PeopleEnvironment) async throws -> Void) async -> Bool {
        guard let source = env.people, writable(), !isWorking else { return false }
        isWorking = true
        actionError = nil
        notice = nil
        defer { isWorking = false }
        var succeeded = true
        do {
            try await work(source)
        } catch {
            actionError = MemoryUIError(error)
            succeeded = false
        }
        // 成功与否都以数据库里的内容为准。
        await load()
        await reloadLinkedPeople()
        return succeeded
    }
}
