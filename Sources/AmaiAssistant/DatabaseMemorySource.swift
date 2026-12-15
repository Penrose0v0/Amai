import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation

/// 助手读到未分类内容之前的按需分类（ADR-0015：下游 Agent 命中未分类数据时先分类、写回，再做权限检查）。
/// 由 App 接到 Memory 层的分类服务；分类失败、超时或没有可用的分类器时什么也不做，未分类的内容照旧读不到。
public struct AssistantClassification: Sendable {
    /// 现在有没有可用的分类器（本机模式没有）。没有时不为分类准备候选。
    public var isAvailable: @Sendable () async -> Bool
    /// 分类这些派生数据（记忆、活动、笔记）里还没有等级的。
    public var derived: @Sendable ([DerivedClassificationTarget]) async -> Void
    /// 分类这些内容块（检索命中的屏幕文字），连同它们所在窗口的应用与标题。
    public var blocks: @Sendable ([Int64]) async -> Void

    public init(
        isAvailable: @escaping @Sendable () async -> Bool,
        derived: @escaping @Sendable ([DerivedClassificationTarget]) async -> Void,
        blocks: @escaping @Sendable ([Int64]) async -> Void
    ) {
        self.isAvailable = isAvailable
        self.derived = derived
        self.blocks = blocks
    }
}

/// 主数据库作为助手的记忆来源（ADR-0014：切换之后数据库是唯一真相；refactor-plan §4.8：所有读取路径经过带访问主体的存储接口）。
///
/// - **长期记忆与活动**：混合检索（关键词 + 语义向量）沿用 `MemoryIndex` 的算法，但索引的输入是主数据库的记录
///   （`MemoryIndex.syncRecords`），不再是导出的 Markdown。索引只是可重建的缓存：命中之后一律按标识回主数据库、
///   以助手的访问主体重新读取，删掉的、没有权限的直接丢弃；文字、隐私等级与依据（来源关联）都以数据库为准。
/// - **时间线**：直接按天读活动与当天的笔记（日终摘要、用户手写）。
/// - **感知数据**：按问题里的检索词找屏幕上出现过的文字（`searchObservations`），只保留命中多个检索词的。
/// - **权限**（2026-12-07 起）：助手是下游主体 `assistant`，与外部 Agent 用同一套授权——每个范围一个等级上限，
///   由存储层执行：未分类、L3、L4 与超过上限的内容读不到；没有授权的范围被拒绝，这里就什么都不给。
///   不论助手用本机还是云端模型都一样。
/// - **按需分类**：有授权的范围里还没有等级的内容，先放进检索候选；命中之后交给 `classification` 分类、写回，
///   再以助手的主体读取。分不好的不交付。候选只用来决定"分类哪些"，内容只经助手的主体交付。
public actor DatabaseMemorySource: AssistantMemorySource {
    public nonisolated let categories: Set<MemoryCategory>
    public nonisolated let readsScreenHistory: Bool
    private let database: AmaiDatabase
    private let principal: AccessPrincipal
    private let index: MemoryIndex
    private let embedder: (any TextEmbedder)?
    private let classification: AssistantClassification?
    private let timeZone: TimeZone
    private var syncedAt: Date?
    private let log = AmaiLog.logger("assistant.memory")

    /// 两次同步之间至少隔这么久：一次对话里连续几次检索不必每次都重读全部记录。
    static let syncInterval: TimeInterval = 20
    /// 每条记忆最多附几条依据。
    static let evidencePerMemory = 2

    /// - Parameters:
    ///   - categories: 有授权的记忆主题，以及（活动记录有授权时）`daily`。只用来跳过没有授权的检索；权限由存储层执行。
    ///   - screenHistory: 屏幕历史是否有授权。同样只用来决定要不要检索。
    public init(
        database: AmaiDatabase, principal: AccessPrincipal = .assistant, categories: Set<MemoryCategory>, screenHistory: Bool = true,
        index: MemoryIndex, embedder: (any TextEmbedder)?, classification: AssistantClassification? = nil, timeZone: TimeZone = .current
    ) {
        self.database = database
        self.principal = principal
        self.categories = categories
        self.readsScreenHistory = screenHistory
        self.index = index
        self.embedder = embedder
        self.classification = classification
        self.timeZone = timeZone
    }

    // MARK: - 索引

    /// 把这个主体能读的长期记忆与活动同步进检索索引（只改变了的部分）。
    @discardableResult
    public func sync(force: Bool = false, now: Date = Date()) async throws -> MemoryIndex.RefreshResult {
        if !force, let syncedAt, now.timeIntervalSince(syncedAt) < Self.syncInterval { return MemoryIndex.RefreshResult() }
        // 读记录之前记下索引的删除清理次数：读的过程中用户删除了数据的话，这批记录不能写进索引（见下）。
        let generation = await index.removalGeneration
        var records: [MemoryIndex.IndexedRecord] = []
        // 主数据库的六个分区（含 social）；`documents` 是 v0.2 的 Markdown 布局，不含 social。
        let memoryCategories = MemoryCategory.allCases.filter { $0 != .daily && categories.contains($0) }.map(\.rawValue)
        if !memoryCategories.isEmpty {
            var query = MemoryQuery()
            query.categories = memoryCategories
            query.limit = 500
            func add(_ memory: MemoryRecord) {
                guard let category = MemoryCategory(rawValue: memory.category), let file = category.file else { return }
                records.append(.init(ref: "m:" + memory.id, file: file, heading: memory.section ?? "", content: "- " + memory.text))
            }
            do {
                for memory in try await allMemories(query, as: principal) { add(memory) }
            } catch StoreError.accessDenied {}
            // 有授权的主题里还没有等级的记忆：作为候选进索引，命中时先分类再交付（`searchForRecall`）。
            if await classifies() {
                let granted = await grantedMemoryCategories(memoryCategories)
                if !granted.isEmpty {
                    query.categories = granted
                    query.offset = 0
                    for memory in try await allMemories(query, as: .owner) where memory.privacyLevel == nil { add(memory) }
                }
            }
        }
        if categories.contains(.daily) {
            var query = ActivityQuery()
            query.limit = 100_000
            func add(_ activity: ActivityRecord) {
                records.append(.init(
                    ref: "a:" + activity.id, file: "\(MemoryDirectory.dailyDirectory)/\(activity.day).md", heading: activity.day,
                    content: "- " + Self.timelineLine(activity, timeZone: timeZone), day: Self.day(activity.day, timeZone: timeZone)
                ))
            }
            do {
                for activity in try await database.searchActivities(query, as: principal) { add(activity) }
            } catch StoreError.accessDenied {}
            if await classifies(), (try? await database.hasAccess(principal, scope: .activity)) == true {
                for activity in try await database.searchActivities(query, as: .owner) where activity.privacyLevel == nil { add(activity) }
            }
        }
        guard let result = try await index.syncRecords(records, readAt: generation) else {
            // 读记录期间发生过删除清理（`RecallIndexCleaner`）：这批记录可能含有已删除的内容，丢掉重读。
            return try await sync(force: true, now: now)
        }
        syncedAt = now
        if result.indexed > 0 || result.removed > 0 {
            log.info("recall index synced: \(result.indexed) indexed, \(result.removed) removed, \(result.unchanged) unchanged")
        }
        return result
    }

    /// 分页读完一个查询。
    private func allMemories(_ base: MemoryQuery, as reader: AccessPrincipal) async throws -> [MemoryRecord] {
        var query = base
        var result: [MemoryRecord] = []
        while true {
            let page = try await database.searchMemories(query, as: reader)
            result += page
            if page.count < query.limit { return result }
            query.offset += page.count
        }
    }

    /// 这些主题里助手在授权表里确实有授权的（存储层的授权为准，不只看设置）。
    private func grantedMemoryCategories(_ names: [String]) async -> [String] {
        var granted: [String] = []
        for name in names where (try? await database.hasAccess(principal, scope: .memory(name))) == true { granted.append(name) }
        return granted
    }

    private func classifies() async -> Bool {
        guard let classification else { return false }
        return await classification.isAvailable()
    }

    /// 给还没有向量的记录补算向量（后台优先级由调用方决定）。
    @discardableResult
    public func embedPending(limit: Int = 2000) async throws -> Int {
        guard let embedder else { return 0 }
        try await sync()
        return try await index.embedPending(using: embedder, limit: limit)
    }

    public func prepare() async {
        guard !categories.isEmpty else { return }
        do { try await sync() } catch { log.error("recall index sync failed: \(String(describing: type(of: error)), privacy: .public)") }
        if let embedder, embedder.isAvailable { _ = try? await embedder.embed(["warm up"], kind: .query) }
    }

    // MARK: - 检索

    public func searchForRecall(_ query: String, limit: Int, now: Date, days: ClosedRange<Date>?) async throws -> [RecallHit] {
        guard !categories.isEmpty else { return [] }
        try await sync(now: now)
        var options = MemorySearchOptions()
        options.maxResults = min(max(limit, 1), MemoryAPI.maxSearchLimit)
        options.categories = categories
        options.now = now
        if let days {
            guard categories.contains(.daily) else { return [] }
            options.dayRange = days
        }
        let hits = try await index.search(query, embedder: embedder, options: options).compactMap { hit in hit.ref.map { ($0, hit.score) } }
        var resolved: [String: RecallHit] = [:]
        var pending: [DerivedClassificationTarget] = []
        for (ref, score) in hits {
            if let hit = try await resolve(ref, score: score) {
                resolved[ref] = hit
            } else if let target = Self.target(ref) {
                pending.append(target)
            }
        }
        // 读不到的命中可能只是还没有分类：分类、写回之后再按助手的主体读一次。分不好、超过上限的照旧读不到。
        if !pending.isEmpty, let classification, await classification.isAvailable() {
            await classification.derived(pending)
            for (ref, score) in hits where resolved[ref] == nil {
                if let hit = try await resolve(ref, score: score) { resolved[ref] = hit }
            }
        }
        return hits.compactMap { resolved[$0.0] }
    }

    static func target(_ ref: String) -> DerivedClassificationTarget? {
        let id = String(ref.dropFirst(2))
        if ref.hasPrefix("m:") { return .memory(id) }
        if ref.hasPrefix("a:") { return .activity(id) }
        return nil
    }

    /// 回主数据库按访问主体读取：已经不存在、不再有效、没有权限的不返回。
    private func resolve(_ ref: String, score: Double) async throws -> RecallHit? {
        let id = String(ref.dropFirst(2))
        if ref.hasPrefix("m:") {
            guard let memory = try? await database.memory(id: id, as: principal), memory.status == .active,
                  let category = MemoryCategory(rawValue: memory.category), categories.contains(category), let file = category.file
            else { return nil }
            return RecallHit(
                kind: .memory, id: memory.id, category: category, file: file, section: memory.section ?? "", content: memory.text,
                date: memory.sourceDays.max(), sources: memory.sourceDays, score: score, privacyLevel: memory.privacyLevel,
                evidence: await evidence(ofMemory: memory.id)
            )
        }
        if ref.hasPrefix("a:") {
            guard categories.contains(.daily), let activity = try? await database.activity(id: id, as: principal) else { return nil }
            return RecallHit(
                kind: .activity, id: activity.id, category: .daily, file: "\(MemoryDirectory.dailyDirectory)/\(activity.day).md",
                section: "", content: Self.timelineLine(activity, timeZone: timeZone), date: activity.day, sources: [activity.day],
                score: score, privacyLevel: activity.privacyLevel
            )
        }
        return nil
    }

    /// 一条记忆的依据里的活动（日期、时间与标题），最多 `evidencePerMemory` 条，新的在前。读不到的不列。
    private func evidence(ofMemory id: String) async -> [String] {
        guard categories.contains(.daily), let list = try? await database.evidence(of: .memory(id), as: principal) else { return [] }
        var activities: [ActivityRecord] = []
        for link in list.links where link.state == .valid {
            guard case .activity(let activityId) = link.target, let activity = try? await database.activity(id: activityId, as: principal) else { continue }
            activities.append(activity)
        }
        return activities.sorted { $0.start > $1.start }.prefix(Self.evidencePerMemory).map {
            "\($0.day) " + Self.timelineLine($0, timeZone: timeZone, withSummary: false)
        }
    }

    public func timeline(on date: String) async throws -> DayTimeline {
        guard categories.contains(.daily) else { throw MemoryAPIError.notAllowed(.daily) }
        var query = ActivityQuery()
        query.day = date
        query.limit = 500
        // 当天还没有等级的活动与笔记先分类（只在助手有活动记录的授权时）。
        if await classifies(), let classification, (try? await database.hasAccess(principal, scope: .activity)) == true {
            var pending: [DerivedClassificationTarget] = []
            pending += ((try? await database.searchActivities(query, as: .owner)) ?? []).filter { $0.privacyLevel == nil }.map { .activity($0.id) }
            pending += ((try? await database.notes(scope: .day(date), as: .owner)) ?? []).filter { $0.privacyLevel == nil }.map { .note($0.id) }
            if !pending.isEmpty { await classification.derived(pending) }
        }
        let activities = try await database.searchActivities(query, as: principal).sorted { $0.start < $1.start }
        let notes = (try? await database.notes(scope: .day(date), as: principal)) ?? []
        let digest = notes.filter(\.isDayDigest).map(\.body).joined(separator: "\n\n")
        let clock = Self.clock(timeZone)
        return DayTimeline(
            date: date, exists: !activities.isEmpty || !notes.isEmpty,
            entries: activities.map { activity in
                TimelineEntry(
                    start: clock.string(from: activity.start), end: clock.string(from: activity.end), title: activity.title,
                    summary: activity.summary, confidence: activity.confidence,
                    lowConfidence: activity.confidence.map { $0 < TimelineBlock.lowConfidenceThreshold } ?? false
                )
            },
            summary: digest.isEmpty ? nil : digest,
            userNotes: notes.filter { !$0.isDayDigest }.map(\.body).joined(separator: "\n\n")
        )
    }

    public func observations(matching query: String, days: ClosedRange<Date>?, limit: Int) async -> [RecalledObservation] {
        // 问题是一句话：取其中的检索词，任意一个命中即进候选；只保留摘录里命中至少两个词（只有一个词时命中它）的，
        // 免得一个常见词带回一批无关的屏幕文字。
        let terms = Array(SearchTerms.queryTerms(query).filter { $0.count >= 2 }.prefix(8))
        guard !terms.isEmpty, limit > 0 else { return [] }
        var observationQuery = ObservationQuery()
        observationQuery.keywords = terms.joined(separator: " ")
        observationQuery.match = .any
        observationQuery.limit = limit * 6
        if let days {
            observationQuery.from = days.lowerBound
            observationQuery.to = days.upperBound
        }
        // 先找出可能交付的感知数据（只用来决定分类哪些块），把命中检索词的块与相邻的块分好，再按助手的主体检索
        //（与对外 MCP 的做法相同：下游要看得见命中的块，这条结果才能交付）。
        if await classifies(), let classification, (try? await database.hasAccess(principal, scope: .observation)) == true {
            var candidates = observationQuery
            candidates.limit = min(100, observationQuery.limit * 2)
            if let ids = try? await database.searchObservations(candidates, as: .owner).map(\.id), !ids.isEmpty,
               let matched = try? await database.pendingBlocksMatching(observationQuery.keywords ?? "", inObservations: ids, neighbors: 2, limit: 400),
               !matched.isEmpty {
                await classification.blocks(matched)
            }
        }
        guard let hits = try? await database.searchObservations(observationQuery, as: principal) else { return [] }
        let needed = min(2, terms.count)
        var kept: [(RecalledObservation, Int)] = []
        for hit in hits where !hit.excerpt.isEmpty {
            let matched = terms.filter { hit.excerpt.range(of: $0, options: [.caseInsensitive, .widthInsensitive]) != nil }.count
            guard matched >= needed else { continue }
            kept.append((RecalledObservation(
                id: hit.id, firstSeen: hit.firstSeen, lastSeen: hit.lastSeen, app: hit.appName, windowTitle: hit.windowTitle, excerpt: hit.excerpt
            ), matched))
        }
        return kept.sorted { ($0.1, $0.0.lastSeen) > ($1.1, $1.0.lastSeen) }.prefix(limit).map(\.0)
    }

    // MARK: - 格式

    static func clock(_ timeZone: TimeZone) -> DateFormatter {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = timeZone
        clock.dateFormat = "HH:mm"
        return clock
    }

    static func timelineLine(_ activity: ActivityRecord, timeZone: TimeZone, withSummary: Bool = true) -> String {
        let clock = clock(timeZone)
        var line = "\(clock.string(from: activity.start))–\(clock.string(from: activity.end)) \(activity.title)"
        if withSummary, !activity.summary.isEmpty { line += " — " + activity.summary }
        return line
    }

    static func day(_ name: String, timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: name)
    }
}
