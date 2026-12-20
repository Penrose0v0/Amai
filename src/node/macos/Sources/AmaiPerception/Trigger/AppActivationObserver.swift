import AppKit
import Foundation

/// 把 `NSWorkspace.didActivateApplicationNotification` 转成"前台应用换成了哪个 pid"。不需要任何权限。
///
/// 只取 pid：触发信号不需要知道是哪个应用，应用名与 bundle id 不离开通知回调。
/// 通知观察者属于主线程对象，因此类本身是 `@MainActor`（同 `InteractionMonitor`）。
@MainActor
public final class AppActivationObserver {
    private var observer: NSObjectProtocol?

    public nonisolated init() {}

    /// `onActivate` 在主队列上被调用，应当很快返回（例如起一个 Task 转给 `CaptureTriggerLoop.appActivated`）。
    public func start(onActivate: @escaping @Sendable (Int32) -> Void) {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            onActivate(app.processIdentifier)
        }
    }

    public func stop() {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observer = nil
    }
}
