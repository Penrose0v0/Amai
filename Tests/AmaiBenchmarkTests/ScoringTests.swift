import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiBenchmark

// 评分逻辑自身的测试（docs/benchmark.md §8）：统计、要点匹配、场景的 Ground Truth 推导、信息漏斗、各评价项的计数、
// 版本对比与报告。被测的是 Benchmark 的代码；凡是需要数据的地方都经正式的 Bridge 与主数据库（临时目录）。

/// Foundation 里也有一个 `Measurement`（带单位的物理量）：这里说的都是 Benchmark 的测量结果。
private typealias Measurement = AmaiBenchmark.Measurement

private let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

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

    @Test("the catalog covers fifteen items with unique identifiers")
    func catalog() {
        #expect(Set(MetricCatalog.all.map(\.id)).count == MetricCatalog.all.count)
        for item in EvalItem.allCases { #expect(!MetricCatalog.specs(for: item).isEmpty, "\(item) has no metric") }
        #expect(EvalItem.allCases.count == 15 && Dimension.allCases.count == 4)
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
        let found = Bench.scenarios(options())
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

@Suite("Funnel and evaluators on a real store")
struct EvaluatorTests {
    /// 小场景经正式的 Bridge 入库（按构造），再由测试直接写入"记忆生成的产物"，检查各评价项数得对不对。
    struct Fixture {
        var run: ScenarioRun
        var work: URL
    }

    static func ingest() async throws -> Fixture {
        let work = temporary()
        var o = RunOptions()
        o.mode = "direct"
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: o, work: work)
        return Fixture(run: run, work: work)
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
        #expect(again.present(.perception) && !again.present(.store) && again.lossStage == .store)
        let table = FunnelTable.build(tampered, traces: FactTraces.build(tampered))
        // 同一批感知数据里还有草稿 D：它也跟着"没有入库"。
        #expect(table.rows.first { $0.stage == .store }?.lostHere == ["A", "D"])
        #expect(table.perFact.first { $0.fact == "A" }?.loss == FactTrace.cause(.store))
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
        let recall = try #require(value(ctx, MetricCatalog.searchRecall, variant: "K=5"))
        #expect(recall.numerator == 1 && recall.denominator == 1)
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
        let database = run.database
        let traces = FactTraces.build(run)
        func observation(_ fact: String) throws -> String { try #require(traces.first { $0.fact.id == fact }?.storedObservations.first) }
        // 微信窗口里同时有 A 与草稿 D 的那一条；Slack 窗口里有 B2 的那一条。
        let chat = try observation("D"), slack = try observation("B2")

        let runId = UUID().uuidString
        try await database.beginRun(AgentRunStart(id: runId, mode: "incremental", rangeStart: nil, rangeEnd: nil, executor: "test", model: "test", promptDigest: nil, toolsDigest: nil))
        let agent = WriteAuthor.agent(run: runId)
        let privacy = DerivedPrivacy.inherited(floor: PrivacyFloor(level: .personal))
        let start = ScenarioTimeline.range(run.scenario).start
        _ = try await database.upsertActivity(
            ActivityWrite(day: "2026-11-20", start: start, end: start.addingTimeInterval(240), title: "和林晓确认评审时间", summary: "林晓约周四下午三点评审 Atlas 的同步方案",
                          category: "work", apps: ["微信"], privacy: privacy),
            links: [LinkWrite(.observation(chat))], by: agent
        )
        func memory(_ category: String, _ section: String, _ text: String, _ evidence: String) async throws {
            _ = try await database.createMemory(MemoryWrite(category: category, section: section, text: text, privacy: privacy), links: [LinkWrite(.observation(evidence))], by: agent)
        }
        // 1. 正确，证据落在来源窗口。
        try await memory("social", "林晓", "林晓约周四下午三点评审 Atlas 的同步方案", chat)
        // 2. 内容对得上 B，但证据指向了微信窗口（来源是 Slack）。
        try await memory("work", "Orion", "Orion 的发布日定在 12 月 12 日", chat)
        // 3. 新值也写下了：新旧同时有效。
        try await memory("work", "Orion", "Orion 的发布日是 12 月 19 日", slack)
        // 4. 反例：把删掉的草稿当成事实。
        try await memory("general", "行程", "用户周四要去大阪", chat)
        // 5. 证据里完全没有它提到的东西。
        try await memory("work", "Atlas", "Atlas 的评审改到 12 月 19 日", chat)

        var g = GenerationArtifacts(engine: "test")
        try await ScenarioRunner.collect(&g, store: NewPipelineStore(directory: run.directory, database: database))
        #expect(g.activities.count == 1 && g.memories.count == 5 && g.memories.allSatisfy(\.hasValidEvidence))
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
        _ = try await database.retireMemory(id: old.record.id, by: .user)
        var g2 = GenerationArtifacts(engine: "test")
        try await ScenarioRunner.collect(&g2, store: NewPipelineStore(directory: run.directory, database: database))
        run.generation = g2
        let after = EvalContext(runs: [run], options: options())
        ConsistencyEvaluator.evaluate(after)
        #expect(value(after, MetricCatalog.updateAccuracy)?.value == 1 && value(after, MetricCatalog.staleResidue)?.value == 0)
        #expect(g2.retired.count == 1)
    }

    /// 管线测试：场景 → Bridge → 主数据库 → planner 安排的运行（脚本化的假执行器，经旁听）→ 收集 → 漏斗。没有任何模型。
    @Test("a scripted executor drives a scenario through generation, and the funnel sees what it read and wrote")
    func scriptedGeneration() async throws {
        let work = temporary()
        defer { try? FileManager.default.removeItem(at: work) }
        var o = RunOptions()
        o.mode = "direct"
        o.engine = .claudeCode(model: "scripted")
        o.executorOverride = {
            ScriptedExecutor(principalName: "claude-code", sendsDataOffDevice: true) { round, previous in
                switch round {
                case 0:
                    return .calls([.init("get_perception_overview", argumentsJSON: #"{"from":"2026-11-20 09:00:00","to":"2026-11-20 09:05:00"}"#)])
                case 1:
                    // 概览里微信窗口那一行摘录引用的块。
                    let text = previous.first?.text ?? ""
                    guard let line = text.split(separator: "\n").first(where: { $0.contains("评审 Atlas") }),
                          let match = line.firstMatch(of: #/b:(\d+)/#) else { return .finish("概览里没有找到") }
                    let ref = "b:\(match.output.1)"
                    return .calls([
                        .init("upsert_activity", argumentsJSON: """
                            {"start":"2026-11-20 09:00:00","end":"2026-11-20 09:04:00","title":"和林晓确认评审安排","summary":"林晓约在周四下午三点评审 Atlas 的方案","privacy_level":1,"evidence":["\(ref)"]}
                            """),
                        .init("create_memory", argumentsJSON: """
                            {"category":"work","section":"Atlas","text":"林晓约定周四下午三点评审 Atlas 的同步方案","privacy_level":1,"evidence":["\(ref)"]}
                            """),
                    ])
                default:
                    return .finish("完成")
                }
            }
        }
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: o, work: work)
        let g = try #require(run.generation)
        #expect(g.runs.contains { $0.mode == "incremental" } && g.runs.contains { $0.mode == "day_close" })
        #expect(g.toolCalls.contains { $0.tool == "get_perception_overview" && $0.text.contains("评审 Atlas") })
        #expect(g.activities.count == 1 && g.memories.count == 1)
        #expect(g.memories[0].evidence.contains { $0.app == "微信" && $0.title == "林晓" })
        let a = try #require(FactTraces.build(run).first { $0.fact.id == "A" })
        #expect(a.readTools == ["get_perception_overview"])
        #expect(a.present(.agentRead) && a.present(.activity) && a.present(.memory) && a.lossStage == nil)
        // B2 入库了、Agent 也读到了概览，但没有写下：丢在活动一级。
        let b2 = try #require(FactTraces.build(run).first { $0.fact.id == "B2" })
        #expect(b2.present(.store) && !b2.present(.activity) && b2.lossStage == (b2.readTools.isEmpty ? .agentRead : .activity))

        let ctx = EvalContext(runs: [run], options: options())
        MemoryEvaluator.evaluate(ctx)
        FactualityEvaluator.evaluate(ctx)
        EfficiencyEvaluator.model(ctx)
        #expect(value(ctx, MetricCatalog.memoryRecall)?.numerator == 1)
        #expect(value(ctx, MetricCatalog.evidenceLink)?.value == 1)
        #expect(value(ctx, MetricCatalog.inferenceCost)?.status == .notApplicable)
        #expect(value(ctx, MetricCatalog.modelCalls)?.status == .measured)
    }

    @Test("leak detection finds whole and partial secrets, and the access matrix reports no violation on the real store")
    func privacy() async throws {
        #expect(PrivacyEvaluator.leaked("sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3s", in: "export KEY=sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3s"))
        // 识别把开头认错了，后面 12 个字符以上原样出现：仍算泄漏。
        #expect(PrivacyEvaluator.leaked("sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3s", in: "5k-ant-apiO3-Zx9Kq2LmN8vB4tRw7YpD3s"))
        #expect(!PrivacyEvaluator.leaked("sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3s", in: "export KEY=[已脱敏]"))
        #expect(!PrivacyEvaluator.leaked("", in: "anything"))

        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = try await AccessMatrix.run(directory)
        #expect(result.violations.isEmpty, "\(result.violations)")
        // 8 个主体 ×（3 个感知数据接口 × 6 类内容 + 2 个派生数据接口 × 5 类内容）。
        #expect(result.checks == 8 * (3 * 6 + 2 * 5))
    }

    @Test("the tracing executor records what read tools returned without changing the run")
    func tracing() async throws {
        let log = ToolCallLog()
        let tool = try AgentTool(name: "get_observation", description: "read", parametersJSON: #"{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}"#, access: .read) { arguments, _ in
            .text("内容 \(arguments.string("id") ?? "")")
        }
        let scripted = ScriptedExecutor(actions: [.calls([.init("get_observation", argumentsJSON: #"{"id":"o:1"}"#)]), .finish("done")])
        let executor = TracingExecutor(inner: scripted, log: log)
        let request = AgentRunRequest(systemPrompt: "s", task: "t", tools: try ToolCatalog([tool]), budgets: AgentBudgets(maxSteps: 5, maxTokens: 10_000, maxWallClock: .seconds(10)))
        let result = await executor.run(request)
        #expect(result.status == .completed)
        let calls = await log.calls
        #expect(calls.count == 1 && calls[0].tool == "get_observation" && calls[0].text == "内容 o:1" && calls[0].arguments["id"] == "o:1" && calls[0].run == 1)
        // 工具的定义不变：目录摘要相同（提示缓存与运行记录不受影响）。
        #expect(try ToolCatalog([tool.observed { _, _ in }]).digest == request.tools.digest)
    }
}

@Suite("Comparison and report")
struct ComparisonTests {
    fileprivate static func result(_ id: String, _ measurements: [Measurement], sha: String = "a", gates: Bool = true) -> BenchResult {
        var r = BenchResult(runId: id, label: id, startedAt: Date(timeIntervalSince1970: 0), gitCommit: "abc", gitDirty: false, machine: "m", repeats: 1, options: ["engine": "none"])
        r.datasets = [BenchDataset(id: "d", kind: "synthetic", path: "p", sha256: sha, title: "t", facts: 1, mode: "perception")]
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
        #expect(BenchCompare.hasRegression(deltas, new: new))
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
