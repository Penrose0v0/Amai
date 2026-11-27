import AmaiCore
import CoreGraphics
import Foundation

/// 一个触发信号：发生了什么（`CaptureTrigger`）、何时被发现、发现时鼠标在哪。
///
/// 信号只说明"此刻值得采集一次"，是否真的采集、何时采集由 `CaptureScheduler` 决定。
public struct TriggerSignal: Sendable, Equatable {
    public let trigger: CaptureTrigger
    /// 发现时刻，单调时钟纳秒（同 `AmaiClock.monotonicNanoseconds()`）。比事件真实发生的时刻晚 0–500 ms 加一个轮询周期。
    public let monoTime: UInt64
    /// 点击与滚动信号：最近一次观察到该类计数变化时的鼠标位置（全局坐标，原点在主显示器左上角）。
    /// 事件落在哪个窗口由窗口清单结合这个位置判断。其他信号为 nil。
    public let location: CGPoint?

    public var kind: CaptureTrigger.Kind { trigger.kind }

    public init(_ kind: CaptureTrigger.Kind, at monoTime: UInt64, location: CGPoint? = nil, detail: String? = nil) {
        self.trigger = CaptureTrigger(kind, detail: detail)
        self.monoTime = monoTime
        self.location = location
    }
}

/// 把"计数采样序列 + 应用激活 + 焦点窗口变化"归一成触发信号。纯逻辑：不读系统、不持有时钟，时间由调用方传入。
///
/// 规则：
/// - **click**：任一鼠标按键的按下计数变了。
/// - **typingPause**：keyDown 计数变过，随后连续 `typingPause` 秒没有再变。持续输入期间不触发；
///   连续输入超过 `typingSustained` 秒仍未停顿时兜底触发一次（`detail == "sustained"`），之后每满这么久再触发一次。
/// - **scrollStop**：scrollWheel 计数变过，随后连续 `scrollStop` 秒没有再变；连续滚动同样有 `scrollSustained` 兜底。
/// - **appSwitch**：前台应用（pid）变了。应用激活通知与"焦点窗口换到了另一个进程"是同一件事的两个来源，
///   谁先到谁触发，另一个不重复触发。
/// - **windowFocus**：同一进程内焦点窗口变了。
///
/// "静默"用"上一次观察到计数变化的时刻"与传入的时间计算，不依赖系统的 `secondsSinceLastEventType`
/// （它在计数刚变化时读到约 500 ms，偶尔 1500 ms，见 E1）。
///
/// 不取键值，也不输出按键或点击的次数：密码框里敲了几下不应该能从信号里看出来。
public struct TriggerDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// 输入停顿：keyDown 计数静默这么久算一次停顿。E1：1500 ms 可行。**待真实使用标定。**
        public var typingPause: TimeInterval
        /// 连续输入兜底：一直在输入、没有出现停顿时，每隔这么久触发一次。**待真实使用标定。**
        public var typingSustained: TimeInterval
        /// 滚动停止：scrollWheel 计数静默这么久算停止。E1：200 ms 不可行（5 次里 3 次被后续事件推翻），
        /// 700 ms 没有被推翻。**待真实使用标定。**
        public var scrollStop: TimeInterval
        /// 连续滚动兜底，含义同 `typingSustained`。**待真实使用标定。**
        public var scrollSustained: TimeInterval

        public static let `default` = Configuration(
            typingPause: 1.5, typingSustained: 10, scrollStop: 0.7, scrollSustained: 5
        )

        public init(typingPause: TimeInterval, typingSustained: TimeInterval, scrollStop: TimeInterval, scrollSustained: TimeInterval) {
            self.typingPause = typingPause
            self.typingSustained = typingSustained
            self.scrollStop = scrollStop
            self.scrollSustained = scrollSustained
        }
    }

    /// 兜底触发信号的 `detail`：不是真的停顿 / 停止，而是连续活动太久。
    public static let sustainedDetail = "sustained"

    /// 一轮连续活动（输入或滚动）。
    private struct Burst: Sendable {
        /// 最近一次观察到计数变化的时刻。
        var lastChangeAt: UInt64
        /// 兜底计时的起点：这一轮开始的时刻，每次兜底触发后前移。
        var anchorAt: UInt64
        var location: CGPoint?
    }

    private struct FocusedWindow: Sendable, Equatable {
        var windowId: UInt32?
        var pid: Int32
    }

    private var config: Configuration
    private var baseline: EventCounterSample?
    private var typing: Burst?
    private var scrolling: Burst?
    private var activePid: Int32?
    private var focused: FocusedWindow?

    public init(configuration: Configuration = .default) {
        self.config = configuration
    }

    public var configuration: Configuration {
        get { config }
        set { config = newValue }
    }

    /// 丢掉全部状态。暂停、停止、省电档、锁屏之后调用：下一次采样只建立新基线，
    /// 期间发生的输入与切换不会被当成新信号补发。
    public mutating func reset() {
        baseline = nil
        typing = nil
        scrolling = nil
        activePid = nil
        focused = nil
    }

    /// 喂入一次计数采样，返回这次采样得出的信号（通常为空）。第一次采样只建立基线。
    ///
    /// 采样间隔不需要均匀：计数是累计值，轮询被推迟时不会丢输入，只是发现得更晚。
    public mutating func ingest(_ sample: EventCounterSample, at now: UInt64) -> [TriggerSignal] {
        guard let previous = baseline else {
            baseline = sample
            return []
        }
        baseline = sample
        var signals: [TriggerSignal] = []

        // 只看"变了没有"：计数器可能回绕，也可能在会话切换时重置，差值的大小不可靠。
        if sample.leftMouseDown != previous.leftMouseDown
            || sample.rightMouseDown != previous.rightMouseDown
            || sample.otherMouseDown != previous.otherMouseDown {
            signals.append(TriggerSignal(.click, at: now, location: sample.mouseLocation))
        }

        Self.noteActivity(&typing, changed: sample.keyDown != previous.keyDown, at: now, location: nil)
        // 滚动信号带的是最后一次滚动时的位置：停止判定出来时（700 ms 之后）鼠标可能已经移走了。
        Self.noteActivity(&scrolling, changed: sample.scrollWheel != previous.scrollWheel, at: now, location: sample.mouseLocation)

        if let signal = Self.evaluate(&scrolling, .scrollStop, quiet: config.scrollStop, sustained: config.scrollSustained, at: now) {
            signals.append(signal)
        }
        if let signal = Self.evaluate(&typing, .typingPause, quiet: config.typingPause, sustained: config.typingSustained, at: now) {
            signals.append(signal)
        }
        return signals
    }

    /// 应用激活（`NSWorkspace.didActivateApplicationNotification`）。只需要 pid，不需要应用名。
    public mutating func appActivated(pid: Int32, at now: UInt64) -> TriggerSignal? {
        guard pid != activePid else { return nil }
        activePid = pid
        return TriggerSignal(.appSwitch, at: now)
    }

    /// 焦点窗口变化。由窗口清单在 `(windowId, pid)` 变化时喂入；重置后的第一次调用只建立基线，不产生信号。
    /// `windowId` 为 nil 表示该进程此刻没有可识别的焦点窗口。
    public mutating func focusedWindowChanged(windowId: UInt32?, pid: Int32, at now: UInt64) -> TriggerSignal? {
        let next = FocusedWindow(windowId: windowId, pid: pid)
        guard let previous = focused else {
            focused = next
            if activePid == nil { activePid = pid }
            return nil
        }
        guard next != previous else { return nil }
        focused = next
        if pid != previous.pid {
            // 换了进程：这是应用切换。激活通知已经报过就不再报；没报过（例如不激活应用的浮动面板拿到焦点）由这里报。
            return appActivated(pid: pid, at: now)
        }
        return TriggerSignal(.windowFocus, at: now)
    }

    /// 下一个需要再看一眼的时刻（某个静默或兜底阈值到期）。没有进行中的输入 / 滚动时为 nil。
    /// 运行循环按固定周期轮询，不依赖它；留给测试与以后的自适应轮询。
    public var nextDeadline: UInt64? {
        let candidates = [
            typing.map { Self.deadline($0, quiet: config.typingPause, sustained: config.typingSustained) },
            scrolling.map { Self.deadline($0, quiet: config.scrollStop, sustained: config.scrollSustained) },
        ]
        return candidates.compactMap { $0 }.min()
    }

    // MARK: - 连续活动

    private static func noteActivity(_ burst: inout Burst?, changed: Bool, at now: UInt64, location: CGPoint?) {
        guard changed else { return }
        if burst == nil {
            burst = Burst(lastChangeAt: now, anchorAt: now, location: location)
        } else {
            burst?.lastChangeAt = now
            burst?.location = location
        }
    }

    private static func evaluate(
        _ burst: inout Burst?, _ kind: CaptureTrigger.Kind, quiet: TimeInterval, sustained: TimeInterval, at now: UInt64
    ) -> TriggerSignal? {
        guard let current = burst else { return nil }
        if now >= current.lastChangeAt &+ MonoTime.nanoseconds(quiet) {
            burst = nil
            return TriggerSignal(kind, at: now, location: current.location)
        }
        if now >= current.anchorAt &+ MonoTime.nanoseconds(sustained) {
            burst?.anchorAt = now
            return TriggerSignal(kind, at: now, location: current.location, detail: sustainedDetail)
        }
        return nil
    }

    private static func deadline(_ burst: Burst, quiet: TimeInterval, sustained: TimeInterval) -> UInt64 {
        min(burst.lastChangeAt &+ MonoTime.nanoseconds(quiet), burst.anchorAt &+ MonoTime.nanoseconds(sustained))
    }
}

/// 单调时钟（纳秒）与时长（秒）之间的换算。
enum MonoTime {
    /// 时长换算成纳秒。负数按 0、过大或非有限值按上限处理，后续加法不会溢出。
    static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        guard seconds > 0 else { return 0 }
        let value = seconds * 1_000_000_000
        return value < Double(limit) ? UInt64(value) : limit
    }

    /// 从 `earlier` 到 `later` 的秒数；`later` 不晚于 `earlier` 时为 0。
    static func seconds(from earlier: UInt64, to later: UInt64) -> TimeInterval {
        later > earlier ? TimeInterval(later - earlier) / 1_000_000_000 : 0
    }

    private static let limit = UInt64.max / 4
}
