import AmaiCore
import AmaiPerception
import AmaiStore
import CoreGraphics
import Foundation
import ImageIO
@testable import AmaiBridge
@testable import AmaiSealing

// 窗口级采集整条路径（触发 → 批次 → Bridge → 主数据库 → 检索）的测试夹具：
// 假的窗口列表、截图源、识别器、辅助功能读取；真的采集器、原始缓冲、视频分段、Bridge 与主数据库。

// MARK: - 屏幕上的窗口

/// 测试里的一个窗口。画面是一块纯色（灰度 `shade`）：换一个灰度就是"画面变了"，识别器按灰度给出文字。
struct StageWindow {
    var id: UInt32
    var pid: pid_t
    var bundle: String?
    var app: String
    var title: String?
    var frame: CGRect
    var shade: Int
    var layer = 0
}

/// 一块 1000×800 点的显示器与上面的窗口（从前到后）。窗口列表与截图都从这里产生，保持一致。
final class Stage: @unchecked Sendable {
    static let display = DisplayGeometry(displayId: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
    static let desktopShade = 20

    private let lock = NSLock()
    private var _windows: [StageWindow]
    private var _frontmostPid: pid_t?
    private var _listFails = false
    private var _listReads = 0
    /// 截图的像素相对点的倍数（模拟高分屏）。
    var pixelScale = 1

    init(_ windows: [StageWindow], frontmostPid: pid_t?) {
        _windows = windows
        _frontmostPid = frontmostPid
    }

    var windows: [StageWindow] { lock.withLock { _windows } }
    var frontmostPid: pid_t? { lock.withLock { _frontmostPid } }
    var listReads: Int { lock.withLock { _listReads } }

    func update(_ change: (inout [StageWindow]) -> Void) { lock.withLock { change(&_windows) } }
    func setShade(_ shade: Int, window id: UInt32) { update { ws in for i in ws.indices where ws[i].id == id { ws[i].shade = shade } } }
    func setFrontmost(_ pid: pid_t?) { lock.withLock { _frontmostPid = pid } }
    func setListFails(_ value: Bool) { lock.withLock { _listFails = value } }
    /// 把一个窗口提到最前面。
    func raise(_ id: UInt32) {
        update { ws in
            guard let index = ws.firstIndex(where: { $0.id == id }) else { return }
            ws.insert(ws.remove(at: index), at: 0)
        }
    }

    func snapshot() throws -> WindowListSnapshot {
        try lock.withLock {
            _listReads += 1
            if _listFails { throw WindowListError.unavailable }
            return WindowListSnapshot(
                windows: _windows.map {
                    RawWindow(
                        windowId: $0.id, pid: $0.pid, bundleId: $0.bundle, appName: $0.app, title: $0.title,
                        frame: $0.frame, layer: $0.layer
                    )
                },
                displays: [Self.display]
            )
        }
    }

    /// 当前画面：桌面上从后到前画出各个窗口。
    func image() -> CGImage {
        let (windows, scale) = lock.withLock { (_windows, pixelScale) }
        let width = Int(Self.display.bounds.width) * scale, height = Int(Self.display.bounds.height) * scale
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        func fill(_ rect: CGRect, _ shade: Int) {
            context.setFillColor(gray: CGFloat(shade) / 255, alpha: 1)
            let s = CGFloat(scale)
            context.fill(CGRect(x: rect.minX * s, y: CGFloat(height) - rect.maxY * s, width: rect.width * s, height: rect.height * s))
        }
        fill(Self.display.bounds, Self.desktopShade)
        for window in windows.reversed() where window.layer == 0 { fill(window.frame, window.shade) }
        return context.makeImage()!
    }
}

struct StageWindowList: WindowListSource {
    let stage: Stage
    func snapshot() throws -> WindowListSnapshot { try stage.snapshot() }
}

final class StageScreenSource: ScreenFrameSource, @unchecked Sendable {
    let stage: Stage
    private let lock = NSLock()
    private var _calls = 0
    private var _heights: [Int] = []
    private var _error: ScreenCaptureError?
    /// 截图期间执行（模拟截图进行中发生的事）。
    var duringCapture: (@Sendable () async -> Void)?

    init(stage: Stage) { self.stage = stage }

    var calls: Int { lock.withLock { _calls } }
    var requestedHeights: [Int] { lock.withLock { _heights } }
    func setError(_ error: ScreenCaptureError?) { lock.withLock { _error = error } }

    func captureAll(excludingBundleIds: Set<String>, targetHeight: Int, frontmostPid: pid_t?) async throws -> ScreenCapture {
        let error = lock.withLock { () -> ScreenCaptureError? in
            _calls += 1
            _heights.append(targetHeight)
            return _error
        }
        if let error { throw error }
        await duringCapture?()
        return ScreenCapture(frames: [CapturedFrame(image: stage.image(), displayId: 1)], focusDisplayId: 1)
    }
}

struct StageFrontmost: FrontmostAppSource {
    let stage: Stage
    func frontmostApp() async -> FrontmostApp? {
        guard let pid = stage.frontmostPid else { return nil }
        let window = stage.windows.first { $0.pid == pid }
        return FrontmostApp(name: window?.app, bundleId: window?.bundle, pid: pid)
    }
}

// MARK: - 图像工具

enum Pixels {
    /// 整张图的灰度（原点左上）。
    static func gray(_ image: CGImage) -> (values: [UInt8], width: Int, height: Int) {
        var values = [UInt8](repeating: 0, count: image.width * image.height)
        values.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )!
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return (values, image.width, image.height)
    }

    /// 一块区域（按图像的比例给出，0–1）里的最暗与最亮。
    static func range(_ image: CGImage, in unit: CGRect) -> (min: Int, max: Int) {
        let (values, width, height) = gray(image)
        var low = 255, high = 0
        let x0 = Int(unit.minX * CGFloat(width)), x1 = Int(unit.maxX * CGFloat(width))
        let y0 = Int(unit.minY * CGFloat(height)), y1 = Int(unit.maxY * CGFloat(height))
        for y in max(0, y0)..<min(height, y1) {
            for x in max(0, x0)..<min(width, x1) {
                let v = Int(values[y * width + x])
                low = min(low, v)
                high = max(high, v)
            }
        }
        return (low, high)
    }

    static func decode(jpeg: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

// MARK: - 识别器与辅助功能

/// 按画面的灰度给出文字：`texts[灰度]`。灰度取图里出现最多的非黑色调（被遮住的部分是纯黑）。
final class ShadeRecognizer: TextRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private var _texts: [Int: String]
    private var _calls = 0
    private var _sizes: [CGSize] = []
    private var _failing = false
    private var gate: CheckedContinuation<Void, Never>?
    private var _blocked = false
    private var _waiting = 0

    init(_ texts: [Int: String]) { _texts = texts }

    var calls: Int { lock.withLock { _calls } }
    /// 收到的图像尺寸（像素）。
    var sizes: [CGSize] { lock.withLock { _sizes } }
    func setText(_ text: String, shade: Int) { lock.withLock { _texts[shade] = text } }
    func setFailing(_ value: Bool) { lock.withLock { _failing = value } }

    /// 让之后的识别停住，直到 `release()`：模拟识别很慢。
    func block() { lock.withLock { _blocked = true } }
    var waiting: Int { lock.withLock { _waiting } }
    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            _blocked = false
            let waiting = gate
            gate = nil
            return waiting
        }
        continuation?.resume()
    }

    func recognize(jpeg: Data) async throws -> OCRResult {
        let blocked = lock.withLock { () -> Bool in
            _calls += 1
            if _blocked { _waiting += 1 }
            return _blocked
        }
        if blocked {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock { () -> Bool in
                    if !_blocked { return true }
                    gate = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        guard let image = Pixels.decode(jpeg: jpeg) else { throw CocoaError(.fileReadCorruptFile) }
        let (values, width, height) = Pixels.gray(image)
        var histogram: [Int: Int] = [:]
        for y in stride(from: 0, to: height, by: max(1, height / 16)) {
            for x in stride(from: 0, to: width, by: max(1, width / 16)) where values[y * width + x] > 8 {
                histogram[(Int(values[y * width + x]) + 5) / 10 * 10, default: 0] += 1
            }
        }
        let shade = histogram.max { $0.value < $1.value }?.key ?? 0
        let (text, failing) = lock.withLock { () -> (String, Bool) in
            _sizes.append(CGSize(width: width, height: height))
            return (_texts[shade] ?? "", _failing)
        }
        if failing { throw CocoaError(.featureUnsupported) }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return OCRResult(lines: lines.enumerated().map { index, line in
            OCRLine(text: String(line), confidence: 0.9, box: OCRBox(x: 0.1, y: 0.1 + 0.05 * Double(index), width: 0.6, height: 0.04))
        })
    }
}

/// 每个窗口一份写好的辅助功能结果；记录读了哪些窗口。
final class ScriptedAccessibility: WindowAccessibilityReading, @unchecked Sendable {
    private let lock = NSLock()
    private var captures: [UInt32: AXCapture] = [:]
    private var _reads: [UInt32] = []
    /// 读取期间执行（模拟读树的过程中用户切走了）。
    var duringRead: (@Sendable (UInt32) async -> Void)?

    var reads: [UInt32] { lock.withLock { _reads } }
    func reads(of id: UInt32) -> Int { lock.withLock { _reads.count { $0 == id } } }
    func set(_ capture: AXCapture, window id: UInt32) { lock.withLock { captures[id] = capture } }
    func setNodes(_ nodes: [AXNode], window id: UInt32, secure: [CGRect] = [], elapsedMs: Int = 0) {
        set(.snapshot(AXSnapshot(nodes: nodes, secureFieldFrames: secure, elapsedMs: elapsedMs)), window: id)
    }

    func capture(of window: WindowInfo) async -> AXCapture {
        let capture = lock.withLock { () -> AXCapture in
            _reads.append(window.windowId)
            return captures[window.windowId] ?? .unavailable(.windowNotFound)
        }
        await duringRead?(window.windowId)
        return capture
    }
}

func axText(_ value: String, _ frame: CGRect) -> AXNode {
    AXNode(role: "AXStaticText", value: value, frame: frame, depth: 1)
}

// MARK: - 下游

/// 包在 Bridge 外面：记下收到的批次，可以让它拒收。
actor RecordingSink: CaptureBatchSink {
    private let inner: (any CaptureBatchSink)?
    private(set) var batches: [CaptureBatch] = []
    private var failures = 0

    init(inner: (any CaptureBatchSink)?) { self.inner = inner }

    /// 之后的 n 批拒收。
    func failNext(_ count: Int) { failures = count }

    func receive(_ batch: CaptureBatch) async throws {
        if failures > 0 {
            failures -= 1
            throw CocoaError(.fileWriteUnknown)
        }
        batches.append(batch)
        try await inner?.receive(batch)
    }
}

// MARK: - 其余的假系统源

final class StageClock: AmaiClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    private var mono: UInt64 = 1_000_000_000

    init(_ date: Date = base) { self.date = date }

    func now() -> Date { lock.withLock { date } }
    func monotonicNanoseconds() -> UInt64 { lock.withLock { mono } }
    func advance(_ seconds: TimeInterval) {
        lock.withLock {
            date = date.addingTimeInterval(seconds)
            mono += UInt64(seconds * 1_000_000_000)
        }
    }
}

struct QuietIdle: IdleTimeSource { func secondsSinceLastInput() -> TimeInterval { 1 } }

final class SwitchableSecureInput: SecureInputDetector, @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    func set(_ value: Bool) { lock.withLock { active = value } }
    func isSecureInputActive() -> Bool { lock.withLock { active } }
}

struct NeverBlocked: CaptureBlocker { var isCaptureBlocked: Bool { false } }
struct FullPower: PowerProfileSource { var currentProfile: PowerProfile { .performance } }

/// 记下采集器交给观察者的画面（写进旧缓冲的就是这一张）。
actor FrameObserver: ScreenCaptureObserver {
    private(set) var latest: CGImage?
    private(set) var captures = 0
    /// 每次采集写进旧缓冲的画面（编码之前），按采集时刻。
    private(set) var written: [Date: CGImage] = [:]

    func didCapture(_ capture: ScreenCapture, fingerprints: [UInt32: ScreenFingerprint], frontmost: FrontmostApp?, at time: Date) async {
        latest = capture.frames.first?.image
        written[time] = capture.frames.first?.image
        captures += 1
    }

    func didNotCapture() async { latest = nil }
}

// MARK: - 整条路径

/// 默认的舞台：编辑器在左（焦点），阅读器在右，互不遮挡。
enum Scene {
    static let editor = StageWindow(
        id: 1, pid: 100, bundle: "com.example.editor", app: "Editor", title: "main.swift",
        frame: CGRect(x: 0, y: 0, width: 600, height: 800), shade: 60
    )
    static let reader = StageWindow(
        id: 2, pid: 200, bundle: "com.example.reader", app: "Reader", title: "Reading list",
        frame: CGRect(x: 600, y: 0, width: 400, height: 800), shade: 120
    )
    static let texts: [Int: String] = [
        60: "func captureFrame\nlet inventory = build()",
        80: "func captureFrame\nlet inventory = rebuilt()",
        120: "Reading list\n量子计算入门",
        140: "Reading list\n拓扑绝缘体综述",
        200: "private tab secret-contents",
    ]
}

struct WindowPipeline {
    let root: URL
    let stage: Stage
    let clock = StageClock()
    let source: StageScreenSource
    let recognizer: ShadeRecognizer
    let accessibility = ScriptedAccessibility()
    let secureInput = SwitchableSecureInput()
    let observer = FrameObserver()
    let spool: RawSpool
    let frames: FrameStore
    let store: AmaiDatabase
    let bridge: ObservationBridge
    let sink: RecordingSink
    let capturer: ScreenCapturer

    init(
        windows: [StageWindow] = [Scene.editor, Scene.reader], frontmostPid: pid_t? = 100,
        privacy: WindowPrivacyPolicy = WindowPrivacyPolicy(excludedBundleIds: []),
        limits: WindowCaptureLimits = WindowCaptureLimits(), configuration: ScreenCaptureConfiguration = .default,
        store: AmaiDatabase? = nil, extracting: Bool = true, readsAccessibility: Bool = true,
        shouldRecognize: @escaping @Sendable () -> Bool = { true }, attachesImages: Bool = false
    ) throws {
        root = try temporaryDirectory()
        stage = Stage(windows, frontmostPid: frontmostPid)
        source = StageScreenSource(stage: stage)
        recognizer = ShadeRecognizer(Scene.texts)
        let utc = TimeZone(identifier: "UTC")!
        let spool = try RawSpool(root: root, limits: .default, clock: clock, timeZone: utc)
        self.spool = spool
        frames = FrameStore(root: root, clock: clock, timeZone: utc) { bytes in try? await spool.noteExternalBytes(bytes) }
        self.store = try store ?? AmaiDatabase.inMemory()
        bridge = ObservationBridge(store: self.store, origin: ObservationBridge.batchOrigin)
        sink = RecordingSink(inner: bridge)
        var dependencies = ScreenCapturer.Dependencies(
            source: source, idle: QuietIdle(), secureInput: secureInput, frontmost: StageFrontmost(stage: stage),
            policy: ExclusionListPolicy(excludedBundleIds: []), blocker: NeverBlocked(), power: FullPower(),
            spool: spool, frames: frames, clock: clock
        )
        dependencies.observer = observer
        dependencies.windows = WindowCapture(
            list: StageWindowList(stage: stage), privacy: privacy,
            extraction: extracting ? WindowCapture.Extraction(
                recognizer: recognizer, accessibility: readsAccessibility ? accessibility : nil, sink: sink,
                shouldRecognize: shouldRecognize, limits: limits, attachesImages: attachesImages
            ) : nil
        )
        capturer = ScreenCapturer(configuration: configuration, dependencies: dependencies)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    /// 读这个夹具的旧原始缓冲（真的视频分段）。
    ///
    /// 注意：视频编码会让纯色的灰度整体偏移（实测 60 → 67、120 → 130），`ShadeRecognizer` 按灰度给文字，
    /// 读真分段时认不出原来的灰度。要核对识别出的文字时用 `exactFrames`。
    var spoolReader: SpoolReader { SpoolReader(spool: spool, timeZone: TimeZone(identifier: "UTC")!) }

    /// 与旧缓冲里同一帧**像素相同**的读取器：按位置找到那一批，交出采集器写进旧缓冲之前的那张画面（未经视频编码）。
    /// 那一帧在真的旧缓冲里不存在（过期、删除、还在写入）时如实返回真读取器的结果。
    var exactFrames: ExactFrameReader { ExactFrameReader(real: spoolReader, sink: sink, observer: observer) }

    /// 事后识别：读这个夹具的旧原始缓冲（缺省用 `exactFrames`），写进同一个主数据库、经同一个 Bridge。
    func deferredRecognizer(
        reader: (any PerceptionReading)? = nil, ocr: (any TextRecognizer)? = nil,
        shouldRun: @escaping @Sendable () -> Bool = { true },
        isExcluded: @escaping @Sendable (PrivacyContext) -> Bool = { _ in false }, storesImages: Bool = false,
        configure: (inout DeferredRecognizer.Options) -> Void = { _ in }
    ) -> DeferredRecognizer {
        var options = DeferredRecognizer.Options()
        options.dutyCycle = 1
        configure(&options)
        return DeferredRecognizer(
            dependencies: .init(
                reader: reader ?? exactFrames, ocr: ocr ?? recognizer, sink: bridge, sealer: bridge.sealer, clock: clock,
                shouldRun: shouldRun, isExcluded: isExcluded, storesImages: storesImages
            ),
            options: options
        )
    }

    /// 收尾视频分段：写入中的分段读不出帧（`.pending`）。
    func closeSegments() async { await frames.finishSegment() }

    /// 一次采集，并等这一批识别完、交给下游。时钟先走 `after` 秒。
    @discardableResult
    func tick(
        _ kind: CaptureTrigger.Kind = .timer, detail: String? = nil, pointer: [CGPoint] = [], after seconds: TimeInterval = 2
    ) async -> CaptureTickOutcome {
        let outcome = await capture(kind, detail: detail, pointer: pointer, after: seconds)
        await capturer.flushBatches()
        return outcome
    }

    /// 一次采集，不等识别。
    @discardableResult
    func capture(
        _ kind: CaptureTrigger.Kind = .timer, detail: String? = nil, pointer: [CGPoint] = [], after seconds: TimeInterval = 2
    ) async -> CaptureTickOutcome {
        clock.advance(seconds)
        return await capturer.performTick(
            trigger: CaptureTrigger(kind, detail: detail),
            pointerEvents: pointer.map { CaptureRequest.PointerEvent(kind: kind, location: $0, monoTime: clock.monotonicNanoseconds()) }
        )
    }

    /// 最近一批里某个窗口的面。
    func surface(window id: UInt32, in batch: CaptureBatch? = nil) async -> CapturedSurface? {
        let batches = await sink.batches
        return (batch ?? batches.last)?.surfaces.first { $0.scope == .window && $0.windowId == id }
    }

    /// 主数据库里某个窗口的全部感知数据，从旧到新。
    func observations(window id: UInt32) async throws -> [ObservationDetail] {
        var result: [ObservationDetail] = []
        for batch in await sink.batches {
            for surface in batch.surfaces where surface.scope == .window && surface.windowId == id {
                if let detail = try await store.observation(id: surface.id.uuidString, as: .owner) { result.append(detail) }
            }
        }
        return result
    }
}

struct ExactFrameReader: PerceptionReading {
    let real: SpoolReader
    let sink: RecordingSink
    let observer: FrameObserver

    func events(after: Date, until: Date) async throws -> [PerceptionEvent] { try await real.events(after: after, until: until) }

    func frame(payloadRef: String, frameIndex: Int, maxHeight: Int) async -> FrameAvailability {
        let availability = await real.frame(payloadRef: payloadRef, frameIndex: frameIndex, maxHeight: maxHeight)
        guard case .available = availability else { return availability }
        let ref = "\(payloadRef)#\(frameIndex)"
        guard let batch = await sink.batches.first(where: { $0.surfaces.contains { $0.scope == .display && $0.rawRef == ref } }),
              let image = await observer.written[batch.wallTime],
              let jpeg = try? JPEGEncoder.encode(image, quality: 0.95)
        else { return .expired }
        return .available(jpeg)
    }
}

/// 目录下所有文件的字节里是否出现某段文字。
func filesContain(_ text: String, in directory: URL) throws -> Bool {
    for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
        if try Data(contentsOf: url).range(of: Data(text.utf8)) != nil { return true }
    }
    return false
}

/// 等到条件成立（最多两秒）。
func waitUntil(_ condition: @Sendable () async -> Bool) async {
    for _ in 0..<400 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}
