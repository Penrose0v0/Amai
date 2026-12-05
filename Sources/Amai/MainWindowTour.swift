import AmaiMemoryUI
import AmaiStore
import AppKit
import Foundation

/// 开发用：在隔离预览里依次切换新主窗口（活动、记忆、屏幕记录）的状态并截图，供人在真机上检查排版。
///
/// 由 `--memory-preview <目录> --memory-preview-tour <输出目录>` 触发（`MemoryPreviewTour.run`）。只截取本应用自己的窗口，
/// 只读写预览目录里的合成数据。可选参数：
/// - `--tour-appearance light|dark`：固定外观（默认跟随系统）；
/// - `--tour-only <前缀>`：只截名字以它开头的画面（例如 `memory`、`activity`、`screen`、`size`）。
@MainActor
enum MainWindowTour {
    static func run(model: AppModel, main: MainWindowModel, output: URL) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: output, withIntermediateDirectories: true)
        var log: [String] = []
        let args = CommandLine.arguments
        func argument(_ name: String) -> String? {
            args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        let only = argument("--tour-only")
        switch argument("--tour-appearance") {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }

        func window() -> NSWindow? {
            NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true && $0.isVisible }
        }
        func capture(_ target: NSWindow, _ name: String) {
            let path = output.appendingPathComponent("\(name).png").path
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l\(target.windowNumber)", path]
            try? process.run()
            process.waitUntilExit()
            log.append("\(name)：\(process.terminationStatus == 0 ? "ok" : "截图失败 \(process.terminationStatus)") \(Int(target.frame.width))×\(Int(target.frame.height))")
        }
        /// 截主窗口；有面板（编辑、删除确认）挂在上面时另存一张面板的图。
        func shot(_ name: String, settle: Int = 1100) async {
            if let only, !name.contains(only) { return }
            try? await Task.sleep(for: .milliseconds(settle))
            guard let target = window() else {
                log.append("\(name)：找不到主窗口")
                return
            }
            capture(target, name)
            if let sheet = target.attachedSheet { capture(sheet, "\(name)-sheet") }
        }
        func wanted(_ group: String) -> Bool {
            guard let only else { return true }
            return group.contains(only) || only.contains(group)
        }
        func resize(_ width: CGFloat, _ height: CGFloat) async {
            window()?.setFrame(NSRect(x: 60, y: 60, width: width, height: height), display: true)
            try? await Task.sleep(for: .milliseconds(400))
        }
        func day(_ offset: Int) -> Date {
            Calendar.current.date(byAdding: .day, value: -offset, to: Calendar.current.startOfDay(for: Date())) ?? Date()
        }

        try? await Task.sleep(for: .seconds(2))
        NSApp.activate(ignoringOtherApps: true)
        window()?.makeKeyAndOrderFront(nil)
        await resize(1180, 780)
        log.append("初始页面：\(main.page.rawValue)，分类：\(main.memory.category ?? "全部")")

        // MARK: 记忆

        if wanted("memory") {
            main.page = .memory
            await main.memory.show(category: nil)
            await shot("memory-00-all")
            for (index, category) in ["general", "work", "social", "goals", "health", "finance"].enumerated() {
                await main.memory.show(category: category)
                await shot("memory-0\(index + 1)-\(category)")
            }

            // 详情：一条由 Amai 整理、带证据的工作记忆。
            await main.memory.show(category: "work")
            if let record = main.memory.memories.first(where: { $0.origin.hasPrefix("agent:") }) {
                await main.memory.select(record.id)
                await shot("memory-10-inspector")
            }
            // 历史版本：一条你改过的记忆。
            await main.memory.show(category: nil)
            if let edited = main.memory.memories.first(where: { $0.userEditedAt != nil && $0.status == .active }) {
                await main.memory.select(edited.id)
                await main.memory.showRevisions()
                await shot("memory-11-history")
                main.memory.beginEdit()
                await shot("memory-12-editor")
                main.memory.cancelEditor()
            }
            await main.memory.select(nil)

            main.memory.keywords = argument("--memory-preview-query") ?? "Lumen"
            await main.memory.load()
            await shot("memory-13-search")
            await main.memory.clearSearch()

            // 空的分类与读取失败看不到（合成数据每个分类都有内容）：由渲染测试覆盖。
        }

        // MARK: 活动

        if wanted("activity") {
            main.page = .activity
            await main.activity.setDay(day(0))
            await shot("activity-00-today", settle: 1800)
            if let record = main.activity.activities.last(where: { !$0.origin.hasPrefix("rule:") && $0.category != "idle" }) {
                await main.activity.select(.activity(record.id))
                await shot("activity-01-inspector", settle: 2200)
                main.activity.beginEditActivity()
                await shot("activity-02-editor")
                main.activity.cancelActivityEditor()
            }
            if let note = main.activity.userNotes.first {
                await main.activity.select(.note(note.id))
                await shot("activity-03-note")
            }
            await main.activity.select(nil)

            await main.activity.setDay(day(1))
            await shot("activity-04-yesterday", settle: 1800)
            await main.activity.setDay(day(3))
            await shot("activity-05-not-processed")
            await main.activity.setDay(day(5))
            await shot("activity-06-empty-day")

            main.activity.keywords = argument("--memory-preview-query") ?? "Lumen"
            await main.activity.search()
            await shot("activity-07-search")
            main.activity.clearSearch()
            await main.activity.setDay(day(0))
        }

        // MARK: 屏幕记录

        if wanted("screen") {
            main.page = .screen
            main.screen.timeRange = .today
            await main.screen.search()
            await shot("screen-00-today", settle: 2500)
            if let hit = main.screen.hits.first(where: { $0.count > 1 }) ?? main.screen.hits.first {
                await main.screen.select(hit.id)
                await shot("screen-01-inspector", settle: 2000)
            }
            await main.screen.select(nil)

            main.screen.timeRange = .last7Days
            await main.screen.search()
            await shot("screen-02-last-7-days", settle: 2500)

            main.screen.keywords = argument("--memory-preview-query") ?? "Lumen"
            await main.screen.search()
            await shot("screen-03-search", settle: 2000)
            main.screen.keywords = ""

            // 没有截图的几种情况：没能脱敏、没有保存、已过期。
            for (name, id) in [
                ("screen-04-withheld", "preview-withheld"), ("screen-05-app-switch", "preview-app-switch"),
                ("screen-06-long", "preview-long-title"), ("screen-08-expired", "preview-expired"), ("screen-09-ax", "preview-ax"),
            ] {
                guard let detail = try? await model.observationStore?.observation(id: id, as: .owner) else {
                    log.append("\(name)：合成数据里没有 \(id)")
                    continue
                }
                await main.screen.show(observationId: id, at: detail.wallTime)
                await shot(name, settle: 1800)
            }
            await main.screen.select(nil)
            main.screen.timeRange = .today
            await main.screen.search()
            await main.screen.beginErase()
            await shot("screen-07-erase", settle: 1500)
            main.screen.endErase()
        }

        // MARK: 窗口大小

        if wanted("size") {
            main.page = .memory
            await main.memory.show(category: "work")
            if let record = main.memory.memories.first { await main.memory.select(record.id) }
            await resize(760, 520)
            await shot("size-00-min-memory-inspector")
            await main.memory.select(nil)
            await main.memory.show(category: "general")
            await shot("size-01-min-memory")
            main.page = .activity
            await shot("size-02-min-activity", settle: 1800)
            main.page = .screen
            await shot("size-03-min-screen", settle: 2200)
            await resize(1600, 1000)
            await shot("size-04-large-screen", settle: 2200)
            main.page = .activity
            await shot("size-05-large-activity", settle: 1800)
            main.page = .memory
            await main.memory.show(category: nil)
            await shot("size-06-large-memory")
            await resize(1180, 780)
        }

        try? log.joined(separator: "\n").write(to: output.appendingPathComponent("tour.log"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }
}
