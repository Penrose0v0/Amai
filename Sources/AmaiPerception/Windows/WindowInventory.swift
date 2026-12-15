import AmaiCore
import AppKit
import CoreGraphics
import Foundation

/// 系统窗口列表里的一项，尚未过滤。
public struct RawWindow: Sendable, Equatable {
    public var windowId: UInt32
    public var pid: pid_t
    /// 所属进程是否解析成了应用。解析不出来时无法确认它不是被排除的应用，窗口按排除处理。
    public var isOwnerKnown: Bool
    public var bundleId: String?
    public var appName: String?
    /// nil 表示读不到（没有屏幕录制权限时系统不给标题），与空标题不同。
    public var title: String?
    /// 全局坐标。
    public var frame: CGRect
    public var layer: Int
    public var alpha: Double

    public init(
        windowId: UInt32, pid: pid_t, isOwnerKnown: Bool = true, bundleId: String? = nil, appName: String? = nil,
        title: String? = nil, frame: CGRect, layer: Int = 0, alpha: Double = 1
    ) {
        self.windowId = windowId
        self.pid = pid
        self.isOwnerKnown = isOwnerKnown
        self.bundleId = bundleId
        self.appName = appName
        self.title = title
        self.frame = frame
        self.layer = layer
        self.alpha = alpha
    }
}

public struct WindowListSnapshot: Sendable, Equatable {
    /// 屏幕上的窗口，**从前到后**。
    public var windows: [RawWindow]
    public var displays: [DisplayGeometry]

    public init(windows: [RawWindow], displays: [DisplayGeometry]) {
        self.windows = windows
        self.displays = displays
    }
}

public enum WindowListError: Error, Equatable {
    /// 系统没有给出窗口列表，或列表明显不完整。
    case unavailable
    case noDisplay
}

/// 窗口列表的 I/O 边界。真实实现走 `CGWindowListCopyWindowInfo`，测试用假源。
///
/// 读不到时必须抛错而不是返回空列表：调用方据此放弃这一批的窗口级采集（空列表会被当成"屏幕上没有需要排除的窗口"）。
public protocol WindowListSource: Sendable {
    func snapshot() throws -> WindowListSnapshot
}

/// 哪些窗口值得单独成为一个"面"。
public struct WindowFilter: Sendable, Equatable {
    /// 普通窗口所在的层。菜单栏、Dock、浮动面板、弹出菜单在更高的层，不单独采集。
    public var layers: ClosedRange<Int>
    /// 宽或高小于此值（点）的窗口不单独采集（工具提示、小浮层）。它们仍然遮挡下面的窗口。
    public var minimumSize: CGSize
    /// 整体不透明度低于此值的窗口当作不存在：既不采集，也不算遮挡。
    public var minimumAlpha: Double
    /// 可见比例低于此值的窗口不单独采集（只露出一条边的窗口没有可用的内容）。
    public var minimumVisibleFraction: Double

    public init(
        layers: ClosedRange<Int> = 0...0,
        minimumSize: CGSize = CGSize(width: 120, height: 80),
        minimumAlpha: Double = 0.5,
        minimumVisibleFraction: Double = 0.05
    ) {
        self.layers = layers
        self.minimumSize = minimumSize
        self.minimumAlpha = minimumAlpha
        self.minimumVisibleFraction = minimumVisibleFraction
    }
}

/// 一个可见窗口：元数据、层级与可见区域。
public struct WindowInfo: Sendable, Equatable {
    public let windowId: UInt32
    public let pid: pid_t
    public let bundleId: String?
    public let appName: String?
    public let title: String?
    /// 全局坐标。
    public let frame: CGRect
    public let layer: Int
    /// 在本清单里的前后次序，0 最靠前。
    public let zOrder: Int
    /// 与窗口重叠面积最大的显示器。
    public let displayId: UInt32?
    public let isFocused: Bool
    /// 被上层窗口遮挡、被显示器边界裁掉之后剩下的部分：互不重叠的矩形，全局坐标。
    public let visibleRegion: [CGRect]
    /// 可见区域占窗口面积的比例，0–1。
    public let visibleFraction: Double

    public init(
        windowId: UInt32, pid: pid_t, bundleId: String? = nil, appName: String? = nil, title: String? = nil,
        frame: CGRect, layer: Int = 0, zOrder: Int = 0, displayId: UInt32? = nil, isFocused: Bool = false,
        visibleRegion: [CGRect], visibleFraction: Double
    ) {
        self.windowId = windowId
        self.pid = pid
        self.bundleId = bundleId
        self.appName = appName
        self.title = title
        self.frame = frame
        self.layer = layer
        self.zOrder = zOrder
        self.displayId = displayId
        self.isFocused = isFocused
        self.visibleRegion = visibleRegion
        self.visibleFraction = visibleFraction
    }
}

/// 某一时刻的可见窗口清单。纯计算的结果，不持有任何系统对象。
///
/// 可见区域是**按窗口几何估算**的，有两点需要知道：
/// - 只有普通层（`WindowFilter.layers`）里不透明度足够的窗口算遮挡。菜单栏、Dock、浮动面板、弹出菜单不算：
///   系统只给得出窗口的整体不透明度，分不清"不透明的面板"与"铺满全屏的透明浮层"，把后者算作遮挡会让整块屏幕变成不可见。
///   因此落在这些元素上的文字与点击会被归到它们下面的窗口。
/// - 窗口内部的透明部分（圆角、阴影）不考虑。
public struct WindowInventory: Sendable, Equatable {
    /// 从前到后。
    public let windows: [WindowInfo]
    /// 被隐私规则排除的窗口在屏幕上的可见区域（全局坐标）。只有几何，没有任何应用与标题信息。
    public let excludedRegions: [CGRect]
    /// 被排除的窗口个数。只用于状态显示与日志。
    public let excludedWindowCount: Int
    public let displays: [DisplayGeometry]
    /// 前台应用最靠前的那个窗口被隐私规则排除了。此时没有焦点窗口，而且原因不是"前台应用没有窗口"：
    /// 交互式读取据此拒绝读取，而不是改读别的窗口或整块屏幕。
    public let frontmostWindowExcluded: Bool

    public init(
        windows: [WindowInfo], excludedRegions: [CGRect], excludedWindowCount: Int = 0, displays: [DisplayGeometry],
        frontmostWindowExcluded: Bool = false
    ) {
        self.windows = windows
        self.excludedRegions = excludedRegions
        self.excludedWindowCount = excludedWindowCount
        self.displays = displays
        self.frontmostWindowExcluded = frontmostWindowExcluded
    }

    public var focusedWindow: WindowInfo? { windows.first(where: \.isFocused) }

    public func window(id: UInt32) -> WindowInfo? { windows.first { $0.windowId == id } }

    /// 全局坐标里的一个点落在哪个窗口上（用于把点击归到窗口）。
    /// 点在被排除的窗口上、在桌面上或在屏幕外时返回 nil：不会把它归到被排除窗口下面的那个窗口。
    public func window(at point: CGPoint) -> WindowInfo? {
        windows.first { WindowGeometry.contains($0.visibleRegion, point) }
    }

    public func windows(on displayId: UInt32) -> [WindowInfo] {
        guard let display = displays.first(where: { $0.displayId == displayId }) else { return [] }
        return windows.filter { WindowGeometry.intersects($0.visibleRegion, display.bounds) }
    }

    /// 由系统窗口列表算出清单。
    ///
    /// - Parameter frontmostPid: 前台应用。它最靠前的那个窗口记为焦点窗口——这是不读辅助功能时的近似：
    ///   应用的关键窗口通常就是它最靠前的普通窗口。前台应用最靠前的窗口被排除时，没有窗口被记为焦点窗口。
    public static func build(
        from snapshot: WindowListSnapshot, frontmostPid: pid_t?,
        filter: WindowFilter = WindowFilter(), privacy: WindowPrivacyPolicy = WindowPrivacyPolicy()
    ) -> WindowInventory {
        let displayBounds = snapshot.displays.map(\.bounds)
        var occluders: [(frame: CGRect, alpha: Double)] = []
        var windows: [WindowInfo] = []
        var excludedRegions: [CGRect] = []
        var excludedCount = 0
        var focusDecided = false
        var frontmostExcluded = false

        for raw in snapshot.windows {
            guard filter.layers.contains(raw.layer), raw.alpha >= filter.minimumAlpha,
                  raw.frame.width >= 1, raw.frame.height >= 1
            else { continue }
            let onScreen = WindowGeometry.clip(raw.frame, to: displayBounds)
            defer { occluders.append((raw.frame, raw.alpha)) }
            guard !onScreen.isEmpty else { continue }

            if case .excluded = privacy.decision(for: raw) {
                // 半透明的窗口挡不住下面的内容：算被排除窗口要涂黑的范围时，只有完全不透明的上层窗口才算遮挡。
                var visible = onScreen
                for occluder in occluders where occluder.alpha >= Self.opaqueAlpha {
                    visible = WindowGeometry.subtract(occluder.frame, from: visible)
                }
                excludedRegions += visible
                excludedCount += 1
                if raw.pid == frontmostPid {
                    if !focusDecided { frontmostExcluded = true }
                    focusDecided = true
                }
                continue
            }

            var visible = onScreen
            for occluder in occluders { visible = WindowGeometry.subtract(occluder.frame, from: visible) }
            let fraction = Double(WindowGeometry.area(visible) / WindowGeometry.area(raw.frame))
            guard raw.frame.width >= filter.minimumSize.width, raw.frame.height >= filter.minimumSize.height,
                  fraction >= filter.minimumVisibleFraction, !visible.isEmpty
            else { continue }

            let isFocused = !focusDecided && raw.pid == frontmostPid
            if isFocused { focusDecided = true }
            windows.append(WindowInfo(
                windowId: raw.windowId, pid: raw.pid, bundleId: raw.bundleId, appName: raw.appName, title: raw.title,
                frame: raw.frame, layer: raw.layer, zOrder: windows.count,
                displayId: display(for: raw.frame, in: snapshot.displays), isFocused: isFocused,
                visibleRegion: visible, visibleFraction: min(1, fraction)
            ))
        }
        return WindowInventory(
            windows: windows, excludedRegions: excludedRegions, excludedWindowCount: excludedCount,
            displays: snapshot.displays, frontmostWindowExcluded: frontmostExcluded
        )
    }

    /// 不低于此不透明度才算"完全不透明"。
    static let opaqueAlpha = 0.99

    private static func display(for frame: CGRect, in displays: [DisplayGeometry]) -> UInt32? {
        let best = displays.max {
            WindowGeometry.area($0.bounds.intersection(frame)) < WindowGeometry.area($1.bounds.intersection(frame))
        }
        guard let best, WindowGeometry.area(best.bounds.intersection(frame)) > 0 else { return nil }
        return best.displayId
    }
}

/// 系统窗口列表：`CGWindowListCopyWindowInfo`。只读窗口服务器里的元数据，不向任何应用发消息。
/// 窗口标题需要屏幕录制权限；没有权限时标题为 nil，依赖标题的隐私规则会把相关窗口按排除处理。
public struct SystemWindowListSource: WindowListSource {
    public init() {}

    public func snapshot() throws -> WindowListSnapshot {
        let displays = try Self.displays()
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]], !list.isEmpty
        else { throw WindowListError.unavailable }

        var owners: [pid_t: NSRunningApplication?] = [:]
        var windows: [RawWindow] = []
        windows.reserveCapacity(list.count)
        for entry in list {
            guard let number = entry[kCGWindowNumber as String] as? NSNumber,
                  let pid = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
            else {
                // 少了关键字段的条目无法判断是不是需要排除的窗口。
                throw WindowListError.unavailable
            }
            let owner: NSRunningApplication?
            if let cached = owners[pid.int32Value] {
                owner = cached
            } else {
                owner = NSRunningApplication(processIdentifier: pid.int32Value)
                owners[pid.int32Value] = owner
            }
            windows.append(RawWindow(
                windowId: number.uint32Value,
                pid: pid.int32Value,
                isOwnerKnown: owner != nil,
                bundleId: owner?.bundleIdentifier,
                appName: owner?.localizedName ?? entry[kCGWindowOwnerName as String] as? String,
                title: entry[kCGWindowName as String] as? String,
                frame: frame,
                layer: (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                alpha: (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            ))
        }
        return WindowListSnapshot(windows: windows, displays: displays)
    }

    static func displays() throws -> [DisplayGeometry] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { throw WindowListError.noDisplay }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success, count > 0 else { throw WindowListError.noDisplay }
        return ids.prefix(Int(count)).map { DisplayGeometry(displayId: $0, bounds: CGDisplayBounds($0)) }
    }
}
