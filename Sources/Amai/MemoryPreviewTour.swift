import AmaiMemory
import AmaiMemoryUI
import AppKit
import Foundation
import SwiftUI

/// 开发用：在隔离预览模式（`--memory-preview <目录> --memory-preview-tour <输出目录>`）中依次切换主窗口的状态并截图，
/// 用于在真机上检查完整窗口。只截取本应用自己的窗口，只读写预览目录中的合成数据。
/// 主窗口的流程在 `MainWindowTour`；这里是入口与几项发布前检查。
@MainActor
enum MemoryPreviewTour {
    static func run(model: AppModel, output: URL) async {
        // 等合成数据写完、主窗口的模型就绪。
        for _ in 0..<120 where model.isPreparingPreview { try? await Task.sleep(for: .milliseconds(250)) }
        guard let main = model.mainWindow else {
            try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try? "预览的主数据库没有建起来".write(to: output.appendingPathComponent("tour.log"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
            return
        }
        await MainWindowTour.run(model: model, main: main, output: output)
    }

    /// 菜单栏图标（`--memory-preview <目录> --menubar-tour <输出目录> [--preview-update <版本>]`）。
    /// 由本应用调用 screencapture，只截图标所在的状态栏窗口的矩形，不截屏幕上的其他内容。
    static func runMenuBar(output: URL) async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try? await Task.sleep(for: .seconds(2))
        if let window = NSApp.windows.first(where: { String(describing: type(of: $0)).contains("StatusBarWindow") }) {
            // 状态栏窗口不能按窗口编号截取，改为截图标两侧的一窄条菜单栏（-R 使用左上角为原点的全局坐标）。
            let top = NSScreen.screens.map(\.frame.maxY).max() ?? window.frame.maxY
            let f = window.frame
            let screenTop = window.screen?.frame.maxY ?? f.maxY
            let rect = "\(Int(f.minX - 60)),\(Int(top - screenTop)),\(Int(f.width + 120)),24"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-R", rect, output.appendingPathComponent("menubar-icon.png").path]
            try? p.run()
            p.waitUntilExit()
        } else {
            try? "找不到菜单栏图标".write(to: output.appendingPathComponent("tour.log"), atomically: true, encoding: .utf8)
        }
        NSApp.terminate(nil)
    }

    /// 首次使用引导的每一步（`--memory-preview <目录> --onboarding-tour <输出目录>`）。预览模式中授权、下载与完成都不生效。
    static func runOnboarding(model: AppModel, output: URL) async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var log: [String] = []
        try? await Task.sleep(for: .seconds(2))
        for step in OnboardingState.Step.allCases {
            model.onboarding.step = step
            try? await Task.sleep(for: .milliseconds(900))
            guard let w = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("onboarding") == true && $0.isVisible }) else {
                log.append("\(step)：找不到引导窗口 \(NSApp.windows.map { $0.identifier?.rawValue ?? "-" })")
                continue
            }
            let pages = await captureScrolling(w, name: "\(step.rawValue)-\(step)", output: output)
            log.append("\(step)：\(pages) \(Int(w.frame.width))×\(Int(w.frame.height))")
        }
        try? log.joined(separator: "\n").write(to: output.appendingPathComponent("tour.log"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// 设置里与隐私等级有关的两页（`--memory-preview <目录> --settings-tour <输出目录>`）：助手、隐私。
    /// 加上 `-tour-expand-examples YES` 时助手页的"各主题的等级示例"一开始就展开。每页从上到下逐屏截图。
    /// 两页放在检查自己的窗口里（与设置窗口同宽），不切换设置窗口的标签：那会写进与正式安装共用的偏好设置。
    /// 预览模式里保存不生效；为了让隐私页显示助手的授权，把默认的助手授权写进预览的合成数据库。
    static func runSettings(model: AppModel, output: URL) async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var log: [String] = []
        for _ in 0..<120 where model.isPreparingPreview { try? await Task.sleep(for: .milliseconds(250)) }
        if let store = model.observationStore {
            try? await store.syncAssistantGrants(model.assistantConfiguration.memoryAccess)
        }
        let pages: [(String, AnyView)] = [
            // 设置的「助手」页在预览模式下只显示"不可用"；这里放它的前半部分（模型、可读取的内容与等级示例、隐私、保存），
            // 与引导里是同一组视图，放在同样的 grouped Form 里。后面的检索模型、快捷键、权限、记录几节与等级无关。
            ("assistant", AnyView(Form { AssistantModelSections(model: model) }.formStyle(.grouped))),
            ("privacy", AnyView(PrivacySettingsView(model: model.privacySettings))),
        ]
        for (name, view) in pages {
            let window = NSWindow(contentViewController: NSHostingController(rootView: view.frame(width: 620, height: 560)))
            window.identifier = NSUserInterfaceItemIdentifier("settings-tour-\(name)")
            window.title = name
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(for: .milliseconds(1500))
            let result = await captureScrolling(window, name: "settings-\(name)", output: output)
            log.append("\(name)：\(result) \(Int(window.frame.width))×\(Int(window.frame.height))")
            window.orderOut(nil)
        }
        try? log.joined(separator: "\n").write(to: output.appendingPathComponent("tour.log"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// 截下窗口；窗口里有能滚动的区域时从顶部开始逐屏滚动截图（`<name>-p1.png`、`-p2.png`……，相邻两屏有少量重叠）。
    /// 返回每一屏的结果。
    static func captureScrolling(_ window: NSWindow, name: String, output: URL) async -> String {
        func shot(_ file: String) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l\(window.windowNumber)", output.appendingPathComponent(file).path]
            try? p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? "ok" : "截图失败 \(p.terminationStatus)"
        }
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap(scrollViews)
        }
        let candidates = window.contentView.map(scrollViews) ?? []
        guard let scroll = candidates
            .filter({ ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 4 && !$0.isHidden })
            .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
            let document = scroll.documentView
        else { return shot("\(name).png") }
        let visible = scroll.contentView.bounds.height
        let total = document.frame.height
        var offsets: [CGFloat] = []
        var offset: CGFloat = 0
        while offset < total - visible { offsets.append(offset); offset += visible * 0.85 }
        offsets.append(max(0, total - visible))
        var results: [String] = []
        for (index, top) in offsets.enumerated() {
            let y = document.isFlipped ? top : total - visible - top
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            try? await Task.sleep(for: .milliseconds(500))
            results.append(shot("\(name)-p\(index + 1).png"))
        }
        return "\(results.count) 屏（内容高 \(Int(total))，可见 \(Int(visible))）" + (results.allSatisfy { $0 == "ok" } ? "" : " " + results.joined(separator: ","))
    }
}
