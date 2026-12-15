import AmaiCore
import AmaiPerception
import AmaiStore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiBridge
@testable import AmaiSealing

/// 省电或助手占用期间不放弃已采集的感知数据（2026-11-27 用户决定）：文字识别推迟到事后，从旧原始缓冲补做；
/// 辅助功能照常读取（读不到的那一刻事后补不回来）。整条路径：真的采集器、旧原始缓冲（视频分段）、Bridge 与主数据库。
///
/// 逐个运行：理由同 `WindowCapturePipelineTests`（每个用例都真的编码视频分段）。
@Suite("Deferred recognition", .serialized)
struct DeferredRecognitionTests {
    static func search(_ store: AmaiDatabase, _ keywords: String, as principal: AccessPrincipal = .owner) async throws -> [ObservationHit] {
        try await WindowCapturePipelineTests.search(store, keywords, as: principal)
    }

    static func occurrences(_ store: AmaiDatabase, _ keywords: String) async throws -> Int {
        try await search(store, keywords).reduce(0) { $0 + $1.count }
    }

    // MARK: - 不能识别时照常入库，之后补上

    @Test("when recognition is not allowed the windows are stored as waiting, with their accessibility content; later they get their text")
    func storedNowRecognizedLater() async throws {
        let allowed = Harness.Gate()
        allowed.set(false)
        let p = try WindowPipeline(shouldRecognize: { allowed.isOpen })
        defer { p.cleanup() }
        let outline = CGRect(x: 60, y: 160, width: 240, height: 40)
        p.accessibility.setNodes([axText("Sidebar outline symbols", outline)], window: 1)
        await p.tick()

        // 没有识别，但辅助功能照常读了（shouldRecognize 只管文字识别）。
        #expect(p.recognizer.calls == 0)
        #expect(p.accessibility.reads.contains(1))
        let surface = try #require(await p.surface(window: 1))
        guard case .deferred(let deferred) = surface.text else {
            Issue.record("expected a deferred recognition, got \(surface.text)")
            return
        }
        // 指向同一批里整屏的面在旧缓冲里的位置；范围是编辑器在整屏上的那一块。
        let display = try #require(await p.sink.batches.last?.surfaces.first { $0.scope == .display })
        #expect(deferred.reason == "deferred" && deferred.rawRef == display.rawRef && deferred.sameAs == nil)
        #expect(deferred.region == OCRBox(x: 0, y: 0, width: 0.6, height: 1) && deferred.visibleParts.isEmpty)
        #expect(deferred.coverage == Scene.editor.frame)

        let editor = try #require(try await p.observations(window: 1).first)
        #expect(editor.ocrState == "deferred" && editor.blocks.isEmpty)
        #expect(editor.axState == "fresh" && editor.axBlocks.map(\.text) == ["Sidebar outline symbols"])
        #expect(editor.appName == "Editor" && editor.windowTitle == "main.swift" && editor.frame == Scene.editor.frame)
        #expect(try await Self.search(p.store, "Sidebar outline").count == 1)
        var stats = try await p.store.statistics()
        #expect(stats.deferredObservations == 2 && stats.deferredRecognitions == 2)
        #expect(await p.capturer.windowCaptureStats().ocrDeferred == 2)

        // 还不允许做重活：事后识别也不动。
        await p.closeSegments()
        let recognizer = p.deferredRecognizer(shouldRun: { allowed.isOpen })
        let waiting = await recognizer.runOnce()
        #expect(waiting.deferred && waiting.recognized == 0 && p.recognizer.calls == 0)

        // 允许之后：从旧缓冲里那一帧补上，坐标相对窗口的完整范围。
        allowed.set(true)
        let report = await recognizer.runOnce()
        #expect(report.recognized == 2 && report.completed == 2 && report.expired == 0)
        let filled = try #require(try await p.observations(window: 1).first)
        #expect(filled.ocrState == "fresh" && filled.text == "func captureFrame\nlet inventory = build()")
        let box = try #require(filled.blocks.first?.box)
        #expect(abs(box.x - 0.1) < 0.01 && abs(box.y - 0.1) < 0.01 && abs(box.width - 0.6) < 0.01)
        #expect(try await p.observations(window: 2).first?.text == "Reading list\n量子计算入门")
        #expect(try await Self.search(p.store, "inventory").count == 1)
        // 辅助功能的内容没有被动过。
        #expect(filled.axBlocks.map(\.text) == ["Sidebar outline symbols"])
        stats = try await p.store.statistics()
        #expect(stats.deferredObservations == 0)
        #expect(await p.bridge.statistics.deferredCompleted == 2)
    }

    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"
    static let sensitiveScreen = "export ANTHROPIC_API_KEY=\(secret)\n密码：hunter2\nDeploy checklist walrus"

    @Test("text recognized later goes through exactly the same redaction and L4 check as text recognized live")
    func samePrivacyPath() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let allowed = Harness.Gate()
        allowed.set(false)
        let later = try WindowPipeline(store: try AmaiDatabase(directory: directory), readsAccessibility: false, shouldRecognize: { allowed.isOpen })
        defer { later.cleanup() }
        later.recognizer.setText(Self.sensitiveScreen, shade: 60)
        await later.tick()
        #expect(try await later.observations(window: 1).first?.ocrState == "deferred")
        await later.closeSegments()
        allowed.set(true)
        #expect(await later.deferredRecognizer().runOnce().recognized == 2)

        // 同样的画面实时识别一次，作对照。
        let live = try WindowPipeline(readsAccessibility: false)
        defer { live.cleanup() }
        live.recognizer.setText(Self.sensitiveScreen, shade: 60)
        await live.tick()

        let deferredId = try #require(await later.surface(window: 1)).id.uuidString
        let liveId = try #require(await live.surface(window: 1)).id.uuidString
        let deferred = try #require(try await later.store.observation(id: deferredId, as: .owner))
        let reference = try #require(try await live.store.observation(id: liveId, as: .owner))
        #expect(deferred.ocrState == "fresh")
        try #require(deferred.blocks.count == 3 && reference.blocks.count == 3)
        // 文字、等级与由来逐块相同（坐标来自不同分辨率的画面，不比）。
        #expect(deferred.blocks.map(\.text) == reference.blocks.map(\.text))
        #expect(deferred.blocks.map(\.privacyLevel) == reference.blocks.map(\.privacyLevel))
        #expect(deferred.blocks.map(\.privacyBasis) == reference.blocks.map(\.privacyBasis))
        #expect(deferred.redactionCount == reference.redactionCount && deferred.redactionCount >= 1)
        #expect(deferred.blocks[0].text.contains(SecretRedactor.placeholder) && !deferred.blocks[0].text.contains("AbCdEf"))
        #expect(deferred.blocks[0].privacyLevel == .cloudProhibited && deferred.blocks[1].privacyLevel == .cloudProhibited)
        #expect(deferred.blocks[2].privacyLevel == nil)
        // 凭据不在任何数据库文件里；L4 的块对引擎不可见。
        #expect(try !filesContain(Self.secret, in: directory))
        #expect(try !filesContain("abcdefghijklmnopqrstuvwxyz0123456789abcd", in: directory))
        let engine = AccessPrincipal.onDevice("memory")
        #expect(try await Self.search(later.store, "hunter2", as: engine).isEmpty)
        #expect(try await Self.search(later.store, "hunter2").count == 1)
        #expect(try await Self.search(later.store, "walrus", as: engine).count == 1)
        #expect(await later.bridge.statistics.redactions >= 1)
    }

    @Test("consecutive batches with the same picture are recognized once; every one of them gets the text")
    func samePictureOnce() async throws {
        let allowed = Harness.Gate()
        allowed.set(false)
        let p = try WindowPipeline(readsAccessibility: false, shouldRecognize: { allowed.isOpen })
        defer { p.cleanup() }
        for _ in 0..<3 { await p.tick() }
        // 编辑器换了画面：另起一个。
        p.stage.setShade(80, window: 1)
        await p.tick()

        let editor = try await p.observations(window: 1)
        #expect(editor.map(\.ocrState) == ["deferred", "deferred", "deferred", "deferred"])
        let surfaces = await p.sink.batches.compactMap { batch -> DeferredRecognition? in
            guard case .deferred(let deferred) = batch.surfaces.first(where: { $0.windowId == 1 })?.text else { return nil }
            return deferred
        }
        let first = try #require(await p.sink.batches.first?.surfaces.first { $0.windowId == 1 })
        #expect(surfaces.map(\.sameAs) == [nil, first.id, first.id, nil])
        var stats = try await p.store.statistics()
        // 编辑器两张画面 + 阅读器一张。
        #expect(stats.deferredObservations == 8 && stats.deferredRecognitions == 3)
        #expect(await p.capturer.windowCaptureStats().ocrDeferredShared == 5)

        await p.closeSegments()
        allowed.set(true)
        let report = await p.deferredRecognizer().runOnce()
        #expect(report.recognized == 3 && report.completed == 8)
        #expect(p.recognizer.calls == 3)
        #expect(try await p.observations(window: 1).map(\.text) == [
            "func captureFrame\nlet inventory = build()", "func captureFrame\nlet inventory = build()",
            "func captureFrame\nlet inventory = build()", "func captureFrame\nlet inventory = rebuilt()",
        ])
        #expect(try await p.observations(window: 2).allSatisfy { $0.text == "Reading list\n量子计算入门" && $0.ocrState == "fresh" })
        stats = try await p.store.statistics()
        #expect(stats.deferredObservations == 0)
    }

    @Test("an overlapped window is recognized with the part covered by another window blacked out")
    func overlappedWindow() async throws {
        // 阅读器盖住了编辑器的大部分：编辑器的可见区域是一条竖边加一条横边，外接矩形就是整个编辑器。
        // 不涂黑的话，裁出的图里阅读器的色调占多数，认出来的会是阅读器的文字。
        var reader = Scene.reader
        reader.frame = CGRect(x: 100, y: 0, width: 900, height: 700)
        let allowed = Harness.Gate()
        allowed.set(false)
        let p = try WindowPipeline(windows: [reader, Scene.editor], readsAccessibility: false, shouldRecognize: { allowed.isOpen })
        defer { p.cleanup() }
        await p.tick()
        guard case .deferred(let deferred) = try #require(await p.surface(window: 1)).text else {
            Issue.record("expected a deferred recognition")
            return
        }
        #expect(deferred.visibleParts.count >= 2 && deferred.coverage == Scene.editor.frame)
        await p.closeSegments()
        allowed.set(true)
        await p.deferredRecognizer().runOnce()
        // 识别器按画面里最多的色调给文字：编辑器的图里阅读器的色调被涂黑，认出的是编辑器自己的文字。
        #expect(try await p.observations(window: 1).first?.text == "func captureFrame\nlet inventory = build()")
    }

    // MARK: - 做不成时如实记录

    /// 包一层读取器：可以让某些帧过期或还在写入。
    final class FrameGate: PerceptionReading, @unchecked Sendable {
        private let base: any PerceptionReading
        private let lock = NSLock()
        private var forced: FrameAvailability?
        private var _requests = 0
        init(base: any PerceptionReading) { self.base = base }
        var requests: Int { lock.withLock { _requests } }
        func force(_ value: FrameAvailability?) { lock.withLock { forced = value } }
        func events(after: Date, until: Date) async throws -> [PerceptionEvent] { try await base.events(after: after, until: until) }
        func frame(payloadRef: String, frameIndex: Int, maxHeight: Int) async -> FrameAvailability {
            let forced = lock.withLock { () -> FrameAvailability? in
                _requests += 1
                return self.forced
            }
            if let forced { return forced }
            return await base.frame(payloadRef: payloadRef, frameIndex: frameIndex, maxHeight: maxHeight)
        }
    }

    @Test("a frame that has left the legacy buffer is recorded as failed:frame-expired, not invented")
    func frameExpired() async throws {
        let p = try WindowPipeline(readsAccessibility: false, shouldRecognize: { false })
        defer { p.cleanup() }
        await p.tick()
        await p.tick()
        await p.closeSegments()
        // 旧缓冲里的分段已被清理（保留期到了，或被删除）。
        let segments = try #require(FileManager.default.enumerator(at: p.root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "mp4" }
        #expect(!segments.isEmpty)
        for segment in segments { try FileManager.default.removeItem(at: segment) }
        let recognizer = p.deferredRecognizer(reader: p.spoolReader)
        let report = await recognizer.runOnce()
        #expect(report.expired == 2 && report.recognized == 0 && report.completed == 4)
        #expect(p.recognizer.calls == 0)
        for id in [UInt32(1), 2] {
            #expect(try await p.observations(window: id).allSatisfy { $0.ocrState == "failed:frame-expired" && $0.blocks.isEmpty })
        }
        #expect(await recognizer.totals.expired == 2)
        #expect(try await p.store.statistics().deferredObservations == 0)
    }

    @Test("a frame whose segment is still being written is looked at again later, without counting as a failure")
    func framePending() async throws {
        let p = try WindowPipeline(readsAccessibility: false, shouldRecognize: { false })
        defer { p.cleanup() }
        await p.tick()
        // 分段还没收尾。读真的旧缓冲。
        let recognizer = p.deferredRecognizer(reader: p.spoolReader)
        var report = await recognizer.runOnce()
        #expect(report.pendingFrames == 2 && report.completed == 0)
        // 等待期内不再去看。
        report = await recognizer.runOnce()
        #expect(report.pendingFrames == 0)
        await p.closeSegments()
        p.clock.advance(30)
        report = await recognizer.runOnce()
        #expect(report.recognized == 2)
        #expect(try await p.store.pendingDeferredRecognitions(now: p.clock.now()).isEmpty)
        // 从真的视频分段解码、裁出的是两个窗口各自的范围（旧缓冲的分辨率）。
        #expect(Set(p.recognizer.sizes) == [CGSize(width: 600, height: 800), CGSize(width: 400, height: 800)])
    }

    @Test("a failing recognition is retried and then recorded as failed; a timed-out one blocks new work until it ends")
    func failuresAndTimeouts() async throws {
        let p = try WindowPipeline(windows: [Scene.editor], readsAccessibility: false, shouldRecognize: { false })
        defer { p.cleanup() }
        await p.tick()
        await p.closeSegments()
        p.recognizer.setFailing(true)
        let recognizer = p.deferredRecognizer(configure: { $0.maxAttempts = 2; $0.retryDelay = 60 })
        var report = await recognizer.runOnce()
        #expect(report.retrying == 1 && report.failed == 0)
        #expect(try await p.store.pendingDeferredRecognitions(now: p.clock.now()).isEmpty)
        p.clock.advance(61)
        report = await recognizer.runOnce()
        #expect(report.failed == 1 && report.completed == 1)
        #expect(try await p.observations(window: 1).first?.ocrState == "failed:recognition")

        // 超时：识别停住不返回。
        let q = try WindowPipeline(windows: [Scene.editor], readsAccessibility: false, shouldRecognize: { false })
        defer { q.cleanup() }
        await q.tick()
        await q.closeSegments()
        q.recognizer.block()
        let slow = q.deferredRecognizer(configure: { $0.recognitionTimeout = 0.2 })
        report = await slow.runOnce()
        #expect(report.retrying == 1)
        // 超时的那次还在跑：不开始新的识别。
        q.clock.advance(61)
        report = await slow.runOnce()
        #expect(report.deferred && report.recognized == 0)
        #expect(q.recognizer.calls == 1)
        q.recognizer.release()
        await waitUntil { await slow.runOnce().recognized == 1 }
        #expect(try await q.observations(window: 1).first?.ocrState == "fresh")
    }

    // MARK: - 删除与控制操作

    @Test("after the user erases a time range neither the waiting records nor a recognition finishing later bring the data back")
    func eraseDuringAndBefore() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let p = try WindowPipeline(
            windows: [Scene.editor], store: try AmaiDatabase(directory: directory), readsAccessibility: false, shouldRecognize: { false }
        )
        defer { p.cleanup() }
        p.recognizer.setText("erased pangolin line", shade: 60)
        await p.tick()
        let erasedAt = p.clock.now()
        // 之后同一张画面又采了一次：指向被删的那一条。
        await p.tick(after: 30)
        await p.closeSegments()

        // 识别进行到一半时用户删除了第一次所在的时间段。
        p.recognizer.block()
        let recognizer = p.deferredRecognizer()
        let run = Task { await recognizer.runOnce() }
        await waitUntil { p.recognizer.waiting == 1 }
        try await p.store.erase(from: erasedAt.addingTimeInterval(-1), to: erasedAt.addingTimeInterval(1), now: p.clock.now())
        p.recognizer.release()
        let report = await run.value
        #expect(report.recognized == 1 && report.completed == 1 && report.gone == 1)
        let observations = try await p.observations(window: 1)
        // 被删的那一条不复活；后一条照常填上。
        #expect(observations.count == 1 && observations.first?.ocrState == "fresh")
        #expect(try await Self.occurrences(p.store, "pangolin") == 1)
        #expect(try await p.store.statistics().captures == 1)

        // 删除之后才开始的识别：被删的那一段根本不在队列里。
        let q = try WindowPipeline(windows: [Scene.editor], readsAccessibility: false, shouldRecognize: { false })
        defer { q.cleanup() }
        await q.tick()
        let first = q.clock.now()
        await q.tick(after: 30)
        await q.closeSegments()
        try await q.store.erase(from: first.addingTimeInterval(-1), to: first.addingTimeInterval(1), now: q.clock.now())
        // 后一条指向的那条被删了：它改为自己排队、读自己的那一帧。
        let tasks = try await q.store.pendingDeferredRecognitions(now: q.clock.now())
        #expect(tasks.count == 1 && tasks.first?.targets.count == 1)
        let outcome = await q.deferredRecognizer().runOnce()
        #expect(outcome.recognized == 1 && outcome.completed == 1 && outcome.gone == 0)
        #expect(try await Self.occurrences(q.store, "inventory") == 1)
    }

    @Test("stopping the recognizer mid-recognition writes nothing; the record keeps waiting and is done later")
    func stopMidRecognition() async throws {
        let p = try WindowPipeline(windows: [Scene.editor], readsAccessibility: false, shouldRecognize: { false })
        defer { p.cleanup() }
        await p.tick()
        await p.closeSegments()
        p.recognizer.block()
        let recognizer = p.deferredRecognizer(configure: { $0.interval = 3600 })
        await recognizer.start()
        await waitUntil { p.recognizer.waiting == 1 }
        await recognizer.stop()
        p.recognizer.release()
        // 被取消的那次不写入，也不计入失败次数。
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await p.observations(window: 1).first?.ocrState == "deferred")
        let task = try #require(try await p.store.pendingDeferredRecognitions(now: p.clock.now()).first)
        #expect(task.attempts == 0)
        let report = await recognizer.runOnce()
        #expect(report.recognized == 1)
        #expect(try await p.observations(window: 1).first?.ocrState == "fresh")
    }

    @Test("pausing capture discards only what is still in memory; waiting records are recognized later all the same")
    func pauseKeepsStoredRecords() async throws {
        let allowed = Harness.Gate()
        allowed.set(false)
        let p = try WindowPipeline(readsAccessibility: false, shouldRecognize: { allowed.isOpen })
        defer { p.cleanup() }
        await p.tick()
        // 一批停在队列里时暂停：这一批在内存里，丢弃（既有行为）。
        p.recognizer.block()
        allowed.set(true)
        p.stage.setShade(80, window: 1)
        await p.capture()
        await waitUntil { p.recognizer.waiting == 1 }
        await p.capturer.setUserPaused(true)
        p.recognizer.release()
        await p.capturer.flushBatches()
        #expect(try await p.store.statistics().captures == 1)
        // 已经入库、等待中的那一批照常补上。
        await p.closeSegments()
        let report = await p.deferredRecognizer().runOnce()
        #expect(report.recognized == 2)
        #expect(try await p.observations(window: 1).map(\.ocrState) == ["fresh"])
    }

    @Test("windows excluded by the rules in force now are not recognized afterwards")
    func ruleChange() async throws {
        let p = try WindowPipeline(readsAccessibility: false, shouldRecognize: { false })
        defer { p.cleanup() }
        await p.tick()
        await p.closeSegments()
        // 之后用户把阅读器加进了排除列表。
        let report = await p.deferredRecognizer(isExcluded: { $0.bundleId == "com.example.reader" }).runOnce()
        #expect(report.excluded == 1 && report.recognized == 1)
        #expect(p.recognizer.calls == 1)
        #expect(try await p.observations(window: 2).first?.ocrState == "skipped:excluded")
        #expect(try await p.observations(window: 2).first?.blocks.isEmpty == true)
        #expect(try await Self.search(p.store, "量子计算").isEmpty)
        #expect(try await p.observations(window: 1).first?.ocrState == "fresh")
    }

    @Test("a control operation in the capturer drops what is pending in memory but does not reuse stale deferral links")
    func controlResetsDeferralLinks() async throws {
        let p = try WindowPipeline(readsAccessibility: false, shouldRecognize: { false })
        defer { p.cleanup() }
        await p.tick()
        await p.capturer.updateWindowPrivacy(WindowPrivacyPolicy(excludedBundleIds: []))
        await p.tick()
        // 控制操作之后的第一批不指向之前的那一条：自己排队。
        guard case .deferred(let deferred) = try #require(await p.surface(window: 1)).text else {
            Issue.record("expected a deferred recognition")
            return
        }
        #expect(deferred.sameAs == nil)
    }

    // MARK: - 辅助功能

    @Test("the focused window of a slow app is read at most every few seconds; background windows keep their tier")
    func focusedWindowInterval() async throws {
        let p = try WindowPipeline(readsAccessibility: true)
        defer { p.cleanup() }
        // 两个应用都要 200 ms 才读完一次：按分档在 15 秒一档。
        p.accessibility.setNodes([axText("editor tree", CGRect(x: 0, y: 0, width: 50, height: 20))], window: 1, elapsedMs: 200)
        p.accessibility.setNodes([axText("reader tree", CGRect(x: 600, y: 0, width: 50, height: 20))], window: 2, elapsedMs: 200)
        await p.tick()
        #expect(p.accessibility.reads(of: 1) == 1 && p.accessibility.reads(of: 2) == 1)
        // 两个窗口的画面每两秒都在变（每次都是没出现过的画面：回到旧画面时会沿用那时读到的树）。
        for step in 1...5 {
            p.stage.setShade(60 + 15 * step, window: 1)
            p.stage.setShade(160 + 15 * step, window: 2)
            await p.tick(after: 2)
        }
        // 焦点窗口：每 3 秒以上读一次（2 秒时不读，4 秒、8 秒时读）；后台窗口：15 秒内不再读。
        #expect(p.accessibility.reads(of: 1) == 3)
        #expect(p.accessibility.reads(of: 2) == 1)
        let states = try await p.observations(window: 1).map(\.axState)
        #expect(states == ["fresh", "skipped:budget", "fresh", "skipped:budget", "fresh", "skipped:budget"])
    }

    @Test("accessibility is read as usual while recognition is not allowed")
    func accessibilityUnaffectedByDeferral() async throws {
        let allowed = Harness.Gate()
        allowed.set(false)
        let p = try WindowPipeline(shouldRecognize: { allowed.isOpen })
        defer { p.cleanup() }
        let field = CGRect(x: 150, y: 400, width: 300, height: 40)
        p.accessibility.setNodes([axText("tree one", CGRect(x: 0, y: 0, width: 50, height: 20))], window: 1, secure: [field])
        p.accessibility.setNodes([axText("tree two", CGRect(x: 600, y: 0, width: 50, height: 20))], window: 2)
        await p.tick()
        #expect(p.recognizer.calls == 0)
        #expect(Set(p.accessibility.reads) == [1, 2])
        // 密码框的位置照常随批次传递：之后的图像遮挡不会因为推迟识别而变成"不知道"。
        #expect(await p.surface(window: 1)?.secureFieldFrames == [field])
        let stats = await p.capturer.windowCaptureStats()
        #expect(stats.axFresh == 2 && stats.ocrDeferred == 2)
        // 有事件时照常重读。
        p.accessibility.setNodes([axText("tree one changed", CGRect(x: 0, y: 0, width: 50, height: 20))], window: 1)
        await p.tick(.click, pointer: [CGPoint(x: 100, y: 100)])
        #expect(p.accessibility.reads(of: 1) == 2)
        #expect(try await Self.search(p.store, "changed").count == 1)
    }
}

/// 事后识别的几何：整屏图像上的范围 ↔ 全局坐标 ↔ 窗口内坐标。
@Suite("Deferred recognition geometry")
struct DeferredGeometryTests {
    @Test("a window partly off the screen: the region covers the visible part; recognized boxes land relative to the full window")
    func partlyOffscreen() throws {
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let frame = CGRect(x: -200, y: 100, width: 600, height: 400)
        let coverage = CGRect(x: 0, y: 100, width: 400, height: 400)
        let deferred = try #require(DeferredRecognition.locate(
            reason: "deferred", rawRef: "2026-10-19/seg.mp4#4", coverage: coverage, visibleRegion: [coverage], display: display
        ))
        #expect(deferred.region == OCRBox(x: 0, y: 0.125, width: 0.4, height: 0.5) && deferred.visibleParts.isEmpty)
        // 不在这块显示器上：无从定位。
        #expect(DeferredRecognition.locate(
            reason: "deferred", rawRef: "x#1", coverage: CGRect(x: 1200, y: 0, width: 10, height: 10), visibleRegion: [], display: display
        ) == nil)

        let task = DeferredRecognitionTask(
            observationId: "o", wallTime: Date(), reason: "deferred", rawRef: deferred.rawRef, region: deferred.region,
            visibleParts: [], coverage: coverage, frame: frame, attempts: 0, targets: []
        )
        // 裁出的就是 region 本身：裁出图像里 (0.5, 0.5) 处 → 全局 (200, 300) → 窗口内 (400/600, 200/400)。
        let box = DeferredRecognizer.windowBox(OCRBox(x: 0.5, y: 0.5, width: 0.25, height: 0.1), crop: deferred.region, task: task)
        #expect(abs(box.x - 400.0 / 600) < 1e-9 && abs(box.y - 0.5) < 1e-9)
        #expect(abs(box.width - 100.0 / 600) < 1e-9 && abs(box.height - 0.1) < 1e-9)
    }

    @Test("cropping works at the legacy buffer's resolution and reports the region actually cut")
    func cropAtLowResolution() throws {
        let context = try #require(CGContext(
            data: nil, width: 1350, height: 1080, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1350, height: 1080))
        let image = try #require(context.makeImage())
        let crop = try #require(DeferredRecognizer.crop(
            image, region: OCRBox(x: 0.1, y: 0.2, width: 0.333, height: 0.5),
            visibleParts: [OCRBox(x: 0, y: 0, width: 1, height: 0.5), OCRBox(x: 0, y: 0.5, width: 0.5, height: 0.5)], quality: 0.9
        ))
        let decoded = try #require(Pixels.decode(jpeg: crop.jpeg))
        // 按像素向外取整：135…585 × 216…756。
        #expect(decoded.width == 450 && decoded.height == 540)
        #expect(abs(crop.region.x - 135.0 / 1350) < 1e-9 && abs(crop.region.width - 450.0 / 1350) < 1e-9)
        // 不属于这个窗口的右下角涂黑，其余保留。
        #expect(Pixels.range(decoded, in: CGRect(x: 0.6, y: 0.6, width: 0.3, height: 0.3)).max < 10)
        #expect(Pixels.range(decoded, in: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)).min > 100)
        // 太小的范围不识别。
        #expect(DeferredRecognizer.crop(image, region: OCRBox(x: 0.5, y: 0.5, width: 0.001, height: 0.001), visibleParts: [], quality: 0.9) == nil)
    }

    @Test("positions in the legacy buffer parse; malformed ones do not")
    func rawRefs() {
        #expect(DeferredRecognizer.parse(rawRef: "2026-10-19/seg_d1.mp4#12")! == ("2026-10-19/seg_d1.mp4", 12))
        #expect(DeferredRecognizer.parse(rawRef: "seg.mp4") == nil)
        #expect(DeferredRecognizer.parse(rawRef: "#3") == nil)
        #expect(DeferredRecognizer.parse(rawRef: "seg#x") == nil)
    }
}
