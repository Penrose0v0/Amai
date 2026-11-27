import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 事后识别的存储层：待识别的记录、指向同一张画面的更早一条、补上文字、墓碑与删除。
@Suite struct DeferredRecognitionStoreTests {
    static let frame = CGRect(x: 0, y: 0, width: 600, height: 800)

    /// 一次窗口级采集：一个窗口，文字待事后识别（`sameAs` 指向更早的一条）。
    static func deferredCapture(
        _ t: TimeInterval, sameAs: String? = nil, title: String = "main.swift", rawRef: String = "2026-10-19/seg_d1.mp4#3"
    ) -> CaptureWrite {
        CaptureWrite(
            id: "c-\(t)", wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, triggerKind: "click", origin: "batch",
            observations: [ObservationWrite(
                id: "o-\(t)", scope: "window", displayId: 1, windowId: 7,
                context: ContextWrite(appName: "Editor", bundleId: "com.example.editor", windowTitle: title, cloudCheck: "test"),
                isFocused: true, ocrState: "deferred", redactionVersion: 2, frame: frame,
                axBlocks: [BlockWrite(kind: "ax_node", text: "Sidebar outline \(t)", cloudCheck: "test")], axState: "fresh",
                deferred: DeferredOCRWrite(
                    reason: "deferred", rawRef: rawRef, region: OCRBox(x: 0, y: 0, width: 0.6, height: 1),
                    visibleParts: [OCRBox(x: 0, y: 0, width: 1, height: 0.5)], coverage: frame, sameAs: sameAs
                )
            )]
        )
    }

    static func text(_ id: String, _ line: String, state: String = "fresh") -> DeferredTextWrite {
        DeferredTextWrite(
            observationId: id, ocrState: state,
            blocks: [BlockWrite(text: line, box: OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.04), confidence: 0.9, cloudCheck: "test")]
        )
    }

    @Test func aDeferredObservationKeepsEverythingButTheTextAndQueuesOneRecognition() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(Self.deferredCapture(0))
        _ = try await store.write(Self.deferredCapture(2, sameAs: "o-0.0"))
        _ = try await store.write(Self.deferredCapture(4, sameAs: "o-2.0"))

        let detail = try #require(try await store.observation(id: "o-0.0", as: .owner))
        #expect(detail.ocrState == "deferred" && detail.blocks.isEmpty)
        #expect(detail.axBlocks.map(\.text) == ["Sidebar outline 0.0"] && detail.windowTitle == "main.swift" && detail.frame == Self.frame)
        let stats = try await store.statistics()
        #expect(stats.deferredObservations == 3 && stats.deferredRecognitions == 1)

        // 只有一个任务；指向"指向者"的那条被折叠到最早的一条上（链只有一层）。
        let tasks = try await store.pendingDeferredRecognitions(now: at(10))
        let task = try #require(tasks.first)
        #expect(tasks.count == 1)
        #expect(task.observationId == "o-0.0" && task.targets.map(\.observationId) == ["o-0.0", "o-2.0", "o-4.0"])
        #expect(task.rawRef == "2026-10-19/seg_d1.mp4#3" && task.region == OCRBox(x: 0, y: 0, width: 0.6, height: 1))
        #expect(task.visibleParts == [OCRBox(x: 0, y: 0, width: 1, height: 0.5)] && task.coverage == Self.frame && task.frame == Self.frame)
        #expect(task.targets.allSatisfy { $0.context.windowTitle == "main.swift" && $0.context.contentBelongsToApp })

        // 补上：三条都有了文字，等待结束。
        let outcome = try await store.completeDeferredRecognition(task.targets.map { Self.text($0.observationId, "let inventory = build()") })
        #expect(outcome.completed == 3 && outcome.gone == 0 && outcome.newBlocks == 1)
        for id in ["o-0.0", "o-2.0", "o-4.0"] {
            let filled = try #require(try await store.observation(id: id, as: .owner))
            #expect(filled.ocrState == "fresh" && filled.blocks.map(\.text) == ["let inventory = build()"])
        }
        #expect(try await search(store) { $0.keywords = "inventory" }.reduce(0) { $0 + $1.count } == 3)
        #expect(try await store.pendingDeferredRecognitions(now: at(10)).isEmpty)
        #expect(try await store.statistics().deferredObservations == 0)

        // 再填一次：已经不在等待中，不改写。
        let again = try await store.completeDeferredRecognition([Self.text("o-0.0", "something else")])
        #expect(again.completed == 0 && again.gone == 1)
        #expect(try await store.observation(id: "o-0.0", as: .owner)?.blocks.map(\.text) == ["let inventory = build()"])
    }

    @Test func pointingAtSomethingNoLongerWaitingQueuesItsOwnRecognition() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(Self.deferredCapture(0))
        _ = try await store.completeDeferredRecognition([Self.text("o-0.0", "done")])
        // 指向的那条已经识别完：这一条自己排队，读自己的那一帧。
        _ = try await store.write(Self.deferredCapture(2, sameAs: "o-0.0", rawRef: "seg#9"))
        // 指向不存在的感知数据（那一批没能入库）也一样。
        _ = try await store.write(Self.deferredCapture(4, sameAs: "never-written", rawRef: "seg#10"))
        let tasks = try await store.pendingDeferredRecognitions(now: at(10))
        #expect(tasks.map(\.observationId) == ["o-2.0", "o-4.0"] && tasks.map(\.rawRef) == ["seg#9", "seg#10"])
    }

    @Test func erasingTheEarlierObservationLetsTheLaterOnesQueueOnTheirOwnAndNothingComesBack() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(Self.deferredCapture(0, rawRef: "seg#1"))
        _ = try await store.write(Self.deferredCapture(100, sameAs: "o-0.0", rawRef: "seg#2"))
        let before = try #require(try await store.pendingDeferredRecognitions(now: at(200)).first)

        // 用户删除了第一条所在的时间段。
        try await store.erase(from: at(-1), to: at(1), now: at(300))
        // 后一条不再指向被删的那条：自己排队、读自己的那一帧。
        let after = try await store.pendingDeferredRecognitions(now: at(200))
        #expect(after.map(\.observationId) == ["o-100.0"] && after.first?.rawRef == "seg#2")

        // 删除之前取出的任务此时才完成：被删的那条不复活，后一条照常填上。
        let outcome = try await store.completeDeferredRecognition(before.targets.map { Self.text($0.observationId, "late result walrus") })
        #expect(outcome.completed == 1 && outcome.gone == 1)
        #expect(try await store.observation(id: "o-0.0", as: .owner) == nil)
        #expect(try await search(store) { $0.keywords = "walrus" }.map(\.id) == ["o-100.0"])
        #expect(try await store.statistics().captures == 1)
    }

    @Test func aTombstonedObservationIsNeverFilled() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(Self.deferredCapture(0))
        // 墓碑在，但行还在（模拟删除与补做交错的极端情况）：这里再挡一次。
        try await store.writer.write { db in
            try db.execute(
                sql: "INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)",
                arguments: [at(-1).timeIntervalSince1970, at(1).timeIntervalSince1970, at(5).timeIntervalSince1970]
            )
        }
        let outcome = try await store.completeDeferredRecognition([Self.text("o-0.0", "tombstoned text")])
        #expect(outcome.completed == 0 && outcome.gone == 1)
        #expect(try await store.observation(id: "o-0.0", as: .owner)?.blocks.isEmpty == true)
        #expect(try await store.pendingDeferredRecognitions(now: at(10)).isEmpty)
    }

    @Test func postponedTasksWaitAndFailuresAreRecordedAsSuch() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(Self.deferredCapture(0))
        try await store.postponeDeferredRecognition(observationId: "o-0.0", attempts: 1, retryAfter: at(60))
        #expect(try await store.pendingDeferredRecognitions(now: at(30)).isEmpty)
        let task = try #require(try await store.pendingDeferredRecognitions(now: at(60)).first)
        #expect(task.attempts == 1)
        let outcome = try await store.completeDeferredRecognition([DeferredTextWrite(observationId: "o-0.0", ocrState: "failed:frame-expired")])
        #expect(outcome.completed == 1)
        let detail = try #require(try await store.observation(id: "o-0.0", as: .owner))
        #expect(detail.ocrState == "failed:frame-expired" && detail.blocks.isEmpty && detail.axBlocks.count == 1)
    }

    @Test func retentionPurgeTakesTheQueueWithIt() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(Self.deferredCapture(0))
        _ = try await store.write(Self.deferredCapture(10, sameAs: "o-0.0"))
        try await store.purgeObservations(before: at(20))
        #expect(try await store.statistics().deferredObservations == 0)
        #expect(try await store.pendingDeferredRecognitions(now: at(30)).isEmpty)
    }

    @Test func aDeferredStateWithoutRecognitionInfoIsStoredAsSkipped() async throws {
        let store = try AmaiDatabase.inMemory()
        var write = Self.deferredCapture(0)
        write.observations[0].deferred = nil
        _ = try await store.write(write)
        #expect(try await store.observation(id: "o-0.0", as: .owner)?.ocrState == "skipped:deferred")
        #expect(try await store.statistics().deferredObservations == 0)
    }

    @Test func unclaimedBlocksAreStillStoredAsL4WhenFilledLater() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(Self.deferredCapture(0))
        _ = try await store.completeDeferredRecognition([DeferredTextWrite(
            observationId: "o-0.0", ocrState: "fresh", blocks: [BlockWrite(text: "no detector ran on this")]
        )])
        let owner = try #require(try await store.observation(id: "o-0.0", as: .owner))
        #expect(owner.blocks.first?.privacyLevel == .cloudProhibited)
        #expect(try await store.observation(id: "o-0.0", as: .onDevice("memory"))?.blocks.isEmpty == true)
    }
}
