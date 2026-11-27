import AmaiCore
import Foundation
import os

/// 触发与调度的全部参数。
public struct CaptureTriggerConfiguration: Sendable, Equatable {
    /// 读取事件计数的周期。计数器本身每 500 ms 才更新一次，轮询更密只能缩短"节拍之后多久发现"这一小段；
    /// E1 实测 5–10 Hz 的开销约 0.03–0.05% 单核。**待真实使用标定。**
    public var pollInterval: TimeInterval
    /// 不读计数时（省电档、锁屏、`paused` 档）复查状态的周期。电源档位本身每 30 秒才刷新一次，不需要更密。
    public var idleCheckInterval: TimeInterval
    public var detector: TriggerDetector.Configuration
    public var scheduler: CaptureScheduler.Configuration

    public static let `default` = CaptureTriggerConfiguration(
        pollInterval: 0.2, idleCheckInterval: 2, detector: .default, scheduler: .default
    )

    public init(
        pollInterval: TimeInterval, idleCheckInterval: TimeInterval,
        detector: TriggerDetector.Configuration, scheduler: CaptureScheduler.Configuration
    ) {
        self.pollInterval = pollInterval
        self.idleCheckInterval = idleCheckInterval
        self.detector = detector
        self.scheduler = scheduler
    }

    /// 默认参数，定时兜底沿用用户配置的截图间隔。
    public init(screen: ScreenCaptureConfiguration) {
        self = .default
        scheduler.fallbackInterval = screen.interval
    }

    public enum ValidationError: Error, Equatable {
        case pollIntervalOutOfRange(TimeInterval)
        case idleCheckIntervalOutOfRange(TimeInterval)
        /// 静默阈值不大于计数器的更新节拍。
        case quietThresholdTooShort(TimeInterval)
        case sustainedNotAboveQuiet(TimeInterval)
    }

    public func validate() throws {
        guard pollInterval >= 0.05, pollInterval <= 1 else { throw ValidationError.pollIntervalOutOfRange(pollInterval) }
        guard idleCheckInterval >= pollInterval, idleCheckInterval <= 60 else {
            throw ValidationError.idleCheckIntervalOutOfRange(idleCheckInterval)
        }
        // 连续输入时计数每个节拍才变一次，两个节拍之间读到的计数必然不变。阈值不大于节拍，
        // 连续输入 / 滚动的中途就会被判成停顿（E1 里滚动停止取 200 ms 失败的原因）。
        // 这只是必要条件：阈值离节拍多近仍然可靠，取决于节拍本身的抖动，需要实测。
        for quiet in [detector.typingPause, detector.scrollStop] {
            guard quiet > SystemEventCounterSource.counterUpdateInterval, quiet.isFinite else {
                throw ValidationError.quietThresholdTooShort(quiet)
            }
        }
        guard detector.typingSustained > detector.typingPause else {
            throw ValidationError.sustainedNotAboveQuiet(detector.typingSustained)
        }
        guard detector.scrollSustained > detector.scrollStop else {
            throw ValidationError.sustainedNotAboveQuiet(detector.scrollSustained)
        }
        try scheduler.validate()
    }
}

/// 运行循环当前在做什么。
public enum CaptureTriggerMode: String, Sendable, Equatable {
    /// 用户暂停或已停止：不轮询，不调度。
    case inactive
    /// 系统不允许采集（睡眠、锁屏、屏保）或电源档位为 `paused`：不读计数，不调度。
    case suspended
    /// 省电档：不读计数，只有定时兜底。
    case timerOnly
    /// 读计数、接收切换事件、调度。
    case events
}

/// 只有计数。
public struct CaptureTriggerStats: Sendable, Equatable {
    /// 读取事件计数的次数。
    public var counterReads = 0
    /// 检测器给出的信号数，按类型。
    public var signals: [CaptureTrigger.Kind: Int] = [:]
    public var scheduler = CaptureScheduler.Stats()
    /// 一次采集迟迟不结束（超过 `captureStallWarning`）的次数。
    public var stalledCaptures = 0

    public init() {}
}

/// 触发与调度的运行循环：按周期读事件计数 → `TriggerDetector` → `CaptureScheduler` → 把采集请求交给采集器。
///
/// 循环本身很薄，规则都在两个纯逻辑类型里；`step()` 是循环的一次迭代，测试直接驱动它。
///
/// - 采集请求经构造时注入的 `onRequest` 交出。上一次采集还没返回时不发下一个请求（采集器不必处理重入），
///   期间循环照常读计数，新信号并进下一次采集，不堆积。
/// - 用户暂停 / 停止时整个循环取消，不再有任何定时唤醒；恢复后检测器从新基线开始，暂停期间的输入与切换不补发。
/// - 锁屏、睡眠、`paused` 档与省电档下不读事件计数：既省唤醒后的工作，也不在锁屏界面上观察输入节奏。
/// - 状态变化经可选的 `onModeChange` 通知。进入 `suspended` 之后不会再有采集请求，
///   采集器需要在这时收尾的东西（例如写入中的视频分段）靠这个通知触发。
public actor CaptureTriggerLoop {
    public struct Dependencies: Sendable {
        public var counters: any EventCounterSource
        public var power: any PowerProfileSource
        public var blocker: any CaptureBlocker
        public var clock: any AmaiClock

        public init(
            counters: any EventCounterSource = SystemEventCounterSource(),
            power: any PowerProfileSource,
            blocker: any CaptureBlocker,
            clock: any AmaiClock = SystemClock()
        ) {
            self.counters = counters
            self.power = power
            self.blocker = blocker
            self.clock = clock
        }
    }

    public typealias RequestHandler = @Sendable (CaptureRequest) async -> Void
    public typealias ModeHandler = @Sendable (CaptureTriggerMode) async -> Void

    /// 一次采集超过这么久没有返回就记一次错误日志。只是提示：循环不会越过它发下一个请求。
    public static let captureStallWarning: TimeInterval = 30

    private let deps: Dependencies
    private let onRequest: RequestHandler
    private let onModeChange: ModeHandler?
    private let log = AmaiLog.logger("perception.trigger")

    private var config: CaptureTriggerConfiguration
    private var detector: TriggerDetector
    private var scheduler: CaptureScheduler
    private var signalCounts: [CaptureTrigger.Kind: Int] = [:]
    private var counterReads = 0
    private var stalledCaptures = 0

    private var loop: Task<Void, Never>?
    private var started = false
    private var stopped = false
    private var userPaused = false
    private var currentMode: CaptureTriggerMode = .inactive
    private var captureStartedAt: UInt64?
    private var stallReported = false
    private var captureTask: Task<Void, Never>?
    private var modeTask: Task<Void, Never>?

    public init(
        configuration: CaptureTriggerConfiguration, dependencies: Dependencies,
        onRequest: @escaping RequestHandler, onModeChange: ModeHandler? = nil
    ) throws {
        try configuration.validate()
        self.config = configuration
        self.deps = dependencies
        self.onRequest = onRequest
        self.onModeChange = onModeChange
        self.detector = TriggerDetector(configuration: configuration.detector)
        self.scheduler = CaptureScheduler(configuration: configuration.scheduler)
    }

    public var isRunning: Bool { loop != nil }
    public var isUserPaused: Bool { userPaused }
    public var mode: CaptureTriggerMode { currentMode }
    public var isCaptureInFlight: Bool { captureStartedAt != nil }

    public var stats: CaptureTriggerStats {
        var stats = CaptureTriggerStats()
        stats.counterReads = counterReads
        stats.signals = signalCounts
        stats.scheduler = scheduler.stats
        stats.stalledCaptures = stalledCaptures
        return stats
    }

    // MARK: - Control

    public func start() {
        guard !started else { return }
        started = true
        stopped = false
        log.info("trigger loop starting, poll=\(self.config.pollInterval)s fallback=\(self.config.scheduler.fallbackInterval)s")
        spawnLoopIfNeeded()
    }

    public func stop() {
        let wasStarted = started
        started = false
        stopped = true
        cancelLoop()
        if wasStarted { log.info("trigger loop stopped") }
    }

    /// 用户暂停 / 恢复。暂停时循环取消；恢复后按"刚启动"处理。
    public func setUserPaused(_ paused: Bool) {
        guard paused != userPaused else { return }
        userPaused = paused
        if paused {
            cancelLoop()
        } else {
            spawnLoopIfNeeded()
        }
    }

    public func updateConfiguration(_ configuration: CaptureTriggerConfiguration) throws {
        try configuration.validate()
        config = configuration
        detector.configuration = configuration.detector
        scheduler.configuration = configuration.scheduler
    }

    // MARK: - 切换事件

    /// 应用激活（`AppActivationObserver`）。不在读事件的状态下（暂停、锁屏、省电档）直接忽略。
    public func appActivated(pid: Int32) {
        let now = deps.clock.monotonicNanoseconds()
        // 状态按此刻重新判断，而不是沿用上一次迭代的结果：档位或锁屏状态可能刚变。
        guard refreshMode(at: now, profile: deps.power.currentProfile) == .events else { return }
        if let signal = detector.appActivated(pid: pid, at: now) { accept(signal) }
    }

    /// 焦点窗口变化。由窗口清单在 `(windowId, pid)` 变化时调用；启动 / 恢复后的第一次调用只建立基线。
    public func focusedWindowChanged(windowId: UInt32?, pid: Int32) {
        let now = deps.clock.monotonicNanoseconds()
        guard refreshMode(at: now, profile: deps.power.currentProfile) == .events else { return }
        if let signal = detector.focusedWindowChanged(windowId: windowId, pid: pid, at: now) { accept(signal) }
    }

    // MARK: - 一次迭代

    /// 循环的一次迭代：确定状态 → 读计数 → 调度。返回这一次发出的请求（同时已交给 `onRequest`）。
    @discardableResult
    public func step() -> CaptureRequest? {
        let now = deps.clock.monotonicNanoseconds()
        let profile = deps.power.currentProfile
        switch refreshMode(at: now, profile: profile) {
        case .inactive, .suspended:
            return nil
        case .timerOnly:
            break
        case .events:
            counterReads += 1
            for signal in detector.ingest(deps.counters.sample(), at: now) { accept(signal) }
        }

        if let since = captureStartedAt {
            if !stallReported, MonoTime.seconds(from: since, to: now) >= Self.captureStallWarning {
                stallReported = true
                stalledCaptures += 1
                log.error("capture request has not returned for \(Self.captureStallWarning)s; no further requests until it does")
            }
            return nil
        }
        guard let request = scheduler.poll(at: now, profile: profile) else { return nil }
        captureStartedAt = now
        stallReported = false
        let handler = onRequest
        captureTask = Task { [weak self] in
            await handler(request)
            await self?.captureFinished()
        }
        return request
    }

    /// 等进行中的采集请求与状态通知处理完。测试用。
    func waitForCapture() async {
        await captureTask?.value
        await modeTask?.value
    }

    private func captureFinished() {
        captureStartedAt = nil
        captureTask = nil
    }

    private func accept(_ signal: TriggerSignal) {
        signalCounts[signal.kind, default: 0] += 1
        scheduler.submit(signal, profile: deps.power.currentProfile)
    }

    private func refreshMode(at now: UInt64, profile: PowerProfile) -> CaptureTriggerMode {
        let next: CaptureTriggerMode
        if userPaused || stopped {
            next = .inactive
        } else if deps.blocker.isCaptureBlocked || !profile.capturesScreen {
            next = .suspended
        } else {
            next = profile.allowsEventTriggers ? .events : .timerOnly
        }
        enter(next, at: now)
        return next
    }

    private func enter(_ next: CaptureTriggerMode, at now: UInt64) {
        guard next != currentMode else { return }
        let previous = currentMode
        currentMode = next
        // 进出"读事件"状态都丢掉检测器的基线：没在读的这段时间里发生的输入与切换不算新信号。
        if previous == .events || next == .events { detector.reset() }
        let wasScheduling = previous == .events || previous == .timerOnly
        let isScheduling = next == .events || next == .timerOnly
        if isScheduling, !wasScheduling { scheduler.activate(at: now) }
        if !isScheduling, wasScheduling { scheduler.deactivate() }
        log.info("trigger mode \(previous.rawValue, privacy: .public) → \(next.rawValue, privacy: .public)")
        if let onModeChange {
            // 接在上一条通知之后，保证按发生的顺序送达。状态变化很少，这条链不会变长。
            modeTask = Task { [earlier = modeTask] in
                await earlier?.value
                await onModeChange(next)
            }
        }
    }

    // MARK: - Loop

    private func spawnLoopIfNeeded() {
        guard started, !userPaused, loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                // 睡眠期间不持有 self：没有别的持有者时循环随之结束。
                guard let delay = await self?.iterate() else { return }
                // 允许系统把唤醒与别的定时器合并；轮询晚一点不丢输入（计数是累计的）。
                try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(delay / 10))
            }
        }
    }

    private func iterate() -> TimeInterval {
        step()
        return nextDelay()
    }

    private func cancelLoop() {
        loop?.cancel()
        loop = nil
        enter(.inactive, at: deps.clock.monotonicNanoseconds())
    }

    /// 到下一次迭代睡多久：平时按轮询周期；调度器有更早到期的等待（稳定等待、兜底）时提前醒。
    private func nextDelay() -> TimeInterval {
        let period: TimeInterval
        switch currentMode {
        case .inactive, .suspended: return config.idleCheckInterval
        case .timerOnly: period = config.idleCheckInterval
        case .events: period = config.pollInterval
        }
        guard captureStartedAt == nil, let deadline = scheduler.nextDeadline(profile: deps.power.currentProfile) else {
            return period
        }
        let wait = MonoTime.seconds(from: deps.clock.monotonicNanoseconds(), to: deadline)
        return min(period, max(wait, 0.02))
    }
}
