import AmaiCore
import AmaiModels
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AmaiMemoryUI

private typealias Scene = MemoryUIScene

/// 主窗口、记忆页与活动页的渲染检查：用合成数据离屏排版，再从辅助功能树里读出界面上的文字（`ObservationUIRender`）。
///
/// 列表里的一行是一个按钮，辅助功能把一行里的文字合成一个标签，所以对行内文字用"包含"（`shows`）检查。
/// 这些测试能说明视图能构建和排版、关键文案出现在界面上；**不能**说明界面在真机上好看、不截断、不重叠——
/// 这要在隔离预览里目视检查（`MainWindowTour`）。弹出的面板（编辑、确认删除、导出结果）与右侧的 Inspector 在离屏窗口里不一定呈现，所以单独渲染它们的内容视图。
@Suite("Memory management UI rendering", .serialized)
@MainActor
struct MemoryManagementRenderingTests {
    static let page = CGSize(width: 1100, height: 900)
    static let inspector = CGSize(width: 400, height: 1400)

    @Test("the memory page opens on the profile with six categories; the inspector shows levels, basis, protection and evidence with dead links marked")
    func memoryPage() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel(opened: EvidenceProbe())
        await model.load()
        var page = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)

        // 六个分类，没有"全部"；默认是综合。
        for name in ["综合", "工作", "社交", "目标", "健康", "财务"] { #expect(page.contains(name)) }
        #expect(!page.contains("全部"))
        #expect(page.shows("个人偏好") && page.shows("喜欢在早上写代码"))
        #expect(!page.shows("正在开发 Amai 的截图采集"))

        // 财务：句子里已经写着金额，旁边不再列一遍；列表里只标出不对外开放的等级（L3、L4），L2 及以下在详情里。
        await model.show(category: "finance")
        page = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(page.shows("11 月工资 30000 元") && !page.shows("30,000 CNY"))
        #expect(!page.shows(PrivacyLabels.name(.sensitive)) && !page.shows(PrivacyLabels.name(.personal)))
        let m3 = scene.m3
        try await scene.store.write { try $0.setUserPrivacy(of: .memory(m3), level: .restricted) }
        await model.load()
        page = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(page.shows(PrivacyLabels.name(.restricted)))

        // 目标：已撤下的收在页面最下面，点开才列出。
        await model.show(category: "goals")
        page = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(page.shows("历史 · 已撤下 1 条") && !page.shows("每天跑步 5 公里"))
        model.toggleExpanded("retired")
        page = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(page.shows("每天跑步 5 公里"))

        await model.show(category: "work")
        await model.select(scene.m1)
        page = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(page.shows("Amai") && page.shows("正在开发 Amai 的截图采集"))
        // 不向用户暴露内部概念。
        #expect(!page.shows("主数据库"))
        #expect(!page.shows("记忆条目"))
        #expect(!page.shows("这里是导入后的预览"))
        #expect(!page.shows("无法读取记忆"))

        let detail = ObservationUIRender.texts(of: MemoryInspector(model: model), size: Self.inspector)
        #expect(detail.contains("正在开发 Amai 的截图采集"))
        // 等级继承自关键证据里最高的那个；详情里总是写出等级与它的由来。
        let level = try #require(try await scene.memory(scene.m1)?.privacyLevel)
        #expect(detail.shows(PrivacyLabels.name(level)))
        #expect(detail.contains("继承自来源"))
        #expect(detail.shows("Amai 整理生成"))
        #expect(detail.shows("之后的整理可以改写、合并或撤下它"))
        // 证据：活动、屏幕文字片段、失效的关联。
        #expect(detail.contains("证据"))
        #expect(detail.contains("实现截图采集"))
        #expect(detail.contains("func captureFrame() 实现截图"))
        #expect(detail.contains("来源已删除"))
        #expect(detail.contains("关键证据"))
        #expect(detail.shows("它依据的内容已被你删除"))
        #expect(detail.contains("查看"))
        #expect(detail.contains("查看历史版本"))
        // 撤下与删除在"更多"菜单里，离屏渲染读不到菜单里的项目：只检查直接放着的两个按钮。
        #expect(detail.contains("编辑") && detail.contains("确认"))
        #expect(detail.contains("详细信息") && detail.shows("工作 · Amai"))
        #expect(detail.contains("关闭详情"))
    }

    @Test("each category is laid out by its own structure")
    func categoryLayouts() async throws {
        let scene = try await Scene.make()
        let store = scene.store
        let level = DerivedPrivacy.inherited(floor: PrivacyFloor(level: .personal))
        try await store.write { data in
            for (category, section, text) in [
                ("general", "基本信息", "住在东京"), ("general", "Preferences", "prefers dark mode"),
                ("work", "Lumen", "〔决策〕改用自建同步服务"), ("social", "关系", "小林是大学同学"), ("social", "约定", "周五和小林吃饭"),
                ("goals", "长期目标", "三年内读完博士"), ("goals", "已完成", "通过了日语 N2"), ("health", "运动与饮食", "每周游泳两次"),
            ] {
                _ = try data.createMemory(MemoryWrite(category: category, section: section, text: text, privacy: level), by: Scene.run)
            }
            _ = try data.createNote(
                scope: .category("work"), body: "这里是我自己写的项目笔记。", privacy: PrivacyVerdict(level: .personal, basis: .user), by: .user
            )
        }
        let model = scene.memoryModel()

        // 综合：档案式的小节，推荐小节按推荐顺序、用界面语言显示。
        await model.show(category: "general")
        var texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("基本信息") && texts.shows("个人偏好"))
        #expect(texts.shows("住在东京") && texts.shows("prefers dark mode") && texts.shows("喜欢在早上写代码"))
        #expect(!texts.shows("Preferences"))

        // 工作：按项目；手写的笔记在最上面；条目开头的标签单独排版。
        await model.show(category: "work")
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("Lumen") && texts.shows("Amai"))
        #expect(texts.shows("最近更新于"))
        #expect(texts.shows("我的笔记") && texts.shows("这里是我自己写的项目笔记"))
        #expect(texts.shows("决策") && texts.shows("改用自建同步服务"))

        // 社交：按人物。这里还没有任何人物档案，两条记忆都在"尚未关联人物"里，仍然按小节列出（人物的呈现见 `PeopleUITests`）。
        await model.show(category: "social")
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("尚未关联人物"))
        #expect(texts.shows("关系") && texts.shows("约定"))
        #expect(texts.shows("小林是大学同学"))

        // 目标：现在的目标在前，已完成的单独一张卡片，已撤下的收在"历史"里（点开才列出）；没有进度百分比。
        await model.show(category: "goals")
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("长期目标") && texts.shows("三年内读完博士"))
        #expect(texts.shows("已完成") && texts.shows("通过了日语 N2"))
        #expect(texts.shows("历史 · 已撤下 1 条") && !texts.shows("每天跑步 5 公里"))
        model.toggleExpanded("retired")
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("每天跑步 5 公里"))
        #expect(!texts.shows("%"))

        // 财务：金额与小节。
        await model.show(category: "finance")
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("收入") && texts.shows("11 月工资 30000 元") && !texts.shows("30,000 CNY"))
        // 句子里没有写金额的条目：金额与日期由字段补在旁边，写入时补的标注不重复显示。
        _ = try await store.write {
            try $0.createMemory(
                MemoryWrite(
                    category: "finance", section: "支出", text: "垫付学会注册费（交易日 2026-11-30）〔45000 JPY〕",
                    attributes: ["amount": "45000", "cur": "JPY", "txn": "2026-11-30"], privacy: level
                ), by: Scene.run
            )
        }
        await model.load()
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("垫付学会注册费") && texts.shows("45,000 JPY") && !texts.shows("交易日") && !texts.shows("〔45000"))

        // 没有内容的分类是空状态，不是错误。
        #expect(model.memories.count == 2)
        for record in model.memories { _ = try await store.write { try $0.deleteMemory(id: record.id, by: .user) } }
        await model.load()
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("「财务」里还没有记忆"))
        #expect(!texts.shows("无法读取记忆"))
    }

    @Test("a keyword search covers every category and groups the results by category")
    func memorySearch() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "work")
        model.keywords = "截图"
        await model.load()
        var texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("找到 1 条记忆"))
        #expect(texts.shows("正在开发 Amai 的截图采集") && texts.shows("Amai"))

        // 别的分类里的结果也找得到：标出分类与小节。
        model.keywords = "工资"
        await model.load()
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("找到 1 条记忆") && texts.shows("财务") && texts.shows("收入") && texts.shows("11 月工资 30000 元"))

        model.keywords = "没有这个词"
        await model.load()
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("没有找到符合条件的人物或记忆"))
    }

    @Test("a memory written by the user shows its protection, fields and revisions")
    func protectedMemory() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "finance")
        await model.select(scene.m3)
        model.beginEdit()
        model.editor?.text = "11 月工资 31000 元"
        await model.saveEditor()
        await model.showRevisions()
        let texts = ObservationUIRender.texts(of: MemoryInspector(model: model), size: Self.inspector)
        #expect(texts.shows("受你的保护（你写的、你改过）"))
        #expect(texts.shows("amount: 30000"))
        #expect(texts.shows("currency: CNY"))
        #expect(texts.shows("用户设定"))
        #expect(texts.shows("11 月工资 30000 元"))
        #expect(texts.shows("被替换（你写的）"))
        #expect(texts.shows("没有记录来源关联"))
    }

    @Test("before the switch the memory page explains that it is a read-only preview")
    func memoryPreview() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel(isPreview: true)
        await model.load()
        await model.select(scene.m2)
        let page = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(page.shows("切换之前，你的记忆仍以 Markdown 为准，这里是导入后的预览。"))
        #expect(page.shows("预览是只读的"))
        let texts = ObservationUIRender.texts(of: MemoryInspector(model: model), size: Self.inspector)
        #expect(texts.shows("迁移时的初值"))
        #expect(texts.shows("2026-10-17"))
        #expect(texts.shows("从 Markdown 记忆导入"))
        // 只读时等级是标签，不是菜单，也没有"你可以调高或调低"的说明。
        #expect(!texts.shows("你可以调高或调低"))
    }

    @Test("the activity page shows the day's summary, the timeline and notes on one page; the inspector shows evidence")
    func activityPage() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel(opened: EvidenceProbe())
        await model.load()
        await model.select(.activity(scene.a1))
        let page = ObservationUIRender.texts(of: ActivityDayView(model: model), size: Self.page)
        // 日期：前后翻天、回到今天。
        #expect(page.shows("前一天") && page.shows("后一天") && page.shows("今天"))
        #expect(page.shows("今天 · "))
        // 总结、时间线、笔记在同一页。
        #expect(page.shows("这一天的总结"))
        #expect(page.shows("活跃 6 小时"))
        #expect(page.shows("实现截图采集"))
        #expect(page.shows("阅读东京天气"))
        #expect(page.shows("在 Xcode 里写 captureFrame"))
        #expect(page.shows("笔记"))
        #expect(page.shows("今天和小林约了周五吃饭"))
        #expect(page.shows("新建笔记"))
        #expect(page.shows("30 分钟"))
        // 活动不显示主题分类，也不出现内部概念。
        #expect(!page.shows("coding") && !page.shows("browsing"))
        #expect(!page.shows("主数据库") && !page.shows("活动记录"))
        #expect(!page.shows("这里是导入后的预览"))

        let detail = ObservationUIRender.texts(of: ActivityInspector(model: model, openScreenHistory: { _, _ in }), size: Self.inspector)
        #expect(detail.contains("实现截图采集"))
        #expect(detail.contains("82%"))
        #expect(detail.contains("屏幕记录"))
        #expect(detail.shows("Xcode — AmaiDatabase.swift — Amai"))
        #expect(detail.contains("编辑") && detail.contains("删除…"))
        #expect(detail.shows("由 Amai 根据屏幕内容整理"))
        #expect(detail.contains("在屏幕记录中查看这段时间"))
    }

    @Test("activities that ran at the same time are both listed, say so, and count once in the day's total")
    func parallelActivities() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.load()
        var page = ObservationUIRender.texts(of: ActivityDayView(model: model), size: Self.page)
        #expect(page.shows("活动合计 40 分钟") && !page.shows("同时进行"))
        // 写代码的后 20 分钟同时在看讲座，写完之后又看了 10 分钟。
        _ = try await scene.store.write { data in
            try data.upsertActivity(
                ActivityWrite(day: Scene.today, start: Scene.time(-3000), end: Scene.time(-1200), title: "看讲座录像", summary: "",
                              category: "learning", privacy: .inherited(floor: PrivacyFloor(level: .personal))),
                by: Scene.run
            )
        }
        await model.load()
        page = ObservationUIRender.texts(of: ActivityDayView(model: model), size: Self.page)
        #expect(page.shows("实现截图采集") && page.shows("看讲座录像"))
        #expect(page.shows("活动合计 50 分钟，其中 20 分钟同时进行多件事"))
        #expect(page.shows("与另一件事同时进行"))
        await model.select(.activity(scene.a1))
        let detail = ObservationUIRender.texts(of: ActivityInspector(model: model, openScreenHistory: nil), size: Self.inspector)
        #expect(detail.shows("同时进行") && detail.shows("看讲座录像 · "))
    }

    @Test("a day without activities says why: nothing recorded, paused, not processed yet, or generation off")
    func dayStates() async throws {
        #expect(DayEmptyView.text(status: nil, isToday: true).title == "今天还没有活动")
        #expect(DayEmptyView.text(status: nil, isToday: false).title == "这一天没有活动")
        #expect(DayEmptyView.text(status: .paused, isToday: true).title == "记录已暂停")
        #expect(DayEmptyView.text(status: .pending(since: nil), isToday: true).offersScreenHistory)
        #expect(DayEmptyView.text(status: .generationOff, isToday: false).detail.contains("记忆生成没有开启"))

        // 昨天：有屏幕记录（Notes，10:00），没有活动，也没有总结——不为了填这一块去生成。
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.shiftDay(by: -1)
        var texts = ObservationUIRender.texts(of: ActivityDayView(model: model, openScreenHistory: { _, _ in }), size: Self.page)
        #expect(texts.shows("还没有整理完"))
        #expect(texts.shows("查看屏幕记录"))
        #expect(!texts.shows("这一天的总结"))
        #expect(texts.shows("昨天 · "))

        // 两天前：什么都没有。
        await model.shiftDay(by: -1)
        texts = ObservationUIRender.texts(of: ActivityDayView(model: model), size: Self.page)
        #expect(texts.shows("这一天没有活动"))
        #expect(!texts.shows("还没有整理完"))
    }

    @Test("a selected note and the preview banner on the activity page")
    func activityPreview() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel(isPreview: true)
        await model.load()
        await model.select(.note(scene.digest))
        let page = ObservationUIRender.texts(of: ActivityDayView(model: model), size: Self.page)
        #expect(page.shows("切换之前，你的记忆仍以 Markdown 为准，这里是导入后的预览。"))
        let texts = ObservationUIRender.texts(of: ActivityInspector(model: model, openScreenHistory: nil), size: Self.inspector)
        #expect(texts.shows("总结由 Amai 生成"))
        #expect(texts.shows("系统生成"))
    }

    @Test("the editors and the export result render their content")
    func sheets() async throws {
        let scene = try await Scene.make()
        let memories = scene.memoryModel()
        await memories.load()
        memories.beginCreate()
        var texts = ObservationUIRender.texts(of: MemoryEditorView(model: memories), size: CGSize(width: 560, height: 700))
        #expect(texts.contains("新建记忆"))
        #expect(texts.shows("隐私等级"))
        #expect(texts.contains("添加字段"))
        #expect(texts.shows(PrivacyLabels.audience(.personal)))

        let activities = scene.activityModel()
        await activities.load()
        await activities.select(.activity(scene.a1))
        activities.beginEditActivity()
        texts = ObservationUIRender.texts(of: ActivityEditorView(model: activities), size: CGSize(width: 520, height: 520))
        #expect(texts.contains("编辑活动"))
        #expect(texts.shows("之后的整理不会改写或删除它"))

        // 导出本身由 Hub 完成：这里给出一份"general.md 已有手写的同名文件、没有覆盖"的结果，只检查结果的呈现。
        var env = scene.environment()
        env.exportMarkdown = { target, _ in
            var report = ExportReport()
            report.written = ["work.md", "finance.md", "daily/\(Scene.today).md"]
            report.conflicts = [
                .restored(path: "general.md", reason: .notCreatedByExport, pending: target.appendingPathComponent(".conflicts/general.md")),
            ]
            report.memories = 3
            report.activities = 2
            report.notes = 2
            return report
        }
        let export = MemoryExportModel(env: env)
        await export.exportMarkdown(to: temporaryExportDirectory())
        texts = ObservationUIRender.texts(of: MemoryExportResultView(model: export), size: CGSize(width: 560, height: 600))
        #expect(texts.contains("已导出为 Markdown"))
        #expect(texts.shows("有 1 个文件没有覆盖"))
        #expect(texts.contains("general.md"))
        #expect(texts.shows("不是由导出生成"))
        #expect(texts.shows("替换这些文件"))
    }

    @Test("an unusable store renders as an error on both pages")
    func failures() async throws {
        let memories = MemoryPageModel(env: .unavailable(.unusable, isPreview: false))
        await memories.load()
        var texts = ObservationUIRender.texts(of: MemoryPageView(model: memories))
        #expect(texts.contains("无法读取记忆"))
        #expect(texts.shows("数据文件无法打开"))
        #expect(texts.contains("重试"))

        let activities = ActivityPageModel(env: .unavailable(.disabled, isPreview: true), calendar: Scene.calendar)
        await activities.load()
        texts = ObservationUIRender.texts(of: ActivityDayView(model: activities))
        #expect(texts.contains("无法读取活动"))
        #expect(texts.shows("屏幕记录的保存已在配置文件中关闭"))
        #expect(!texts.contains("重试"))
    }

    @Test("the main window has three pages at the top, opens on Memory and has no sidebar entries")
    func mainWindow() async throws {
        let scene = try await Scene.make()
        let main = MainWindowModel(
            activity: scene.activityModel(), memory: scene.memoryModel(), screen: ObservationUIFixture.model(scene.store)
        )
        #expect(main.page == .memory)
        #expect(MainPage.allCases.map(\.title) == ["活动", "记忆", "屏幕记录"])
        await main.memory.load()
        var texts = ObservationUIRender.texts(of: MainWindowView(model: main), size: CGSize(width: 1200, height: 800))
        #expect(texts.shows("喜欢在早上写代码"))
        #expect(texts.shows("综合") && !texts.shows("全部"))
        for old in ["主数据库", "记忆条目", "活动记录", "长期记忆", "日常回顾", "每日总结", "在编辑器中打开"] { #expect(!texts.shows(old)) }

        main.page = .activity
        await main.activity.load()
        texts = ObservationUIRender.texts(of: MainWindowView(model: main), size: CGSize(width: 1200, height: 800))
        #expect(texts.shows("实现截图采集"))

        main.page = .screen
        await main.screen.search()
        texts = ObservationUIRender.texts(of: MainWindowView(model: main), size: CGSize(width: 1200, height: 800))
        #expect(texts.shows("AmaiDatabase.swift — Amai"))
    }
}
