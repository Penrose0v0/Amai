import AmaiCore
import AmaiPerception
import AmaiStore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiBridge

/// 窗口级采集的整条路径：触发 → 窗口清单 → 截图 → 涂黑 → 逐窗口识别与辅助功能 → 批次 → Bridge → 主数据库 → 检索。
///
/// 逐个运行：每个用例都真的把画面编码进视频分段（旧缓冲是真的）。几十个编码会话同时开着时，
/// 系统的硬件编码器会降低输出质量，连带让别的套件里对编码质量敏感的测试（`FrameStoreTests`）失败。
@Suite("Window capture pipeline", .serialized)
struct WindowCapturePipelineTests {
    static func search(_ store: AmaiDatabase, _ keywords: String, as principal: AccessPrincipal = .owner) async throws -> [ObservationHit] {
        var query = ObservationQuery()
        query.keywords = keywords
        query.limit = 100
        return try await store.searchObservations(query, as: principal)
    }

    // MARK: - 整条路径

    @Test("one trigger becomes one batch: a display surface and one surface per window, stored and searchable")
    func fullPath() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        let outline = CGRect(x: 60, y: 160, width: 240, height: 40)
        p.accessibility.setNodes([
            AXNode(role: "AXWindow", title: "main.swift", frame: Scene.editor.frame, depth: 0, childCount: 1),
            axText("Sidebar outline symbols", outline),
        ], window: 1)

        let outcome = await p.tick(.click, pointer: [CGPoint(x: 100, y: 100)])
        guard case .captured(let eventIds) = outcome else {
            Issue.record("expected captured, got \(outcome)")
            return
        }
        let batches = await p.sink.batches
        let batch = try #require(batches.first)
        #expect(batches.count == 1)
        #expect(batch.trigger.kind == .click && batch.skipReason == nil && batch.excludedWindowCount == 0)
        #expect(batch.displays == [CapturedDisplay(displayId: 1, bounds: Stage.display.bounds, pixelWidth: 1000, pixelHeight: 800)])
        #expect(batch.surfaces.map(\.scope) == [.display, .window, .window])

        // 整屏的面：不重复识别文字，带着前台应用与画面在旧缓冲里的位置；标识就是旧缓冲里那条事件的标识。
        let display = batch.surfaces[0]
        #expect(display.id == eventIds.first && display.text == .skipped("windows"))
        #expect(display.bundleId == "com.example.editor" && display.windowTitle == nil && display.accessibility == .skipped("none"))
        let event = try #require(try await p.spool.events(on: p.clock.now()).first { $0.id == display.id })
        #expect(event.metadata.trigger == "click" && event.payloadRef?.hasSuffix(".mp4") == true)
        #expect(display.rawRef == "\(try #require(event.payloadRef))#\(try #require(event.metadata.frameIndex))")

        // 窗口级的面：元数据、几何、文字（窗口内坐标）、辅助功能。
        let editor = try #require(await p.surface(window: 1))
        #expect(editor.appName == "Editor" && editor.bundleId == "com.example.editor" && editor.windowTitle == "main.swift")
        #expect(editor.isFocused && editor.displayId == 1)
        let geometry = try #require(editor.window)
        #expect(geometry.pid == 100 && geometry.frame == Scene.editor.frame && geometry.zOrder == 0 && geometry.layer == 0)
        #expect(geometry.visibleFraction == 1 && geometry.visibleRegion == [Scene.editor.frame])
        #expect(geometry.imageState == .changed && geometry.imageCoverage == Scene.editor.frame)
        guard case .fresh(let text) = editor.text else {
            Issue.record("expected fresh text, got \(editor.text)")
            return
        }
        #expect(text.lines.map(\.text) == ["func captureFrame", "let inventory = build()"])
        // 识别器给的是相对裁剪图的坐标；窗口完全可见时裁剪图就是整个窗口。
        let line = try #require(text.lines[0].box)
        #expect(abs(line.x - 0.1) < 1e-9 && abs(line.y - 0.1) < 1e-9 && abs(line.width - 0.6) < 1e-9 && abs(line.height - 0.04) < 1e-9)
        guard case .fresh(let tree) = editor.accessibility else {
            Issue.record("expected a fresh tree, got \(editor.accessibility)")
            return
        }
        #expect(tree.nodeCount == 2)
        let reader = try #require(await p.surface(window: 2))
        #expect(!reader.isFocused && reader.window?.zOrder == 1 && reader.accessibility == .unavailable("windowNotFound"))

        // 主数据库：三条感知数据属于同一次采集。
        let stored = try #require(try await p.store.observation(id: editor.id.uuidString, as: .owner))
        #expect(stored.captureId == batch.id.uuidString && stored.triggerKind == "click" && stored.scope == "window")
        #expect(stored.windowId == 1 && stored.windowTitle == "main.swift" && stored.isFocused)
        #expect(stored.frame == Scene.editor.frame && stored.zOrder == 0 && stored.layer == 0 && stored.visibleFraction == 1)
        #expect(stored.ocrState == "fresh" && stored.text == "func captureFrame\nlet inventory = build()")
        #expect(stored.blocks.allSatisfy { $0.kind == "ocr_line" && $0.privacyLevel == nil })
        #expect(stored.axState == "fresh" && stored.axBlocks.map(\.text) == ["main.swift", "Sidebar outline symbols"])
        #expect(stored.axBlocks.allSatisfy { $0.kind == "ax_node" })
        // 节点的坐标换成了相对窗口的归一化值。
        let node = try #require(stored.axBlocks.last?.box)
        #expect(abs(node.x - 0.1) < 1e-3 && abs(node.y - 0.2) < 1e-3 && abs(node.width - 0.4) < 1e-3 && abs(node.height - 0.05) < 1e-3)
        let storedDisplay = try #require(try await p.store.observation(id: display.id.uuidString, as: .owner))
        #expect(storedDisplay.captureId == batch.id.uuidString && storedDisplay.ocrState == "skipped:windows")
        #expect(storedDisplay.axState == "none" && storedDisplay.frame == nil && storedDisplay.rawRef == display.rawRef)
        let storedReader = try #require(try await p.store.observation(id: reader.id.uuidString, as: .owner))
        #expect(storedReader.captureId == batch.id.uuidString && storedReader.axState == "unavailable:windowNotFound")

        // 检索：识别出的文字与辅助功能的文字都能命中，各归各的窗口。
        let byText = try await Self.search(p.store, "captureFrame")
        #expect(byText.map(\.id) == [editor.id.uuidString] && byText.first?.windowTitle == "main.swift")
        let byTree = try await Self.search(p.store, "outline symbols")
        #expect(byTree.map(\.id) == [editor.id.uuidString])
        #expect(byTree.first?.excerpt.contains("Sidebar outline symbols") == true)
        #expect(try await Self.search(p.store, "量子计算").map(\.id) == [reader.id.uuidString])
        #expect(try await Self.search(p.store, "outline 量子计算").isEmpty)

        let stats = try await p.store.statistics()
        #expect(stats.captures == 1 && stats.observations == 3 && stats.observationsWithText == 2 && stats.observationsWithAX == 1)
        #expect(stats.axContents == 1 && stats.axBlocks == 2 && stats.blocks == 6)
    }

    @Test("all surfaces of one capture share a time-ordered batch id")
    func batchIdentity() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        await p.tick()
        p.stage.setShade(80, window: 1)
        await p.tick()
        let batches = await p.sink.batches
        #expect(batches.count == 2)
        for batch in batches {
            var captureIds = Set<String>()
            for surface in batch.surfaces {
                let stored = try #require(try await p.store.observation(id: surface.id.uuidString, as: .owner))
                captureIds.insert(stored.captureId)
            }
            #expect(captureIds == [batch.id.uuidString])
            #expect(Set(batch.surfaces.map(\.id)).count == batch.surfaces.count)
        }
        // UUIDv7：标识的字典序就是时间序。
        #expect(batches[0].id.uuidString < batches[1].id.uuidString)
        #expect(batches[0].id.uuidString.dropFirst(14).first == "7")
    }

    // MARK: - 规则表在集成之后的行为

    @Test("a window whose picture did not change is not recognized again; its text and tree are reused")
    func unchangedIsReused() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("Outline", CGRect(x: 10, y: 10, width: 100, height: 20))], window: 1)
        p.accessibility.setNodes([axText("Toolbar", CGRect(x: 610, y: 10, width: 100, height: 20))], window: 2)
        await p.tick()
        #expect(p.recognizer.calls == 2 && p.accessibility.reads == [1, 2])

        // 只有阅读器的画面变了。
        p.stage.setShade(140, window: 2)
        await p.tick()
        #expect(p.recognizer.calls == 3)
        #expect(p.accessibility.reads == [1, 2, 2])

        let editor = try await p.observations(window: 1)
        #expect(editor.map(\.ocrState) == ["fresh", "reused"] && editor.map(\.axState) == ["fresh", "reused"])
        #expect(editor[1].text == editor[0].text && editor[1].axText == "Outline")
        #expect(await p.surface(window: 1)?.window?.imageState == .unchanged)
        let reader = try await p.observations(window: 2)
        #expect(reader.map(\.ocrState) == ["fresh", "fresh"])
        #expect(reader[1].text == "Reading list\n拓扑绝缘体综述")
        // 内容只存一份：两次感知引用同一份提取结果；阅读器只有变了的那一行是新的内容块。
        let stats = try await p.store.statistics()
        #expect(stats.observationsWithText == 4 && stats.contents - stats.axContents == 3)
        #expect(stats.blocks - stats.axBlocks == 5)
        #expect(stats.observationsWithAX == 4 && stats.axContents == 2)
    }

    @Test("picture unchanged but an event landed in the window: the tree is read again, the text is not")
    func eventRereadsTree() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("Outline", CGRect(x: 10, y: 10, width: 100, height: 20))], window: 1)
        p.accessibility.setNodes([axText("Toolbar", CGRect(x: 610, y: 10, width: 100, height: 20))], window: 2)
        await p.tick()
        #expect(p.recognizer.calls == 2 && p.accessibility.reads == [1, 2])

        // 点击落在阅读器（非焦点窗口）上。
        p.accessibility.setNodes([axText("Toolbar · menu open", CGRect(x: 610, y: 10, width: 100, height: 20))], window: 2)
        await p.tick(.click, pointer: [CGPoint(x: 800, y: 400)])
        #expect(p.recognizer.calls == 2)
        #expect(p.accessibility.reads == [1, 2, 2])
        let reader = try await p.observations(window: 2)
        #expect(reader.map(\.ocrState) == ["fresh", "reused"] && reader.map(\.axState) == ["fresh", "fresh"])
        #expect(reader[1].axText == "Toolbar · menu open")

        // 输入停顿算在焦点窗口上，包括它只是并入这次采集的次要原因的时候。
        await p.tick(.typingPause)
        #expect(p.accessibility.reads == [1, 2, 2, 1])
        await p.tick(.appSwitch, detail: "+typingPause")
        #expect(p.accessibility.reads == [1, 2, 2, 1, 1])
        // 点在桌面上（不在任何窗口里）：谁都不重读。
        p.stage.update { $0[1].frame = CGRect(x: 600, y: 0, width: 400, height: 700) }
        await p.tick()
        let before = (p.accessibility.reads.count, p.recognizer.calls)
        await p.tick(.click, pointer: [CGPoint(x: 800, y: 750)])
        #expect(p.accessibility.reads.count == before.0 && p.recognizer.calls == before.1)
    }

    @Test("title, position or focus changed with the same picture: the tree is read again")
    func stateChangeRereadsTree() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("Toolbar", CGRect(x: 610, y: 10, width: 100, height: 20))], window: 2)
        await p.tick()
        #expect(p.accessibility.reads(of: 2) == 1)
        p.stage.update { $0[1].title = "Reading list — 2 unread" }
        await p.tick()
        #expect(p.accessibility.reads(of: 2) == 2 && p.recognizer.calls == 2)
        let reader = try await p.observations(window: 2)
        #expect(reader.map(\.windowTitle) == ["Reading list", "Reading list — 2 unread"])
        #expect(reader[1].ocrState == "reused" && reader[1].axState == "fresh")
    }

    @Test("after too many consecutive reuses the text is recognized once more")
    func forcedRefresh() async throws {
        let limits = WindowCaptureLimits(
            changeDetection: .init(maxConsecutiveReuses: 2, maxReuseDuration: 10_000, minimumRefreshInterval: 0)
        )
        let p = try WindowPipeline(limits: limits, readsAccessibility: false)
        defer { p.cleanup() }
        for _ in 0..<3 { await p.tick() }
        #expect(p.recognizer.calls == 2)
        await p.tick()
        #expect(p.recognizer.calls == 4)
        let editor = try await p.observations(window: 1)
        #expect(editor.map(\.ocrState) == ["fresh", "reused", "reused", "fresh"])
        // 画面没变，只是到了上限：批次里如实写着"未变"。
        #expect(await p.surface(window: 1)?.window?.imageState == .unchanged)
        await p.tick()
        #expect(p.recognizer.calls == 4)
    }

    @Test("a reused result carries its value: it is stored even when the batch it came from was never written")
    func reuseCarriesValues() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("Outline", CGRect(x: 10, y: 10, width: 100, height: 20))], window: 1)
        await p.sink.failNext(1)
        await p.tick()
        #expect(try await p.store.statistics().captures == 0)
        #expect(await p.capturer.windowCaptureStats().sinkFailures == 1)

        await p.tick()
        #expect(p.recognizer.calls == 2)
        let editor = try #require(await p.surface(window: 1))
        guard case .reused(let text) = editor.text, case .reused(let tree) = editor.accessibility else {
            Issue.record("expected reused values, got \(editor.text) / \(editor.accessibility)")
            return
        }
        #expect(text.lines.count == 2 && tree.nodeCount == 1)
        let stored = try #require(try await p.store.observation(id: editor.id.uuidString, as: .owner))
        #expect(stored.ocrState == "reused" && stored.text == "func captureFrame\nlet inventory = build()")
        #expect(stored.axState == "reused" && stored.axText == "Outline")
        #expect(try await Self.search(p.store, "captureFrame").count == 1)
    }

    @Test("a failing sink does not affect the next batch")
    func sinkFailureIsIsolated() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        await p.sink.failNext(1)
        guard case .captured = await p.tick() else {
            Issue.record("the capture itself should still succeed")
            return
        }
        p.stage.setShade(80, window: 1)
        guard case .captured = await p.tick() else {
            Issue.record("expected the second capture to succeed")
            return
        }
        let stats = await p.capturer.windowCaptureStats()
        #expect(stats.sinkFailures == 1 && stats.batches == 1)
        #expect(await p.sink.batches.count == 1)
        #expect(try await Self.search(p.store, "rebuilt").count == 1)
        // 旧缓冲不受下游影响：两帧都写了。
        #expect(await p.capturer.stats.captured == 2)
    }

    // MARK: - 窗口级排除

    @Test("an excluded window is in no batch, no database file, and black in the picture written to the legacy buffer")
    func excludedWindow() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = StageWindow(
            id: 3, pid: 300, bundle: "com.example.vault", app: "VaultKeeper", title: "Vault items zebra",
            frame: CGRect(x: 300, y: 200, width: 400, height: 400), shade: 200
        )
        let p = try WindowPipeline(
            windows: [vault, Scene.editor, Scene.reader],
            privacy: WindowPrivacyPolicy(excludedBundleIds: ["com.example.vault"]),
            store: try AmaiDatabase(directory: directory)
        )
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("vault tree canary", vault.frame)], window: 3)
        await p.tick(.click, pointer: [CGPoint(x: 500, y: 400)])

        // 批次：只有个数。
        let batch = try #require(await p.sink.batches.first)
        #expect(batch.excludedWindowCount == 1)
        #expect(batch.surfaces.count == 3)
        #expect(!batch.surfaces.contains { $0.windowId == 3 || $0.bundleId == "com.example.vault" || $0.appName == "VaultKeeper" })
        #expect(!p.accessibility.reads.contains(3))
        // 点击落在被排除的窗口上：不算在它下面的窗口头上（编辑器的树没有因为这次点击多读一次）。
        #expect(p.accessibility.reads(of: 1) == 1)
        // 下面的窗口少了被盖住的那一块。
        let editor = try #require(await p.surface(window: 1))
        #expect(abs((editor.window?.visibleFraction ?? 0) - (1 - 300.0 * 400 / (600 * 800))) < 1e-9)

        // 主数据库：文字、标题、应用名都不在任何文件的字节里。
        #expect(try await Self.search(p.store, "secret").isEmpty)
        var query = ObservationQuery()
        query.bundleIds = ["com.example.vault"]
        #expect(try await p.store.searchObservations(query, as: .owner).isEmpty)
        for needle in ["secret-contents", "Vault items zebra", "VaultKeeper", "com.example.vault", "canary"] {
            #expect(try !filesContain(needle, in: directory), "\(needle) found in the database files")
        }
        #expect(try filesContain("main.swift", in: directory))

        // 交给观察者的画面（也是写进旧缓冲的那一张）：被排除窗口的范围是纯黑，别处照常。
        let latest = try #require(await p.observer.latest)
        #expect(Pixels.range(latest, in: CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.5)).max == 0)
        #expect(Pixels.range(latest, in: CGRect(x: 0.02, y: 0.02, width: 0.2, height: 0.2)) == (60, 60))
        #expect(Pixels.range(latest, in: CGRect(x: 0.8, y: 0.1, width: 0.1, height: 0.1)) == (120, 120))

        // 真的从旧缓冲的视频分段里读回来再看一遍（有损编码，留一点余量）。
        let event = try #require(try await p.spool.events(on: p.clock.now()).first { $0.kind == .screenFrame })
        await p.capturer.stop()
        let encoded = try await FrameStore.image(
            segmentURL: p.root.appendingPathComponent(try #require(event.payloadRef)), frameIndex: try #require(event.metadata.frameIndex)
        )
        #expect(Pixels.range(encoded, in: CGRect(x: 0.32, y: 0.27, width: 0.36, height: 0.46)).max < 24)
        let visible = Pixels.range(encoded, in: CGRect(x: 0.05, y: 0.05, width: 0.15, height: 0.15))
        #expect(visible.min > 40 && visible.max < 80)
        // 给识别器的图里同样没有它：没有任何一次识别出过它的文字。
        #expect(p.recognizer.calls == 2)
    }

    @Test("an excluded window that appears while the screenshot is being taken is still blacked out")
    func excludedWindowAppearsDuringCapture() async throws {
        let p = try WindowPipeline(privacy: WindowPrivacyPolicy(excludedBundleIds: ["com.example.vault"]))
        defer { p.cleanup() }
        let stage = p.stage
        // 截图之前的窗口清单里还没有它；截到的画面里已经有了。
        p.source.duringCapture = {
            stage.update { windows in
                windows.insert(StageWindow(
                    id: 3, pid: 300, bundle: "com.example.vault", app: "Vault", title: "Vault",
                    frame: CGRect(x: 100, y: 100, width: 300, height: 300), shade: 200
                ), at: 0)
            }
        }
        await p.tick()
        let latest = try #require(await p.observer.latest)
        #expect(Pixels.range(latest, in: CGRect(x: 0.1, y: 0.125, width: 0.3, height: 0.375)).max == 0)
        #expect(Pixels.range(latest, in: CGRect(x: 0.45, y: 0.1, width: 0.1, height: 0.8)) == (60, 60))
        let batch = try #require(await p.sink.batches.first)
        #expect(!batch.surfaces.contains { $0.windowId == 3 })
        // 送去识别的窗口图像取自涂黑之后的画面：识别不出它的文字。
        #expect(try await Self.search(p.store, "secret").isEmpty)
        #expect(try await Self.search(p.store, "captureFrame").count == 1)

        // 截图之后窗口列表读不到：同样整次跳过。
        p.source.duringCapture = { stage.setListFails(true) }
        #expect(await p.tick() == .skipped(.policyUnavailable))
        #expect(await p.observer.latest == nil)
    }

    @Test("a private-browsing window is excluded; an ordinary window of the same browser is not")
    func privateBrowsingWindow() async throws {
        let incognito = StageWindow(
            id: 4, pid: 400, bundle: "com.google.Chrome", app: "Google Chrome", title: "New Tab - Google Chrome (Incognito)",
            frame: CGRect(x: 0, y: 0, width: 500, height: 800), shade: 200
        )
        let ordinary = StageWindow(
            id: 5, pid: 400, bundle: "com.google.Chrome", app: "Google Chrome", title: "Swift.org - Google Chrome",
            frame: CGRect(x: 500, y: 0, width: 500, height: 800), shade: 140
        )
        let p = try WindowPipeline(windows: [incognito, ordinary], frontmostPid: 400, privacy: WindowPrivacyPolicy(excludedBundleIds: []))
        defer { p.cleanup() }
        await p.tick()
        let batch = try #require(await p.sink.batches.first)
        #expect(batch.excludedWindowCount == 1)
        #expect(batch.surfaces.compactMap(\.windowId) == [5])
        // 前台应用最靠前的窗口被排除：不把焦点让给后面的窗口。
        #expect(batch.surfaces.filter { $0.scope == .window }.allSatisfy { !$0.isFocused })
        #expect(try await Self.search(p.store, "Incognito").isEmpty)
        #expect(try await Self.search(p.store, "secret").isEmpty)
        #expect(try await Self.search(p.store, "拓扑绝缘体").count == 1)
        let latest = try #require(await p.observer.latest)
        #expect(Pixels.range(latest, in: CGRect(x: 0, y: 0, width: 0.5, height: 1)).max == 0)
        #expect(Pixels.range(latest, in: CGRect(x: 0.55, y: 0.1, width: 0.4, height: 0.8)) == (140, 140))

        // 关掉这个开关之后照常采集。
        await p.capturer.updateWindowPrivacy(WindowPrivacyPolicy(excludedBundleIds: [], excludesPrivateBrowsing: false))
        await p.tick()
        #expect(await p.sink.batches.last?.surfaces.compactMap(\.windowId) == [4, 5])
    }

    @Test("window-level exclusion applies to the legacy buffer even when nothing is extracted")
    func exclusionWithoutExtraction() async throws {
        let vault = StageWindow(
            id: 3, pid: 300, bundle: "com.example.vault", app: "Vault", title: "Vault",
            frame: CGRect(x: 300, y: 200, width: 400, height: 400), shade: 200
        )
        let p = try WindowPipeline(
            windows: [vault, Scene.editor], privacy: WindowPrivacyPolicy(excludedBundleIds: ["com.example.vault"]),
            extracting: false
        )
        defer { p.cleanup() }
        guard case .captured = await p.tick() else {
            Issue.record("expected a capture")
            return
        }
        let latest = try #require(await p.observer.latest)
        #expect(Pixels.range(latest, in: CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.5)).max == 0)
        #expect(await p.sink.batches.isEmpty && p.recognizer.calls == 0)
        // 不提取时按旧缓冲的高度截图。
        #expect(p.source.requestedHeights == [1080])
    }

    @Test("fail-closed: when the window list cannot be read the whole capture is skipped and only the reason is kept")
    func windowListFailure() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.stage.setListFails(true)
        #expect(await p.tick(.click) == .skipped(.policyUnavailable))
        #expect(p.source.calls == 0 && p.recognizer.calls == 0 && p.accessibility.reads.isEmpty)
        #expect(await p.observer.latest == nil)
        let batch = try #require(await p.sink.batches.first)
        #expect(batch.skipReason == "policyUnavailable" && batch.surfaces.isEmpty && batch.displays.isEmpty)
        let events = try await p.spool.events(on: p.clock.now())
        #expect(events.count == 1 && events[0].sensitivity == .skipped && events[0].metadata.skipReason == "policyUnavailable")
        #expect(events[0].metadata.app == nil && events[0].payloadRef == nil)
        var stats = try await p.store.statistics()
        #expect(stats.captures == 1 && stats.skippedCaptures == 1 && stats.observations == 0)
        #expect(await p.capturer.windowCaptureStats().windowListFailures == 1)

        // 恢复之后照常。
        p.stage.setListFails(false)
        guard case .captured = await p.tick() else {
            Issue.record("expected a capture after the list recovered")
            return
        }
        stats = try await p.store.statistics()
        #expect(stats.captures == 2 && stats.observations == 3)
    }

    @Test("a capture skipped by the privacy policy reaches the store as a reason only")
    func policySkip() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.secureInput.set(true)
        #expect(await p.tick() == .skipped(.secureInput))
        let batch = try #require(await p.sink.batches.first)
        #expect(batch.skipReason == "secureInput" && batch.surfaces.isEmpty)
        #expect(p.stage.listReads == 0 && p.source.calls == 0)
        #expect(try await p.store.statistics().skippedCaptures == 1)
    }

    // MARK: - 不挡采集路径

    @Test("recognition is off the capture path: a backlog is deferred (not dropped), bounded and never silent")
    func backlog() async throws {
        let limits = WindowCaptureLimits(maxPendingRecognitionBatches: 1, maxQueuedBatches: 3)
        let p = try WindowPipeline(limits: limits, readsAccessibility: false)
        defer { p.cleanup() }
        p.recognizer.block()

        // 第一批停在识别里；采集器照样返回。
        guard case .captured = await p.capture() else {
            Issue.record("capture should return without waiting for recognition")
            return
        }
        await waitUntil { p.recognizer.waiting == 1 }
        #expect(await p.sink.batches.isEmpty)

        // 之后的三批进队，但不再保留画面；第五批超过队列的硬上限，整批丢掉并计数。
        p.stage.setShade(80, window: 1)
        for _ in 0..<4 {
            guard case .captured = await p.capture() else {
                Issue.record("capture should keep working while recognition is stuck")
                return
            }
        }
        #expect(await p.capturer.stats.captured == 5)
        p.recognizer.release()
        await p.capturer.flushBatches()

        let stats = await p.capturer.windowCaptureStats()
        #expect(stats.batches == 4 && stats.droppedBatches == 1)
        #expect(stats.ocrFresh == 2 && stats.ocrBacklog == 3 && stats.ocrReused == 3 && stats.ocrFailed == 0)
        // 三次积压是同一张画面：第一次排队，后两次指向它。
        #expect(stats.ocrDeferredShared == 2 && stats.ocrUnrecoverable == 0)
        let batches = await p.sink.batches
        #expect(batches.count == 4)
        // 画面变了的窗口记为待事后识别（2026-11-27 起不再记为 skipped:backlog 丢掉文字）；
        // 画面没变的窗口照常沿用——值是第一批识别出来的。
        let editor = try await p.observations(window: 1)
        #expect(editor.map(\.ocrState) == ["fresh", "deferred", "deferred", "deferred"])
        #expect(editor.dropFirst().allSatisfy { $0.blocks.isEmpty })
        let pending = try await p.store.statistics()
        #expect(pending.deferredObservations == 3 && pending.deferredRecognitions == 1)
        let reader = try await p.observations(window: 2)
        #expect(reader.map(\.ocrState) == ["fresh", "reused", "reused", "reused"])
        #expect(reader.allSatisfy { $0.text == "Reading list\n量子计算入门" })
        // 每一批都在主数据库里留下了时间与窗口状态。
        #expect(try await p.store.statistics().captures == 4)

        // 积压消化之后恢复正常：没做成的那次识别会重新做。
        await p.tick()
        #expect(try await p.observations(window: 1).last?.ocrState == "fresh")
        #expect(try await Self.search(p.store, "rebuilt").count == 1)

        // 积压的三条由事后识别从旧原始缓冲补上：只识别一次，三条都有了文字。
        await p.closeSegments()
        let calls = p.recognizer.calls
        let report = await p.deferredRecognizer().runOnce()
        #expect(report.recognized == 1 && report.completed == 3)
        // (`deferredRecognizer` 缺省读与旧缓冲像素相同的画面，见 `WindowPipeline.exactFrames`。)
        #expect(p.recognizer.calls == calls + 1)
        #expect(try await p.observations(window: 1).map(\.ocrState) == ["fresh", "fresh", "fresh", "fresh", "fresh"])
        #expect(try await Self.search(p.store, "rebuilt").reduce(0) { $0 + $1.count } == 4)
    }

    @Test("a failed recognition is reported and retried on the next batch")
    func recognitionFailure() async throws {
        let p = try WindowPipeline(readsAccessibility: false)
        defer { p.cleanup() }
        p.recognizer.setFailing(true)
        await p.tick()
        #expect(try await p.observations(window: 1).map(\.ocrState) == ["failed"])
        p.recognizer.setFailing(false)
        await p.tick()
        #expect(try await p.observations(window: 1).map(\.ocrState) == ["failed", "fresh"])
        #expect(await p.capturer.windowCaptureStats().ocrFailed == 2)
    }

    @Test("recognition that must be deferred is stored as waiting for later recognition")
    func deferredRecognition() async throws {
        let p = try WindowPipeline(extracting: false)
        defer { p.cleanup() }
        let allowed = Harness.Gate()
        allowed.set(false)
        await p.capturer.setWindowCapture(WindowCapture(
            list: StageWindowList(stage: p.stage), privacy: WindowPrivacyPolicy(excludedBundleIds: []),
            extraction: .init(recognizer: p.recognizer, accessibility: nil, sink: p.sink, shouldRecognize: { allowed.isOpen })
        ))
        await p.tick()
        #expect(p.recognizer.calls == 0)
        // 2026-11-27 起记为待事后识别（此前是 skipped:deferred，文字就此没有了）。
        #expect(try await p.observations(window: 1).map(\.ocrState) == ["deferred"])
        allowed.set(true)
        await p.tick()
        #expect(try await p.observations(window: 1).map(\.ocrState) == ["deferred", "fresh"])
    }

    // MARK: - 辅助功能：预算与一致性

    @Test("the focused window is read first; background windows share a small per-batch allowance")
    func accessibilityBudget() async throws {
        let notes = StageWindow(
            id: 3, pid: 300, bundle: "com.example.notes", app: "Notes", title: "Notes",
            frame: CGRect(x: 600, y: 400, width: 400, height: 400), shade: 140
        )
        var reader = Scene.reader
        reader.frame = CGRect(x: 600, y: 0, width: 400, height: 400)
        // 焦点窗口排在窗口列表的最后（最靠后），仍然最先读。
        let p = try WindowPipeline(windows: [reader, notes, Scene.editor], limits: WindowCaptureLimits(maxBackgroundAXReads: 1))
        defer { p.cleanup() }
        for id in [UInt32(1), 2, 3] { p.accessibility.setNodes([axText("tree \(id)", CGRect(x: 0, y: 0, width: 50, height: 20))], window: id) }
        await p.tick()
        #expect(p.accessibility.reads == [1, 2])
        #expect(try await p.observations(window: 3).map(\.axState) == ["skipped:budget"])
        #expect(await p.surface(window: 3)?.secureFieldFrames == nil)

        // 下一批：欠着的那个窗口补上；已经读过、画面没变的沿用，不占名额。
        await p.tick()
        #expect(p.accessibility.reads == [1, 2, 3])
        #expect(try await p.observations(window: 3).map(\.axState) == ["skipped:budget", "fresh"])
        #expect(try await p.observations(window: 2).map(\.axState) == ["fresh", "reused"])
        let stats = await p.capturer.windowCaptureStats()
        #expect(stats.axFresh == 3 && stats.axBudgetSkipped == 1 && stats.axReused == 2)
    }

    @Test("an app whose tree is slow to read is read less often, even when it is focused")
    func slowApplication() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        // 读一次 500 ms：落在最慢的一档，一分钟读一次。
        p.accessibility.setNodes([axText("huge tree", CGRect(x: 0, y: 0, width: 50, height: 20))], window: 1, elapsedMs: 500)
        await p.tick()
        #expect(p.accessibility.reads(of: 1) == 1)

        // 画面没变、有事件：间隔内不读，沿用。
        await p.tick(.click, pointer: [CGPoint(x: 100, y: 100)])
        #expect(p.accessibility.reads(of: 1) == 1)
        // 画面变了：不拿旧的树配新的画面。
        p.stage.setShade(80, window: 1)
        await p.tick()
        #expect(p.accessibility.reads(of: 1) == 1)
        #expect(try await p.observations(window: 1).map(\.axState) == ["fresh", "reused", "skipped:budget"])

        // 过了间隔再读。
        await p.tick(after: 61)
        #expect(p.accessibility.reads(of: 1) == 2)
        #expect(try await p.observations(window: 1).last?.axState == "fresh")
    }

    @Test("focus changed while the tree was being read: the result is not paired with the picture, and is read again next time")
    func unpaired() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("editor tree", CGRect(x: 0, y: 0, width: 50, height: 20))], window: 1)
        p.accessibility.setNodes([axText("reader tree", CGRect(x: 600, y: 0, width: 50, height: 20))], window: 2)
        let stage = p.stage
        // 读编辑器的树时用户切到了阅读器。
        p.accessibility.duringRead = { id in if id == 1 { stage.setFrontmost(200) } }
        await p.tick()
        #expect(p.accessibility.reads == [1, 2])
        let first = try #require(await p.sink.batches.first)
        #expect(first.surfaces.filter { $0.scope == .window }.allSatisfy { $0.accessibility == .skipped("unpaired") })
        // 画面与文字照常；截图那一刻的焦点窗口仍是编辑器。
        #expect(try await p.observations(window: 1).map(\.ocrState) == ["fresh"])
        #expect(await p.surface(window: 1)?.isFocused == true)
        #expect(try await p.observations(window: 1).map(\.axState) == ["skipped:unpaired"])
        #expect(try await Self.search(p.store, "editor tree").isEmpty)

        // 下一批：没有交回的结果不会被沿用，两个窗口都重读。
        p.accessibility.duringRead = nil
        await p.tick()
        #expect(p.accessibility.reads == [1, 2, 2, 1])
        #expect(try await p.observations(window: 1).last?.axState == "fresh")
        #expect(await p.surface(window: 2)?.isFocused == true)
        let stats = await p.capturer.windowCaptureStats()
        #expect(stats.axUnpaired == 2 && stats.axFresh == 2)
    }

    @Test("the focused window changing within the same app also unpairs the read")
    func unpairedByWindow() async throws {
        var second = Scene.reader
        second.pid = 100
        second.bundle = "com.example.editor"
        let p = try WindowPipeline(windows: [Scene.editor, second])
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("tree", CGRect(x: 0, y: 0, width: 50, height: 20))], window: 1)
        let stage = p.stage
        p.accessibility.duringRead = { _ in stage.raise(2) }
        await p.tick()
        #expect(try await p.observations(window: 1).map(\.axState) == ["skipped:unpaired"])
    }

    // MARK: - 控制竞态

    enum Control: String, CaseIterable, Sendable {
        case pause, stop, policy, windowPrivacy, closeSegment, suspend
    }

    @Test("pause, stop, a rule change or closing the segment discards batches still being extracted", arguments: Control.allCases)
    func controlDiscardsQueuedBatches(_ control: Control) async throws {
        let p = try WindowPipeline(readsAccessibility: false)
        defer { p.cleanup() }
        p.recognizer.block()
        await p.capture()
        await waitUntil { p.recognizer.waiting == 1 }
        // 第二批还在队列里，没有开始识别。
        p.stage.setShade(80, window: 1)
        await p.capture()

        switch control {
        case .pause: await p.capturer.setUserPaused(true)
        case .stop: await p.capturer.stop()
        case .policy: await p.capturer.updatePolicy(ExclusionListPolicy(excludedBundleIds: ["com.example.reader"]))
        case .windowPrivacy: await p.capturer.updateWindowPrivacy(WindowPrivacyPolicy(excludedBundleIds: ["com.example.reader"]))
        case .closeSegment: await p.capturer.closeSegment()
        case .suspend: await p.capturer.suspend()
        }
        p.recognizer.release()
        await p.capturer.flushBatches()

        #expect(await p.sink.batches.isEmpty)
        #expect(try await p.store.statistics().captures == 0)
        let stats = await p.capturer.windowCaptureStats()
        #expect(stats.discardedBatches == 2 && stats.batches == 0)

        // 之后的采集不沿用之前的结果：重新识别。
        if control != .pause {
            let calls = p.recognizer.calls
            await p.tick()
            let latest = try #require(await p.sink.batches.last)
            #expect(latest.surfaces.contains { $0.scope == .window })
            #expect(p.recognizer.calls > calls)
            for surface in latest.surfaces where surface.scope == .window {
                if case .reused = surface.text { Issue.record("a result from before the control operation was reused") }
            }
        }
    }

    @Test("a capture interrupted while its trees are being read writes nothing anywhere")
    func interruptedDuringAccessibility() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("tree", CGRect(x: 0, y: 0, width: 50, height: 20))], window: 1)
        let capturer = p.capturer
        p.accessibility.duringRead = { _ in await capturer.setUserPaused(true) }
        #expect(await p.tick() == .skipped(.userPaused))
        #expect(await p.sink.batches.isEmpty)
        #expect(try await p.spool.events(on: p.clock.now()).isEmpty)
        #expect(await p.observer.latest == nil)
        #expect(await p.frames.activeDisplayIds.isEmpty)
    }

    // MARK: - 密码框

    @Test("a password field produces no content block; its position travels with the batch")
    func secureFields() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        let field = CGRect(x: 150, y: 400, width: 300, height: 40)
        p.accessibility.setNodes([
            axText("Sign in", CGRect(x: 150, y: 300, width: 100, height: 30)),
            AXNode(role: "AXTextField", subrole: "AXSecureTextField", frame: field, depth: 1),
        ], window: 1, secure: [field])
        p.accessibility.setNodes([axText("No fields here", CGRect(x: 620, y: 20, width: 100, height: 20))], window: 2)
        await p.tick()

        let editor = try #require(await p.surface(window: 1))
        #expect(editor.secureFieldFrames == [field])
        let boxes = try #require(ObservationBridge.secureFieldBoxes(for: editor))
        #expect(boxes.count == 1)
        #expect(abs(boxes[0].x - 0.25) < 1e-9 && abs(boxes[0].y - 0.5) < 1e-9)
        #expect(abs(boxes[0].width - 0.5) < 1e-9 && abs(boxes[0].height - 0.05) < 1e-9)
        // 确认没有密码框（空）与不知道（nil）是两回事。
        let reader = try #require(await p.surface(window: 2))
        #expect(reader.secureFieldFrames == [] && ObservationBridge.secureFieldBoxes(for: reader) == [])
        let stored = try #require(try await p.store.observation(id: editor.id.uuidString, as: .owner))
        #expect(stored.axBlocks.map(\.text) == ["Sign in"])
        #expect(try await p.store.statistics().axBlocks == 2)

        // 沿用上一次的树时位置照样带着。
        await p.tick()
        #expect(await p.surface(window: 1)?.secureFieldFrames == [field])
    }

    @Test("unknown is not the same as none: no tree, a truncated tree or an unlocated field all mean unknown")
    func secureFieldsUnknown() {
        func surface(_ accessibility: AccessibilityExtraction, coverage: CGRect? = Scene.editor.frame) -> CapturedSurface {
            CapturedSurface(
                id: UUID(), scope: .window, windowId: 1,
                window: WindowSurface(pid: 1, frame: Scene.editor.frame, visibleRegion: [Scene.editor.frame], visibleFraction: 1, imageCoverage: coverage),
                accessibility: accessibility
            )
        }
        let field = CGRect(x: 0, y: 0, width: 60, height: 80)
        let located = AXSnapshot(nodes: [], secureFieldFrames: [field])
        #expect(surface(.fresh(located)).secureFieldFrames == [field])
        let converted = ObservationBridge.secureFieldBoxes(for: surface(.reused(located)))
        #expect(converted?.count == 1 && abs((converted?.first?.width ?? 0) - 0.1) < 1e-9 && abs((converted?.first?.height ?? 0) - 0.1) < 1e-9)
        #expect(surface(.fresh(AXSnapshot(nodes: []))).secureFieldFrames == [])
        for unknown in [
            AccessibilityExtraction.skipped("budget"), .skipped("unpaired"), .skipped("none"), .unavailable("notTrusted"),
            .fresh(AXSnapshot(nodes: [], secureFieldFrames: [field], hasUnlocatedSecureField: true)),
            .fresh(AXSnapshot(nodes: [], secureFieldFrames: [field], truncations: [.timeLimit])),
        ] {
            #expect(surface(unknown).secureFieldFrames == nil)
            #expect(ObservationBridge.secureFieldBoxes(for: surface(unknown)) == nil)
        }
        // 没有窗口图像时无从换算。
        #expect(ObservationBridge.secureFieldBoxes(for: surface(.fresh(located), coverage: nil)) == nil)
        // 显示器级的面没有辅助功能：不知道。
        #expect(CapturedSurface(id: UUID(), scope: .display).secureFieldFrames == nil)
    }

    // MARK: - 辅助功能内容的脱敏、L4 检测与上限

    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"

    @Test("accessibility text is redacted and checked for L4 before it is stored")
    func accessibilityRedactionAndCloudCheck() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let p = try WindowPipeline(store: try AmaiDatabase(directory: directory))
        defer { p.cleanup() }
        let row = CGRect(x: 20, y: 20, width: 300, height: 20)
        p.accessibility.setNodes([
            axText("export ANTHROPIC_API_KEY=\(Self.secret)", row),
            axText("密码：hunter2", row.offsetBy(dx: 0, dy: 30)),
            axText("Deploy checklist walrus", row.offsetBy(dx: 0, dy: 60)),
        ], window: 1)
        await p.tick()

        let id = try #require(await p.surface(window: 1)).id.uuidString
        let owner = try #require(try await p.store.observation(id: id, as: .owner))
        #expect(owner.axBlocks.count == 3)
        #expect(owner.axBlocks[0].text.contains(SecretRedactor.placeholder) && !owner.axBlocks[0].text.contains("AbCdEf"))
        // 带凭据字样的块（"…API_KEY=…"、"密码：…"）整块按 L4；其余的块经过了检测、没有等级（未分类）。
        #expect(owner.axBlocks[0].privacyLevel == .cloudProhibited)
        #expect(owner.axBlocks[1].privacyLevel == .cloudProhibited && owner.axBlocks[1].privacyBasis?.isCloudCheck == true)
        #expect(owner.axBlocks[2].privacyLevel == nil)
        #expect(try !filesContain(Self.secret, in: directory))
        #expect(try !filesContain("abcdefghijklmnopqrstuvwxyz0123456789abcd", in: directory))
        #expect(await p.bridge.statistics.redactions >= 1)

        // 引擎读不到 L4 的块，检索也不会命中它；别的块照常。
        let engine = AccessPrincipal.onDevice("memory")
        let visible = try #require(try await p.store.observation(id: id, as: engine))
        #expect(visible.axBlocks.map(\.text) == ["Deploy checklist walrus"] && visible.isPartial)
        #expect(!visible.axBlocks.contains { $0.text.contains("hunter2") })
        #expect(try await Self.search(p.store, "hunter2", as: engine).isEmpty)
        #expect(try await Self.search(p.store, "hunter2").count == 1)
        #expect(try await Self.search(p.store, "walrus", as: engine).count == 1)
        // 没有经过检测的内容仍然按 L4 保存（Bridge 没带检测器时）。
        let unchecked = ObservationBridge(store: p.store, detector: nil, origin: "test")
        let surface = try #require(await p.surface(window: 2))
        try await unchecked.ingest(CaptureBatch(
            id: UUID(), wallTime: at(900), monoTime: 9, trigger: CaptureTrigger(.manual),
            surfaces: [CapturedSurface(
                id: UUID(), scope: .window, windowId: 9, appName: "Reader", bundleId: "com.example.reader", windowTitle: "Other",
                window: surface.window,
                accessibility: .fresh(AXSnapshot(nodes: [axText("unchecked walnut", row)]))
            )]
        ))
        #expect(try await Self.search(p.store, "walnut", as: engine).isEmpty)
        #expect(try await Self.search(p.store, "walnut").count == 1)
    }

    /// 只在"内容确实属于这个应用"（窗口级的面）时才按字样检出的检测器。
    struct WindowOnlyDetector: CloudProhibitionDetecting {
        let version: String
        let word: String
        func isCloudProhibited(text: String, in context: PrivacyContext) -> Bool {
            context.contentBelongsToApp && text.contains(word)
        }
    }

    @Test("re-checking after a rule upgrade covers accessibility blocks and knows they came from a window")
    func recheckCoversAccessibilityBlocks() async throws {
        let store = try AmaiDatabase.inMemory()
        let frame = CGRect(x: 0, y: 0, width: 100, height: 20)
        let id = UUID()
        let first = ObservationBridge(store: store, detector: WindowOnlyDetector(version: "v1", word: "zebra"), origin: "test")
        try await first.ingest(CaptureBatch(
            id: UUID(), wallTime: at(0), monoTime: 1, trigger: CaptureTrigger(.timer),
            surfaces: [CapturedSurface(
                id: id, scope: .window, windowId: 1, appName: "Editor", bundleId: "com.example.editor",
                window: WindowSurface(pid: 1, frame: Scene.editor.frame, visibleRegion: [Scene.editor.frame], visibleFraction: 1),
                accessibility: .fresh(AXSnapshot(nodes: [axText("zebra crossing", frame), axText("lemur island", frame)]))
            )]
        ))
        var detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.axBlocks.map(\.privacyLevel) == [.cloudProhibited, nil])

        // 规则升级：现在检出的是另一个词。旧的结论被改写，辅助功能的块仍被认作窗口里的内容。
        let second = ObservationBridge(store: store, detector: WindowOnlyDetector(version: "v2", word: "lemur"), origin: "test")
        #expect(try await second.recheckCloudProhibition() >= 2)
        detail = try #require(try await store.observation(id: id.uuidString, as: .owner))
        #expect(detail.axBlocks.map(\.privacyLevel) == [nil, .cloudProhibited])
    }

    @Test("a downstream agent sees accessibility text only once it is classified and within its grant")
    func externalAccess() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("Quarterly plan giraffe", CGRect(x: 20, y: 20, width: 300, height: 20))], window: 1)
        await p.tick()
        let id = try #require(await p.surface(window: 1)).id.uuidString
        let agent = AccessPrincipal.external("mcp:test")
        try await p.store.setGrant(principal: agent, scope: .observation, maxLevel: .personal)
        #expect(try await Self.search(p.store, "giraffe", as: agent).isEmpty)

        let block = try #require(try await p.store.observation(id: id, as: .owner)?.axBlocks.first)
        try await p.store.setBlockPrivacy(ids: [block.id], level: .personal, basis: .user)
        let hits = try await Self.search(p.store, "giraffe", as: agent)
        #expect(hits.map(\.id) == [id] && hits.first?.excerpt == "Quarterly plan giraffe")
        #expect(hits.first?.isPartial == true && hits.first?.windowTitle == nil && hits.first?.disclosure.maxLevel == .personal)
        let detail = try #require(try await p.store.observation(id: id, as: agent))
        #expect(detail.blocks.isEmpty && detail.axBlocks.map(\.text) == ["Quarterly plan giraffe"] && detail.isPartial)
        // 识别出的文字还没有分类：这个主体看不到，也搜不到。
        #expect(try await Self.search(p.store, "captureFrame", as: agent).isEmpty)

        // 整条调整等级时两份内容一起改。
        try await p.store.setObservationPrivacy(id: id, level: .restricted, basis: .user)
        #expect(try await p.store.observation(id: id, as: agent) == nil)
        let owner = try #require(try await p.store.observation(id: id, as: .owner))
        #expect((owner.blocks + owner.axBlocks).allSatisfy { $0.privacyLevel == .restricted })
    }

    @Test("a secret split across nodes is caught by redacting the whole text; positions are dropped")
    func crossNodeSecret() throws {
        let frame = CGRect(x: 0, y: 0, width: 100, height: 20)
        let body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj"
        let snapshot = AXSnapshot(nodes: [
            axText("id_rsa", frame),
            axText("-----BEGIN RSA PRIVATE KEY-----", frame),
            axText(body, frame),
            axText("-----END RSA PRIVATE KEY-----", frame),
            axText("after the key", frame),
        ])
        let redacted = try #require(ObservationBridge.redact(snapshot, windowFrame: Scene.editor.frame, with: RuleTextRedactor()))
        #expect(!redacted.blocks.contains { $0.text.contains(body) || $0.text.contains("MIIEvQ") })
        #expect(redacted.blocks.first?.text == "id_rsa" && redacted.blocks.last?.text == "after the key")
        #expect(redacted.blocks.allSatisfy { $0.box == nil && $0.kind == "ax_node" })
        #expect(redacted.redactionCount >= 1)

        // 没有跨节点的内容时逐节点保存，带位置。
        let plain = try #require(ObservationBridge.redact(
            AXSnapshot(nodes: [axText("one", frame), AXNode(role: "AXGroup", frame: frame, depth: 1), axText("two", frame)]),
            windowFrame: Scene.editor.frame, with: RuleTextRedactor()
        ))
        #expect(plain.blocks.map(\.text) == ["one", "two"] && plain.blocks.allSatisfy { $0.box != nil } && !plain.truncated)
        // 脱敏失败：整份不保存。
        #expect(ObservationBridge.redact(
            AXSnapshot(nodes: [axText("fine", frame), axText("POISON", frame)]),
            windowFrame: Scene.editor.frame, with: FailingRedactor(failOn: "POISON")
        ) == nil)
    }

    @Test("failed redaction withholds the accessibility text of that window only")
    func accessibilityRedactionFailure() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, redactor: FailingRedactor(failOn: "POISON"), origin: "test")
        let frame = CGRect(x: 0, y: 0, width: 100, height: 20)
        let bad = UUID(), good = UUID()
        func surface(_ id: UUID, _ text: String) -> CapturedSurface {
            CapturedSurface(
                id: id, scope: .window, windowId: 1, appName: "Editor", bundleId: "com.example.editor",
                text: .fresh(OCRResult(lines: [OCRLine(text: "visible line", confidence: 1)])),
                window: WindowSurface(pid: 1, frame: Scene.editor.frame, visibleRegion: [Scene.editor.frame], visibleFraction: 1),
                accessibility: .fresh(AXSnapshot(nodes: [axText(text, frame)]))
            )
        }
        try await bridge.ingest(CaptureBatch(
            id: UUID(), wallTime: at(0), monoTime: 1, trigger: CaptureTrigger(.timer),
            surfaces: [surface(bad, "POISON in the tree"), surface(good, "clean tree")]
        ))
        let withheld = try #require(try await store.observation(id: bad.uuidString, as: .owner))
        #expect(withheld.axState == "failed" && withheld.axBlocks.isEmpty && withheld.text == "visible line")
        let kept = try #require(try await store.observation(id: good.uuidString, as: .owner))
        #expect(kept.axState == "fresh" && kept.axText == "clean tree")
        #expect(await bridge.statistics.withheldTexts == 1)
    }

    @Test("accessibility content beyond the per-window storage limit is cut and marked")
    func accessibilityStorageLimit() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        let frame = CGRect(x: 10, y: 10, width: 100, height: 20)
        p.accessibility.setNodes((0..<(ObservationBridge.maxAXBlocks + 500)).map { axText("node \($0)", frame.offsetBy(dx: 0, dy: CGFloat($0 % 30))) }, window: 1)
        // 读取时就没读完的树同样如实标记。
        p.accessibility.set(.snapshot(AXSnapshot(nodes: [axText("partial tree", frame)], truncations: [.timeLimit])), window: 2)
        await p.tick()
        let editor = try #require(try await p.observations(window: 1).first)
        #expect(editor.axBlocks.count == ObservationBridge.maxAXBlocks && editor.axTruncated)
        #expect(editor.axBlocks.last?.text == "node \(ObservationBridge.maxAXBlocks - 1)")
        let reader = try #require(try await p.observations(window: 2).first)
        #expect(reader.axText == "partial tree" && reader.axTruncated)
        #expect(await p.bridge.statistics.truncatedAXContents == 2)

        // 字节上限。
        let large = AXSnapshot(nodes: (0..<40).map { _ in axText(String(repeating: "字", count: 2000), frame) })
        let cut = try #require(ObservationBridge.redact(large, windowFrame: Scene.editor.frame, with: RuleTextRedactor()))
        #expect(cut.truncated && cut.blocks.count == ObservationBridge.maxAXTextBytes / 6000)
    }

    // MARK: - 删除

    @Test("erasing a time range removes both the recognized text and the accessibility text from the files")
    func eraseRemovesBothContents() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let p = try WindowPipeline(store: try AmaiDatabase(directory: directory))
        defer { p.cleanup() }
        p.recognizer.setText("recognized pangolin line", shade: 60)
        p.accessibility.setNodes([axText("accessible ocelot node", CGRect(x: 10, y: 10, width: 100, height: 20))], window: 1)
        await p.tick()
        let erasedAt = p.clock.now()
        // 之后另有一次采集：与被删的那次共用的内容（阅读器没变）必须留下。
        p.stage.update { $0[0].title = "kept.swift" }
        p.recognizer.setText("later narwhal line", shade: 80)
        p.stage.setShade(80, window: 1)
        p.accessibility.setNodes([axText("later quokka node", CGRect(x: 10, y: 10, width: 100, height: 20))], window: 1)
        await p.tick()
        for needle in ["pangolin", "ocelot", "narwhal", "quokka", "main.swift"] {
            #expect(try filesContain(needle, in: directory), "\(needle) should be on disk before the erase")
        }

        let outcome = try await p.store.erase(from: erasedAt.addingTimeInterval(-1), to: erasedAt.addingTimeInterval(1))
        #expect(outcome.report.captures == 1 && outcome.report.observations == 3)
        // 编辑器的一行识别文字与一个辅助功能节点没有别处引用，一并删除；阅读器的内容还被后一次采集引用。
        #expect(outcome.report.blocks == 2)
        for needle in ["pangolin", "ocelot", "main.swift"] {
            #expect(try !filesContain(needle, in: directory), "\(needle) is still in the database files")
        }
        for needle in ["narwhal", "quokka", "kept.swift", "量子计算"] {
            #expect(try filesContain(needle, in: directory), "\(needle) should have survived")
        }
        #expect(try await Self.search(p.store, "ocelot").isEmpty)
        #expect(try await Self.search(p.store, "pangolin").isEmpty)
        #expect(try await Self.search(p.store, "quokka").count == 1)
        let stats = try await p.store.statistics()
        #expect(stats.axBlocks == 1 && stats.axContents == 1 && stats.captures == 1)
        // 进行中的批次落在被删的时间段里时不会被写回来。
        #expect(try await p.store.isErased(erasedAt))
    }

    @Test("retention purge also collects accessibility content nothing references any more")
    func purgeCollectsAccessibilityContent() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        p.accessibility.setNodes([axText("old node", CGRect(x: 10, y: 10, width: 100, height: 20))], window: 1)
        await p.tick()
        try await p.store.purgeObservations(before: p.clock.now().addingTimeInterval(1))
        let stats = try await p.store.statistics()
        #expect(stats.captures == 0 && stats.blocks == 0 && stats.contents == 0 && stats.contexts == 0)
    }

    // MARK: - 识别用的分辨率与旧缓冲

    @Test("screenshots are taken at the recognition height; the legacy buffer still gets the configured size")
    func recognitionResolution() async throws {
        let p = try WindowPipeline(readsAccessibility: false)
        defer { p.cleanup() }
        // 2 倍屏：截图 2000×1600 像素。
        p.stage.pixelScale = 2
        await p.tick()
        #expect(p.source.requestedHeights == [2160])
        // 识别用的是高分辨率的窗口图像。
        #expect(Set(p.recognizer.sizes) == [CGSize(width: 1200, height: 1600), CGSize(width: 800, height: 1600)])
        let batch = try #require(await p.sink.batches.first)
        #expect(batch.displays.first?.pixelWidth == 2000 && batch.displays.first?.pixelHeight == 1600)
        // 交给观察者、写进旧缓冲的缩到了 1080 高，宽高是偶数。
        let latest = try #require(await p.observer.latest)
        #expect(latest.width == 1350 && latest.height == 1080)
        #expect(Pixels.range(latest, in: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)) == (60, 60))

        // 把识别用的高度设成与旧缓冲一样：不再取高分辨率的截图。
        var configuration = ScreenCaptureConfiguration.default
        configuration.recognitionHeight = 1080
        let low = try WindowPipeline(configuration: configuration, readsAccessibility: false)
        defer { low.cleanup() }
        await low.tick()
        #expect(low.source.requestedHeights == [1080])
    }

    @Test("configuration: recognition height, window rules and the private-browsing switch round-trip and validate")
    func configuration() throws {
        #expect(ScreenCaptureConfiguration.default.recognitionHeight == 2160)
        var screen = ScreenCaptureConfiguration.default
        screen.recognitionHeight = 100
        #expect(throws: ScreenCaptureConfiguration.ValidationError.recognitionHeightOutOfRange(100)) { try screen.validate() }
        // 旧的配置文件没有这些字段。
        let legacy = try JSONDecoder().decode(PerceptionConfiguration.self, from: Data(#"{"screen":{"interval":10},"exclusions":{"bundleIds":["a.b"]}}"#.utf8))
        #expect(legacy.screen.recognitionHeight == 2160 && legacy.exclusions.windowRules.isEmpty && legacy.exclusions.excludePrivateBrowsing)
        var exclusions = ExclusionConfiguration.default
        exclusions.windowRules = [WindowPrivacyRule(bundleId: "com.example.mail", titleContains: "Payroll")]
        exclusions.excludePrivateBrowsing = false
        let decoded = try JSONDecoder().decode(ExclusionConfiguration.self, from: JSONEncoder().encode(exclusions))
        #expect(decoded == exclusions)
        let policy = decoded.windowPolicy(ownBundleIds: ["com.amai.app"])
        #expect(policy.decision(isOwnerKnown: true, bundleId: "com.example.mail", title: "Re: payroll") == .excluded(.titleRule))
        #expect(policy.decision(isOwnerKnown: true, bundleId: "com.amai.app", title: "Chat") == .excluded(.excludedApp))
        #expect(policy.decision(isOwnerKnown: true, bundleId: "com.1password.1password", title: "x") == .excluded(.excludedApp))
        #expect(policy.decision(isOwnerKnown: true, bundleId: "com.google.Chrome", title: "x (Incognito)") == .allowed)

        // v0.3.0 起默认（也是应用唯一使用的）来源是窗口级采集；旧配置里的 `spool` 仍能解码。
        #expect(ObservationConfiguration.default.source == .windows)
        let observations = try JSONDecoder().decode(ObservationConfiguration.self, from: Data(#"{"source":"spool"}"#.utf8))
        #expect(observations.source == .spool && observations.enabled)
        #expect(try JSONDecoder().decode(ObservationConfiguration.self, from: Data(#"{"source":"future"}"#.utf8)).source == .windows)
        #expect(try JSONDecoder().decode(ObservationConfiguration.self, from: Data("{}".utf8)).source == .windows)
        #expect(try JSONDecoder().decode(ObservationConfiguration.self, from: JSONEncoder().encode(observations)) == observations)
    }
}

/// 两种数据来源之间的切换：不重复，不留空档。
@Suite("Observation source handoff")
struct ObservationSourceHandoffTests {
    @Test("spool → windows → spool: every frame is ingested exactly once by exactly one source")
    func handoff() async throws {
        // 旧缓冲里一直有画面（窗口级采集的每次截图也写进去）：t = 10、20 … 90 秒各一帧。
        let events = (1...9).map { frame(TimeInterval($0 * 10), index: $0) }
        let h = try Harness(events: events, now: 36)
        h.ocr.defaultText = "spool frame"
        // 一开始是 spool：读到 t = 30。
        try await ObservationSourceHandoff.beginSpoolSource(store: h.store, now: at(36))
        await h.feeder.runOnce()
        #expect(try await h.store.statistics().captures == 3)

        // 改成 windows，在 t = 55 启动。切换之前还没读的画面（t = 40、50）由旧的供数方式读完，之后的不归它。
        let cutover = try await ObservationSourceHandoff.beginWindowsSource(store: h.store, now: at(55))
        #expect(cutover == at(55))
        h.clock.set(at(120))
        let drain = LegacySpoolFeeder(
            dependencies: .init(
                reader: BoundedPerceptionReader(base: h.reader, until: cutover), ocr: h.ocr,
                bridge: h.bridge, store: h.store, clock: h.clock
            )
        )
        #expect(await ObservationSourceHandoff.drainSpool(drain))
        #expect(try await h.store.statistics().captures == 5)
        // 窗口级的批次：t = 60、70。
        let windows = ObservationBridge(store: h.store, origin: ObservationBridge.batchOrigin)
        for t in [60.0, 70.0] {
            try await windows.receive(CaptureBatch(
                id: CaptureBatch.makeId(at: at(t)), wallTime: at(t), monoTime: UInt64(t * 1e9), trigger: CaptureTrigger(.click),
                surfaces: [CapturedSurface(
                    id: UUID(), scope: .window, windowId: 1, appName: "Xcode", bundleId: "com.apple.dt.Xcode",
                    text: .fresh(OCRResult(lines: [OCRLine(text: "window batch", confidence: 1)]))
                )]
            ))
        }
        // 再次以 windows 启动：切换时刻不变，旧缓冲里没有可读的。
        #expect(try await ObservationSourceHandoff.beginWindowsSource(store: h.store, now: at(75)) == cutover)
        #expect(await ObservationSourceHandoff.drainSpool(drain))
        #expect(try await h.store.statistics().captures == 7)

        // 改回 spool，在 t = 100 启动：窗口级批次写到 t = 70，旧缓冲从那之后接上（t = 80、90）。
        try await ObservationSourceHandoff.beginSpoolSource(store: h.store, now: at(100))
        #expect(try await h.store.cursor(LegacySpoolFeeder.cursorName) == at(70))
        await h.feeder.runOnce()
        let stats = try await h.store.statistics()
        #expect(stats.captures == 9)
        // 每个时刻恰好一条：t = 10–50、80、90 来自旧缓冲，60、70 来自窗口级批次。
        var query = ObservationQuery()
        query.limit = 100
        query.keywords = "spool frame"
        #expect(try await h.store.searchObservations(query, as: .owner).reduce(0) { $0 + $1.count } == 7)
        query.keywords = "window batch"
        #expect(try await h.store.searchObservations(query, as: .owner).reduce(0) { $0 + $1.count } == 2)

        // 又改成 windows：这是新的一轮切换，时刻重新记。
        #expect(try await ObservationSourceHandoff.beginWindowsSource(store: h.store, now: at(130)) == at(130))
    }

    @Test("draining reports when frames are not readable yet")
    func drainIncomplete() async throws {
        let h = try Harness(events: [frame(10, index: 1)], now: 60)
        h.reader.setAvailability(.pending, segment: "2026-10-19/seg_d1.mp4")
        let drain = LegacySpoolFeeder(dependencies: .init(
            reader: BoundedPerceptionReader(base: h.reader, until: at(30)), ocr: h.ocr, bridge: h.bridge, store: h.store, clock: h.clock
        ))
        #expect(await ObservationSourceHandoff.drainSpool(drain) == false)
        h.reader.setAvailability(.available(Data("x#1".utf8)), segment: "2026-10-19/seg_d1.mp4")
        #expect(await ObservationSourceHandoff.drainSpool(drain))
        #expect(try await h.store.statistics().captures == 1)
    }
}
