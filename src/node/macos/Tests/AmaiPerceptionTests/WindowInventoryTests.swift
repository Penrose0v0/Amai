import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiPerception

/// 窗口清单测试用的假窗口列表。
struct FakeWindowList: WindowListSource {
    var result: Result<WindowListSnapshot, WindowListError>

    func snapshot() throws -> WindowListSnapshot { try result.get() }
}

enum WindowFixtures {
    static let main = DisplayGeometry(displayId: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
    /// 接在主屏右边的第二块屏。
    static let side = DisplayGeometry(displayId: 2, bounds: CGRect(x: 1000, y: 0, width: 800, height: 600))

    static func window(
        _ id: UInt32, pid: pid_t = 100, bundle: String? = "com.example.editor", title: String? = "Untitled",
        _ frame: CGRect, layer: Int = 0, alpha: Double = 1, ownerKnown: Bool = true
    ) -> RawWindow {
        RawWindow(
            windowId: id, pid: pid, isOwnerKnown: ownerKnown, bundleId: bundle, appName: "Editor", title: title,
            frame: frame, layer: layer, alpha: alpha
        )
    }

    static func inventory(
        _ windows: [RawWindow], displays: [DisplayGeometry] = [main], frontmostPid: pid_t? = nil,
        filter: WindowFilter = WindowFilter(), privacy: WindowPrivacyPolicy = WindowPrivacyPolicy(excludedBundleIds: [])
    ) -> WindowInventory {
        WindowInventory.build(
            from: WindowListSnapshot(windows: windows, displays: displays), frontmostPid: frontmostPid,
            filter: filter, privacy: privacy
        )
    }
}

@Suite("WindowGeometry")
struct WindowGeometryTests {
    @Test("subtracting a hole leaves non-overlapping pieces with the right total area")
    func subtract() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let pieces = WindowGeometry.subtract(CGRect(x: 25, y: 25, width: 50, height: 50), from: rect)
        #expect(pieces.count == 4)
        #expect(WindowGeometry.area(pieces) == 7500)
        for (i, a) in pieces.enumerated() {
            for b in pieces.dropFirst(i + 1) { #expect(WindowGeometry.area(a.intersection(b)) == 0) }
        }
        #expect(!WindowGeometry.contains(pieces, CGPoint(x: 50, y: 50)))
        #expect(WindowGeometry.contains(pieces, CGPoint(x: 10, y: 50)))
    }

    @Test("a hole that misses, covers, or only clips an edge")
    func subtractEdges() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        #expect(WindowGeometry.subtract(CGRect(x: 200, y: 0, width: 10, height: 10), from: rect) == [rect])
        #expect(WindowGeometry.subtract(CGRect(x: -10, y: -10, width: 200, height: 200), from: rect).isEmpty)
        let right = WindowGeometry.subtract(CGRect(x: 60, y: -10, width: 100, height: 200), from: rect)
        #expect(right == [CGRect(x: 0, y: 0, width: 60, height: 100)])
        // 只擦到一条浮点误差宽的边：当作没有遮挡，也不留下细条。
        #expect(WindowGeometry.subtract(CGRect(x: 99.9, y: 0, width: 50, height: 100), from: rect) == [rect])
    }

    @Test("clipping to displays counts mirrored (overlapping) displays once")
    func clip() {
        let rect = CGRect(x: 900, y: 100, width: 200, height: 100)
        let twoScreens = WindowGeometry.clip(rect, to: [WindowFixtures.main.bounds, WindowFixtures.side.bounds])
        #expect(WindowGeometry.area(twoScreens) == 20000)
        let mirrored = WindowGeometry.clip(rect, to: [WindowFixtures.main.bounds, WindowFixtures.main.bounds])
        #expect(WindowGeometry.area(mirrored) == 10000)
    }
}

@Suite("WindowInventory")
struct WindowInventoryTests {
    typealias F = WindowFixtures

    @Test("windows keep front-to-back order; the lower window loses the area the upper one covers")
    func occlusion() {
        let inventory = F.inventory([
            F.window(1, CGRect(x: 100, y: 100, width: 400, height: 300)),
            F.window(2, CGRect(x: 300, y: 200, width: 400, height: 400)),
        ])
        #expect(inventory.windows.map(\.windowId) == [1, 2])
        #expect(inventory.windows.map(\.zOrder) == [0, 1])
        #expect(inventory.windows[0].visibleFraction == 1)
        #expect(inventory.windows[0].visibleRegion == [CGRect(x: 100, y: 100, width: 400, height: 300)])
        // 下面的窗口被盖住 200×200。
        let lower = inventory.windows[1]
        #expect(WindowGeometry.area(lower.visibleRegion) == CGFloat(400 * 400 - 200 * 200))
        #expect(abs(lower.visibleFraction - 0.75) < 1e-9)
        #expect(!WindowGeometry.contains(lower.visibleRegion, CGPoint(x: 350, y: 250)))
    }

    @Test("hit testing returns the topmost window at a point")
    func hitTest() {
        let inventory = F.inventory([
            F.window(1, CGRect(x: 100, y: 100, width: 400, height: 300)),
            F.window(2, CGRect(x: 300, y: 200, width: 400, height: 400)),
        ])
        #expect(inventory.window(at: CGPoint(x: 350, y: 250))?.windowId == 1)
        #expect(inventory.window(at: CGPoint(x: 650, y: 550))?.windowId == 2)
        #expect(inventory.window(at: CGPoint(x: 50, y: 50)) == nil)
        #expect(inventory.window(at: CGPoint(x: 5000, y: 50)) == nil)
    }

    @Test("only normal-layer windows are kept, and other layers do not occlude")
    func layers() {
        let inventory = F.inventory([
            // 菜单栏层上一个铺满全屏的透明浮层：不能让下面的窗口变成不可见。
            F.window(9, CGRect(x: 0, y: 0, width: 1000, height: 800), layer: 25),
            F.window(1, CGRect(x: 100, y: 100, width: 400, height: 300)),
            F.window(8, CGRect(x: 0, y: 0, width: 1000, height: 800), layer: -1),
        ])
        #expect(inventory.windows.map(\.windowId) == [1])
        #expect(inventory.windows[0].visibleFraction == 1)
        #expect(inventory.windows[0].layer == 0)
    }

    @Test("small windows are not kept but still occlude; nearly transparent ones are ignored entirely")
    func sizeAndAlpha() {
        let inventory = F.inventory([
            F.window(3, CGRect(x: 100, y: 100, width: 100, height: 40)),
            F.window(4, CGRect(x: 0, y: 0, width: 1000, height: 800), alpha: 0.05),
            F.window(1, CGRect(x: 100, y: 100, width: 400, height: 300)),
        ])
        #expect(inventory.windows.map(\.windowId) == [1])
        #expect(WindowGeometry.area(inventory.windows[0].visibleRegion) == CGFloat(400 * 300 - 100 * 40))
        #expect(inventory.window(at: CGPoint(x: 150, y: 120)) == nil)
    }

    @Test("windows that show only a sliver are dropped; the threshold is configurable")
    func visibleFraction() {
        let windows = [
            F.window(1, CGRect(x: 0, y: 0, width: 600, height: 600)),
            F.window(2, CGRect(x: 0, y: 0, width: 610, height: 600)),
        ]
        #expect(F.inventory(windows).windows.map(\.windowId) == [1])
        let lenient = F.inventory(windows, filter: WindowFilter(minimumVisibleFraction: 0.01))
        #expect(lenient.windows.map(\.windowId) == [1, 2])
        // 完全被盖住的窗口无论阈值多低都不保留。
        let hidden = F.inventory(
            [windows[0], F.window(3, CGRect(x: 10, y: 10, width: 200, height: 200))],
            filter: WindowFilter(minimumVisibleFraction: 0)
        )
        #expect(hidden.windows.map(\.windowId) == [1])
    }

    @Test("the part of a window beyond every display is not visible")
    func offscreen() {
        let inventory = F.inventory([F.window(1, CGRect(x: 800, y: 600, width: 400, height: 400))])
        let window = inventory.windows[0]
        #expect(window.visibleRegion == [CGRect(x: 800, y: 600, width: 200, height: 200)])
        #expect(window.visibleFraction == 0.25)
        #expect(F.inventory([F.window(2, CGRect(x: 3000, y: 0, width: 400, height: 400))]).windows.isEmpty)
    }

    @Test("a window is assigned to the display it overlaps most; a spanning window is visible on both")
    func displays() {
        let inventory = F.inventory(
            [
                F.window(1, CGRect(x: 900, y: 100, width: 400, height: 300)),
                F.window(2, CGRect(x: 100, y: 100, width: 300, height: 300)),
            ],
            displays: [F.main, F.side]
        )
        #expect(inventory.windows[0].displayId == 2)
        #expect(inventory.windows[0].visibleFraction == 1)
        #expect(inventory.windows[1].displayId == 1)
        #expect(inventory.windows(on: 1).map(\.windowId) == [1, 2])
        #expect(inventory.windows(on: 2).map(\.windowId) == [1])
        #expect(inventory.windows(on: 7).isEmpty)
    }

    @Test("the frontmost app's topmost kept window is the focused window")
    func focus() {
        let windows = [
            F.window(1, pid: 200, CGRect(x: 0, y: 0, width: 300, height: 300)),
            // 前台应用的小浮层不算焦点窗口。
            F.window(2, pid: 100, CGRect(x: 400, y: 0, width: 60, height: 30)),
            F.window(3, pid: 100, CGRect(x: 400, y: 100, width: 300, height: 300)),
            F.window(4, pid: 100, CGRect(x: 400, y: 450, width: 300, height: 300)),
        ]
        let inventory = F.inventory(windows, frontmostPid: 100)
        #expect(inventory.focusedWindow?.windowId == 3)
        #expect(inventory.windows.filter(\.isFocused).count == 1)
        #expect(F.inventory(windows, frontmostPid: nil).focusedWindow == nil)
        #expect(F.inventory(windows, frontmostPid: 999).focusedWindow == nil)
    }

    @Test("an excluded window leaves no metadata: only its visible region, and it still occludes")
    func excluded() {
        let privacy = WindowPrivacyPolicy(excludedBundleIds: ["com.example.vault"])
        let inventory = F.inventory(
            [
                F.window(1, CGRect(x: 100, y: 100, width: 300, height: 300)),
                F.window(2, pid: 300, bundle: "com.example.vault", title: "Vault", CGRect(x: 300, y: 200, width: 400, height: 400)),
                F.window(3, CGRect(x: 0, y: 0, width: 1000, height: 800)),
            ],
            frontmostPid: 300, privacy: privacy
        )
        #expect(inventory.windows.map(\.windowId) == [1, 3])
        #expect(!inventory.windows.contains { $0.bundleId == "com.example.vault" || $0.title == "Vault" })
        #expect(inventory.excludedWindowCount == 1)
        // 被排除窗口露出来的部分：自己的范围减去盖在它上面的窗口。
        #expect(WindowGeometry.area(inventory.excludedRegions) == CGFloat(400 * 400 - 100 * 200))
        // 点在被排除的窗口上：不归给它下面的窗口。
        #expect(inventory.window(at: CGPoint(x: 600, y: 500)) == nil)
        #expect(inventory.window(at: CGPoint(x: 350, y: 250))?.windowId == 1)
        #expect(!WindowGeometry.contains(inventory.windows[1].visibleRegion, CGPoint(x: 600, y: 500)))
        // 前台应用最靠前的窗口被排除：没有焦点窗口，不把焦点让给后面的窗口。
        #expect(inventory.focusedWindow == nil)
    }

    @Test("small excluded windows are still blacked out")
    func smallExcluded() {
        let inventory = F.inventory(
            [F.window(1, bundle: "com.example.vault", CGRect(x: 10, y: 10, width: 50, height: 20))],
            privacy: WindowPrivacyPolicy(excludedBundleIds: ["com.example.vault"])
        )
        #expect(inventory.windows.isEmpty)
        #expect(inventory.excludedRegions == [CGRect(x: 10, y: 10, width: 50, height: 20)])
    }

    @Test("a translucent window above an excluded one does not shrink the area to black out")
    func translucentAboveExcluded() {
        let inventory = F.inventory(
            [
                F.window(1, CGRect(x: 0, y: 0, width: 400, height: 400), alpha: 0.7),
                F.window(2, bundle: "com.example.vault", CGRect(x: 200, y: 200, width: 400, height: 400)),
                F.window(3, CGRect(x: 0, y: 0, width: 1000, height: 800)),
            ],
            privacy: WindowPrivacyPolicy(excludedBundleIds: ["com.example.vault"])
        )
        #expect(inventory.excludedRegions == [CGRect(x: 200, y: 200, width: 400, height: 400)])
        // 对普通窗口而言，半透明的窗口仍算遮挡。
        #expect(!WindowGeometry.contains(inventory.windows[1].visibleRegion, CGPoint(x: 100, y: 100)))
    }

    @Test("fail-closed: a window whose owner cannot be resolved is excluded")
    func unknownOwner() {
        let inventory = F.inventory([
            F.window(1, bundle: nil, CGRect(x: 0, y: 0, width: 400, height: 400), ownerKnown: false),
            F.window(2, CGRect(x: 500, y: 0, width: 400, height: 400)),
        ])
        #expect(inventory.windows.map(\.windowId) == [2])
        #expect(inventory.excludedRegions == [CGRect(x: 0, y: 0, width: 400, height: 400)])
    }

    @Test("the source reports failure by throwing, not by returning an empty list")
    func sourceFailure() {
        let source = FakeWindowList(result: .failure(.unavailable))
        #expect(throws: WindowListError.unavailable) { try source.snapshot() }
    }

    @Test("the system source lists displays and windows without prompting (skipped without a window server)")
    func systemSource() throws {
        guard let snapshot = try? SystemWindowListSource().snapshot() else { return }
        #expect(!snapshot.displays.isEmpty)
        #expect(!snapshot.windows.isEmpty)
        let inventory = WindowInventory.build(from: snapshot, frontmostPid: nil)
        for window in inventory.windows {
            #expect(window.visibleFraction > 0 && window.visibleFraction <= 1)
            #expect(window.layer == 0)
        }
        #expect(inventory.windows.map(\.zOrder) == Array(0..<inventory.windows.count))
    }
}
