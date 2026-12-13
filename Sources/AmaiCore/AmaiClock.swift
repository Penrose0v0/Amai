import Foundation

/// 可注入的时间源，便于测试与回放。命名避开标准库的 `Clock`。
public protocol AmaiClock: Sendable {
    func now() -> Date
    /// 单调时钟，纳秒。
    func monotonicNanoseconds() -> UInt64
}

public struct SystemClock: AmaiClock {
    public init() {}

    public func now() -> Date { Date() }

    public func monotonicNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }
}

/// 系统自开机以来累计睡了多久：包含睡眠的单调时钟减去不包含睡眠的单调时钟。
///
/// 只用来比较两次读数的差（"这段时间里系统睡过没有"），不依赖任何睡眠 / 唤醒通知——
/// 合盖期间系统短暂的后台唤醒（DarkWake）不一定通知到应用，时钟不会漏。
public enum SystemSleepTime {
    public static func seconds() -> TimeInterval {
        let includingSleep = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let awakeOnly = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return includingSleep > awakeOnly ? TimeInterval(includingSleep - awakeOnly) / 1_000_000_000 : 0
    }
}
