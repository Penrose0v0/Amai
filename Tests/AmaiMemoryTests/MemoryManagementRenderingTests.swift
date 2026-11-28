import AmaiCore
import AmaiMemory
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AmaiMemoryUI

private typealias Scene = MemoryUIScene

/// 记忆页与活动页的渲染检查：用合成数据离屏排版，再从辅助功能树里读出界面上的文字（`ObservationUIRender`）。
///
/// 这些测试能说明视图能构建和排版、关键文案出现在界面上；**不能**说明界面在真机上好看、不截断、不重叠——
/// 没有人看过渲染结果。弹出的面板（编辑、确认删除、导出结果）在离屏窗口里不会呈现，所以单独渲染它们的内容视图。
@Suite("Memory management UI rendering", .serialized)
@MainActor
struct MemoryManagementRenderingTests {
    @Test("the memory page shows entries, sections, levels, basis, protection and evidence with dead links marked")
    func memoryPage() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel(opened: EvidenceProbe())
        await model.show(category: nil)
        await model.select(scene.m1)
        let texts = ObservationUIRender.texts(of: DatabaseMemoryView(model: model), size: CGSize(width: 1100, height: 900))

        #expect(texts.contains("正在开发 Amai 的截图采集"))
        #expect(texts.contains("喜欢在早上写代码"))
        #expect(texts.contains("11 月工资 30000 元"))
        #expect(texts.shows("个人偏好"))
        #expect(texts.shows("Amai"))
        #expect(texts.contains(PrivacyLabels.name(.personal)))
        #expect(texts.contains(PrivacyLabels.name(.sensitive)))
        #expect(texts.contains("继承自来源"))
        #expect(texts.shows("Amai 整理生成"))
        #expect(texts.shows("之后的整理可以改写、合并或撤下它"))
        // 证据：活动、屏幕文字片段、失效的关联。
        #expect(texts.contains("证据"))
        #expect(texts.contains("实现截图采集"))
        #expect(texts.contains("func captureFrame() 实现截图"))
        #expect(texts.contains("来源已删除"))
        #expect(texts.contains("关键证据"))
        #expect(texts.shows("它依据的内容已被你删除"))
        #expect(texts.contains("查看"))
        #expect(texts.contains("查看历史版本"))
        #expect(texts.contains("新建记忆"))
        #expect(texts.contains("编辑") && texts.contains("确认") && texts.contains("撤下"))
        #expect(!texts.shows("这里是导入后的预览"))
        #expect(!texts.shows("无法读取记忆"))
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
        let texts = ObservationUIRender.texts(of: DatabaseMemoryView(model: model), size: CGSize(width: 1100, height: 900))
        #expect(texts.shows("受你的保护（你写的、你改过）"))
        #expect(texts.shows("amount：30000"))
        #expect(texts.shows("currency：CNY"))
        #expect(texts.contains("用户设定"))
        #expect(texts.contains("11 月工资 30000 元"))
        #expect(texts.shows("被替换（你写的）"))
        #expect(texts.shows("没有记录来源关联"))
    }

    @Test("before the switch the memory page explains that it is a read-only preview")
    func memoryPreview() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel(isPreview: true)
        await model.load()
        await model.select(scene.m2)
        let texts = ObservationUIRender.texts(of: DatabaseMemoryView(model: model), size: CGSize(width: 1100, height: 900))
        #expect(texts.contains("切换之前，你的记忆仍以 Markdown 为准，这里是导入后的预览。"))
        #expect(texts.shows("预览是只读的"))
        #expect(texts.contains("迁移时的初值"))
        #expect(texts.contains("2026-10-17"))
        #expect(texts.shows("从 Markdown 记忆导入"))
        // 只读时等级是标签，不是菜单，也没有"你可以调高或调低"的说明。
        #expect(!texts.shows("你可以调高或调低"))
    }

    @Test("the activity page shows activities, the digest apart from notes, and the activity's evidence")
    func activityPage() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel(opened: EvidenceProbe())
        await model.load()
        await model.select(.activity(scene.a1))
        let texts = ObservationUIRender.texts(of: ActivityPageView(model: model), size: CGSize(width: 1100, height: 900))
        #expect(texts.contains("日终摘要"))
        #expect(texts.shows("活跃 6 小时"))
        #expect(texts.shows("活动（2）"))
        #expect(texts.shows("笔记（1）"))
        #expect(texts.shows("今天和小林约了周五吃饭"))
        #expect(texts.contains("实现截图采集"))
        #expect(texts.contains("阅读东京天气"))
        #expect(texts.contains("在 Xcode 里写 captureFrame"))
        // 活动不显示主题分类。
        #expect(!texts.contains("coding"))
        #expect(texts.contains("82%"))
        #expect(texts.contains("感知数据"))
        #expect(texts.shows("Xcode — AmaiDatabase.swift — Amai"))
        #expect(texts.contains("新建笔记"))
        #expect(!texts.shows("这里是导入后的预览"))
    }

    @Test("a selected note and the preview banner on the activity page")
    func activityPreview() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel(isPreview: true)
        await model.load()
        await model.select(.note(scene.digest))
        let texts = ObservationUIRender.texts(of: ActivityPageView(model: model), size: CGSize(width: 1100, height: 900))
        #expect(texts.contains("切换之前，你的记忆仍以 Markdown 为准，这里是导入后的预览。"))
        #expect(texts.shows("日终摘要由系统生成"))
        #expect(texts.contains("系统生成"))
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

        let export = MemoryExportModel(env: scene.environment())
        let directory = temporaryExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("手写".utf8).write(to: directory.appendingPathComponent("general.md"))
        await export.exportMarkdown(to: directory)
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
        var texts = ObservationUIRender.texts(of: DatabaseMemoryView(model: memories))
        #expect(texts.contains("无法读取记忆"))
        #expect(texts.shows("主数据库无法打开"))
        #expect(texts.contains("重试"))

        let activities = ActivityPageModel(env: .unavailable(.disabled, isPreview: true), calendar: Scene.calendar)
        await activities.load()
        texts = ObservationUIRender.texts(of: ActivityPageView(model: activities))
        #expect(texts.contains("无法读取活动记录"))
        #expect(texts.shows("主数据库没有打开"))
        #expect(!texts.contains("重试"))
    }

    @Test("the main window lists the two pages in the sidebar and shows the selected one")
    func sidebar() async throws {
        let scene = try await Scene.make()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amai-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = MemoryBrowserEnvironment(
            library: MemoryLibrary(root: root, index: nil, timeZone: Scene.calendar.timeZone),
            search: { _ in [] }, openFile: { _ in }, reveal: { _ in }
        )
        let memories = scene.memoryModel()
        await memories.load()
        let controller = MemoryBrowserController(selection: .memoryItems)
        let view = MemoryBrowserView(
            env: env, controller: controller, memoryItems: memories, activityRecords: scene.activityModel()
        ) { _ in NoTimelineView() }
        let texts = ObservationUIRender.texts(of: view, size: CGSize(width: 1200, height: 800))
        #expect(texts.contains("主数据库"))
        #expect(texts.contains("记忆条目"))
        #expect(texts.contains("活动记录"))
        #expect(texts.contains("喜欢在早上写代码"))

        // 不传模型时侧栏没有这两项（App 未装配、主数据库未启用）。
        let plain = ObservationUIRender.texts(
            of: MemoryBrowserView(env: env, controller: MemoryBrowserController(selection: .timeline)) { _ in NoTimelineView() },
            size: CGSize(width: 1200, height: 800)
        )
        #expect(!plain.contains("记忆条目"))
        #expect(!plain.contains("主数据库"))
    }
}
