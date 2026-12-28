import AmaiCore
import AppKit

/// Amai 自己的窗口怎么给 Agent 的操作让开。
///
/// 点击与键盘输入从不落到自己的窗口上：批准的按钮在那里，否则 Agent 可以批准自己。
@MainActor
public protocol OwnWindowsYielding: Sendable {
    /// 自己的窗口对鼠标透明（或恢复原样）：点击穿过它们，落在下面的窗口上。
    func setMouseTransparent(_ transparent: Bool)
    /// 交出键盘焦点。返回 false 表示交不出去：Amai 自己是前台应用。
    func yieldKeyboard() async -> Bool
}

@MainActor
public final class OwnWindows: OwnWindowsYielding {
    /// 交出键盘焦点之前调用：聊天面板据此知道接下来失去焦点不是用户点了别处，不该收起。
    private let willYieldKeyboard: @MainActor () -> Void
    private var changed: [NSWindow] = []

    public init(willYieldKeyboard: @escaping @MainActor () -> Void = {}) {
        self.willYieldKeyboard = willYieldKeyboard
    }

    public func setMouseTransparent(_ transparent: Bool) {
        if transparent {
            changed = NSApp.windows.filter { !$0.ignoresMouseEvents }
            changed.forEach { $0.ignoresMouseEvents = true }
        } else {
            changed.forEach { $0.ignoresMouseEvents = false }
            changed = []
        }
    }

    public func yieldKeyboard() async -> Bool {
        // 主窗口或设置在前台：键盘属于 Amai，要用户自己换到别的应用（或由一次点击换过去）。
        // 不能问 `NSApp.isActive`：不激活应用的面板拿着键盘时，它也说是。
        guard !NSRunningApplication.current.isActive else { return false }
        guard let panel = NSApp.keyWindow else { return true }
        willYieldKeyboard()
        // 不激活应用的面板拿着键盘时，把它移出屏幕，键盘就回到前台应用；再放回来，但不要键盘。
        panel.orderOut(nil)
        panel.orderFrontRegardless()
        for _ in 0..<25 where NSApp.keyWindow != nil { _ = try? await Deadline.sleep(for: .milliseconds(20)) }
        guard NSApp.keyWindow == nil else { return false }
        // 前台应用的窗口接过键盘也要一点时间。
        _ = try? await Deadline.sleep(for: .milliseconds(80))
        return true
    }
}
