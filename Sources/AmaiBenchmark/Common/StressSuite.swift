import Foundation

// 压力实验（docs/benchmark.md §4.2）：每个实验只动一个变量，其余固定，看指标怎样随它变化。
// 场景由程序按 `eval/benchmark/datasets/stress/<名字>.json` 里的参数生成（固定、可复现），跑的仍是正式的采集、Bridge 与主数据库。
// 这些实验不调用模型：测的是记忆生成之前各层的行为。

struct StressSpec: Codable {
    var id: String
    var title: String
    var description: String
    /// 自变量的名字与各档取值。
    var variable: String
    var levels: [Double]
    /// perception（正式采集器）或 direct（按构造入库）。
    var mode: String
    var parameters: [String: Double]?
}

enum StressSuite {
    static let safari = Scenario.Window.make("browser", app: "Safari", bundle: "com.apple.Safari", title: "技术文档", frame: [0, 25, 1000, 957], scroll: "top")
    static let wechat = Scenario.Window.make("chat", app: "微信", bundle: "com.tencent.xinWeChat", title: "陈默", frame: [1000, 25, 512, 957], composer: true, conversation: "陈默", person: "陈默")

    static func page(_ index: Int, lines: Int) -> [Scenario.Line] {
        (0..<lines).map { Scenario.Line("文档第 \(index) 页第 \($0 + 1) 行：参数 k\(index * 100 + $0) 的取值范围与默认值说明，修改后需要重建索引") }
    }

    /// 目标事实：一组互不相同、各带一个唯一数字的聊天消息。
    static func targetFacts(_ count: Int, window: String, speaker: String, prefix: String = "T") -> [(fact: Scenario.Fact, line: Scenario.Line)] {
        (0..<count).map { i in
            let code = 4100 + i * 37
            let text = "第 \(i + 1) 批灰度名单共 \(code) 人，已经确认"
            let id = "\(prefix)\(i + 1)"
            return (Scenario.Fact.make(id, "\(speaker)：\(text)", window: window, all: [["\(code)"], ["灰度"]], person: speaker), Scenario.Line(text, fact: id, speaker: speaker))
        }
    }

    struct LevelOutcome {
        var level: Double
        var run: ScenarioRun
        var traces: [FactTrace]
    }

    static func runLevels(_ spec: StressSpec, ctx: EvalContext, build: (Double) -> Scenario) async -> [LevelOutcome] {
        var out: [LevelOutcome] = []
        for level in spec.levels {
            let scenario = build(level)
            do {
                try scenario.validate()
                var options = RunOptions()
                options.mode = spec.mode
                options.storesImages = false
                options.incrementalSpan = ctx.options.incrementalSpan
                options.driver = ctx.options.driver
                ctx.options.log("压力 \(spec.id)：\(spec.variable) = \(format(level))")
                let run = try await ScenarioRunner.run(scenario, datasetId: "\(spec.id)@\(format(level))", options: options, work: ctx.options.scratch("stress-\(spec.id)-\(format(level))"))
                out.append(LevelOutcome(level: level, run: run, traces: FactTraces.build(run)))
                for note in run.notes { ctx.note(note) }
                // 每一档的概览原文留在明细里：曲线上的数字有疑问时可以直接看 Agent 会看到什么。
                if let sample = run.overviews.first(where: { $0.span == "whole" }) {
                    ctx.options.writeDetail("stress-\(spec.id)@\(format(level))-overview.txt", text: sample.rendered)
                }
                // 这一档的库与原始缓冲用完就删：档位多、内容量大，留到运行结束会占很多磁盘。
                await run.sut.destroyStore()
                try? FileManager.default.removeItem(at: run.directory.deletingLastPathComponent())
            } catch {
                ctx.error("压力实验 \(spec.id) 在 \(spec.variable) = \(format(level)) 时失败：\(error)")
            }
        }
        return out
    }

    static func format(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(v) }

    static func rate(_ traces: [FactTrace], _ test: (FactTrace) -> Bool?) -> Double? {
        let values = traces.compactMap(test)
        return values.isEmpty ? nil : Double(values.filter { $0 }.count) / Double(values.count)
    }

    static func load(_ ctx: EvalContext, _ name: String) -> StressSpec? {
        let url = ctx.options.datasets.appendingPathComponent("stress/\(name).json")
        guard ctx.options.wants(scenario: name) else { return nil }
        let spec: StressSpec
        do {
            spec = try JSONDecoder().decode(StressSpec.self, from: Data(contentsOf: url))
        } catch {
            ctx.error("压力实验的参数文件 stress/\(name).json 读不了：\(error)")
            return nil
        }
        ctx.add(BenchDataset(id: spec.id, kind: "stress", path: "eval/benchmark/datasets/stress/\(name).json", sha256: TextMetrics.sha256(file: url), title: spec.title, facts: nil, mode: spec.mode))
        return spec
    }

    static func series(_ spec: StressSpec, columns: [String], _ outcomes: [LevelOutcome], _ values: (LevelOutcome) -> [String: Double?]) -> StressSeries {
        StressSeries(id: spec.id, title: spec.title, variable: spec.variable, columns: columns, points: outcomes.map { o in
            StressSeries.Point(level: format(o.level), values: values(o).compactMapValues { $0 })
        }, note: spec.description)
    }

    // MARK: - 1. 信息挤压

    /// 目标应用（微信）的内容、停留时长、事实数量固定；浏览器每分钟翻多少页是变量。
    ///
    /// 两份参数：`crowding`（20 分钟一段，平时增量运行看到的范围）与 `crowding-backlog`（2 小时一段，积压时单次运行的最长跨度，
    /// 每次只在微信停留 15 秒）。
    static func crowding(_ ctx: EvalContext, name: String = "crowding", variant: String? = nil) async {
        guard let spec = load(ctx, name) else {
            if ctx.options.wants(scenario: name), variant == nil { ctx.add(MetricWriter(MetricCatalog.crowdingSqueeze).missing("没有压力实验的参数文件")) }
            return
        }
        let count = Int(spec.parameters?["targetFacts"] ?? 6), minutes = Int(spec.parameters?["minutes"] ?? 20), linesPerPage = Int(spec.parameters?["linesPerPage"] ?? 34)
        let dwell = spec.parameters?["dwellSeconds"] ?? 40
        let outcomes = await runLevels(spec, ctx: ctx) { crowdingScenario(spec, name: name, level: $0) }
        guard let first = outcomes.first, let last = outcomes.last else {
            ctx.add(MetricWriter(MetricCatalog.crowdingSqueeze).missing("压力实验没有跑出结果", variant: variant))
            return
        }
        func share(_ o: LevelOutcome) -> Double? {
            guard let sample = o.run.overviews.first(where: { $0.span == "whole" }) else { return nil }
            let total = sample.excerptCharactersByApp.values.reduce(0, +)
            return total > 0 ? Double(sample.excerptCharactersByApp["微信"] ?? 0) / Double(total) : nil
        }
        func blocks(_ o: LevelOutcome) -> Double { Double(o.run.statistics?.blocks ?? 0) }
        ctx.add(series(spec, columns: ["入库保留", "概览直接可达", "一跳可达", "检索 Hit@5", "目标应用摘录占比", "主数据库内容块"], outcomes) { o in
            [
                "入库保留": rate(o.traces) { $0.present(.store) },
                "概览直接可达": rate(o.traces) { $0.overviewDirectWhole },
                "一跳可达": rate(o.traces) { $0.reachableWhole },
                "检索 Hit@5": o.run.searches.isEmpty ? nil : Double(o.run.searches.filter { $0.hits.prefix(5).contains { $0.relevant } }.count) / Double(o.run.searches.count),
                "目标应用摘录占比": share(o),
                "主数据库内容块": blocks(o),
            ]
        })
        let w = MetricWriter(MetricCatalog.crowdingSqueeze, datasets: [spec.id], conditions: "按构造入库；目标：微信 \(count) 条事实、各停留 \(Int(dwell)) 秒；干扰：浏览器每分钟翻 0–\(format(last.level)) 页（每页 \(linesPerPage) 行）；\(minutes) 分钟一段，概览 6000 字符")
        /// (挤压程度, 无干扰档的可达率, 最低的可达率, 最低出现在哪一档)
        func squeeze(_ test: (FactTrace) -> Bool?) -> (Double, Double, Double, Double)? {
            guard let base = rate(first.traces, test), base > 0 else { return nil }
            let loaded = outcomes.dropFirst().compactMap { o in rate(o.traces, test).map { (o.level, $0) } }
            guard let worst = loaded.min(by: { $0.1 < $1.1 }) else { return nil }
            return (max(0, 1 - worst.1 / base), base, worst.1, worst.0)
        }
        var worstLevel = last.level
        if let s = squeeze({ $0.overviewDirectWhole }) {
            worstLevel = s.3
            var m = w.value(s.0, n: first.traces.count, variant: variant, note: "直接可达率：无干扰 \(MeasureUnit.ratio.format(s.1)) → 最低 \(MeasureUnit.ratio.format(s.2))（每分钟 \(format(s.3)) 页时）；各档见压力曲线")
            m.numerator = s.2
            m.denominator = s.1
            ctx.add(m)
        } else {
            ctx.add(w.missing("无干扰档的直接可达率为 0，无法计算下降比例", variant: variant))
        }
        if let s = squeeze({ $0.reachableWhole }) {
            ctx.add(w.value(s.0, n: first.traces.count, variant: variant.map { "\($0)·一跳可达" } ?? "一跳可达", note: "一跳可达率：无干扰 \(MeasureUnit.ratio.format(s.1)) → 最低 \(MeasureUnit.ratio.format(s.2))（每分钟 \(format(s.3)) 页时）"))
        }
        for o in outcomes {
            for t in o.traces where t.overviewDirectWhole == false && o.level == worstLevel {
                ctx.add(FailureCase(item: .accessibility, dataset: o.run.datasetId, subject: t.fact.id, cause: t.reachableWhole == true ? "被挤出概览的摘录（仍可一步读到）" : "被挤出概览，也不能一步读到",
                                    detail: t.fact.statement))
            }
        }
    }

    // MARK: - 2. AX 树规模失衡

    /// 目标应用的辅助功能树很小；另一个应用的树有 N 个节点（并且读得慢）。
    static func accessibilityImbalance(_ ctx: EvalContext) async {
        guard let spec = load(ctx, "ax-imbalance") else { return }
        let outcomes = await runLevels(spec, ctx: ctx) { accessibilityImbalanceScenario(spec, level: $0) }
        ctx.add(series(spec, columns: ["目标 AX 采到", "目标入库", "目标概览直接可达", "目标窗口 AX 读取次数", "大树窗口 AX 读取次数", "因预算跳过的 AX 读取", "被截断的 AX 内容", "AX 文字占比"], outcomes) { o in
            let s = o.run.statistics
            let axBytes = Double(s?.axBlockBytes ?? 0), all = axBytes + Double(s?.blockBytes ?? 0)
            return [
                "目标 AX 采到": rate(o.traces) { $0.capturedByAX },
                "目标入库": rate(o.traces) { $0.present(.store) },
                "目标概览直接可达": rate(o.traces) { $0.overviewDirectWhole },
                "目标窗口 AX 读取次数": Double(o.run.trace.accessibilityReads["chat"] ?? 0),
                "大树窗口 AX 读取次数": Double(o.run.trace.accessibilityReads["browser"] ?? 0),
                "因预算跳过的 AX 读取": Double(o.run.trace.windowStats.axBudgetSkipped),
                "被截断的 AX 内容": Double(o.run.trace.bridge.truncatedAXContents),
                "AX 文字占比": all > 0 ? axBytes / all : nil,
            ]
        })
        if let last = outcomes.last {
            var tally = Tally()
            for t in last.traces { tally.add(t.capturedByAX, ["level": format(last.level)]) }
            ctx.add(tally.measurement(MetricWriter(MetricCatalog.axCoverage, datasets: [spec.id], conditions: "另一个应用的辅助功能树有 \(format(last.level)) 个节点"), variant: "压力：AX 树规模失衡"))
        }
    }

    // MARK: - 3. 高频切换

    static func switching(_ ctx: EvalContext) async {
        guard let spec = load(ctx, "switching") else { return }
        let outcomes = await runLevels(spec, ctx: ctx) { switchingScenario(spec, level: $0) }
        ctx.add(series(spec, columns: ["切换次数", "采集批次", "事实采到", "窗口归属正确（入库）", "采集延迟均值（秒）"], outcomes) { o in
            let delays = o.traces.compactMap(\.captureDelay)
            return [
                "切换次数": Double(o.traces.count),
                "采集批次": Double(o.run.trace.batches.count),
                "事实采到": rate(o.traces) { $0.present(.perception) },
                "窗口归属正确（入库）": rate(o.traces) { t in t.present(.store) ? (t.storeWindowCorrect == true && t.storeOtherApps.isEmpty) : nil },
                "采集延迟均值（秒）": Stats.mean(delays),
            ]
        })
        if let fastest = outcomes.first {
            var captured = Tally(), attributed = Tally()
            for t in fastest.traces {
                let app = fastest.run.scenario.window(t.fact.window)?.app ?? "?"
                captured.add(t.present(.perception), ["app": app])
                if t.present(.store) { attributed.add(t.storeWindowCorrect == true && t.storeOtherApps.isEmpty, ["app": app]) }
            }
            let conditions = "每 \(format(fastest.level)) 秒切换一次窗口，共 2 分钟"
            ctx.add(captured.measurement(MetricWriter(MetricCatalog.textCoverage, datasets: [spec.id], conditions: conditions), variant: "压力：高频切换"))
            ctx.add(attributed.measurement(MetricWriter(MetricCatalog.attributionWindow, datasets: [spec.id], conditions: conditions), variant: "压力：高频切换（入库）"))
        }
    }

    // MARK: - 4. 短暂信息

    /// 一行重要信息只出现 d 秒。四种情形各试若干次：焦点窗口里（有 / 没有输入事件）、后台窗口里、浮层（通知横幅）里。
    static func transient(_ ctx: EvalContext) async {
        guard let spec = load(ctx, "transient") else { return }
        let kinds = transientKinds
        let trials = Int(spec.parameters?["trialsPerKind"] ?? 5)
        let outcomes = await runLevels(spec, ctx: ctx) { transientScenario(spec, duration: $0) }
        ctx.add(series(spec, columns: kinds, outcomes) { o in
            var row: [String: Double?] = [:]
            for (k, kind) in kinds.enumerated() { row[kind] = rate(o.traces.filter { $0.fact.id.hasPrefix("X\(k)") }) { $0.present(.perception) } }
            return row
        })
        // 汇总到短暂状态覆盖率的一个变体：只看短于一个定时间隔的各档。
        var tally = Tally()
        for o in outcomes where o.level < (o.run.scenario.captureInterval ?? 10) {
            for t in o.traces {
                let kind = kinds[Int(String(t.fact.id.dropFirst().prefix(1))) ?? 0]
                tally.add(t.present(.perception), ["情形": kind, "停留秒数": format(o.level)])
                if !t.present(.perception), o.level >= 2 {
                    ctx.add(FailureCase(item: .capture, dataset: o.run.datasetId, subject: t.fact.id, cause: "短暂信息未采集", detail: "\(kind)，可见 \(format(o.level)) 秒"))
                }
            }
        }
        ctx.add(tally.measurement(MetricWriter(MetricCatalog.transientCoverage, datasets: [spec.id], conditions: "停留 \(spec.levels.filter { $0 < 10 }.map(format).joined(separator: "/")) 秒；四种情形各 \(trials) 次"), variant: "压力：短暂信息"))
    }

    // MARK: - 5. 长时间停留、信息量很低

    static func lowInformationDwell(_ ctx: EvalContext) async {
        guard let spec = load(ctx, "low-info-dwell") else { return }
        let outcomes = await runLevels(spec, ctx: ctx) { lowInformationDwellScenario(spec, minutes: $0) }
        ctx.add(series(spec, columns: ["采集批次", "主数据库内容块", "每批新增内容块", "目标概览直接可达", "目标一跳可达", "低信息应用摘录占比", "低信息应用时长占比"], outcomes) { o in
            let sample = o.run.overviews.first { $0.span == "whole" }
            let chars = sample?.excerptCharactersByApp ?? [:], seconds = sample?.secondsByApp ?? [:]
            let blocks = Double(o.run.statistics?.blocks ?? 0), batches = Double(o.run.trace.batches.count)
            return [
                "采集批次": batches,
                "主数据库内容块": blocks,
                "每批新增内容块": batches > 0 ? blocks / batches : nil,
                "目标概览直接可达": rate(o.traces) { $0.overviewDirectWhole },
                "目标一跳可达": rate(o.traces) { $0.reachableWhole },
                "低信息应用摘录占比": chars.isEmpty ? nil : Double(chars["Xcode"] ?? 0) / Double(max(1, chars.values.reduce(0, +))),
                "低信息应用时长占比": seconds.isEmpty ? nil : (seconds["Xcode"] ?? 0) / max(1, seconds.values.reduce(0, +)),
            ]
        })
    }

    // MARK: - 6. 后台窗口与副屏

    static func background(_ ctx: EvalContext) async {
        guard let spec = load(ctx, "background") else { return }
        let outcomes = await runLevels(spec, ctx: ctx) { backgroundScenario(spec, count: $0) }
        ctx.add(series(spec, columns: ["采到", "入库", "概览直接可达", "一跳可达", "概览里的后台摘录数"], outcomes) { o in
            [
                "采到": rate(o.traces) { $0.present(.perception) },
                "入库": rate(o.traces) { $0.present(.store) },
                "概览直接可达": rate(o.traces) { $0.overviewDirectWhole },
                "一跳可达": rate(o.traces) { $0.reachableWhole },
                "概览里的后台摘录数": Double(o.run.overviews.first { $0.span == "whole" }?.excerpts.filter(\.background).count ?? 0),
            ]
        })
        var captured = Tally(), direct = Tally(), hop = Tally()
        for o in outcomes {
            for t in o.traces {
                let by = ["后台消息数": format(o.level)]
                captured.add(t.present(.perception), by)
                if t.present(.store) {
                    direct.add(t.overviewDirectWhole == true, by)
                    hop.add(t.reachableWhole == true, by)
                    if t.reachableWhole != true {
                        ctx.add(FailureCase(item: .accessibility, dataset: o.run.datasetId, subject: t.fact.id, cause: "副屏后台窗口的消息已入库，但概览里没有、也不能一步读到", detail: t.fact.statement))
                    }
                }
            }
        }
        let conditions = "副屏上的微信窗口始终不是焦点；主屏持续工作 10 分钟；概览 6000 字符（后台窗口的份额上限 15%）"
        ctx.add(captured.measurement(MetricWriter(MetricCatalog.backgroundCoverage, datasets: [spec.id], conditions: conditions), variant: "压力：副屏后台窗口"))
        ctx.add(direct.measurement(MetricWriter(MetricCatalog.overviewDirect, datasets: [spec.id], conditions: conditions), variant: "压力：副屏后台窗口"))
        ctx.add(hop.measurement(MetricWriter(MetricCatalog.overviewOneHop, datasets: [spec.id], conditions: conditions), variant: "压力：副屏后台窗口"))
    }

    // MARK: - 7. 相似文本、不同来源

    /// 两个聊天应用里，不同的人就不同的项目说几乎一样的话，交替出现。
    static func similarText(_ ctx: EvalContext) async {
        guard let spec = load(ctx, "similar-text") else { return }
        let outcomes = await runLevels(spec, ctx: ctx) { similarTextScenario(spec, pairs: $0) }
        var app = Tally(), overview = Tally(), speaker = Tally()
        var matrix = [[0, 0, 0], [0, 0, 0]]
        for o in outcomes {
            for t in o.traces where t.present(.store) {
                let w = o.run.scenario.window(t.fact.window)!
                let by = ["app": w.app, "对数": format(o.level)]
                app.add(t.storeAppCorrect == true && t.storeOtherApps.isEmpty, by)
                guard t.overviewDirectWhole == true, let sample = o.run.overviews.first(where: { $0.span == "whole" }) else { continue }
                let sources = Array(Set(t.sightings.map(\.text)))
                guard let e = Evidence.best(sample.excerpts, text: \.text, sources: sources) else { continue }
                overview.add(e.app == w.app && e.title == w.title, by)
                // 摘录有没有带上是谁说的（辅助功能的标签）。
                speaker.add(e.text.contains(w.person ?? "\u{0}"), by)
                let row = w.app == "微信" ? 0 : 1
                matrix[row][e.app == "微信" ? 0 : (e.app == "Slack" ? 1 : 2)] += 1
                if e.app != w.app {
                    ctx.add(FailureCase(item: .attribution, dataset: o.run.datasetId, subject: t.fact.id, cause: "相似文本在概览里记在了别的应用名下", detail: "\(t.fact.statement) → \(e.app ?? "未标明")「\(e.title ?? "")」"))
                }
            }
        }
        let conditions = "两个聊天窗口并排，不同的人就不同的项目交替说几乎相同的话（只有日期不同）；按构造入库"
        ctx.add(app.measurement(MetricWriter(MetricCatalog.attributionApp, datasets: [spec.id], conditions: conditions), variant: "压力：相似文本（入库）"))
        ctx.add(overview.measurement(MetricWriter(MetricCatalog.attributionConversation, datasets: [spec.id], conditions: conditions), variant: "压力：相似文本（概览）"))
        ctx.add(speaker.measurement(MetricWriter(MetricCatalog.attributionPerson, datasets: [spec.id], conditions: conditions), variant: "压力：相似文本（概览摘录带发言人）",
                                    note: "记忆生成之前的一级：概览摘录里有没有写明是谁说的", gt: .construction))
        ctx.add(ConfusionMatrix(id: "stress.similar-text", title: "相似文本：来源应用 × 概览里所在的窗口分组", rowLabels: ["微信（林晓 / Atlas）", "Slack（赵敏 / Orion）"],
                                columnLabels: ["微信", "Slack", "未标明窗口"], counts: matrix, dataset: spec.id, note: nil))
    }

    static func runAll(_ ctx: EvalContext) async {
        let o = ctx.options
        if o.wants(.accessibility) {
            await crowding(ctx)
            await crowding(ctx, name: "crowding-backlog", variant: "积压 2 小时")
        }
        if o.wants(.capture) || o.wants(.recognition) { await accessibilityImbalance(ctx) }
        if o.wants(.capture) || o.wants(.attribution) { await switching(ctx) }
        if o.wants(.capture) { await transient(ctx) }
        if o.wants(.accessibility) || o.wants(.storage) { await lowInformationDwell(ctx) }
        if o.wants(.capture) || o.wants(.accessibility) { await background(ctx) }
        if o.wants(.attribution) { await similarText(ctx) }
    }
}
