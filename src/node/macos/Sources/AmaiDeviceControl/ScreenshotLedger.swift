import AmaiCore
import AmaiPerception
import CoreGraphics
import Foundation

/// 交给 Agent 的一张截图，以及截它的时候屏幕上有什么。Agent 说"点这张图的 (x, y)"时，据此换算位置、判断画面是不是还一样。
struct TakenScreenshot: Sendable {
    var id: String
    /// 交出去的图的大小（像素）。
    var width: Int
    var height: Int
    var display: DisplayGeometry
    /// 截图时前台应用（不算 Amai 自己）的进程。
    var frontPid: pid_t?
    /// 截图之前的窗口，从前到后，不含 Amai 自己的。取在截图之前：之后才出现的窗口，画面里没有，也不会被当成"没变"。
    var windows: [RawWindow]
    var takenAt: ContinuousClock.Instant

    /// 图上一个像素的中心在屏幕上的位置（全局坐标，点）。不在图里时为 nil。
    func point(x: Int32, y: Int32) -> CGPoint? {
        guard x >= 0, y >= 0, Int(x) < width, Int(y) < height else { return nil }
        return CGPoint(
            x: display.bounds.minX + (CGFloat(x) + 0.5) * display.bounds.width / CGFloat(width),
            y: display.bounds.minY + (CGFloat(y) + 0.5) * display.bounds.height / CGFloat(height)
        )
    }
}

/// 最近的几张截图。只在内存里，过一会儿就不认了。
struct ScreenshotLedger: Sendable {
    static let lifetime: Duration = .seconds(300)
    static let capacity = 8

    private var taken: [TakenScreenshot] = []

    mutating func add(_ screenshot: TakenScreenshot) {
        taken.append(screenshot)
        if taken.count > Self.capacity { taken.removeFirst(taken.count - Self.capacity) }
    }

    func screenshot(_ id: String, now: ContinuousClock.Instant) -> TakenScreenshot? {
        taken.first { $0.id == id && now - $0.takenAt <= Self.lifetime }
    }

    mutating func removeAll() { taken = [] }
}

/// 屏幕上一个位置从上到下叠着哪些窗口，直到第一个挡住下面的普通窗口为止。
///
/// 浮层（菜单、菜单栏、别的应用铺满屏幕的透明层）在更高的层，不当作"挡住了"：只看最上面一个，下面的窗口换了也看不出来。
enum WindowStack {
    static func at(_ point: CGPoint, in windows: [RawWindow]) -> [RawWindow] {
        var stack: [RawWindow] = []
        for window in windows where window.alpha > 0 && window.frame.contains(point) {
            stack.append(window)
            if window.layer <= 0, window.alpha >= 0.99 { break }
        }
        return stack
    }

    /// 两次看到的是不是同样的窗口、在同样的位置。
    static func same(_ a: [RawWindow], _ b: [RawWindow]) -> Bool {
        a.map(\.windowId) == b.map(\.windowId) && a.map(\.frame) == b.map(\.frame)
    }

    /// 应用最靠前的普通窗口。键盘输入到它那里。
    static func front(of pid: pid_t, in windows: [RawWindow]) -> RawWindow? {
        windows.first { $0.pid == pid && $0.layer == 0 && $0.alpha > 0 }
    }
}
