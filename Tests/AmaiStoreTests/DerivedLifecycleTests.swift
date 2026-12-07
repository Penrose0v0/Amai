import AmaiCore
import Foundation
import GRDB
import Testing
@testable import AmaiStore

// 派生数据的生命周期（方案 §4.7）：自动过期、用户主动删除与随之而来的清理、预览、墓碑、文件里的残留；
// 以及迁移、运行记录与统计。

/// 数据库目录下的任何文件（主文件、WAL、SHM）里是否还有这段字节。
func files(in directory: URL, contain needle: String) throws -> Bool {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).contains { url in
        (try Data(contentsOf: url)).range(of: Data(needle.utf8)) != nil
    }
}

extension AmaiDatabase {
    func level(ofActivity id: String) async throws -> PrivacyLevel? {
        try #require(try await activity(id: id, as: .owner)).privacyLevel
    }

    func level(ofMemory id: String) async throws -> PrivacyLevel? {
        try #require(try await memory(id: id, as: .owner)).privacyLevel
    }

    func tombstoneCount() async throws -> Int {
        try await rowCount("tombstone")
    }
}

@Suite struct ExpiryTests {
    /// 自动过期只改关联的状态：活动与记忆都保留，等级保持失效前的值。
    @Test func expiryMarksLinksAndKeepsDerivedData() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "旧的一屏", levels: [.sensitive], appLevel: .personal))
        _ = try await store.write(capture(100, text: "新的一屏", levels: [.personal], appLevel: .personal))
        let oldBlock = try #require(try await store.blockIds("o-c-0.0").first)
        let activity = try await store.addActivity(
            activityWrite(0, privacy: inherited()),
            links: [LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-c-100.0"), role: .coverage)]
        )
        let memory = try await store.addMemory(
            "由那段时间得出的记忆", links: [LinkWrite(.activity(activity)), LinkWrite(.block(oldBlock))], privacy: inherited()
        )
        let onlyOld = try await store.addMemory("只有旧证据的记忆", links: [LinkWrite(.observation("o-c-0.0"))], privacy: inherited())
        #expect(try await store.level(ofActivity: activity) == .sensitive)
        #expect(try await store.level(ofMemory: memory) == .sensitive)

        let outcome = try await store.purgeObservations(before: at(50))
        #expect(outcome.captures == 1)
        #expect(outcome.blocks == 1)
        // 活动 → 旧感知数据、记忆 → 旧内容块、记忆 → 旧感知数据。
        #expect(outcome.derived.links == 3)
        #expect(outcome.derived.retainedActivities == 1)
        #expect(outcome.derived.retainedMemories == 2)
        #expect(outcome.derived.deletedActivities == 0)
        #expect(outcome.derived.deletedMemories == 0)

        // 派生数据都在，关联标着"来源已过期"；没过期的那条仍然有效。
        let activityLinks = try await store.links(of: .activity(activity))
        #expect(activityLinks.first { $0.target == .observation("o-c-0.0") }?.state == .sourceExpired)
        #expect(activityLinks.first { $0.target == .observation("o-c-100.0") }?.state == .valid)
        let memoryLinks = try await store.links(of: .memory(memory))
        #expect(memoryLinks.first { $0.target == .block(oldBlock) }?.state == .sourceExpired)
        #expect(memoryLinks.first { $0.target == .activity(activity) }?.state == .valid)
        #expect(try await store.links(of: .memory(onlyOld)).map(\.state) == [.sourceExpired])
        #expect(try await searchMemories(store).count == 2)
        #expect(try await searchActivities(store).count == 1)

        // 等级不因来源消失而降低——之后再怎么重新计算也一样。
        #expect(try await store.level(ofActivity: activity) == .sensitive)
        #expect(try await store.level(ofMemory: memory) == .sensitive)
        #expect(try await store.level(ofMemory: onlyOld) == .sensitive)
        #expect(try await store.recalculateInheritedPrivacy() == 0)
        try await store.propagatePrivacy(from: [.activity(activity), .observation("o-c-100.0")])
        #expect(try await store.level(ofActivity: activity) == .sensitive)
        #expect(try await store.level(ofMemory: onlyOld) == .sensitive)

        // 过期不留墓碑，也不挡后续的写入。
        #expect(try await store.tombstoneCount() == 0)
        let stats = try await store.derivedStatistics()
        #expect(stats.sourceExpiredLinks == 3)
        #expect(stats.sourceDeletedLinks == 0)
        // 已经失效的关联不会再被第二次清理改动。
        #expect(try await store.purgeObservations(before: at(50)).derived.links == 0)
    }

    /// 过期的证据一直没有等级：它从来没有参与过派生数据的等级，失去它不改变任何东西——
    /// 模型声明了等级的照旧（不会被拖成未分类并粘住），没有声明的仍然是未分类（不会凭空得到一个等级）。
    @Test func expiredUnclassifiedEvidenceChangesNothing() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "没分类的一屏"))
        let link = [LinkWrite(.observation("o-c-0.0"))]
        let declared = try await store.addActivity(activityWrite(0, privacy: inherited(.personal)), links: link)
        let undeclared = try await store.addActivity(activityWrite(1000, privacy: inherited()), links: link)
        #expect(try await store.level(ofActivity: declared) == .personal)
        #expect(try await store.level(ofActivity: undeclared) == nil)
        #expect(try await store.purgeObservations(before: at(50)).derived.links == 2)
        #expect(try await store.recalculateInheritedPrivacy() == 0)
        #expect(try await store.level(ofActivity: declared) == .personal)
        #expect(try await store.level(ofActivity: undeclared) == nil)
        // 可见范围也照旧：有等级的那条按授权开放给下游 Agent，没有等级的那条只有引擎与用户读得到。
        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .personal)
        #expect(try await store.activity(id: declared, as: downstream) != nil)
        #expect(try await store.activity(id: undeclared, as: downstream) == nil)
        #expect(try await store.activity(id: undeclared, as: local) != nil)
    }

    /// 被标成 L4 的证据过期之后，由它派生的内容仍然是 L4：证据没了，不等于这些内容可以发给云端了。
    @Test func expiredCloudProhibitedEvidenceKeepsDerivedDataOwnerOnly() async throws {
        let store = try AmaiDatabase.inMemory()
        try await store.authorizeCloudEngine("claude")
        _ = try await store.write(capture(0, text: "一行口令", levels: [.cloudProhibited], appLevel: .shareable))
        let activity = try await store.addActivity(activityWrite(privacy: inherited(.personal)), links: [LinkWrite(.observation("o-c-0.0"))])
        let memory = try await store.addMemory("由它得出的记忆", links: [LinkWrite(.activity(activity))], privacy: inherited(.shareable))
        #expect(try await store.level(ofActivity: activity) == .cloudProhibited)
        #expect(try await store.level(ofMemory: memory) == .cloudProhibited)

        try await store.purgeObservations(before: at(50))
        #expect(try await store.recalculateInheritedPrivacy() == 0)
        #expect(try await store.level(ofActivity: activity) == .cloudProhibited)
        #expect(try await store.level(ofMemory: memory) == .cloudProhibited)
        for engine in [local, cloudEngine] {
            #expect(try await store.activity(id: activity, as: engine) == nil)
            #expect(try await store.memory(id: memory, as: engine) == nil)
        }
        // 之后的改写也降不下来；只有用户能调低。
        _ = try await store.upsertActivity(activityWrite(id: activity, title: "改稿", privacy: inherited(.shareable)), by: agent)
        #expect(try await store.level(ofActivity: activity) == .cloudProhibited)
        try await store.setActivityPrivacy(id: activity, level: .personal)
        #expect(try await store.level(ofActivity: activity) == .personal)
        #expect(try await store.level(ofMemory: memory) == .personal)
        #expect(try await store.activity(id: activity, as: cloudEngine) != nil)
    }
}

@Suite struct EraseCascadeTests {
    struct Scene {
        let store: AmaiDatabase
        /// 关键证据只有被删的那一屏。
        let doomedActivity: String
        /// 关键证据在时间段之外。
        let otherActivity: String
        /// 只依赖被删活动的记忆。
        let dependentMemory: String
        /// 既引用被删的活动，也有时间段外的独立证据。
        let supportedMemory: String
        /// 关键证据是只在被删那一屏里出现的内容块。
        let blockMemory: String
        /// 用户手写、没有任何关联。
        let handwritten: String
        /// 只有来源日期的旧数据。
        let legacy: String
        /// 对被删那一屏只有覆盖范围的关联，没有关键证据。
        let coverageOnly: String
    }

    /// 三屏画面（t = 0、100、300），删除的是第一屏所在的时间段。
    static func scene(in store: AmaiDatabase) async throws -> Scene {
        _ = try await store.write(capture(0, text: "第一屏独有的内容", app: "Notes", bundle: "com.apple.Notes"))
        _ = try await store.write(capture(100, text: "第二屏的内容"))
        _ = try await store.write(capture(300, text: "第三屏的内容"))
        let firstBlock = try #require(try await store.blockIds("o-c-0.0").first)
        let doomed = try await store.addActivity(
            activityWrite(0, duration: 50, title: "只在第一屏里做的事"),
            links: [LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-c-100.0"), role: .coverage)]
        )
        let other = try await store.addActivity(
            activityWrite(100, duration: 250, title: "后来做的事"),
            links: [LinkWrite(.observation("o-c-100.0")), LinkWrite(.observation("o-c-300.0"))]
        )
        let dependent = try await store.addMemory("只依赖被删活动的记忆", links: [LinkWrite(.activity(doomed))])
        try await store.updateMemory(id: dependent, MemoryChange(text: "只依赖被删活动的记忆（改过一次）"), by: agent)
        let supported = try await store.addMemory(
            "有独立证据的记忆", links: [LinkWrite(.activity(doomed)), LinkWrite(.observation("o-c-300.0"))]
        )
        let blockMemory = try await store.addMemory("引用第一屏某一行的记忆", links: [LinkWrite(.block(firstBlock))])
        let handwritten = try await store.addMemory("用户手写的记忆", by: .user)
        let legacy = try await store.createMemory(
            memoryWrite("只有来源日期的旧记忆", sourceDays: ["2026-10-19"], privacy: fixed(.personal)), by: .importer
        ).id
        let coverageOnly = try await store.addMemory(
            "只有覆盖范围的记忆", links: [LinkWrite(.observation("o-c-0.0"), role: .coverage)]
        )
        return Scene(
            store: store, doomedActivity: doomed, otherActivity: other, dependentMemory: dependent, supportedMemory: supported,
            blockMemory: blockMemory, handwritten: handwritten, legacy: legacy, coverageOnly: coverageOnly
        )
    }

    /// 用户主动删除：全部关键证据都被删的派生内容一并删除，并且逐层传下去；还有独立证据的保留。
    @Test func eraseRemovesDerivedDataLeftWithoutKeyEvidence() async throws {
        let s = try await Self.scene(in: try AmaiDatabase.inMemory())
        let outcome = try await s.store.erase(from: at(-10), to: at(50))
        #expect(outcome.captures == 1)
        #expect(outcome.observations == 1)
        // 活动 → 第一屏、blockMemory → 内容块、coverageOnly → 第一屏；随后被删的活动又带出两条 记忆 → 活动。
        #expect(outcome.derived.links == 5)
        #expect(outcome.derived.deletedActivities == 1)
        #expect(outcome.derived.deletedMemories == 2)
        #expect(outcome.derived.retainedActivities == 0)
        #expect(outcome.derived.retainedMemories == 2)

        // 活动被删 → 只依赖它的记忆被删（连同历史版本）；引用被删内容块的记忆被删。
        #expect(try await s.store.activity(id: s.doomedActivity, as: .owner) == nil)
        #expect(try await s.store.memory(id: s.dependentMemory, as: .owner) == nil)
        #expect(try await s.store.memoryRevisions(id: s.dependentMemory, as: .owner).isEmpty)
        #expect(try await s.store.memory(id: s.blockMemory, as: .owner) == nil)
        #expect(try await searchMemories(s.store) { $0.keywords = "被删活动" }.isEmpty)
        #expect(try await searchActivities(s.store) { $0.keywords = "第一屏" }.isEmpty)

        // 还有独立证据的保留：被删的那部分标为来源已删除，其余仍然有效。
        let supported = try await s.store.links(of: .memory(s.supportedMemory))
        #expect(supported.first { $0.target == .activity(s.doomedActivity) }?.state == .sourceDeleted)
        #expect(supported.first { $0.target == .observation("o-c-300.0") }?.state == .valid)
        // 没有任何关键证据的不因此删除。
        #expect(try await s.store.memory(id: s.handwritten, as: .owner) != nil)
        #expect(try await s.store.memory(id: s.legacy, as: .owner) != nil)
        #expect(try await s.store.links(of: .memory(s.coverageOnly)).map(\.state) == [.sourceDeleted])
        #expect(try await s.store.memory(id: s.coverageOnly, as: .owner) != nil)
        // 时间段外的活动与它的关联原样。
        #expect(try await s.store.links(of: .activity(s.otherActivity)).allSatisfy { $0.state == .valid })
        #expect(try await s.store.activity(id: s.otherActivity, as: .owner) != nil)

        let stats = try await s.store.derivedStatistics()
        #expect(stats.activities == 1)
        #expect(stats.memories == 4)
        // 被删活动与被删记忆发出的关联随它们删除，剩下的失效关联只有保留下来的两条记忆上的。
        #expect(stats.sourceDeletedLinks == 2)
        #expect(try await s.store.rowCount("memory_revision") == 0)
        #expect(try await s.store.integrityProblems().isEmpty)
    }

    /// 预览列出的条目与实际删除的结果一致，而且预览本身不改动任何东西。
    @Test func previewMatchesTheEraseAndChangesNothing() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try await Self.scene(in: try AmaiDatabase(directory: dir))
        /// 文件大小不属于"数据"：回滚的事务可能让 WAL 变长。
        func observationStatistics() async throws -> StoreStatistics {
            var stats = try await s.store.statistics()
            stats.fileBytes = nil
            stats.indexBytes = nil
            return stats
        }
        let observationsBefore = try await observationStatistics()
        let derivedBefore = try await s.store.derivedStatistics()
        let linksBefore = try await s.store.links(of: .memory(s.supportedMemory))

        let preview = try await s.store.previewErase(from: at(-10), to: at(50), as: .owner)
        #expect(preview.deletedActivities == [ErasePreview.Item(id: s.doomedActivity, text: "只在第一屏里做的事")])
        #expect(Set(preview.deletedMemories) == [
            ErasePreview.Item(id: s.dependentMemory, text: "只依赖被删活动的记忆（改过一次）"),
            ErasePreview.Item(id: s.blockMemory, text: "引用第一屏某一行的记忆"),
        ])
        #expect(preview.retainedActivities.isEmpty)
        #expect(Set(preview.retainedMemories) == [
            ErasePreview.Item(id: s.supportedMemory, text: "有独立证据的记忆"),
            ErasePreview.Item(id: s.coverageOnly, text: "只有覆盖范围的记忆"),
        ])
        #expect(preview.report.captures == 1)

        // 什么都没有变：感知数据、派生数据、关联、全文索引、墓碑。
        #expect(try await observationStatistics() == observationsBefore)
        #expect(try await s.store.derivedStatistics() == derivedBefore)
        #expect(try await s.store.links(of: .memory(s.supportedMemory)) == linksBefore)
        #expect(try await s.store.tombstoneCount() == 0)
        #expect(try await s.store.isErased(at(0)) == false)
        #expect(try await search(s.store) { $0.keywords = "第一屏" }.count == 1)
        #expect(try await searchActivities(s.store) { $0.keywords = "第一屏" }.count == 1)
        #expect(try await searchMemories(s.store) { $0.keywords = "被删活动" }.count == 1)
        #expect(try await s.store.memoryRevisions(id: s.dependentMemory, as: .owner).count == 1)
        // 预览之后照常可以写入这段时间。
        #expect(try await s.store.write(capture(20, text: "预览之后的写入")) == .written(observations: 1, newBlocks: 1))
        _ = try await s.store.erase(from: at(15), to: at(25))

        // 实际删除与预览一致。
        let outcome = try await s.store.erase(from: at(-10), to: at(50))
        #expect(outcome.report.captures == preview.report.captures)
        #expect(outcome.report.blocks == preview.report.blocks)
        #expect(outcome.derived.deletedActivities == preview.deletedActivities.count)
        #expect(outcome.derived.deletedMemories == preview.deletedMemories.count)
        #expect(outcome.derived.retainedMemories == preview.retainedMemories.count)
        for item in preview.deletedMemories {
            #expect(try await s.store.memory(id: item.id, as: .owner) == nil)
        }
        for item in preview.retainedMemories {
            #expect(try await s.store.memory(id: item.id, as: .owner)?.text == item.text)
        }
        // 没有可删的东西时，预览是空的。
        let empty = try await s.store.previewErase(from: at(5000), to: at(6000), as: .owner)
        #expect(empty == ErasePreview())
    }

    /// 被删的那一屏里与时间段外共用的内容块还在：引用它的记忆仍然有有效的证据，保留。
    @Test func evidenceSharedWithSurvivingObservationsStaysValid() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "共用的一行\n只在这里的一行"))
        _ = try await store.write(capture(100, text: "共用的一行\n另一行"))
        let blocks = try await store.blockIds("o-c-0.0")
        let shared = try await store.addMemory("引用共用那一行的记忆", links: [LinkWrite(.block(blocks[0]))])
        let unique = try await store.addMemory("引用独有那一行的记忆", links: [LinkWrite(.block(blocks[1]))])
        let outcome = try await store.erase(from: at(-1), to: at(50))
        #expect(outcome.blocks == 1)
        #expect(outcome.derived.deletedMemories == 1)
        #expect(outcome.derived.retainedMemories == 0)
        #expect(try await store.memory(id: unique, as: .owner) == nil)
        #expect(try await store.links(of: .memory(shared)).map(\.state) == [.valid])
    }

    /// 关键证据一条过期、一条被用户删除：不是"全部被用户删除"，保留。
    @Test func expiredEvidenceDoesNotCountAsDeleted() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "会过期的一屏"))
        _ = try await store.write(capture(1000, text: "会被删的一屏"))
        let memory = try await store.addMemory(
            "两种失效都有的记忆", links: [LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-c-1000.0"))]
        )
        try await store.purgeObservations(before: at(500))
        let outcome = try await store.erase(from: at(900), to: at(1100))
        #expect(outcome.derived.deletedMemories == 0)
        #expect(outcome.derived.retainedMemories == 1)
        #expect(Set(try await store.links(of: .memory(memory)).map(\.state)) == [.sourceExpired, .sourceDeleted])
        #expect(try await store.memory(id: memory, as: .owner) != nil)
    }

    /// 单独删除一条活动不会连带删除记忆；之后一次不相干的时间段删除也不会把这条记忆顺带清掉。
    @Test func eraseOnlyTouchesWhatItAffects() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "不相干的一屏"))
        let activity = try await store.addActivity(activityWrite(5000))
        let memory = try await store.addMemory("只引用那条活动的记忆", links: [LinkWrite(.activity(activity))])
        try await store.deleteActivity(id: activity, by: .user)
        #expect(try await store.links(of: .memory(memory)).map(\.state) == [.sourceDeleted])
        #expect(try await store.memory(id: memory, as: .owner) != nil)

        let outcome = try await store.erase(from: at(-10), to: at(10))
        #expect(outcome.captures == 1)
        #expect(outcome.derived == DerivedErasure())
        #expect(try await store.memory(id: memory, as: .owner) != nil)
    }

    /// 被删的记忆此前合并过别的条目：那些旧版本一起删除。
    @Test func eraseRemovesMemoriesMergedIntoADeletedOne() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "被删的一屏"))
        let kept = try await store.addMemory("保留的说法", links: [LinkWrite(.observation("o-c-0.0"))])
        let old = try await store.addMemory("更早的说法", links: [LinkWrite(.observation("o-c-0.0"))])
        try await store.mergeMemories(keeping: kept, merging: [old], by: agent)
        let outcome = try await store.erase(from: at(-1), to: at(1))
        #expect(outcome.derived.deletedMemories == 1)
        #expect(try await store.rowCount("memory") == 0)
        #expect(try await store.rowCount("memory_revision") == 0)
        #expect(try await store.rowCount("link") == 0)
    }

    /// 保留下来的派生数据，等级保持删除之前的值。
    @Test func retainedDataKeepsItsLevelAfterErase() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "敏感的一屏", levels: [.sensitive], appLevel: .personal))
        _ = try await store.write(capture(1000, text: "普通的一屏", levels: [.personal], appLevel: .personal))
        let memory = try await store.addMemory(
            "两处都引用的记忆", links: [LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-c-1000.0"))], privacy: inherited()
        )
        #expect(try await store.level(ofMemory: memory) == .sensitive)
        try await store.erase(from: at(-1), to: at(1))
        try await store.recalculateInheritedPrivacy()
        #expect(try await store.level(ofMemory: memory) == .sensitive)
    }
}

@Suite struct TombstoneTests {
    /// 时间范围与墓碑有重叠的活动不能被写入：被删的信息不能由后续的运行或回填重新生成。
    @Test func activitiesCannotBeWrittenIntoErasedRanges() async throws {
        let store = try AmaiDatabase.inMemory()
        let before = try await store.addActivity(activityWrite(300, duration: 100, title: "删除之前就有的活动", status: .open))
        try await store.erase(from: at(100), to: at(200))

        #expect(try await store.upsertActivity(activityWrite(120, duration: 30), by: agent) == .tombstoned)
        // 只有一部分落在里面也不行；整个包住它也不行。
        #expect(try await store.upsertActivity(activityWrite(50, duration: 60), by: agent) == .tombstoned)
        #expect(try await store.upsertActivity(activityWrite(190, duration: 60), by: agent) == .tombstoned)
        #expect(try await store.upsertActivity(activityWrite(0, duration: 1000), by: agent) == .tombstoned)
        // 回填与兜底时间线同样被挡住。
        #expect(try await store.upsertActivity(activityWrite(120, duration: 30, privacy: fixed(.personal)), by: .system("legacy:extraction")) == .tombstoned)
        #expect(try await store.upsertActivity(activityWrite(120, duration: 30, privacy: fixed(.personal)), by: .importer) == .tombstoned)
        #expect(try await store.rowCount("activity") == 1)
        #expect(try await searchActivities(store) { $0.from = at(100); $0.to = at(200) }.isEmpty)

        // 把一条已有的活动延长进被删的时间段：拒绝，原来的记录不变。
        let stretched = activityWrite(150, duration: 250, id: before, title: "想往前延长", status: .open)
        #expect(try await store.upsertActivity(stretched, by: agent) == .tombstoned)
        let record = try #require(try await store.activity(id: before, as: .owner))
        #expect(record.start == at(300))
        #expect(record.title == "删除之前就有的活动")

        // 时间段之外照常写入（边界：end < 墓碑起点、start > 墓碑终点）。
        #expect(try await store.upsertActivity(activityWrite(0, duration: 99), by: agent).id != nil)
        #expect(try await store.upsertActivity(activityWrite(201, duration: 50), by: agent).id != nil)
        // 用户自己记一段不受墓碑限制：墓碑防的是后台任务把删掉的东西写回来。
        #expect(try await store.upsertActivity(activityWrite(120, duration: 30, title: "我自己补记的"), by: .user).id != nil)
    }

    /// 受用户修改保护的活动：Agent 的延长如果会伸进墓碑，同样被拒绝。
    @Test func protectedActivitiesAreNotExtendedIntoErasedRanges() async throws {
        let store = try AmaiDatabase.inMemory()
        let id = try await store.addActivity(activityWrite(300, duration: 100), by: .user)
        try await store.erase(from: at(100), to: at(200))
        #expect(try await store.upsertActivity(activityWrite(150, duration: 250, id: id), by: agent) == .tombstoned)
        #expect(try await store.activity(id: id, as: .owner)?.start == at(300))
    }

    /// 记忆没有时间范围：靠"关联的终点必须存在"保证 Agent 引用不了已被删除的内容。
    @Test func deletedContentCannotBeCitedAgain() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "被删的一屏"))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        try await store.erase(from: at(-1), to: at(1))
        await #expect(throws: StoreError.linkTargetMissing(kind: "observation", id: "o-c-0.0")) {
            _ = try await store.createMemory(memoryWrite("想重新写回来的记忆"), links: [LinkWrite(.observation("o-c-0.0"))], by: agent)
        }
        await #expect(throws: StoreError.linkTargetMissing(kind: "block", id: String(block))) {
            _ = try await store.createMemory(memoryWrite("想重新写回来的记忆"), links: [LinkWrite(.block(block))], by: agent)
        }
        #expect(try await store.rowCount("memory") == 0)
    }
}

@Suite struct DerivedScrubTests {
    /// 用户删除一个时间段之后，随之删除的活动标题、摘要、记忆文字、历史版本、被合并的旧版本，
    /// 都不应还能从数据库文件（含 WAL）与全文索引里读出来。
    @Test func erasedDerivedTextIsGoneFromTheFiles() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let title = "TITLE-4c1d9e77-ACTIVITY"
        let summary = "SUMMARY-0b7f2a15-ACTIVITY"
        let text = "MEMORY-91aa3c5e-CURRENT"
        let revision = "MEMORY-6d20f4b8-REVISION"
        let merged = "MEMORY-e3975c01-MERGED"
        let section = "SECTION-58b1c6d2-NAME"
        let kept = "MEMORY-2f6e8a90-KEPT"
        let canaries = [title, summary, text, revision, merged, section]

        _ = try await store.write(capture(0, text: "普通内容"))
        _ = try await store.write(capture(10, text: "要删除的一屏"))
        let activity = try await store.addActivity(
            activityWrite(10, duration: 5, title: "做了 \(title) 这件事", summary: "细节是 \(summary)"),
            links: [LinkWrite(.observation("o-c-10.0"))]
        )
        let memory = try await store.addMemory("最初写的是 \(revision)", section: "小节 \(section)", links: [LinkWrite(.activity(activity))])
        try await store.updateMemory(id: memory, MemoryChange(text: "后来改成 \(text)"), by: agent)
        let older = try await store.addMemory("更早的说法 \(merged)", links: [LinkWrite(.observation("o-c-10.0"))])
        try await store.mergeMemories(keeping: memory, merging: [older], by: agent)
        _ = try await store.addMemory("不相干的记忆 \(kept)", links: [LinkWrite(.observation("o-c-0.0"))])
        for canary in canaries + [kept] {
            #expect(try files(in: dir, contain: canary), "\(canary) should be on disk before the erase")
        }

        let outcome = try await store.erase(from: at(5), to: at(20))
        #expect(outcome.derived.deletedActivities == 1)
        #expect(outcome.derived.deletedMemories == 1)
        for canary in canaries {
            #expect(try files(in: dir, contain: canary) == false, "\(canary) is still on disk")
            // 索引里的词是小写的；中间那段足以识别。
            let token = canary.split(separator: "-")[1]
            #expect(try files(in: dir, contain: String(token)) == false, "\(token) is still in an index")
        }
        // 不相干的记忆原样。
        #expect(try files(in: dir, contain: kept))
        #expect(try await searchMemories(store) { $0.keywords = "2f6e8a90" }.count == 1)
        #expect(try await store.integrityProblems().isEmpty)
    }

    /// 单独删除活动、记忆、笔记之后同样不留残留。
    @Test func deletedRowsAreGoneFromTheFiles() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let activityCanary = "ACTIVITY-7a41e0c3-DELETED"
        let memoryCanary = "MEMORY-c85d13f6-DELETED"
        let revisionCanary = "REVISION-19be7742-DELETED"
        let noteCanary = "NOTE-a06c59d8-DELETED"
        let activity = try await store.addActivity(activityWrite(title: "标题 \(activityCanary)"))
        let memory = try await store.addMemory("初稿 \(revisionCanary)")
        try await store.updateMemory(id: memory, MemoryChange(text: "定稿 \(memoryCanary)"), by: .user)
        let note = try await store.createNote(scope: .category("work"), body: "手写 \(noteCanary)", by: .user)
        for canary in [activityCanary, memoryCanary, revisionCanary, noteCanary] {
            #expect(try files(in: dir, contain: canary))
        }
        /// 原文与索引里的词（小写，中间那段足以识别）都不在了。
        func expectGone(_ canaries: String...) throws {
            for canary in canaries {
                #expect(try files(in: dir, contain: canary) == false, "\(canary) is still on disk")
                #expect(try files(in: dir, contain: String(canary.split(separator: "-")[1])) == false, "\(canary) is still in an index")
            }
        }

        // 每删一样就检查一次：各自的删除都要自己完成清理，不能指望后面的操作顺带清掉。
        #expect(try await store.deleteActivity(id: activity, by: .user))
        try expectGone(activityCanary)
        #expect(try await store.deleteMemory(id: memory, by: .user))
        try expectGone(memoryCanary, revisionCanary)
        #expect(try await store.deleteNote(id: note, by: .user))
        try expectGone(noteCanary)
    }
}

@Suite struct DerivedMigrationTests {
    @Test func migrationsAreAppendedInOrder() {
        #expect(AmaiDatabase.migrationNames == ["v1-observations", "v2-derived", "v3-images", "v4-classification-cache", "v5-run-diagnostics", "v6-people", "v7-p6-recheck-l0"])
    }

    /// 表上的约束是接口校验之外的第二道防线：绕过接口也写不出前后矛盾的行。
    @Test func constraintsRejectInconsistentRows() async throws {
        let store = try AmaiDatabase.inMemory()
        let kept = try await store.addMemory("保留的")
        let other = try await store.addMemory("并进去的")
        try await store.mergeMemories(keeping: kept, merging: [other], by: agent)
        let activity = try await store.addActivity()
        func rejected(_ sql: String, _ arguments: StatementArguments = []) async -> Bool {
            do {
                try await store.writer.write { db in try db.execute(sql: sql, arguments: arguments) }
                return false
            } catch {
                return true
            }
        }
        // 外键：历史版本必须属于一条存在的记忆；合并的去向必须存在；运行的写入记录必须属于一次存在的运行。
        #expect(await rejected(
            "INSERT INTO memory_revision (memory_id, text, attributes, status, changed_by, changed_at) VALUES ('m-none', 'x', '{}', 'active', 'user', 0)"
        ))
        #expect(await rejected("UPDATE memory SET merged_into = 'm-none' WHERE id = ?", [other]))
        #expect(await rejected(
            "INSERT INTO agent_run_write (run_id, target_kind, operation, accepted, created_at) VALUES ('run-none', 'memory', 'create', 1, 0)"
        ))
        // 还有别的行并在它名下时，不能只删掉保留的那一条（接口会把整组一起删）。
        #expect(await rejected("DELETE FROM memory WHERE id = ?", [kept]))
        // 状态与去向必须一致。
        #expect(await rejected("UPDATE memory SET status = 'merged' WHERE id = ?", [kept]))
        #expect(await rejected("UPDATE memory SET status = 'active' WHERE id = ?", [other]))
        #expect(await rejected("UPDATE memory SET status = 'archived' WHERE id = ?", [kept]))
        // 活动：状态、时间先后、标识唯一。
        #expect(await rejected("UPDATE activity SET status = 'paused' WHERE id = ?", [activity]))
        #expect(await rejected("UPDATE activity SET end_time = start_time - 1 WHERE id = ?", [activity]))
        #expect(await rejected(
            """
            INSERT INTO activity (id, day, start_time, end_time, title, summary, category, origin, created_at, updated_at)
            VALUES (?, '2026-10-19', 0, 1, 't', 's', 'work', 'user', 0, 0)
            """,
            [activity]
        ))
        // 笔记只有用户与导入两种来源。
        #expect(await rejected(
            "INSERT INTO note (id, scope, body, position, origin, created_at, updated_at) VALUES ('n-1', 'work', x'00', 0, 'agent:run-1', 0, 0)"
        ))
        // 关联的角色与状态。
        #expect(await rejected(
            "INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at) VALUES ('memory', ?, 'activity', ?, 'hint', 'valid', 'x', 0)",
            [kept, activity]
        ))
        #expect(await rejected(
            "INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at) VALUES ('memory', ?, 'activity', ?, 'key', 'stale', 'x', 0)",
            [kept, activity]
        ))
        // 以上都没有写进去。
        #expect(try await store.rowCount("memory") == 2)
        #expect(try await store.rowCount("activity") == 1)
        #expect(try await store.rowCount("link") == 0)
        #expect(try await store.rowCount("note") == 0)
        #expect(try await store.integrityProblems().isEmpty)
    }

    /// 在只有 v1 的数据库上执行 v2：原有的感知数据、授权、游标与墓碑都不受影响，新的表可以直接使用。
    @Test func upgradingAVersionOneDatabaseKeepsItsData() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before: (stats: StoreStatistics, detail: ObservationDetail?, hits: [ObservationHit], grants: [AccessGrant])
        do {
            let old = try AmaiDatabase(directory: dir, migratingUpTo: "v1-observations")
            // 这确实是一个只有 v1 的库：派生数据的表还不存在。
            let tables = try await old.writer.read { db in
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
            }
            #expect(tables.contains("observation"))
            #expect(!tables.contains("activity"))
            #expect(!tables.contains("memory"))
            #expect(!tables.contains("link"))

            _ = try await old.write(capture(0, text: "酒店预订确认\n截止日期 11 月 30 日", levels: [.personal, .sensitive], title: "Booking", appLevel: .personal, titleLevel: .personal))
            _ = try await old.write(capture(60, text: "The observation store uses SQLite FTS5"))
            _ = try await old.write(capture(180, skip: "secureInput"))
            try await old.setGrant(principal: downstream, scope: .observation, maxLevel: .personal)
            try await old.setCursor("feeder", to: at(180))
            // 一段在升级之前就被用户删除的时间（直接写墓碑：新版的删除会去改派生数据的表，旧库里还没有）。
            try await old.writer.write { db in
                try db.execute(
                    sql: "INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)",
                    arguments: [at(110).timeIntervalSince1970, at(130).timeIntervalSince1970, at(200).timeIntervalSince1970]
                )
            }
            before = (
                try await old.statistics(),
                try await old.observation(id: "o-c-0.0", as: .owner),
                try await search(old),
                try await old.grants()
            )
            #expect(before.stats.observations == 2)
        }

        let store = try AmaiDatabase(directory: dir)
        let applied = try await store.writer.read { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        #expect(applied == AmaiDatabase.migrationNames)
        #expect(try await store.integrityProblems().isEmpty)

        var after = try await store.statistics()
        var expected = before.stats
        // 文件大小与索引占用随新表变化，不属于"数据"。
        after.fileBytes = nil
        after.indexBytes = nil
        expected.fileBytes = nil
        expected.indexBytes = nil
        #expect(after == expected)
        #expect(try await store.observation(id: "o-c-0.0", as: .owner) == before.detail)
        #expect(try await search(store) == before.hits)
        #expect(try await search(store) { $0.keywords = "sqlite" }.count == 1)
        #expect(try await search(store, as: downstream).count == 1)
        #expect(try await store.grants() == before.grants)
        #expect(try await store.cursor("feeder") == at(180))
        #expect(try await store.isErased(at(120)))
        #expect(try await store.write(capture(120)) == .tombstoned)

        // 新的表是空的，并且可以引用迁移之前写入的感知数据。
        #expect(try await store.derivedStatistics() == DerivedStatistics())
        let activity = try await store.addActivity(activityWrite(1000), links: [LinkWrite(.observation("o-c-0.0"))])
        let memory = try await store.addMemory("迁移之后写入的记忆", links: [LinkWrite(.activity(activity))])
        #expect(try await store.references(to: .observation("o-c-0.0"), as: .owner).map(\.source) == [.activity(activity)])
        #expect(try await store.memory(id: memory, as: .owner) != nil)
        // 升级之前留下的墓碑对新的活动同样生效。
        #expect(try await store.upsertActivity(activityWrite(115, duration: 10), by: agent) == .tombstoned)
        // 已经是最新版本的库再打开一次：不重复迁移，数据都在。
        let again = try AmaiDatabase(directory: dir)
        #expect(try await again.statistics().observations == 2)
        #expect(try await again.derivedStatistics().activities == 1)
    }
}

@Suite struct AgentRunTests {
    @Test func recordsARunAndWhatItWrote() async throws {
        let store = try AmaiDatabase.inMemory()
        try await store.beginRun(
            AgentRunStart(
                id: "run-1", mode: "incremental", rangeStart: at(0), rangeEnd: at(900), executor: "native",
                model: "claude", promptDigest: "sha256:aa", toolsDigest: "sha256:bb"
            ),
            now: at(1000)
        )
        var run = try #require(try await store.agentRun(id: "run-1", as: .owner))
        #expect(run.status == .running)
        #expect(run.startedAt == at(1000))
        #expect(run.finishedAt == nil)
        #expect(run.rangeEnd == at(900))
        #expect(run.read == .none)

        try await store.recordRunWrite(runId: "run-1", AgentRunWrite(targetKind: "activity", targetId: "A-1", operation: "upsert", accepted: true))
        try await store.recordRunWrite(runId: "run-1", AgentRunWrite(
            targetKind: "memory", targetId: "m-12345678", operation: "update", accepted: false,
            rejectReason: "memory m-12345678 was edited by the user and cannot be rewritten"
        ))
        try await store.recordRunWrite(runId: "run-1", AgentRunWrite(targetKind: "memory", targetId: nil, operation: "create", accepted: false, rejectReason: "missing evidence"))
        try await store.finishRun(
            id: "run-1",
            AgentRunFinish(status: .maxSteps, steps: 24, inputTokens: 12_000, outputTokens: 900, read: PrivacyFloor(level: .sensitive, unclassified: true)),
            now: at(1300)
        )
        run = try #require(try await store.agentRun(id: "run-1", as: .owner))
        #expect(run.status == .maxSteps)
        #expect(run.steps == 24)
        #expect(run.inputTokens == 12_000)
        #expect(run.outputTokens == 900)
        #expect(run.read == PrivacyFloor(level: .sensitive, unclassified: true))
        #expect(run.finishedAt == at(1300))
        #expect(run.promptDigest == "sha256:aa")

        let writes = try await store.runWrites(runId: "run-1", as: .owner)
        #expect(writes.map(\.operation) == ["upsert", "update", "create"])
        #expect(writes.map(\.accepted) == [true, false, false])
        #expect(writes[1].rejectReason?.contains("edited by the user") == true)
        #expect(writes[2].targetId == nil)
        #expect(try await store.runWrites(runId: "run-2", as: .owner).isEmpty)
        #expect(try await store.agentRun(id: "run-2", as: .owner) == nil)

        // 同一个标识不能开始两次；没有开始过的运行不能结束，也不能记写入。
        await #expect(throws: StoreError.self) { try await store.beginRun(AgentRunStart(id: "run-1", mode: "daily", executor: "native")) }
        await #expect(throws: StoreError.notFound(kind: "agent_run", id: "run-9")) {
            try await store.finishRun(id: "run-9", AgentRunFinish(status: .completed))
        }
        await #expect(throws: StoreError.notFound(kind: "agent_run", id: "run-9")) {
            try await store.recordRunWrite(runId: "run-9", AgentRunWrite(targetKind: "memory", targetId: nil, operation: "create", accepted: true))
        }
    }

    @Test func closesRunsLeftRunningByAnEarlierProcess() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amai-runs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            // 上一次进程：一次运行做完了，另一次在途中退出，只留下开始记录和一条已接受的写入。
            let store = try AmaiDatabase(directory: dir)
            try await store.beginRun(AgentRunStart(id: "done", mode: "incremental", executor: "native"), now: at(100))
            try await store.finishRun(id: "done", AgentRunFinish(status: .completed, steps: 3), now: at(200))
            try await store.beginRun(AgentRunStart(id: "cut", mode: "incremental", executor: "native"), now: at(300))
            try await store.recordRunWrite(runId: "cut", AgentRunWrite(targetKind: "activity", targetId: "A-1", operation: "create", accepted: true))
        }
        // 重新启动：打开同一个库，调度器开始之前收尾。
        let store = try AmaiDatabase(directory: dir)
        #expect(try await store.closeInterruptedRuns(startedBefore: at(1000), now: at(1000)) == 1)
        let cut = try #require(try await store.agentRun(id: "cut", as: .owner))
        #expect(cut.status == .failed)
        #expect(cut.error == AmaiDatabase.interruptedRunError)
        #expect(cut.finishedAt == at(1000))
        // 中断前已经被接受的写入仍在审计里；做完的运行不受影响。
        #expect(try await store.runWrites(runId: "cut", as: .owner).map(\.accepted) == [true])
        let done = try #require(try await store.agentRun(id: "done", as: .owner))
        #expect(done.status == .completed && done.finishedAt == at(200) && done.error == nil)

        // 本进程自己发起的运行（开始时刻不早于启动时刻）不收尾；已经收尾的不会再动。
        try await store.beginRun(AgentRunStart(id: "live", mode: "incremental", executor: "native"), now: at(1000))
        #expect(try await store.closeInterruptedRuns(startedBefore: at(1000), now: at(1100)) == 0)
        #expect(try await store.agentRun(id: "live", as: .owner)?.status == .running)
        #expect(try await store.agentRun(id: "cut", as: .owner)?.finishedAt == at(1000))
    }
}

@Suite struct DerivedStatisticsTests {
    @Test func countsDerivedData() async throws {
        let store = try AmaiDatabase.inMemory()
        #expect(try await store.derivedStatistics() == DerivedStatistics())
        _ = try await store.write(capture(0, text: "会过期的一屏", levels: [.personal], appLevel: .personal))
        _ = try await store.write(capture(1000, text: "留下的一屏", levels: [.personal], appLevel: .personal))
        let classified = try await store.addActivity(activityWrite(0, privacy: inherited()), links: [LinkWrite(.observation("o-c-0.0"))])
        let doomed = try await store.addActivity(activityWrite(2000, privacy: inherited()))
        _ = try await store.addMemory("工作一", links: [LinkWrite(.activity(classified)), LinkWrite(.observation("o-c-1000.0"), role: .coverage)], privacy: inherited())
        let retired = try await store.addMemory("工作二", links: [LinkWrite(.activity(doomed))])
        _ = try await store.addMemory("健康一", category: "health", privacy: inherited())
        try await store.retireMemory(id: retired, by: agent)
        _ = try await store.createNote(scope: .category("work"), body: "笔记", by: .user)
        try await store.purgeObservations(before: at(500))
        try await store.deleteActivity(id: doomed, by: .user)

        let stats = try await store.derivedStatistics()
        #expect(stats.activities == 1)
        #expect(stats.memories == 3)
        #expect(stats.activeMemoriesByCategory == ["work": 1, "health": 1])
        #expect(stats.notes == 1)
        #expect(stats.links == 4)
        #expect(stats.validLinks == 2)
        #expect(stats.sourceExpiredLinks == 1)
        #expect(stats.sourceDeletedLinks == 1)
        // 没有下限也没有证据的那条健康记忆是未分类的；撤下的不计。
        #expect(stats.unclassifiedActivities == 0)
        #expect(stats.unclassifiedMemories == 1)
        // 原有的统计不受影响。
        #expect(try await store.statistics().observations == 1)
    }
}

/// 合并之后补上的两条语义：按时间段删除时活动记录本身也要删；感知数据的等级变化要立即传到派生数据。
@Suite struct DerivedIntegrationTests {
    /// 没有任何关键证据的活动（规则生成的、证据早已过期的）按证据清理轮不到它；但它的时间范围完全在被删的时间段里，
    /// 标题与摘要不能原样留着。只是部分重叠的活动不在此列。
    @Test func activitiesInsideAnErasedRangeAreDeletedEvenWithoutEvidence() async throws {
        let store = try AmaiDatabase.inMemory()
        let inside = try await store.addActivity(
            activityWrite(100, duration: 60, title: "范围内的活动", privacy: fixed(.personal)), by: .system("rule:idle")
        )
        let overlapping = try await store.addActivity(
            activityWrite(150, duration: 600, title: "跨出范围的活动", privacy: fixed(.personal)), by: .system("rule:idle")
        )
        let memory = try await store.createMemory(
            memoryWrite("只由范围内的活动得出的记忆", privacy: fixed(.personal)), links: [LinkWrite(.activity(inside), role: .key)], by: .importer
        )
        let preview = try await store.previewErase(from: at(90), to: at(200), as: .owner)
        #expect(preview.deletedActivities.map(\.id) == [inside])
        #expect(preview.deletedMemories.count == 1)

        let outcome = try await store.erase(from: at(90), to: at(200), now: at(10_000))
        #expect(outcome.derived.deletedActivities == 1)
        #expect(outcome.derived.deletedMemories == 1)
        #expect(try await store.activity(id: inside, as: .owner) == nil)
        #expect(try await store.activity(id: overlapping, as: .owner) != nil)
        #expect(try await store.memory(id: memory.id, as: .owner) == nil)
    }

    /// 用户把一个内容块调成 L2：由它派生的活动与记忆在同一个事务里跟着变，授权到 L1 的下游 Agent 随即读不到。
    @Test func raisingABlockLevelImmediatelyRaisesWhatWasDerivedFromIt() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "项目进展 第一行", levels: [.personal], appLevel: .personal))
        let block = try #require(try await store.observation(id: "o-c-0.0", as: .owner)).blocks[0].id
        let activity = try await store.addActivity(
            activityWrite(0, duration: 60, privacy: inherited(.shareable)), links: [LinkWrite(.block(block), role: .key)]
        )
        let memory = try await store.createMemory(
            memoryWrite("由这条活动得出的记忆", privacy: inherited(.shareable)), links: [LinkWrite(.activity(activity), role: .key)], by: agent
        )
        #expect(try await store.memory(id: memory.id, as: .owner)?.privacyLevel == .personal)
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        #expect(try await store.memory(id: memory.id, as: downstream) != nil)

        try await store.setBlockPrivacy(ids: [block], level: .sensitive, basis: .user)
        #expect(try await store.activity(id: activity, as: .owner)?.privacyLevel == .sensitive)
        #expect(try await store.memory(id: memory.id, as: .owner)?.privacyLevel == .sensitive)
        #expect(try await store.memory(id: memory.id, as: downstream) == nil)

        // 整条调整与只调元数据同样会传播。L3 只限制下游 Agent：授权到最高也读不到，引擎照常读得到。
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .sensitive, sensitiveConfirmed: true)
        try await store.setObservationPrivacy(id: "o-c-0.0", level: .restricted, basis: .user)
        #expect(try await store.memory(id: memory.id, as: .owner)?.privacyLevel == .restricted)
        #expect(try await store.memory(id: memory.id, as: downstream) == nil)
        #expect(try await store.memory(id: memory.id, as: local) != nil)
        // 整条标成 L4：引擎也读不到。
        try await store.setObservationPrivacy(id: "o-c-0.0", level: .cloudProhibited, basis: .user)
        #expect(try await store.memory(id: memory.id, as: .owner)?.privacyLevel == .cloudProhibited)
        #expect(try await store.memory(id: memory.id, as: local) == nil)
    }
}
