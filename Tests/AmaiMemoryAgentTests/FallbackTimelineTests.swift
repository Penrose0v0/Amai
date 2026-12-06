import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

/// 无模型的兜底时间线，以及它与记忆生成 Agent 的关系。全部是合成数据。
@Suite struct FallbackTimelineTests {
    /// 10:00–10:20 在 Xcode 里写代码（每分钟一次，有输入），10:30–10:40 空闲，10:50 一次被隐私设置跳过。
    private func seeded() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        func verdict(_ level: PrivacyLevel?) -> PrivacyVerdict? { level.map { PrivacyVerdict(level: $0, basis: .auto(version: "test")) } }
        for minute in stride(from: 0.0, through: 20, by: 1) {
            _ = try await store.write(CaptureWrite(
                id: "c-\(minute)", wallTime: Fixture.at(minute), monoTime: UInt64(minute * 60 * 1e9) + 1, triggerKind: "click",
                idleSeconds: 2, origin: "test",
                observations: [ObservationWrite(
                    id: "obs-\(Int(minute))", scope: "window", displayId: 1, windowId: 4,
                    context: ContextWrite(appName: "Xcode", bundleId: "com.apple.dt.Xcode", windowTitle: "Plan.md",
                                          appPrivacy: verdict(.personal), titlePrivacy: verdict(.personal), cloudCheck: "test"),
                    isFocused: true,
                    blocks: [BlockWrite(text: "第 \(Int(minute)) 行 迁移方案", box: OCRBox(x: 0.1, y: 0.1, width: 0.4, height: 0.03),
                                        privacy: verdict(.personal), cloudCheck: "test")],
                    ocrState: "fresh", redactionVersion: 1
                )]
            ))
        }
        for minute in stride(from: 30.0, through: 40, by: 1) {
            _ = try await store.write(CaptureWrite(
                id: "idle-\(minute)", wallTime: Fixture.at(minute), monoTime: UInt64(minute * 60 * 1e9) + 1, triggerKind: "timer",
                idleSeconds: 900, origin: "test",
                observations: [ObservationWrite(
                    id: "obs-idle-\(Int(minute))", scope: "window", displayId: 1, windowId: 4,
                    context: ContextWrite(appName: "Xcode", bundleId: "com.apple.dt.Xcode", windowTitle: "Plan.md",
                                          appPrivacy: verdict(.personal), titlePrivacy: verdict(.personal), cloudCheck: "test"),
                    isFocused: true, blocks: nil, ocrState: "empty", redactionVersion: 1
                )]
            ))
        }
        _ = try await store.write(CaptureWrite(
            id: "skip", wallTime: Fixture.at(50), monoTime: UInt64(50 * 60 * 1e9) + 1, triggerKind: "timer", skipReason: "excludedApp", origin: "test"
        ))
        return store
    }

    private func activities(_ store: AmaiDatabase) async throws -> [ActivityRecord] {
        var query = ActivityQuery()
        query.limit = 100
        return try await store.searchActivities(query, as: .owner).sorted { $0.start < $1.start }
    }

    @Test func fillsTheTimelineWithoutAModelAndIsIdempotent() async throws {
        let store = try await seeded()
        let timeline = FallbackTimeline(database: store, language: .zhHans, timeZone: Fixture.utc)
        let report = try await timeline.fill(from: Fixture.base, to: Fixture.at(60))
        #expect(report.created >= 2)
        let written = try await activities(store)
        let work = try #require(written.first { $0.origin == FallbackTimeline.overviewOrigin })
        #expect(work.title.contains("Xcode") && work.title.contains("Plan.md"))
        #expect(work.summary.contains("未经模型理解"))
        #expect(written.contains { $0.origin == FallbackTimeline.idleOrigin && $0.title == "离开或空闲" })
        #expect(written.allSatisfy { FallbackTimeline.isPlaceholder($0) })
        // 等级从关键证据继承：这一段的感知数据都是 L1。
        #expect(work.privacyLevel == .personal)
        // 重复调用不产生新行。
        let again = try await timeline.fill(from: Fixture.base, to: Fixture.at(60))
        #expect(again.created == 0 && again.unchanged == report.created)
        #expect(try await activities(store).count == written.count)
    }

    @Test func theAgentReplacesPlaceholdersAndCannotCiteThem() async throws {
        let store = try await seeded()
        _ = try await FallbackTimeline(database: store, language: .zhHans, timeZone: Fixture.utc).fill(from: Fixture.base, to: Fixture.at(60))
        let placeholder = try #require(try await activities(store).first { $0.origin == FallbackTimeline.overviewOrigin })
        let session = try await Session(store)
        // 占位不是证据。
        try await session.expectRejected(await session.call("create_memory", [
            "category": "work", "section": "Amai", "text": "在写迁移方案", "privacy_level": 1, "evidence": ["a:\(placeholder.id)"],
        ]), "evidence_kind_not_allowed")
        // 正式的活动与占位大段重叠也可以写。
        try await session.expectAccepted(await session.call("upsert_activity", [
            "start": Fixture.time(0), "end": Fixture.time(20), "title": "编写数据迁移方案", "privacy_level": 1,
            "evidence": ["o:obs-3"],
        ]))
        // 兜底时间线再跑一次：被正式活动覆盖的段不再写占位。
        let refill = try await FallbackTimeline(database: store, language: .zhHans, timeZone: Fixture.utc).fill(from: Fixture.base, to: Fixture.at(60))
        #expect(refill.covered >= 1)
    }

    @Test func aCompletedRunClearsTheCoveredPlaceholdersOnly() async throws {
        let store = try await seeded()
        _ = try await FallbackTimeline(database: store, language: .zhHans, timeZone: Fixture.utc).fill(from: Fixture.base, to: Fixture.at(60))
        let executor = ScriptedExecutor(principalName: "tester") { round, _ in
            if round == 0 {
                return .calls([.init("get_perception_overview", argumentsJSON: Fixture.json(["from": Fixture.time(0), "to": Fixture.time(60)]))])
            }
            guard round == 1 else { return .finish("写了一条活动。") }
            return .calls([.init("upsert_activity", argumentsJSON: Fixture.json([
                "start": Fixture.time(0), "end": Fixture.time(20), "title": "编写数据迁移方案", "privacy_level": 1,
                "evidence": ["o:obs-3"],
            ]))])
        }
        let task = MemoryGenerationTask(database: store, executor: executor, language: .zhHans, timeZone: Fixture.utc)
        let outcome = try await task.run(GenerationRun(mode: .incremental, start: Fixture.base, end: Fixture.at(60)))
        #expect(outcome.result.status == .completed)
        let after = try await activities(store)
        #expect(!after.contains { $0.origin == FallbackTimeline.overviewOrigin })
        // Agent 没有描述的空闲时段保留占位。
        #expect(after.contains { $0.origin == FallbackTimeline.idleOrigin })
        #expect(after.contains { $0.title == "编写数据迁移方案" })
    }

    /// 没有跑过兜底时间线时，Agent 正常完成的运行也会把空闲与隐私暂停的时段写下（规则活动，不调用模型），但不写活动段的占位。
    @Test func aCompletedRunWritesIdleAndPrivacyGapsByRule() async throws {
        let store = try await seeded()
        let executor = ScriptedExecutor(principalName: "tester") { round, _ in
            round == 0
                ? .calls([.init("get_perception_overview", argumentsJSON: Fixture.json(["from": Fixture.time(0), "to": Fixture.time(60)]))])
                : .finish("没有写活动。")
        }
        let task = MemoryGenerationTask(database: store, executor: executor, language: .zhHans, timeZone: Fixture.utc)
        let outcome = try await task.run(GenerationRun(mode: .incremental, start: Fixture.base, end: Fixture.at(60)))
        #expect(outcome.result.status == .completed)
        let after = try await activities(store)
        #expect(after.contains { $0.origin == FallbackTimeline.idleOrigin && $0.category == ActivityCategory.idle.rawValue })
        #expect(after.contains { $0.origin == FallbackTimeline.privacyOrigin })
        #expect(!after.contains { $0.origin == FallbackTimeline.overviewOrigin })
        // 重跑同一段不重复写。
        _ = try await task.run(GenerationRun(mode: .incremental, start: Fixture.base, end: Fixture.at(60)))
        #expect(try await activities(store).count == after.count)
    }

    /// 暂停按原因命名；一次次增量运行接续写下的暂停并成一条，而不是每 20 分钟一条（2026-11-30）。
    @Test func consecutivePausedSlicesMergeIntoOneEntry() async throws {
        let store = try AmaiDatabase.inMemory()
        for minute in stride(from: 0.0, through: 40, by: 1) {
            _ = try await store.write(CaptureWrite(
                id: "pause-\(minute)", wallTime: Fixture.at(minute), monoTime: UInt64(minute * 60 * 1e9) + 1,
                triggerKind: "timer", skipReason: "userPaused", origin: "test"
            ))
        }
        let timeline = FallbackTimeline(database: store, language: .zhHans, timeZone: Fixture.utc)
        _ = try await timeline.fill(from: Fixture.base, to: Fixture.at(20.5), origins: FallbackTimeline.ruleOrigins)
        _ = try await timeline.fill(from: Fixture.at(20.5), to: Fixture.at(40.5), origins: FallbackTimeline.ruleOrigins)
        let written = try await activities(store)
        #expect(written.count == 1)
        let paused = try #require(written.first)
        #expect(paused.title == "已暂停记录")
        #expect(paused.start == Fixture.base)
        #expect(paused.end >= Fixture.at(40))
    }

    /// 空闲占位让给正式活动：重叠的部分切掉，不再与活动重叠几分钟。
    @Test func idlePlaceholdersAreTrimmedAroundFormalActivities() async throws {
        let store = try await seeded()
        _ = try await store.upsertActivity(
            ActivityWrite(day: MemoryWriter.day(of: Fixture.at(25), in: Fixture.utc), start: Fixture.at(25), end: Fixture.at(34),
                          title: "看视频", summary: "", category: "other", privacy: .inherited(floor: .none)),
            by: .user
        )
        _ = try await FallbackTimeline(database: store, language: .zhHans, timeZone: Fixture.utc)
            .fill(from: Fixture.base, to: Fixture.at(60), origins: FallbackTimeline.ruleOrigins)
        let idle = try await activities(store).filter { $0.origin == FallbackTimeline.idleOrigin }
        #expect(!idle.isEmpty)
        #expect(idle.allSatisfy { $0.start >= Fixture.at(34) })
    }

    @Test func aUserEditedPlaceholderBelongsToTheUser() async throws {
        let store = try await seeded()
        _ = try await FallbackTimeline(database: store, language: .zhHans, timeZone: Fixture.utc).fill(from: Fixture.base, to: Fixture.at(60))
        let placeholder = try #require(try await activities(store).first { $0.origin == FallbackTimeline.overviewOrigin })
        _ = try await store.upsertActivity(
            ActivityWrite(id: placeholder.id, day: placeholder.day, start: placeholder.start, end: placeholder.end, title: "写论文的迁移章节",
                          summary: "", category: "work", privacy: .inherited(floor: .none)),
            by: .user
        )
        let edited = try #require(try await store.activity(id: placeholder.id, as: .owner))
        #expect(!FallbackTimeline.isPlaceholder(edited))
        // 再跑兜底时间线：用户改过的不删，也不在同一段再写一条占位。
        let refill = try await FallbackTimeline(database: store, language: .zhHans, timeZone: Fixture.utc).fill(from: Fixture.base, to: Fixture.at(60))
        #expect(refill.removed == 0)
        #expect(try await store.activity(id: placeholder.id, as: .owner)?.title == "写论文的迁移章节")
    }
}
