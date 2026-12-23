import AmaiModels
import AmaiPreviewStore
import AmaiMemoryUI
import AppKit
import Foundation

/// 开发用：在隔离预览里依次切换新主窗口（活动、记忆、屏幕记录）的状态并截图，供人在真机上检查排版。
///
/// 由 `--memory-preview <目录> --memory-preview-tour <输出目录>` 触发（`MemoryPreviewTour.run`）。只截取本应用自己的窗口，
/// 只读写预览目录里的合成数据。可选参数：
/// - `--tour-appearance light|dark`：固定外观（默认跟随系统）；
/// - `--tour-only <前缀>`：只截名字以它开头的画面（例如 `memory`、`people`、`activity`、`screen`、`flow`、`size`）。
///   `flow` 是功能走查：在真实窗口里走一遍证据跳转、助手引用跳转、编辑、删除、隐私调整，以及人物的打开、编辑、
///   关联与解除、合并与撤销、删除，逐项把结果记进 tour.log。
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
        /// 把内容区（或右侧的详情）的滚动视图滚到某个位置（0 顶端，1 底端）：人物页与活动的详情比一屏长。
        func scroll(_ fraction: CGFloat, inspector: Bool = false) async {
            // 刚换的页面要等排版完成，才知道内容有多长。
            try? await Task.sleep(for: .milliseconds(600))
            guard let target = window(), let root = target.contentView else { return }
            func visit(_ view: NSView) {
                if let scroller = view as? NSScrollView, let document = scroller.documentView, scroller.frame.width > 300,
                   case let x = scroller.convert(scroller.bounds, to: nil).minX, inspector ? x > target.frame.width * 0.4 : x < 100 {
                    let range = max(0, document.frame.height - scroller.contentView.bounds.height)
                    let y = document.isFlipped ? range * fraction : range * (1 - fraction)
                    scroller.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroller.reflectScrolledClipView(scroller.contentView)
                }
                view.subviews.forEach(visit)
            }
            visit(root)
            try? await Task.sleep(for: .milliseconds(300))
        }

        /// 右侧的详情是不是真的开着（不只是"有选中的条目"）：窗口右半边有没有一个看得见的滚动区域（详情的内容）。
        func inspectorOpen() -> Bool {
            guard let target = window(), let root = target.contentView else { return false }
            let width = target.frame.width
            var found = false
            func visit(_ view: NSView) {
                if let scroller = view as? NSScrollView, !scroller.isHiddenOrHasHiddenAncestor {
                    let frame = scroller.convert(scroller.bounds, to: nil)
                    if frame.minX > width * 0.4, frame.maxX <= width + 1, frame.width >= 300, frame.height > 200 { found = true }
                }
                view.subviews.forEach(visit)
            }
            visit(root)
            return found
        }
        /// 往主窗口发一次按键（方向键）：走的是真实的按键路径，焦点不在内容区时不会有反应。
        func press(_ keyCode: UInt16, _ scalar: Int) async {
            guard let target = window(), let unicode = UnicodeScalar(scalar) else { return }
            let characters = String(Character(unicode))
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                    isARepeat: false, keyCode: keyCode
                ) {
                    NSApp.sendEvent(event)
                }
            }
            try? await Task.sleep(for: .milliseconds(450))
        }
        func down() async { await press(125, NSDownArrowFunctionKey) }
        func up() async { await press(126, NSUpArrowFunctionKey) }
        func right() async { await press(124, NSRightArrowFunctionKey) }

        try? await Task.sleep(for: .seconds(2))
        NSApp.activate(ignoringOtherApps: true)
        window()?.makeKeyAndOrderFront(nil)
        await resize(1180, 780)
        log.append("初始页面：\(main.page.rawValue)，分类：\(main.memory.category)")

        // MARK: 记忆

        if wanted("memory") {
            main.page = .memory
            let categories = ["general", "work", "social", "goals", "health", "finance"]
            for (index, category) in categories.enumerated() {
                await main.memory.show(category: category)
                await shot("memory-0\(index + 1)-\(category)")
            }
            // 比一屏长的几页：再截一张下半部分。
            for category in ["general", "work", "goals", "finance"] {
                await main.memory.show(category: category)
                if category == "goals" { main.memory.expanded.insert("retired") }
                await scroll(1)
                await shot("memory-07-\(category)-bottom")
                await scroll(0)
            }
            // 工作：展开一个条目多的项目。
            await main.memory.show(category: "work")
            if let project = main.memory.memories.compactMap(\.section).first {
                main.memory.expanded.insert("project:project:\(project)")
                await shot("memory-08-work-expanded")
            }

            // 详情：一条由 Amai 整理、带证据的工作记忆。
            await main.memory.show(category: "work")
            if let record = main.memory.memories.first(where: { $0.origin.hasPrefix("agent:") }) {
                await main.memory.select(record.id)
                await shot("memory-10-inspector")
            }
            // 历史版本：一条你改过的记忆。
            for category in categories {
                await main.memory.show(category: category)
                guard let edited = main.memory.memories.first(where: { $0.userEditedAt != nil && $0.status == .active }) else { continue }
                await main.memory.select(edited.id)
                await main.memory.showRevisions()
                await shot("memory-11-history")
                main.memory.beginEdit()
                await shot("memory-12-editor")
                main.memory.cancelEditor()
                break
            }
            await main.memory.select(nil)

            // 检索：所有分类，按分类分组，当前分类在前。
            await main.memory.show(category: "work")
            main.memory.keywords = argument("--memory-preview-query") ?? "Lumen"
            await main.memory.load()
            await shot("memory-13-search")
            await main.memory.clearSearch()

            // 空的分类与读取失败看不到（合成数据每个分类都有内容）：由渲染测试覆盖。
        }

        // MARK: 人物

        if wanted("people") {
            main.page = .memory
            await main.memory.show(category: "social")
            await shot("people-00-list")
            await scroll(1)
            await shot("people-01-list-unlinked")
            await scroll(0)
            if let suggestion = main.memory.people.suggestions.first {
                main.memory.requestMerge(suggestion)
                await shot("people-02-merge-suggestion")
                main.memory.cancelPersonPrompt()
            }

            // 人物页：在好几个分类里都有记忆、用户改过的那一位。
            if let person = main.memory.people.overview.first(where: { $0.person.userEditedAt != nil }) {
                await main.showPerson(id: person.id)
                await shot("people-03-person")
                main.memory.people.showsRevisions = true
                main.memory.people.showsEvidence = true
                await scroll(1)
                await shot("people-04-person-bottom")
                await scroll(0)
                if let record = main.memory.personPage?.memories.first(where: { $0.category == "social" }) {
                    await main.memory.select(record.id)
                    await shot("people-05-person-inspector")
                    await main.memory.select(nil)
                }
                main.memory.beginEditPerson()
                await shot("people-06-person-editor")
                main.memory.cancelPersonEditor()
                main.memory.beginMergePicker()
                await shot("people-07-merge-picker")
                if let other = main.memory.mergeCandidates.first {
                    main.memory.chooseMergeTarget(other.id)
                    await shot("people-08-merge-picker-name")
                }
                main.memory.cancelMergePicker()
                main.memory.requestDeletePerson()
                await shot("people-09-delete-confirm")
                main.memory.cancelPersonPrompt()
            }
            // 合并过的那一位：页面最下面有合并记录，可以撤销。
            if let person = main.memory.people.overview.first(where: { !$0.person.mergedIds.isEmpty }) {
                await main.showPerson(id: person.id)
                await scroll(1)
                await shot("people-10-person-merged")
                await scroll(0)
            }
            await main.memory.closePerson()

            // 别的分类里的记忆详情：相关人物。
            await main.memory.show(category: "work")
            let linkedIds = Set(main.memory.people.links.keys)
            if let record = main.memory.memories.first(where: { linkedIds.contains($0.id) }) {
                await main.memory.select(record.id)
                await shot("people-11-memory-inspector")
                await main.memory.select(nil)
            }

            // 检索：人物在前，记忆在后。
            await main.memory.show(category: "social")
            main.memory.keywords = argument("--people-query") ?? "Mia"
            await main.memory.submitSearch()
            await shot("people-12-search")
            await main.memory.clearSearch()

            // 识别人物：确认、进行中。
            main.memory.requestIdentifyPeople()
            await shot("people-13-identify-confirm")
            if main.memory.people.prompt != nil {
                let running = Task { await main.memory.confirmPersonPrompt() }
                await scroll(1)
                await shot("people-14-identify-running", settle: 500)
                await running.value
                await shot("people-15-identify-done")
                await scroll(0)
            }

            // 最小窗口：人物列表、人物页、人物页加详情。
            await resize(760, 520)
            await shot("people-16-min-list")
            if let person = main.memory.people.overview.first(where: { $0.person.userEditedAt != nil }) {
                await main.showPerson(id: person.id)
                await shot("people-17-min-person")
                if let record = main.memory.personPage?.memories.first {
                    await main.memory.select(record.id)
                    await shot("people-18-min-person-inspector")
                    await main.memory.select(nil)
                }
                await resize(1600, 1000)
                await shot("people-19-large-person")
                await main.memory.closePerson()
            }
            await resize(1180, 780)
        }

        // MARK: 活动

        if wanted("activity") {
            main.page = .activity
            await main.activity.setDay(day(0))
            await shot("activity-00-today", settle: 1800)
            if let record = main.activity.activities.last(where: { !$0.origin.hasPrefix("rule:") && $0.category != "idle" }) {
                await main.activity.select(.activity(record.id))
                await shot("activity-01-inspector", settle: 2200)
                await scroll(1, inspector: true)
                await shot("activity-01-inspector-bottom")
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
                guard let detail = await model.previewFixture?.observation(id: id) else {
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

            // 人物：打开、改别名、解除与重新关联、合并与撤销、新建、删除。
            await main.memory.show(category: "social")
            let fixture = model.previewFixture
            func exists(_ memoryId: String) async -> Bool {
                await fixture?.memory(id: memoryId) != nil
            }
            // 从别的分类的记忆详情打开人物页。
            await main.memory.show(category: "work")
            let linkedMemories = Set(main.memory.people.links.keys)
            if let record = main.memory.memories.first(where: { linkedMemories.contains($0.id) }) {
                await main.memory.select(record.id)
                let linked = main.memory.people.linked
                check("记忆详情里列出相关人物", !linked.isEmpty)
                if let person = linked.first {
                    await main.memory.showPerson(id: person.id)
                    check(
                        "从记忆详情打开人物页（切到社交）",
                        main.memory.category == "social" && main.memory.personPage?.person.id == person.id && main.memory.selection == nil
                    )
                    let categories = Set(main.memory.personPage?.memories.map(\.category) ?? [])
                    check("人物页里有其他分类的记忆", categories.contains("work"))
                    await shot("flow-10-person-open")
                }
            } else {
                check("记忆详情里列出相关人物", false)
            }
            await main.memory.closePerson()
            check("回到人物列表", main.memory.people.selectedId == nil && main.memory.showsPeople)

            // 改别名：档案从此受用户保护，留下一条修改记录。
            if let target = main.memory.people.overview.first(where: { !$0.person.isUserProtected && $0.memoryCount > 0 }) {
                await main.showPerson(id: target.id)
                let revisionsBefore = main.memory.personPage?.revisions.count ?? 0
                main.memory.beginEditPerson()
                main.memory.addPersonAlias()
                if let index = main.memory.people.editor?.aliases.indices.last {
                    main.memory.people.editor?.aliases[index].text = "走查时加的别名"
                }
                await main.memory.savePersonEditor()
                let page = main.memory.personPage
                check(
                    "编辑别名后档案更新、受保护并留下修改记录",
                    page?.person.aliases.contains("走查时加的别名") == true && page?.person.isUserProtected == true
                        && page?.revisions.count == revisionsBefore + 1 && main.memory.people.editor == nil
                )
                await main.memory.setPersonLevel(.sensitive)
                check("调整人物档案的隐私等级", main.memory.personPage?.person.privacyLevel == .sensitive)
                await shot("flow-11-person-edited")

                // 解除一条社交记忆的关联：它回到"尚未关联人物"；再从它的详情里关联回去。
                let onlyHere = main.memory.personPage?.memories.first { record in
                    record.category == "social" && record.status == .active && main.memory.people.links[record.id] == [target.id]
                }
                if let record = onlyHere, let person = main.memory.personPage?.person {
                    main.memory.requestUnlink(person: person, memory: record)
                    await shot("flow-12-unlink-confirm")
                    await main.memory.confirmPersonPrompt()
                    let gone = main.memory.personPage?.memories.contains { $0.id == record.id } == false
                    await main.memory.closePerson()
                    check("解除关联后记忆出现在“尚未关联人物”里", gone && main.memory.unlinkedSocial.contains { $0.id == record.id })
                    await shot("flow-13-unlinked")
                    await main.memory.select(record.id)
                    await main.memory.linkSelectedMemory(to: target.id)
                    check(
                        "在记忆详情里关联人物",
                        main.memory.people.linked.contains { $0.id == target.id } && !main.memory.unlinkedSocial.contains { $0.id == record.id }
                    )
                    await shot("flow-14-linked-from-inspector")
                    await main.memory.select(nil)
                } else {
                    check("解除关联后记忆出现在“尚未关联人物”里", false)
                }
            }
            await main.memory.closePerson()

            // 确认一条合并建议，再撤销。
            if let suggestion = main.memory.people.suggestions.first {
                main.memory.requestMerge(suggestion)
                await shot("flow-15-merge-confirm")
                await main.memory.confirmPersonPrompt(keeping: suggestion.kept.id)
                let ids = Set(main.memory.people.overview.map(\.id))
                check("确认合并建议后只剩保留的那份", ids.contains(suggestion.kept.id) && !ids.contains(suggestion.merged.id) && main.memory.people.suggestions.isEmpty)
                // 被并入的旧标识打开的是保留的那份。
                await main.showPerson(id: suggestion.merged.id)
                let page = main.memory.personPage
                check("旧标识跟到保留的档案上", page?.person.id == suggestion.kept.id && page?.person.aliases.contains(suggestion.merged.displayName) == true)
                await scroll(1)
                await shot("flow-16-merged")
                if let entry = page?.merges.first(where: { $0.merge.mergedId == suggestion.merged.id }) {
                    check("合并记录里写着被并入的名称", entry.name == suggestion.merged.displayName)
                    main.memory.requestUndoMerge(entry)
                    await shot("flow-17-undo-confirm")
                    await main.memory.confirmPersonPrompt()
                    let after = Set(main.memory.people.overview.map(\.id))
                    check("撤销合并后两份档案都回来", after.contains(suggestion.kept.id) && after.contains(suggestion.merged.id))
                } else {
                    check("合并记录里写着被并入的名称", false)
                }
                await scroll(0)
                await main.memory.closePerson()
            } else {
                check("确认合并建议后只剩保留的那份", false)
            }

            // 新建人物；检索能找到。
            main.memory.beginCreatePerson()
            main.memory.people.editor?.name = "走查时新建的人"
            main.memory.people.editor?.recommended[PersonAttribute.relationship] = "走查"
            await main.memory.savePersonEditor()
            check("新建人物并打开它的页面", main.memory.personPage?.person.displayName == "走查时新建的人")
            await main.memory.closePerson()
            main.memory.keywords = "走查时新建的人"
            await main.submitSearch()
            check("社交分类里检索到人物", main.memory.people.matches.contains { $0.person.displayName == "走查时新建的人" })
            await main.memory.clearSearch()

            // 删除一个人：档案没了，记忆都还在。
            if let victim = main.memory.people.overview.first(where: { $0.memoryCount >= 2 }) {
                await main.showPerson(id: victim.id)
                let memories = main.memory.personPage?.memories.map(\.id) ?? []
                main.memory.requestDeletePerson()
                await shot("flow-18-person-delete-confirm")
                await main.memory.confirmPersonPrompt()
                var kept = !memories.isEmpty
                for id in memories where !(await exists(id)) { kept = false }
                check(
                    "删除人物后档案消失、记忆保留",
                    !main.memory.people.overview.contains { $0.id == victim.id } && main.memory.people.selectedId == nil && kept
                )
                await shot("flow-19-after-person-delete")
            } else {
                check("删除人物后档案消失、记忆保留", false)
            }

            // Inspector 的开合：取消选择之后马上再选一条（收起的动画还没结束），选择要留着，详情也要真的开着。
            main.page = .memory
            await main.memory.show(category: "work")
            try? await Task.sleep(for: .milliseconds(900))
            let workRows = Array(main.memory.memories.prefix(3)).map(\.id)
            if workRows.count == 3 {
                await main.memory.select(workRows[0])
                try? await Task.sleep(for: .milliseconds(900))
                check("选中一条：详情打开", inspectorOpen())
                await main.memory.select(nil)
                await main.memory.select(workRows[1])
                try? await Task.sleep(for: .milliseconds(1600))
                check("收起的动画进行中再选一条：选择保留", main.memory.selection == workRows[1])
                check("收起的动画进行中再选一条：详情打开", inspectorOpen())
                // 连着开合几次，中间不等动画。
                for id in workRows + workRows {
                    await main.memory.select(id)
                    try? await Task.sleep(for: .milliseconds(60))
                    await main.memory.select(nil)
                    try? await Task.sleep(for: .milliseconds(60))
                }
                await main.memory.select(workRows[2])
                try? await Task.sleep(for: .milliseconds(1800))
                check("连续开合之后：选择保留、详情打开", main.memory.selection == workRows[2] && inspectorOpen())
                await main.memory.select(nil)
                try? await Task.sleep(for: .milliseconds(1600))
                check("取消选择：详情收起", main.memory.selection == nil && !inspectorOpen())
                // 换分类（会取消选择）之后立刻选中另一条：上一版靠时间窗口处理的那种情况。
                await main.memory.select(workRows[0])
                try? await Task.sleep(for: .milliseconds(900))
                await main.memory.show(category: "goals")
                if let goal = main.memory.memories.first?.id {
                    await main.memory.select(goal)
                    try? await Task.sleep(for: .milliseconds(1600))
                    check("换分类后立刻选中一条：选择保留、详情打开", main.memory.selection == goal && inspectorOpen())
                    await main.memory.select(nil)
                    try? await Task.sleep(for: .milliseconds(1200))
                }
            }

            // 方向键：没有选择时按"下"选中第一条，再按移到下一条，"上"回来。三个页面都一样。
            await main.memory.show(category: "work")
            try? await Task.sleep(for: .milliseconds(900))
            await down()
            let firstMemory = main.memory.selection
            await down()
            let secondMemory = main.memory.selection
            await up()
            check("记忆页：方向键移动选择", firstMemory != nil && secondMemory != nil && firstMemory != secondMemory && main.memory.selection == firstMemory)
            await shot("flow-20-arrow-memory")
            await main.memory.select(nil)
            await main.memory.show(category: "finance")
            try? await Task.sleep(for: .milliseconds(900))
            await down()
            await down()
            check("财务页：方向键从余额卡片走到流水", main.memory.selection != nil)
            await main.memory.select(nil)

            main.page = .activity
            await main.activity.setDay(day(1))
            try? await Task.sleep(for: .milliseconds(1500))
            await down()
            let firstActivity = main.activity.selection
            await down()
            let secondActivity = main.activity.selection
            await up()
            check("活动页：方向键移动选择", firstActivity != nil && secondActivity != nil && firstActivity != secondActivity && main.activity.selection == firstActivity)
            await main.activity.select(nil)

            main.page = .screen
            main.screen.timeRange = .today
            await main.screen.search()
            try? await Task.sleep(for: .milliseconds(1800))
            await down()
            let firstShot = main.screen.selection
            await right()
            let nextShot = main.screen.selection
            check("屏幕记录页：方向键移动选择", firstShot != nil && nextShot != nil && firstShot != nextShot)
            await shot("flow-21-arrow-screen", settle: 1500)
            await main.screen.select(nil)
            try? await Task.sleep(for: .milliseconds(900))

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
            await main.memory.show(category: "general")
            await shot("size-06-large-memory")
            await main.memory.show(category: "work")
            await shot("size-07-large-work")
            // 最小窗口：三个页面顶部的一条都要放得下（放不下时换成紧凑的间距或菜单，不截断）。
            await resize(760, 520)
            for category in ["general", "social"] {
                await main.memory.show(category: category)
                await shot("size-08-min-\(category)")
            }
            if let record = main.memory.memories.first {
                await main.memory.select(record.id)
                await shot("size-09-min-social-inspector")
                await main.memory.select(nil)
            }
            await resize(1180, 780)
        }

        try? log.joined(separator: "\n").write(to: output.appendingPathComponent("tour.log"), atomically: true, encoding: .utf8)
        // 还挂着面板时退出会被拦住（空库里删除面板收得慢一拍）：先把面板收掉。
        if let target = window(), let sheet = target.attachedSheet {
            target.endSheet(sheet)
            try? await Task.sleep(for: .milliseconds(600))
        }
        NSApp.terminate(nil)
    }
}
