import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiBridge

/// 窗口级画面随批次交给 Bridge、永久脱敏后入库（P2c 的缺口）。全部是合成画面。
@Suite struct WindowImageStorageTests {
    static let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"
    /// 窗口完整范围（全局坐标）。
    static let frame = CGRect(x: 100, y: 100, width: 400, height: 300)

    static func gray(width: Int, height: Int, level: CGFloat = 0.6) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: level, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    static func jpeg(width: Int = 400, height: Int = 300) -> Data { ImageCodec.jpeg(gray(width: width, height: height), quality: 0.95)! }

    static func value(_ image: CGImage, _ x: Int, _ y: Int) -> Int {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Int(context.data!.assumingMemoryBound(to: UInt8.self)[(y * image.width + x) * 4])
    }

    /// 文字坐标相对窗口完整范围：第 2 行（y 0.40–0.45）是密钥。
    static let text = OCRResult(lines: [
        OCRLine(text: "main.swift", confidence: 0.9, box: OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.05)),
        OCRLine(text: "export ANTHROPIC_API_KEY=\(secret)", confidence: 0.9, box: OCRBox(x: 0.1, y: 0.4, width: 0.8, height: 0.05)),
    ])

    static func surface(
        id: UUID = UUID(), coverage: CGRect = frame, text: TextExtraction = .fresh(text),
        image: CapturedImage? = CapturedImage(jpeg: jpeg(), displayPixelHeight: 800),
        accessibility: AccessibilityExtraction = .fresh(AXSnapshot(nodes: []))
    ) -> CapturedSurface {
        CapturedSurface(
            id: id, scope: .window, displayId: 1, windowId: 7, appName: "Editor", bundleId: "com.example.editor",
            windowTitle: "main.swift", isFocused: true, text: text,
            window: WindowSurface(pid: 1, frame: frame, visibleRegion: [coverage], visibleFraction: 1, imageCoverage: coverage),
            accessibility: accessibility, image: image
        )
    }

    static func batch(_ surfaces: [CapturedSurface], at seconds: TimeInterval = 0) -> CaptureBatch {
        CaptureBatch(id: CaptureBatch.makeId(at: at(seconds)), wallTime: at(seconds), monoTime: UInt64(seconds * 1e9) + 1,
                     trigger: CaptureTrigger(.click), surfaces: surfaces)
    }

    // MARK: - 几何

    @Test func theCanvasIsAlignedWithTheWholeWindowAndBlackOutsideTheVisiblePart() throws {
        // 窗口只有左半边可见：图像覆盖左半边。
        let left = CGRect(x: 100, y: 100, width: 200, height: 300)
        let image = Self.gray(width: 200, height: 300)
        let canvas = try #require(WindowImageStorage.canvas(image, coverage: left, frame: Self.frame, scale: 1))
        #expect(canvas.width == 400 && canvas.height == 300)
        #expect(Self.value(canvas, 50, 150) > 100)
        #expect(Self.value(canvas, 350, 150) < 10)
        // 完全对齐、不缩小：原样返回。
        let same = Self.gray(width: 400, height: 300)
        #expect(WindowImageStorage.canvas(same, coverage: Self.frame, frame: Self.frame, scale: 1) === same)
        // 缩到存储用的清晰度。
        let half = try #require(WindowImageStorage.canvas(same, coverage: Self.frame, frame: Self.frame, scale: 0.5))
        #expect(half.width == 200 && half.height == 150)
        #expect(WindowImageStorage.storageScale(displayPixelHeight: 2160) == 0.5)
        #expect(WindowImageStorage.storageScale(displayPixelHeight: 800) == 1)
    }

    @Test func secureFieldKnowledgeComesFromTheAccessibilityResult() {
        let field = CGRect(x: 120, y: 300, width: 100, height: 20)
        #expect(WindowImageStorage.secureFields(of: Self.surface(accessibility: .fresh(AXSnapshot(nodes: [], secureFieldFrames: [field])))) == .known([field]))
        #expect(WindowImageStorage.secureFields(of: Self.surface(accessibility: .fresh(AXSnapshot(nodes: [], hasUnlocatedSecureField: true)))) == .unlocated)
        #expect(WindowImageStorage.secureFields(of: Self.surface(accessibility: .skipped("budget"))) == .unknown)
        #expect(WindowImageStorage.secureFields(of: Self.surface(accessibility: .fresh(AXSnapshot(nodes: [], truncations: [.nodeLimit])))) == .unknown)
    }

    @Test func onlyFreshlyRecognizedWindowsWithAPictureBecomeImageJobs() {
        #expect(WindowBatchIngest.job(for: Self.surface()) != nil)
        #expect(WindowBatchIngest.job(for: Self.surface(text: .reused(Self.text))) == nil)
        #expect(WindowBatchIngest.job(for: Self.surface(image: nil)) == nil)
        #expect(WindowBatchIngest.job(for: Self.surface(text: .failed)) == nil)
    }

    // MARK: - 入库

    @Test func windowImagesAreStoredRedactedAlignedWithTheirTextAndSecretsNeverReachTheFiles() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let ingest = WindowBatchIngest(bridge: ObservationBridge(store: store, origin: ObservationBridge.batchOrigin))
        let field = CGRect(x: 100, y: 350, width: 200, height: 20)  // 窗口内 y 0.833–0.9
        let surface = Self.surface(accessibility: .fresh(AXSnapshot(nodes: [], secureFieldFrames: [field])))
        try await ingest.receive(Self.batch([surface]))
        await ingest.waitUntilIdle()
        #expect(await ingest.statistics.stored == 1)
        guard case .image(let image, _, _) = try await store.observationImage(id: surface.id.uuidString, as: .owner) else {
            Issue.record("no image")
            return
        }
        #expect(image.width == 400 && image.height == 300)
        #expect(Self.value(image, 200, Int(0.425 * 300)) < 10)   // 密钥那一行
        #expect(Self.value(image, 200, Int(0.86 * 300)) < 10)    // 密码框
        #expect(Self.value(image, 200, 200) > 100)
        for file in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!.compactMap({ $0 as? URL }) {
            guard let data = try? Data(contentsOf: file) else { continue }
            #expect(data.range(of: Data(Self.secret.utf8)) == nil, "\(file.lastPathComponent)")
        }
    }

    @Test func aWindowWithAnUnlocatedPasswordFieldOrUnlocatedSecretIsWithheld() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let ingest = WindowBatchIngest(bridge: ObservationBridge(store: store, origin: ObservationBridge.batchOrigin))
        let unlocatedField = Self.surface(accessibility: .fresh(AXSnapshot(nodes: [], hasUnlocatedSecureField: true)))
        let noBoxes = Self.surface(text: .fresh(OCRResult(lines: [OCRLine(text: "token=\(Self.secret)", confidence: 0.9, box: nil)])))
        try await ingest.receive(Self.batch([unlocatedField, noBoxes]))
        await ingest.waitUntilIdle()
        #expect(await ingest.statistics.withheld == 2)
        #expect(try await store.statistics().images == 0)
        for id in [unlocatedField.id, noBoxes.id] {
            guard case .unavailable(.withheld) = try await store.observationImage(id: id.uuidString, as: .owner) else {
                Issue.record("expected withheld")
                continue
            }
        }
        // 文字照常入库。
        #expect(try await store.observation(id: unlocatedField.id.uuidString, as: .owner) != nil)
    }

    @Test func nothingIsStoredWhenImagesAreOffAndTheQueueIsBounded() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        var off = WindowBatchIngest.Options()
        off.storesImages = false
        let disabled = WindowBatchIngest(bridge: ObservationBridge(store: store, origin: ObservationBridge.batchOrigin), options: off)
        try await disabled.receive(Self.batch([Self.surface()]))
        await disabled.waitUntilIdle()
        #expect(try await store.statistics().images == 0)

        var tiny = WindowBatchIngest.Options()
        tiny.maxQueuedImages = 1
        tiny.maxQueuedBytes = Self.jpeg().count + 1
        let bounded = WindowBatchIngest(bridge: ObservationBridge(store: store, origin: ObservationBridge.batchOrigin), options: tiny)
        // 一批三张：队列只收得下一张（第一张可能已被取走处理，至少丢掉一张）。
        try await bounded.receive(Self.batch([Self.surface(), Self.surface(), Self.surface()], at: 10))
        await bounded.waitUntilIdle()
        let stats = await bounded.statistics
        #expect(stats.droppedImages >= 1 && stats.stored + stats.reused + stats.droppedImages == 3)
    }

    @Test func forgettingDropsQueuedPicturesAndErasedObservationsGetNoImage() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let ingest = WindowBatchIngest(bridge: ObservationBridge(store: store, origin: ObservationBridge.batchOrigin))
        await ingest.stop()
        try await ingest.receive(Self.batch([Self.surface()]))
        await ingest.waitUntilIdle()
        #expect(await ingest.queuedImages == 0)
        #expect(try await store.statistics().images == 0)
        // 停止之后文字照常入库。
        #expect(try await store.statistics().observations == 1)
    }
}

/// 采集侧：重新识别了文字的窗口把那份画面随批次交出；沿用文字的窗口不带画面。
@Suite("Window capture attaches pictures", .serialized)
struct WindowCaptureImageAttachmentTests {
    @Test func freshlyRecognizedWindowsCarryTheirPictureAndReusedOnesDoNot() async throws {
        let p = try WindowPipeline(attachesImages: true)
        defer { p.cleanup() }
        _ = await p.tick(.click, pointer: [CGPoint(x: 100, y: 100)])
        let first = try #require(await p.surface(window: 1))
        guard case .fresh = first.text else {
            Issue.record("expected fresh text")
            return
        }
        let image = try #require(first.image)
        #expect(ImageCodec.decode(image.jpeg) != nil && image.displayPixelHeight == 800)
        _ = await p.tick(.timer)
        let second = try #require(await p.surface(window: 1))
        if case .reused = second.text { #expect(second.image == nil) }
    }

    @Test func picturesAreNotAttachedUnlessAsked() async throws {
        let p = try WindowPipeline()
        defer { p.cleanup() }
        _ = await p.tick(.click, pointer: [CGPoint(x: 100, y: 100)])
        #expect(try #require(await p.surface(window: 1)).image == nil)
    }
}

/// 事后识别的窗口：补做识别之后，用同一张裁出的画面与它自己的识别结果入库。
@Suite("Deferred recognition stores pictures", .serialized)
struct DeferredImageStorageTests {
    @Test func aDeferredWindowGetsItsPictureAfterRecognitionAlignedWithTheWholeWindow() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let allowed = Harness.Gate()
        allowed.set(false)
        let p = try WindowPipeline(store: try AmaiDatabase(directory: directory), readsAccessibility: false, shouldRecognize: { allowed.isOpen })
        defer { p.cleanup() }
        await p.tick()
        await p.closeSegments()
        allowed.set(true)
        let report = await p.deferredRecognizer(storesImages: true).runOnce()
        #expect(report.recognized == 2 && report.imagesStored == 2 && report.imagesWithheld == 0)
        let editor = try #require(try await p.observations(window: 1).first)
        guard case .image(let image, _, _) = try await p.store.observationImage(id: editor.id, as: .owner) else {
            Issue.record("no image for the deferred window")
            return
        }
        // 与窗口完整范围同比例（编辑器 600×800 点，旧缓冲的帧是 1000×800 像素：一点一像素）。
        #expect(abs(Double(image.width) / Double(image.height) - Double(Scene.editor.frame.width / Scene.editor.frame.height)) < 0.02)
    }

    @Test func withoutTheSettingDeferredWindowsGetNoPicture() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let allowed = Harness.Gate()
        allowed.set(false)
        let p = try WindowPipeline(store: try AmaiDatabase(directory: directory), readsAccessibility: false, shouldRecognize: { allowed.isOpen })
        defer { p.cleanup() }
        await p.tick()
        await p.closeSegments()
        allowed.set(true)
        let report = await p.deferredRecognizer().runOnce()
        #expect(report.recognized == 2 && report.imagesStored == 0)
        #expect(try await p.store.statistics().images == 0)
    }
}
