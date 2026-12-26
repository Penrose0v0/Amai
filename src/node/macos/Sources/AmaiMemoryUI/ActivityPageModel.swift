// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import enum AmaiCore.PrivacyLevel
import struct AmaiCore.PrivacyVerdict
import AmaiModels
import Foundation
import Observation

/// 活动页里可以选中的一项。
public enum DayItem: Sendable, Hashable {
    case activity(String)
    /// 用户笔记或日终摘要。
    case note(String)
}

/// 编辑一条活动的草稿：标题、摘要与时间。
public struct ActivityEditor: Sendable, Equatable {
    public let id: String
    public var title: String
    public var summary: String
    public var start: Date
    public var end: Date
    public internal(set) var error: MemoryUIError?
    public internal(set) var isSaving = false
}

/// 新建或编辑一条笔记的草稿。
public struct NoteEditor: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case create
        case edit(id: String)
    }

    public let mode: Mode
    public var body: String
    /// 只在新建时使用：用户自己选的等级，默认 L1。
    public var level: PrivacyLevel
    public internal(set) var error: MemoryUIError?
    public internal(set) var isSaving = false
}

/// 删除之前给用户看的说明。
public enum DayDeletionPrompt: Sendable, Equatable {
    case activity(id: String, title: String)
    case note(id: String, excerpt: String)

    public var message: String {
        switch self {
        case .activity:
            String(localized: "删除这条活动后无法恢复。引用它的记忆会保留，它们指向这条活动的来源会标为「来源已删除」。它依据的屏幕记录不会被删除，之后的整理可能再次生成类似的活动；要连同依据一起删除，请使用「删除时间段」。")
        case .note:
            String(localized: "删除这条笔记后无法恢复。")
        }
    }
}

/// 这一天除了活动之外需要告诉用户的情况：为什么这里没有（或还没有）活动。
public enum DayStatus: Sendable, Equatable {
    /// 现在没有在记录屏幕。只在看今天时给出。
    case paused
    /// 这一天有屏幕记录还没有整理成活动。`since` 是最后一条活动结束的时刻；一条活动都没有时为 nil。
    case pending(since: Date?)
    /// 这一天有屏幕记录，但记忆生成没有开启，所以不会整理成活动。
    case generationOff
}

/// 活动页的状态与操作：按日期列出主数据库里的活动，当天的日终摘要与用户笔记分开显示；
/// 编辑活动的标题、摘要与时间，删除活动，调整等级，查看证据；新建、编辑、删除笔记（切换之前全部不可用）。
@MainActor
@Observable
public final class ActivityPageModel {
    public enum Phase: Sendable, Equatable {
        case idle, loading, loaded
        case failed(MemoryUIError)
    }

    /// 显示的日期（当天零点，按 `calendar` 的时区）。
    public private(set) var day: Date
    public private(set) var phase = Phase.idle
    /// 当天的活动，按开始时间从早到晚。
    public private(set) var activities: [ActivityRecord] = [] {
        didSet { statistics = DayActivityStatistics(activities) }
    }
    /// 当天活动的合计时长，以及哪些活动在同时进行。随 `activities` 更新。
    private(set) var statistics = DayActivityStatistics()
    /// 当天的日终摘要（`NoteRecord.isDayDigest`）：系统生成，只读。
    public private(set) var digests: [NoteRecord] = []
    /// 当天用户写下的笔记（含从旧 daily 文件导入的手写内容）。
    public private(set) var userNotes: [NoteRecord] = []

    /// 这一天为什么没有（或还没有）活动；没有需要说明的情况时为 nil。随 `load()` 更新。
    public private(set) var dayStatus: DayStatus?

    public private(set) var selection: DayItem?
    public private(set) var evidence = EvidencePhase.none

    /// 检索框里的关键词，由界面直接编辑；调用 `search()` 后生效。
    public var keywords = ""
    /// 非 nil 时显示检索结果（全部日期的活动，新的在前），而不是某一天。
    public private(set) var searchResults: [ActivityRecord]?
    public private(set) var searchError: MemoryUIError?
    public private(set) var isSearching = false

    public private(set) var isWorking = false
    public private(set) var actionError: MemoryUIError?
    public private(set) var notice: String?

    public var activityEditor: ActivityEditor?
    public var noteEditor: NoteEditor?
    public private(set) var pendingDeletion: DayDeletionPrompt?

    public let export: MemoryExportModel

    private let env: MemoryManagementEnvironment
    private let calendar: Calendar
    private var generation = 0
    private var searchGeneration = 0

    public init(env: MemoryManagementEnvironment, calendar: Calendar = .current) {
        self.env = env
        self.calendar = calendar
        day = calendar.startOfDay(for: env.now())
        export = MemoryExportModel(env: env)
    }

    public var isReadOnly: Bool { env.isPreview }
    public var canOpenEvidence: Bool { env.openEvidence != nil }
    public var dayKey: String { MemoryLabels.dayKey(day, calendar: calendar) }
    public var isToday: Bool { calendar.isDate(day, inSameDayAs: env.now()) }
    public var canSearch: Bool { env.searchActivities != nil }
    /// 活动的截图：这段时间里有截图的屏幕记录，以及读图。没有提供时界面不显示截图。
    var frameLoader: (@Sendable (_ activity: String, _ from: Date, _ to: Date, _ limit: Int) async throws -> [ObservationFrame])? { env.frames }
    var imageLoader: ScreenshotLoader? { env.image }
    var displayCalendar: Calendar { calendar }
    var currentTime: Date { env.now() }

    /// 最后一条活动结束之后多久还有屏幕记录，才算"还没整理完"。记忆生成按屏幕记录的时刻写活动的起止，
    /// 两者本来就差不到一两分钟。
    static let pendingSlack: TimeInterval = 180

    public var selectedActivity: ActivityRecord? {
        guard case .activity(let id) = selection else { return nil }
        return activities.first { $0.id == id }
    }

    /// 与这条活动同时进行的其他活动。
    func concurrentActivities(with record: ActivityRecord) -> [ActivityRecord] {
        let ids = statistics.concurrent[record.id] ?? []
        return ids.compactMap { id in activities.first { $0.id == id } }
    }

    public var selectedNote: NoteRecord? {
        guard case .note(let id) = selection else { return nil }
        return (userNotes + digests).first { $0.id == id }
    }

    // MARK: 日期与读取

    public func refreshIfNeeded() async {
        if phase == .idle { await load() }
    }

    public func setDay(_ date: Date) async {
        let target = calendar.startOfDay(for: date)
        guard target != day else {
            if phase == .idle { await load() }
            return
        }
        day = target
        selection = nil
        evidence = .none
        await load()
    }

    public func goToToday() async {
        await setDay(env.now())
    }

    /// 前后翻天；不翻到今天之后。
    public func shiftDay(by days: Int) async {
        guard let target = calendar.date(byAdding: .day, value: days, to: day) else { return }
        if target > calendar.startOfDay(for: env.now()) { return }
        await setDay(target)
    }

    /// 跳到某天（yyyy-MM-dd）的某条活动。供 App 实现证据跳转。
    public func show(activityId: String, day key: String) async {
        clearSearch()
        if let date = MemoryLabels.day(fromKey: key, calendar: calendar), date != day {
            day = date
            selection = nil
            await load()
        } else if phase != .loaded {
            await load()
        }
        await select(.activity(activityId))
    }

    public func load() async {
        generation += 1
        let current = generation
        let key = dayKey
        phase = .loading
        do {
            let records = try await env.activities(key)
            let notes = try await env.notes(.day(key))
            guard current == generation else { return }
            let sorted = records.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
            let status = await resolveDayStatus(lastActivityEnd: sorted.map(\.end).max())
            guard current == generation else { return }
            activities = sorted
            digests = notes.filter(\.isDayDigest)
            userNotes = notes.filter { !$0.isDayDigest }
            dayStatus = status
            phase = .loaded
            if let selection, !contains(selection) {
                self.selection = nil
                evidence = .none
            }
        } catch {
            guard current == generation else { return }
            activities = []
            digests = []
            userNotes = []
            dayStatus = nil
            phase = .failed(MemoryUIError(error))
        }
    }

    /// 这一天有没有还没整理成活动的屏幕记录、现在是不是暂停着。只读状态与时刻，不读内容；
    /// 查不出来（没有提供、读取失败）时不下结论，返回 nil。
    private func resolveDayStatus(lastActivityEnd: Date?) async -> DayStatus? {
        let now = env.now()
        let end = min(calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400), now)
        let status = await env.recordingStatus?()
        if end > day, let latest = (try? await env.latestObservation?(day, end)) ?? nil {
            let uncovered = latest.timeIntervalSince(lastActivityEnd ?? day) > Self.pendingSlack
            // 记忆生成已经整理过这一刻（那段屏幕记录没有形成活动，例如太短）：不算待整理。
            let processed = status?.processedUntil.map { $0 >= latest } ?? false
            if uncovered, status?.generationEnabled == false { return .generationOff }
            if uncovered, !processed { return .pending(since: lastActivityEnd) }
        }
        if isToday, status?.isPaused == true { return .paused }
        return nil
    }

    // MARK: 检索

    /// 按关键词检索全部日期的活动。关键词为空时回到按天浏览。
    public func search() async {
        let trimmed = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let searchActivities = env.searchActivities else {
            clearSearch()
            return
        }
        // 与按天读取分开计数：一次检索不应让正在进行的读取被当成过期的丢掉。
        searchGeneration += 1
        let current = searchGeneration
        isSearching = true
        defer { if current == searchGeneration { isSearching = false } }
        do {
            let found = try await searchActivities(trimmed)
            guard current == searchGeneration else { return }
            searchResults = found
            searchError = nil
        } catch {
            guard current == searchGeneration else { return }
            searchResults = []
            searchError = MemoryUIError(error)
        }
    }

    public func clearSearch() {
        searchGeneration += 1
        isSearching = false
        keywords = ""
        searchResults = nil
        searchError = nil
    }

    private func contains(_ item: DayItem) -> Bool {
        switch item {
        case .activity(let id): activities.contains { $0.id == id }
        case .note(let id): (userNotes + digests).contains { $0.id == id }
        }
    }

    // MARK: 选择与证据

    public func select(_ item: DayItem?) async {
        guard item != selection else { return }
        selection = item
        actionError = nil
        notice = nil
        evidence = .none
        if case .activity(let id) = item { await reloadEvidence(id) }
    }

    private func reloadEvidence(_ id: String) async {
        evidence = .loading
        do {
            let loaded = try await EvidenceLoader.load(.activity(id), env: env)
            guard selection == .activity(id) else { return }
            evidence = loaded ?? .loaded([], hidden: 0)
        } catch {
            guard selection == .activity(id) else { return }
            evidence = .failed(MemoryUIError(error))
        }
    }

    public func open(_ item: EvidenceItem) {
        guard let destination = item.destination else { return }
        env.openEvidence?(destination)
    }

    // MARK: 活动

    public func beginEditActivity() {
        guard writable(), let record = selectedActivity else { return }
        activityEditor = ActivityEditor(id: record.id, title: record.title, summary: record.summary, start: record.start, end: record.end)
    }

    public func cancelActivityEditor() {
        guard activityEditor?.isSaving != true else { return }
        activityEditor = nil
    }

    /// 写入标题、摘要与时间（`by: .user`）。之后这条活动受用户修改保护：自动整理只能延长时间、补充来源，不能改写或删除它。
    public func saveActivityEditor() async {
        guard var draft = activityEditor, !draft.isSaving else { return }
        guard writable() else {
            activityEditor?.error = .readOnly
            return
        }
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            activityEditor?.error = .emptyText
            return
        }
        guard draft.end >= draft.start else {
            activityEditor?.error = .invalidRange
            return
        }
        draft.isSaving = true
        draft.error = nil
        activityEditor = draft
        do {
            // 先确认它还在：用户的写入不受墓碑限制，对已删除的标识写入会把它重新建出来。
            guard let record = try await env.activity(draft.id) else { throw MemoryUIError.notFound }
            let newDay = MemoryLabels.dayKey(draft.start, calendar: calendar)
            _ = try await env.saveActivity(ActivityWrite(
                id: record.id, day: newDay, start: draft.start, end: draft.end, title: title,
                summary: draft.summary.trimmingCharacters(in: .whitespacesAndNewlines), category: record.category,
                apps: record.apps, confidence: record.confidence, status: record.status,
                // 已有记录上用户自己的更新不改变等级；这里给出的等级不会被用到。
                privacy: .fixed(PrivacyVerdict(level: record.privacyLevel ?? .personal, basis: .user))
            ))
            activityEditor = nil
            await load()
            if newDay != dayKey {
                notice = String(localized: "这条活动的开始时间改到了 \(newDay)，已移到那一天。")
            } else {
                await reloadEvidence(record.id)
            }
        } catch {
            activityEditor?.isSaving = false
            activityEditor?.error = MemoryUIError(error)
        }
    }

    public func setActivityLevel(_ level: PrivacyLevel) async {
        guard let record = selectedActivity else { return }
        await perform { env in try await env.setActivityPrivacy(record.id, level) }
    }

    /// 设定所选活动涉及的类别；nil 表示回到自动判断。
    public func setActivityTopics(_ categories: [String]?) async {
        guard let record = selectedActivity else { return }
        await perform { env in try await env.setActivityTopics?(record.id, categories) }
    }

    /// 类别能不能在界面上修改。
    public var canSetActivityTopics: Bool { env.setActivityTopics != nil }

    // MARK: 笔记

    public func beginNewNote() {
        guard writable() else { return }
        noteEditor = NoteEditor(mode: .create, body: "", level: .personal)
    }

    /// 编辑一条用户笔记。日终摘要由系统生成，不在这里编辑。
    public func beginEditNote() {
        guard writable(), let note = selectedNote, !note.isDayDigest else { return }
        noteEditor = NoteEditor(mode: .edit(id: note.id), body: note.body, level: note.privacyLevel ?? .personal)
    }

    public func cancelNoteEditor() {
        guard noteEditor?.isSaving != true else { return }
        noteEditor = nil
    }

    /// 写入笔记。正文逐字节保存，不裁剪空白；全是空白时拒绝。
    public func saveNoteEditor() async {
        guard var draft = noteEditor, !draft.isSaving else { return }
        guard writable() else {
            noteEditor?.error = .readOnly
            return
        }
        guard !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            noteEditor?.error = .emptyText
            return
        }
        draft.isSaving = true
        draft.error = nil
        noteEditor = draft
        do {
            let id: String
            switch draft.mode {
            case .create:
                id = try await env.createNote(.day(dayKey), draft.body, draft.level)
            case .edit(let existing):
                try await env.updateNote(existing, draft.body)
                id = existing
            }
            noteEditor = nil
            await load()
            selection = nil
            await select(.note(id))
        } catch {
            noteEditor?.isSaving = false
            noteEditor?.error = MemoryUIError(error)
        }
    }

    public func setNoteLevel(_ level: PrivacyLevel) async {
        guard let note = selectedNote, !note.isDayDigest else { return }
        await perform { env in try await env.setNotePrivacy(note.id, level) }
    }

    // MARK: 删除

    /// 第一步：说明会删除什么，等用户确认。日终摘要不在这里删除。
    public func requestDeleteSelection() {
        guard writable() else { return }
        if let record = selectedActivity {
            pendingDeletion = .activity(id: record.id, title: record.title)
        } else if let note = selectedNote, !note.isDayDigest {
            pendingDeletion = .note(id: note.id, excerpt: String(note.body.prefix(80)))
        }
    }

    public func cancelDeletion() {
        pendingDeletion = nil
    }

    public func confirmDeletion() async {
        guard let prompt = pendingDeletion else { return }
        pendingDeletion = nil
        await perform { env in
            switch prompt {
            case .activity(let id, _): _ = try await env.deleteActivity(id)
            case .note(let id, _): _ = try await env.deleteNote(id)
            }
        }
    }

    // MARK: 内部

    private func perform(_ work: @Sendable (MemoryManagementEnvironment) async throws -> Void) async {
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
        await load()
        if case .activity(let id) = selection { await reloadEvidence(id) }
    }

    private func writable() -> Bool {
        guard !isReadOnly else {
            actionError = .readOnly
            return false
        }
        return true
    }
}
