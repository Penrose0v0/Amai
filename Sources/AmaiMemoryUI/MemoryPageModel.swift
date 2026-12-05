// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import enum AmaiCore.PrivacyLevel
import struct AmaiCore.PrivacyVerdict
import AmaiStore
import Foundation
import Observation

/// 新建或编辑一条记忆时的草稿。
public struct MemoryEditor: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case create
        case edit(id: String)
    }

    /// 结构化字段的一行（如财务的金额与币种）。
    public struct Field: Sendable, Equatable, Identifiable {
        public let id: UUID
        public var key: String
        public var value: String

        public init(id: UUID = UUID(), key: String = "", value: String = "") {
            self.id = id
            self.key = key
            self.value = value
        }
    }

    public let mode: Mode
    /// 新建时可选；编辑时不能换分区（换分区等于另写一条）。
    public var category: String
    /// 空字符串表示不属于任何小节。
    public var section: String
    public var text: String
    public var fields: [Field]
    /// 只在新建时使用：用户自己选的等级，默认 L1。已有记忆的等级在详情里单独调整。
    public var level: PrivacyLevel
    public internal(set) var error: MemoryUIError?
    public internal(set) var isSaving = false

    /// 编辑前的内容：没有改动的部分不写入，避免无谓地产生历史版本、也不改动导入时逐字节保留的原文。
    let original: (section: String, text: String, attributes: [String: String])?

    public static func == (a: MemoryEditor, b: MemoryEditor) -> Bool {
        a.mode == b.mode && a.category == b.category && a.section == b.section && a.text == b.text && a.fields == b.fields
            && a.level == b.level && a.error == b.error && a.isSaving == b.isSaving
    }

    init(creatingIn category: String) {
        mode = .create
        self.category = category
        section = ""
        text = ""
        fields = []
        level = .personal
        original = nil
    }

    init(editing record: MemoryRecord) {
        mode = .edit(id: record.id)
        category = record.category
        section = record.section ?? ""
        text = record.text
        fields = record.attributes.keys.sorted().map { Field(key: $0, value: record.attributes[$0] ?? "") }
        level = record.privacyLevel ?? .personal
        original = (record.section ?? "", record.text, record.attributes)
    }

    /// 字段表：去掉名字为空的行；名字重复时报错。
    func attributes() throws -> [String: String] {
        var result: [String: String] = [:]
        for field in fields {
            let key = field.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            guard result[key] == nil else { throw MemoryUIError.duplicateField }
            result[key] = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }
}

/// 删除一条记忆之前给用户看的说明。
public struct MemoryDeletionPrompt: Sendable, Equatable {
    public let id: String
    public let text: String
    /// 此前被合并进它、会一并删除的旧条目数；没能读出来时为 nil。
    public let mergedCount: Int?
    /// 会一并删除的历史版本数；没能读出来时为 nil。
    public let revisionCount: Int?

    public var message: String {
        if let mergedCount, let revisionCount {
            return String(localized: "这条记忆、此前被合并进它的 \(mergedCount) 条旧条目和 \(revisionCount) 个历史版本会一起删除，无法恢复。")
        }
        return String(localized: "这条记忆、此前被合并进它的旧条目和它的全部历史版本会一起删除，无法恢复。")
    }
}

/// 记忆页的状态与操作：按分区与小节浏览有效记忆、"全部"里看最近的变化、关键词检索、查看详情、证据与历史版本；
/// 新建、编辑、确认、撤下、删除、调整隐私等级（切换之前全部不可用，见 `isReadOnly`）。
/// 社交分类按人物组织：人物列表、人物页、合并建议与关联的增减在 `MemoryPageModel+People.swift`。
@MainActor
@Observable
public final class MemoryPageModel {
    public enum Phase: Sendable, Equatable {
        case idle, loading, loaded
        case failed(MemoryUIError)
    }

    public enum DetailPhase: Sendable, Equatable {
        case none, loading
        case loaded(MemoryRecord)
        case missing
        case failed(MemoryUIError)
    }

    public enum RevisionsPhase: Sendable, Equatable {
        case hidden, loading
        case loaded([MemoryRevision])
        case failed(MemoryUIError)
    }

    /// 当前分区；nil 表示"全部"。改动后调用 `load()`（或直接用 `show(category:)`）。
    public var category: String?
    public var keywords = ""

    public private(set) var phase = Phase.idle
    /// 当前页的记忆。
    /// - 某个分区：有效（active）的记忆，按小节与小节内的顺序；
    /// - "全部"：有效的与已撤下的，按最近一次内容变化的时间从新到旧（最近的变化）；
    /// - 有关键词时：有效的记忆，按相关度。
    public private(set) var memories: [MemoryRecord] = []
    /// 当前分区里已撤下的记忆（历史），新的在前。"全部"与检索时为空。
    public private(set) var retired: [MemoryRecord] = []
    /// 当前分区里用户手写的笔记（旧 Markdown 记忆里系统区块之外的内容）。"全部"与检索时为空。
    public private(set) var notes: [NoteRecord] = []
    /// 最近一次修改之前的版本，按记忆标识。界面在"最近的变化"里按需读取（`loadPreviousVersion`）。
    public private(set) var previousVersions: [String: MemoryRevision] = [:]
    public private(set) var hasMore = false
    public private(set) var isLoadingMore = false
    /// 当前结果对应的关键词（空表示没有关键词）。
    public private(set) var submittedKeywords = ""

    public private(set) var selection: String?
    public private(set) var detail = DetailPhase.none
    public private(set) var evidence = EvidencePhase.none
    public private(set) var revisions = RevisionsPhase.hidden

    /// 一次写入正在进行。
    public internal(set) var isWorking = false
    /// 最近一次操作失败的原因；下一次操作开始时清除。
    public internal(set) var actionError: MemoryUIError?
    /// 操作成功但需要告诉用户的情况（例如新建时发现已有相同的记忆）。
    public internal(set) var notice: String?

    /// 人物：列表、正在看的人物页、合并建议、档案的草稿与等待确认的操作。没有注入人物的读写时始终是空的。
    public var people = PeopleState()

    /// 非 nil 时正在新建或编辑。界面直接修改它的字段，`saveEditor()` 写入。
    public var editor: MemoryEditor?
    /// 非 nil 时等待用户确认删除。
    public private(set) var pendingDeletion: MemoryDeletionPrompt?

    public let export: MemoryExportModel

    let env: MemoryManagementEnvironment
    private let pageSize: Int
    private var generation = 0

    private let calendar: Calendar
    private var requestedPrevious: Set<String> = []

    /// 分区页里最多列出多少条已撤下的记忆。
    static let retiredLimit = 100
    /// 按人物组织的社交分类一次读出多少条有效记忆："尚未关联人物"要在全部社交记忆里分出来，不能只看第一页。
    /// 超过这个数的部分仍然可以"加载更多"。
    static let socialLimit = 2000

    public init(env: MemoryManagementEnvironment, category: String? = nil, pageSize: Int = 200, calendar: Calendar = .current) {
        self.env = env
        self.category = category
        self.pageSize = max(1, pageSize)
        self.calendar = calendar
        export = MemoryExportModel(env: env)
    }

    var displayCalendar: Calendar { calendar }
    var currentTime: Date { env.now() }
    /// 当前结果是不是一次关键词检索。
    public var isSearchResult: Bool { !submittedKeywords.isEmpty }

    /// 切换之前只能预览。
    public var isReadOnly: Bool { env.isPreview }

    /// 是否有跳转到证据的入口（由 App 提供）。
    public var canOpenEvidence: Bool { env.openEvidence != nil }

    public var selectedMemory: MemoryRecord? {
        if case .loaded(let record) = detail { return record }
        return nil
    }

    // MARK: 浏览与检索

    public func refreshIfNeeded() async {
        if phase == .idle { await load() }
    }

    /// 按当前分区与关键词重新读取，从第一页开始。
    public func load() async {
        generation += 1
        let current = generation
        let query = makeQuery(offset: 0)
        phase = .loading
        do {
            let page = try await env.searchMemories(query)
            var loaded = Array(page.prefix(pageSize))
            var more = page.count > pageSize
            if env.people != nil, query.categories == ["social"], query.keywords == nil {
                while more, loaded.count < Self.socialLimit {
                    var next = query
                    next.offset = loaded.count
                    let following = try await env.searchMemories(next)
                    let known = Set(loaded.map(\.id))
                    let fresh = following.prefix(pageSize).filter { !known.contains($0.id) }
                    more = following.count > pageSize && !fresh.isEmpty
                    loaded += fresh
                }
            }
            // 分区页另外读出这个分区里用户手写的笔记与已撤下的记忆；"全部"与检索不需要。
            var categoryNotes: [NoteRecord] = []
            var history: [MemoryRecord] = []
            if let category, query.keywords == nil {
                categoryNotes = try await env.notes(.category(category))
                var retiredQuery = MemoryQuery()
                retiredQuery.categories = [category]
                retiredQuery.statuses = [.retired]
                retiredQuery.order = .recentlyUpdated
                retiredQuery.limit = Self.retiredLimit
                history = try await env.searchMemories(retiredQuery)
            }
            let peopleSnapshot = try await loadPeople(category: query.categories.first, keywords: query.keywords)
            guard current == generation else { return }
            submittedKeywords = query.keywords ?? ""
            memories = loaded
            hasMore = more
            retired = history
            notes = categoryNotes
            apply(peopleSnapshot)
            // 内容可能刚被改过：上一版的缓存整体作废，界面会按需重新读取。
            previousVersions = [:]
            requestedPrevious = []
            phase = .loaded
        } catch {
            guard current == generation else { return }
            // 出错时不保留旧结果，也不显示成空列表。
            memories = []
            retired = []
            notes = []
            hasMore = false
            // 正在看的人物页留着标识：重试成功之后回到那一页，而不是掉回列表。
            let person = people.selectedId
            apply(nil)
            people.selectedId = person
            phase = .failed(MemoryUIError(error))
        }
    }

    /// 读出一条记忆最近一次修改之前的版本（"最近的变化"里显示改动之前的文字）。每条只读一次；读不出来就不显示。
    public func loadPreviousVersion(of id: String) async {
        guard requestedPrevious.insert(id).inserted else { return }
        let current = generation
        guard let last = try? await env.memoryRevisions(id).last, current == generation else { return }
        previousVersions[id] = last
    }

    public func loadMore() async {
        guard phase == .loaded, hasMore, !isLoadingMore else { return }
        let current = generation
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await env.searchMemories(makeQuery(offset: memories.count))
            guard current == generation else { return }
            let known = Set(memories.map(\.id))
            memories += page.prefix(pageSize).filter { !known.contains($0.id) }
            hasMore = page.count > pageSize
        } catch {
            guard current == generation else { return }
            actionError = MemoryUIError(error)
        }
    }

    /// 换一个分区（nil 为"全部"）并重新读取。换了分区就收起详情：它说的是上一个分区里的那一条；
    /// 正在看的人物页也一并收起。
    public func show(category: String?) async {
        if category != self.category {
            await select(nil)
            people.selectedId = nil
            people.page = .none
            // 上一次"识别人物"的结果只留在社交分类里；正在进行的那一次不受影响。
            if people.identification != .running { people.identification = .idle }
        }
        self.category = category
        await load()
    }

    /// 提交工具栏里的关键词：从人物页回到列表，再按关键词读取（结果里人物在前、记忆在后）。
    public func submitSearch() async {
        if !keywords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, people.selectedId != nil {
            if selection != nil { await select(nil) }
            people.selectedId = nil
            people.page = .none
        }
        await load()
    }

    /// 清掉关键词，回到按分区浏览。
    public func clearSearch() async {
        guard !keywords.isEmpty || !submittedKeywords.isEmpty else { return }
        keywords = ""
        await load()
    }

    private func makeQuery(offset: Int) -> MemoryQuery {
        var query = MemoryQuery()
        if let category { query.categories = [category] }
        let trimmed = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        query.keywords = trimmed.isEmpty ? nil : trimmed
        query.statuses = [.active]
        if category == nil, query.keywords == nil {
            // "全部"是最近的变化：新增、改写与撤下都算。
            query.statuses = [.active, .retired]
            query.order = .recentlyUpdated
        }
        query.limit = pageSize + 1
        query.offset = offset
        return query
    }

    // MARK: 详情

    public func select(_ id: String?) async {
        guard id != selection else { return }
        selection = id
        revisions = .hidden
        actionError = nil
        notice = nil
        people.linked = []
        guard let id else {
            detail = .none
            evidence = .none
            return
        }
        detail = .loading
        await reloadDetail(id)
    }

    private func reloadDetail(_ id: String) async {
        do {
            let record = try await env.memory(id)
            guard selection == id else { return }
            if let record {
                detail = .loaded(record)
                await reloadLinkedPeople()
                await reloadEvidence(record.id)
            } else {
                detail = .missing
                evidence = .none
            }
        } catch {
            guard selection == id else { return }
            detail = .failed(MemoryUIError(error))
            evidence = .none
        }
    }

    private func reloadEvidence(_ id: String) async {
        evidence = .loading
        do {
            let loaded = try await EvidenceLoader.load(.memory(id), env: env)
            guard selection == id || selectedMemory?.id == id else { return }
            evidence = loaded ?? .loaded([], hidden: 0)
        } catch {
            evidence = .failed(MemoryUIError(error))
        }
    }

    /// 读取历史版本（只有用户本人可读）。
    public func showRevisions() async {
        guard let record = selectedMemory else { return }
        revisions = .loading
        do {
            let loaded = try await env.memoryRevisions(record.id)
            guard selectedMemory?.id == record.id else { return }
            revisions = .loaded(loaded)
        } catch {
            revisions = .failed(MemoryUIError(error))
        }
    }

    public func hideRevisions() {
        revisions = .hidden
    }

    /// 跳到证据对应的活动或感知数据。
    public func open(_ item: EvidenceItem) {
        guard let destination = item.destination else { return }
        env.openEvidence?(destination)
    }

    // MARK: 新建与编辑

    /// 开始新建一条用户自己写的记忆，放在当前分区（全部分区时放在综合）。
    public func beginCreate() {
        guard writable() else { return }
        editor = MemoryEditor(creatingIn: category ?? "general")
    }

    public func beginEdit() {
        guard writable(), let record = selectedMemory, record.status == .active else { return }
        editor = MemoryEditor(editing: record)
    }

    public func cancelEditor() {
        guard editor?.isSaving != true else { return }
        editor = nil
    }

    public func addEditorField() {
        editor?.fields.append(MemoryEditor.Field())
    }

    public func removeEditorField(_ id: UUID) {
        editor?.fields.removeAll { $0.id == id }
    }

    /// 写入草稿。新建记为用户写的（`by: .user`），等级为用户选的（basis `user`）；编辑只写入改动过的部分。
    public func saveEditor() async {
        guard var draft = editor, !draft.isSaving else { return }
        guard writable() else {
            editor?.error = .readOnly
            return
        }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let section = draft.section.trimmingCharacters(in: .whitespacesAndNewlines)
        let attributes: [String: String]
        do {
            guard !text.isEmpty else { throw MemoryUIError.emptyText }
            attributes = try draft.attributes()
        } catch {
            editor?.error = MemoryUIError(error)
            return
        }
        draft.isSaving = true
        draft.error = nil
        editor = draft
        do {
            switch draft.mode {
            case .create:
                let creation = try await env.createMemory(MemoryWrite(
                    category: draft.category, section: section.isEmpty ? nil : section, text: text, attributes: attributes,
                    privacy: .fixed(PrivacyVerdict(level: draft.level, basis: .user))
                ))
                editor = nil
                if draft.category != category, category != nil { category = draft.category }
                await load()
                selection = nil
                await select(creation.id)
                if creation.alreadyExisted {
                    notice = String(localized: "同一分类里已经有一条文字完全相同的记忆，没有新建；已为你选中它。")
                }
            case .edit(let id):
                var change = MemoryChange()
                let original = draft.original
                // 与原文逐字节相同的部分不写入（导入的原文可能带首尾空白，没有改动时不应被裁掉）。
                if original.map({ !Self.identical($0.text, draft.text) }) ?? true { change.text = text }
                if original.map({ !Self.identical($0.section, draft.section) }) ?? true {
                    change.section = .moved(to: section.isEmpty ? nil : section)
                }
                if original.map({ $0.attributes != attributes }) ?? true { change.attributes = attributes }
                if change.text != nil || change.section != .unchanged || change.attributes != nil {
                    _ = try await env.updateMemory(id, change)
                }
                editor = nil
                await refreshAfterWrite(id)
            }
        } catch {
            editor?.isSaving = false
            editor?.error = MemoryUIError(error)
        }
    }

    // MARK: 确认、撤下、删除、等级

    /// 确认选中的记忆：它从此受用户修改保护。
    public func confirmSelected() async {
        guard let record = selectedMemory, record.status == .active else { return }
        await perform(record.id) { env in try await env.confirmMemory(record.id) }
    }

    /// 撤下选中的记忆：不再有效，行与历史保留。
    public func retireSelected() async {
        guard let record = selectedMemory, record.status == .active else { return }
        await perform(record.id) { env in _ = try await env.retireMemory(record.id) }
    }

    /// 用户手动设定等级（L0–L4，可调低也可调高）。之后不再随来源变化。
    public func setLevel(_ level: PrivacyLevel) async {
        guard let record = selectedMemory else { return }
        await perform(record.id) { env in try await env.setMemoryPrivacy(record.id, level) }
    }

    /// 第一步：读出会一并删除的旧条目与历史版本数，等用户确认。
    public func requestDeleteSelected() async {
        guard writable(), let record = selectedMemory else { return }
        // 一并删除的是它自己与合并进它的各条旧条目的历史版本。读不出来时不给数字，删除仍然可以确认。
        let merged = try? await env.mergedMemories(record.id)
        var revisions: Int?
        if let merged {
            var total = 0
            for id in [record.id] + merged.map(\.id) {
                guard let count = try? await env.memoryRevisions(id).count else { total = -1; break }
                total += count
            }
            revisions = total >= 0 ? total : nil
        }
        guard selectedMemory?.id == record.id else { return }
        pendingDeletion = MemoryDeletionPrompt(
            id: record.id, text: record.text, mergedCount: merged?.count, revisionCount: revisions
        )
    }

    public func cancelDeletion() {
        pendingDeletion = nil
    }

    /// 第二步：确认后才删除。没有经过 `requestDeleteSelected()` 时什么都不做。
    public func confirmDeletion() async {
        guard let prompt = pendingDeletion, !isWorking else { return }
        pendingDeletion = nil
        guard writable() else { return }
        isWorking = true
        actionError = nil
        notice = nil
        defer { isWorking = false }
        do {
            _ = try await env.deleteMemory(prompt.id)
            selection = nil
            detail = .none
            evidence = .none
            revisions = .hidden
            people.linked = []
            await load()
        } catch {
            actionError = MemoryUIError(error)
        }
    }

    private func perform(_ id: String, _ work: @Sendable (MemoryManagementEnvironment) async throws -> Void) async {
        guard writable(), !isWorking else { return }
        isWorking = true
        actionError = nil
        notice = nil
        defer { isWorking = false }
        do {
            try await work(env)
        } catch {
            actionError = MemoryUIError(error)
        }
        // 不在界面上自己改数：成功与否都以数据库里的内容为准。
        await refreshAfterWrite(id)
    }

    private func refreshAfterWrite(_ id: String) async {
        await load()
        if selection == id {
            await reloadDetail(id)
            if case .loaded = revisions { await showRevisions() }
        }
    }

    /// 只读预览里拒绝所有编辑类操作，并说明原因。
    func writable() -> Bool {
        guard !isReadOnly else {
            actionError = .readOnly
            return false
        }
        return true
    }

    /// 逐字节比较：Swift 的字符串相等按 Unicode 规范等价判断。
    static func identical(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }
}
