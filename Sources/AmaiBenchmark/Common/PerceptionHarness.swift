import AmaiBridge
import AmaiCore
import AmaiPerception
import AmaiStore
import CoreGraphics
import CoreText
import Foundation

// 把场景喂给**正式的**窗口级采集：`CaptureTriggerLoop`（事件触发与调度）→ `ScreenCapturer`（窗口清单、窗口级排除、
// 变化检测、逐窗口 Apple Vision 识别、辅助功能预算）→ `WindowBatchIngest` / `ObservationBridge` → 主数据库。
//
// 模拟的只有操作系统这一侧：时钟、屏幕画面（按场景画出来的窗口）、窗口清单、输入事件计数、辅助功能读到的节点、
// 锁屏 / 安全输入 / 电源状态。装配方式与 `PerceptionCoordinator` 相同（同样的默认参数）。
// 没有覆盖的部分：真实的 ScreenCaptureKit 截图、`SystemAccessibilityTree` 遍历真实应用的树（这里直接给出节点）。

/// 场景的画面。
enum SceneRenderer {
    static func render(_ world: WorldState, display: Scenario.Display, scale: Double, clock: String) -> CGImage {
        let width = Int(display.width * scale), height = Int(display.height * scale)
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.16, green: 0.2, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let originX = display.x ?? 0
        func rect(_ r: CGRect) -> CGRect {
            CGRect(x: (r.minX - originX) * scale, y: Double(height) - r.maxY * scale, width: r.width * scale, height: r.height * scale)
        }
        // 从后到前画。
        for w in world.stacked.reversed() where (w.spec.display ?? world.scenario.displays[0].id) == display.id {
            let frame = world.frame(w)
            let dark = w.spec.dark == true
            let background = dark ? CGColor(gray: 0.13, alpha: 1) : CGColor(gray: 0.98, alpha: 1)
            let foreground = dark ? CGColor(gray: 0.92, alpha: 1) : CGColor(gray: 0.08, alpha: 1)
            ctx.setFillColor(background)
            ctx.fill(rect(frame))
            let bar = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: WorldState.titleBar)
            ctx.setFillColor(dark ? CGColor(gray: 0.22, alpha: 1) : CGColor(gray: 0.88, alpha: 1))
            ctx.fill(rect(bar))
            let size = (w.spec.fontSize ?? 14) * scale
            let titleFont = CTFontCreateWithName("PingFang SC" as CFString, 13 * scale, nil)
            let font = CTFontCreateWithName("PingFang SC" as CFString, size, nil)
            func draw(_ text: String, x: Double, top: Double, font: CTFont, color: CGColor, fontSize: Double) {
                // top：全局坐标里这一行的上沿。
                let baseline = Double(height) - (top * scale) - fontSize * 1.05
                SyntheticScreen.draw(ctx, text, font: font, x: (x - originX) * scale, y: baseline, color: color)
            }
            ctx.saveGState()
            ctx.clip(to: rect(frame))
            draw(w.spec.title, x: frame.minX + 14, top: frame.minY + 7, font: titleFont, color: foreground, fontSize: 13 * scale)
            for (i, line) in world.drawnLines(w).enumerated() {
                let box = WorldState.lineBox(i, text: line.text, in: w.spec)
                draw(line.text, x: frame.minX + box.minX * frame.width, top: frame.minY + box.minY * frame.height, font: font, color: foreground, fontSize: size)
            }
            if w.spec.composer == true {
                let box = WorldState.composerBox(in: w.spec)
                let r = CGRect(x: frame.minX + box.minX * frame.width, y: frame.minY + box.minY * frame.height, width: box.width * frame.width, height: box.height * frame.height)
                ctx.setStrokeColor(dark ? CGColor(gray: 0.5, alpha: 1) : CGColor(gray: 0.6, alpha: 1))
                ctx.setLineWidth(scale)
                ctx.stroke(rect(r))
                if !w.draft.isEmpty { draw(w.draft, x: r.minX + 10, top: r.minY + 10, font: font, color: foreground, fontSize: size) }
            }
            ctx.restoreGState()
        }
        // 菜单栏时钟：每分钟变一次，是变化检测应当忽略的噪声（它不属于任何窗口）。
        let clockFont = CTFontCreateWithName("PingFang SC" as CFString, 12 * scale, nil)
        SyntheticScreen.draw(ctx, clock, font: clockFont, x: Double(width) - 70 * scale, y: Double(height) - 18 * scale, color: CGColor(gray: 1, alpha: 1))
        return ctx.makeImage()!
    }
}

/// 模拟的操作系统一侧。所有读取都来自同一份 `WorldState`。
final class ScenarioWorld: AmaiClock, ScreenFrameSource, WindowListSource, WindowAccessibilityReading, FrontmostAppSource,
    IdleTimeSource, SecureInputDetector, CaptureBlocker, PowerProfileSource, EventCounterSource, @unchecked Sendable
{
    let scenario: Scenario
    private let lock = NSLock()
    private var world: WorldState
    private let start: Date
    private var elapsedMs = 0
    private var inputs: [(ms: Int, kind: String)] = []
    private var lastInputMs = 0
    private var lastKeyMs: Int?
    private var idleSinceMs: Int?
    private var axReads: [String: Int] = [:]
    private var renderNanos: UInt64 = 0
    private let clockFormatter: DateFormatter

    init(scenario: Scenario, start: Date) {
        self.scenario = scenario
        self.start = start
        world = WorldState(scenario)
        clockFormatter = DateFormatter()
        clockFormatter.dateFormat = "HH:mm"
        clockFormatter.timeZone = scenario.tz
    }

    var state: WorldState { lock.withLock { world } }
    var accessibilityReads: [String: Int] { lock.withLock { axReads } }
    var renderSeconds: Double { lock.withLock { Double(renderNanos) / 1e9 } }

    func advance(toMs ms: Int) { lock.withLock { elapsedMs = ms } }

    func apply(_ event: Scenario.Event, atMs ms: Int) {
        lock.withLock {
            world.apply(event)
            switch event.type {
            case "idle": idleSinceMs = ms
            case "active": idleSinceMs = nil; lastInputMs = ms
            case "focus", "send", "draft": lastInputMs = ms
            default: break
            }
        }
    }

    func addInput(_ kind: String, atMs ms: Int) {
        lock.withLock {
            inputs.append((ms, kind))
        }
    }

    // AmaiClock
    func now() -> Date { lock.withLock { start.addingTimeInterval(Double(elapsedMs) / 1000) } }
    func monotonicNanoseconds() -> UInt64 { lock.withLock { UInt64(elapsedMs) * 1_000_000 + 1_000_000_000 } }

    // EventCounterSource：系统计数每 500 ms 才更新一次（E1 实测）。
    func sample() -> EventCounterSample {
        lock.withLock {
            let visibleUntil = (elapsedMs / 500) * 500
            var s = EventCounterSample(mouseLocation: world.focused.map { w in
                let f = world.frame(w)
                return CGPoint(x: f.midX, y: f.midY)
            })
            for input in inputs where input.ms <= visibleUntil {
                switch input.kind {
                case "key": s.keyDown += 1
                case "click": s.leftMouseDown += 1
                case "scroll": s.scrollWheel += 1
                default: break
                }
            }
            return s
        }
    }

    // IdleTimeSource
    func secondsSinceLastInput() -> TimeInterval {
        lock.withLock {
            if let idle = idleSinceMs { return Double(elapsedMs - idle) / 1000 + 90 }
            let last = max(lastInputMs, inputs.last(where: { $0.ms <= elapsedMs })?.ms ?? 0)
            return max(0.5, Double(elapsedMs - last) / 1000)
        }
    }

    func secondsSinceLastKeyDown() -> TimeInterval? {
        lock.withLock {
            guard let last = inputs.last(where: { $0.kind == "key" && $0.ms <= elapsedMs })?.ms else { return 3600 }
            return Double(elapsedMs - last) / 1000
        }
    }

    func isSecureInputActive() -> Bool { lock.withLock { world.secureInput } }
    var isCaptureBlocked: Bool { lock.withLock { world.locked } }
    var currentProfile: PowerProfile { .performance }

    func frontmostApp() async -> FrontmostApp? {
        lock.withLock { world.focused.map { FrontmostApp(name: $0.spec.app, bundleId: $0.spec.bundleId, pid: $0.pid) } }
    }

    // WindowListSource
    func snapshot() throws -> WindowListSnapshot {
        lock.withLock {
            WindowListSnapshot(
                windows: world.stacked.map {
                    RawWindow(windowId: $0.numericId, pid: $0.pid, bundleId: $0.spec.bundleId, appName: $0.spec.app, title: $0.spec.title, frame: world.frame($0), layer: $0.spec.layer ?? 0)
                },
                displays: scenario.displays.map {
                    DisplayGeometry(displayId: $0.id, bounds: CGRect(x: $0.x ?? 0, y: 0, width: $0.width, height: $0.height))
                }
            )
        }
    }

    // ScreenFrameSource
    func captureAll(excludingBundleIds: Set<String>, targetHeight: Int, frontmostPid: pid_t?) async throws -> ScreenCapture {
        let (world, clock) = lock.withLock { (self.world, clockFormatter.string(from: start.addingTimeInterval(Double(elapsedMs) / 1000))) }
        let started = DispatchTime.now().uptimeNanoseconds
        let frames = scenario.displays.map { d in
            // 高分屏：原生是 2 倍；按请求的高度缩小，不放大。
            let scale = min(2.0, Double(targetHeight) / d.height)
            return CapturedFrame(image: SceneRenderer.render(world, display: d, scale: scale, clock: clock), displayId: d.id)
        }
        let spent = DispatchTime.now().uptimeNanoseconds - started
        lock.withLock { renderNanos += spent }
        return ScreenCapture(frames: frames, focusDisplayId: world.focused?.spec.display ?? scenario.displays[0].id)
    }

    // WindowAccessibilityReading
    func capture(of window: WindowInfo) async -> AXCapture {
        lock.withLock {
            guard let w = world.windows.first(where: { $0.numericId == window.windowId }), w.visible else { return .unavailable(.windowNotFound) }
            axReads[w.spec.id, default: 0] += 1
            return .snapshot(Self.accessibility(of: w, in: world, focused: world.focused?.spec.id == w.spec.id))
        }
    }

    /// 一个窗口的辅助功能节点：窗口标题、当前可见的每一行（带发言人的写成"某人说:…"）、只在树里有的节点、输入框。
    static func accessibility(of w: WorldState.WindowState, in world: WorldState, focused: Bool) -> AXSnapshot {
        guard w.spec.noAccessibility != true else {
            return AXSnapshot(nodes: [AXNode(role: "AXWindow", title: w.spec.title, frame: world.frame(w), depth: 0)], elapsedMs: 5)
        }
        let frame = world.frame(w)
        func global(_ box: CGRect) -> CGRect {
            CGRect(x: frame.minX + box.minX * frame.width, y: frame.minY + box.minY * frame.height, width: box.width * frame.width, height: box.height * frame.height)
        }
        var nodes = [AXNode(role: "AXWindow", title: w.spec.title, frame: frame, depth: 0, childCount: 1)]
        let drawn = world.drawnLines(w)
        for (i, line) in drawn.enumerated() {
            let box = WorldState.lineBox(i, text: line.text, in: w.spec)
            if let speaker = line.speaker {
                // 聊天消息所在的那一格：比识别出的那一行略大，文字带发言人。
                let cell = CGRect(x: 8 / frame.width, y: box.minY - 0.002, width: 1 - 16 / frame.width, height: box.height + 0.004)
                nodes.append(AXNode(role: "AXCell", description: "\(speaker)说:\(line.text)", frame: global(cell), depth: 2))
            } else {
                nodes.append(AXNode(role: "AXStaticText", value: line.text, frame: global(box), depth: 2))
            }
        }
        let extra = w.lines.filter { $0.axOnly == true }
        for (i, line) in extra.enumerated() {
            // 树里有、画面上没有单独一行的节点（工具栏、侧栏、折叠的列表）：排在标题栏的窄条里。
            let box = CGRect(x: Double(i % 40) / 40, y: 0, width: 1.0 / 40, height: WorldState.titleBar / frame.height)
            nodes.append(AXNode(role: "AXStaticText", value: line.text, frame: global(box), depth: 3))
        }
        if w.spec.composer == true {
            nodes.append(AXNode(role: "AXTextArea", value: w.draft.isEmpty ? nil : w.draft, frame: global(WorldState.composerBox(in: w.spec)), depth: 2, isFocused: focused))
        }
        let elapsed = w.spec.axMilliseconds ?? max(4, nodes.count / 20)
        return AXSnapshot(nodes: nodes, elapsedMs: elapsed)
    }
}

/// 包在正式识别器外面，用真实时钟量每次识别的耗时。
/// 采集器自己的计时用的是注入的时钟——评测里那是模拟时钟，识别期间不走，量出来是 0。
final class TimedRecognizer: TextRecognizer, @unchecked Sendable {
    private let inner: any TextRecognizer
    private let lock = NSLock()
    private var samples: [Double] = []

    init(_ inner: any TextRecognizer) { self.inner = inner }

    var milliseconds: [Double] { lock.withLock { samples } }

    func recognize(jpeg: Data) async throws -> OCRResult {
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            lock.withLock { samples.append(ms) }
        }
        return try await inner.recognize(jpeg: jpeg)
    }
}

/// 一批采集里一个窗口的记录（感知输出这一阶段的证据）。只留评分需要的文字与状态，不留画面。
public struct SurfaceRecord: Sendable {
    public var observationId: String
    public var windowId: UInt32?
    public var scope: String
    public var app: String?
    public var bundleId: String?
    public var title: String?
    public var focused: Bool
    public var displayId: UInt32?
    /// fresh / reused / skipped / failed / deferred
    public var ocrState: String
    public var ocrLines: [String]
    public var axState: String
    public var axNodes: [(role: String, text: String, focused: Bool)]

    init(_ s: CapturedSurface) {
        observationId = s.id.uuidString
        windowId = s.windowId
        scope = s.scope.rawValue
        app = s.appName
        bundleId = s.bundleId
        title = s.windowTitle
        focused = s.isFocused
        displayId = s.displayId
        switch s.text {
        case .fresh(let r): ocrState = "fresh"; ocrLines = r.lines.map(\.text)
        case .reused(let r): ocrState = "reused"; ocrLines = r.lines.map(\.text)
        case .skipped: ocrState = "skipped"; ocrLines = []
        case .failed: ocrState = "failed"; ocrLines = []
        case .deferred: ocrState = "deferred"; ocrLines = []
        }
        switch s.accessibility {
        case .fresh(let a): axState = "fresh"; axNodes = a.nodes.flatMap { n in n.texts.map { (n.role, $0, n.isFocused) } }
        case .reused(let a): axState = "reused"; axNodes = a.nodes.flatMap { n in n.texts.map { (n.role, $0, n.isFocused) } }
        case .skipped(let reason): axState = "skipped:\(reason)"; axNodes = []
        case .unavailable(let reason): axState = "unavailable:\(reason)"; axNodes = []
        }
    }
}

public struct BatchRecord: Sendable {
    public var id: String
    public var time: Date
    public var trigger: String
    public var skipReason: String?
    public var surfaces: [SurfaceRecord]
    /// 入库耗时（毫秒）：Bridge 的脱敏、L4 检测与主数据库写入。
    public var ingestMs: Double
}

/// 接在采集器后面：记下每一批，再交给正式的入库（`WindowBatchIngest`）。
actor RecordingBatchSink: CaptureBatchSink {
    private let inner: any CaptureBatchSink
    private(set) var records: [BatchRecord] = []

    init(inner: any CaptureBatchSink) { self.inner = inner }

    func receive(_ batch: CaptureBatch) async throws {
        let started = DispatchTime.now().uptimeNanoseconds
        try await inner.receive(batch)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        records.append(BatchRecord(
            id: batch.id.uuidString, time: batch.wallTime, trigger: batch.trigger.kind.rawValue, skipReason: batch.skipReason,
            surfaces: batch.surfaces.map(SurfaceRecord.init), ingestMs: ms
        ))
    }
}

/// 感知这一段的运行结果。
public struct PerceptionTrace: Sendable {
    public struct Tick: Sendable {
        public var time: Date
        public var trigger: String
        /// captured / skipped:<原因> / blocked / failed / backingOff
        public var outcome: String
        public var milliseconds: Double
    }

    public var ticks: [Tick] = []
    public var batches: [BatchRecord] = []
    public var windowStats = WindowCaptureStats()
    public var bridge = ObservationBridge.Statistics()
    public var triggerSignals: [String: Int] = [:]
    public var accessibilityReads: [String: Int] = [:]
    /// 原始缓冲（未脱敏，短期保留）的字节数。
    public var rawSpoolBytes: Int64 = 0
    /// 评测装置自己花掉的时间（画出合成画面）：不是被测代码的开销，报告资源时单独扣除。
    public var harnessSeconds: Double = 0
    /// 事后补做识别的感知数据条数，与补不回来的条数。
    /// 每次窗口识别的真实耗时（毫秒）。
    public var recognitionMilliseconds: [Double] = []
    public var deferredCompleted = 0
    public var deferredFailed = 0
    public var mode: String
}

/// 一段场景的入库过程：可以分段推进（多天的场景一天一天喂，中间穿插记忆生成，运行看不到"未来"的数据）。
protocol ScenarioFeed: Sendable {
    /// 推进到 `time` 为止（不含）。
    func advance(to time: Date) async throws
    /// 到目前为止采到内容的批次的时刻。
    func captureTimes() async -> [Date]
    func finish() async -> PerceptionTrace
}

/// 按场景驱动正式的采集与入库。
final class PerceptionSession: ScenarioFeed, @unchecked Sendable {
    /// 轮询周期（与 `CaptureTriggerConfiguration.default.pollInterval` 相同）。
    static let pollMs = 200

    private let scenario: Scenario
    private let range: (start: Date, end: Date)
    private let world: ScenarioWorld
    private let spoolRoot: URL
    private let spool: RawSpool
    private let database: AmaiDatabase
    private let frames: FrameStore
    private let bridge: ObservationBridge
    private let ingest: WindowBatchIngest
    private let sink: RecordingBatchSink
    private let capturer: ScreenCapturer
    private let triggers: CaptureTriggerLoop
    private let ticks = TickLog()
    private let recognizer = TimedRecognizer(VisionTextRecognizer())
    private let interval: TimeInterval
    private var pending: [(ms: Int, event: Scenario.Event)]
    private var ms = 0
    private var paused = false
    private var lastPausedTick: Int?
    private var focusedKey: String?

    /// `database` 是隔离目录里的主数据库。
    init(_ scenario: Scenario, database: AmaiDatabase, work: URL, storesImages: Bool = true) throws {
        self.scenario = scenario
        range = ScenarioTimeline.range(scenario)
        let world = ScenarioWorld(scenario: scenario, start: range.start)
        self.world = world
        spoolRoot = work.appendingPathComponent("raw", isDirectory: true)
        let spool = try RawSpool(root: spoolRoot, limits: .default, clock: world, timeZone: scenario.tz)
        self.spool = spool
        self.database = database
        frames = FrameStore(root: spoolRoot, clock: world, timeZone: scenario.tz) { bytes in try? await spool.noteExternalBytes(bytes) }

        var configuration = ScreenCaptureConfiguration.default
        if let interval = scenario.captureInterval { configuration.interval = interval }
        interval = configuration.interval
        // 排除名单：产品的默认名单，加上场景追加的。
        let exclusions = ExclusionListPolicy(excludedBundleIds: ExclusionListPolicy.defaultExcludedBundleIds.union(scenario.excludedBundleIds ?? []))
        bridge = ObservationBridge(store: database, origin: ObservationBridge.batchOrigin)
        var ingestOptions = WindowBatchIngest.Options()
        ingestOptions.storesImages = storesImages
        ingest = WindowBatchIngest(bridge: bridge, options: ingestOptions)
        let sink = RecordingBatchSink(inner: ingest)
        self.sink = sink

        var dependencies = ScreenCapturer.Dependencies(
            source: world, idle: world, secureInput: world, frontmost: world, policy: exclusions, blocker: world, power: world,
            spool: spool, frames: frames, clock: world
        )
        dependencies.windows = WindowCapture(
            list: world, privacy: WindowPrivacyPolicy(exclusions: exclusions),
            extraction: WindowCapture.Extraction(
                recognizer: recognizer, accessibility: world, sink: sink, attachesImages: storesImages
            )
        )
        let capturer = ScreenCapturer(configuration: configuration, dependencies: dependencies)
        self.capturer = capturer
        let ticks = ticks
        triggers = try CaptureTriggerLoop(
            configuration: CaptureTriggerConfiguration(screen: configuration),
            dependencies: .init(counters: world, power: world, blocker: world, clock: world),
            onRequest: { request in
                let started = DispatchTime.now().uptimeNanoseconds
                let outcome = await capturer.performTick(trigger: request.trigger, pointerEvents: request.pointerEvents)
                // 等这一批识别完并入库再继续：模拟时钟不随真实耗时前进，批次按顺序处理，结果可复现。
                await capturer.flushBatches()
                await ticks.add(.init(time: world.now(), trigger: request.trigger.kind.rawValue, outcome: Self.describe(outcome),
                                      milliseconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000))
            }
        )

        // 展开事件：持续输入（`until`）变成每 150 ms 一次。
        let start = range.start
        func offset(_ date: Date) -> Int { Int((date.timeIntervalSince(start) * 1000).rounded()) }
        var pending: [(ms: Int, event: Scenario.Event)] = []
        for (time, event) in ScenarioTimeline.ordered(scenario) {
            if ["key", "click", "scroll"].contains(event.type) {
                let from = offset(time), to = event.until.map { offset(scenario.time($0, day: event.day)) } ?? from
                for at in stride(from: from, through: to, by: 150) { world.addInput(event.type, atMs: at) }
            } else {
                pending.append((offset(time), event))
            }
        }
        self.pending = pending
    }

    func advance(to time: Date) async throws {
        let endMs = Int((min(time, range.end.addingTimeInterval(0.001)).timeIntervalSince(range.start) * 1000).rounded())
        while ms < endMs {
            world.advance(toMs: ms)
            while let next = pending.first, next.ms <= ms {
                pending.removeFirst()
                world.apply(next.event, atMs: ms)
            }
            let state = world.state
            if state.locked {
                // 锁屏期间没有采集请求（触发循环处于 suspended）：直接跳到下一个事件，不必逐拍空转。
                _ = await triggers.step()
                ms = max(ms + Self.pollMs, min(endMs, pending.first?.ms ?? endMs))
                continue
            }
            if state.paused != paused {
                paused = state.paused
                await capturer.setUserPaused(paused)
                await triggers.setUserPaused(paused)
            }
            // 焦点变化通知触发循环（产品里由 `AppActivationObserver` 与窗口清单给出）。
            let focus = state.focused
            let key = focus.map { "\($0.pid)|\($0.numericId)" }
            if key != focusedKey, let focus {
                let previousPid = focusedKey.flatMap { Int32($0.split(separator: "|")[0]) }
                if previousPid != focus.pid { await triggers.appActivated(pid: focus.pid) }
                await triggers.focusedWindowChanged(windowId: focus.numericId, pid: focus.pid)
            }
            focusedKey = key
            if paused {
                // 暂停期间产品按采集间隔写"已暂停"的占位（`PerceptionCoordinator.startPausedPlaceholders`）。
                if lastPausedTick.map({ ms - $0 >= Int(interval * 1000) }) ?? true {
                    lastPausedTick = ms
                    let outcome = await capturer.performTick()
                    await ticks.add(.init(time: world.now(), trigger: "timer", outcome: Self.describe(outcome), milliseconds: 0))
                }
            } else if await triggers.step() != nil {
                while await triggers.isCaptureInFlight { await Task.yield() }
            }
            ms += Self.pollMs
        }
        await capturer.flushBatches()
        await ingest.waitUntilIdle()
    }

    func captureTimes() async -> [Date] { await sink.records.filter { $0.skipReason == nil && !$0.surfaces.isEmpty }.map(\.time) }

    func finish() async -> PerceptionTrace {
        try? await advance(to: range.end.addingTimeInterval(1))
        await capturer.stop()
        await frames.finishSegment()
        await ingest.waitUntilIdle()
        // 事后识别（产品里的 `DeferredRecognizer`）：采集时没有当场识别的窗口（识别积压、机器忙）从原始缓冲补做，
        // 经同一个 Bridge 入库。评测里每批都等识别完才继续，正常情况下没有要补的；机器负载高时会有。
        var deferred = DeferredRecognizer.RunReport()
        var options = DeferredRecognizer.Options()
        options.dutyCycle = 1
        options.maxRecognitionsPerRun = 200
        let later = DeferredRecognizer(
            dependencies: .init(reader: SpoolReader(spool: spool, timeZone: scenario.tz), ocr: VisionTextRecognizer(), bridge: bridge, store: database, clock: world),
            options: options
        )
        for _ in 0..<20 {
            let report = await later.runOnce()
            deferred.recognized += report.recognized
            deferred.completed += report.completed
            deferred.failed += report.failed
            deferred.expired += report.expired
            if report.completed == 0, report.recognized == 0 { break }
        }
        var trace = PerceptionTrace(mode: "perception")
        trace.deferredCompleted = deferred.completed
        trace.deferredFailed = deferred.failed + deferred.expired
        trace.ticks = await ticks.all
        trace.batches = await sink.records
        trace.windowStats = await capturer.windowCaptureStats()
        trace.bridge = await bridge.statistics
        trace.triggerSignals = Dictionary(uniqueKeysWithValues: await triggers.stats.signals.map { ($0.key.rawValue, $0.value) })
        trace.accessibilityReads = world.accessibilityReads
        trace.harnessSeconds = world.renderSeconds
        trace.recognitionMilliseconds = recognizer.milliseconds
        trace.rawSpoolBytes = directoryBytes(spoolRoot)
        return trace
    }

    static func describe(_ outcome: CaptureTickOutcome) -> String {
        switch outcome {
        case .captured: "captured"
        case .skipped(let reason): "skipped:\(reason.rawValue)"
        case .blocked: "blocked"
        case .backingOff: "backingOff"
        case .failed: "failed"
        }
    }
}

func directoryBytes(_ url: URL) -> Int64 {
    var total: Int64 = 0
    if let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
        for case let file as URL in e { total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
    return total
}

actor TickLog {
    private(set) var all: [PerceptionTrace.Tick] = []
    func add(_ tick: PerceptionTrace.Tick) { all.append(tick) }
}

// MARK: - 直接入库

/// 不经过采集器，按构造生成窗口批次交给正式的 Bridge：文字识别与辅助功能读取视为完美。
/// 用在控制变量的压力实验（内容量扫到很大）与只评价 Bridge 之后各层的场合；报告里标明 `mode=direct`。
///
/// 采集时刻是确定的：每个改变画面的事件之后 1 秒一次，其余时间每个采集间隔一次。
final class DirectSession: ScenarioFeed, @unchecked Sendable {
    private let scenario: Scenario
    private let range: (start: Date, end: Date)
    private let bridge: ObservationBridge
    private let sink: RecordingBatchSink
    private var world: WorldState
    private var pending: ArraySlice<(time: Date, event: Scenario.Event)>
    private var seconds: ArraySlice<Int>
    private var contents: [String: String] = [:]

    init(_ scenario: Scenario, database: AmaiDatabase) {
        self.scenario = scenario
        range = ScenarioTimeline.range(scenario)
        bridge = ObservationBridge(store: database, origin: ObservationBridge.batchOrigin)
        sink = RecordingBatchSink(inner: bridge)
        world = WorldState(scenario)
        let ordered = ScenarioTimeline.ordered(scenario)
        pending = ordered[...]
        // 采集时刻：事件后 1 秒 + 定时。锁屏的时段在推进时跳过。
        let interval = scenario.captureInterval ?? 10
        var times = Set<Int>()
        var locked: [(Date, Date)] = []
        var lockStart: Date?
        for (time, event) in ordered {
            if event.type == "lock" { lockStart = time }
            if event.type == "unlock", let s = lockStart { locked.append((s, time)); lockStart = nil }
            if !["key", "click", "scroll", "lock"].contains(event.type) { times.insert(Int(time.timeIntervalSince(range.start).rounded(.up)) + 1) }
        }
        var t = 0.0
        while range.start.addingTimeInterval(t) <= range.end {
            let now = range.start.addingTimeInterval(t)
            if !locked.contains(where: { $0.0 <= now && now < $0.1 }) { times.insert(Int(t)) }
            t += interval
        }
        seconds = times.sorted()[...]
    }

    func advance(to time: Date) async throws {
        let exclusions = WindowPrivacyPolicy(excludedBundleIds: ExclusionListPolicy.defaultExcludedBundleIds.union(scenario.excludedBundleIds ?? []))
        while let second = seconds.first, range.start.addingTimeInterval(Double(second)) < time {
            seconds.removeFirst()
            let now = range.start.addingTimeInterval(Double(second))
            var trigger = "timer"
            while let next = pending.first, next.time <= now {
                pending.removeFirst()
                world.apply(next.event)
                if next.event.type == "focus" { trigger = "appSwitch" } else if ["append", "set", "send", "draft"].contains(next.event.type), trigger == "timer" { trigger = "visualChange" }
            }
            let id = CaptureBatch.makeId(at: now)
            let kind = CaptureTrigger.Kind(rawValue: trigger) ?? .timer
            let mono = UInt64(second) * 1_000_000_000 + 1
            if world.locked { continue }
            if world.paused || world.secureInput {
                try await sink.receive(CaptureBatch(id: id, wallTime: now, monoTime: mono, trigger: CaptureTrigger(kind),
                                                    idleSeconds: 1, skipReason: world.paused ? "userPaused" : "secureInput"))
                continue
            }
            var surfaces: [CapturedSurface] = []
            for (z, w) in world.stacked.enumerated() {
                let frame = world.frame(w)
                let raw = RawWindow(windowId: w.numericId, pid: w.pid, bundleId: w.spec.bundleId, appName: w.spec.app, title: w.spec.title, frame: frame)
                if case .excluded = exclusions.decision(for: raw) { continue }
                // 与采集器的 `WindowFilter` 相同：只有普通层的窗口单独成为一个面。
                if (w.spec.layer ?? 0) != 0 { continue }
                let drawn = world.drawnLines(w)
                var lines = drawn.enumerated().map { i, line -> OCRLine in
                    let b = WorldState.lineBox(i, text: line.text, in: w.spec)
                    return OCRLine(text: line.text, confidence: 0.98, box: OCRBox(x: b.minX, y: b.minY, width: b.width, height: b.height))
                }
                if w.spec.composer == true, !w.draft.isEmpty {
                    let b = WorldState.composerBox(in: w.spec)
                    lines.append(OCRLine(text: w.draft, confidence: 0.98, box: OCRBox(x: b.minX + 0.01, y: b.minY + 0.01, width: b.width * 0.8, height: b.height * 0.5)))
                }
                let content = lines.map(\.text).joined(separator: "\n") + "|" + w.lines.filter { $0.axOnly == true }.map(\.text).joined(separator: "\n")
                // 内容没变的窗口沿用上一次的识别结果（与采集器的 `reused` 相同的语义）。
                let unchanged = contents[w.spec.id] == content
                contents[w.spec.id] = content
                let focused = world.focused?.spec.id == w.spec.id
                let ax = ScenarioWorld.accessibility(of: w, in: world, focused: focused)
                surfaces.append(CapturedSurface(
                    id: UUID(), scope: .window, displayId: w.spec.display ?? scenario.displays[0].id, windowId: w.numericId,
                    appName: w.spec.app, bundleId: w.spec.bundleId, windowTitle: w.spec.title, isFocused: focused,
                    text: unchanged ? .reused(OCRResult(lines: lines)) : .fresh(OCRResult(lines: lines)),
                    window: WindowSurface(pid: w.pid, frame: frame, zOrder: z, visibleRegion: [frame], visibleFraction: world.visibleFraction(w.spec.id),
                                          imageState: unchanged ? .unchanged : .changed),
                    accessibility: w.spec.noAccessibility == true ? .skipped("none") : (unchanged ? .reused(ax) : .fresh(ax))
                ))
            }
            try await sink.receive(CaptureBatch(
                id: id, wallTime: now, monoTime: mono, trigger: CaptureTrigger(kind),
                idleSeconds: world.idle ? 300 : 2, surfaces: surfaces,
                displays: scenario.displays.map { CapturedDisplay(displayId: $0.id, bounds: CGRect(x: $0.x ?? 0, y: 0, width: $0.width, height: $0.height), pixelWidth: Int($0.width * 2), pixelHeight: Int($0.height * 2)) },
                keyIdleSeconds: world.idle ? 300 : 5
            ))
        }
    }

    func captureTimes() async -> [Date] { await sink.records.filter { $0.skipReason == nil && !$0.surfaces.isEmpty }.map(\.time) }

    func finish() async -> PerceptionTrace {
        try? await advance(to: range.end.addingTimeInterval(1))
        var trace = PerceptionTrace(mode: "direct")
        trace.batches = await sink.records
        trace.bridge = await bridge.statistics
        trace.ticks = trace.batches.map { .init(time: $0.time, trigger: $0.trigger, outcome: $0.skipReason.map { "skipped:\($0)" } ?? "captured", milliseconds: 0) }
        return trace
    }
}

/// 与产品相同配置的 Bridge（默认的脱敏规则与 L4 检测）。
enum AmaiBridgeAccess {
    static func bridge(_ database: AmaiDatabase) -> ObservationBridge {
        ObservationBridge(store: database, origin: ObservationBridge.batchOrigin)
    }
}
