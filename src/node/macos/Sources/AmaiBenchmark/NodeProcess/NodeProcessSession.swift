import Accelerate
import AmaiCore
import AmaiPerception
import CoreGraphics
import Foundation

/// 场景由另一个进程里的 Node 采集与封装。推进的规则、模拟的系统与 `PerceptionSession` 是同一份，差别只在被测的代码。
final class NodeProcessSession: ScenarioFeed, ScenarioDriven, @unchecked Sendable {
    private let node: NodeProcess
    private let range: (start: Date, end: Date)
    private let driver: ScenarioDriver
    private let world: ScenarioWorld
    private let sut: any SystemUnderTest
    private let spoolRoot: URL
    /// 到下一次让触发循环运行为止积下的通知。
    private var notices: [NodeProtocol.Notice] = []
    /// 上一次送去的窗口、显示器与前台应用：没有变化时不重送。
    private var desktop: NodeProtocol.Desktop?
    private var ticks: [PerceptionTrace.Tick] = []
    private var batches: [BatchRecord] = []

    /// Node 所在的进程：感知的资源消耗读它的。
    var pid: Int32 { node.pid }

    /// 返回时 Node 已经装配好、可以采集（识别器的预热也在其中）。
    init(_ scenario: Scenario, node program: NodeProgram, sut: any SystemUnderTest, work: URL, storesImages: Bool = true) async throws {
        range = ScenarioTimeline.range(scenario)
        let interval = scenario.captureInterval ?? ScreenCaptureConfiguration.default.interval
        driver = ScenarioDriver(scenario, interval: interval)
        world = driver.world
        self.sut = sut
        spoolRoot = work.appendingPathComponent("raw", isDirectory: true)
        node = try await NodeProcess.launch(program)
        let start = NodeProtocol.Start(
            startMs: NodeProtocol.milliseconds(range.start), timeZone: scenario.tz.identifier, intervalSeconds: interval,
            // 产品的默认名单由 Node 自己带着，这里只有场景追加的。
            excludedAppIds: (scenario.excludedBundleIds ?? []).sorted(), spoolDirectory: spoolRoot.path, storesImages: storesImages
        )
        guard case .started = try await node.perform("start", start).message else { throw NodeProcess.unexpected }
    }

    // MARK: 推进

    func advance(to time: Date) async throws {
        try await driver.advance(to: time, self)
        await sut.waitIngestIdle()
    }

    func setUserPaused(_ paused: Bool) { notices.append(.userPaused(paused)) }

    func appActivated(pid: Int32) { notices.append(.appActivated(pid: pid)) }

    func focusedWindowChanged(windowId: UInt32, pid: Int32) { notices.append(.focusedWindowChanged(windowId: windowId, pid: pid)) }

    func step() async throws { try await beat(isPlaceholderDue: false) }

    func capturePausedPlaceholder() async throws { try await beat(isPlaceholderDue: true) }

    /// 把这一刻系统的样子与积下的通知送去，等它引起的采集全部结束。
    private func beat(isPlaceholderDue: Bool) async throws {
        let counters = world.sample()
        let desktop = NodeProtocol.Desktop(try world.snapshot(), frontmost: await world.frontmostApp())
        let beat = NodeProtocol.Beat(
            ms: world.milliseconds, idleSeconds: world.secondsSinceLastInput(), keyIdleSeconds: world.secondsSinceLastKeyDown(),
            counters: .init(keyDown: counters.keyDown, leftMouseDown: counters.leftMouseDown, scrollWheel: counters.scrollWheel,
                            mouse: counters.mouseLocation.map { .init(x: $0.x, y: $0.y) }),
            isSecureInput: world.isSecureInputActive(), isLocked: world.isCaptureBlocked, desktop: desktop == self.desktop ? nil : desktop,
            notices: notices, isPlaceholderDue: isPlaceholderDue
        )
        (self.desktop, notices) = (desktop, [])
        guard case .beatDone(let ticks) = try await node.perform("beat", beat, serve: serve).message else { throw NodeProcess.unexpected }
        self.ticks += ticks.map { .init(time: world.now(), trigger: $0.trigger, outcome: $0.outcome, milliseconds: $0.milliseconds) }
    }

    // MARK: 答复

    private func serve(_ message: NodeProtocol.Message, _ body: Data) async throws {
        switch message {
        case .needScreen(let id, let targetHeight):
            let capture = try await world.captureAll(excludingBundleIds: [], targetHeight: targetHeight, frontmostPid: nil)
            let (shapes, pixels) = try BGRA.pack(capture.frames.map(\.image))
            let frames = zip(capture.frames, shapes).map { NodeProtocol.Screen.Frame(displayId: $0.displayId, width: $1.width, height: $1.height, stride: $1.stride) }
            try node.reply("screen", NodeProtocol.Screen(id: id, frames: frames, focusDisplayId: capture.focusDisplayId), body: pixels)
        case .needWindow(let id, let windowId, let maxHeight):
            let (shapes, pixels) = try BGRA.pack([world.capture(windowId: windowId, maxHeight: maxHeight)].compactMap { $0 })
            try node.reply("window", NodeProtocol.Window(id: id, image: shapes.first), body: pixels)
        case .needAccessibility(let id, let windowId):
            try node.reply("accessibility", NodeProtocol.Accessibility(id: id, reading: .init(world.accessibility(windowId: windowId))))
        case .batch(let id, let record, let sealed):
            try node.reply("stored", NodeProtocol.Stored(id: id, error: await store(record, sealed, body)))
        default:
            throw NodeProcess.unexpected
        }
    }

    /// 把一批交给被测系统入库。没有存进去时返回原因：采集器记一次入库失败，场景继续（与 `RecordingBatchSink` 抛错时相同）。
    private func store(_ record: NodeProtocol.Record, _ sealed: NodeProtocol.Sealed, _ body: Data) async -> String? {
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            let receipt = try await sut.submitSealed(try SUTSealedBatch(sealed, body))
            // 封装在 Node 里、上传与提交在这里，合起来与 `RecordingBatchSink` 量的是同一段。
            let ms = receipt.serverMilliseconds ?? sealed.milliseconds + Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            batches.append(BatchRecord(record, ingestMs: ms))
            return nil
        } catch {
            return "\(error)"
        }
    }

    // MARK: 取数

    func captureTimes() async -> [Date] { batches.filter { $0.skipReason == nil && !$0.surfaces.isEmpty }.map(\.time) }

    func finish() async throws -> PerceptionTrace {
        try await advance(to: range.end.addingTimeInterval(1))
        guard case .finished(let finished) = try await node.perform("finish", NodeProtocol.Nothing(), serve: serve).message else { throw NodeProcess.unexpected }
        await node.close()
        await sut.waitIngestIdle()
        var trace = PerceptionTrace(mode: "perception")
        trace.ticks = ticks
        trace.batches = batches
        trace.windowStats = WindowCaptureStats(finished.windows)
        trace.bridge = await sut.ingestStatistics()
        trace.triggerSignals = finished.signals
        trace.accessibilityReads = world.accessibilityReads
        trace.harnessSeconds = finished.receivingSeconds
        trace.recognitionMilliseconds = finished.recognitionMilliseconds
        trace.rawSpoolBytes = directoryBytes(spoolRoot)
        if node.isDebug { trace.notes.append("Node 的可执行文件是没有开优化的构建：它的耗时与资源读数没有意义。") }
        return trace
    }
}

// MARK: - 画面

/// Node 收到的像素：每像素四字节 BGRA，行与行之间没有空隙。
enum BGRA {
    struct Unreadable: Error {}

    /// 几张图依次排在一起。颜色不做转换，只换通道的次序，场景画了什么值就送什么值。
    static func pack(_ images: [CGImage]) throws -> (shapes: [NodeProtocol.ImageShape], pixels: Data) {
        let shapes = images.map { NodeProtocol.ImageShape(width: $0.width, height: $0.height, stride: $0.width * 4) }
        var pixels = Data(count: shapes.reduce(0) { $0 + $1.stride * $1.height })
        try pixels.withUnsafeMutableBytes { bytes in
            var offset = 0
            for (image, shape) in zip(images, shapes) {
                guard let space = image.colorSpace,
                      var format = vImage_CGImageFormat(
                          bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                      )
                else { throw Unreadable() }
                var buffer = vImage_Buffer(
                    data: bytes.baseAddress! + offset, height: vImagePixelCount(shape.height), width: vImagePixelCount(shape.width), rowBytes: shape.stride
                )
                guard vImageBuffer_InitWithCGImage(&buffer, &format, nil, image, vImage_Flags(kvImageNoAllocate)) == kvImageNoError else { throw Unreadable() }
                offset += shape.stride * shape.height
            }
        }
        return (shapes, pixels)
    }
}

// MARK: - 值的对应

extension NodeProtocol.Desktop {
    init(_ snapshot: WindowListSnapshot, frontmost app: FrontmostApp?) {
        windows = snapshot.windows.map {
            .init(id: $0.windowId, pid: $0.pid, appId: $0.bundleId, appName: $0.appName, title: $0.title, frame: .init($0.frame), layer: $0.layer)
        }
        displays = snapshot.displays.map { .init(id: $0.displayId, bounds: .init($0.bounds)) }
        frontmost = app.map { .init(id: $0.bundleId, name: $0.name, pid: $0.pid) }
    }
}

extension SUTSealedBatch {
    /// 按头里写明的长度切开消息的二进制部分。
    init(_ sealed: NodeProtocol.Sealed, _ body: Data) throws {
        var rest = body[...]
        func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= rest.count else { throw NodeProcessError.malformed("封装好的批次比说明的短") }
            defer { rest = rest.dropFirst(count) }
            return Data(rest.prefix(count))
        }
        self.init(
            protobuf: try take(sealed.protobufBytes),
            images: try sealed.images.map { Image(sha256: $0.sha256, contentType: $0.contentType, data: try take($0.bytes)) },
            redactions: sealed.report.redactions, withheldTexts: sealed.report.withheldTexts,
            truncatedAXContents: sealed.report.truncatedAxContents, deferredSurfaces: sealed.report.deferredSurfaces
        )
    }
}

extension BatchRecord {
    init(_ r: NodeProtocol.Record, ingestMs: Double) {
        self.init(
            id: r.id, time: Date(timeIntervalSince1970: Double(r.timeMs) / 1000), trigger: r.trigger, skipReason: r.skipReason,
            surfaces: r.surfaces.map(SurfaceRecord.init), ingestMs: ingestMs
        )
    }
}

extension SurfaceRecord {
    init(_ s: NodeProtocol.Record.Surface) {
        self.init(
            observationId: s.id, windowId: s.windowId, scope: s.scope, app: s.appName, bundleId: s.appId, title: s.title, focused: s.isFocused,
            displayId: s.displayId, ocrState: s.ocrState, ocrLines: s.ocrLines, axState: s.axState, axNodes: s.axTexts.map { ($0.role, $0.text, $0.isFocused) }
        )
    }
}

extension WindowCaptureStats {
    /// 识别与辅助功能的耗时不在其中：前者另有真实时钟量的一份，后者在评测里没有意义。
    init(_ w: NodeProtocol.Finished.Windows) {
        self.init()
        (batches, skipBatches, droppedBatches, discardedBatches, sinkFailures) = (w.batches, w.skipBatches, w.droppedBatches, w.discardedBatches, w.sinkFailures)
        (windowSurfaces, windowsPerBatch) = (w.windowSurfaces, w.windowsPerBatch)
        (ocrFresh, ocrReused, ocrBacklog, ocrDeferred, ocrDeferredShared) = (w.ocrFresh, w.ocrReused, w.ocrBacklog, w.ocrDeferred, w.ocrDeferredShared)
        (ocrUnrecoverable, ocrFailed) = (w.ocrUnrecoverable, w.ocrFailed)
        (axFresh, axReused, axBudgetSkipped, axUnpaired, axUnavailable) = (w.axFresh, w.axReused, w.axBudgetSkipped, w.axUnpaired, w.axUnavailable)
        (windowListFailures, discardedFrames) = (w.windowListFailures, w.discardedFrames)
    }
}
