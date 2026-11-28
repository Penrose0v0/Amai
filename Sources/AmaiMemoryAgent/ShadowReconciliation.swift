import AmaiCore
import AmaiStore
import Foundation

/// 正式切换时，影子运行期间记忆生成 Agent 写下的数据怎样与最后一次导入的旧记忆合在一起（refactor-plan §9.1 阶段 D）。
///
/// 切换之前 Markdown 是真相，Agent 的输出只在数据库里作对照；切换时数据库里会同时有两份：
/// 导入的旧记忆与旧时间线（`import`、`legacy:extraction`），以及 Agent 的影子输出（`agent:<运行>`、规则占位）。规则：
///
/// - **用户的内容一律不动**：用户写的、改过的、确认过的记忆与活动，不管来源是什么。
/// - **长期记忆**：影子记忆与某条旧记忆（导入的或用户的）文字相同或近似相同（与写入校验同一个判断与阈值）时撤下影子那条
///   （`status = retired`，行与历史保留，可以恢复）；其余的影子记忆保留——它们是旧管线没有记下的新信息，不能遗漏。
///   语义相同、措辞不同的重复认不出来，留给之后的日终运行用 `merge_memories` 合并（Agent 只能合并它自己写的条目）。
/// - **活动**：旧时间线覆盖的时段以旧时间线为准——与某条旧活动重叠达到影子活动自身长度一半的影子活动与规则占位，
///   先**完整归档**（字段、等级与证据关联写进归档文件，`restore(archive:)` 可以原样恢复），再从时间线上移除；
///   被保留的记忆引用着的影子活动不移除（证据链不断）。旧时间线没有覆盖的时段保留影子活动。
/// - 撤下与移除之前，调用方还会把整个数据库备份（`amai-store memory-switch execute` 负责）。
public enum ShadowReconciliation {
    public struct Decision: Sendable, Equatable {
        public let id: String
        /// 与之重复 / 重叠的旧条目。
        public let legacyId: String
    }

    public struct Plan: Sendable, Equatable {
        public var duplicateMemories: [Decision] = []
        public var keptMemories: [String] = []
        public var overlappedActivities: [Decision] = []
        public var keptActivities: [String] = []
        /// 与旧时间线重叠、但被保留的记忆引用着的影子活动（不移除）。
        public var referencedActivities: [String] = []
        /// 用户改过、因而不动的影子条目（记忆与活动合计）。
        public var userProtected = 0
    }

    public struct Outcome: Sendable, Equatable {
        public var retiredMemories = 0
        public var deletedActivities = 0
        /// 计划之后被用户改过等原因没有执行的项。
        public var skipped = 0
    }

    static let legacyMemoryOrigins: Set<String> = [WriteAuthor.importer.storageValue, WriteAuthor.user.storageValue]
    static let legacyActivityOrigins: Set<String> = ["legacy:extraction", WriteAuthor.importer.storageValue, WriteAuthor.user.storageValue]

    static func isShadow(_ origin: String) -> Bool {
        origin.hasPrefix("agent:") || FallbackTimeline.placeholderOrigins.contains(origin)
    }

    public static func plan(database: AmaiDatabase, policy: MemoryPolicy = MemoryPolicy()) async throws -> Plan {
        var plan = Plan()
        let memories = try await allActiveMemories(database)
        let legacy = memories.filter { legacyMemoryOrigins.contains($0.origin) || $0.isUserProtected }
        for memory in memories where memory.origin.hasPrefix("agent:") {
            if memory.isUserProtected {
                plan.userProtected += 1
                continue
            }
            let sameCategory = legacy.filter { $0.category == memory.category }
            if let match = sameCategory.first(where: { MemoryText.nearlySame(memory.text, $0.text, threshold: policy.duplicateCoverage) })
                ?? legacy.first(where: { MemoryText.nearlySame(memory.text, $0.text, threshold: policy.duplicateCoverage) }) {
                plan.duplicateMemories.append(Decision(id: memory.id, legacyId: match.id))
            } else {
                plan.keptMemories.append(memory.id)
            }
        }

        var query = ActivityQuery()
        query.limit = 100_000
        let activities = try await database.searchActivities(query, as: .owner)
        let legacyActivities = activities.filter { legacyActivityOrigins.contains($0.origin) || $0.userEditedAt != nil }
        let retiring = Set(plan.duplicateMemories.map(\.id))
        for activity in activities where isShadow(activity.origin) {
            if activity.userEditedAt != nil {
                plan.userProtected += 1
                continue
            }
            if let match = legacyActivities.first(where: {
                FallbackTimeline.overlapFraction(activity.start, activity.end, $0.start, $0.end) >= 0.5
            }) {
                // 有效记忆（不算这次要撤下的）引用着它：保留，免得记忆的证据失效。
                let referenced = try await database.references(to: .activity(activity.id), as: .owner)
                    .contains { if case .memory(let id) = $0.source { !retiring.contains(id) } else { false } }
                if referenced {
                    plan.referencedActivities.append(activity.id)
                    continue
                }
                plan.overlappedActivities.append(Decision(id: activity.id, legacyId: match.id))
            } else {
                plan.keptActivities.append(activity.id)
            }
        }
        return plan
    }

    /// 一条被移除的影子活动的完整记录：足够原样恢复（标识、字段、等级下限、证据关联、来源）。
    public struct ArchivedActivity: Codable, Sendable, Equatable {
        public struct Link: Codable, Sendable, Equatable {
            public var kind: String
            public var id: String
            public var role: String
        }

        public var id: String
        public var day: String
        public var start: Date
        public var end: Date
        public var title: String
        public var summary: String
        public var category: String
        public var apps: [String]
        public var confidence: Double?
        public var origin: String
        public var privacyLevel: Int?
        public var links: [Link]
        /// 与它重叠、取代它的旧活动。
        public var replacedBy: String
    }

    public struct Archive: Codable, Sendable, Equatable {
        public var format = "amai-shadow-activities"
        public var version = 1
        public var createdAt: Date
        public var activities: [ArchivedActivity]
    }

    /// 先把要移除的活动完整写进 `archive`（已存在则拒绝覆盖），写成功之后才撤下与移除。
    public static func apply(_ plan: Plan, database: AmaiDatabase, archive: URL, now: Date = Date()) async throws -> Outcome {
        var archived: [ArchivedActivity] = []
        for decision in plan.overlappedActivities {
            guard let record = try await database.activity(id: decision.id, as: .owner) else { continue }
            let links = try await database.evidence(of: .activity(decision.id), as: .owner)?.links ?? []
            archived.append(ArchivedActivity(
                id: record.id, day: record.day, start: record.start, end: record.end, title: record.title, summary: record.summary,
                category: record.category, apps: record.apps, confidence: record.confidence, origin: record.origin,
                privacyLevel: record.privacyLevel?.rawValue,
                links: links.filter { $0.state == .valid }.map { .init(kind: $0.target.kind, id: $0.target.storageId, role: $0.role.rawValue) },
                replacedBy: decision.legacyId
            ))
        }
        guard !FileManager.default.fileExists(atPath: archive.path) else { throw CocoaError(.fileWriteFileExists) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Archive(createdAt: now, activities: archived)).write(to: archive, options: .withoutOverwriting)

        var outcome = Outcome()
        for decision in plan.duplicateMemories {
            do {
                if try await database.retireMemory(id: decision.id, by: .importer) { outcome.retiredMemories += 1 } else { outcome.skipped += 1 }
            } catch StoreError.userProtected {
                outcome.skipped += 1
            }
        }
        for decision in plan.overlappedActivities {
            do {
                if try await database.deleteActivity(id: decision.id, by: .importer) { outcome.deletedActivities += 1 } else { outcome.skipped += 1 }
            } catch StoreError.userProtected {
                outcome.skipped += 1
            }
        }
        return outcome
    }

    /// 把归档里的活动原样恢复（标识不变；已经存在的跳过）。返回恢复的条数。
    @discardableResult
    public static func restore(archive: URL, database: AmaiDatabase) async throws -> Int {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let content = try decoder.decode(Archive.self, from: Data(contentsOf: archive))
        var restored = 0
        for item in content.activities {
            if try await database.activity(id: item.id, as: .owner) != nil { continue }
            let author: WriteAuthor = item.origin.hasPrefix("agent:") ? .agent(run: String(item.origin.dropFirst(6))) : .system(item.origin)
            let links = item.links.compactMap { link -> LinkWrite? in
                guard let target = EvidenceTarget(kind: link.kind, storageId: link.id) else { return nil }
                return LinkWrite(target, role: LinkRole(rawValue: link.role) ?? .key)
            }
            _ = try await database.upsertActivity(
                ActivityWrite(
                    id: item.id, day: item.day, start: item.start, end: item.end, title: item.title, summary: item.summary,
                    category: item.category, apps: item.apps, confidence: item.confidence, status: .closed,
                    privacy: .inherited(floor: PrivacyFloor(level: item.privacyLevel.flatMap(PrivacyLevel.init(rawValue:))))
                ),
                links: links, by: author
            )
            restored += 1
        }
        return restored
    }

    static func allActiveMemories(_ database: AmaiDatabase) async throws -> [MemoryRecord] {
        var all: [MemoryRecord] = []
        var query = MemoryQuery()
        query.limit = 500
        while true {
            let page = try await database.searchMemories(query, as: .owner)
            all += page
            if page.count < query.limit { break }
            query.offset += page.count
        }
        return all.filter { $0.status == .active }
    }
}
