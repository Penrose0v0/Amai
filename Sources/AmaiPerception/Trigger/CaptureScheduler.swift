import AmaiCore
import CoreGraphics
import Foundation

/// "现在采集一次"的请求。采集器每拿到一个就做一次批次采集，把 `trigger` 原样写进批次。
public struct CaptureRequest: Sendable, Equatable {
    /// 并入这次采集的点击 / 滚动及其发现时的鼠标位置。窗口清单据此判断"事件落在哪个窗口"。
    public struct PointerEvent: Sendable, Equatable {
        public let kind: CaptureTrigger.Kind
        /// 全局坐标，原点在主显示器左上角。
        public let location: CGPoint
        public let monoTime: UInt64

        public init(kind: CaptureTrigger.Kind, location: CGPoint, monoTime: UInt64) {
            self.kind = kind
            self.location = location
            self.monoTime = monoTime
        }
    }

    /// `kind` 是并入这次采集的信号里优先级最高的原因；其余原因以 `+kind` 的形式列在 `detail` 里
    /// （例如 `appSwitch` / `"+click +typingPause"`）。连续输入 / 滚动的兜底信号作为主因时 `detail` 以 `sustained` 开头。
    public let trigger: CaptureTrigger
    /// 请求发出的时刻，单调时钟纳秒。
    public let monoTime: UInt64
    /// 按发现先后排列，最多保留最近 `maxPointerEvents` 个。
    public let pointerEvents: [PointerEvent]

    public init(trigger: CaptureTrigger, monoTime: UInt64, pointerEvents: [PointerEvent] = []) {
        self.trigger = trigger
        self.monoTime = monoTime
        self.pointerEvents = pointerEvents
    }
}

extension PowerProfile {
    /// 事件触发只在不省电的档位启用；省电档只保留定时兜底，`paused` 档什么都不采。
    public var allowsEventTriggers: Bool { self == .performance || self == .balanced }
}

/// 把触发信号变成采集请求：合并、稳定等待、最小间隔、每分钟上限、定时兜底、电源档位。
/// 纯逻辑：不持有时钟与定时器，由调用方在每次轮询时传入当前时间（`CaptureTriggerLoop` 是它的运行循环）。
///
/// 任意时刻最多只有一个"等待窗口"：窗口内到达的信号全部并成一次采集，所以待处理的信号不会堆积。
///
/// 一个等待窗口何时到期：
/// 1. 稳定等待：应用 / 窗口切换后等 `switchSettleDelay`（切换动画），点击后等 `clickSettleDelay`（界面响应）。
///    窗口内再来切换会重新计时，但从窗口的第一个信号算起最多等 `maxSettleWait`。
/// 2. 距上一次采集不少于 `minInterval`；窗口内只有软触发（输入停顿、滚动停止）时不少于 `softMinInterval`。
///    太早到达的软触发是推迟而不是丢弃：停顿之后的画面正是要采的。
/// 3. 最近 60 秒内的采集数未达到 `maxPerMinute`。
///
/// 定时兜底：距上一次采集满"截图间隔 × 电源档位系数"就采一次。它保证的是下限，所以不受第 2、3 条阻塞
/// （但计入每分钟的统计）；到点时如果有等待窗口在第 2、3 条上排队，就带着窗口里的原因一起采。
/// 它不会打断稳定等待：切换动画中途的画面没有用。
public struct CaptureScheduler: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// 两次采集之间的最小间隔。起点取自 Screenpipe 现行值 200 ms。**待真实使用标定。**
        public var minInterval: TimeInterval
        /// 只有软触发时，距上一次采集的下限。起点取自 Screenpipe 的 1.5 秒。**待真实使用标定。**
        public var softMinInterval: TimeInterval
        /// 应用 / 窗口切换后的稳定等待。起点取自 Screenpipe 的 750 ms。**待真实使用标定。**
        public var switchSettleDelay: TimeInterval
        /// 点击后的等待。计数器节拍让点击的发现延迟在 0–700 ms 之间不定，偏短的那部分会截到界面响应之前的画面。
        /// **待真实使用标定。**
        public var clickSettleDelay: TimeInterval
        /// 稳定等待的总上限：连续切换（例如按住 ⌘Tab）时不无限推后。**待真实使用标定。**
        public var maxSettleWait: TimeInterval
        /// 任意 60 秒内由事件触发的采集数上限。**待真实使用标定。**
        public var maxPerMinute: Int
        /// 定时兜底的间隔，沿用用户配置的截图间隔（`ScreenCaptureConfiguration.interval`），再乘电源档位系数。
        public var fallbackInterval: TimeInterval
        /// 一次请求里最多带多少个点击 / 滚动位置。
        public var maxPointerEvents: Int

        public static let `default` = Configuration(
            minInterval: 0.2, softMinInterval: 1.5, switchSettleDelay: 0.75, clickSettleDelay: 0.3,
            maxSettleWait: 2, maxPerMinute: 30,
            fallbackInterval: ScreenCaptureConfiguration.default.interval, maxPointerEvents: 8
        )

        public init(
            minInterval: TimeInterval, softMinInterval: TimeInterval, switchSettleDelay: TimeInterval,
            clickSettleDelay: TimeInterval, maxSettleWait: TimeInterval, maxPerMinute: Int,
            fallbackInterval: TimeInterval, maxPointerEvents: Int
        ) {
            self.minInterval = minInterval
            self.softMinInterval = softMinInterval
            self.switchSettleDelay = switchSettleDelay
            self.clickSettleDelay = clickSettleDelay
            self.maxSettleWait = maxSettleWait
            self.maxPerMinute = maxPerMinute
            self.fallbackInterval = fallbackInterval
            self.maxPointerEvents = maxPointerEvents
        }

        public enum ValidationError: Error, Equatable {
            case minIntervalNotPositive(TimeInterval)
            case softMinIntervalBelowMinInterval(TimeInterval)
            case settleDelayOutOfRange(TimeInterval)
            case maxPerMinuteNotPositive(Int)
            case fallbackIntervalOutOfRange(TimeInterval)
            case maxPointerEventsNotPositive(Int)
        }

        public func validate() throws {
            guard minInterval > 0, minInterval.isFinite else { throw ValidationError.minIntervalNotPositive(minInterval) }
            guard softMinInterval >= minInterval, softMinInterval.isFinite else {
                throw ValidationError.softMinIntervalBelowMinInterval(softMinInterval)
            }
            // 稳定等待不能超过它自己的总上限，否则"最多等这么久"不成立。
            for delay in [switchSettleDelay, clickSettleDelay] {
                guard delay >= 0, delay <= maxSettleWait else { throw ValidationError.settleDelayOutOfRange(delay) }
            }
            guard maxSettleWait.isFinite else { throw ValidationError.settleDelayOutOfRange(maxSettleWait) }
            guard maxPerMinute >= 1 else { throw ValidationError.maxPerMinuteNotPositive(maxPerMinute) }
            // 兜底比最小间隔还密就不再是兜底。
            guard fallbackInterval >= minInterval, fallbackInterval.isFinite else {
                throw ValidationError.fallbackIntervalOutOfRange(fallbackInterval)
            }
            guard maxPointerEvents >= 1 else { throw ValidationError.maxPointerEventsNotPositive(maxPointerEvents) }
        }
    }

    /// 只有计数。
    public struct Stats: Sendable, Equatable {
        /// 收到的信号总数。
        public var received = 0
        /// 并入已有等待窗口的信号数（没有单独产生一次采集）。
        public var merged = 0
        /// 未激活（用户暂停、停止、系统阻止）期间丢弃的信号数。
        public var droppedInactive = 0
        /// 因电源档位（省电、`paused`）丢弃的信号数。
        public var droppedByProfile = 0
        /// 因每分钟上限被推迟的等待窗口数。
        public var rateLimited = 0
        /// 发出的采集请求数，按主因分类。
        public var requests: [CaptureTrigger.Kind: Int] = [:]

        public init() {}

        public var totalRequests: Int { requests.values.reduce(0, +) }
    }

    private struct Pending: Sendable {
        var firstAt: UInt64
        /// 稳定等待到期的时刻。
        var readyAt: UInt64
        var kinds: Set<CaptureTrigger.Kind>
        /// 每种原因最近一个信号自带的说明（目前只有 `sustained`）。
        var details: [CaptureTrigger.Kind: String] = [:]
        var pointerEvents: [CaptureRequest.PointerEvent] = []
        var countedAsRateLimited = false
    }

    private static let rateWindow: UInt64 = 60_000_000_000

    private var config: Configuration
    private var active = false
    private var pending: Pending?
    /// 上一次发出请求的时刻。激活后尚未发出过请求时为 nil。
    private var lastRequestAt: UInt64?
    /// 最近一次激活（启动、恢复、离开 `paused` 档）的时刻。
    private var activatedAt: UInt64 = 0
    /// 最近 60 秒内发出的请求时刻，升序。暂停不清空：上限约束的是真实的采集频率。
    private var recent: [UInt64] = []

    public private(set) var stats = Stats()

    public init(configuration: Configuration = .default) {
        self.config = configuration
    }

    public var configuration: Configuration {
        get { config }
        set { config = newValue }
    }

    public var isActive: Bool { active }
    /// 是否有信号在等待窗口里。
    public var hasPending: Bool { pending != nil }

    // MARK: - 启停

    /// 启动或恢复。之前的等待窗口与间隔状态全部作废；画面稳定（`switchSettleDelay`）后先做一次定时采集，
    /// 让启动 / 恢复后的状态尽快有一条记录。暂停期间的信号不会补发：它们在 `submit` 里已被丢弃。
    public mutating func activate(at now: UInt64) {
        active = true
        pending = nil
        lastRequestAt = nil
        activatedAt = now
    }

    /// 暂停或停止。丢掉等待窗口；之后的信号被丢弃，`poll` 不再产生请求。
    public mutating func deactivate() {
        active = false
        pending = nil
    }

    // MARK: - 信号

    public mutating func submit(_ signal: TriggerSignal, profile: PowerProfile) {
        stats.received += 1
        guard active else {
            stats.droppedInactive += 1
            return
        }
        guard profile.allowsEventTriggers else {
            stats.droppedByProfile += 1
            return
        }

        let ready = signal.monoTime &+ MonoTime.nanoseconds(Self.settleDelay(for: signal.kind, config))
        var window: Pending
        if let current = pending {
            stats.merged += 1
            window = current
            let cap = current.firstAt &+ MonoTime.nanoseconds(config.maxSettleWait)
            window.readyAt = max(current.readyAt, min(ready, cap))
            window.kinds.insert(signal.kind)
        } else {
            window = Pending(firstAt: signal.monoTime, readyAt: ready, kinds: [signal.kind])
        }
        // 同一原因以最近一个信号为准：兜底之后来了真正的停顿，就不再标 sustained。
        window.details[signal.kind] = signal.trigger.detail
        if let location = signal.location {
            window.pointerEvents.append(.init(kind: signal.kind, location: location, monoTime: signal.monoTime))
            if window.pointerEvents.count > config.maxPointerEvents {
                window.pointerEvents.removeFirst(window.pointerEvents.count - config.maxPointerEvents)
            }
        }
        pending = window
    }

    // MARK: - 轮询

    /// 此刻是否该采集。返回请求时即视为采集已发生（间隔与速率从这一刻算起）。
    public mutating func poll(at now: UInt64, profile: PowerProfile) -> CaptureRequest? {
        guard active else { return nil }
        guard profile.capturesScreen else {
            // paused 档：什么都不采，也不留着信号等以后补发。离开该档时按"刚恢复"处理。
            pending = nil
            lastRequestAt = nil
            activatedAt = now
            return nil
        }
        if !profile.allowsEventTriggers { pending = nil }
        recent.removeAll { $0 &+ Self.rateWindow <= now }

        let fallbackAt = fallbackDue(profile)
        guard let window = pending else {
            guard let fallbackAt, now >= fallbackAt else { return nil }
            return emit(kinds: [.timer], details: [:], pointerEvents: [], at: now)
        }

        let unthrottled = dueIgnoringRate(window)
        var due = unthrottled
        if let release = rateRelease, release > unthrottled {
            due = release
            if now >= unthrottled, !window.countedAsRateLimited {
                stats.rateLimited += 1
                pending?.countedAsRateLimited = true
            }
        }
        if let fallbackAt { due = min(due, max(fallbackAt, window.readyAt)) }
        guard now >= due else { return nil }
        return emit(kinds: window.kinds, details: window.details, pointerEvents: window.pointerEvents, at: now)
    }

    /// 下一次 `poll` 可能产生请求的时刻；未激活或 `paused` 档时为 nil。运行循环据此决定最多睡多久。
    public func nextDeadline(profile: PowerProfile) -> UInt64? {
        guard active, profile.capturesScreen else { return nil }
        let fallbackAt = fallbackDue(profile)
        guard let window = pending, profile.allowsEventTriggers else { return fallbackAt }
        var due = dueIgnoringRate(window)
        if let release = rateRelease { due = max(due, release) }
        if let fallbackAt { due = min(due, max(fallbackAt, window.readyAt)) }
        return due
    }

    // MARK: - 规则

    /// 合并时保留哪个原因：数值大的优先。
    /// `manual`、`clipboard`、`visualChange` 目前没有信号来源，位置是按含义预排的，接入时再确认。
    static func priority(_ kind: CaptureTrigger.Kind) -> Int {
        switch kind {
        case .manual: 8
        case .appSwitch: 7
        case .windowFocus: 6
        case .click: 5
        case .clipboard: 4
        case .scrollStop: 3
        case .typingPause: 2
        case .visualChange: 1
        case .timer: 0
        }
    }

    /// 软触发：用户还在同一个界面里连续操作，单独出现时不值得紧跟着上一次采集再采。
    static func isSoft(_ kind: CaptureTrigger.Kind) -> Bool {
        switch kind {
        case .typingPause, .scrollStop, .clipboard, .visualChange: true
        case .manual, .appSwitch, .windowFocus, .click, .timer: false
        }
    }

    private static func settleDelay(for kind: CaptureTrigger.Kind, _ config: Configuration) -> TimeInterval {
        switch kind {
        case .appSwitch, .windowFocus: config.switchSettleDelay
        case .click: config.clickSettleDelay
        case .manual, .clipboard, .scrollStop, .typingPause, .visualChange, .timer: 0
        }
    }

    private func dueIgnoringRate(_ window: Pending) -> UInt64 {
        var due = window.readyAt
        if let last = lastRequestAt {
            due = max(due, last &+ MonoTime.nanoseconds(config.minInterval))
            if window.kinds.allSatisfy(Self.isSoft) {
                due = max(due, last &+ MonoTime.nanoseconds(config.softMinInterval))
            }
        }
        return due
    }

    /// 每分钟上限放行的时刻：最近的请求里倒数第 `maxPerMinute` 个滑出 60 秒窗口时。未达上限为 nil。
    private var rateRelease: UInt64? {
        guard recent.count >= config.maxPerMinute else { return nil }
        return recent[recent.count - config.maxPerMinute] &+ Self.rateWindow
    }

    private func fallbackDue(_ profile: PowerProfile) -> UInt64? {
        guard let last = lastRequestAt else {
            return activatedAt &+ MonoTime.nanoseconds(config.switchSettleDelay)
        }
        let interval = config.fallbackInterval * profile.intervalMultiplier
        guard interval.isFinite else { return nil }
        return last &+ MonoTime.nanoseconds(interval)
    }

    private mutating func emit(
        kinds: Set<CaptureTrigger.Kind>, details: [CaptureTrigger.Kind: String],
        pointerEvents: [CaptureRequest.PointerEvent], at now: UInt64
    ) -> CaptureRequest {
        let ordered = kinds.sorted { Self.priority($0) > Self.priority($1) }
        let primary = ordered[0]
        var parts: [String] = []
        if let own = details[primary] { parts.append(own) }
        parts.append(contentsOf: ordered.dropFirst().map { "+\($0.rawValue)" })

        pending = nil
        lastRequestAt = now
        recent.append(now)
        stats.requests[primary, default: 0] += 1
        return CaptureRequest(
            trigger: CaptureTrigger(primary, detail: parts.isEmpty ? nil : parts.joined(separator: " ")),
            monoTime: now,
            pointerEvents: pointerEvents
        )
    }
}
