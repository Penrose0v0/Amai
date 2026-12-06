import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

// 感知概览（`AmaiDatabase.perceptionOverview`）的测试。数据全部是合成的。

/// 一次采集：一个有焦点的显示器面，每行一个内容块（位置按行号）。`skip` 不为空时是被隐私策略跳过的采集。
private func shot(
    _ t: TimeInterval, _ text: String? = nil, levels: [PrivacyLevel?]? = nil,
    app: String? = "Safari", title: String? = "文档", appLevel: PrivacyLevel? = .personal, titleLevel: PrivacyLevel? = .personal,
    idle: Double? = nil, skip: String? = nil
) -> CaptureWrite {
    var observations: [ObservationWrite] = []
    if skip == nil {
        let lines = (text ?? "").split(separator: "\n").map(String.init)
        observations.append(ObservationWrite(
            id: "o-\(Int(t))", scope: "display", displayId: 1,
            context: ContextWrite(
                appName: app, bundleId: app.map { "com.example.\($0)" }, windowTitle: title,
                appPrivacy: verdict(appLevel), titlePrivacy: verdict(titleLevel), cloudCheck: "test"
            ),
            isFocused: true,
            blocks: lines.enumerated().map { index, line in
                BlockWrite(
                    text: line, box: OCRBox(x: 0.1, y: 0.03 * Double(index), width: 0.6, height: 0.02),
                    privacy: verdict(levels.map { $0[index] } ?? .personal), cloudCheck: "test"
                )
            },
            ocrState: lines.isEmpty ? "empty" : "fresh", redactionVersion: 1
        ))
    }
    return CaptureWrite(
        id: "c-\(Int(t))", wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, triggerKind: "timer",
        idleSeconds: idle, skipReason: skip, origin: "test", observations: observations
    )
}

/// 若干行互不相同的正文。
private func page(_ name: String, lines: Int = 12) -> String {
    (1...lines).map { "\(name)的第 \($0) 行：这里是一段足够长的正文内容" }.joined(separator: "\n")
}

/// 从 `start` 起每 10 秒写一次同样的画面，共 `count` 次。
private func hold(
    _ store: AmaiDatabase, from start: TimeInterval, count: Int, _ text: String,
    app: String? = "Safari", title: String? = "文档", idleFrom: Double? = nil
) async throws {
    for index in 0..<count {
        _ = try await store.write(shot(
            start + Double(index) * 10, text, app: app, title: title, idle: idleFrom.map { $0 + Double(index) * 10 }
        ))
    }
}

private func overview(
    _ store: AmaiDatabase, _ from: TimeInterval, _ to: TimeInterval, budget: OverviewBudget = .tokens(4000),
    as principal: AccessPrincipal = .owner
) async throws -> PerceptionOverview {
    try await store.perceptionOverview(from: at(from), to: at(to), budget: budget, as: principal)
}

/// 从测试的起点（`base`）到 `to` 秒。
private func overview(
    _ store: AmaiDatabase, _ to: TimeInterval, budget: OverviewBudget = .tokens(4000), as principal: AccessPrincipal = .owner
) async throws -> PerceptionOverview {
    try await overview(store, 0, to, budget: budget, as: principal)
}

private let utc = TimeZone(secondsFromGMT: 0)!

/// 结构里出现的全部字符串，加上渲染后的文本：用来确认某段文字没有从任何字段漏出去。
private func everything(_ overview: PerceptionOverview) -> String {
    var parts = [overview.rendered(timeZone: utc)]
    for segment in overview.segments {
        parts += segment.skipReasons
        parts += segment.excerpts.map(\.text)
        for context in segment.contexts {
            parts += [context.appName, context.bundleId, context.windowTitle].compactMap { $0 }
        }
    }
    for app in overview.statistics.apps {
        parts += [app.appName, app.bundleId].compactMap { $0 }
    }
    return parts.joined(separator: "\n")
}

/// 概览去掉标识之后的样子：段的类别、时间、次数、窗口、摘录的文字。
/// 内容块标识随数据库里其他数据的多少变化，比较两份数据库上的输出时不看它。
private func shape(_ overview: PerceptionOverview) -> [String] {
    ["\(overview.statistics.captureCount)|\(overview.statistics.newBlockCount)|\(overview.statistics.gapSeconds)"]
        + overview.segments.map { segment in
            let contexts = segment.contexts.map { "\($0.appName ?? "-")/\($0.windowTitle ?? "-")/\($0.seconds)/\($0.captureCount)" }
            return "\(segment.kind) \(segment.start.timeIntervalSince(base))–\(segment.end.timeIntervalSince(base)) n=\(segment.captureCount) "
                + "ctx=\(contexts) switches=\(segment.switchCount) new=\(segment.newBlockCount) "
                + "lines=\(segment.excerpts.map(\.text)) ids=\(segment.observationIds)"
        }
}

private func withoutBlockIds(_ text: String) -> String {
    text.replacing(#/ b:\d+ /#, with: " b:# ")
}

@Suite struct OverviewSegmentationTests {
    /// Screenpipe 的问题一：标题不变的窗口里先后做了三件事，要能看出是三件事。
    @Test func sameWindowWithChangingContentIsSplit() async throws {
        let store = try AmaiDatabase.inMemory()
        try await hold(store, from: 0, count: 30, page("预算表"))
        try await hold(store, from: 300, count: 30, page("行程单"))
        try await hold(store, from: 600, count: 30, page("面试记录"))
        let result = try await overview(store, 900)
        #expect(result.segments.map(\.kind) == [.activity, .activity, .activity])
        #expect(result.segments.map(\.captureCount) == [30, 30, 30])
        #expect(result.segments.map { $0.start.timeIntervalSince(base) } == [0, 300, 600])
        #expect(result.segments.allSatisfy { $0.contexts.map(\.windowTitle) == ["文档"] && $0.newBlockCount == 12 })
        for (segment, name) in zip(result.segments, ["预算表", "行程单", "面试记录"]) {
            #expect(segment.excerpts.count == 12)
            #expect(segment.excerpts.allSatisfy { $0.text.hasPrefix(name) })
        }
    }

    /// Screenpipe 的问题二：标题频繁变化的窗口不碎成很多行，也不把别的活动挤出去。
    @Test func rapidTitleChangesCollapseIntoOneSegment() async throws {
        let store = try AmaiDatabase.inMemory()
        try await hold(store, from: 0, count: 30, page("周报"), app: "备忘录", title: "周报")
        for index in 0..<30 {
            let file = index % 5
            _ = try await store.write(shot(300 + Double(index) * 10, page("文件\(file)"), app: "Xcode", title: "File\(file).swift"))
        }
        try await hold(store, from: 600, count: 30, page("邮件"), app: "邮件", title: "收件箱")
        let result = try await overview(store, 900)
        #expect(result.segments.count == 3)
        let middle = result.segments[1]
        #expect(middle.contextCount == 5)
        #expect(middle.switchCount == 29)
        #expect(middle.captureCount == 30)
        #expect(middle.contexts.count == 3)
        // 五个文件的内容都算这一段的新增，回到看过的文件不再算。
        #expect(middle.newBlockCount == 60)
        #expect(result.segments[0].contexts.first?.appName == "备忘录")
        #expect(result.segments[2].contexts.first?.appName == "邮件")
        #expect(result.segments.allSatisfy { !$0.excerpts.isEmpty && !$0.observationIds.isEmpty })
        #expect(result.statistics.contentSegmentCount == 32)
    }

    /// 画面长时间不变：一段，采集次数与时长都保留，内容只出现一次。
    @Test func staticScreenIsOneSegment() async throws {
        let store = try AmaiDatabase.inMemory()
        try await hold(store, from: 0, count: 120, page("看板"))
        let result = try await overview(store, 1200)
        #expect(result.segments.count == 1)
        #expect(result.segments[0].captureCount == 120)
        #expect(result.segments[0].duration == 1190)
        #expect(result.segments[0].excerpts.count == 12)
        #expect(result.segments[0].observationIds == ["o-0"])
        #expect(result.statistics.activeSeconds == 1190)
    }

    /// 聊天窗口每次多一行、旧的行上移（位置变了，在数据库里是新的内容块）：每行文字只算一次新增。
    @Test func scrolledLinesAreNewOnlyOnce() async throws {
        let store = try AmaiDatabase.inMemory()
        let messages = (1...40).map { "第 \($0) 条消息：晚上一起吃饭吗，我订了位置" }
        for index in 0..<30 {
            _ = try await store.write(shot(Double(index) * 10, messages[index..<index + 10].joined(separator: "\n"), app: "微信", title: "微信"))
        }
        let result = try await overview(store, 300)
        #expect(try await store.statistics().blocks > 250)
        #expect(result.segments.count == 1)
        #expect(result.statistics.newBlockCount == 39)
        let lines = result.segments.flatMap { $0.excerpts.map(\.text) }
        #expect(lines.count == 39)
        #expect(Set(lines).count == lines.count)
        // 摘录带着这行文字第一次出现的时间与所在的感知数据。
        let last = try #require(result.segments[0].excerpts.last)
        #expect(last.text.hasPrefix("第 39 条消息"))
        #expect(last.time == at(290))
        #expect(last.observationId == "o-290")
        // 一条感知数据盖不住全部新增内容时，多给几条。
        #expect(result.segments[0].observationIds.count > 1)
    }

    /// 同样的内容换了窗口标题（数据库里是另一组内容块）：不是新内容。
    @Test func sameTextUnderAnotherTitleIsNotNew() async throws {
        let store = try AmaiDatabase.inMemory()
        try await hold(store, from: 0, count: 12, page("终端输出"), app: "终端", title: "zsh")
        try await hold(store, from: 120, count: 12, page("终端输出"), app: "终端", title: "zsh — 运行中")
        let result = try await overview(store, 240)
        #expect(result.statistics.newBlockCount == 12)
        #expect(result.segments.flatMap(\.excerpts).count == 12)
        #expect(result.segments.last?.newBlockCount == 0)
    }

    /// 没有内容的时间也要留下：空闲、被隐私策略跳过（只有原因）、没有采集。
    @Test func idleSkippedAndGapsAreReported() async throws {
        let store = try AmaiDatabase.inMemory()
        try await hold(store, from: 0, count: 30, page("表格"), app: "Numbers", title: "预算")
        try await hold(store, from: 300, count: 30, page("表格"), app: "Numbers", title: "预算", idleFrom: 60)
        for index in 0..<30 { _ = try await store.write(shot(600 + Double(index) * 10, skip: "secureInput")) }
        try await hold(store, from: 900, count: 30, page("终端"), app: "终端", title: "zsh")
        try await hold(store, from: 3000, count: 30, page("日历"), app: "日历", title: "本周")
        let result = try await overview(store, 3600)
        #expect(result.segments.map(\.kind) == [.activity, .idle, .skipped, .activity, .gap, .activity, .gap])
        #expect(result.segments[1].contexts.first?.appName == "Numbers")
        #expect(result.segments[1].idleSeconds == 300)
        #expect(result.segments[2].skipReasons == ["secureInput"])
        #expect(result.segments[2].contexts.isEmpty)
        #expect(result.segments[2].observationIds.isEmpty)
        #expect(result.segments[4].start == at(1190))
        #expect(result.segments[4].end == at(3000))
        #expect(result.segments[4].captureCount == 0)
        #expect(result.statistics.idleSeconds == 300)
        #expect(result.statistics.skippedSeconds == 300)
        #expect(result.statistics.gapSeconds == 1810 + 310)
        #expect(result.statistics.activeSeconds == 300 + 290 + 290)
        let text = result.rendered(timeZone: utc)
        #expect(text.contains("空闲｜Numbers「预算」"))
        #expect(text.contains("隐私跳过（secureInput）"))
        #expect(text.contains("30m 无采集"))
        #expect(!result.isFiltered)
    }

    /// 一两次被跳过的采集不单独成段，但它占的时间与原因仍然给出。
    @Test func briefSkipIsAbsorbedButStillCounted() async throws {
        let store = try AmaiDatabase.inMemory()
        try await hold(store, from: 0, count: 20, page("登录页"))
        _ = try await store.write(shot(200, skip: "secureInput"))
        try await hold(store, from: 210, count: 20, page("登录页"))
        let result = try await overview(store, 420)
        #expect(result.segments.count == 1)
        #expect(result.segments[0].kind == .activity)
        #expect(result.segments[0].skippedSeconds == 10)
        #expect(result.segments[0].skipReasons == ["secureInput"])
        #expect(result.segments[0].captureCount == 41)
        #expect(result.rendered(timeZone: utc).contains("含隐私跳过 10s"))
    }

    @Test func emptyRangesAndHalfOpenBounds() async throws {
        let store = try AmaiDatabase.inMemory()
        let empty = try await overview(store, 600)
        #expect(empty.segments.map(\.kind) == [.gap])
        #expect(empty.statistics.gapSeconds == 600)
        #expect(try await overview(store, 600, 600).segments.isEmpty)

        _ = try await store.write(shot(0, page("甲")))
        _ = try await store.write(shot(10, page("甲")))
        _ = try await store.write(shot(20, page("乙")))
        // 结束时间不含在内：相邻的两个范围不会把同一次采集算两遍。
        #expect(try await overview(store, 0, 20).statistics.captureCount == 2)
        #expect(try await overview(store, 20, 40).statistics.captureCount == 1)
        #expect(try await overview(store, 0, 20).segments.flatMap(\.excerpts).allSatisfy { $0.text.hasPrefix("甲") })
    }

    /// 一次采集有几个面时，取有焦点的窗口。
    @Test func focusedWindowRepresentsTheCapture() async throws {
        let store = try AmaiDatabase.inMemory()
        func surface(_ id: String, scope: String, app: String, focused: Bool, text: String) -> ObservationWrite {
            ObservationWrite(
                id: id, scope: scope, context: ContextWrite(appName: app, appPrivacy: verdict(.personal), cloudCheck: "test"), isFocused: focused,
                blocks: [BlockWrite(text: text, privacy: verdict(.personal), cloudCheck: "test")], ocrState: "fresh", redactionVersion: 1
            )
        }
        _ = try await store.write(CaptureWrite(
            id: "c", wallTime: at(0), monoTime: 1, triggerKind: "timer", origin: "test",
            observations: [
                surface("a-display", scope: "display", app: "整块屏幕", focused: true, text: "显示器上的全部文字"),
                surface("b-background", scope: "window", app: "音乐", focused: false, text: "后台窗口的文字"),
                surface("c-front", scope: "window", app: "Xcode", focused: true, text: "前台窗口的文字"),
            ]
        ))
        let result = try await overview(store, 60)
        #expect(result.segments.first?.contexts.map(\.appName) == ["Xcode"])
        #expect(result.segments.first?.observationIds == ["c-front"])
        #expect(result.segments.first?.excerpts.map(\.text) == ["前台窗口的文字"])
    }
}

@Suite struct OverviewBudgetTests {
    /// 一段内容很杂的数据：多个应用、长标题、中英文、很长的行与换行符。
    private func busy() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        let apps = ["Safari", "一个名字特别特别长的应用程序用来测试截断是否生效", "Xcode", "微信", "Terminal"]
        for index in 0..<400 {
            let app = apps[(index / 7) % apps.count]
            let title = "窗口标题 \(index / 5)：" + String(repeating: "很长的标题", count: index % 3 * 6)
            let lines = (0..<10).map { line in
                line == 3
                    ? "A long English line number \(index) with enough words to be cut at the limit of one excerpt line, really"
                    : "第 \(index + line) 行，制表符\t与一些内容 \(String(repeating: "字", count: line * 9))"
            }
            _ = try await store.write(shot(Double(index) * 9, lines.joined(separator: "\n"), app: app, title: title))
        }
        return store
    }

    @Test func renderedTextNeverExceedsTheBudget() async throws {
        let store = try await busy()
        let budgets: [OverviewBudget] = [
            .characters(0), .characters(800), .characters(1500), .characters(6000), .characters(40_000),
            .tokens(1), .tokens(400), .tokens(1000), .tokens(4000), .tokens(20_000),
        ]
        for budget in budgets {
            for range in [600.0, 3600.0] {
                let result = try await overview(store, range, budget: budget)
                let text = result.rendered(timeZone: utc)
                #expect(budget.cost(of: text) <= budget.limit, "\(budget) over \(range)s")
                #expect(!result.segments.isEmpty, "\(budget) over \(range)s")
                #expect(text.split(separator: "\n").allSatisfy { $0.unicodeScalars.count < 700 })
            }
        }
        #expect(OverviewBudget.characters(0).limit == OverviewBudget.minimumCharacters)
        #expect(OverviewBudget.tokens(1).limit == OverviewBudget.minimumTokens)
    }

    /// 公开的预算有下限；即使绕过下限给一个放不下任何段的预算，也只是不给出段，不会超出。
    @Test func impossiblySmallBudgetDropsSegmentsInsteadOfOverflowing() async throws {
        let store = try await busy()
        let budget = OverviewBudget(limit: 260, unit: .characters)
        let result = try await store.perceptionOverview(from: at(0), to: at(3600), budget: budget, as: .owner, parameters: OverviewParameters()).overview
        #expect(result.segments.isEmpty)
        #expect(budget.cost(of: result.rendered(timeZone: utc)) <= 260)
        #expect(result.statistics.captureCount == 400)
    }

    /// 预算小的时候段合并得更粗，但时间一秒都不少，新增内容的总数也不变。
    @Test func smallerBudgetsMergeSegmentsButKeepTheTime() async throws {
        let store = try await busy()
        let large = try await overview(store, 3600, budget: .tokens(8000))
        let small = try await overview(store, 3600, budget: .tokens(600))
        #expect(small.segments.count < large.segments.count)
        #expect(small.statistics.excerptCount < large.statistics.excerptCount)
        for result in [large, small] {
            #expect(result.segments.first?.start == at(0))
            #expect(result.segments.last?.end == at(3591))
            #expect(result.segments.reduce(0) { $0 + $1.captureCount } == 400)
            #expect(result.segments.reduce(0) { $0 + $1.newBlockCount } == result.statistics.newBlockCount)
            #expect(zip(result.segments, result.segments.dropFirst()).allSatisfy { $0.end == $1.start })
        }
        #expect(small.statistics.activeSeconds == large.statistics.activeSeconds)
        #expect(small.statistics.newBlockCount == large.statistics.newBlockCount)
        #expect(small.statistics.contentSegmentCount == large.statistics.contentSegmentCount)
    }

    /// 一个很长的段不能吃掉全部预算：每个有新内容的段至少有一行摘录。
    @Test func everySegmentWithNewContentGetsAnExcerpt() async throws {
        let store = try AmaiDatabase.inMemory()
        for index in 0..<200 {
            _ = try await store.write(shot(Double(index) * 10, page("长文第 \(index) 屏", lines: 20), app: "预览", title: "长文.pdf"))
        }
        try await hold(store, from: 2000, count: 12, page("短暂的查询"), app: "词典", title: "查词")
        try await hold(store, from: 2120, count: 12, page("回复消息"), app: "微信", title: "微信")
        let result = try await overview(store, 2400, budget: .tokens(500))
        #expect(result.segments.map(\.kind) == [.activity, .activity, .activity, .gap])
        #expect(result.segments.prefix(3).allSatisfy { !$0.excerpts.isEmpty })
        #expect(result.segments[0].excerpts.count > 3)
        #expect(result.segments.contains { $0.excerpts.contains { $0.text.hasPrefix("短暂的查询") } })
        #expect(result.segments.contains { $0.excerpts.contains { $0.text.hasPrefix("回复消息") } })
    }

    @Test func sameDataAndParametersGiveTheSameOutput() async throws {
        var texts: [String] = []
        for _ in 0..<2 {
            // 两个各自新建的数据库：结果不依赖进程里某个对象的状态。
            let store = try await busy()
            let first = try await overview(store, 3600, budget: .tokens(1500))
            let second = try await overview(store, 3600, budget: .tokens(1500))
            #expect(first == second)
            texts.append(first.rendered(timeZone: utc))
        }
        #expect(texts[0] == texts[1])
    }

    /// 时间的写法定宽：换一个时区渲染，长度不变，仍在预算之内。
    @Test func renderingInAnotherTimeZoneCostsTheSame() async throws {
        let store = try await busy()
        let budget = OverviewBudget.tokens(1000)
        let result = try await overview(store, 3600, budget: budget)
        let tokyo = result.rendered(timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        let kolkata = result.rendered(timeZone: TimeZone(identifier: "Asia/Kolkata")!)
        #expect(budget.cost(of: tokyo) == budget.cost(of: result.rendered(timeZone: utc)))
        #expect(budget.cost(of: kolkata) == budget.cost(of: tokyo))
        // base 是 2026-10-19 03:00 UTC。
        #expect(tokyo.hasPrefix("感知概览 2026-10-19 12:00 – 2026-10-19 13:00（UTC+09:00）\n"))
        #expect(kolkata.hasPrefix("感知概览 2026-10-19 08:30 – 2026-10-19 09:30（UTC+05:30）\n"))
        #expect(tokyo.contains("\n#1 12:00–"))
    }

    /// 范围超过一天时，时间带上日期。
    @Test func rangesLongerThanADayShowDates() async throws {
        let store = try AmaiDatabase.inMemory()
        try await hold(store, from: 0, count: 6, page("第一天"))
        try await hold(store, from: 100_000, count: 6, page("第二天"))
        let text = try await overview(store, 180_000).rendered(timeZone: utc)
        #expect(text.contains("#1 10-19 03:00–10-19 03:00 50s Safari「文档」"))
        #expect(text.contains("\n#3 10-20 06:46–"))
    }

    @Test func textFormatIsStable() async throws {
        let store = try AmaiDatabase.inMemory()
        // 第二个内容块里带着回车换行：写出来仍然只占一行。
        _ = try await store.write(shot(0, "第一行内容\n第二行\r\n带换行", app: "Safari", title: "文档"))
        _ = try await store.write(shot(30, "第一行内容\n第三行内容", app: "Safari", title: "文档"))
        let result = try await overview(store, 60)
        #expect(result.rendered(timeZone: utc) == [
            "感知概览 2026-10-19 03:00 – 2026-10-19 03:01（UTC+00:00）",
            "采集 2 次｜活动 30s｜空闲 0s｜隐私跳过 0s｜无采集 0s",
            "应用（活动时长）：Safari 30s",
            "切分 1 段，合并为 1 段｜新增内容块 3，摘录 3",
            "#1 03:00–03:00 30s Safari「文档」｜采集 2｜新增 3",
            "  观测 o:o-0",
            "  03:00 b:1 第一行内容",
            "  03:00 b:2 第二行  带换行",
            "  03:00 b:3 第三行内容",
            "",
        ].joined(separator: "\n"))
    }

    /// 读取时算的开销与实际写出来的那一行一致。
    @Test func measuredCostMatchesTheClippedLine() {
        let samples = [
            "", "短", "exactly sixteen!", String(repeating: "长", count: 64), String(repeating: "长", count: 65),
            "mixed 中英文 with\nnewline and\ttab " + String(repeating: "x", count: 80), "emoji 👩‍👩‍👧 family and more text to pass the limit …………………………………………………………",
        ]
        for budget in [OverviewBudget.characters(1000), .tokens(1000)] {
            for sample in samples {
                let clipped = OverviewText.clipped(sample, 64)
                #expect(clipped.unicodeScalars.count <= 64)
                #expect(!clipped.contains("\n"))
                let measured = OverviewText.measure(sample, limit: 64, budget: budget)
                #expect(measured.units == budget.units(of: clipped), "\(sample)")
                #expect(measured.scalars == sample.unicodeScalars.count)
            }
        }
        #expect(OverviewBudget.estimatedTokens(in: "") == 0)
        #expect(OverviewBudget.estimatedTokens(in: "中文四字") == 4)
        #expect(OverviewBudget.estimatedTokens(in: "abcdefgh") == 2)
        #expect(OverviewBudget.estimatedTokens(in: "12345678") == 4)
    }
}

/// 概览是一条读取路径：与检索、读取用同一套访问规则，而且切分方式不能泄露看不到的东西。
@Suite struct OverviewAccessTests {
    static let cloud = AccessPrincipal.external("claude")
    static let local = AccessPrincipal.onDevice("gemma")

    private func granted(_ store: AmaiDatabase) async throws {
        try await store.setGrant(principal: Self.cloud, scope: .observation, maxLevel: .personal)
    }

    /// 三段活动接连发生：一段各等级混在一起（0–120 秒）；一段应用与内容可见、标题是 L2（120–240 秒）；
    /// 一段对任何模型都不可见，是 L4 的密码管理器（240–540 秒）。之后五分钟的采集被隐私策略跳过（540–830 秒）。
    private func mixed() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        let text = "公开的发布说明 release notes\n我的项目笔记 project plan\n工资条明细 salary slip\n保险箱口令 vault phrase\n来历不明的一行 unknown line"
        for index in 0..<12 {
            _ = try await store.write(shot(
                Double(index) * 10, text, levels: [.shareable, .personal, .sensitive, .restricted, nil],
                app: "Safari", title: "混合页面"
            ))
        }
        for index in 0..<12 {
            _ = try await store.write(shot(
                120 + Double(index) * 10, "季度计划第一条 roadmap\n体检报告摘要 checkup", levels: [.personal, .sensitive],
                app: "备忘录", title: "体检与计划", titleLevel: .sensitive
            ))
        }
        for index in 0..<30 {
            _ = try await store.write(shot(
                240 + Double(index) * 10, "银行卡主密码 master key", levels: [.cloudProhibited],
                app: "密码管理器", title: "保险库", appLevel: .cloudProhibited, titleLevel: .cloudProhibited
            ))
        }
        for index in 0..<30 { _ = try await store.write(shot(540 + Double(index) * 10, skip: "excludedApp")) }
        return store
    }

    @Test func externalPrincipalWithoutGrantIsDenied() async throws {
        let store = try await mixed()
        await #expect(throws: StoreError.accessDenied(principal: "external:claude", scope: "observation")) {
            _ = try await store.perceptionOverview(from: at(0), to: at(1000), budget: .tokens(1000), as: Self.cloud)
        }
        // 只有别的范围的授权也不行。
        try await store.setGrant(principal: Self.cloud, scope: .memory("work"), maxLevel: .personal)
        await #expect(throws: StoreError.self) {
            _ = try await store.perceptionOverview(from: at(0), to: at(1000), budget: .tokens(1000), as: Self.cloud)
        }
    }

    @Test func ownerSeesEverything() async throws {
        let result = try await overview(try await mixed(), 1000)
        #expect(result.segments.map(\.kind) == [.activity, .activity, .activity, .skipped, .gap])
        #expect(!result.isFiltered)
        let all = everything(result)
        for expected in ["release notes", "salary slip", "vault phrase", "unknown line", "checkup", "master key",
                         "混合页面", "体检与计划", "密码管理器", "保险库", "excludedApp"] {
            #expect(all.contains(expected), "\(expected)")
        }
        #expect(result.statistics.captureCount == 84)
    }

    /// Amai 自己的引擎（本机，或用户选定的云端模型）：读得到 L0–L3 与尚未分类的内容，读不到 L4；被跳过的时段看得到（只有原因）。
    @Test(arguments: [AccessPrincipal.onDevice("gemma"), .cloudEngine("claude")])
    func enginesSeeEverythingButCloudProhibited(principal: AccessPrincipal) async throws {
        let store = try await mixed()
        if case .cloudEngine = principal {
            // 云端引擎要先由用户选定。
            await #expect(throws: StoreError.self) { _ = try await overview(store, 1000, as: principal) }
            try await store.authorizeCloudEngine("claude")
        }
        let result = try await overview(store, 1000, as: principal)
        #expect(result.isFiltered)
        let all = everything(result)
        for expected in ["release notes", "salary slip", "vault phrase", "unknown line", "checkup", "混合页面", "体检与计划", "excludedApp"] {
            #expect(all.contains(expected), "\(expected)")
        }
        for hidden in ["master key", "银行卡", "密码管理器", "保险库"] {
            #expect(!all.contains(hidden), "\(hidden) leaked")
        }
        // 密码管理器那五分钟没有任何可见的东西：落在空档里，写成"无可见数据"。
        #expect(result.segments.map(\.kind) == [.activity, .activity, .gap, .skipped, .gap])
        #expect(result.segments[2].start == at(230))
        #expect(result.segments[2].end == at(540))
        #expect(result.segments[3].skipReasons == ["excludedApp"])
        #expect(result.statistics.captureCount == 54)
        #expect(all.contains("无可见数据"))
        #expect(!all.contains("无采集"))
    }

    /// 授权到 L1 的外部主体：L2、L3、未分类的块，被隐藏的标题与应用，被跳过的时段，都不出现在任何字段里。
    @Test func externalPrincipalSeesOnlyWhatItMayRead() async throws {
        let store = try await mixed()
        try await granted(store)
        for budget in [OverviewBudget.tokens(400), .tokens(4000), .characters(800)] {
            let result = try await overview(store, 1000, budget: budget, as: Self.cloud)
            #expect(result.isFiltered)
            let all = everything(result)
            for hidden in ["salary", "工资条", "vault", "保险箱", "unknown", "来历不明", "checkup", "体检", "master key", "银行卡",
                           "密码管理器", "保险库", "excludedApp", "隐私跳过"] {
                #expect(!all.contains(hidden), "\(hidden) leaked with \(budget)")
            }
            #expect(result.segments.map(\.kind) == [.activity, .activity, .gap])
            #expect(result.segments[0].excerpts.map(\.text) == ["公开的发布说明 release notes", "我的项目笔记 project plan"])
            #expect(result.segments[0].newBlockCount == 2)
            #expect(result.segments[0].contexts.map(\.windowTitle) == ["混合页面"])
            // 标题是 L2：应用可见，标题不给。
            #expect(result.segments[1].contexts.map(\.appName) == ["备忘录"])
            #expect(result.segments[1].contexts.map(\.windowTitle) == [nil])
            #expect(result.segments[1].excerpts.map(\.text) == ["季度计划第一条 roadmap"])
            // 密码管理器与被跳过的时段合在一个空档里，与"没有采集"不可区分。
            #expect(result.segments[2].start == at(230))
            #expect(result.segments[2].end == at(1000))
            #expect(result.segments[2].captureCount == 0)
            #expect(result.statistics.captureCount == 24)
            #expect(result.statistics.skippedSeconds == 0)
            #expect(result.statistics.apps.map(\.appName) == ["Safari", "备忘录"])
        }
    }

    /// 概览给出的每个标识，同一个主体都能用读取接口取到，取到的内容里有那一行摘录。
    @Test func identifiersInTheOverviewAreReadableByTheSamePrincipal() async throws {
        let store = try await mixed()
        try await granted(store)
        for principal in [AccessPrincipal.owner, Self.local, Self.cloud] {
            let result = try await overview(store, 1000, as: principal)
            #expect(!result.segments.flatMap(\.excerpts).isEmpty)
            for segment in result.segments {
                for id in segment.observationIds {
                    #expect(try await store.observation(id: id, as: principal) != nil)
                }
                for excerpt in segment.excerpts {
                    let detail = try #require(try await store.observation(id: excerpt.observationId, as: principal))
                    #expect(detail.blocks.contains { $0.id == excerpt.blockId && $0.text == excerpt.text })
                    #expect(detail.wallTime == excerpt.time)
                }
            }
        }
    }

    // 以下三个测试是同一种做法：两份数据只在访问主体**看不到**的地方不同，它得到的概览必须相同
    //（内容块标识除外：标识随数据库里别的数据的多少变化，现有的读取接口也是如此）。

    /// 被隐藏的标题来回变：不能在输出里留下任何痕迹——不切段、不计切换、不多出"窗口"。
    @Test func hiddenTitleChangesLeaveNoTrace() async throws {
        func build(titles: [String]) async throws -> AmaiDatabase {
            let store = try AmaiDatabase.inMemory()
            for index in 0..<60 {
                let text = page("公开文档第 \(index / 20) 部分")
                _ = try await store.write(shot(
                    Double(index) * 10, text, app: "Safari", title: titles[(index / 3) % titles.count], titleLevel: .sensitive
                ))
            }
            try await granted(store)
            return store
        }
        let steady = try await build(titles: ["工资单"])
        let changing = try await build(titles: ["工资单", "体检报告", "离职协议", "贷款合同"])
        let a = try await overview(steady, 600, as: Self.cloud)
        let b = try await overview(changing, 600, as: Self.cloud)
        #expect(shape(a) == shape(b))
        #expect(withoutBlockIds(a.rendered(timeZone: utc)) == withoutBlockIds(b.rendered(timeZone: utc)))
        #expect(a.segments.count == 3)
        #expect(a.segments.allSatisfy { $0.switchCount == 0 && $0.contextCount == 1 && $0.contexts[0].windowTitle == nil })
        #expect(!everything(b).contains("体检报告"))
        // 对照：用户本人看得到标题的变化。
        let owner = try await overview(changing, 600, as: .owner)
        #expect(owner.statistics.contentSegmentCount == 22)
        #expect(owner.segments.reduce(0) { $0 + $1.switchCount } > 10)
        #expect(Set(owner.segments.flatMap { $0.contexts.compactMap(\.windowTitle) }).count >= 3)
        #expect(shape(owner) != shape(try await overview(steady, 600, as: .owner)))
    }

    /// 看不到的内容块整屏更替，而看得到的那几行没变：不切段，新增内容数也不变。
    @Test func hiddenContentChangesLeaveNoTrace() async throws {
        func build(changing: Bool) async throws -> AmaiDatabase {
            let store = try AmaiDatabase.inMemory()
            for index in 0..<40 {
                let visible = (1...4).map { "看板上公开的第 \($0) 行指标说明" }
                let hidden = (1...20).map { "客户 \(changing ? index / 2 : 0) 的第 \($0) 笔交易明细与金额" }
                _ = try await store.write(shot(
                    Double(index) * 10, (visible + hidden).joined(separator: "\n"),
                    levels: visible.map { _ in .personal } + hidden.map { _ in .sensitive }, app: "Numbers", title: "看板"
                ))
            }
            try await granted(store)
            return store
        }
        let steady = try await build(changing: false)
        let changing = try await build(changing: true)
        let a = try await overview(steady, 400, as: Self.cloud)
        let b = try await overview(changing, 400, as: Self.cloud)
        #expect(shape(a) == shape(b))
        #expect(withoutBlockIds(a.rendered(timeZone: utc)) == withoutBlockIds(b.rendered(timeZone: utc)))
        #expect(a.segments.count == 1)
        #expect(a.statistics.newBlockCount == 4)
        #expect(a.statistics.contentSegmentCount == 1)
        // 对照：用户本人眼里内容每二十秒整屏更替一次，会被切开。
        #expect(try await overview(changing, 400, as: .owner).statistics.contentSegmentCount == 20)
        #expect(try await overview(steady, 400, as: .owner).statistics.contentSegmentCount == 1)
    }

    /// 完全不可见的活动与被跳过的时段：与"那些采集根本不存在"得到同样的概览。
    @Test func invisibleCapturesAreIndistinguishableFromNoCaptures() async throws {
        func build(withHidden: Bool) async throws -> AmaiDatabase {
            let store = try AmaiDatabase.inMemory()
            try await hold(store, from: 0, count: 20, page("上午的公开文档"))
            if withHidden {
                // 未分类的应用里未分类的内容，再加一段被跳过的采集。
                for index in 0..<30 {
                    _ = try await store.write(shot(
                        200 + Double(index) * 10, page("未分类应用里的内容"), levels: Array(repeating: nil, count: 12),
                        app: "某个应用", title: "某个窗口", appLevel: nil, titleLevel: nil
                    ))
                }
                for index in 0..<10 { _ = try await store.write(shot(500 + Double(index) * 10, skip: "userPaused")) }
            }
            try await hold(store, from: 600, count: 20, page("下午的公开文档"))
            try await granted(store)
            return store
        }
        let hidden = try await build(withHidden: true)
        let absent = try await build(withHidden: false)
        let a = try await overview(hidden, 800, as: Self.cloud)
        let b = try await overview(absent, 800, as: Self.cloud)
        #expect(shape(a) == shape(b))
        #expect(withoutBlockIds(a.rendered(timeZone: utc)) == withoutBlockIds(b.rendered(timeZone: utc)))
        #expect(a.segments.map(\.kind) == [.activity, .gap, .activity])
        #expect(a.statistics.captureCount == 40)
        #expect(a.rendered(timeZone: utc).contains("#2 03:03–03:10 7m 无可见数据\n"))
        // 对照：本机主体读得到未分类的内容与跳过的原因。
        let local = try await overview(hidden, 800, as: Self.local)
        #expect(local.segments.map(\.kind) == [.activity, .activity, .skipped, .activity])
        #expect(local.statistics.captureCount == 80)
    }
}
