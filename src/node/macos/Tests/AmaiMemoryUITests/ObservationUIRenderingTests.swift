import AmaiCore
import AmaiModels
import AmaiPreviewStore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AmaiMemoryUI

private typealias Fixture = ObservationUIFixture

/// 屏幕记录页与隐私设置页的渲染检查：用合成数据离屏排版，再从辅助功能树里读出界面上的文字。
///
/// 这些测试能说明：视图在三种界面语言的区域设置下都能构建和排版、关键文案出现在界面上、超长内容不会崩溃。
/// 它们**不能**说明界面在真机上好看、不截断、不重叠——没有人看过渲染结果。
/// 另外，测试进程里没有编译好的 String Catalog：三种语言下界面文字都是简体中文原文，
/// 英文与日文译文不在这里验证（由 `LocalizationTests` 对 String Catalog 做静态检查）；这里随语言变化的只有日期与数字的格式。
@Suite("Observation UI rendering", .serialized)
@MainActor
struct ObservationUIRenderingTests {
    nonisolated static let locales = ["zh-Hans", "en", "ja"]

    @Test("the browser renders results, the detail, privacy levels and the de-duplication note in all three languages", arguments: locales)
    func browser(locale: String) async throws {
        let model = Fixture.model(try await Fixture.seeded())
        await model.search()
        await model.select("xcode-3")
        // 把一个块改成用户设定，界面上应当能看到这个由来。
        guard case .loaded(let detail) = model.detail else { throw ObservationUITestFailure() }
        await model.setBlockLevel(detail.blocks[2].id, to: .restricted)

        // 页面与右侧的详情分开渲染：离屏窗口里 Inspector 不一定呈现。
        let texts = ObservationUIRender.texts(of: ScreenHistoryView(model: model), locale: locale)
            .union(ObservationUIRender.texts(of: ObservationInspector(model: model), size: CGSize(width: 420, height: 1200), locale: locale))
        // 缩略图：应用、窗口标题、时刻（按界面语言格式化）；同样的内容出现多次时标出次数。
        #expect(texts.shows("Xcode"))
        #expect(texts.shows("AmaiDatabase.swift — Amai"))
        #expect(texts.shows("東京の天気 - Safari"))
        #expect(texts.shows("3 次"))
        let merged = try #require(model.hits.first { $0.id == "xcode-3" })
        #expect(texts.shows(ScreenRecordText.clock(merged.lastSeen, locale: Locale(identifier: locale), timeZone: Calendar.current.timeZone)))
        #expect(texts.shows(ScreenRecordText.timeText(merged, locale: Locale(identifier: locale))))
        #expect(texts.shows("已显示全部 4 条结果"))
        // 筛选：时间范围与应用。
        #expect(texts.contains("今天") && texts.contains("最近 7 天"))
        #expect(texts.shows("全部应用"))
        // 详情：每个内容块、它的等级与由来。
        for line in Fixture.xcodeLines { #expect(texts.contains(line.0)) }
        #expect(texts.contains(PrivacyLabels.name(.personal)))
        #expect(texts.contains(PrivacyLabels.name(.sensitive)))
        #expect(texts.contains(PrivacyLabels.name(.restricted)))
        #expect(texts.contains("用户设定"))
        #expect(texts.contains("由模型分类"))
        // 必须说明的一件事：调整作用于同一上下文里的所有出现。
        #expect(texts.shows("内容块按「应用 + 窗口标题 + 位置」去重"))
        #expect(texts.shows("而不只是这一次截图"))
        #expect(texts.shows("出现了 3 次"))
        // 截图异步读取；不再出现切换前"目前不保存截图"的说明。
        #expect(!texts.shows("目前不保存截图"))
        // 技术细节默认收起：状态名、标识不在默认的界面上。
        #expect(texts.contains("技术细节"))
        #expect(!texts.shows("capture-xcode-3"))
        // 这是正常状态，不应出现出错或空状态的文案。
        #expect(!texts.shows("无法读取屏幕记录"))
        #expect(!texts.shows("这段时间没有屏幕记录"))
    }

    @Test("a keyword search lists results with the excerpt around the match")
    func searchResults() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        model.timeRange = .last7Days
        model.keywords = "東京"
        await model.search()
        let texts = ObservationUIRender.texts(of: ScreenHistoryView(model: model))
        #expect(texts.shows("東京の天気 - Safari"))
        #expect(texts.shows("明日の東京は晴れ"))
        #expect(!texts.shows("Xcode"))
    }

    @Test("results are grouped by hour within a day and by day across days")
    func grouping() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        await model.search()
        let calendar = Fixture.calendar
        #expect(ScreenRecordGrouping.isSingleDay(model.submitted, calendar: calendar))
        let hours = ScreenRecordGrouping.groups(model.hits, byHour: true, calendar: calendar)
        // 今天的四条：14:50（应用切换）、14:30、14:00–14:02（合并）、13:00 → 两个小时。
        #expect(hours.map(\.hits.count) == [3, 1])
        #expect(hours.map(\.start) == [Fixture.time(-3600), Fixture.time(-7200)])

        model.timeRange = .last7Days
        await model.search()
        #expect(!ScreenRecordGrouping.isSingleDay(model.submitted, calendar: calendar))
        let days = ScreenRecordGrouping.groups(model.hits, byHour: false, calendar: calendar)
        #expect(days.map(\.hits.count) == [4, 1, 1])
        #expect(days.flatMap(\.hits).map(\.id) == model.hits.map(\.id))
    }

    @Test("dates follow the interface language")
    func dateFormats() async throws {
        let model = Fixture.model(try await Fixture.seeded())
        await model.search()
        let merged = try #require(model.hits.first { $0.id == "xcode-3" })
        let utc = TimeZone(identifier: "UTC")!
        let english = ScreenRecordText.timeText(merged, locale: Locale(identifier: "en"), timeZone: utc)
        let japanese = ScreenRecordText.timeText(merged, locale: Locale(identifier: "ja"), timeZone: utc)
        let chinese = ScreenRecordText.timeText(merged, locale: Locale(identifier: "zh-Hans"), timeZone: utc)
        #expect(english.contains("Oct 18"))
        #expect(english.contains("2:00") && english.contains("2:02"))
        #expect(japanese.contains("10月18日"))
        #expect(chinese.contains("10月18日"))
        #expect(english != japanese)

        // 只出现一次的条目只有一个时刻。
        let single = try #require(model.hits.first { $0.id == "safari-1" })
        #expect(ScreenRecordText.timeText(single, locale: Locale(identifier: "en"), timeZone: utc).contains("1:00"))
    }

    @Test("an unusable database renders as an error, not as an empty list", arguments: locales)
    func failure(locale: String) async throws {
        let model = ObservationBrowserModel(env: .unavailable(.unusable), calendar: Fixture.calendar)
        await model.search()
        let texts = ObservationUIRender.texts(of: ScreenHistoryView(model: model), locale: locale)
        #expect(texts.shows("无法读取屏幕记录"))
        #expect(texts.shows(ObservationUIError.storeUnusable.message))
        #expect(texts.shows("重试"))
        #expect(!texts.shows("这段时间没有屏幕记录"))
        #expect(!texts.shows("没有找到符合条件的屏幕记录"))

        let disabled = ObservationBrowserModel(env: .unavailable(.disabled), calendar: Fixture.calendar)
        await disabled.search()
        let disabledTexts = ObservationUIRender.texts(of: ScreenHistoryView(model: disabled), locale: locale)
        #expect(disabledTexts.shows("屏幕记录的保存已关闭"))
        #expect(!disabledTexts.shows("这段时间没有屏幕记录"))
    }

    @Test("empty states say whether there is no data or nothing matched")
    func emptyStates() async throws {
        let empty = Fixture.model(PreviewFixture())
        await empty.search()
        var texts = ObservationUIRender.texts(of: ScreenHistoryView(model: empty))
        #expect(texts.shows("这段时间没有屏幕记录"))
        #expect(!texts.shows("无法读取屏幕记录"))

        let filtered = Fixture.model(try await Fixture.seeded())
        filtered.keywords = "nothing-matches-this"
        await filtered.search()
        texts = ObservationUIRender.texts(of: ScreenHistoryView(model: filtered))
        #expect(texts.shows("没有找到符合条件的屏幕记录"))
        #expect(texts.shows("在最近 7 天里查找"))
    }

    @Test("the detail explains observations without text, redactions and truncation")
    func detailNotes() async throws {
        let store = try await Fixture.seeded()
        _ = try await store.write {
            try $0.write(Fixture.capture(
                -120, id: "redacted", app: "Terminal", bundle: "com.apple.Terminal", title: "ssh",
                lines: [("export TOKEN=[REDACTED]", nil)], redactionCount: 2, truncated: true
            ))
        }
        let model = Fixture.model(store)
        await model.search()

        await model.select("finder-app")
        var texts = ObservationUIRender.texts(of: ObservationInspector(model: model), size: CGSize(width: 420, height: 900))
        #expect(texts.shows("这是一条应用切换记录"))
        #expect(texts.shows("屏幕文字（0 块）"))

        await model.select("redacted")
        texts = ObservationUIRender.texts(of: ObservationInspector(model: model), size: CGSize(width: 420, height: 900))
        #expect(texts.shows("已经隐去 2 处"))
        #expect(texts.shows("超出了存储上限"))
        // 未分类是常态：只有中性的标签和一句说明，没有"待处理"之类的提示。
        #expect(texts.contains(PrivacyLabels.name(nil)))
        #expect(texts.contains(PrivacyLabels.unclassifiedNote))

        await model.select("gone")
        texts = ObservationUIRender.texts(of: ObservationInspector(model: model), size: CGSize(width: 420, height: 900))
        #expect(texts.shows("这条屏幕记录已不存在"))
    }

    @Test("very long text, titles and many blocks lay out without crashing", arguments: locales)
    func longContent(locale: String) async throws {
        let store = PreviewFixture()
        let longLine = String(repeating: "很长的一行文字 with a very long unbroken token ", count: 400)
        let unbroken = String(repeating: "x", count: 6000)
        var lines: [(String, PrivacyLevel?)] = [(longLine, .personal), (unbroken, nil)]
        lines += (0..<400).map { ("第 \($0) 行 line \($0)", PrivacyLevel(rawValue: $0 % 4)) }
        let capture = Fixture.capture(
            -60, id: "long", app: String(repeating: "超长应用名", count: 60), bundle: "test.long",
            title: String(repeating: "一个非常长的窗口标题 ", count: 200), lines: lines
        )
        _ = try await store.write { try $0.write(capture) }
        let model = Fixture.model(store)
        model.keywords = "很长的一行文字"
        await model.search()
        #expect(model.hits.count == 1)
        await model.select("long")

        for size in [CGSize(width: 1100, height: 720), CGSize(width: 760, height: 520)] {
            let page = ObservationUIRender.texts(of: ScreenHistoryView(model: model), size: size, locale: locale)
            #expect(page.shows("很长的一行文字"))
            let texts = ObservationUIRender.texts(of: ObservationInspector(model: model), size: CGSize(width: 340, height: size.height), locale: locale)
            #expect(texts.shows("屏幕文字（402 块）"))
            #expect(texts.contains(longLine))
        }
    }

    @Test("the erase sheet states the range, the count, what is deleted and that it cannot be undone")
    func eraseSheet() async throws {
        var env = Fixture.environment(try await Fixture.seeded())
        let model = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await model.search()
        await model.select("xcode-3")
        await model.beginErase()
        await model.setEraseScope(.span)
        let flow = try #require(model.erase)

        var texts = ObservationUIRender.texts(of: ObservationEraseSheet(model: model), size: CGSize(width: 520, height: 520))
        #expect(texts.shows("删除屏幕记录"))
        #expect(texts.shows("只删除这一刻"))
        #expect(texts.shows("共 3 次"))
        #expect(texts.shows("自定义时间范围"))
        #expect(texts.contains(ObservationEraseSheet.countLine(flow, count: 3, isLowerBound: false, locale: Locale(identifier: "zh-Hans"))))
        #expect(texts.shows("所有应用和窗口"))
        #expect(texts.shows("删除后无法恢复"))
        // 没有注入派生内容的预览：不显示这一栏。
        #expect(!texts.shows("将一并删除的内容"))
        #expect(ObservationEraseSheet.canRequest(flow))
        #expect(ObservationEraseSheet.confirmationMessage(flow, locale: Locale(identifier: "zh-Hans")).contains("共 3 条"))

        // 注入了预览：列出会一并删除与会保留的条目。
        env.derivedImpact = { _, _ in ObservationEraseImpact(removed: ["调试截图功能"], retained: ["Amai 项目进展"]) }
        let withImpact = ObservationBrowserModel(env: env, calendar: Fixture.calendar)
        await withImpact.beginErase()
        texts = ObservationUIRender.texts(of: ObservationEraseSheet(model: withImpact), size: CGSize(width: 520, height: 520))
        #expect(texts.shows("将一并删除的内容（1）"))
        #expect(texts.shows("调试截图功能"))
        #expect(texts.shows("会保留的内容（1）"))
        #expect(texts.shows("Amai 项目进展"))

        // 删除完成后显示结果。
        model.requestEraseConfirmation()
        await model.confirmErase()
        texts = ObservationUIRender.texts(of: ObservationEraseSheet(model: model), size: CGSize(width: 520, height: 520))
        #expect(texts.shows("已删除 3 条屏幕记录"))
        #expect(texts.shows("完成"))
    }

    @Test("the privacy settings page shows grants, the rules, retention and the storage overview", arguments: locales)
    func settings(locale: String) async throws {
        let store = try await Fixture.seeded()
        try await store.write { data in
            try data.setGrant(
                principal: .external("mcp:claude-desktop"), scope: .observation, maxLevel: .sensitive, sensitiveConfirmed: true, allowsImages: false
            )
            try data.setGrant(
                principal: .external("mcp:claude-desktop"), scope: .memory("work"), maxLevel: .personal, sensitiveConfirmed: false, allowsImages: false
            )
            // 授权表里不属于外部 Agent 的记录：Amai 自己的云端引擎的授权。
            data.authorizeCloudEngine("summarizer")
            // 助手（Amai Agent）是外部 Agent 之一；以前的内置助手留下的授权不列。
            for principal in [AssistantAccess.principal, .assistant] {
                try data.setGrant(principal: principal, scope: .memory("goals"), maxLevel: .personal, sensitiveConfirmed: false, allowsImages: false)
            }
        }
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(store, retention: .init(30), engine: .cloud(name: "Example Cloud")))
        await model.load()

        let texts = ObservationUIRender.texts(of: PrivacySettingsView(model: model), size: CGSize(width: 620, height: 2400), locale: locale)
        // 记忆生成引擎：只读说明、当前引擎、图像开关。
        #expect(texts.shows("Amai 的记忆生成"))
        #expect(texts.shows("允许它处理除 L4 以外的全部内容，包括未分类的内容"))
        #expect(texts.shows("Example Cloud"))
        #expect(texts.shows("允许把图像发给云端引擎"))
        // 外部 Agent 的规则。
        #expect(texts.shows("等级不等于授权"))
        #expect(texts.shows("上限最高是 L2，开放 L2 需要你单独确认"))
        #expect(texts.shows("未分类、L3 和 L4 的内容不会开放给任何外部 Agent"))
        // v0.3.0 起活动与记忆都在主数据库里：不再有"尚未生效"的说明。
        #expect(!texts.shows("目前只有感知数据的授权由数据库强制执行"))
        // 助手与其他外部 Agent 列在一起。
        #expect(texts.shows("Amai Agent · 助手"))
        #expect(texts.shows("助手由 Amai Agent 执行，用同一套规则"))
        #expect(!texts.shows("assistant · "))
        // 不属于外部 Agent 的记录只读列出。
        #expect(texts.shows("engine:summarizer"))
        #expect(texts.shows("在这里只能查看"))
        // 未分类的说明。
        #expect(texts.contains(PrivacyLabels.unclassifiedNote))
        // 授权列表。
        #expect(texts.shows("external:mcp:claude-desktop"))
        #expect(texts.shows("已确认开放 L2"))
        #expect(texts.shows("不含图像"))
        #expect(!texts.shows("尚未生效"))
        #expect(texts.shows("添加授权…"))
        // 保留期限：图像一项只读展示（期限在配置文件里）。
        #expect(texts.shows("只保留一段时间"))
        #expect(texts.shows("保留 30 天"))
        // 存储概况。
        #expect(texts.shows("9 条"))
        #expect(texts.shows("10 个"))
        #expect(texts.contains(PrivacyLabels.name(nil)))
        #expect(!texts.shows("无法读取授权"))
    }

    @Test("the topic examples show every level for each topic in the interface language, and mark L3 as unreadable", arguments: locales)
    func topicExamples(locale: String) async throws {
        let texts = ObservationUIRender.texts(of: PrivacyTopicExamplesView(), size: CGSize(width: 560, height: 1600), locale: locale)
        let language = MemoryLanguage(languageTag: locale) ?? .zhHans
        for topic in PrivacyTopicExamples.topics {
            for level in [PrivacyLevel.shareable, .personal, .sensitive, .restricted] {
                let example = try #require(PrivacyTopicExamples.example(topic: topic, level: level))
                #expect(texts.shows(example.text(language)), "\(topic) L\(level.rawValue)")
            }
        }
        #expect(texts.shows("助手和外部 Agent 读不到"))
        #expect(texts.shows("主题本身不决定等级"))
    }

    @Test("the grant editor shows the examples of the chosen memory topic")
    func grantEditorExamples() async throws {
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(try await Fixture.seeded()))
        await model.load()
        model.beginAdd()
        model.updateDraft { $0.name = "claude-desktop"; $0.scope = .memory("finance") }
        let texts = ObservationUIRender.texts(of: PrivacySettingsGrantEditor(model: model), size: CGSize(width: 500, height: 900))
        #expect(texts.shows("这个主题的等级示例"))
        #expect(texts.shows(PrivacyTopicExamples.example(topic: "finance", level: .sensitive)!.zh))
        #expect(!texts.shows(PrivacyTopicExamples.example(topic: "health", level: .sensitive)!.zh))
    }

    @Test("the storage overview lists one row per level the store reports, including L4 once it exists")
    func storageLevels() async throws {
        // 存储层加上 L4 之后，统计里会多一个等级。这里直接给出那样的统计，检查界面不需要改动就能显示。
        var stats = StoreStatistics()
        stats.observations = 12
        stats.blocks = 150
        stats.blocksByLevel = [10, 20, 30, 40, 50]
        stats.unclassifiedBlocks = 60
        var env = Fixture.settingsEnvironment(PreviewFixture())
        let reported = stats
        env.statistics = { reported }
        let model = PrivacySettingsModel(env: env)
        await model.load()
        let texts = ObservationUIRender.texts(of: PrivacySettingsView(model: model), size: CGSize(width: 620, height: 2000))
        for rawValue in 0...4 { #expect(texts.contains(PrivacyLabels.name(rawValue: rawValue))) }
        #expect(texts.shows("50 个"))
        #expect(texts.shows("60 个"))

        // 当前的存储层只有 L0–L3：不显示一行凭空的 L4。
        let current = PrivacySettingsModel(env: Fixture.settingsEnvironment(try await Fixture.seeded()))
        await current.load()
        let currentTexts = ObservationUIRender.texts(of: PrivacySettingsView(model: current), size: CGSize(width: 620, height: 2000))
        #expect(currentTexts.contains(PrivacyLabels.name(rawValue: 4)) == (current.statistics?.blocksByLevel.count ?? 0 > 4))
    }

    @Test("the privacy settings page shows a database failure and the empty grant list distinctly")
    func settingsStates() async throws {
        let retention = Fixture.RetentionStore()
        let broken = PrivacySettingsModel(env: Fixture.unavailableSettings(.unusable, retention: retention))
        await broken.load()
        var texts = ObservationUIRender.texts(of: PrivacySettingsView(model: broken), size: CGSize(width: 620, height: 1200))
        #expect(texts.shows("无法读取授权"))
        #expect(texts.shows(ObservationUIError.storeUnusable.message))
        #expect(!texts.shows("还没有任何授权"))
        #expect(texts.shows("永久保留"))

        let empty = PrivacySettingsModel(env: Fixture.settingsEnvironment(PreviewFixture()))
        await empty.load()
        texts = ObservationUIRender.texts(of: PrivacySettingsView(model: empty), size: CGSize(width: 620, height: 1200))
        #expect(texts.shows("还没有任何授权：外部 Agent 现在读不到任何数据"))
        #expect(!texts.shows("无法读取授权"))
    }

    @Test("the grant editor offers no L3, explains L2 and shows a refusal from the database")
    func grantEditor() async throws {
        let model = PrivacySettingsModel(env: Fixture.settingsEnvironment(try await Fixture.seeded()))
        await model.load()
        model.beginAdd()
        model.updateDraft { $0.name = "claude-desktop" }
        var texts = ObservationUIRender.texts(of: PrivacySettingsGrantEditor(model: model), size: CGSize(width: 500, height: 620))
        #expect(texts.shows("external:mcp:claude-desktop"))
        #expect(texts.shows("所以上限最高只到 L2"))
        #expect(texts.shows("图像授权默认关闭"))
        #expect(texts.shows("允许读取图像"))

        model.updateDraft { $0.maxLevel = .sensitive }
        texts = ObservationUIRender.texts(of: PrivacySettingsGrantEditor(model: model), size: CGSize(width: 500, height: 620))
        #expect(texts.shows("保存时会再向你确认一次"))

        model.updateDraft { $0.maxLevel = .restricted }
        await model.saveDraft()
        await model.confirmSensitiveGrant()
        texts = ObservationUIRender.texts(of: PrivacySettingsGrantEditor(model: model), size: CGSize(width: 500, height: 620))
        #expect(texts.shows("L3 和 L4 的内容不能授权"))
    }

    @Test("the level legend explains L0–L4, unclassified and what the memory engine processes")
    func legend() {
        let texts = ObservationUIRender.texts(of: PrivacyLevelLegend(), size: CGSize(width: 400, height: 700))
        for rawValue in Array(PrivacyLabels.knownLevels).map(Optional.some) + [nil] {
            #expect(texts.contains(PrivacyLabels.name(rawValue: rawValue)))
            #expect(texts.contains(PrivacyLabels.audience(rawValue: rawValue)))
        }
        #expect(texts.contains(PrivacyLabels.engineNote))
    }
}
