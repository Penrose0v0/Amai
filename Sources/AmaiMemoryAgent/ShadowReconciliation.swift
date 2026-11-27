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
/// - **活动**：旧时间线覆盖的时段以旧时间线为准——与某条旧活动重叠达到影子活动自身长度一半的影子活动与规则占位被删除；
///   旧时间线没有覆盖的时段（旧抽取没跟上、旧管线没处理的时间）保留影子活动。
/// - 删除与撤下之前，调用方先把数据库备份、把影子数据导出成 JSON（`amai-store memory-switch execute` 负责）。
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
        for activity in activities where isShadow(activity.origin) {
            if activity.userEditedAt != nil {
                plan.userProtected += 1
                continue
            }
            if let match = legacyActivities.first(where: {
                FallbackTimeline.overlapFraction(activity.start, activity.end, $0.start, $0.end) >= 0.5
            }) {
                plan.overlappedActivities.append(Decision(id: activity.id, legacyId: match.id))
            } else {
                plan.keptActivities.append(activity.id)
            }
        }
        return plan
    }

    public static func apply(_ plan: Plan, database: AmaiDatabase) async throws -> Outcome {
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
