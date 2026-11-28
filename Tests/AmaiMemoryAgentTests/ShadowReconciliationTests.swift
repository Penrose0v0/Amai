import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

/// 正式切换时影子数据与导入的旧记忆的合并，以及"数据库是真相"的标记。全部是合成数据。
@Suite struct ShadowReconciliationTests {
    static func agentRun(_ id: String) -> WriteAuthor { .agent(run: id) }
    static let personal = DerivedPrivacy.fixed(PrivacyVerdict(level: .personal, basis: .rule("test")))
    /// Agent 与规则写入只能给"继承"的等级（存储层的规则）。
    static func privacy(_ author: WriteAuthor) -> DerivedPrivacy {
        if case .agent = author { return .inherited(floor: PrivacyFloor(level: .personal)) }
        if case .system = author { return .inherited(floor: .none) }
        return personal
    }

    @Test func duplicatesAreRetiredNewFactsAndUserContentAreKept() async throws {
        let store = try AmaiDatabase.inMemory()
        func memory(_ text: String, _ category: String = "work", by author: WriteAuthor) async throws -> String {
            try await store.createMemory(MemoryWrite(category: category, section: "Amai", text: text, privacy: Self.privacy(author)), by: author).id
        }
        let legacy = try await memory("用户在写 Amai 的数据迁移方案，计划十二月完成切换", by: .importer)
        let duplicate = try await memory("用户在写 Amai 的数据迁移方案，计划十二月完成切换。", by: Self.agentRun("r1"))
        let newFact = try await memory("用户开始每天晨跑三公里", "health", by: Self.agentRun("r1"))
        let confirmed = try await memory("用户在写 Amai 的数据迁移方案，计划十二月完成切换！", by: Self.agentRun("r2"))
        try await store.confirmMemory(id: confirmed)

        func activity(_ start: Double, _ end: Double, by author: WriteAuthor, title: String) async throws -> String {
            try #require(try await store.upsertActivity(
                ActivityWrite(day: "2026-10-19", start: Fixture.at(start), end: Fixture.at(end), title: title, summary: "", category: "work", privacy: Self.privacy(author)),
                by: author
            ).id)
        }
        let legacyActivity = try await activity(0, 60, by: .system("legacy:extraction"), title: "旧时间线：写迁移方案")
        let overlapped = try await activity(10, 50, by: Self.agentRun("r1"), title: "影子：写迁移方案")
        let idle = try await activity(40, 55, by: .system(FallbackTimeline.idleOrigin), title: "离开或空闲")
        let uncovered = try await activity(120, 150, by: Self.agentRun("r1"), title: "影子：旧时间线没有的时段")

        let plan = try await ShadowReconciliation.plan(database: store)
        #expect(plan.duplicateMemories == [.init(id: duplicate, legacyId: legacy)])
        #expect(plan.keptMemories == [newFact])
        #expect(plan.userProtected == 1)
        #expect(Set(plan.overlappedActivities.map(\.id)) == [overlapped, idle])
        #expect(plan.keptActivities == [uncovered])

        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("shadow-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: archive) }
        let outcome = try await ShadowReconciliation.apply(plan, database: store, archive: archive)
        #expect(outcome.retiredMemories == 1 && outcome.deletedActivities == 2 && outcome.skipped == 0)
        #expect(try await store.memory(id: duplicate, as: .owner)?.status == .retired)
        #expect(try await store.memory(id: legacy, as: .owner)?.status == .active)
        #expect(try await store.memory(id: newFact, as: .owner)?.status == .active)
        #expect(try await store.memory(id: confirmed, as: .owner)?.status == .active)
        #expect(try await store.activity(id: legacyActivity, as: .owner) != nil)
        #expect(try await store.activity(id: overlapped, as: .owner) == nil)
        #expect(try await store.activity(id: uncovered, as: .owner) != nil)
        // 再算一次：没有剩下要处理的。
        let again = try await ShadowReconciliation.plan(database: store)
        #expect(again.duplicateMemories.isEmpty && again.overlappedActivities.isEmpty)
        // 移除的活动可以从归档原样恢复；归档不会被覆盖。
        #expect(try await ShadowReconciliation.restore(archive: archive, database: store) == 2)
        let back = try #require(try await store.activity(id: overlapped, as: .owner))
        #expect(back.title == "影子：写迁移方案" && back.origin == "agent:r1")
        #expect(try await ShadowReconciliation.restore(archive: archive, database: store) == 0)
        await #expect(throws: (any Error).self) { try await ShadowReconciliation.apply(plan, database: store, archive: archive) }
    }

    /// 被保留的记忆引用着的影子活动不移除（证据链不断）。
    @Test func activitiesCitedByKeptMemoriesStay() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.upsertActivity(
            ActivityWrite(day: "2026-10-19", start: Fixture.at(0), end: Fixture.at(60), title: "旧时间线", summary: "", category: "work", privacy: Self.personal),
            by: .system("legacy:extraction")
        )
        let shadow = try #require(try await store.upsertActivity(
            ActivityWrite(day: "2026-10-19", start: Fixture.at(5), end: Fixture.at(50), title: "影子", summary: "", category: "work", privacy: Self.privacy(Self.agentRun("r1"))),
            by: Self.agentRun("r1")
        ).id)
        _ = try await store.createMemory(
            MemoryWrite(category: "work", section: "Amai", text: "只有影子记下的新事实", privacy: Self.privacy(Self.agentRun("r1"))),
            links: [LinkWrite(.activity(shadow))], by: Self.agentRun("r1")
        )
        let plan = try await ShadowReconciliation.plan(database: store)
        #expect(plan.referencedActivities == [shadow] && plan.overlappedActivities.isEmpty)
    }

    @Test func theTruthFlagLivesInTheDatabaseAndCanBeCleared() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-truth-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AmaiDatabase(directory: directory)
        #expect(try store.memoryTruthSwitchedAt() == nil)
        try await store.markMemoryTruthDatabase(at: Fixture.at(0))
        #expect(try store.memoryTruthSwitchedAt() == Fixture.at(0))
        // 备份是一致的快照，标记随数据走。
        let backup = directory.appendingPathComponent("backup", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try await store.backup(to: backup.appendingPathComponent(AmaiDatabase.databaseFileName))
        #expect(try AmaiDatabase(directory: backup).memoryTruthSwitchedAt() == Fixture.at(0))
        #expect(try await store.clearMemoryTruthDatabase())
        #expect(try store.memoryTruthSwitchedAt() == nil)
        #expect(try await store.clearMemoryTruthDatabase() == false)
    }
}
