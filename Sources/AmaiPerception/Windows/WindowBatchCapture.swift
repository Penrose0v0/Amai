import AmaiCore
import CoreGraphics
import Foundation
import os

// 窗口级批次采集的装配件：依赖、上限、统计，以及把"截到的窗口"变成批次的提取队列。
// 时序见 `ScreenCapturer.performTick` 的说明。

/// 读取一个窗口的辅助功能树。`AccessibilitySnapshotter` 的类型擦除；测试用假实现。
public protocol WindowAccessibilityReading: Sendable {
    func capture(of window: WindowInfo) async -> AXCapture
}

extension AccessibilitySnapshotter: WindowAccessibilityReading {
    public func capture(of window: WindowInfo) async -> AXCapture {
        await snapshot(of: window)
    }
}

/// 窗口级采集的上限。都是防失控用的，不是调优参数；触发时如实计数。
public struct WindowCaptureLimits: Sendable, Equatable {
    /// 一批最多处理多少个窗口（从最前面的开始）。
    public var maxWindowsPerBatch: Int
    /// 手里拿着画面、等着识别的批次数上限。超过后新来的批次不再保留画面：需要重新识别的窗口记为待事后识别
    ///（`TextExtraction.deferred`，原因 `backlog`），之后从旧原始缓冲里那一帧补做。
    /// 每个批次按显示器各持有一张截图（原始分辨率下每张二十多 MB），所以这个数同时是内存的上限。
    public var maxPendingRecognitionBatches: Int
    /// 队列的硬上限（含不带画面的批次）。超过后整批丢弃并计数：识别彻底卡住时不让队列无限增长。
    public var maxQueuedBatches: Int
    /// 一批里给"按预算"的窗口（非焦点、没有事件、状态没变）的辅助功能读取次数。
    public var maxBackgroundAXReads: Int
    /// 一批里读辅助功能的时间预算（秒）。用完后只读优先的窗口；用到两倍后这一批不再读。
    /// 读取发生在采集器返回之前，这个预算就是它给触发循环增加的最长等待的量级。
    public var axTimeBudget: TimeInterval
    public var changeDetection: WindowChangeDetector.Limits
    /// 送去识别的窗口图像的 JPEG 质量。
    public var jpegQuality: Double
    /// 按应用分档的辅助功能读取间隔，以及焦点窗口的间隔上限（`AccessibilityBudget.Configuration`）。
    public var accessibilityBudget: AccessibilityBudget.Configuration

    public init(
        maxWindowsPerBatch: Int = 24, maxPendingRecognitionBatches: Int = 3, maxQueuedBatches: Int = 16,
        maxBackgroundAXReads: Int = 2, axTimeBudget: TimeInterval = 0.4,
        changeDetection: WindowChangeDetector.Limits = .init(), jpegQuality: Double = 0.9,
        accessibilityBudget: AccessibilityBudget.Configuration = .init()
    ) {
        self.maxWindowsPerBatch = max(1, maxWindowsPerBatch)
        self.maxPendingRecognitionBatches = max(1, maxPendingRecognitionBatches)
        self.maxQueuedBatches = max(self.maxPendingRecognitionBatches, maxQueuedBatches)
        self.maxBackgroundAXReads = max(0, maxBackgroundAXReads)
        self.axTimeBudget = axTimeBudget
        self.changeDetection = changeDetection
        self.jpegQuality = jpegQuality
        self.accessibilityBudget = accessibilityBudget
    }
}

/// 采集器的窗口级部分所需的依赖。
///
/// 只给 `list` 与 `privacy` 时，采集器只做窗口级排除：被排除的窗口在截图上涂黑（写进旧原始缓冲的也是涂黑后的画面）。
/// 再给 `extraction`，才逐窗口提取并把批次交给下游。
public struct WindowCapture: Sendable {
    public var list: any WindowListSource
    public var privacy: WindowPrivacyPolicy
    public var filter: WindowFilter
    public var extraction: Extraction?

    public init(
        list: any WindowListSource, privacy: WindowPrivacyPolicy, filter: WindowFilter = WindowFilter(),
        extraction: Extraction? = nil
    ) {
        self.list = list
        self.privacy = privacy
        self.filter = filter
        self.extraction = extraction
    }

    public struct Extraction: Sendable {
        public var recognizer: any TextRecognizer
        /// 为 nil 时不读辅助功能（所有窗口记 `skipped("none")`）。
        public var accessibility: (any WindowAccessibilityReading)?
        public var sink: any CaptureBatchSink
        /// 返回 false 时不做文字识别（省电档、用户正在用助手）：需要重新识别的窗口照常入库，记为待事后识别
        ///（`TextExtraction.deferred`，原因 `deferred`），之后由 `DeferredRecognizer` 从旧原始缓冲里同一时刻的整屏画面补做。
        /// 这里的未脱敏画面本身不落盘、不延长持有：补做读的是旧原始缓冲里本来就保存的那一帧。
        /// **辅助功能不受它影响**：照常按规则读取（读不到的那一刻事后无法补回）。
        public var shouldRecognize: @Sendable () -> Bool
        public var limits: WindowCaptureLimits
        /// 接上之后先用一张空白小图调用一次识别器。Apple Vision 在进程内第一次识别要加载模型（十几秒）：
        /// 不预热的话，这段时间里截到的头几批会在队列里积压。
        public var warmsUpRecognizer: Bool
        /// 重新识别了文字的窗口，把送去识别的那份画面（`CapturedSurface.image`）随批次交给下游，由 Bridge 永久脱敏后入库。
        /// 关闭时（不保存画面）画面在识别后即丢弃，与之前相同。画面只在这一批交给下游的那次调用期间多留一会儿：
        /// 队列里持有画面的批次数仍受 `maxPendingRecognitionBatches` 限制。
        public var attachesImages: Bool

        public init(
            recognizer: any TextRecognizer, accessibility: (any WindowAccessibilityReading)?, sink: any CaptureBatchSink,
            shouldRecognize: @escaping @Sendable () -> Bool = { true }, limits: WindowCaptureLimits = WindowCaptureLimits(),
            warmsUpRecognizer: Bool = false, attachesImages: Bool = false
        ) {
            self.recognizer = recognizer
            self.accessibility = accessibility
            self.sink = sink
            self.shouldRecognize = shouldRecognize
            self.limits = limits
            self.warmsUpRecognizer = warmsUpRecognizer
            self.attachesImages = attachesImages
        }
    }
}

/// 窗口级采集的统计。只有数量与耗时。
public struct WindowCaptureStats: Sendable, Equatable {
    /// 交给下游的批次（含隐私跳过的占位批次）。
    public var batches = 0
    public var skipBatches = 0
    /// 队列到了硬上限、整批没有进队的次数。
    public var droppedBatches = 0
    /// 暂停、停止、改规则等控制操作之后被丢弃的批次。
    public var discardedBatches = 0
    /// 下游拒收（抛错）的批次。
    public var sinkFailures = 0
    public var windowSurfaces = 0
    /// 每批的窗口数（最近若干批）。
    public var windowsPerBatch: [Int] = []

    public var ocrFresh = 0
    public var ocrReused = 0
    /// 因积压推迟到事后识别的窗口（不再丢弃）。
    public var ocrBacklog = 0
    /// 因不允许做重活推迟到事后识别的窗口。
    public var ocrDeferred = 0
    /// 上面两项里，画面指纹与同一窗口更早一个待识别的面相同、直接指向它的（事后只识别一次）。
    public var ocrDeferredShared = 0
    /// 想推迟却找不到旧原始缓冲里对应的那一帧（那块显示器这一批没写进旧缓冲），只能记为跳过、没有文字的窗口。
    public var ocrUnrecoverable = 0
    public var ocrFailed = 0
    /// 每次识别的耗时，毫秒（最近若干次）。
    public var ocrMilliseconds: [Double] = []

    public var axFresh = 0
    public var axReused = 0
    public var axBudgetSkipped = 0
    public var axUnpaired = 0
    public var axUnavailable = 0
    /// 每次辅助功能读取的耗时，毫秒（最近若干次）。
    public var axMilliseconds: [Double] = []

    /// 窗口列表读不到、整批按隐私跳过的次数。
    public var windowListFailures = 0
    /// 涂黑或缩放失败、丢弃画面的次数。
    public var discardedFrames = 0

    public init() {}

    static let sampleLimit = 4096

    static func append<T>(_ value: T, to samples: inout [T]) {
        samples.append(value)
        if samples.count > sampleLimit { samples.removeFirst(samples.count - sampleLimit) }
    }
}

/// 采集器的控制代数，与提取队列共用：采集器暂停、停止、改规则时加一，队列里代数不符的批次不再处理、不交给下游。
final class CaptureEpoch: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: 0)

    var current: Int { value.withLock { $0 } }
    func set(_ next: Int) { value.withLock { $0 = next } }
}

/// 提取队列：把截到的窗口逐个识别文字，组装成 `CaptureBatch` 交给下游。
///
/// 文字识别慢（每个窗口几百毫秒），所以不在采集路径上做：采集器把一批的窗口画面放进这里就返回，这里按进队的顺序串行处理。
/// - 批次按顺序出队，一个批次交给下游时它的每个窗口都已经有了结果，或者明确标着待事后识别 / 跳过 / 失败。
/// - 现在识别不了（不允许做重活、积压时没有保留画面）的窗口不丢：记为待事后识别，指向旧原始缓冲里同一时刻的整屏画面。
/// - 变化检测（要不要重新识别）在这里、轮到这个批次时才做：这时前一个批次的结果已经交回，不会对同一张画面识别两次。
/// - 队列有界：见 `WindowCaptureLimits`。
/// - 采集器的控制代数变了（暂停、停止、改规则）之后，之前进队的批次整批丢弃，沿用的识别结果一并清空。
actor CaptureBatchAssembler {
    struct Window: @unchecked Sendable {
        let info: WindowInfo
        let surfaceId: UUID
        let fingerprint: ScreenFingerprint
        /// 窗口的画面（未脱敏，只在内存里）。因积压而不保留时为 nil（之后从旧原始缓冲补做）。`CGImage` 不可变，跨 actor 传递安全。
        var image: CGImage?
        /// 画面覆盖的范围（全局坐标）。
        let coverage: CGRect
        let accessibility: AccessibilityExtraction
    }

    struct Pending: Sendable {
        /// 批次的其余部分：显示器级的面已经齐了，窗口级的面在提取后补上。
        var batch: CaptureBatch
        var windows: [Window]
        let epoch: Int

        var holdsImages: Bool { windows.contains { $0.image != nil } }
    }

    private let extraction: WindowCapture.Extraction
    private let epoch: CaptureEpoch
    private let clock: any AmaiClock
    private let log = AmaiLog.logger("perception.windows")

    private var queue: [Pending] = []
    private var inFlightHoldsImages = false
    private var worker: Task<Void, Never>?
    private let warmUp: Task<Void, Never>?
    private var detector: WindowChangeDetector
    private var detectorEpoch: Int
    /// 每个窗口最近一个待事后识别的面：画面指纹没变的后续批次指向它，事后只识别一次。
    /// 与 `detector` 同生命周期（控制操作后清空，窗口离开屏幕时清掉）。
    private var deferredAnchors: [UInt32: DeferredAnchor] = [:]
    private(set) var stats = WindowCaptureStats()

    private struct DeferredAnchor {
        let surfaceId: UUID
        let fingerprint: ScreenFingerprint
        let recordedAt: UInt64
        var followers = 0
    }

    init(extraction: WindowCapture.Extraction, epoch: CaptureEpoch, clock: any AmaiClock) {
        self.extraction = extraction
        self.epoch = epoch
        self.clock = clock
        self.detector = WindowChangeDetector(limits: extraction.limits.changeDetection)
        self.detectorEpoch = epoch.current
        if extraction.warmsUpRecognizer {
            let recognizer = extraction.recognizer
            warmUp = Task(priority: .utility) {
                guard let context = CGContext(
                    data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ), let blank = context.makeImage(), let jpeg = try? JPEGEncoder.encode(blank, quality: 0.5) else { return }
                _ = try? await recognizer.recognize(jpeg: jpeg)
            }
        } else {
            warmUp = nil
        }
    }

    var queuedBatches: Int { queue.count }

    func submit(_ pending: Pending) {
        guard queue.count < extraction.limits.maxQueuedBatches else {
            stats.droppedBatches += 1
            log.error("batch queue is full (\(self.queue.count)); dropping a batch, \(self.stats.droppedBatches) dropped since start")
            return
        }
        var pending = pending
        let waiting = queue.count(where: \.holdsImages) + (inFlightHoldsImages ? 1 : 0)
        if waiting >= extraction.limits.maxPendingRecognitionBatches {
            // 识别跟不上：这一批不再保留画面。轮到它时，画面没变的窗口照常沿用，需要重新识别的记为积压。
            for index in pending.windows.indices { pending.windows[index].image = nil }
        }
        queue.append(pending)
        if worker == nil {
            worker = Task { await self.drain() }
        }
    }

    /// 等队列处理完。测试与停止时用。
    func waitUntilIdle() async {
        await warmUp?.value
        while let worker {
            await worker.value
        }
    }

    private func drain() async {
        // 识别器还在预热时等它：两边同时第一次调用，只会一起等模型加载。
        await warmUp?.value
        while !queue.isEmpty {
            let pending = queue.removeFirst()
            inFlightHoldsImages = pending.holdsImages
            await process(pending)
            inFlightHoldsImages = false
        }
        worker = nil
    }

    private func isCurrent(_ pending: Pending) -> Bool {
        pending.epoch == epoch.current
    }

    private func process(_ pending: Pending) async {
        guard isCurrent(pending) else {
            stats.discardedBatches += 1
            return
        }
        if detectorEpoch != pending.epoch {
            // 暂停、改规则之后重新开始：不把之前的识别结果带进之后的批次。
            detector.reset()
            deferredAnchors.removeAll()
            detectorEpoch = pending.epoch
        }
        let batch = pending.batch
        var surfaces = batch.surfaces
        for window in pending.windows {
            var text: TextExtraction
            var imageState = WindowSurface.ImageState.changed
            // 送去识别的那份画面：只有重新识别成功时才随批次交出（文字与画面出自同一张图）。
            var attached: CapturedImage?
            switch detector.planOCR(windowId: window.info.windowId, fingerprint: window.fingerprint, at: batch.monoTime) {
            case .reuse(let previous):
                text = .reused(previous)
                imageState = .unchanged
                stats.ocrReused += 1
            case .redo(let reason):
                if reason == .forcedRefresh { imageState = .unchanged }
                // 现在识别不了的（积压时画面没有保留、或不允许做重活）不丢：记为待事后识别，感知数据照常入库。
                guard let image = window.image else {
                    text = deferral(window, reason: "backlog", in: batch)
                    stats.ocrBacklog += 1
                    break
                }
                guard extraction.shouldRecognize() else {
                    text = deferral(window, reason: "deferred", in: batch)
                    stats.ocrDeferred += 1
                    break
                }
                let started = clock.monotonicNanoseconds()
                do {
                    let jpeg = try JPEGEncoder.encode(image, quality: extraction.limits.jpegQuality)
                    let recognized = try await extraction.recognizer.recognize(jpeg: jpeg)
                    guard isCurrent(pending) else {
                        stats.discardedBatches += 1
                        return
                    }
                    // 识别出的坐标相对于裁出的那张图；换成相对窗口完整范围的坐标，窗口移动、露出的部分变化后仍然成立。
                    let result = OCRResult(lines: recognized.lines.map { line in
                        OCRLine(
                            text: line.text, confidence: line.confidence,
                            box: line.box.map { $0.converted(from: window.coverage, to: window.info.frame).clampedToUnit }
                        )
                    })
                    detector.recordOCR(result, windowId: window.info.windowId, fingerprint: window.fingerprint, at: batch.monoTime)
                    if extraction.attachesImages {
                        let height = batch.displays.first { $0.displayId == window.info.displayId }?.pixelHeight ?? image.height
                        attached = CapturedImage(jpeg: jpeg, displayPixelHeight: height)
                    }
                    // 有了实时结果，之后的批次沿用它；不再指向更早那个待识别的面（它仍会被事后识别）。
                    deferredAnchors[window.info.windowId] = nil
                    text = .fresh(result)
                    stats.ocrFresh += 1
                    WindowCaptureStats.append(
                        Double(clock.monotonicNanoseconds() &- started) / 1_000_000, to: &stats.ocrMilliseconds
                    )
                } catch {
                    guard isCurrent(pending) else {
                        stats.discardedBatches += 1
                        return
                    }
                    // 没有交回结果：下一批仍会要求重新识别。
                    text = .failed
                    stats.ocrFailed += 1
                }
            }
            let info = window.info
            surfaces.append(CapturedSurface(
                id: window.surfaceId, scope: .window, displayId: info.displayId, windowId: info.windowId,
                appName: info.appName, bundleId: info.bundleId, windowTitle: info.title, isFocused: info.isFocused,
                text: text,
                window: WindowSurface(
                    pid: info.pid, frame: info.frame, layer: info.layer, zOrder: info.zOrder,
                    visibleRegion: info.visibleRegion, visibleFraction: info.visibleFraction,
                    imageState: imageState, imageCoverage: window.coverage
                ),
                accessibility: window.accessibility, image: attached
            ))
        }
        if batch.skipReason == nil {
            // 不在这一批里的窗口已经不在屏幕上：清掉它们的状态（连同缓存的文字）。
            let present = Set(pending.windows.map(\.info.windowId))
            detector.prune(keeping: present)
            deferredAnchors = deferredAnchors.filter { present.contains($0.key) }
        }
        guard isCurrent(pending) else {
            stats.discardedBatches += 1
            return
        }
        let complete = CaptureBatch(
            id: batch.id, wallTime: batch.wallTime, monoTime: batch.monoTime, trigger: batch.trigger,
            idleSeconds: batch.idleSeconds, skipReason: batch.skipReason, surfaces: surfaces,
            displays: batch.displays, excludedWindowCount: batch.excludedWindowCount, keyIdleSeconds: batch.keyIdleSeconds
        )
        do {
            try await extraction.sink.receive(complete)
            stats.batches += 1
            if batch.skipReason != nil {
                stats.skipBatches += 1
            } else {
                stats.windowSurfaces += pending.windows.count
                WindowCaptureStats.append(pending.windows.count, to: &stats.windowsPerBatch)
            }
        } catch {
            // 下游的失败不影响之后的批次；这一批不重试（它的画面已经不在了）。
            // 这一批里新记下的待识别的面没有入库：之后的批次不能指向它们。
            let rejected = Set(pending.windows.map(\.surfaceId))
            deferredAnchors = deferredAnchors.filter { !rejected.contains($0.value.surfaceId) }
            stats.sinkFailures += 1
            log.error("batch sink rejected a batch: \(String(describing: type(of: error)), privacy: .public); \(self.stats.sinkFailures) since start")
        }
    }

    /// 把一个现在识别不了的窗口记为待事后识别。补做读的是同一批里这块显示器写进旧原始缓冲的那一帧整屏画面。
    ///
    /// 同一个窗口、画面指纹与更早一个待识别的面相同（且没有超过沿用的上限）时指向它：事后只识别一次，结果一并填上。
    /// 找不到旧缓冲里的那一帧（这块显示器这一批没有写进旧缓冲）时无从补做，如实记为跳过。
    private func deferral(_ window: Window, reason: String, in batch: CaptureBatch) -> TextExtraction {
        let info = window.info
        guard let displayId = info.displayId,
              let display = batch.displays.first(where: { $0.displayId == displayId }),
              let rawRef = batch.surfaces.first(where: { $0.scope == .display && $0.displayId == displayId })?.rawRef
        else {
            stats.ocrUnrecoverable += 1
            return .skipped(reason)
        }
        var sameAs: UUID?
        if var anchor = deferredAnchors[info.windowId], anchor.fingerprint.isSameScreen(as: window.fingerprint),
           !extraction.limits.changeDetection.refreshDue(reuses: anchor.followers, elapsedNanoseconds: batch.monoTime &- anchor.recordedAt) {
            anchor.followers += 1
            deferredAnchors[info.windowId] = anchor
            sameAs = anchor.surfaceId
        }
        guard let deferred = DeferredRecognition.locate(
            reason: reason, rawRef: rawRef, coverage: window.coverage, visibleRegion: info.visibleRegion,
            display: display.bounds, sameAs: sameAs
        ) else {
            stats.ocrUnrecoverable += 1
            return .skipped(reason)
        }
        if sameAs == nil {
            deferredAnchors[info.windowId] = DeferredAnchor(
                surfaceId: window.surfaceId, fingerprint: window.fingerprint, recordedAt: batch.monoTime
            )
        } else {
            stats.ocrDeferredShared += 1
        }
        return .deferred(deferred)
    }
}
