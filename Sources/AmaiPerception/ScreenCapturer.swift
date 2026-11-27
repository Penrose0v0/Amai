import AmaiCore
import CoreGraphics
import Foundation
import os

/// 一次 tick 的结果，供测试与状态显示使用。
public enum CaptureTickOutcome: Equatable, Sendable {
    /// 每块成功截到的显示器一个事件，按显示器编号排序。
    case captured([UUID])
    case skipped(SkipReason)
    case blocked(BlockReason)
    case backingOff(until: Date)
    case failed(ScreenCaptureError)
}

public enum BlockReason: String, Sendable, Equatable {
    case systemState
    case powerProfile
    /// 截图进行中采集被暂停、停止、分段被收尾（删除数据前）或隐私规则改变：这次截到的画面丢弃。
    case interrupted
}

public struct ScreenCaptureStats: Sendable, Equatable {
    /// 已捕获的帧数（多显示器时每块屏幕各算一帧）。
    public var captured = 0
    /// 已捕获帧中被画面指纹（dHash + 文字网格）判定与同一显示器上一帧相同的数量（仍编码进视频，仅作提示）。
    public var duplicates = 0
    /// 最近一次成功采集到的显示器数量。
    public var displays = 0
    public var skipped = 0
    public var failures = 0
    public var consecutiveFailures = 0
    public var lastCaptureAt: Date?
    public var lastError: ScreenCaptureError?
    public var permissionDenied = false

    public init() {}
}

/// 定时截图采集器（ADR-0002：Dayflow 风格）。
///
/// 每个 tick：系统状态 → 电源档位 → 退避 → 隐私策略 → 截取所有显示器 → 各屏画面指纹 → 各自追加进视频分段 → 索引。
/// 所有帧都编码（相邻相似帧由编码器压缩）；去重结果只作为元数据提示抽取层。
/// 去重按显示器独立进行：一块屏幕在播放视频不会让另一块静止屏幕的帧被当作"有变化"。
/// 省电档只拉长间隔，仍然采集所有显示器。
/// 所有系统 I/O 经协议注入，`performTick()` 可在测试中直接驱动。
///
/// **窗口级采集**（`Dependencies.windows`，ADR-0013）在同一个 tick 里完成，时序是：
///
/// 1. 取窗口列表、逐窗口做隐私判定（读不到列表：整次跳过，只留原因）；
/// 2. 截取各显示器；被排除窗口的可见区域在截图上涂黑（涂不了：丢弃这张画面）——**此后的每一步用的都是涂黑后的画面**；
/// 3. 逐窗口裁剪、算指纹；读辅助功能树（焦点窗口优先，其余按变化与预算），读完核对焦点没有变；
/// 4. 显示器的画面缩到 `targetHeight`，照旧写进视频分段与索引（旧抽取管线仍在使用）；
/// 5. 把这一批的窗口画面交给提取队列（`CaptureBatchAssembler`），**然后返回**。
///
/// 文字识别不在返回之前做：它在提取队列里串行执行，做完后批次才交给下游。所以 `performTick` 返回时，
/// 截图、旧缓冲的写入与辅助功能读取已经完成，文字识别与批次的交付还没有。
/// 触发循环在返回之前不发下一个请求；第 3 步的辅助功能读取有时间预算（`WindowCaptureLimits.axTimeBudget`），
/// 是这条路径上唯一会明显拉长一次 tick 的部分。
public actor ScreenCapturer {
    public struct Dependencies: Sendable {
        public var source: any ScreenFrameSource
        public var idle: any IdleTimeSource
        public var secureInput: any SecureInputDetector
        public var frontmost: any FrontmostAppSource
        public var policy: any PrivacyPolicy
        public var blocker: any CaptureBlocker
        public var power: any PowerProfileSource
        public var spool: RawSpool
        public var frames: FrameStore
        public var clock: any AmaiClock
        /// 每次 tick 的结果通知对象（交互式屏幕读取据此复用最新画面）。
        public var observer: (any ScreenCaptureObserver)?
        /// 始终从画面中抠掉的应用（不参与"前台是被排除应用则跳过"的判定）。用于 Amai 自己的窗口：
        /// 聊天面板浮在别的应用上面时，不应被录进原始缓冲。
        public var alwaysExcludedBundleIds: Set<String> = []
        /// 窗口级的排除与采集。为 nil 时与窗口无关：整屏截图原样写入（重构前的行为）。
        public var windows: WindowCapture?

        public init(
            source: any ScreenFrameSource,
            idle: any IdleTimeSource,
            secureInput: any SecureInputDetector,
            frontmost: any FrontmostAppSource,
            policy: any PrivacyPolicy,
            blocker: any CaptureBlocker,
            power: any PowerProfileSource,
            spool: RawSpool,
            frames: FrameStore,
            clock: any AmaiClock = SystemClock()
        ) {
            self.source = source
            self.idle = idle
            self.secureInput = secureInput
            self.frontmost = frontmost
            self.policy = policy
            self.blocker = blocker
            self.power = power
            self.spool = spool
            self.frames = frames
            self.clock = clock
        }
    }

    /// 截图失败后的退避序列（秒），参考 Dayflow。
    public static let failureBackoff: [TimeInterval] = [60, 120, 300, 600]

    private var deps: Dependencies
    private var config: ScreenCaptureConfiguration
    private let log = AmaiLog.logger("perception.screen")

    private var loop: Task<Void, Never>?
    private var userPaused = false
    /// 控制操作的计数：暂停、停止、收尾分段、更换隐私规则。本类型是 actor，一次 tick 在 `await` 截图或写入时挂起，
    /// 这些操作可以插进来执行；tick 恢复后比对计数，变了就不再写入这次的画面（否则暂停之后还会写下一帧并打开新分段）。
    private var controlGeneration = 0 {
        didSet {
            // 提取队列里已经排着的批次凭这个代数判断自己是否还作数；沿用的辅助功能结果不带过这些操作。
            epoch.set(controlGeneration)
            axDetector.reset()
        }
    }
    private let epoch = CaptureEpoch()
    private var assembler: CaptureBatchAssembler?
    /// 只用它的辅助功能一半：读取紧跟截图，在这里规划；文字识别的规划在提取队列里。
    private var axDetector = WindowChangeDetector()
    private var axBudget = AccessibilityBudget()
    private var windowStats = WindowCaptureStats()
    /// 每块显示器上一帧的哈希与事件 id，用于独立去重。
    private var lastFrames: [UInt32: (fingerprint: ScreenFingerprint, eventId: UUID)] = [:]
    private var backoffUntil: Date?

    public private(set) var stats = ScreenCaptureStats()
    public var isRunning: Bool { loop != nil }
    public var isUserPaused: Bool { userPaused }

    public init(configuration: ScreenCaptureConfiguration, dependencies: Dependencies) {
        self.config = configuration
        self.deps = dependencies
        if let extraction = dependencies.windows?.extraction {
            assembler = CaptureBatchAssembler(extraction: extraction, epoch: epoch, clock: dependencies.clock)
            axDetector = WindowChangeDetector(limits: extraction.limits.changeDetection)
            axBudget = AccessibilityBudget(configuration: extraction.limits.accessibilityBudget)
        }
    }

    // MARK: - Control

    public func start() {
        guard loop == nil else { return }
        log.info("screen capturer starting, interval=\(self.config.interval)s height=\(self.config.targetHeight)")
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                _ = await self.performTick()
                let interval = await self.effectiveInterval()
                guard interval.isFinite else {
                    try? await Task.sleep(for: .seconds(self.config.interval))
                    continue
                }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    public func stop() async {
        controlGeneration += 1
        loop?.cancel()
        loop = nil
        lastFrames.removeAll()
        await deps.frames.finishSegment()
        log.info("screen capturer stopped")
    }

    public func setUserPaused(_ paused: Bool) async {
        userPaused = paused
        if paused {
            controlGeneration += 1
            lastFrames.removeAll()
            await deps.frames.finishSegment()
        }
    }

    /// 结束所有显示器的视频分段（删除时间段前调用，让分段可被整段删除）。
    public func closeSegment() async {
        controlGeneration += 1
        lastFrames.removeAll()
        await deps.frames.finishSegment()
    }

    public func updateConfiguration(_ configuration: ScreenCaptureConfiguration) throws {
        try configuration.validate()
        config = configuration
    }

    public func updatePolicy(_ policy: any PrivacyPolicy) {
        controlGeneration += 1
        deps.policy = policy
    }

    /// 更换窗口级的排除规则。进行中与排队中的批次按旧规则截的图，一并丢弃。
    public func updateWindowPrivacy(_ policy: WindowPrivacyPolicy) {
        controlGeneration += 1
        deps.windows?.privacy = policy
    }

    /// 接上（或摘掉）窗口级采集。进行中与排队中的批次丢弃。
    public func setWindowCapture(_ windows: WindowCapture?) {
        controlGeneration += 1
        deps.windows = windows
        assembler = nil
        if let extraction = windows?.extraction {
            assembler = CaptureBatchAssembler(extraction: extraction, epoch: epoch, clock: deps.clock)
            axDetector = WindowChangeDetector(limits: extraction.limits.changeDetection)
            if axBudget.configuration != extraction.limits.accessibilityBudget {
                axBudget = AccessibilityBudget(configuration: extraction.limits.accessibilityBudget)
            }
        }
    }

    /// 窗口级采集的统计（只有数量与耗时）。
    public func windowCaptureStats() async -> WindowCaptureStats {
        var merged = await assembler?.stats ?? WindowCaptureStats()
        merged.axFresh = windowStats.axFresh
        merged.axReused = windowStats.axReused
        merged.axBudgetSkipped = windowStats.axBudgetSkipped
        merged.axUnpaired = windowStats.axUnpaired
        merged.axUnavailable = windowStats.axUnavailable
        merged.axMilliseconds = windowStats.axMilliseconds
        merged.windowListFailures = windowStats.windowListFailures
        merged.discardedFrames = windowStats.discardedFrames
        return merged
    }

    /// 等已经排队的批次识别完并交给下游。停止之前想把手里的批次送完时调用（停止本身会丢弃它们）。
    public func flushBatches() async {
        await assembler?.waitUntilIdle()
    }

    /// 当前档位下的实际间隔。`paused` 档返回无穷大。
    public func effectiveInterval() -> TimeInterval {
        config.interval * deps.power.currentProfile.intervalMultiplier
    }

    // MARK: - Tick

    /// 锁屏、睡眠或电源档位暂停采集时调用：之后不会再有 tick 来收尾，所以在这里结束写入中的分段、清掉去重状态，
    /// 并让交互式读取丢掉手里的"最新画面"。定时模式下每个被阻止的 tick 做的就是这些。
    public func suspend() async {
        controlGeneration += 1
        lastFrames.removeAll()
        await deps.frames.finishSegment()
        await deps.observer?.didNotCapture()
    }

    /// 做一次采集。`trigger` 是这次采集的原因：定时模式下恒为 `.timer`，事件模式下由 `CaptureTriggerLoop` 给出。
    /// `pointerEvents` 是并入这次采集的点击 / 滚动及其位置，用来判断事件落在哪个窗口上。
    @discardableResult
    public func performTick(
        trigger: CaptureTrigger = CaptureTrigger(.timer), pointerEvents: [CaptureRequest.PointerEvent] = []
    ) async -> CaptureTickOutcome {
        if deps.blocker.isCaptureBlocked {
            // 睡眠 / 锁屏期间关掉分段，文件立即可读，也不让写入器跨越睡眠。
            await deps.frames.finishSegment()
            lastFrames.removeAll()
            await deps.observer?.didNotCapture()
            return .blocked(.systemState)
        }
        let profile = deps.power.currentProfile
        guard profile.capturesScreen else {
            await deps.frames.finishSegment()
            await deps.observer?.didNotCapture()
            return .blocked(.powerProfile)
        }
        let now = deps.clock.now()
        if let until = backoffUntil, now < until {
            return .backingOff(until: until)
        }

        let frontmost = await deps.frontmost.frontmostApp()
        let context = CaptureContext(
            frontmostBundleId: frontmost?.bundleId,
            frontmostAppName: frontmost?.name,
            secureInputActive: deps.secureInput.isSecureInputActive(),
            userPaused: userPaused
        )
        let idle = deps.idle.secondsSinceLastInput()
        let keyIdle = deps.idle.secondsSinceLastKeyDown()

        if case .skip(let reason) = deps.policy.decision(for: context) {
            return await skipTick(reason, trigger: trigger, idle: idle, at: now)
        }

        // 窗口清单在截图之前取：哪些窗口必须涂黑要先知道。读不到就无从确认屏幕上没有需要排除的窗口，整次跳过。
        var inventory: WindowInventory?
        if let windows = deps.windows {
            do {
                inventory = WindowInventory.build(
                    from: try windows.list.snapshot(), frontmostPid: frontmost?.pid,
                    filter: windows.filter, privacy: windows.privacy
                )
            } catch {
                windowStats.windowListFailures += 1
                log.error("window list unavailable; capture skipped (\(self.windowStats.windowListFailures) since start)")
                return await skipTick(.policyUnavailable, trigger: trigger, idle: idle, at: now)
            }
        }

        let generation = controlGeneration
        let captured: ScreenCapture
        do {
            captured = try await deps.source.captureAll(
                excludingBundleIds: deps.policy.excludedBundleIds.union(deps.alwaysExcludedBundleIds),
                targetHeight: captureHeight,
                frontmostPid: frontmost?.pid
            )
        } catch let error as ScreenCaptureError {
            return recordFailure(error, at: now)
        } catch {
            return recordFailure(.captureFailed(String(describing: type(of: error))), at: now)
        }
        guard generation == controlGeneration else { return await interrupted() }

        // 被排除的窗口先涂黑。`capture` 是涂黑并缩到旧缓冲尺寸之后的画面：下面写分段、交给观察者的都是它。
        var recognitionFrames: [UInt32: RecognitionFrame] = [:]
        let capture: ScreenCapture
        if let inventory, let windows = deps.windows {
            // 截图要几十到上百毫秒：这期间才出现、或挪了位置的被排除窗口不在截图之前的清单里。
            // 截图之后再取一次清单，两次的排除区域都涂黑；这一次读不到，同样无从确认，整次跳过。
            guard let later = try? windows.list.snapshot() else {
                windowStats.windowListFailures += 1
                return await skipTick(.policyUnavailable, trigger: trigger, idle: idle, at: now)
            }
            let afterCapture = WindowInventory.build(
                from: later, frontmostPid: frontmost?.pid, filter: windows.filter, privacy: windows.privacy
            )
            guard let prepared = prepare(captured, inventory: inventory, alsoExcluding: afterCapture.excludedRegions) else {
                return recordFailure(.captureFailed("redaction"), at: now)
            }
            capture = prepared.legacy
            recognitionFrames = prepared.recognition
        } else {
            capture = captured
        }

        // 逐窗口裁剪、读辅助功能。紧跟在截图之后做，读到的树才与画面是同一个时刻的。
        var pendingWindows: [CaptureBatchAssembler.Window] = []
        if let inventory, let windows = deps.windows, let extraction = windows.extraction {
            pendingWindows = await captureWindows(
                inventory, frames: recognitionFrames, trigger: trigger, pointerEvents: pointerEvents,
                frontmost: frontmost, windows: windows, extraction: extraction
            )
            guard generation == controlGeneration else { return await interrupted() }
        }
        var displaySurfaces: [CapturedSurface] = []

        // 显示器断开（或本次没截到）：收尾它的分段，丢掉它的去重状态。重新接上时从新分段开始。
        let present = Set(capture.frames.map(\.displayId))
        for gone in await deps.frames.activeDisplayIds.subtracting(present) {
            await deps.frames.finishSegment(displayId: gone)
        }
        lastFrames = lastFrames.filter { present.contains($0.key) }

        // 只有一块屏幕时不记焦点屏，与单屏时代的数据保持一致。
        let focus = present.count > 1 ? capture.focusDisplayId : nil
        let monoTime = deps.clock.monotonicNanoseconds()
        var ids: [UUID] = []
        var fingerprints: [UInt32: ScreenFingerprint] = [:]
        for frame in capture.frames {
            let fingerprint = ImageHashing.fingerprint(frame.image)
            let hash = fingerprint.layoutHash
            fingerprints[frame.displayId] = fingerprint
            var metadata = PerceptionMetadata(
                app: frontmost?.name,
                bundleId: frontmost?.bundleId,
                displayId: frame.displayId,
                focusDisplayId: focus,
                idleSeconds: idle,
                imageHash: String(hash, radix: 16),
                trigger: trigger.kind.rawValue
            )
            if let last = lastFrames[frame.displayId] {
                metadata.changeDistance = last.fingerprint.layoutDistance(fingerprint)
                // 版式相同但文字成片变化（聊天、列表翻页）不算重复。
                if last.fingerprint.isSameScreen(as: fingerprint) {
                    metadata.duplicateOf = last.eventId
                }
            }

            // 多块屏幕依次写入，每次写入都可能让出执行；暂停等操作之后的屏幕不再写。
            guard generation == controlGeneration else { break }
            let ref: FrameStore.FrameRef
            do {
                ref = try await deps.frames.append(frame.image, displayId: frame.displayId, at: now)
            } catch {
                // 一块屏幕写入失败不影响其他屏幕；全部失败时按失败退避。
                log.error("frame store append failed: \(String(describing: error), privacy: .public)")
                lastFrames[frame.displayId] = nil
                continue
            }
            metadata.frameIndex = ref.frameIndex

            let event = PerceptionEvent(
                wallTime: now,
                monoTime: monoTime,
                source: .screen,
                kind: .screenFrame,
                payloadRef: ref.segment,
                metadata: metadata
            )
            do {
                try await deps.spool.append(event, payload: nil)
            } catch {
                log.error("spool append failed: \(String(describing: error), privacy: .public)")
                return recordFailure(.captureFailed("spool"), at: now)
            }

            lastFrames[frame.displayId] = (fingerprint, event.id)
            if metadata.duplicateOf != nil { stats.duplicates += 1 }
            stats.captured += 1
            ids.append(event.id)
            if assembler != nil {
                // 整屏的面只带"此刻前台是哪个应用"与画面在旧缓冲里的位置；文字按窗口提取，不在整屏上重复识别。
                displaySurfaces.append(CapturedSurface(
                    id: event.id, scope: .display, displayId: frame.displayId,
                    appName: frontmost?.name, bundleId: frontmost?.bundleId, isFocused: metadata.isOnFocusDisplay,
                    text: .skipped("windows"), rawRef: "\(ref.segment)#\(ref.frameIndex)"
                ))
            }
        }
        if generation != controlGeneration {
            // 控制操作之前已写下的屏幕保留；不把这次画面当作最新画面交给观察者。
            let outcome = await interrupted()
            return ids.isEmpty ? outcome : .captured(ids)
        }
        guard !ids.isEmpty else {
            return recordFailure(.captureFailed("frame store"), at: now)
        }

        stats.displays = ids.count
        stats.consecutiveFailures = 0
        stats.lastCaptureAt = now
        stats.lastError = nil
        stats.permissionDenied = false
        backoffUntil = nil
        await deps.observer?.didCapture(capture, fingerprints: fingerprints, frontmost: frontmost, at: now)
        if let assembler, let inventory {
            // 进了队列就返回：文字识别在队列里做，批次做完后由队列交给下游。
            await assembler.submit(CaptureBatchAssembler.Pending(
                batch: CaptureBatch(
                    id: CaptureBatch.makeId(at: now), wallTime: now, monoTime: monoTime, trigger: trigger,
                    idleSeconds: idle, surfaces: displaySurfaces,
                    displays: recognitionFrames.sorted { $0.key < $1.key }.map { id, frame in
                        CapturedDisplay(
                            displayId: id, bounds: frame.mapping.display.bounds,
                            pixelWidth: frame.mapping.pixelWidth, pixelHeight: frame.mapping.pixelHeight
                        )
                    },
                    excludedWindowCount: inventory.excludedWindowCount, keyIdleSeconds: keyIdle
                ),
                windows: pendingWindows, epoch: generation
            ))
        }
        return .captured(ids)
    }

    // MARK: - 窗口级

    /// 截图时请求的高度：窗口级采集开启时按识别用的高度取，写旧缓冲前再缩小。
    private var captureHeight: Int {
        deps.windows?.extraction != nil ? max(config.targetHeight, config.recognitionHeight) : config.targetHeight
    }

    /// 被隐私策略跳过（或窗口列表读不到）的一次：只留占位。
    private func skipTick(
        _ reason: SkipReason, trigger: CaptureTrigger, idle: TimeInterval, at now: Date
    ) async -> CaptureTickOutcome {
        // 跳过时只保留占位：不含应用名与窗口信息，避免泄露被排除应用的存在时段细节。
        let monoTime = deps.clock.monotonicNanoseconds()
        let event = PerceptionEvent(
            wallTime: now,
            monoTime: monoTime,
            source: .screen,
            kind: .screenFrame,
            payloadRef: nil,
            metadata: PerceptionMetadata(idleSeconds: idle, skipReason: reason.rawValue),
            sensitivity: .skipped
        )
        _ = try? await deps.spool.append(event, payload: nil)
        stats.skipped += 1
        lastFrames.removeAll()
        await deps.observer?.didNotCapture()
        // 下游同样只收到原因：没有任何面。
        await assembler?.submit(CaptureBatchAssembler.Pending(
            batch: CaptureBatch(
                id: CaptureBatch.makeId(at: now), wallTime: now, monoTime: monoTime, trigger: trigger,
                idleSeconds: idle, skipReason: reason.rawValue
            ),
            windows: [], epoch: controlGeneration
        ))
        return .skipped(reason)
    }

    /// 一块显示器用来裁窗口、识别文字的画面（已涂黑）。只在一次 tick 里使用，不跨 actor。
    private struct RecognitionFrame {
        let image: CGImage
        let mapping: DisplayImageMapping
    }

    /// 把被排除窗口涂黑，并准备写进旧缓冲的尺寸。一张都留不下时返回 nil。
    private func prepare(
        _ captured: ScreenCapture, inventory: WindowInventory, alsoExcluding laterRegions: [CGRect]
    ) -> (legacy: ScreenCapture, recognition: [UInt32: RecognitionFrame])? {
        var legacy: [CapturedFrame] = []
        var recognition: [UInt32: RecognitionFrame] = [:]
        let excluded = inventory.excludedRegions + laterRegions
        for frame in captured.frames {
            var image = frame.image
            var mapping: DisplayImageMapping?
            if let display = inventory.displays.first(where: { $0.displayId == frame.displayId }) {
                let found = DisplayImageMapping(display: display, image: frame.image)
                do {
                    image = try WindowRedaction.blackout(excluded, in: frame.image, mapping: found)
                } catch {
                    // 涂不了就不能用这张图：不退回未涂黑的原图。
                    windowStats.discardedFrames += 1
                    continue
                }
                mapping = found
            } else if !excluded.isEmpty {
                // 窗口清单里没有这块显示器，而屏幕上有要涂黑的窗口：无法确认这张图上没有它。
                windowStats.discardedFrames += 1
                continue
            }
            guard let scaled = Self.scaled(image, maxHeight: config.targetHeight) else {
                windowStats.discardedFrames += 1
                continue
            }
            if let mapping { recognition[frame.displayId] = RecognitionFrame(image: image, mapping: mapping) }
            legacy.append(CapturedFrame(image: scaled, displayId: frame.displayId))
        }
        if legacy.count < captured.frames.count {
            log.error("discarded \(captured.frames.count - legacy.count) frame(s): excluded windows could not be masked")
        }
        guard !legacy.isEmpty else { return nil }
        return (ScreenCapture(frames: legacy, focusDisplayId: captured.focusDisplayId), recognition)
    }

    /// 等比缩到不超过 `maxHeight`（宽高取偶数，与截图源直接按这个高度截出来的尺寸一致）。已经不超过时原样返回。
    static func scaled(_ image: CGImage, maxHeight: Int) -> CGImage? {
        guard image.height > maxHeight, maxHeight > 0 else { return image }
        let ratio = CGFloat(maxHeight) / CGFloat(image.height)
        let width = max(2, Int((CGFloat(image.width) * ratio).rounded(.down)) & ~1)
        let height = max(2, Int((CGFloat(image.height) * ratio).rounded(.down)) & ~1)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// 逐窗口裁剪、算指纹、读辅助功能，产出等待识别的窗口（从前到后）。
    private func captureWindows(
        _ inventory: WindowInventory, frames: [UInt32: RecognitionFrame], trigger: CaptureTrigger,
        pointerEvents: [CaptureRequest.PointerEvent], frontmost: FrontmostApp?,
        windows: WindowCapture, extraction: WindowCapture.Extraction
    ) async -> [CaptureBatchAssembler.Window] {
        struct Candidate {
            let info: WindowInfo
            let crop: WindowImage
            let fingerprint: ScreenFingerprint
        }
        var candidates: [Candidate] = []
        for info in inventory.windows.prefix(extraction.limits.maxWindowsPerBatch) {
            guard let displayId = info.displayId, let frame = frames[displayId],
                  let crop = WindowImageCropper.crop(info, from: frame.image, mapping: frame.mapping)
            else { continue }
            candidates.append(Candidate(info: info, crop: crop, fingerprint: ImageHashing.fingerprint(crop.image)))
        }

        // 这一批的事件落在哪些窗口上：点击与滚动按位置命中；输入停顿算在焦点窗口上。
        var eventWindows = Set(pointerEvents.compactMap { inventory.window(at: $0.location)?.windowId })
        if trigger.kind == .typingPause || trigger.detail?.contains(CaptureTrigger.Kind.typingPause.rawValue) == true,
           let focused = inventory.focusedWindow {
            eventWindows.insert(focused.windowId)
        }

        var results: [UInt32: AccessibilityExtraction] = [:]
        if let reader = extraction.accessibility {
            var fresh: [(index: Int, capture: AXCapture)] = []
            var backgroundReads = 0
            let started = deps.clock.monotonicNanoseconds()
            // 焦点窗口先读：时间预算先花在它身上。
            let order = candidates.indices.filter { candidates[$0].info.isFocused }
                + candidates.indices.filter { !candidates[$0].info.isFocused }
            for index in order {
                let candidate = candidates[index]
                let id = candidate.info.windowId
                let hasEvent = eventWindows.contains(id)
                let now = deps.clock.monotonicNanoseconds()
                let elapsed = Double(now &- started) / 1_000_000_000
                let app = AccessibilityBudget.key(bundleId: candidate.info.bundleId, pid: candidate.info.pid)
                let budget: AXReadBudget
                // 焦点窗口有更短的间隔上限（`AccessibilityBudget.Configuration.focusedMaximumInterval`）：
                // 辅助功能读不到的那一刻事后补不回来，不能因为应用的历史耗时让用户正在用的窗口长时间读不到。
                if !axBudget.allows(app: app, at: now, focused: candidate.info.isFocused)
                    || elapsed >= 2 * extraction.limits.axTimeBudget {
                    budget = .exhausted
                } else if backgroundReads >= extraction.limits.maxBackgroundAXReads || elapsed >= extraction.limits.axTimeBudget {
                    budget = .priorityOnly
                } else {
                    budget = .allowed
                }
                let observation = WindowObservation(candidate.info, fingerprint: candidate.fingerprint, eventInWindow: hasEvent)
                switch axDetector.planAX(for: observation, axBudget: budget, at: now) {
                case .reuse(let previous):
                    results[id] = Self.extraction(previous, fresh: false)
                    windowStats.axReused += 1
                case .skippedForBudget:
                    results[id] = .skipped("budget")
                    windowStats.axBudgetSkipped += 1
                case .redo:
                    if !candidate.info.isFocused, !hasEvent { backgroundReads += 1 }
                    let capture = await reader.capture(of: candidate.info)
                    let finished = deps.clock.monotonicNanoseconds()
                    // 读不到也记进应用的预算：否则每一批都去敲一个不回应的应用。
                    axBudget.record(app: app, capture: capture, at: finished)
                    WindowCaptureStats.append(Double(finished &- now) / 1_000_000, to: &windowStats.axMilliseconds)
                    fresh.append((index, capture))
                }
            }
            if !fresh.isEmpty {
                // 一致性检查：读树期间焦点变了，读到的可能已经是另一个窗口、另一个状态，不能与这张图配在一起。
                // 不交回变化检测，下一批会重读。
                let paired = await focusUnchanged(since: inventory, frontmost: frontmost, windows: windows)
                let now = deps.clock.monotonicNanoseconds()
                for (index, capture) in fresh {
                    let candidate = candidates[index]
                    guard paired else {
                        results[candidate.info.windowId] = .skipped("unpaired")
                        windowStats.axUnpaired += 1
                        continue
                    }
                    axDetector.recordAX(capture, windowId: candidate.info.windowId, fingerprint: candidate.fingerprint, at: now)
                    results[candidate.info.windowId] = Self.extraction(capture, fresh: true)
                    if case .snapshot = capture { windowStats.axFresh += 1 } else { windowStats.axUnavailable += 1 }
                }
            }
            axDetector.prune(keeping: Set(inventory.windows.map(\.windowId)))
        }

        return candidates.map { candidate in
            CaptureBatchAssembler.Window(
                info: candidate.info, surfaceId: UUID(), fingerprint: candidate.fingerprint,
                image: candidate.crop.image, coverage: candidate.crop.coverage,
                accessibility: results[candidate.info.windowId] ?? .skipped("none")
            )
        }
    }

    /// 截图之后到现在，前台应用与焦点窗口是否都没有变。窗口列表读不到时按"变了"处理。
    private func focusUnchanged(
        since inventory: WindowInventory, frontmost: FrontmostApp?, windows: WindowCapture
    ) async -> Bool {
        let current = await deps.frontmost.frontmostApp()
        guard current?.pid == frontmost?.pid, let snapshot = try? windows.list.snapshot() else { return false }
        let now = WindowInventory.build(
            from: snapshot, frontmostPid: current?.pid, filter: windows.filter, privacy: windows.privacy
        )
        return now.focusedWindow?.windowId == inventory.focusedWindow?.windowId
    }

    private static func extraction(_ capture: AXCapture, fresh: Bool) -> AccessibilityExtraction {
        switch capture {
        case .snapshot(let snapshot): fresh ? .fresh(snapshot) : .reused(snapshot)
        case .unavailable(let reason): .unavailable(reason.rawValue)
        }
    }

    private func interrupted() async -> CaptureTickOutcome {
        lastFrames.removeAll()
        await deps.observer?.didNotCapture()
        log.info("capture discarded: capture was paused, stopped or reconfigured while in flight")
        return userPaused ? .skipped(.userPaused) : .blocked(.interrupted)
    }

    private func recordFailure(_ error: ScreenCaptureError, at now: Date) -> CaptureTickOutcome {
        stats.failures += 1
        stats.consecutiveFailures += 1
        stats.lastError = error
        if error == .permissionDenied {
            stats.permissionDenied = true
        }
        let index = min(stats.consecutiveFailures - 1, Self.failureBackoff.count - 1)
        let delay = Self.failureBackoff[index]
        backoffUntil = now.addingTimeInterval(delay)
        lastFrames.removeAll()
        log.error("capture failed (\(self.stats.consecutiveFailures) in a row): \(String(describing: error), privacy: .public); backing off \(delay)s")
        return .failed(error)
    }
}
