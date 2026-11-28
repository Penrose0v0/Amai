import AmaiCore
import AmaiMemory
import AmaiPrivacy
import AmaiStore
import Foundation
import MCP

/// 记忆与活动从哪里读。
///
/// 并行期（重构 P4–P5）Markdown 仍是真相，主数据库里的活动与记忆只是影子，不被任何对外功能读取；
/// 切换（P6，需用户确认）之后才以主数据库为准。两种来源的工具名与返回结构相同，区别在权限由谁判断：
/// Markdown 来源按 `config.json` 的 `mcp.categories`；主数据库来源按授权表，逐条按隐私等级过滤（ADR-0015）。
public enum MCPMemorySource: String, Sendable {
    case markdown
    case database

    /// 跟随记忆的真相（ADR-0014）：主数据库里有正式切换的标记时读主数据库，否则读 Markdown。打不开数据库时读 Markdown。
    public static func following(store directory: URL?) -> MCPMemorySource {
        guard let directory, let database = try? AmaiDatabase.openReadOnly(directory: directory),
              ((try? database.memoryTruthSwitchedAt()) ?? nil) != nil
        else { return .markdown }
        return .database
    }
}

extension AmaiMCPServer {
    /// 只在以主数据库为来源时提供：Markdown 里的记忆只有来源日期，没有可以追溯的证据。
    static let evidenceTool = Tool(
        name: "get_evidence",
        title: "Get the evidence behind a memory or activity",
        description: "List what a memory entry or a timeline activity was derived from: activities (read them with get_timeline) and screen observations (read them with get_observation). Only evidence this client has been granted is listed.",
        inputSchema: .object([
            "type": "object",
            "properties": .object([
                "kind": .object(["type": "string", "enum": .array(["memory", "activity"])]),
                "id": .object(["type": "string", "description": "The id from search_memory, get_memory or get_timeline."]),
            ]),
            "required": .array(["kind", "id"]),
        ]),
        annotations: .init(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
    )

    static func tools(for source: MCPMemorySource) -> [Tool] {
        source == .database ? tools + [evidenceTool] : tools
    }

    static let databaseMemoryTools: Set<String> = ["search_memory", "get_timeline", "get_memory", "get_evidence"]

    // MARK: - 返回结构

    /// 与 Markdown 来源的 `MemorySearchResult` 同形，多了可以继续追溯的 `kind` 与 `id`；
    /// 没有 `file` 与 `score`（结果已按相关度排好）。
    struct DatabaseSearchResult: Encodable {
        /// memory | activity
        var kind: String
        var id: String
        /// 记忆的分区；活动记为 daily。
        var category: String
        var section: String
        var content: String
        var date: String?
        var sources: [String]
        var privacy_level: Int?
    }

    struct DatabaseTimelineEntry: Encodable {
        var id: String
        var start: String
        var end: String
        var title: String
        var summary: String
        var confidence: Double?
        var lowConfidence: Bool
    }

    struct DatabaseTimeline: Encodable {
        var date: String
        var exists: Bool
        var entries: [DatabaseTimelineEntry]
        var summary: String?
        var userNotes: String
    }

    struct DatabaseMemoryEntry: Encodable {
        var id: String
        var text: String
        var sources: [String]
        var attributes: [String: String]
    }

    struct DatabaseMemorySection: Encodable {
        var name: String
        var entries: [DatabaseMemoryEntry]
    }

    struct DatabaseCategoryMemory: Encodable {
        var category: String
        var updatedAt: Date?
        var topic: String?
        var sections: [DatabaseMemorySection]
        var userNotes: String
        var topics: [String]
    }

    struct EvidenceItem: Encodable {
        /// activity | observation | block
        var kind: String
        var id: String
        /// key（明确引用的证据）| coverage（按时间范围解析出的覆盖范围）
        var role: String
    }

    struct EvidenceResult: Encodable {
        var kind: String
        var id: String
        var evidence: [EvidenceItem]
    }

    // MARK: - 调用

    /// 主数据库来源的记忆工具。所有读取都以这个连接的外部主体进行：没有授权的范围被拒绝，
    /// 有授权的范围里也只返回已分类、等级不超过上限的条目——过滤在存储层完成，这里不做任何权限判断。
    func callDatabaseMemoryTool(_ name: String, _ args: [String: Value]) async throws -> CallTool.Result {
        let database = try openDatabase()
        // 先把这次可能交付的派生数据里未分类的分好（用户本人视角，只在进程内用），再按客户端的权限读取（ADR-0015 第三次调整）。
        await classifyCandidates(name, args, database: database)
        switch name {
        case "search_memory":
            guard let query = args["query"]?.stringValue, !query.trimmingCharacters(in: .whitespaces).isEmpty else {
                return Self.failure("query is required")
            }
            return try Self.success(["results": try await searchDatabase(database, query: query, limit: Self.limit(args["limit"]))])
        case "get_timeline":
            guard let date = args["date"]?.stringValue else { return Self.failure("date is required") }
            guard let day = Self.resolveDay(date) else { return Self.failure(MemoryAPIError.invalidDate(date).description) }
            return try Self.success(try await timeline(database, day: day))
        case "get_memory":
            guard let category = args["category"]?.stringValue, AmaiDatabase.memoryCategories.contains(category) else {
                return Self.failure("category must be one of: \(AmaiDatabase.memoryCategories.joined(separator: ", "))")
            }
            return try Self.success(try await categoryMemory(database, category: category, topic: args["topic"]?.stringValue))
        default:
            guard let id = args["id"]?.stringValue, !id.isEmpty else { return Self.failure("id is required") }
            let source: DerivedRef
            switch args["kind"]?.stringValue {
            case "memory": source = .memory(id)
            case "activity": source = .activity(id)
            default: return Self.failure("kind must be memory or activity")
            }
            guard let list = try await database.evidence(of: source, as: principal) else {
                return Self.failure("No such item, or this client may not read it")
            }
            return try Self.success(EvidenceResult(
                kind: source.kind, id: source.id,
                evidence: list.links.map { EvidenceItem(kind: $0.target.kindName, id: $0.target.idText, role: $0.role.rawValue) }
            ))
        }
    }

    /// 这次调用可能交付的派生数据中未分类的那些：检索命中的记忆与活动、某一天的活动与笔记、某个分区的记忆与笔记。
    /// 客户端对相应范围没有任何授权时不分类（反正会被拒绝）。
    private func classifyCandidates(_ name: String, _ args: [String: Value], database: AmaiDatabase) async {
        var targets: [DerivedClassificationTarget] = []
        do {
            switch name {
            case "search_memory":
                guard let query = args["query"]?.stringValue, !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                let limit = Self.limit(args["limit"])
                if try await anyMemoryGrant(database) {
                    var memoryQuery = MemoryQuery()
                    memoryQuery.keywords = query
                    memoryQuery.match = .any
                    memoryQuery.limit = limit * 2
                    targets += try await database.searchMemories(memoryQuery, as: .owner).filter { $0.privacyLevel == nil }.map { .memory($0.id) }
                }
                if try await database.hasAccess(principal, scope: .activity) {
                    var activityQuery = ActivityQuery()
                    activityQuery.keywords = query
                    activityQuery.match = .any
                    activityQuery.limit = limit * 2
                    targets += try await database.searchActivities(activityQuery, as: .owner).filter { $0.privacyLevel == nil }.map { .activity($0.id) }
                }
            case "get_timeline":
                guard let date = args["date"]?.stringValue, let day = Self.resolveDay(date),
                      try await database.hasAccess(principal, scope: .activity) else { return }
                var query = ActivityQuery()
                query.day = day
                query.limit = Self.maxTimelineEntries
                targets += try await database.searchActivities(query, as: .owner).filter { $0.privacyLevel == nil }.map { .activity($0.id) }
                targets += try await database.notes(scope: .day(day), as: .owner).filter { $0.privacyLevel == nil }.map { .note($0.id) }
            case "get_memory":
                guard let category = args["category"]?.stringValue, AmaiDatabase.memoryCategories.contains(category),
                      try await database.hasAccess(principal, scope: .memory(category)) else { return }
                var query = MemoryQuery()
                query.categories = [category]
                query.limit = Self.maxCategoryEntries
                targets += try await database.searchMemories(query, as: .owner).filter { $0.privacyLevel == nil }.map { .memory($0.id) }
                targets += try await database.notes(scope: .category(category), as: .owner).filter { $0.privacyLevel == nil }.map { .note($0.id) }
            default:
                return
            }
        } catch {
            log(error)
            return
        }
        await classifyOnDemand(derived: targets, tool: name)
    }

    private func anyMemoryGrant(_ database: AmaiDatabase) async throws -> Bool {
        for category in AmaiDatabase.memoryCategories where try await database.hasAccess(principal, scope: .memory(category)) { return true }
        return false
    }

    private func log(_ error: any Error) {
        AmaiLog.logger("mcp").notice("on-demand classification candidates failed: \(String(describing: type(of: error)), privacy: .public)")
    }

    /// 记忆与活动各查一次，交替合并：两类结果的相关度没有可比的分数，交替保证哪一类都不会被另一类挤掉。
    /// 没有授权的那一类直接略过；两类都没有授权才是拒绝。
    private func searchDatabase(_ database: AmaiDatabase, query: String, limit: Int) async throws -> [DatabaseSearchResult] {
        var granted = false
        var memories: [DatabaseSearchResult] = []
        do {
            var memoryQuery = MemoryQuery()
            memoryQuery.keywords = query
            memoryQuery.match = .any
            memoryQuery.limit = limit
            memories = try await database.searchMemories(memoryQuery, as: principal).map { memory in
                DatabaseSearchResult(
                    kind: "memory", id: memory.id, category: memory.category, section: memory.section ?? "", content: memory.text,
                    date: memory.sourceDays.max(), sources: memory.sourceDays, privacy_level: memory.privacyLevel?.rawValue
                )
            }
            granted = true
        } catch StoreError.accessDenied {}
        var activities: [DatabaseSearchResult] = []
        do {
            var activityQuery = ActivityQuery()
            activityQuery.keywords = query
            activityQuery.match = .any
            activityQuery.limit = limit
            activities = try await database.searchActivities(activityQuery, as: principal).map { activity in
                DatabaseSearchResult(
                    kind: "activity", id: activity.id, category: MemoryCategory.daily.rawValue, section: activity.title,
                    content: activity.summary, date: activity.day, sources: [activity.day], privacy_level: activity.privacyLevel?.rawValue
                )
            }
            granted = true
        } catch StoreError.accessDenied {}
        guard granted else { throw Unavailable.notGranted(principal.identifier) }
        var merged: [DatabaseSearchResult] = []
        for index in 0..<max(memories.count, activities.count) where merged.count < limit {
            if index < memories.count { merged.append(memories[index]) }
            if index < activities.count, merged.count < limit { merged.append(activities[index]) }
        }
        return merged
    }

    /// 一天的活动最多返回这么多条（一天里的活动通常是几十条）。
    static let maxTimelineEntries = 500
    /// 一个分区最多返回这么多条记忆。
    static let maxCategoryEntries = 1000

    private func timeline(_ database: AmaiDatabase, day: String) async throws -> DatabaseTimeline {
        var query = ActivityQuery()
        query.day = day
        query.limit = Self.maxTimelineEntries
        // 检索结果从新到旧；时间线从早到晚。
        let activities = try await database.searchActivities(query, as: principal).reversed()
        let notes = try await database.notes(scope: .day(day), as: principal)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm"
        let digest = notes.filter(Self.isDayDigest).map(\.body).joined(separator: "\n\n")
        return DatabaseTimeline(
            date: day,
            exists: !activities.isEmpty || !notes.isEmpty,
            entries: activities.map { activity in
                DatabaseTimelineEntry(
                    id: activity.id, start: clock.string(from: activity.start), end: clock.string(from: activity.end),
                    title: activity.title, summary: activity.summary, confidence: activity.confidence,
                    lowConfidence: activity.confidence.map { $0 < TimelineBlock.lowConfidenceThreshold } ?? false
                )
            },
            summary: digest.isEmpty ? nil : digest,
            userNotes: notes.filter { !Self.isDayDigest($0) }.map(\.body).joined(separator: "\n\n")
        )
    }

    /// 日终摘要与用户手写的笔记存在同一个范围里（`daily:<日期>`），靠来源区分。
    static func isDayDigest(_ note: NoteRecord) -> Bool { note.isDayDigest }

    private func categoryMemory(_ database: AmaiDatabase, category: String, topic: String?) async throws -> DatabaseCategoryMemory {
        var query = MemoryQuery()
        query.categories = [category]
        query.limit = Self.maxCategoryEntries
        let memories = try await database.searchMemories(query, as: principal)
        let notes = try await database.notes(scope: .category(category), as: principal)
        // 检索结果已按小节与小节内的顺序排好；这里只按出现的先后分组。
        var sections: [DatabaseMemorySection] = []
        for memory in memories {
            let name = memory.section ?? ""
            let entry = DatabaseMemoryEntry(id: memory.id, text: memory.text, sources: memory.sourceDays, attributes: memory.attributes)
            if let index = sections.firstIndex(where: { $0.name == name }) {
                sections[index].entries.append(entry)
            } else {
                sections.append(DatabaseMemorySection(name: name, entries: [entry]))
            }
        }
        let topics = sections.map(\.name).filter { !$0.isEmpty }
        let wanted = topic?.trimmingCharacters(in: .whitespaces)
        if let wanted, !wanted.isEmpty {
            sections = sections.filter { $0.name.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        }
        return DatabaseCategoryMemory(
            category: category,
            updatedAt: (memories.map(\.updatedAt) + notes.map(\.updatedAt)).max(),
            topic: wanted.flatMap { $0.isEmpty ? nil : $0 },
            sections: sections,
            userNotes: notes.map(\.body).joined(separator: "\n\n"),
            topics: topics
        )
    }

    /// `YYYY-MM-DD`、`today`、`yesterday`（用户的本地时区）。不是真实日期的写法（2026-13-40）返回 nil。
    static func resolveDay(_ text: String, now: Date = Date(), timeZone: TimeZone = .current) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        let value = text.trimmingCharacters(in: .whitespaces).lowercased()
        switch value {
        case "today":
            return formatter.string(from: now)
        case "yesterday":
            return calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)).map(formatter.string)
        default:
            // 往返一致才算数：格式化器会接受 2026-1-5 这样的写法，存储里的日期只有补零的一种。
            guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
            return value
        }
    }
}

private extension EvidenceTarget {
    var kindName: String {
        switch self {
        case .activity: "activity"
        case .observation: "observation"
        case .block: "block"
        }
    }

    var idText: String {
        switch self {
        case .activity(let id), .observation(let id): id
        case .block(let id): String(id)
        }
    }
}

private extension DerivedRef {
    var kind: String {
        switch self {
        case .memory: "memory"
        case .activity: "activity"
        }
    }
}
