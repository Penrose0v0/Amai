import CoreGraphics
import Foundation

/// 一次读到的输入事件累计计数与鼠标位置。
///
/// 只有"发生了多少次"与"鼠标在哪"，没有键值、修饰键状态或任何内容。计数是系统会话级的累计值，
/// 单独一次读数没有意义，由 `TriggerDetector` 比较相邻两次读数得到"这段时间有没有输入"。
public struct EventCounterSample: Sendable, Equatable {
    public var keyDown: UInt32
    public var leftMouseDown: UInt32
    public var rightMouseDown: UInt32
    public var otherMouseDown: UInt32
    public var scrollWheel: UInt32
    /// 读数时刻的鼠标位置。全局坐标，CoreGraphics 约定（原点在主显示器左上角，y 向下），
    /// 与窗口清单里窗口的 frame 是同一个坐标系。读不到时为 nil。
    public var mouseLocation: CGPoint?

    public init(
        keyDown: UInt32 = 0, leftMouseDown: UInt32 = 0, rightMouseDown: UInt32 = 0,
        otherMouseDown: UInt32 = 0, scrollWheel: UInt32 = 0, mouseLocation: CGPoint? = nil
    ) {
        self.keyDown = keyDown
        self.leftMouseDown = leftMouseDown
        self.rightMouseDown = rightMouseDown
        self.otherMouseDown = otherMouseDown
        self.scrollWheel = scrollWheel
        self.mouseLocation = mouseLocation
    }
}

/// 输入事件计数的来源。小协议 + 系统实现，便于在测试中用合成序列替换。
public protocol EventCounterSource: Sendable {
    func sample() -> EventCounterSample
}

/// 系统实现：`CGEventSource.counterForEventType` 与 `CGEvent(source:)` 的当前位置。
///
/// 两者都不需要任何权限（不是输入监控，也不是辅助功能），不会触发授权弹窗。
/// 用 `.combinedSessionState`：包含硬件输入与其他进程合成的输入，等价于"这个登录会话里发生过的输入"。
///
/// 实测（重构实验 E1）：计数器只在约 500 ms 的固定节拍上更新，所以从输入发生到这里能读到变化有 0–500 ms 的延迟，
/// 再加上轮询周期。因此判定"静默了多久"必须用"计数何时变化 + 自己的时钟"，阈值也必须大于这个节拍
/// （见 `CaptureTriggerConfiguration.validate()`）。
public struct SystemEventCounterSource: EventCounterSource {
    /// 系统计数器的更新节拍（秒）。E1 的实测值，不是文档保证的行为，系统升级后需要复测。
    public static let counterUpdateInterval: TimeInterval = 0.5

    public init() {}

    public func sample() -> EventCounterSample {
        EventCounterSample(
            keyDown: Self.count(.keyDown),
            leftMouseDown: Self.count(.leftMouseDown),
            rightMouseDown: Self.count(.rightMouseDown),
            otherMouseDown: Self.count(.otherMouseDown),
            scrollWheel: Self.count(.scrollWheel),
            mouseLocation: CGEvent(source: nil)?.location
        )
    }

    private static func count(_ type: CGEventType) -> UInt32 {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: type)
    }
}
