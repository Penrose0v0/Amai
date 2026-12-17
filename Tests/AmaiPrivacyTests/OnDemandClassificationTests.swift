import AmaiBridge
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiPrivacy

/// 按需分类（ADR-0015 第三次调整）：Memory 层生成活动记录前对输入分类；下游读到未分类数据时先分类再交付。数据全部是合成的。
@Suite("On-demand privacy classification")
struct OnDemandClassificationTests {
    /// 可编程的假分类器：给每个目标同一个等级；可以变慢、失败、漏项。
    final class Fake: PrivacyClassifying, @unchecked Sendable {
        let identifier = "fake-cloud"
        let level: PrivacyLevel
        let delay: Duration
        let fails: Bool
        let dropsBlocks: Bool
        /// 待分类块多于这个数时报告个数不符（模拟模型在大批次上数错）。
        var miscountsAbove = Int.max
        private let lock = NSLock()
        private var count = 0
        var calls: Int { lock.withLock { count } }

        init(level: PrivacyLevel = .personal, delay: Duration = .zero, fails: Bool = false, dropsBlocks: Bool = false) {
            self.level = level
            self.delay = delay
            self.fails = fails
            self.dropsBlocks = dropsBlocks
        }

        func classify(_ batch: PrivacyClassificationBatch) async throws -> PrivacyClassificationResult {
            lock.withLock { count += 1 }
            if delay != .zero { try await Task.sleep(for: delay) }
            if fails { throw PrivacyClassificationError.unparseable }
            if batch.windows.reduce(0, { $0 + $1.pendingBlockIds.count }) > miscountsAbove { throw PrivacyClassificationError.lengthMismatch }
            var levels: [PrivacyTarget: PrivacyLevel] = [:]
            for target in batch.targets {
                if dropsBlocks, case .block = target { continue }
                levels[target] = level
            }
            return PrivacyClassificationResult(levels: levels, usage: ChatUsage(inputTokens: 100, outputTokens: 10))
        }
    }

    static func setup() async throws -> (AmaiDatabase, ObservationBridge) {
        let database = try AmaiDatabase.inMemory()
        return (database, ObservationBridge(store: database, origin: "test"))
    }

    @discardableResult
    static func ingest(_ bridge: ObservationBridge, title: String, lines: [String], at seconds: TimeInterval) async throws -> String {
        let id = UUID()
        let ocr = OCRResult(lines: lines.enumerated().map { index, text in
            OCRLine(text: text, confidence: 0.9, box: OCRBox(x: 0.1, y: 0.05 * Double(index), width: 0.5, height: 0.03))
        })
        try await bridge.ingest(CaptureBatch(
            id: CaptureBatch.makeId(at: at(seconds)), wallTime: at(seconds), monoTime: UInt64(seconds * 1e9) + 1,
            trigger: CaptureTrigger(.click),
            surfaces: [CapturedSurface(id: id, scope: .window, windowId: 1, appName: "Notes", bundleId: "com.apple.Notes", windowTitle: title, isFocused: true, text: .fresh(ocr))]
        ))
        return id.uuidString
    }

    static func service(_ database: AmaiDatabase, _ fake: Fake, principal: String? = "fake-cloud", options: PrivacyClassificationService.Options = .init()) -> PrivacyClassificationService {
        PrivacyClassificationService(store: database, options: options) { .available(.init(classifier: fake, principalName: principal)) }
    }

    static func events(_ database: AmaiDatabase) async throws -> PrivacyClassificationStats {
        // 记录是在后台写的：等它落盘。
        for _ in 0..<50 {
            let stats = try await database.privacyClassificationStats(since: .distantPast)
            if !stats.groups.isEmpty { return stats }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try await database.privacyClassificationStats(since: .distantPast)
    }

    /// 记录同时进行的批次数：第一批进行期间是否有别的批次开始。
    final class Overlap: PrivacyClassifying, @unchecked Sendable {
        let identifier = "overlap"
        private let lock = NSLock()
        private var active = 0, calls = 0
        private(set) var firstRanAlone = true
        func classify(_ batch: PrivacyClassificationBatch) async throws -> PrivacyClassificationResult {
            let isFirst = lock.withLock { () -> Bool in
                calls += 1
                active += 1
                if calls > 1, active > 1, calls == 2 { firstRanAlone = false }
                return calls == 1
            }
            try await Task.sleep(for: isFirst ? .milliseconds(150) : .milliseconds(20))
            lock.withLock { active -= 1 }
            return PrivacyClassificationResult(levels: Dictionary(uniqueKeysWithValues: batch.targets.map { ($0, .personal) }))
        }
        var callCount: Int { lock.withLock { calls } }
    }

    /// 记忆生成读到的数据：有多个批次时先单独做第一批（写下系统提示的缓存），其余的再并发；下游请求照旧并发。
    @Test func backgroundRequestsWarmTheCacheWithTheFirstBatch() async throws {
        for (trigger, alone) in [("memory-agent:overview", true), ("downstream:search_observations", false)] {
            let (database, bridge) = try await Self.setup()
            let id = try await Self.ingest(bridge, title: "notes", lines: (0..<100).map { "line \($0) of a long page" }, at: 0)
            let overlap = Overlap()
            let service = PrivacyClassificationService(store: database) { .available(.init(classifier: overlap, principalName: nil)) }
            _ = await service.classify(observations: [id], trigger: trigger, principal: nil)
            #expect(overlap.callCount == 3)
            #expect(overlap.firstRanAlone == alone, "\(trigger)")
        }
    }

    /// MCP 关键词检索前要分的块：给出的感知数据里命中关键词、还没有等级的块，加上同一份内容里相邻的块；别的感知数据里命中的不算。
    @Test func pendingBlocksMatchingFindsTheHitAndItsNeighbours() async throws {
        let (database, bridge) = try await Self.setup()
        let lines = (0..<10).map { $0 == 5 ? "Zephyr rollout checklist" : "line \($0) of the meeting notes" }
        let a = try await Self.ingest(bridge, title: "notes", lines: lines, at: 0)
        _ = try await Self.ingest(bridge, title: "other window", lines: ["Zephyr in another window"], at: 60)
        let hit = try await database.pendingBlocksMatching("Zephyr", inObservations: [a], limit: 100)
        #expect(hit.count == 1)
        let around = try await database.pendingBlocksMatching("Zephyr", inObservations: [a], neighbors: 2, limit: 100)
        #expect(around.count == 5 && around.contains(hit[0]))
        #expect(around.max()! - around.min()! == 4)
        #expect(try await database.pendingBlocksMatching("nothing-like-this", inObservations: [a], neighbors: 2, limit: 100).isEmpty)
        // 分好之后不再返回。
        _ = await Self.service(database, Fake(), principal: nil).classify(blocks: around, trigger: "test")
        #expect(try await database.pendingBlocksMatching("Zephyr", inObservations: [a], neighbors: 2, limit: 100).isEmpty)
    }

    @Test func aCloudClassifierIsNotCalledWithoutTheUsersAuthorization() async throws {
        let (database, bridge) = try await Self.setup()
        let id = try await Self.ingest(bridge, title: "plan", lines: ["周五之前把报告发给王老师"], at: 0)
        let fake = Fake()
        let outcome = await Self.service(database, fake).classify(observations: [id], trigger: "downstream:get_observation", principal: "external:mcp:x")
        #expect(fake.calls == 0)
        #expect(outcome.outcome == .unauthorized && outcome.remaining == 1)
        #expect(try await database.observation(id: id, as: .owner)?.blocks.allSatisfy { $0.privacyLevel == nil } == true)
        #expect(try await Self.events(database).groups.first?.skipped == 1)
    }

    @Test func authorizedClassificationWritesBackAndIsRecorded() async throws {
        let (database, bridge) = try await Self.setup()
        try await database.authorizeCloudEngine("fake-cloud")
        let id = try await Self.ingest(bridge, title: "plan", lines: ["周五之前把报告发给王老师", "设置"], at: 0)
        let fake = Fake(level: .personal)
        let outcome = await Self.service(database, fake).classify(observations: [id], trigger: "downstream:get_observation", principal: "external:mcp:x")
        #expect(fake.calls == 1)
        #expect(outcome.outcome == .ok && outcome.remaining == 0 && outcome.classified == 4)  // 2 块 + 应用 + 标题
        let detail = try #require(try await database.observation(id: id, as: .owner))
        #expect(detail.blocks.allSatisfy { $0.privacyLevel == .personal })
        #expect(detail.blocks.allSatisfy { $0.privacyBasis == .model("fake-cloud") })
        let group = try #require(try await Self.events(database).groups.first)
        #expect(group.trigger == "downstream" && group.events == 1 && group.failed == 0 && group.inputTokens == 100)
        // 第二次：没有未分类的内容，不调用。
        await Self.service(database, fake).classify(observations: [id], trigger: "downstream:get_observation", principal: nil)
        #expect(fake.calls == 1)
    }

    @Test func concurrentRequestsForTheSameDataShareOneClassification() async throws {
        let (database, bridge) = try await Self.setup()
        try await database.authorizeCloudEngine("fake-cloud")
        let id = try await Self.ingest(bridge, title: "plan", lines: ["周五之前把报告发给王老师"], at: 0)
        let fake = Fake(delay: .milliseconds(300))
        let service = Self.service(database, fake)
        async let a = service.classify(observations: [id], trigger: "downstream:search_observations", principal: nil)
        async let b = service.classify(observations: [id], trigger: "downstream:get_observation", principal: nil)
        let (first, second) = await (a, b)
        #expect(fake.calls == 1)
        #expect(first.outcome == .ok && second.outcome == .ok)
        #expect(first.joined + second.joined == 1)
    }

    @Test func failuresTimeoutsAndMissingItemsLeaveTheDataUnclassified() async throws {
        let (database, bridge) = try await Self.setup()
        try await database.authorizeCloudEngine("fake-cloud")
        let failing = try await Self.ingest(bridge, title: "a", lines: ["第一行"], at: 0)
        let failed = await Self.service(database, Fake(fails: true)).classify(observations: [failing], trigger: "downstream:t", principal: nil)
        #expect(failed.outcome == .failed && failed.remaining == 1)

        var quick = PrivacyClassificationService.Options()
        quick.batchTimeout = 0.1
        let slow = try await Self.ingest(bridge, title: "b", lines: ["第二行"], at: 10)
        // 模型远比时限慢（120 s 对 0.1 s）：全量测试把协作线程池占满时，2 s 的延迟可能与 0.1 s 的时限同时到期、模型先被调度到而"赶上"。
        // 超时会取消这次调用（Task.sleep 随之醒来），测试不会真的等 120 s。
        let timedOut = await Self.service(database, Fake(delay: .seconds(120)), options: quick).classify(observations: [slow], trigger: "downstream:t", principal: nil)
        #expect(timedOut.outcome == .failed)
        #expect(try await database.observation(id: slow, as: .owner)?.blocks.allSatisfy { $0.privacyLevel == nil } == true)

        let partial = try await Self.ingest(bridge, title: "c", lines: ["第三行"], at: 20)
        let incomplete = await Self.service(database, Fake(dropsBlocks: true)).classify(observations: [partial], trigger: "downstream:t", principal: nil)
        #expect(incomplete.outcome == .failed || incomplete.outcome == .partial)
        let detail = try #require(try await database.observation(id: partial, as: .owner))
        #expect(detail.blocks.allSatisfy { $0.privacyLevel == nil })
        // 下游即使有授权，也读不到未分类的那一行。
        try await database.setGrant(principal: .external("mcp:x"), scope: .observation, maxLevel: .personal)
        let external = try await database.observation(id: partial, as: .external("mcp:x"))
        #expect(external?.blocks.isEmpty ?? true)
    }

    /// 概览的摘录：只分类给出的那几个块（与所在窗口的应用、标题），同一窗口里没给出的块保持未分类。
    @Test func blocksClassifiesOnlyTheGivenBlocks() async throws {
        let (database, bridge) = try await Self.setup()
        try await database.authorizeCloudEngine("fake-cloud")
        let id = try await Self.ingest(bridge, title: "notes", lines: ["给出的摘录", "没有给出的一行"], at: 60)
        let detail = try #require(try await database.observation(id: id, as: .owner))
        let shown = try #require(detail.blocks.first { $0.text == "给出的摘录" })
        let outcome = await Self.service(database, Fake()).classify(blocks: [shown.id], trigger: "memory-agent:overview")
        #expect(outcome.outcome == .ok && outcome.contexts == 1)
        let after = try #require(try await database.observation(id: id, as: .owner))
        #expect(after.blocks.first { $0.text == "给出的摘录" }?.privacyLevel == .personal)
        #expect(after.blocks.first { $0.text == "没有给出的一行" }?.privacyLevel == nil)
        #expect(try await Self.events(database).groups.first?.trigger == "memory-agent:overview")
        // 已分类的不重复分类。
        let again = Fake()
        let repeated = await Self.service(database, again).classify(blocks: [shown.id], trigger: "memory-agent:overview")
        #expect(again.calls == 0 && repeated.contexts == 0)
    }

    /// 个数不符时对半拆开重试一次：分好的写回，记为 ok。
    @Test func aMiscountedBatchIsSplitAndRetriedOnce() async throws {
        let (database, bridge) = try await Self.setup()
        try await database.authorizeCloudEngine("fake-cloud")
        let id = try await Self.ingest(bridge, title: "notes", lines: (1...12).map { "第 \($0) 行" }, at: 60)
        let fake = Fake()
        fake.miscountsAbove = 8
        let outcome = await Self.service(database, fake).classify(observations: [id], trigger: "memory-agent:read", principal: nil)
        #expect(fake.calls == 3)
        #expect(outcome.outcome == .ok)
        #expect(try await database.observation(id: id, as: .owner)?.blocks.allSatisfy { $0.privacyLevel == .personal } == true)
    }

    @Test func aLocalClassifierNeedsNoAuthorization() async throws {
        let (database, bridge) = try await Self.setup()
        let id = try await Self.ingest(bridge, title: "plan", lines: ["本机分类"], at: 0)
        let fake = Fake()
        let outcome = await Self.service(database, fake, principal: nil).classify(observations: [id], trigger: "downstream:t", principal: nil)
        #expect(fake.calls == 1 && outcome.outcome == .ok)
    }

    @Test func withoutAClassifierNothingIsCalledAndTheReasonIsRecorded() async throws {
        let (database, bridge) = try await Self.setup()
        let id = try await Self.ingest(bridge, title: "plan", lines: ["没有分类器"], at: 0)
        let service = PrivacyClassificationService(store: database) { .unavailable("no qualified local classifier") }
        let outcome = await service.classify(observations: [id], trigger: "downstream:t", principal: nil)
        #expect(outcome.outcome == .unavailable && outcome.remaining == 1)
        #expect(try await Self.events(database).groups.first?.skipped == 1)
    }
}

/// 派生数据（记忆、活动、笔记）的按需分类：从 Markdown 导入的旧记忆是未分类的，下游读到时先分类再交付。
@Suite("On-demand classification of derived data")
struct DerivedOnDemandClassificationTests {
    typealias Fake = OnDemandClassificationTests.Fake
    static let migration = PrivacyVerdict(level: nil, basis: .rule("migration"))

    static func legacy(_ database: AmaiDatabase) async throws -> (memory: String, note: String) {
        let memory = try await database.createMemory(
            MemoryWrite(category: "work", section: "Amai", text: "在做 Amai 的重构", sourceDays: ["2026-11-20"], privacy: .fixed(migration)),
            by: .importer
        )
        let note = try await database.createNote(scope: .category("work"), body: "我自己的工作笔记", privacy: migration, by: .importer)
        return (memory.id, note)
    }

    @Test func legacyMemoriesAreClassifiedOnDemandThenDeliveredWithinTheGrant() async throws {
        let database = try AmaiDatabase.inMemory()
        try await database.authorizeCloudEngine("fake-cloud")
        let (memory, note) = try await Self.legacy(database)
        let client = AccessPrincipal.external("mcp:x")
        try await database.setGrant(principal: client, scope: .memory("work"), maxLevel: .personal)
        var everything = MemoryQuery()
        everything.limit = 100
        // 分类之前：有授权也读不到。
        #expect(try await database.searchMemories(everything, as: client).isEmpty)

        let fake = Fake(level: .personal)
        let service = PrivacyClassificationService(store: database) { .available(.init(classifier: fake, principalName: "fake-cloud")) }
        let outcome = await service.classify(derived: [.memory(memory), .note(note)], trigger: "downstream:search_memory", principal: client.identifier)
        // 记忆与笔记在不同的位置（分区 / 小节），各成一组、各一批。
        #expect(outcome.outcome == .ok && outcome.requested == 2 && outcome.classified == 2 && fake.calls == 2)
        #expect(try await database.searchMemories(everything, as: client).map(\.id) == [memory])
        #expect(try await database.notes(scope: .category("work"), as: client).map(\.id) == [note])
        // 已分类的不再分类。
        await service.classify(derived: [.memory(memory), .note(note)], trigger: "downstream:search_memory", principal: nil)
        #expect(fake.calls == 2)
    }

    @Test func aFailedOrUnauthorizedClassificationKeepsLegacyMemoriesHidden() async throws {
        let database = try AmaiDatabase.inMemory()
        let (memory, _) = try await Self.legacy(database)
        let client = AccessPrincipal.external("mcp:x")
        try await database.setGrant(principal: client, scope: .memory("work"), maxLevel: .personal)
        var everything = MemoryQuery()
        everything.limit = 100

        let unauthorized = await PrivacyClassificationService(store: database) { .available(.init(classifier: Fake(), principalName: "fake-cloud")) }
            .classify(derived: [.memory(memory)], trigger: "downstream:t", principal: nil)
        #expect(unauthorized.outcome == .unauthorized)

        try await database.authorizeCloudEngine("fake-cloud")
        let failed = await PrivacyClassificationService(store: database) { .available(.init(classifier: Fake(fails: true), principalName: "fake-cloud")) }
            .classify(derived: [.memory(memory)], trigger: "downstream:t", principal: nil)
        #expect(failed.outcome == .failed && failed.remaining == 1)
        #expect(try await database.searchMemories(everything, as: client).isEmpty)
    }

    @Test func aUserSetLevelIsNeverTouched() async throws {
        let database = try AmaiDatabase.inMemory()
        try await database.authorizeCloudEngine("fake-cloud")
        let (memory, _) = try await Self.legacy(database)
        try await database.setMemoryPrivacy(id: memory, level: .shareable)
        let fake = Fake(level: .sensitive)
        let outcome = await PrivacyClassificationService(store: database) { .available(.init(classifier: fake, principalName: "fake-cloud")) }
            .classify(derived: [.memory(memory)], trigger: "downstream:t", principal: nil)
        #expect(fake.calls == 0 && outcome.requested == 0)
        var query = MemoryQuery()
        query.limit = 10
        #expect(try await database.searchMemories(query, as: .owner).first?.privacyLevel == .shareable)
    }
}
