import AmaiCore
import Foundation
import os

public enum PerceptionState: String, Sendable, Equatable {
    case stopped
    case running
    case paused
    case permissionMissing
    case error
}

/// 供 App Shell 显示的快照。不含任何内容字段。
public struct PerceptionStatus: Sendable, Equatable {
    public var state: PerceptionState
    public var screenRecordingGranted: Bool
    public var powerProfile: PowerProfile
    public var systemBlocked: Bool
    public var screen: ScreenCaptureStats
    public var focusChanges: Int
    public var spoolBytes: Int64
    public var effectiveInterval: TimeInterval

    public init(
        state: PerceptionState,
        screenRecordingGranted: Bool,
        powerProfile: PowerProfile,
        systemBlocked: Bool,
        screen: ScreenCaptureStats,
        focusChanges: Int,
        spoolBytes: Int64,
        effectiveInterval: TimeInterval
    ) {
        self.state = state
        self.screenRecordingGranted = screenRecordingGranted
        self.powerProfile = powerProfile
        self.systemBlocked = systemBlocked
        self.screen = screen
        self.focusChanges = focusChanges
        self.spoolBytes = spoolBytes
        self.effectiveInterval = effectiveInterval
    }
}

/// 感知层的对外入口：装配各采集器，统一启停与状态。
/// App Shell 只与它交互，不直接触碰采集器内部。
public actor PerceptionCoordinator {
    public nonisolated let spool: RawSpool
    /// 交互式屏幕读取（Agent、快速操作）。与后台采集共用截图源、OCR、辅助功能读取与隐私策略。
    public nonisolated let live: LiveContextReader
    private let targetApp: TargetAppTracker
    private let capturer: ScreenCapturer
    private let interaction: InteractionMonitor
    private let power: PowerMonitor
    private let systemState: SystemStateMonitor
    private var configuration: PerceptionConfiguration
    /// Amai 自己的窗口：不进入任何截图，窗口级判定里同样排除。
    private let ownBundleIds: Set<String>
    private let log = AmaiLog.logger("perception")

    /// 事件触发（ADR-0013）。配置为定时模式时为 nil，采集器自己按间隔循环。
    private let triggers: CaptureTriggerLoop?
    private let activations = AppActivationObserver()

    private var started = false
    /// 见 `disable()`。
    private var disabled = false
    private var userPaused = false
    private var purgeTask: Task<Void, Never>?
    private var pausedPlaceholderTask: Task<Void, Never>?

    public init(paths: AmaiPaths, configuration: PerceptionConfiguration) throws {
        try configuration.validate()
        try paths.ensureDirectories()
        self.configuration = configuration

        let spool = try RawSpool(root: paths.raw, limits: configuration.spool)
        self.spool = spool
        var frameConfig = FrameStore.Configuration.default
        frameConfig.quality = configuration.screen.encodeQuality
        let frames = FrameStore(root: paths.raw, configuration: frameConfig) { bytes in
            try? await spool.noteExternalBytes(bytes)
        }
        self.power = PowerMonitor()
        self.systemState = SystemStateMonitor()
        self.interaction = InteractionMonitor(
            spool: spool,
            excludedBundleIds: configuration.exclusions.policy.excludedBundleIds
        )
        // Amai 自己的窗口不进入任何截图：聊天面板浮在别的应用上面，录进去既是噪声也会把对话内容写进记忆。
        let ownBundleIds: Set<String> = Bundle.main.bundleIdentifier.map { [$0] } ?? []
        self.ownBundleIds = ownBundleIds
        let targetApp = TargetAppTracker()
        self.targetApp = targetApp
        let live = LiveContextReader(
            dependencies: LiveContextReader.Dependencies(
                screens: ScreenCaptureKitSource(),
                windows: ScreenCaptureKitSource(),
                target: targetApp,
                secureInput: SystemSecureInputDetector(),
                policy: configuration.exclusions.policy,
                // 与后台采集（下面的 `WindowCapture`）同一个清单源、同一份窗口规则。
                windowList: SystemWindowListSource(),
                windowPrivacy: configuration.exclusions.windowPolicy(ownBundleIds: ownBundleIds),
                ocr: VisionTextRecognizer(),
                focus: AccessibilityReader(),
                copier: SystemSelectionCopier(),
                alwaysExcludedBundleIds: ownBundleIds
            ),
            targetHeight: configuration.screen.targetHeight
        )
        self.live = live
        var dependencies = ScreenCapturer.Dependencies(
            source: ScreenCaptureKitSource(),
            idle: SystemIdleTimeSource(),
            secureInput: SystemSecureInputDetector(),
            frontmost: SystemFrontmostAppSource(),
            policy: configuration.exclusions.policy,
            blocker: systemState,
            power: power,
            spool: spool,
            frames: frames
        )
        dependencies.observer = live
        dependencies.alwaysExcludedBundleIds = ownBundleIds
        // 窗口级排除总是生效（被排除的窗口在截图上涂黑）；逐窗口的提取要等下游接上之后才开始（`setBatchSink`）。
        dependencies.windows = WindowCapture(
            list: SystemWindowListSource(), privacy: configuration.exclusions.windowPolicy(ownBundleIds: ownBundleIds)
        )
        let capturer = ScreenCapturer(configuration: configuration.screen, dependencies: dependencies)
        self.capturer = capturer
        if configuration.screen.trigger == .events {
            self.triggers = try CaptureTriggerLoop(
                configuration: CaptureTriggerConfiguration(screen: configuration.screen),
                dependencies: .init(power: power, blocker: systemState),
                onRequest: { request in
                    _ = await capturer.performTick(trigger: request.trigger, pointerEvents: request.pointerEvents)
                },
                // 进入 suspended（锁屏、睡眠、暂停档）后不再有采集请求，分段收尾靠这个通知。
                onModeChange: { mode in if mode == .suspended { await capturer.suspend() } }
            )
        } else {
            self.triggers = nil
        }
    }

    /// 抽取层据此决定是否推迟重计算（电池 / 过热时）。
    public nonisolated var currentPowerProfile: PowerProfile { power.currentProfile }

    // MARK: - 窗口级采集

    /// 接上窗口级批次的下游（Bridge）：此后每次采集逐窗口识别文字、读辅助功能，组成批次交给它。传 nil 摘掉，只保留窗口级排除。
    /// 在 `start()` 之前调用；运行中调用时，进行中与排队中的批次丢弃。
    ///
    /// - Parameter shouldRecognize: 返回 false 时不做文字识别（省电档、用户正在用助手）：窗口照常入库、记为待事后识别，
    ///   之后从旧原始缓冲补做（`DeferredRecognizer`）。辅助功能不受它影响，照常读取。
    ///   - recognizer: 文字识别器；默认是 Apple Vision。
    ///   - attachesImages: 重新识别过文字的窗口把画面随批次交给下游（下游负责永久脱敏后入库，见 `WindowCapture.Extraction`）。
    public func setBatchSink(
        _ sink: (any CaptureBatchSink)?, shouldRecognize: @escaping @Sendable () -> Bool = { true },
        limits: WindowCaptureLimits = WindowCaptureLimits(), recognizer: any TextRecognizer = VisionTextRecognizer(),
        attachesImages: Bool = false
    ) async {
        var windows = WindowCapture(
            list: SystemWindowListSource(), privacy: configuration.exclusions.windowPolicy(ownBundleIds: ownBundleIds)
        )
        if let sink {
            windows.extraction = WindowCapture.Extraction(
                recognizer: recognizer,
                // 后台快照：只读，不设置任何辅助功能属性；没有权限时如实返回读不到。
                accessibility: AccessibilitySnapshotter(source: SystemAccessibilityTree()),
                sink: sink, shouldRecognize: shouldRecognize, limits: limits, warmsUpRecognizer: true,
                attachesImages: attachesImages
            )
        }
        await capturer.setWindowCapture(windows)
        log.info("window-level capture \(sink == nil ? "detached" : "attached", privacy: .public)")
    }

    /// 窗口级采集的统计（只有数量与耗时）。
    public func windowCaptureStats() async -> WindowCaptureStats {
        await capturer.windowCaptureStats()
    }

    /// 等已经排队的批次识别完并交给下游。`stop()` 会丢弃还没处理完的批次；想把它们送完就先调用这个。
    public func flushPendingBatches() async {
        await capturer.flushBatches()
    }

    // MARK: - Control

    /// 开始跟踪"用户正在用的应用"。与采集是否开启无关：交互式读取在采集暂停时也可用。App 启动时调用一次。
    public func startInteractiveTracking() async {
        let live = self.live
        await targetApp.start { app in
            Task { await live.appDidActivate(app) }
        }
    }

    /// 恢复上次异常退出留下的视频分段。App 启动时、开始采集之前调用。
    @discardableResult
    public func recoverInterruptedSegments() async -> FrameStore.RecoveryReport {
        guard !started else { return .init() }
        return await FrameStore.recoverInterruptedSegments(in: spool.root)
    }

    /// 停止采集，并且这次运行里不再开始：之后的 `start()` 与 `resume()` 什么都不做，与正在进行的 `start()` 谁先谁后都一样。
    /// 用于采到的内容没有去处的情形（有没迁移的 v0.2 数据，Hub 不会启动）。
    public func disable() async {
        disabled = true
        await stop()
    }

    public func start() async {
        guard !started, !disabled else { return }
        started = true
        userPaused = false
        interaction.setPaused(false)
        power.start()
        await systemState.start()
        await interaction.start()
        if let triggers {
            await activations.start { pid in Task { await triggers.appActivated(pid: pid) } }
            await triggers.start()
        } else {
            await capturer.start()
        }
        await live.setBackgroundActive(true)
        // 启动途中被停用：`stop()` 先于上面几步执行，把刚启动的再停掉。
        if disabled {
            await stopSources()
            return
        }
        purgeTask = Task { [spool] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                try? await spool.purge()
            }
        }
        log.info("perception started")
    }

    public func stop() async {
        guard started else { return }
        started = false
        purgeTask?.cancel()
        purgeTask = nil
        pausedPlaceholderTask?.cancel()
        pausedPlaceholderTask = nil
        await stopSources()
        log.info("perception stopped")
    }

    private func stopSources() async {
        await triggers?.stop()
        await activations.stop()
        await capturer.stop()
        await live.setBackgroundActive(false)
        await interaction.stop()
        await systemState.stop()
        power.stop()
    }

    /// 暂停所有感知通道：截图（含正在进行的一次）、焦点切换记录、后台最近画面。交互式读取不受影响（见 `startInteractiveTracking`）。
    public func pause() async {
        userPaused = true
        interaction.setPaused(true)
        await triggers?.setUserPaused(true)
        await capturer.setUserPaused(true)
        await live.setBackgroundActive(false)
        startPausedPlaceholders()
        log.info("perception paused by user")
    }

    public func resume() async {
        guard !disabled else { return }
        userPaused = false
        interaction.setPaused(false)
        // 等占位任务真正结束再解除暂停：它可能正挂在一次 `performTick()` 里，解除暂停后那一次会变成真实截图，
        // 与触发循环恢复后的第一次采集交错。
        let placeholders = pausedPlaceholderTask
        pausedPlaceholderTask = nil
        placeholders?.cancel()
        await placeholders?.value
        await capturer.setUserPaused(false)
        await triggers?.setUserPaused(false)
        await live.setBackgroundActive(started)
        log.info("perception resumed by user")
    }

    public func apply(_ configuration: PerceptionConfiguration) async throws {
        try configuration.validate()
        self.configuration = configuration
        try await capturer.updateConfiguration(configuration.screen)
        // 触发方式（事件 / 定时）在启动时确定，改动后重启生效；间隔等参数立即生效。
        try await triggers?.updateConfiguration(CaptureTriggerConfiguration(screen: configuration.screen))
        await capturer.updatePolicy(configuration.exclusions.policy)
        await capturer.updateWindowPrivacy(configuration.exclusions.windowPolicy(ownBundleIds: ownBundleIds))
        await live.updatePolicy(configuration.exclusions.policy)
        await live.updateWindowPrivacy(configuration.exclusions.windowPolicy(ownBundleIds: ownBundleIds))
        await live.updateTargetHeight(configuration.screen.targetHeight)
        interaction.updateExcludedBundleIds(configuration.exclusions.policy.excludedBundleIds)
        try await spool.updateLimits(configuration.spool)
    }

    /// 事件模式下，用户暂停期间触发循环整个停掉，没有 tick。旧抽取管线靠"暂停"占位事件把这段时间标成隐私跳过，
    /// 所以这里按原来的间隔继续写占位（`performTick` 在暂停时只写一条不含任何内容的占位，不截图）。
    private func startPausedPlaceholders() {
        guard triggers != nil, started, pausedPlaceholderTask == nil else { return }
        let interval = configuration.screen.interval
        pausedPlaceholderTask = Task { [capturer] in
            while !Task.isCancelled {
                _ = await capturer.performTick()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// 删除时间段内的原始数据。先结束写入中的视频分段，确保它也能被删除。
    @discardableResult
    public func erase(from start: Date, to end: Date) async throws -> Int {
        await capturer.closeSegment()
        // 内存里的最近画面可能属于被删除的时间段，一并丢掉。
        await live.forget()
        return try await spool.erase(from: start, to: end)
    }

    // MARK: - Status

    public func status() async -> PerceptionStatus {
        let screen = await capturer.stats
        let granted = ScreenRecordingPermission.isGranted()
        let state: PerceptionState
        if !started {
            state = .stopped
        } else if screen.permissionDenied || !granted {
            state = .permissionMissing
        } else if userPaused {
            state = .paused
        } else if screen.consecutiveFailures >= 3 {
            state = .error
        } else {
            state = .running
        }
        return PerceptionStatus(
            state: state,
            screenRecordingGranted: granted,
            powerProfile: power.currentProfile,
            systemBlocked: systemState.isCaptureBlocked,
            screen: screen,
            focusChanges: interaction.focusChangeCount,
            spoolBytes: await spool.totalBytes,
            effectiveInterval: await capturer.effectiveInterval()
        )
    }
}
