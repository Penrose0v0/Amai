import AmaiAssistant
import AmaiMemory
import AmaiMemoryUI
import AmaiStore
import AppKit
import Foundation

/// 开发用：在隔离预览里依次切换新主窗口（活动、记忆、屏幕记录）的状态并截图，供人在真机上检查排版。
///
/// 由 `--memory-preview <目录> --memory-preview-tour <输出目录>` 触发（`MemoryPreviewTour.run`）。只截取本应用自己的窗口，
/// 只读写预览目录里的合成数据。可选参数：
/// - `--tour-appearance light|dark`：固定外观（默认跟随系统）；
/// - `--tour-only <前缀>`：只截名字以它开头的画面（例如 `memory`、`activity`、`screen`、`flow`、`size`）。
///   `flow` 是功能走查：在真实窗口里走一遍证据跳转、助手引用跳转、编辑、删除与隐私调整，逐项把结果记进 tour.log。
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

        // MARK: 功能走查

        // 在真实窗口里把几条跨页的路径与写入操作走一遍，结果记进日志（"flow ✓ / ✗"）。只改预览目录里的合成数据。
        if wanted("flow") {
            func check(_ name: String, _ passed: Bool) {
                log.append("flow \(passed ? "✓" : "✗") \(name)")
            }
            main.page = .memory
            await main.memory.show(category: "work")

            // 证据跳转：记忆 → 活动，记忆 → 屏幕记录。
            var jumpedToActivity = false, jumpedToScreen = false
            for record in main.memory.memories where !(jumpedToActivity && jumpedToScreen) {
                main.page = .memory
                await main.memory.select(record.id)
                guard case .loaded(let items, _) = main.memory.evidence else { continue }
                for item in items {
                    guard let destination = item.destination else { continue }
                    switch destination {
                    case .activity(let id, _) where !jumpedToActivity:
                        main.memory.open(item)
                        try? await Task.sleep(for: .milliseconds(1500))
                        jumpedToActivity = main.page == .activity && main.activity.selection == .activity(id)
                        await shot("flow-00-evidence-activity", settle: 1500)
                    case .observation(let id, _) where !jumpedToScreen:
                        main.memory.open(item)
                        try? await Task.sleep(for: .milliseconds(1500))
                        jumpedToScreen = main.page == .screen && main.screen.selection == id
                        await shot("flow-01-evidence-screen", settle: 1500)
                    default: break
                    }
                }
            }
            check("证据跳转到活动并选中", jumpedToActivity)
            check("证据跳转到屏幕记录并选中", jumpedToScreen)
            await main.screen.select(nil)
            await main.activity.select(nil)

            // 助手引用跳转：某个分类；某一天。
            model.openMemorySource(MemorySource(category: .work, file: "work.md"))
            try? await Task.sleep(for: .milliseconds(1200))
            check("助手引用打开记忆的工作分类", main.page == .memory && main.memory.category == "work")
            let yesterday = MemoryDirectory.dayName(for: day(1), timeZone: .current)
            model.openMemorySource(MemorySource(category: .daily, file: "daily/\(yesterday).md", date: yesterday))
            try? await Task.sleep(for: .milliseconds(1500))
            check("助手引用打开那一天的活动", main.page == .activity && main.activity.dayKey == yesterday)
            await shot("flow-02-citation-day", settle: 1500)

            // 活动：编辑后受用户保护；删除。
            if let record = main.activity.activities.first(where: { !$0.origin.hasPrefix("rule:") && $0.userEditedAt == nil }) {
                await main.activity.select(.activity(record.id))
                main.activity.beginEditActivity()
                main.activity.activityEditor?.title = record.title + " ✎"
                await main.activity.saveActivityEditor()
                let edited = main.activity.activities.first { $0.id == record.id }
                check("编辑活动后标题更新并受保护", edited?.title.hasSuffix("✎") == true && edited?.userEditedAt != nil)
                await main.activity.setActivityLevel(.sensitive)
                check("调整活动的隐私等级", main.activity.activities.first { $0.id == record.id }?.privacyLevel == .sensitive)
                await shot("flow-03-activity-edited")
                main.activity.requestDeleteSelection()
                await shot("flow-04-activity-delete-confirm")
                await main.activity.confirmDeletion()
                check("删除活动", !main.activity.activities.contains { $0.id == record.id } && main.activity.selection == nil)
            }
            main.activity.beginNewNote()
            main.activity.noteEditor?.body = "走查时写的一条笔记"
            await main.activity.saveNoteEditor()
            check("新建笔记", main.activity.userNotes.contains { $0.body == "走查时写的一条笔记" })
            await main.activity.select(nil)

            // 记忆：新建、编辑、确认、调整等级、撤下、删除。
            main.page = .memory
            await main.memory.show(category: "goals")
            main.memory.beginCreate()
            main.memory.editor?.text = "走查时新建的一条目标"
            await main.memory.saveEditor()
            let createdId = main.memory.selection
            check("新建记忆并选中", main.memory.selectedMemory?.text == "走查时新建的一条目标")
            main.memory.beginEdit()
            main.memory.editor?.text = "走查时新建并改过的一条目标"
            await main.memory.saveEditor()
            await main.memory.showRevisions()
            if case .loaded(let revisions) = main.memory.revisions {
                check("编辑记忆留下历史版本", revisions.count == 1 && main.memory.selectedMemory?.userEditedAt != nil)
            } else {
                check("编辑记忆留下历史版本", false)
            }
            await main.memory.setLevel(.restricted)
            check("调整记忆的隐私等级", main.memory.selectedMemory?.privacyLevel == .restricted)
            await shot("flow-05-memory-edited")
            if let other = main.memory.memories.first(where: { $0.id != createdId && $0.confirmedAt == nil }) {
                await main.memory.select(other.id)
                await main.memory.confirmSelected()
                check("确认记忆后受保护", main.memory.selectedMemory?.confirmedAt != nil)
                await main.memory.retireSelected()
                check("撤下的记忆进入历史", main.memory.retired.contains { $0.id == other.id } && !main.memory.memories.contains { $0.id == other.id })
            }
            if let createdId {
                await main.memory.select(createdId)
                await main.memory.requestDeleteSelected()
                await shot("flow-06-memory-delete-confirm")
                await main.memory.confirmDeletion()
                check("删除记忆", !main.memory.memories.contains { $0.id == createdId } && main.memory.selection == nil)
            }
            await shot("flow-07-goals-after")

            // 屏幕记录：调整一个内容块的等级；删除这一刻。
            main.page = .screen
            main.screen.timeRange = .yesterday
            await main.screen.search()
            if let hit = main.screen.hits.first(where: { $0.count == 1 && !$0.excerpt.isEmpty }) {
                await main.screen.select(hit.id)
                if case .loaded(let detail) = main.screen.detail, let block = detail.blocks.first {
                    await main.screen.setBlockLevel(block.id, to: .restricted)
                    if case .loaded(let after) = main.screen.detail {
                        check("调整屏幕文字的隐私等级", after.blocks.first?.privacyLevel == .restricted && after.blocks.first?.privacyBasis == .user)
                    }
                }
                let before = main.screen.hits.count
                await main.screen.beginErase()
                await shot("flow-08-screen-erase", settle: 1500)
                main.screen.requestEraseConfirmation()
                await main.screen.confirmErase()
                let report = main.screen.erase?.report
                main.screen.endErase()
                try? await Task.sleep(for: .milliseconds(800))
                check("删除一条屏幕记录所在的时刻", report?.observations == 1 && main.screen.hits.count == before - 1)
            }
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
