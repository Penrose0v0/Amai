import AppKit
import Carbon
import CoreGraphics
import Foundation

// 采集器依赖的系统信息源。每个都是小协议 + 系统实现，便于在测试中替换。

// MARK: - 空闲时长

public protocol IdleTimeSource: Sendable {
    /// 距上次任意用户输入的秒数。
    func secondsSinceLastInput() -> TimeInterval
    /// 距上次键盘按键的秒数。没有这个信息的实现返回 nil（默认）。
    func secondsSinceLastKeyDown() -> TimeInterval?
}

extension IdleTimeSource {
    public func secondsSinceLastKeyDown() -> TimeInterval? { nil }
}

/// 不需要任何权限。对多种事件类型取最小值，等价于"任意输入"。
public struct SystemIdleTimeSource: IdleTimeSource {
    public init() {}

    public func secondsSinceLastInput() -> TimeInterval {
        let types: [CGEventType] = [
            .keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown,
            .otherMouseDown, .scrollWheel, .leftMouseDragged, .rightMouseDragged,
        ]
        return types
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
            .min() ?? 0
    }

    /// 只看 keyDown：同样零权限，读不到键值，也不是次数。用 HID 状态，主要反映硬件输入；
    /// 其他进程合成的按键（自动化工具、远程控制、通用控制）是否计入取决于注入的层级，**没有实测**。
    public func secondsSinceLastKeyDown() -> TimeInterval? {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    }
}

// MARK: - 安全输入

public protocol SecureInputDetector: Sendable {
    /// 系统安全输入模式（密码框获得焦点）是否激活。
    func isSecureInputActive() -> Bool
}

public struct SystemSecureInputDetector: SecureInputDetector {
    public init() {}

    public func isSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }
}

// MARK: - 前台应用

public struct FrontmostApp: Sendable, Equatable {
    public let name: String?
    public let bundleId: String?
    public let pid: Int32

    public init(name: String?, bundleId: String?, pid: Int32) {
        self.name = name
        self.bundleId = bundleId
        self.pid = pid
    }
}

public protocol FrontmostAppSource: Sendable {
    func frontmostApp() async -> FrontmostApp?
}

public struct SystemFrontmostAppSource: FrontmostAppSource {
    public init() {}

    public func frontmostApp() async -> FrontmostApp? {
        await MainActor.run {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return FrontmostApp(
                name: app.localizedName,
                bundleId: app.bundleIdentifier,
                pid: app.processIdentifier
            )
        }
    }
}
