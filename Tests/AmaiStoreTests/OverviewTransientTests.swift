import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

// 概览里短暂出现的窗口（E13）：段内按窗口保证代表性、线索加分、窗口级采集的后台窗口。数据全部是合成的。

private struct Surface {
    var id: String
    var app: String
    var title = "窗口"
    var lines: [String]
    var focused = true
    var scope = "window"
    var level: PrivacyLevel? = .personal
}

private func capture(_ t: TimeInterval, _ surfaces: [Surface], idle: Double = 2) -> CaptureWrite {
    CaptureWrite(
        id: "c-\(Int(t))", wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, triggerKind: "click", idleSeconds: idle, origin: "test",
        observations: surfaces.map { surface in
            ObservationWrite(
                id: "\(surface.id)-\(Int(t))", scope: surface.scope, displayId: 1,
                context: ContextWrite(
                    appName: surface.app, bundleId: "com.example.\(surface.app)", windowTitle: surface.title,
                    appPrivacy: verdict(.personal), titlePrivacy: verdict(.personal), cloudCheck: "test"
                ),
                isFocused: surface.focused,
                blocks: surface.lines.enumerated().map { index, line in
                    BlockWrite(text: line, box: OCRBox(x: 0.1, y: 0.03 * Double(index), width: 0.6, height: 0.02),
                               privacy: verdict(surface.level), cloudCheck: "test")
                },
                ocrState: surface.lines.isEmpty ? "empty" : "fresh", redactionVersion: 1
            )
        }
    )
}

/// 一屏代码：每次采集都有新的长行（写代码时的滚动）。
private func code(_ t: TimeInterval) -> [String] {
    (0..<8).map { "let value\(Int(t))_\($0) = compute(\(Int(t) * 8 + $0)) + offset * factor + somethingLonger" }
}

private func overview(
    _ store: AmaiDatabase, _ to: TimeInterval, budget: OverviewBudget = .characters(1500),
    parameters: OverviewParameters = OverviewParameters(), as principal: AccessPrincipal = .owner
) async throws -> PerceptionOverview {
    try await store.perceptionOverview(from: at(0), to: at(to), budget: budget, as: principal, parameters: parameters).overview
}

@Suite struct OverviewTransientTests {
    /// 在编辑器与终端之间来回切着写代码，中间 20 秒切到聊天窗口看到一条约定，小预算下它被并进一个较长的段。
    ///
    /// 段内的行按窗口分配（2026-12-13）：停留久、新内容多的窗口先得。所以预算只够这一段写一两行时，行给编辑器与终端；
    /// 预算够这一段的每个窗口各一行时，聊天窗口里带约定的那一行出现，并且写在聊天窗口自己的分组下、带它自己的标识。
    /// 只按单行得分、不分窗口（基线）时它被代码淹没。
    @Test func briefWindowInsideALongSegmentIsRepresented() async throws {
        let store = try AmaiDatabase.inMemory()
        var t = 0.0
        while t < 1200 {
            if t >= 600, t < 620 {
                _ = try await store.write(capture(t, [Surface(id: "chat", app: "Chat", lines: ["#design", "王芳", "下周二下午 3 点开评审，记得带原型", "李明 收到", "陈静 好的我也去"])]))
            } else if Int(t / 30) % 2 == 0 {
                _ = try await store.write(capture(t, [Surface(id: "code", app: "Editor", lines: code(t))]))
            } else {
                _ = try await store.write(capture(t, [Surface(id: "term", app: "Terminal", lines: code(t + 0.5).map { "$ " + $0 })]))
            }
            t += 5
        }
        let small = try await overview(store, 1200, budget: .characters(800))
        let merged = try #require(small.segments.first { $0.contexts.contains { $0.appName == "Chat" } })
        #expect(merged.contextCount > 1)
        #expect(!merged.excerpts.isEmpty)
        #expect(merged.windows.first?.appName != "Chat")

        let result = try await overview(store, 1200, budget: .characters(3000))
        let segment = try #require(result.segments.first { $0.contexts.contains { $0.appName == "Chat" } })
        let chat = try #require(segment.windows.first { $0.appName == "Chat" })
        #expect(chat.excerpts.contains { $0.text.hasPrefix("下周二") })
        #expect(chat.observationIds.contains { $0.hasPrefix("chat-") })
        #expect(result.rendered().range(of: #"\n  窗口 Chat「窗口」 \d+s 观测 o:chat-"#, options: .regularExpression) != nil)

        var off = OverviewParameters()
        off.excerptPerContext = false
        off.cueBonus = 0
        off.referencePerContext = false
        let baseline = try await overview(store, 1200, budget: .characters(3000), parameters: off)
        #expect(!baseline.segments.flatMap(\.excerpts).contains { $0.text.hasPrefix("下周二") })
        #expect(baseline.segments.map(\.start) == result.segments.map(\.start))
    }

    /// 同一个窗口里，带时间与请求的行优先于同样长、没有线索的行。
    @Test func cueLinesArePreferredWithinAWindow() async throws {
        let store = try AmaiDatabase.inMemory()
        for index in 0..<20 {
            var lines = (0..<6).map { "第 \(index) 屏的普通正文第 \($0) 行，没有任何安排的意思，只是一段足够长的文字" }
            if index == 11 { lines[3] = "请在 12 月 4 日 17:00 前提交报销单" }
            _ = try await store.write(capture(Double(index) * 10, [Surface(id: "mail", app: "Mail", lines: lines)]))
        }
        let result = try await overview(store, 300, budget: .characters(800))
        #expect(result.segments.flatMap(\.excerpts).contains { $0.text == "请在 12 月 4 日 17:00 前提交报销单" })
        var off = OverviewParameters()
        off.cueBonus = 0
        let plain = try await overview(store, 300, budget: .characters(800), parameters: off)
        #expect(!plain.segments.flatMap(\.excerpts).contains { $0.text == "请在 12 月 4 日 17:00 前提交报销单" })
    }

    @Test func cueDetection() {
        for text in ["下周二（12/1）下午 3 点开设计评审", "Reminder: Q4 expense reports due Fri, Dec 4, 5:00 PM",
                     "来週木曜（12/3）19時から渋谷で忘年会やります", "Can you send me the numbers by Thursday?", "请在周三前把海报发给我"] {
            #expect(OverviewCues.count(in: text) > 0, "\(text)")
        }
        #expect(OverviewCues.count(in: "下周二（12/1）下午 3 点开评审，记得带原型") == 2)
        #expect(OverviewCues.count(in: "张伟 明天上午 10 点前把海报 PDF 发我") == 2)
        #expect(OverviewCues.count(in: "三天前我们讨论过这个方案的细节") == 0)
        // 只有时间的行（菜单栏的时钟）、编号、代码里的问号、版本号，不算。
        for text in ["11月27日周五 14:05", "第 5 点：把候选按权重排序", "let x = value?.count ?? 0", "version 0.33 build 12",
                     "这是一行普通的正文"] {
            #expect(OverviewCues.count(in: text) == 0, "\(text)")
        }
    }

    /// 窗口级采集：副屏上的聊天窗口没有焦点，来了一条新消息。它出现在段下的"后台"里；
    /// 主时间线（切分、窗口列表、新增数、标识）与没有后台窗口时相同。
    @Test func unfocusedWindowWithNewTextIsListedAsBackground() async throws {
        let withSide = try AmaiDatabase.inMemory()
        let without = try AmaiDatabase.inMemory()
        var t = 0.0
        while t < 300 {
            let main = Surface(id: "code", app: "Editor", lines: code(t))
            var chat = Surface(id: "chat", app: "微信", lines: ["张伟 上午 09:12 海报初稿看了"], focused: false)
            if t >= 150 { chat.lines.append("张伟 明天上午 10 点前把海报 PDF 发我") }
            _ = try await withSide.write(capture(t, [main, chat]))
            _ = try await without.write(capture(t, [main]))
            t += 10
        }
        let result = try await overview(withSide, 300, budget: .characters(3000))
        let plain = try await overview(without, 300, budget: .characters(3000))
        let background = result.segments.flatMap(\.backgroundWindows)
        #expect(background.contains { $0.appName == "微信" && $0.excerpt?.text == "张伟 明天上午 10 点前把海报 PDF 发我" })
        #expect(background.allSatisfy { $0.observationId.hasPrefix("chat-") })
        // 后台窗口占了一部分预算，摘录可能少几行；其余的主时间线不变。
        #expect(result.segments.map(\.start) == plain.segments.map(\.start))
        #expect(result.segments.map(\.contexts) == plain.segments.map(\.contexts))
        #expect(result.segments.map(\.observationIds) == plain.segments.map(\.observationIds))
        #expect(result.segments.map(\.newBlockCount) == plain.segments.map(\.newBlockCount))
        #expect(result.rendered(timeZone: TimeZone(secondsFromGMT: 0)!).contains("  后台 微信「窗口」 观测 o:chat-"))
        #expect(OverviewBudget.characters(3000).cost(of: result.rendered()) <= 3000)
        // 整屏采集没有后台窗口。
        #expect(plain.segments.allSatisfy { $0.backgroundWindows.isEmpty })
    }

    /// 这一段里有过焦点的窗口不作为后台列出：它的内容已经在主时间线上。
    @Test func windowsFocusedInTheSegmentAreNotBackground() async throws {
        let store = try AmaiDatabase.inMemory()
        for (index, t) in stride(from: 0.0, to: 120, by: 10).enumerated() {
            let editor = Surface(id: "code", app: "Editor", lines: code(t), focused: index % 2 == 0)
            let browser = Surface(id: "doc", app: "Browser", lines: ["文档第 \(index) 屏：一段足够长的正文内容用来做摘录"], focused: index % 2 == 1)
            _ = try await store.write(capture(t, [editor, browser]))
        }
        let result = try await overview(store, 120, budget: .characters(800))
        #expect(result.segments.count == 1)
        #expect(result.segments.flatMap(\.backgroundWindows).isEmpty)
    }

    /// 后台窗口与主时间线用同一套访问规则：看不到的后台窗口不留任何痕迹。
    @Test func hiddenBackgroundWindowsLeaveNoTrace() async throws {
        let store = try AmaiDatabase.inMemory()
        let principal = AccessPrincipal.external("claude")
        try await store.setGrant(principal: principal, scope: .observation, maxLevel: .personal)
        var t = 0.0
        while t < 200 {
            let main = Surface(id: "code", app: "Editor", lines: code(t))
            let secret = Surface(id: "bank", app: "Bank", lines: ["账户余额 12,000 元，请在 12 月 1 日前还款 \(Int(t))"], focused: false, level: .sensitive)
            _ = try await store.write(capture(t, [main, secret]))
            t += 10
        }
        let owner = try await overview(store, 200, budget: .characters(3000))
        #expect(owner.segments.flatMap(\.backgroundWindows).contains { $0.appName == "Bank" })
        let external = try await overview(store, 200, budget: .characters(3000), as: principal)
        #expect(external.segments.flatMap(\.backgroundWindows).isEmpty)
        #expect(!external.rendered().contains("余额"))
    }

    /// 后台窗口很多时也不超出预算，也不超过分给它们的比例。
    @Test func backgroundWindowsStayWithinTheirShare() async throws {
        let store = try AmaiDatabase.inMemory()
        var t = 0.0
        while t < 1200 {
            let sides = (0..<6).map { side in
                Surface(id: "side\(side)", app: "App\(side)", lines: ["后台窗口 \(side) 的新消息 \(Int(t))：明天下午 3 点开会，记得带材料"], focused: false)
            }
            _ = try await store.write(capture(t, [Surface(id: "code", app: "Editor", lines: code(t))] + sides))
            t += 10
        }
        for budget in [OverviewBudget.characters(800), .characters(3000), .tokens(1000)] {
            let result = try await overview(store, 1200, budget: budget)
            let text = result.rendered()
            #expect(budget.cost(of: text) <= budget.limit, "\(budget)")
            let backgroundText = result.segments.flatMap(\.backgroundWindows).map { window in
                OverviewText.backgroundLine(window, label: result.observationLabel(window.observationId)) + (window.excerpt.map { "  00:00 b\($0.blockId) \($0.text)\n" } ?? "")
            }.joined()
            #expect(budget.cost(of: backgroundText) <= Int(Double(budget.limit) * OverviewParameters().backgroundShare) + 1, "\(budget)")
        }
    }

    /// 输入框里的行（草稿）带 〔输入框〕，开销算在预算里。判定由存储层的 `overviewDrafts` 给出，
    /// 这里直接给算法一条带草稿标记的时间线。
    @Test func draftsAreMarked() throws {
        let texts: [Int64: String] = [
            1: "这是一行足够长的普通正文，介绍这个项目的背景和来历和其他",
            2: "好的，我明天上午 10 点前把海报发给你",
        ]
        let budget = OverviewBudget.characters(800)
        var timeline = OverviewTimeline()
        timeline.contexts = [OverviewTimeline.Context(appName: "Chat", bundleId: "com.example.chat", windowTitle: "张伟")]
        for (id, text) in texts.sorted(by: { $0.key < $1.key }) {
            let measure = OverviewText.measure(text, limit: 64, budget: budget)
            timeline.blocks.append(OverviewTimeline.Block(
                id: id, key: AmaiDatabase.fingerprint(text), scalars: Int32(measure.scalars), units: Int32(measure.units),
                cues: Int8(OverviewCues.count(in: text))
            ))
        }
        timeline.contents = [[0, 1]]
        timeline.steps = [0.0, 10.0].map { t in
            var step = OverviewTimeline.Step(time: base.timeIntervalSince1970 + t)
            step.context = 0
            step.content = 0
            step.observationId = "o-chat"
            return step
        }
        func build(_ drafts: [String: Set<Int64>], count: Int) -> PerceptionOverview {
            var timeline = timeline
            timeline.drafts = drafts
            var parameters = OverviewParameters()
            parameters.excerptPerContext = false
            return OverviewBuilder.build(timeline, from: at(0), to: at(60), budget: budget, isFiltered: false, parameters: parameters) { ids in
                texts.filter { ids.contains($0.key) }
            }
        }
        let plain = build([:], count: 1).segments[0].excerpts
        let drafted = build(["o-chat": [2]], count: 1).segments[0].excerpts
        #expect(plain.map(\.isDraft) == [false, false])
        #expect(drafted.first { $0.blockId == 2 }?.isDraft == true)
        let rendered = build(["o-chat": [2]], count: 1).rendered(timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(rendered.contains(" b:2 〔输入框〕好的，我明天上午 10 点前把海报发给你"))
        #expect(budget.cost(of: rendered) <= budget.limit)
    }
}
