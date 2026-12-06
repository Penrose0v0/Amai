import AppKit
import SwiftUI
import Testing
@testable import AmaiMemoryUI

/// 把新界面用合成数据渲染成 PNG（浅色与深色各一张），供人检查实际排版。
///
/// 只在设置了环境变量 `AMAI_UI_SNAPSHOTS=<输出目录>` 时运行：
///   AMAI_UI_SNAPSHOTS=/tmp/amai-ui swift test --build-system native --filter UISnapshotRendering
/// 用 `NSHostingView.cacheDisplay` 离屏绘制（不显示窗口、不截取屏幕）；`ImageRenderer` 画不出这些基于 AppKit 的列表。
/// 系统处于深色模式时必须显式设定外观并画出窗口背景，否则会得到深浅混杂的图。
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AMAI_UI_SNAPSHOTS"] != nil))
struct UISnapshotRendering {
    static var out: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["AMAI_UI_SNAPSHOTS"] ?? NSTemporaryDirectory()) }

    func save(_ view: some View, _ name: String, size: CGSize = CGSize(width: 1100, height: 720)) {
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            shot(view, "\(name)-\(suffix)", size: size, appearance: NSAppearance(named: appearance)!)
        }
    }

    func shot(_ view: some View, _ name: String, size: CGSize, appearance: NSAppearance) {
        try? FileManager.default.createDirectory(at: Self.out, withIntermediateDirectories: true)
        let framed = view.environment(\.locale, Locale(identifier: "zh-Hans")).frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: framed)
        host.appearance = appearance
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: Self.out.appendingPathComponent("\(name).png"))
        }
        window.contentView = nil
    }

    @Test func snapshots() async throws {
        _ = NSApplication.shared
        let scene = try await MemoryUIScene.make()
        let memory = scene.memoryModel()
        await memory.load()
        save(MemoryPageView(model: memory), "memory-general")
        await memory.show(category: "work")
        await memory.select(scene.m1)
        save(MemoryPageView(model: memory), "memory-work")
        save(MemoryInspector(model: memory), "memory-inspector", size: CGSize(width: 400, height: 900))
        let preview = scene.memoryModel(isPreview: true)
        await preview.load()
        save(MemoryPageView(model: preview), "memory-preview")
        let activity = scene.activityModel()
        await activity.load()
        save(ActivityDayView(model: activity), "activity")
        let screen = ObservationUIFixture.model(scene.database)
        await screen.search()
        save(ScreenHistoryView(model: screen), "screen")
    }
}
