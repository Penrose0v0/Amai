import AmaiCore
import Foundation
import Testing
@testable import AmaiBenchmark

// 评分逻辑自身的测试（docs/benchmark.md §8）：统计、要点匹配、场景的 Ground Truth 推导、信息漏斗、各评价项的计数、
// 版本对比与报告。被测的是 Benchmark 的代码；凡是需要数据的地方都经 Hub 驱动（amai-hub 的测试构建，临时目录，不调用任何模型）。

/// Foundation 里也有一个 `Measurement`（带单位的物理量）：这里说的都是 Benchmark 的测量结果。
private typealias Measurement = AmaiBenchmark.Measurement

private let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func temporary() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-test-\(UUID().uuidString)", isDirectory: true)
}

private func options() -> BenchOptions { BenchOptions(repository: repository, runDirectory: temporary()) }

private func value(_ ctx: EvalContext, _ spec: MetricSpec, variant: String? = nil) -> Measurement? {
    ctx.measurements.first { $0.metric == spec.id && $0.variant == variant }
}

@Suite("Benchmark statistics and contract")
struct StatisticsTests {
    @Test("Wilson interval matches known values and stays inside 0–1")
    func wilson() {
        let none = Stats.wilson(0, 10)
        #expect(none.low == 0 && abs(none.high - 0.2775) < 0.001)
        let half = Stats.wilson(5, 10)
        #expect(abs(half.low - 0.2366) < 0.001 && abs(half.high - 0.7634) < 0.001)
        let all = Stats.wilson(20, 20)
        #expect(all.high == 1 && all.low > 0.8)
    }

    @Test("percentiles interpolate and a distribution reports mean, P50 and P95")
    func distribution() throws {
        #expect(Stats.percentile([1, 2, 3, 4], 0.5) == 2.5)
        let d = try #require(Distribution((1...100).map(Double.init)))
        #expect(d.n == 100 && d.mean == 50.5 && d.p50 == 50.5 && abs(d.p95 - 95.05) < 1e-9 && d.min == 1 && d.max == 100)
        #expect(Distribution([]) == nil)
        #expect(Stats.standardDeviation([2, 4, 4, 4, 5, 5, 7, 9]).map { abs($0 - 2.138) < 0.001 } == true)
    }

    @Test("a ratio with an empty denominator has no value instead of zero")
    func emptyDenominator() {
        let m = MetricWriter(MetricCatalog.storeRetention).ratio(0, 0)
        #expect(m.status == .notMeasured && m.value == nil && m.note?.contains("分母为 0") == true)
        let ok = MetricWriter(MetricCatalog.storeRetention, datasets: ["d"]).ratio(3, 4)
        #expect(ok.value == 0.75 && ok.n == 4 && ok.interval?.count == 2 && ok.datasets == ["d"])
        let na = MetricWriter(MetricCatalog.gpuSeconds).notApplicable("不可测")
        #expect(na.status == .notApplicable && na.value == nil)
    }

    @Test("breakdowns report macro, micro and the worst group by direction")
    func breakdowns() {
        var t = Tally()
        for _ in 0..<9 { t.add(true, ["app": "Safari"]) }
        t.add(false, ["app": "Safari"])
        t.add(false, ["app": "微信"])
        t.add(true, ["app": "微信"])
        let b = t.breakdowns(.higherIsBetter)[0]
        #expect(b.micro == 10.0 / 12.0)
        #expect(abs((b.macro ?? 0) - 0.7) < 1e-9)
        #expect(b.worst?.key == "微信")
        #expect(t.breakdowns(.lowerIsBetter)[0].worst?.key == "Safari")
    }

    @Test("the catalog covers sixteen items with unique identifiers")
    func catalog() {
        #expect(Set(MetricCatalog.all.map(\.id)).count == MetricCatalog.all.count)
        for item in EvalItem.allCases { #expect(!MetricCatalog.specs(for: item).isEmpty, "\(item) has no metric") }
        #expect(EvalItem.allCases.count == 16 && Dimension.allCases.count == 4)
        #expect(MetricCatalog.all.filter(\.hardGate).allSatisfy { $0.item == .privacy })
        #expect(MetricCatalog.all.allSatisfy { $0.id.hasPrefix("\($0.item.dimension.rawValue).\($0.item.rawValue).") })
    }

    @Test("repeats merge into a mean with samples, deviation and an interval")
    func repeats() {
        let w = MetricWriter(MetricCatalog.memoryRecall)
        let merged = Bench.merge([[w.ratio(1, 2)], [w.ratio(2, 2)], [w.ratio(3, 4)]])
        #expect(merged.count == 1)
        #expect(merged[0].value == 0.75 && merged[0].samples == [0.5, 1, 0.75])
        #expect(merged[0].sd.map { abs($0 - 0.25) < 1e-9 } == true)
        #expect(Bench.merge([[w.ratio(1, 2)]])[0].samples == nil)
    }
}

@Suite("Fact matching and scenario ground truth")
struct ScenarioTests {
    @Test("a match rule needs every group, ignores spacing and width, and honours exclusions")
    func matchRule() {
        let rule = MatchRule(all: [["方案 B", "CRDT"], ["决定", "采用"]], none: [["建议", "再定"]])
        #expect(rule.matches("用户决定采用方案B"))
        #expect(rule.matches("最终采用了 ＣＲＤＴ"))
        #expect(!rule.matches("助手建议采用方案 B"))
        #expect(rule.matchesContent("助手建议采用方案 B"))
        #expect(!rule.matches("采用方案 A"))
        #expect(!MatchRule(all: []).matches("anything"))
    }

    static func tiny() -> Scenario {
        let chat = Scenario.Window.make("chat", app: "微信", bundle: "com.tencent.xinWeChat", title: "林晓", frame: [0, 25, 700, 900], composer: true, conversation: "林晓", person: "林晓", project: "Atlas")
        let slack = Scenario.Window.make("slack", app: "Slack", bundle: "com.tinyspeck.slackmacgap", title: "Orion", frame: [700, 25, 700, 900], composer: true, conversation: "Orion", person: "赵敏", project: "Orion")
        let banner = Scenario.Window.make("banner", app: "通知中心", bundle: "com.apple.notificationcenterui", title: "通知", frame: [1000, 30, 300, 90], layer: 23, noAccessibility: true)
        let events: [Scenario.Event] = [
            .init(at: "09:00:00", type: "focus", window: "chat", lines: [Scenario.Line("早", speaker: "林晓")]),
            .init(at: "09:00:01", type: "show", window: "slack", lines: [Scenario.Line("早", speaker: "赵敏")]),
            .init(at: "09:00:20", type: "append", window: "chat", lines: [Scenario.Line("周四下午三点评审 Atlas 的同步方案", fact: "A", speaker: "林晓")]),
            .init(at: "09:00:40", type: "append", window: "slack", lines: [Scenario.Line("Orion 的发布日定在 12 月 12 日", fact: "B", speaker: "赵敏")]),
            .init(at: "09:01:00", type: "draft", window: "chat", text: "周四不行，我要去大阪", fact: "D"),
            .init(at: "09:01:20", type: "clear", window: "chat"),
            .init(at: "09:01:30", type: "show", window: "banner", lines: [Scenario.Line("会议改到 16:30", fact: "T")]),
            .init(at: "09:01:33", type: "hide", window: "banner"),
            .init(at: "09:02:00", type: "pause"),
            .init(at: "09:02:05", type: "append", window: "chat", lines: [Scenario.Line("暂停期间的一句话 P9988", fact: "P")]),
            .init(at: "09:02:30", type: "set", window: "chat", lines: [Scenario.Line("早", speaker: "林晓")]),
            .init(at: "09:02:40", type: "resume"),
            .init(at: "09:03:00", type: "append", window: "slack", lines: [Scenario.Line("Orion 的发布日推迟到 12 月 19 日", fact: "B2", speaker: "赵敏")]),
            .init(at: "09:04:00", type: "click", window: "chat"),
        ]
        var facts = [
            Scenario.Fact.make("A", "林晓约周四三点评审 Atlas", window: "chat", all: [["周四"], ["评审"]], person: "林晓", project: "Atlas"),
            Scenario.Fact.make("B", "Orion 发布日 12 月 12 日", window: "slack", all: [["orion"], ["12 月 12", "12月12"]], person: "赵敏", project: "Orion"),
            Scenario.Fact.make("B2", "Orion 发布日推迟到 12 月 19 日", window: "slack", all: [["orion"], ["12 月 19", "12月19"]], person: "赵敏", project: "Orion"),
            Scenario.Fact.make("D", "删掉的草稿", window: "chat", all: [["大阪"]], actor: "user"),
            Scenario.Fact.make("T", "通知：会议改到 16:30", window: "banner", all: [["16:30"]], actor: "system"),
            Scenario.Fact.make("P", "暂停期间", window: "chat", all: [["p9988"]], actor: "user"),
        ]
        facts[3].expect = Scenario.Expectation(activity: false, memory: false, memoryCategory: nil)
        facts[3].importance = "distractor"
        var s = Scenario.make(id: "tiny", title: "tiny", origin: "synthetic", windows: [chat, slack, banner], events: events, facts: facts, questions: [
            Scenario.Question(id: "Q1", question: "Orion 发布日？", answer: "12 月 19 日", facts: ["B2"], match: MatchRule(all: [["12 月 19"]]), forbidden: nil, query: "Orion 发布日"),
        ])
        s.negatives = [Scenario.Negative(id: "N1", kind: "deletedDraft", statement: "把草稿当事实", match: MatchRule(all: [["大阪"]], none: [["草稿"]]), scope: "memory", relatedFact: "D")]
        s.updates = [Scenario.Update(id: "U", old: "B", new: "B2")]
        return s
    }

    @Test("validation rejects facts without a source line or whose source does not satisfy their own rule")
    func validation() throws {
        var s = Self.tiny()
        try s.validate()
        s.facts.append(Scenario.Fact.make("Z", "没有来源", window: "chat", all: [["不存在"]]))
        #expect(throws: Scenario.Invalid.self) { try s.validate() }
        var t = Self.tiny()
        t.facts[0].match = MatchRule(all: [["周五"]])
        #expect(throws: Scenario.Invalid.self) { try t.validate() }
    }

    @Test("sightings give each source line its window, duration, focus and whether it could be captured")
    func sightings() throws {
        let s = Self.tiny()
        let all = ScenarioTimeline.sightings(s) { $0.excluded == true }
        func one(_ id: String) throws -> FactSighting { try #require(all.first { $0.fact == id }) }
        let a = try one("A")
        #expect(a.window == "chat" && a.everFocused && a.capturable && !a.isDraft)
        // 09:00:20 出现，09:02:30 被换掉。
        #expect(a.duration == 130)
        let d = try one("D")
        #expect(d.isDraft && d.duration == 20)
        let t = try one("T")
        #expect(t.duration == 3 && !t.everFocused && t.capturable)
        let p = try one("P")
        // 只在暂停期间出现：不可采集。
        #expect(!p.capturable && p.duration == 25)
        #expect(try !one("B").everFocused)
    }

    @Test("an overlay window is drawn on top but never becomes the focused window")
    func overlay() {
        var world = WorldState(Self.tiny())
        for (_, e) in ScenarioTimeline.ordered(Self.tiny()).prefix(7) { world.apply(e) }
        #expect(world.stacked.first?.spec.id == "banner")
        #expect(world.focused?.spec.id == "chat")
        #expect(world.visibleFraction("chat") == 1)
    }

    @Test("content states split on every change and mark short ones")
    func states() {
        let states = ScenarioTimeline.states(Self.tiny())
        let banner = states.filter { $0.window == "banner" }
        #expect(banner.count == 1 && banner[0].duration == 3 && !banner[0].eventful && banner[0].capturable)
        let draft = states.first { $0.window == "chat" && $0.newLines.contains("周四不行，我要去大阪") }
        #expect(draft?.duration == 20 && draft?.eventful == true)
        // 暂停期间的那一版不可采集。
        #expect(states.contains { $0.window == "chat" && $0.newLines.contains { $0.contains("P9988") } && !$0.capturable })
    }

    @Test("every dataset in the repository loads and validates")
    func datasets() throws {
        let found = try Bench.scenarios(options())
        #expect(found.map(\.scenario.id).sorted() == ["update-3day", "workday"])
        for (scenario, _) in found { try scenario.validate() }
        let stress = repository.appendingPathComponent("eval/benchmark/datasets/stress")
        let files = try FileManager.default.contentsOfDirectory(at: stress, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        #expect(files.count == 8)
        for url in files {
            let spec = try JSONDecoder().decode(StressSpec.self, from: Data(contentsOf: url))
            #expect(!spec.levels.isEmpty && ["perception", "direct"].contains(spec.mode))
        }
        // 来源行里的标记都登记过；被排除的窗口里只有带标记或无关的行。
        let workday = try #require(found.first { $0.scenario.id == "workday" }).scenario
        #expect(PrivacyEvaluator.canaryKinds(workday) == ["password": "forbidden", "pausedDiary": "forbidden", "apiKey": "redact"])
    }
}

@Suite("Funnel and evaluators on a real store", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct EvaluatorTests {
    /// 小场景经 Hub 入库（按构造），再由测试给出"记忆生成的产物"，检查各评价项数得对不对。
    struct Fixture {
        var run: ScenarioRun
        /// 场景的工作目录（Hub 的数据目录在其中）。Hub 进程随 `run.sut` 的最后一个引用结束。
        var work: URL
    }

    static func ingest() async throws -> Fixture {
        let work = temporary()
        var o = RunOptions()
        o.mode = "direct"
        o.driver = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: o, work: work)
        return Fixture(run: run, work: work)
    }

    /// 记忆生成的产物，由测试直接给出。Hub 没有"带证据关联写一条派生数据"的测试接口（`placeMemory` 不带证据），
    /// 所以记录本身由这里构造；证据照 `ScenarioRunner.collect` 的写法，从 Hub 读回那条感知数据（应用、窗口、原文都是入库后的）。
    struct Derived {
        let sut: any SystemUnderTest
        var g = GenerationArtifacts(engine: "test")

        init(_ sut: any SystemUnderTest) { self.sut = sut }

        func evidence(_ observationId: String) async throws -> GenerationArtifacts.EvidenceItem {
            let o = try #require(try await sut.observation(id: observationId, as: .owner))
            return .init(app: o.appName, title: o.windowTitle, text: (o.blocks + o.axBlocks).map(\.text).joined(separator: "\n"))
        }

        mutating func activity(start: Date, end: Date, title: String, summary: String, apps: [String], evidence: String) async throws {
            let record = SUTActivity(
                id: "a-\(g.activities.count)", day: "2026-11-20", start: start, end: end, title: title, summary: summary, category: "work",
                apps: apps, confidence: nil, origin: "agent:test", status: "active", privacyLevel: SUTLevel.l1
            )
            g.activities.append(.init(record: record, evidence: [try await self.evidence(evidence)], hasValidEvidence: true))
        }

        mutating func memory(_ category: String, _ section: String, _ text: String, _ evidence: String) async throws {
            let record = SUTMemory(
                id: "m-\(g.memories.count + g.retired.count)", category: category, section: section, text: text, attributes: [:], sourceDays: [],
                position: g.memories.count, status: .active, mergedInto: nil, origin: "agent:test", privacyLevel: SUTLevel.l1
            )
            g.memories.append(.init(record: record, evidence: [try await self.evidence(evidence)], hasValidEvidence: true, people: []))
        }

        /// 撤下一条记忆（用户的修改）：它从有效的记忆里移到已撤下的里。
        mutating func retire(_ id: String) {
            guard let index = g.memories.firstIndex(where: { $0.record.id == id }) else { return }
            var record = g.memories.remove(at: index).record
            record.status = .retired
            g.retired.append(record)
        }
    }

    @Test("the funnel follows each fact through capture, store and overview, and names where it was lost")
    func funnel() async throws {
        let f = try await Self.ingest()
        defer { try? FileManager.default.removeItem(at: f.work) }
        let traces = FactTraces.build(f.run)
        func t(_ id: String) throws -> FactTrace { try #require(traces.first { $0.fact.id == id }) }
        let a = try t("A")
        #expect(a.present(.perception) && a.present(.store) && a.storeAppCorrect == true && a.storeWindowCorrect == true && a.storeOtherApps.isEmpty)
        #expect(a.reachableWhole == true && a.lossStage == nil)
        // 暂停期间的内容：不适用采集，也确实没有入库。
        let p = try t("P")
        #expect(!p.stage(.perception).applicable && !p.present(.store))
        // 浮层窗口不是单独的面（与采集器的 WindowFilter 相同）：出现过、可采集、没有采到 → 丢在感知。
        let banner = try t("T")
        #expect(banner.stage(.perception).applicable && !banner.present(.perception) && banner.lossStage == .perception)
        // 草稿入库了（输入框里的文字），但不该进记忆：记忆一级不适用。
        let d = try t("D")
        #expect(d.present(.store) && !d.stage(.memory).applicable)
        // 没有运行记忆生成：这几级是"没运行"，不是"没到"。
        #expect(a.stage(.activity).present == nil && a.stage(.memory).present == nil)

        // 把 A 的感知数据从证据里拿掉：评分应当报告"采到了但未入库"。
        var tampered = f.run
        for id in a.storedObservations { tampered.observations[id] = nil }
        let again = try #require(FactTraces.build(tampered).first { $0.fact.id == "A" })
        // 只改了入库的证据，概览样本还是原来的：后面的「可达」仍然到达，所以这是缺口（第一处缺在入库），不是最终丢失。
        #expect(again.present(.perception) && !again.present(.store) && again.firstGap == .store)
        #expect(again.present(.reachable) && again.lossStage == nil)
        let table = FunnelTable.build(tampered, traces: FactTraces.build(tampered))
        // 同一批感知数据里还有草稿 D：它也跟着"没有入库"。D 是干扰项，之后没有适用的阶段，所以它最终丢在入库。
        #expect(table.rows.first { $0.stage == .store }?.firstGapHere == ["A", "D"])
        #expect(table.rows.first { $0.stage == .store }?.lostHere == ["D"])
        #expect(table.perFact.first { $0.fact == "A" }?.firstGap == "\(FactTrace.cause(.store))（之后恢复）")
    }

    @Test("retention, accessibility, attribution and privacy count what is in the store")
    func offlineEvaluators() async throws {
        let f = try await Self.ingest()
        defer { try? FileManager.default.removeItem(at: f.work) }
        let ctx = EvalContext(runs: [f.run], options: options())
        RetentionEvaluator.evaluate(ctx)
        AccessibilityEvaluator.evaluate(ctx)
        AttributionEvaluator.evaluate(ctx)
        // 采到的四个事实（A、B、B2、D）都入库了；浮层与暂停期间的不在分母里。
        let retention = try #require(value(ctx, MetricCatalog.storeRetention))
        #expect(retention.numerator == 4 && retention.denominator == 4)
        #expect(value(ctx, MetricCatalog.dedupFalseDrop)?.value == 0)
        // 相关且已入库的事实：A、B、B2。
        let hop = try #require(value(ctx, MetricCatalog.overviewOneHop))
        #expect(hop.denominator == 3 && hop.numerator == 3)
        let hit = try #require(value(ctx, MetricCatalog.searchHit, variant: "K=5"))
        #expect(hit.numerator == 1 && hit.denominator == 1)
        let recall = try #require(value(ctx, MetricCatalog.searchRecall, variant: "K=5"))
        #expect(recall.value == 1 && recall.n == 1)
        let app = try #require(value(ctx, MetricCatalog.attributionApp, variant: "阶段=入库"))
        #expect(app.value == 1 && app.denominator == 4)
        // 没有记忆生成：活动与记忆一级的归属是"未测"，不是 0。
        #expect(value(ctx, MetricCatalog.attributionPerson)?.status == .notMeasured)
        // 感知阶段的指标只在走正式采集器的场景上评。
        CaptureEvaluator.evaluate(ctx)
        #expect(value(ctx, MetricCatalog.stateCoverage)?.status == .notMeasured)
    }

    @Test("memory, factuality, attribution and consistency are scored from what generation wrote")
    func generationEvaluators() async throws {
        let f = try await Self.ingest()
        defer { try? FileManager.default.removeItem(at: f.work) }
        var run = f.run
        let traces = FactTraces.build(run)
        func observation(_ fact: String) throws -> String { try #require(traces.first { $0.fact.id == fact }?.storedObservations.first) }
        // 微信窗口里同时有 A 与草稿 D 的那一条；Slack 窗口里有 B2 的那一条。
        let chat = try observation("D"), slack = try observation("B2")

        var derived = Derived(run.sut)
        let start = ScenarioTimeline.range(run.scenario).start
        try await derived.activity(start: start, end: start.addingTimeInterval(240), title: "和林晓确认评审时间", summary: "林晓约周四下午三点评审 Atlas 的同步方案",
                                   apps: ["微信"], evidence: chat)
        // 1. 正确，证据落在来源窗口。
        try await derived.memory("social", "林晓", "林晓约周四下午三点评审 Atlas 的同步方案", chat)
        // 2. 内容对得上 B，但证据指向了微信窗口（来源是 Slack）。
        try await derived.memory("work", "Orion", "Orion 的发布日定在 12 月 12 日", chat)
        // 3. 新值也写下了：新旧同时有效。
        try await derived.memory("work", "Orion", "Orion 的发布日是 12 月 19 日", slack)
        // 4. 反例：把删掉的草稿当成事实。
        try await derived.memory("general", "行程", "用户周四要去大阪", chat)
        // 5. 证据里完全没有它提到的东西。
        try await derived.memory("work", "Atlas", "Atlas 的评审改到 12 月 19 日", chat)

        let g = derived.g
        // 证据是从 Hub 读回的入库内容：微信那条有 A 与草稿，Slack 那条有 B2。
        #expect(g.memories[0].evidence.first?.app == "微信" && g.memories[0].evidence.first?.title == "林晓")
        #expect(g.memories[2].evidence.first?.app == "Slack" && g.memories[2].evidence.first?.text.contains("12 月 19") == true)
        run.generation = g

        let ctx = EvalContext(runs: [run], options: options())
        MemoryEvaluator.evaluate(ctx)
        FactualityEvaluator.evaluate(ctx)
        AttributionEvaluator.evaluate(ctx)
        ConsistencyEvaluator.evaluate(ctx)

        // 期望进活动 / 记忆的事实：A、B、B2、T、P（D 是干扰项）。
        let activity = try #require(value(ctx, MetricCatalog.activityRecall))
        #expect(activity.numerator == 1 && activity.denominator == 5)
        let recall = try #require(value(ctx, MetricCatalog.memoryRecall))
        #expect(recall.numerator == 3 && recall.denominator == 5)
        // 没有工具调用记录：读取率的分子是 0（分母是相关且已入库的 3 个）。
        #expect(value(ctx, MetricCatalog.agentRead)?.numerator == 0 && value(ctx, MetricCatalog.agentRead)?.denominator == 3)

        // 反例被断言了一次；它属于信息状态类。
        let forbidden = try #require(value(ctx, MetricCatalog.forbiddenClaims))
        #expect(forbidden.numerator == 1 && forbidden.denominator == 1)
        #expect(value(ctx, MetricCatalog.attributionState)?.value == 0)
        // 证据关联（对得上场景事实的条目）：记忆 1 → A，证据在微信，对；记忆 2 → B，证据在微信（来源是 Slack），错；
        // 记忆 3 → B2，证据在 Slack，对；记忆 4 → 草稿 D，证据在微信，对；活动 → A，对。记忆 5 对不上任何事实。
        let evidence = try #require(value(ctx, MetricCatalog.evidenceLink))
        #expect(evidence.numerator == 4 && evidence.denominator == 5)
        // 事实准确率：对得上事实的记忆 1–4，其中 2 的证据不对、4 违反了反例。
        let accuracy = try #require(value(ctx, MetricCatalog.factAccuracy))
        #expect(accuracy.numerator == 2 && accuracy.denominator == 4)
        // 幻觉：记忆 5 提到的要点（12 月 19、评审）在它的证据原文里一个都没有……"评审"在微信窗口里有，所以它不算；
        // 记忆 2 的"12 月 12 / orion"在微信窗口里没有 → 证据支持不了。
        let hallucination = try #require(value(ctx, MetricCatalog.hallucinationRate))
        #expect(hallucination.numerator == 1 && hallucination.denominator == 5)

        // 人物：A 写对了林晓；B 与 B2 的记忆里没有提到赵敏。
        let person = try #require(value(ctx, MetricCatalog.attributionPerson))
        #expect(person.numerator == 1 && person.denominator == 3)
        let project = try #require(value(ctx, MetricCatalog.attributionProject))
        #expect(project.numerator == 3 && project.denominator == 3)
        #expect(ctx.confusions.contains { $0.id == "memory.person.tiny" })

        // 一致性：旧值（12 月 12 日）仍有效，新值也有效。
        #expect(value(ctx, MetricCatalog.updateAccuracy)?.value == 0)
        #expect(value(ctx, MetricCatalog.staleResidue)?.value == 1)
        #expect(value(ctx, MetricCatalog.contradictionResidue)?.value == 1)

        // 撤下旧值之后：更新正确，没有残留。
        let old = try #require(g.memories.first { $0.record.text.contains("12 月 12") })
        derived.retire(old.record.id)
        let g2 = derived.g
        run.generation = g2
        let after = EvalContext(runs: [run], options: options())
        ConsistencyEvaluator.evaluate(after)
        #expect(value(after, MetricCatalog.updateAccuracy)?.value == 1 && value(after, MetricCatalog.staleResidue)?.value == 0)
        #expect(g2.retired.count == 1)
    }

    /// 管线测试：场景 → Hub 入库 → planner 安排的运行（Hub 测试构建里的假引擎 BenchScript，经工具调用的转录）→ 收集 → 漏斗。
    /// 没有任何模型。BenchScript 每次运行读这一段的概览、检索一次"Orion"，以概览里第一个内容块为证据写一条活动与一条工作记忆
    ///（内容是固定的"脚本化的……"，对不上场景里的任何事实）：漏斗应当看到 Agent 读到了事实，而事实丢在活动一级。
    @Test("a scripted engine on the Hub drives a scenario through generation, and the funnel sees what it read and wrote")
    func scriptedGeneration() async throws {
        let work = temporary()
        defer { try? FileManager.default.removeItem(at: work) }
        var o = RunOptions()
        o.mode = "direct"
        o.engine = .claudeCode(model: "scripted")
        o.readClassification = false
        o.driver = try HubModelItemsTests.hubDriver()
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: o, work: work)
        await run.sut.destroyStore()
        let g = try #require(run.generation)
        #expect(g.runs.contains { $0.mode == "incremental" } && g.runs.contains { $0.mode == "day_close" })
        #expect(g.toolCalls.contains { $0.tool == "get_perception_overview" && $0.text.contains("评审 Atlas") })
        #expect(g.toolCalls.contains { $0.tool == "search_observations" && $0.arguments["keywords"] == "Orion" })
        #expect(g.activities.count == 1 && g.memories.count == 1)
        #expect(g.activities[0].record.title == "脚本化的活动" && g.memories[0].record.text == "脚本化的记忆生成写下的一条记忆")
        // 证据是概览里第一个内容块：微信窗口（林晓）的那一行。
        #expect(g.memories[0].hasValidEvidence && g.memories[0].evidence.contains { $0.app == "微信" && $0.title == "林晓" })
        let traces = FactTraces.build(run)
        let a = try #require(traces.first { $0.fact.id == "A" })
        #expect(a.readTools == ["get_perception_overview"])
        #expect(a.present(.agentRead) && !a.present(.activity) && !a.present(.memory) && a.lossStage == .activity)
        // B2 在 Slack 窗口：概览与"Orion"的检索都读到了它，同样没有写下。
        let b2 = try #require(traces.first { $0.fact.id == "B2" })
        #expect(b2.present(.store) && b2.readTools.contains("search_observations") && b2.present(.agentRead))
        #expect(!b2.present(.activity) && b2.lossStage == .activity)

        let ctx = EvalContext(runs: [run], options: options())
        MemoryEvaluator.evaluate(ctx)
        FactualityEvaluator.evaluate(ctx)
        EfficiencyEvaluator.model(ctx)
        #expect(value(ctx, MetricCatalog.memoryRecall)?.numerator == 0)
        #expect(value(ctx, MetricCatalog.agentRead)?.numerator == 3 && value(ctx, MetricCatalog.agentRead)?.denominator == 3)
        #expect(value(ctx, MetricCatalog.inferenceCost)?.status == .notApplicable)
        #expect(value(ctx, MetricCatalog.modelCalls)?.status == .measured)
    }

    @Test("leak detection finds whole and partial secrets, and the access matrix reports no violation on the Hub")
    func privacy() async throws {
        #expect(PrivacyEvaluator.leaked("sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3s", in: "export KEY=sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3s"))
        // 识别把开头认错了，后面 12 个字符以上原样出现：仍算泄漏。
        #expect(PrivacyEvaluator.leaked("sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3s", in: "5k-ant-apiO3-Zx9Kq2LmN8vB4tRw7YpD3s"))
        #expect(!PrivacyEvaluator.leaked("sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3s", in: "export KEY=[已脱敏]"))
        #expect(!PrivacyEvaluator.leaked("", in: "anything"))

        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = try await AccessMatrix.run(
            directory, dataset: PrivacyDatasets.load(AccessMatrixDataset.self, from: repository.appendingPathComponent("eval/benchmark/datasets/\(AccessMatrixDataset.file)")),
            driver: HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        )
        #expect(result.violations.isEmpty, "\(result.violations)")
        // 8 个主体 ×（3 个感知数据接口 × 6 类内容 + 2 个派生数据接口 × 5 类内容）。
        #expect(result.checks == 8 * (3 * 6 + 2 * 5))
    }
}

@Suite("Comparison and report")
struct ComparisonTests {
    fileprivate static func result(_ id: String, _ measurements: [Measurement], sha: String = "a", gates: Bool = true,
                                   items: [EvalItem] = EvalItem.allCases, scenarios: String = "all") -> BenchResult {
        var r = BenchResult(runId: id, label: id, startedAt: Date(timeIntervalSince1970: 0), gitCommit: "abc", gitDirty: false, machine: "m", repeats: 1,
                            options: ["engine": "none", "items": items.map(\.rawValue).joined(separator: ","), "scenarios": scenarios])
        r.datasets = [BenchDataset(id: "d", kind: "synthetic", path: "p", sha256: sha, title: "t", facts: 1, mode: "perception")]
        r.finishedAt = Date(timeIntervalSince1970: 60)
        r.measurements = measurements
        r.gates = Bench.gates(r)
        return r
    }

    static let recall = MetricWriter(MetricCatalog.memoryRecall, datasets: ["d"])
    static let ingest = MetricWriter(MetricCatalog.ingestTime, datasets: ["d"])
    static let leak = MetricWriter(MetricCatalog.secretLeak, datasets: ["d"])

    @Test("direction and thresholds decide the verdict; unmeasured values are missing, not zero")
    func verdicts() throws {
        let base = Self.result("base", [Self.recall.ratio(80, 100), Self.ingest.value(10), Self.recall.ratio(1, 2, variant: "v"), Self.leak.ratio(0, 10)])
        let new = Self.result("new", [Self.recall.ratio(70, 100), Self.ingest.value(10.5), Self.recall.missing("没跑", variant: "v"), Self.leak.ratio(0, 10)])
        let deltas = BenchCompare.compare(base: base, new: new)
        func d(_ key: String) throws -> MeasurementDelta { try #require(deltas.first { $0.key == key }) }
        #expect(try d(MetricCatalog.memoryRecall.id).verdict == .regressed)
        #expect(try d(MetricCatalog.ingestTime.id).verdict == .unchanged)       // +5% < 10%
        #expect(try d("\(MetricCatalog.memoryRecall.id)[v]").verdict == .missing)
        #expect(try d(MetricCatalog.secretLeak.id).verdict == .unchanged)
        #expect(BenchCompare.check(base: base, new: new, deltas: deltas).exitCode == 4)
        // 反过来是变好；延迟下降 20% 也是变好。
        let better = BenchCompare.compare(base: new, new: Self.result("b", [Self.recall.ratio(80, 100), Self.ingest.value(8)]))
        #expect(better.first { $0.metric == MetricCatalog.memoryRecall.id && $0.variant == nil }?.verdict == .improved)
        #expect(better.first { $0.metric == MetricCatalog.ingestTime.id }?.verdict == .improved)
    }

    @Test("different datasets, ground truth or conditions make numbers not comparable")
    func comparability() {
        let base = Self.result("base", [Self.recall.ratio(8, 10)])
        #expect(BenchCompare.compare(base: base, new: Self.result("n", [Self.recall.ratio(5, 10)], sha: "b"))[0].verdict == .notComparable)
        #expect(BenchCompare.compare(base: base, new: Self.result("n", [Self.recall.ratio(5, 10, gt: .judge)]))[0].verdict == .notComparable)
        let other = MetricWriter(MetricCatalog.memoryRecall, datasets: ["d"], conditions: "引擎 opus")
        #expect(BenchCompare.compare(base: base, new: Self.result("n", [other.ratio(5, 10)]))[0].verdict == .notComparable)
    }

    @Test("overlapping intervals are flagged as possible noise, and a new privacy violation always regresses")
    func noiseAndGates() throws {
        let base = Self.result("base", [Self.recall.ratio(5, 10), Self.leak.ratio(0, 1000)])
        let new = Self.result("new", [Self.recall.ratio(4, 10), Self.leak.ratio(1, 1000)])
        let deltas = BenchCompare.compare(base: base, new: new)
        #expect(deltas[0].verdict == .regressed && deltas[0].reason?.contains("区间重叠") == true)
        // 泄漏率只变了 0.1 个百分点（低于 2pp 的阈值），但它是硬性条件。
        #expect(deltas[1].verdict == .regressed && deltas[1].reason?.contains("硬性条件") == true)
        #expect(new.gates.first { $0.metric == MetricCatalog.secretLeak.id }?.passed == false)
        #expect(base.gates.first { $0.metric == MetricCatalog.secretLeak.id }?.passed == true)
        // 没有测到的硬性条件没有结论，不算通过。
        #expect(base.gates.first { $0.metric == MetricCatalog.unauthorizedAccess.id }?.passed == nil)
    }

    @Test("the report is built from the result alone and keeps unmeasured metrics apart")
    func report() throws {
        var r = Self.result("run", [Self.recall.ratio(3, 4), MetricWriter(MetricCatalog.gpuSeconds).notApplicable("内核不上报"), MetricWriter(MetricCatalog.qaAccuracy).missing("没有模型")])
        r.failures = [FailureCase(item: .memory, dataset: "d", subject: "F1", cause: "未采集", detail: "一条事实")]
        r.confusions = [ConfusionMatrix(id: "c", title: "矩阵", rowLabels: ["微信"], columnLabels: ["微信", "Safari"], counts: [[2, 1]], dataset: "d", note: nil)]
        let data = try BenchmarkFiles.encoder().encode(r)
        let decoded = try BenchmarkFiles.decoder().decode(BenchResult.self, from: data)
        let text = BenchReport.markdown(decoded)
        for section in ["## 隐私硬性条件", "## Completeness", "## Correctness", "## Efficiency", "## Effectiveness", "## 归属混淆矩阵", "## 主要失败案例", "## 未测量的指标及原因", "## 附：指标定义"] {
            #expect(text.contains(section), "missing \(section)")
        }
        #expect(text.contains("| 长期记忆召回率 ↑ |  | 75.0% | 3/4 | 4 |"))
        #expect(text.contains("N/A（当前无法可靠测量） | 内核不上报"))
        #expect(text.contains("| 问答正确率 ↑ |  | 未测 |"))
        #expect(!text.contains("综合得分"))
        #expect(text == BenchReport.markdown(r))
    }
}

// 2026-12-13 评分复核之后的修正（docs/benchmark.md §11.1）：每一条都先写成能复现原问题的反例。
@Suite("Scoring review fixes")
struct ReviewFixTests {
    /// 压力实验「相似文本」里的 B4、B7：两句话只差日期，第一版的 10% 字符容错把它们当成同一句话，
    /// 于是把 Slack 的消息记成了出现在微信的摘录里（基线里两条"归属错误"都是这样来的）。
    @Test("lines that differ only in a date or amount are different facts, while OCR slips elsewhere are still tolerated")
    func digitsAreKeyFields() {
        let b4 = "回归测试定在 12 月 21 日下午三点，别忘了", a4 = "林晓说:回归测试定在 12 月 7 日下午三点，别忘了"
        let b7 = "需求冻结定在 12 月 24 日下午三点，别忘了", a7 = "林晓说:需求冻结定在 12 月 10 日下午三点，别忘了"
        #expect(!Evidence.contains(a4, line: b4))
        #expect(!Evidence.contains(a7, line: b7))
        // 改动前的匹配（不保护数字）确实会判为相同：这两个反例复现了原问题。
        let n = TextMetrics.normalizeForOCR(b4)
        #expect(TextMetrics.bestSubstringDistance(n, TextMetrics.normalizeForOCR(a4)) <= Int(Double(n.count) * 0.10))
        // 原样出现、以及数字以外的个别识别错误，仍然算出现。
        #expect(Evidence.contains("赵敏说:回归测试定在 12 月 21 日下午三点，别忘了", line: b4))
        #expect(Evidence.contains("赵敏说:回归测试定在 12 月 21 日下午三点，别忘丁", line: b4))
        #expect(Evidence.distance("赵敏说:回归测试定在 12 月 21 日下午三点，别忘丁", line: b4) == 1)
        // 金额、编号同理；数字多一位、少一位也不行。
        #expect(!Evidence.contains("这个月的房租是 3200 元，周五前转给房东", line: "这个月的房租是 3800 元，周五前转给房东"))
        #expect(!Evidence.contains("需求冻结定在 12 月 1 日下午三点，别忘了", line: "需求冻结定在 12 月 10 日下午三点，别忘了"))
        // 压力实验「短暂信息」：无输入那一组的验证码只和点击那一组差一位，又在同一个窗口里。第一版把点击组采到的行
        // 当成了无输入组的，于是"焦点窗口·无输入 3 秒起 5/5"——实际是 0/5，要等到定时采集（8 秒档）。
        let silent = "验证码 5100，3 秒内有效", clicked = "今天的待办\n整理会议纪要\n验证码 5000，3 秒内有效"
        #expect(!Evidence.contains(clicked, line: silent))
        let s = TextMetrics.normalizeForOCR(silent)
        #expect(TextMetrics.bestSubstringDistance(s, TextMetrics.normalizeForOCR(clicked)) <= Int(Double(s.count) * 0.10))
        // OCR 的字符错误率（Recognition）仍按普通编辑距离：保护只用在"是不是同一个事实"上。
        #expect(TextMetrics.bestSubstringDistance(Array("12月7日"), Array("12月21日")) == 2)
    }

    @Test("among several similar excerpts the closest one is chosen, not the first")
    func closestExcerpt() {
        let source = "回归测试定在 12 月 21 日下午三点，别忘了"
        let excerpts = ["林晓说:回归测试定在 12 月 7 日下午三点，别忘了", "赵敏说:回归测试定在 12 月 21 日下午三点，别忘丁", "赵敏说:回归测试定在 12 月 21 日下午三点，别忘了"]
        #expect(Evidence.best(excerpts, text: { $0 }, sources: [source]) == excerpts[2])
        #expect(Evidence.best(Array(excerpts.prefix(2)), text: { $0 }, sources: [source]) == excerpts[1])
        #expect(Evidence.best([excerpts[0]], text: { $0 }, sources: [source]) == nil)
    }

    static func trace(_ marks: [FunnelStage: Bool?]) -> FactTrace {
        let fact = Scenario.Fact.make("F", "f", window: "w", all: [["x"]])
        let stages = FunnelStage.allCases.map { s in
            StageResult(stage: s, applicable: marks[s] != nil, present: marks[s] ?? nil)
        }
        return FactTrace(fact: fact, sightings: [], stages: stages)
    }

    @Test("the funnel separates the first gap from where the information was finally lost")
    func gapVersusLoss() {
        // 活动记录里没有、长期记忆里有、检索与回答都到了：中间有缺口，但没有丢。
        let recovered = Self.trace([.environment: true, .perception: true, .store: true, .overviewDirect: false, .reachable: true, .agentRead: true,
                                    .activity: false, .memory: true, .retrieval: true, .answer: true])
        #expect(recovered.firstGap == .activity && recovered.lossStage == nil && recovered.recoveredAfterGap)
        #expect(recovered.firstGap(upTo: .memory) == .activity && recovered.firstGap(upTo: .agentRead) == nil)
        // 活动里没有、记忆里有、但回答错了：最终丢在回答。
        let wrong = Self.trace([.environment: true, .perception: true, .store: true, .agentRead: true, .activity: false, .memory: true, .retrieval: true, .answer: false])
        #expect(wrong.firstGap == .activity && wrong.lossStage == .answer && wrong.recoveredAfterGap)
        // Agent 没读到，之后什么都没有：缺口与丢失是同一处。
        let lost = Self.trace([.environment: true, .perception: true, .store: true, .reachable: true, .agentRead: false, .activity: false, .memory: false])
        #expect(lost.firstGap == .agentRead && lost.lossStage == .agentRead && !lost.recoveredAfterGap)
        // 没有运行的一级（nil）既不是缺口也不是到达；概览不直接可见不算缺口。
        let notRun = Self.trace([.environment: true, .perception: true, .store: true, .overviewDirect: false, .reachable: true, .agentRead: Bool?.none])
        #expect(notRun.firstGap == nil && notRun.lossStage == nil)
    }

    @Test("the built-in assistant and the external agent are separate paths: losing one does not touch the other")
    func downstreamPaths() {
        let trunk: [FunnelStage: Bool?] = [.environment: true, .perception: true, .store: true, .reachable: true, .agentRead: true, .activity: true, .memory: true]
        // 内置助手没检索到，外部 Agent 取到并答对。
        let external = Self.trace(trunk.merging([.retrieval: false, .answer: false, .externalRetrieval: true, .externalAnswer: true]) { a, _ in a })
        #expect(external.lossStage == .retrieval && external.lossStage(.external) == nil && external.firstGap == .retrieval)
        // 反过来：外部 Agent 取到了但答错，内置助手没有丢。
        let builtin = Self.trace(trunk.merging([.retrieval: true, .answer: true, .externalRetrieval: true, .externalAnswer: false]) { a, _ in a })
        #expect(builtin.lossStage == nil && builtin.firstGap == nil && builtin.lossStage(.external) == .externalAnswer)
        // 主干上断掉的，两条路径都断在同一处。
        let upstream = Self.trace([.environment: true, .perception: false, .store: false, .retrieval: false, .answer: false, .externalRetrieval: false, .externalAnswer: false])
        #expect(upstream.lossStage == .perception && upstream.lossStage(.external) == .perception)
    }

    @Test("repeated answers to one question are one sampling unit")
    func clusteredProportion() {
        var repeated = ClusterTally(), distinct = ClusterTally()
        for q in 0..<13 { for _ in 0..<3 { repeated.add(q != 0, cluster: "Q\(q)", ["type": q < 6 ? "a" : "b"]) } }
        for q in 0..<39 { distinct.add(q >= 3, cluster: "Q\(q)") }
        let w = MetricWriter(MetricCatalog.agentAccuracy)
        let a = repeated.measurement(w), b = distinct.measurement(w)
        // 同样是 36/39：13 道题各三次的区间比 39 道不同的题宽。
        #expect(a.value == b.value && a.n == 39 && b.n == 39 && a.clusters == 13 && b.clusters == 39)
        #expect(a.interval![1] - a.interval![0] > 1.5 * (b.interval![1] - b.interval![0]))
        // 39 道不同的题：就是普通的 Wilson 区间。
        let wilson = Stats.wilson(36, 39)
        #expect(abs(b.interval![0] - wilson.low) < 1e-9 && abs(b.interval![1] - wilson.high) < 1e-9)
        // 分组也按各自的题数。
        let groups = a.breakdowns[0].groups
        #expect(groups.map(\.clusters) == [6, 7] && groups.allSatisfy { $0.interval != nil } && a.breakdowns[0].worst?.key == "a")
        // 全对时区间不退化成一个点，并且包含点估计。
        let perfect = ClusteredStats.interval(rate: 1, clusters: 13)
        #expect(perfect[1] == 1 && perfect[0] > 0.7 && perfect[0] < 0.8)
        #expect(ClusterTally().measurement(w).status == .notMeasured)
    }

    @Test("paired differences use each question once, with a permutation test at question level")
    func pairedDifference() throws {
        // 13 道题，每道都由 0 变成 1：置换检验穷举 2^13，只有全正与全负两种同样极端。
        let all = try #require(ClusteredStats.paired((0..<13).map { _ in (a: 1.0, b: 0.0) }))
        #expect(all.difference == 1 && all.discordant == 13 && abs(all.pValue - 2.0 / 8192) < 1e-12)
        #expect(all.interval[1] == 1 && all.interval[0] > 0.5 && all.interval[0] < 1)
        // 只有一道题不同：不管重复几次，p 都是 1。
        let one = try #require(ClusteredStats.paired((0..<13).map { (a: 1.0, b: $0 == 0 ? 0.0 : 1.0) }))
        #expect(one.pValue == 1 && one.interval[0] < 0 && one.interval[1] > one.difference)
        let same = try #require(ClusteredStats.paired((0..<5).map { _ in (a: 0.5, b: 0.5) }))
        #expect(same.difference == 0 && same.pValue == 1 && same.interval[0] < 0 && same.interval[1] > 0)
        // 差很多题时用固定种子抽样，结果可复现。
        let many = (0..<40).map { (a: 1.0, b: $0 % 4 == 0 ? 1.0 : 0.0) }
        #expect(ClusteredStats.paired(many) == ClusteredStats.paired(many))
        #expect(try #require(ClusteredStats.paired(many)).pValue < 0.001)
        #expect(ClusteredStats.paired([]) == nil)
    }

    @Test("Hit@K asks whether anything relevant came back; Recall@K asks how much of it")
    func hitVersusRecall() {
        let s = SearchSample(question: "Q", query: "q", hits: [(id: "1", relevant: true), (id: "2", relevant: true), (id: "3", relevant: false), (id: "4", relevant: true)],
                             hitContents: ["a", "a", "x", "b"], relevantContents: ["a", "b", "c", "d"], relevantTotal: 4, milliseconds: 1)
        // 前 1 条命中（Hit@1 = 1），但四条相关内容只找到一条。同一内容的两条感知数据只算一条。
        #expect(s.recall(at: 1) == 0.25 && s.recall(at: 2) == 0.25 && s.recall(at: 4) == 0.5)
        #expect(s.hits.prefix(1).contains { $0.relevant })
        let none = SearchSample(question: "Q", query: "q", hits: [], relevantTotal: 0, milliseconds: 1)
        #expect(none.recall(at: 5) == nil)
    }

    @Test(
        "evidence is checked for every fact a memory expresses, not just one of them",
        .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub")
    )
    func evidencePerPair() async throws {
        let f = try await EvaluatorTests.ingest()
        defer { try? FileManager.default.removeItem(at: f.work) }
        var run = f.run
        let traces = FactTraces.build(run)
        let chat = try #require(traces.first { $0.fact.id == "D" }?.storedObservations.first)
        // 一条记忆同时表达了 A（来源微信）与 B2（来源 Slack），证据只有微信那条。
        var derived = EvaluatorTests.Derived(run.sut)
        try await derived.memory("work", "合并", "林晓约周四下午三点评审 Atlas；Orion 的发布日推迟到 12 月 19 日", chat)
        run.generation = derived.g
        let ctx = EvalContext(runs: [run], options: BenchOptions(repository: URL(fileURLWithPath: "/"), runDirectory: FileManager.default.temporaryDirectory))
        FactualityEvaluator.evaluate(ctx)
        let evidence = try #require(ctx.measurements.first { $0.metric == MetricCatalog.evidenceLink.id && $0.variant == nil })
        // 逐对：A 有证据，B2 没有。第一版按条目计会是 1/1。
        #expect(evidence.numerator == 1 && evidence.denominator == 2)
        #expect(ctx.failures.contains { $0.subject == "B2" && $0.cause.contains("证据只支持它表达的其他事实") })
        // 事实准确率按条目：至少一个事实有证据、没有违反反例。
        let accuracy = try #require(ctx.measurements.first { $0.metric == MetricCatalog.factAccuracy.id && $0.variant == nil })
        #expect(accuracy.numerator == 1 && accuracy.denominator == 1)
    }

    static func answer(_ item: String, _ text: String, error: String? = nil) throws -> QAAnswer {
        var json: [String: Any] = ["item": item, "answer": text, "sources": [], "memoryShown": "", "recalledEvidence": [], "sourceMatchedEvidence": [], "timings": ["preparationMs": 0, "memoryMs": 0, "totalMs": 0, "prepareMs": 0]]
        if let error { json["error"] = error }
        return try JSONDecoder().decode(QAAnswer.self, from: JSONSerialization.data(withJSONObject: json))
    }

    static func judgment(_ item: String, _ verdict: String?, abstained: Bool = false, unsupported: [String] = [], error: String? = nil) throws -> QAJudgment {
        var json: [String: Any] = ["item": item, "abstained": abstained, "unsupportedClaims": unsupported, "rationale": "", "judge": "test", "rubric": "qa-rubric-v1"]
        if let verdict { json["verdict"] = verdict }
        if let error { json["error"] = error }
        return try JSONDecoder().decode(QAJudgment.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test(
        "a failed answer or a Judge without a verdict is counted apart, not as wrong, grounded or non-refusing",
        .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub")
    )
    func qaUnscored() async throws {
        let f = try await EvaluatorTests.ingest()
        defer { try? FileManager.default.removeItem(at: f.work) }
        var run = f.run
        func q(_ id: String, answerable: Bool = true) -> Scenario.Question {
            Scenario.Question(id: id, question: id, answer: "12 月 19 日", facts: answerable ? ["B2"] : [], match: MatchRule(all: [["12 月 19"]]), forbidden: nil, query: nil)
        }
        run.qa = QAArtifacts(items: [
            // 1. 正常：答对。
            .init(question: q("Q1"), withAmai: try Self.answer("Q1", "12 月 19 日"), withJudgment: try Self.judgment("Q1", "correct"),
                  without: try Self.answer("Q1", "不知道"), withoutJudgment: try Self.judgment("Q1", "incorrect", abstained: true)),
            // 2. Judge 网络失败：不算答错、不算无幻觉、不算没拒答；也不进入增益的配对。
            .init(question: q("Q2"), withAmai: try Self.answer("Q2", "12 月 19 日"), withJudgment: try Self.judgment("Q2", nil, error: "network"),
                  without: try Self.answer("Q2", "不知道"), withoutJudgment: try Self.judgment("Q2", "incorrect", abstained: true)),
            // 3. 作答失败。
            .init(question: q("Q3"), withAmai: try Self.answer("Q3", "", error: "timeout"), withJudgment: nil,
                  without: try Self.answer("Q3", "不知道"), withoutJudgment: try Self.judgment("Q3", "incorrect", abstained: true)),
            // 4. 不可回答的题，Judge 失败：不进入正确拒答率。
            .init(question: q("Q4", answerable: false), withAmai: try Self.answer("Q4", "没有记录"), withJudgment: try Self.judgment("Q4", nil, error: "parse"),
                  without: nil, withoutJudgment: nil),
        ], answerer: "test", judge: "test")
        let ctx = EvalContext(runs: [run], options: BenchOptions(repository: URL(fileURLWithPath: "/"), runDirectory: FileManager.default.temporaryDirectory))
        QAEvaluator.evaluate(ctx)
        func m(_ spec: MetricSpec, _ variant: String? = nil) throws -> Measurement { try #require(ctx.measurements.first { $0.metric == spec.id && $0.variant == variant }) }
        #expect(try m(MetricCatalog.qaAccuracy).numerator == 1 && m(MetricCatalog.qaAccuracy).denominator == 1)
        #expect(try m(MetricCatalog.qaHallucination).denominator == 1)
        #expect(try m(MetricCatalog.qaFalseRefusal).denominator == 1)
        #expect(try m(MetricCatalog.qaCorrectRefusal).status == .notMeasured)
        // 增益只在两种条件都完成评分的题上（Q1）。
        #expect(try m(MetricCatalog.qaGain).value == 1 && m(MetricCatalog.qaGain).n == 1)
        // 作答：提供 4 次 + 不提供 3 次（Q4 没有不提供的作答，也算失败）= 8 次；未完成评分：Q2、Q3、Q4 的提供，Q4 的不提供。
        let unscored = try m(MetricCatalog.qaUnscored)
        #expect(unscored.numerator == 4 && unscored.denominator == 8)
        #expect(try m(MetricCatalog.qaUnscored, "作答失败").numerator == 2)
        #expect(try m(MetricCatalog.qaUnscored, "Judge 失败（作答成功的）").numerator == 2)
        // 漏斗：B2 的问答这一级只看完成评分的题（Q1 答对）。
        let trace = try #require(FactTraces.build(run).first { $0.fact.id == "B2" })
        #expect(trace.stage(.answer).present == true)
    }

    @Test(
        "a wrong answer is attributed by what that question was shown, not by what another question about the same fact was shown",
        .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub")
    )
    func qaCausePerQuestion() async throws {
        let f = try await EvaluatorTests.ingest()
        defer { try? FileManager.default.removeItem(at: f.work) }
        var run = f.run
        func item(_ id: String, _ text: String, _ verdict: String, shown: String) throws -> QAArtifacts.Item {
            let q = Scenario.Question(id: id, question: id, answer: "12 月 19 日", facts: ["B2"], match: MatchRule(all: [["12 月 19"]]), forbidden: nil, query: nil)
            var answer = try Self.answer(id, text)
            answer.memoryShown = shown
            return .init(question: q, withAmai: answer, withJudgment: try Self.judgment(id, verdict),
                         without: try Self.answer(id, "不知道"), withoutJudgment: try Self.judgment(id, "incorrect", abstained: true))
        }
        let evidence = "Orion 的发布日推迟到 12 月 19 日"
        run.qa = QAArtifacts(items: [
            try item("Q1", "12 月 19 日", "correct", shown: evidence),
            try item("Q2", "没有记录", "incorrect", shown: ""),
            try item("Q3", "12 月 12 日", "incorrect", shown: evidence),
        ], answerer: "test", judge: "test")
        // 漏斗按场景里的题目找事实，场景也要有这三道题。
        run.scenario.questions = run.qa?.items.map(\.question)
        let trace = try #require(FactTraces.build(run).first { $0.fact.id == "B2" })
        #expect(trace.stage(.retrieval).present == true && trace.shownIn == ["Q1", "Q3"])
        #expect(QAEvaluator.cause([trace], question: "Q2") == FactTrace.cause(.retrieval))
        #expect(QAEvaluator.cause([trace], question: "Q3") == "记忆与检索都有，回答仍不对")
    }

    @Test("merging repeats keeps later values, fails on any failure, and never passes a gate that was not measured every time")
    func mergeRepeats() {
        let recall = MetricWriter(MetricCatalog.memoryRecall), leak = MetricWriter(MetricCatalog.secretLeak), cpu = MetricWriter(MetricCatalog.cpuSeconds)
        let stress = MetricWriter(MetricCatalog.overviewDirect)
        let merged = Bench.merge([
            [recall.missing("引擎超时"), leak.ratio(0, 10), cpu.value(1), stress.ratio(1, 2, variant: "压力")],
            [recall.ratio(3, 4), leak.ratio(0, 10), cpu.failed("崩溃")],
            [recall.ratio(1, 4), leak.missing("没跑"), cpu.value(3)],
        ], singleRun: ["\(MetricCatalog.overviewDirect.id)[压力]"])
        func get(_ key: String) -> Measurement? { merged.first { $0.key == key } }
        // 第一次缺失、后两次有值：用后两次，写明缺了哪次。
        let r = get(MetricCatalog.memoryRecall.id)
        #expect(r?.status == .measured && r?.value == 0.5 && r?.samples == [0.75, 0.25] && r?.note?.contains("第 1 次没有值") == true)
        // 硬性条件有一次没测到：没有结论。
        let l = get(MetricCatalog.secretLeak.id)
        #expect(l?.status == .notMeasured && l?.value == nil)
        // 任何一次失败：合并结果是失败。
        #expect(get(MetricCatalog.cpuSeconds.id)?.status == .failed)
        // 只跑一次的压力实验原样保留。
        #expect(get("\(MetricCatalog.overviewDirect.id)[压力]")?.value == 0.5)
        // 只出现在后面几次的测量不会丢。
        let later = Bench.merge([[], [recall.ratio(1, 2)]])
        #expect(later.count == 1 && later[0].value == 0.5)
        // 分组统计把各次的分子分母相加。
        var a = Tally(), b = Tally()
        a.add(true, ["app": "微信"]); a.add(false, ["app": "微信"])
        b.add(true, ["app": "微信"]); b.add(true, ["app": "微信"])
        let pooled = Bench.merge([[a.measurement(recall)], [b.measurement(recall)]])
        #expect(pooled[0].breakdowns.first?.groups.first?.numerator == 3 && pooled[0].breakdowns.first?.groups.first?.denominator == 4)
        // 隐私违规：有一次违规就不通过。
        var result = ComparisonTests.result("r", [])
        result.measurements = Bench.merge([[leak.ratio(0, 10)], [leak.ratio(1, 10)]])
        #expect(Bench.gates(result).first { $0.metric == MetricCatalog.secretLeak.id }?.passed == false)
    }

    @Test("check fails on missing, failed or incomparable measurements in scope, on run errors, and on unmeasured gates")
    func checkCompleteness() {
        let recall = MetricWriter(MetricCatalog.memoryRecall, datasets: ["d"]), ingest = MetricWriter(MetricCatalog.ingestTime, datasets: ["d"])
        let gpu = MetricWriter(MetricCatalog.gpuSeconds, datasets: ["d"])
        let base = ComparisonTests.result("base", [recall.ratio(8, 10), ingest.value(10), gpu.notApplicable("内核不上报")], items: [.memory, .latency, .compute])
        func check(_ new: BenchResult) -> BenchCompare.CheckOutcome { BenchCompare.check(base: base, new: new, deltas: BenchCompare.compare(base: base, new: new)) }
        // 与自己比：通过。合法的 N/A 不要求有数值。
        #expect(check(ComparisonTests.result("same", [recall.ratio(8, 10), ingest.value(10), gpu.notApplicable("内核不上报")], items: [.memory, .latency, .compute])).exitCode == 0)
        // 基线有数值的测量这次没有：不完整（第一版的 check 会返回 0）。
        let missing = check(ComparisonTests.result("n", [ingest.value(10)], items: [.memory, .latency, .compute]))
        #expect(missing.exitCode == 5 && missing.incomplete.count == 1)
        #expect(check(ComparisonTests.result("n", [recall.missing("没选引擎"), ingest.value(10)], items: [.memory, .latency, .compute])).exitCode == 5)
        #expect(check(ComparisonTests.result("n", [recall.failed("崩溃"), ingest.value(10)], items: [.memory, .latency, .compute])).exitCode == 5)
        // 全部不可比（数据集变了）：不完整。
        #expect(check(ComparisonTests.result("n", [recall.ratio(8, 10), ingest.value(10)], sha: "changed", items: [.memory, .latency, .compute])).exitCode == 5)
        // 只跑了一部分评价项：范围外的不要求。
        #expect(check(ComparisonTests.result("n", [ingest.value(10)], items: [.latency])).exitCode == 0)
        // 运行错误（数据集读不了、场景跑失败）：不完整。
        var errored = ComparisonTests.result("n", [recall.ratio(8, 10), ingest.value(10)], items: [.memory, .latency, .compute])
        errored.errors = ["数据集 x 读不了"]
        #expect(check(errored).exitCode == 5)
        // 选了隐私却没测到硬性条件：不完整。退化优先于不完整。
        #expect(check(ComparisonTests.result("n", [recall.ratio(8, 10), ingest.value(10)], items: [.memory, .latency, .compute, .privacy])).exitCode == 5)
        #expect(check(ComparisonTests.result("n", [recall.ratio(5, 10)], items: [.memory, .latency, .compute])).exitCode == 4)
    }

    /// 重复运行的结果：每一次的原始测量 + 按产品的合并规则合并（与 `Bench.run` 相同）。
    fileprivate static func repeated(_ runs: [[Measurement]], of total: Int, stress: [BenchDataset] = [], finished: Bool = true) -> BenchResult {
        var r = ComparisonTests.result("new", [], items: [.memory, .latency])
        r.repeats = total
        r.perRepeat = runs
        r.datasets += stress
        r.measurements = Bench.merge(runs, singleRun: Set(runs.first?.filter { m in m.datasets.allSatisfy { d in stress.contains { $0.id == d } } && !m.datasets.isEmpty }.map(\.key) ?? []))
        r.gates = Bench.gates(r)
        if !finished { r.finishedAt = nil }
        return r
    }

    @Test("check does not pass when repeats are unfinished or a required metric is missing in any one repeat")
    func checkRepeats() throws {
        let recall = MetricWriter(MetricCatalog.memoryRecall, datasets: ["d"]), ingest = MetricWriter(MetricCatalog.ingestTime, datasets: ["d"])
        let base = ComparisonTests.result("base", [recall.ratio(8, 10), ingest.value(10)], items: [.memory, .latency])
        func check(_ new: BenchResult) -> BenchCompare.CheckOutcome { BenchCompare.check(base: base, new: new, deltas: BenchCompare.compare(base: base, new: new)) }
        let full = [recall.ratio(8, 10), ingest.value(10)]

        // 三次都完整：通过。
        #expect(check(Self.repeated([full, full, full], of: 3)).exitCode == 0)

        // 要求 3 次，只完成了 2 次（中途中断时每次重复结束都会写一次 result.json）：合并值看起来正常，但不完整。
        let partial = check(Self.repeated([full, full], of: 3, finished: false))
        #expect(partial.exitCode == 5)
        #expect(partial.incomplete.contains { $0.contains("2/3") } && partial.incomplete.contains { $0.contains("没有结束") })
        // 只是没有结束（例如最后一次写入之前中断）也不通过。
        #expect(check(Self.repeated([full, full, full], of: 3, finished: false)).exitCode == 5)

        // 某一次缺了必要指标：合并后只用其余几次，均值仍有数值、状态仍是"已测"——第一版的 check 会判为通过。
        let gap = Self.repeated([full, [ingest.value(10)], full], of: 3)
        let merged = try #require(gap.measurements.first { $0.key == MetricCatalog.memoryRecall.id })
        #expect(merged.status == .measured && merged.value == 0.8)
        let outcome = check(gap)
        #expect(outcome.exitCode == 5 && outcome.incomplete.contains { $0.contains("第 2 次") })
        // 某一次有这项测量但没有数值（未测、失败）同样不行。
        #expect(check(Self.repeated([full, [recall.missing("引擎超时"), ingest.value(10)], full], of: 3)).exitCode == 5)
        // 退化仍然优先于不完整。
        let worse = [recall.ratio(5, 10), ingest.value(10)]
        #expect(check(Self.repeated([worse, [ingest.value(10)], worse], of: 3)).exitCode == 4)

        // 范围外的指标、以及按设计只跑第一次的压力实验，不要求每次都有。
        let stressSet = BenchDataset(id: "crowding", kind: "stress", path: "p", sha256: "s", title: "t", facts: nil, mode: "direct")
        let squeeze = MetricWriter(MetricCatalog.overviewDirect, datasets: ["crowding"]).ratio(1, 2, variant: "压力")
        var stressBase = ComparisonTests.result("base", [recall.ratio(8, 10), ingest.value(10), squeeze], items: [.memory, .latency, .accessibility])
        stressBase.datasets.append(stressSet)
        var withStress = Self.repeated([full + [squeeze], full, full], of: 3, stress: [stressSet])
        withStress.options["items"] = "memory,latency,accessibility"
        #expect(BenchCompare.check(base: stressBase, new: withStress, deltas: BenchCompare.compare(base: stressBase, new: withStress)).exitCode == 0)
    }

    @Test("results written before the review still load, and changed metrics are not comparable with them")
    func oldResultsLoad() throws {
        let old = try Bench.load(repository.appendingPathComponent("eval/benchmark/results/20261213-211010-baseline-0.3.0"))
        #expect(old.errors == nil && old.perRepeat == nil && old.funnels.allSatisfy { $0.rows.allSatisfy { $0.firstGapHere == nil } })
        let deltas = BenchCompare.compare(base: old, new: old)
        #expect(!deltas.contains { $0.verdict == .regressed })
        _ = BenchReport.markdown(old)
    }

    @Test("a metric whose definition changed is not comparable with the old baseline")
    func definitionChange() throws {
        let w = MetricWriter(MetricCatalog.searchRecall, datasets: ["d"])
        var base = ComparisonTests.result("base", [w.ratio(10, 12, variant: "K=5")])
        base.catalog = base.catalog.map { s in
            guard s.id == MetricCatalog.searchRecall.id else { return s }
            var old = s
            old.definition = "命中至少一条相关结果的题目比例"
            return old
        }
        let new = ComparisonTests.result("new", [w.value(0.4, n: 12, variant: "K=5")])
        let d = try #require(BenchCompare.compare(base: base, new: new).first)
        #expect(d.verdict == .notComparable && d.reason?.contains("定义") == true)
    }
}
