import Foundation

/// 统一入口：选场景 → 跑正式管线 → 十五个评价项各自从同一批证据里取数 → 汇总成一份 `BenchResult`。
public enum Bench {
    /// `datasets/synthetic` 与 `datasets/real-world` 下的共享场景（顶层的 .json，能按 `Scenario` 解码的）。
    public static func scenarios(_ options: BenchOptions) -> [(scenario: Scenario, dataset: BenchDataset)] {
        var out: [(Scenario, BenchDataset)] = []
        for kind in ["synthetic", "real-world"] {
            let directory = options.datasets.appendingPathComponent(kind, isDirectory: true)
            let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for url in files {
                guard let data = try? Data(contentsOf: url), let scenario = try? JSONDecoder().decode(Scenario.self, from: data) else { continue }
                guard options.wants(scenario: scenario.id) else { continue }
                out.append((scenario, BenchDataset(
                    id: scenario.id, kind: kind, path: "eval/benchmark/datasets/\(kind)/\(url.lastPathComponent)", sha256: TextMetrics.sha256(file: url),
                    title: scenario.title, facts: scenario.facts.count, mode: "perception"
                )))
            }
        }
        return out
    }

    public static func run(_ options: BenchOptions, label: String, repeats: Int, cli: [String: String]) async throws -> BenchResult {
        let git = BenchmarkRunner.gitState()
        var result = BenchResult(
            runId: options.runDirectory.lastPathComponent, label: label, startedAt: Date(), gitCommit: git.commit, gitDirty: git.dirty,
            machine: BenchmarkRunner.machine(), repeats: max(1, repeats), options: cli
        )
        defer { options.cleanup() }
        let shared = scenarios(options)
        var perRepeat: [[Measurement]] = []
        for r in 0..<max(1, repeats) {
            if repeats > 1 { options.log("── 第 \(r + 1)/\(repeats) 次") }
            var runs: [ScenarioRun] = []
            for (scenario, _) in shared {
                try scenario.validate()
                var o = RunOptions()
                o.engine = options.engine
                o.relay = options.relay
                o.incrementalSpan = options.incrementalSpan
                o.readClassification = options.readClassification
                o.qa = options.engine == nil ? nil : options.qa
                o.log = options.log
                let work = options.scratch("scenario-\(scenario.id)-\(r)")
                do {
                    runs.append(try await ScenarioRunner.run(scenario, datasetId: scenario.id, options: o, work: work))
                } catch {
                    result.notes.append("场景 \(scenario.id) 运行失败：\(error)")
                    options.log("✗ \(scenario.id)：\(error)")
                }
            }
            let ctx = EvalContext(runs: runs, options: options)
            await evaluate(ctx, includeStress: r == 0)
            perRepeat.append(ctx.measurements)
            if r == 0 {
                result.datasets = shared.map(\.dataset).filter { d in runs.contains { $0.datasetId == d.id } } + ctx.datasets
                result.funnels = runs.map { FunnelTable.build($0, traces: ctx.traces($0)) }
                result.confusions = ctx.confusions
                result.stress = ctx.stress
                result.failures = ctx.failures
                result.notes += ctx.notes + runs.flatMap(\.notes)
                result.resources = runs.flatMap { run in run.resources.map { ResourceRow(dataset: run.datasetId, resources: $0) } }
                result.details = writeDetails(runs, ctx: ctx, options: options)
            }
            // 每次重复结束都写一次：长时间运行中途中断也保留已完成的部分。
            result.measurements = merge(perRepeat)
            result.gates = gates(result)
            try write(result, to: options.runDirectory)
        }
        if shared.isEmpty, result.stress.isEmpty { result.notes.append("没有找到要运行的场景（--scenario 过滤之后为空）") }
        if !FileManager.default.fileExists(atPath: options.datasets.appendingPathComponent("real-world").path)
            || (scenarios(options).filter { $0.dataset.kind == "real-world" }).isEmpty {
            result.notes.append("真实场景（real-world）数据集为空：需要用户本人对真实使用片段做脱敏与人工标注（格式见 eval/benchmark/datasets/real-world/README.md）。本次所有结果都来自合成与压力数据。")
        }
        result.finishedAt = Date()
        result.measurements = merge(perRepeat)
        result.gates = gates(result)
        try write(result, to: options.runDirectory)
        return result
    }

    static func evaluate(_ ctx: EvalContext, includeStress: Bool) async {
        let o = ctx.options
        if o.wants(.capture) { CaptureEvaluator.evaluate(ctx) }
        if o.wants(.retention) { RetentionEvaluator.evaluate(ctx) }
        if o.wants(.accessibility) { AccessibilityEvaluator.evaluate(ctx) }
        if o.wants(.memory) { MemoryEvaluator.evaluate(ctx) }
        if o.wants(.recognition) { await RecognitionEvaluator.evaluate(ctx) }
        if o.wants(.attribution) { AttributionEvaluator.evaluate(ctx) }
        if o.wants(.factuality) { FactualityEvaluator.evaluate(ctx) }
        if o.wants(.consistency) { ConsistencyEvaluator.evaluate(ctx) }
        if o.wants(.privacy) { await PrivacyEvaluator.evaluate(ctx) }
        if o.wants(.compute) { EfficiencyEvaluator.compute(ctx) }
        if o.wants(.energy) { EfficiencyEvaluator.energy(ctx) }
        if o.wants(.storage) { EfficiencyEvaluator.storage(ctx) }
        if o.wants(.latency) { EfficiencyEvaluator.latency(ctx) }
        if o.wants(.model) { EfficiencyEvaluator.model(ctx) }
        if o.wants(.qa) { QAEvaluator.evaluate(ctx) }
        if includeStress {
            await StressSuite.runAll(ctx)
            await MemoryScenarioSet.evaluate(ctx)
        }
    }

    /// 重复运行的合并：数值取均值，保留每次的值与标准差；区间是 均值 ± 1.96·标准误。只跑了一次时原样返回。
    static func merge(_ repeats: [[Measurement]]) -> [Measurement] {
        guard let first = repeats.first else { return [] }
        guard repeats.count > 1 else { return first }
        // 压力实验等只在第一次运行里有的测量原样保留。
        return first.map { m in
            let all = repeats.compactMap { $0.first { $0.key == m.key } }
            let values = all.compactMap(\.value)
            guard all.count > 1, values.count > 1 else { return m }
            var out = m
            let mean = values.reduce(0, +) / Double(values.count)
            out.value = mean
            out.samples = values
            out.sd = Stats.standardDeviation(values)
            if let sd = out.sd {
                let half = 1.96 * sd / Double(values.count).squareRoot()
                out.interval = [mean - half, mean + half]
            }
            let nums = all.compactMap(\.numerator), dens = all.compactMap(\.denominator)
            if nums.count == all.count { out.numerator = nums.reduce(0, +) / Double(nums.count) }
            if dens.count == all.count { out.denominator = dens.reduce(0, +) / Double(dens.count) }
            out.note = [m.note, "重复 \(values.count) 次的均值；分组统计与分布来自第一次"].compactMap { $0 }.joined(separator: "；")
            if values.count < all.count { out.note! += "；\(all.count - values.count) 次没有值" }
            return out
        }
    }

    /// 隐私的硬性条件：任何一次违规都不通过。没有测到时结论为空（不是通过）。
    static func gates(_ result: BenchResult) -> [GateResult] {
        result.catalog.filter(\.hardGate).map { spec in
            let ms = result.measurements.filter { $0.metric == spec.id && $0.variant == nil }
            guard let m = ms.first, m.status == .measured, let value = m.value else {
                return GateResult(metric: spec.id, passed: nil, detail: ms.first?.note ?? "没有测量")
            }
            let violations = spec.unit == .ratio ? (m.numerator ?? value) : value
            return GateResult(metric: spec.id, passed: violations == 0,
                              detail: violations == 0 ? "0 次违规（检查 \(m.n.map(String.init) ?? "?") 项）" : "\(spec.unit == .ratio ? "\(Int(violations)) 处泄漏" : "\(Int(violations)) 次违规")")
        }
    }

    static func writeDetails(_ runs: [ScenarioRun], ctx: EvalContext, options: BenchOptions) -> [String] {
        var files: [String] = []
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        for run in runs {
            f.timeZone = run.scenario.tz
            let funnel = FunnelTable.build(run, traces: ctx.traces(run))
            options.writeDetail("\(run.datasetId)-funnel.json", funnel)
            files.append("details/\(run.datasetId)-funnel.json")
            if let sample = run.overviews.first(where: { $0.span == "whole" }) {
                options.writeDetail("\(run.datasetId)-overview.txt", text: sample.rendered)
                files.append("details/\(run.datasetId)-overview.txt")
            }
            if let g = run.generation {
                // 记忆生成写下的全部内容：人工审计事实准确率与幻觉用（合成数据）。
                var lines = ["# \(run.datasetId) · 记忆生成的产物（\(g.engine)）", "", "## 运行", ""]
                lines += g.runs.map { "- \($0.label) \($0.mode)：\($0.status)\($0.failure.map { "（\($0)）" } ?? "")，\($0.steps) 步，输入 \($0.inputTokens) token，写入 \($0.writesAccepted)/\($0.writesAccepted + $0.writesRejected)，\(Int($0.seconds)) 秒" }
                lines += ["", "## 活动记录", ""]
                lines += g.activities.sorted { $0.record.start < $1.record.start }.map { "- \(f.string(from: $0.record.start))–\(f.string(from: $0.record.end)) [\($0.record.apps.joined(separator: ", "))] **\($0.record.title)**：\($0.record.summary)" }
                lines += ["", "## 长期记忆（有效）", ""]
                lines += g.memories.map { "- [\($0.record.category)/\($0.record.section ?? "-")] \($0.record.text)（\($0.record.origin.hasPrefix("agent:") ? "agent" : $0.record.origin)；人物：\($0.people.joined(separator: "、"))；证据 \($0.evidence.count) 处）" }
                lines += ["", "## 已撤下 / 合并的记忆", ""]
                lines += g.retired.map { "- [\($0.category)/\($0.section ?? "-")] \($0.text)（\($0.status.rawValue)）" }
                options.writeDetail("\(run.datasetId)-generation.md", text: lines.joined(separator: "\n") + "\n")
                files.append("details/\(run.datasetId)-generation.md")
                options.writeDetail("\(run.datasetId)-tool-calls.json", g.toolCalls.map { ToolCallRecord(run: $0.run, tool: $0.tool, arguments: $0.arguments, text: String($0.text.prefix(4000)), isError: $0.isError) })
                files.append("details/\(run.datasetId)-tool-calls.json")
            }
            if let qa = run.qa {
                var lines = ["# \(run.datasetId) · 问答（\(qa.answerer)；Judge \(qa.judge)）", ""]
                for item in qa.items {
                    lines += [
                        "## \(item.question.id) \(item.question.question)", "", "- 期望：\(item.question.answer)",
                        "- 提供 Amai 上下文：**\(item.withJudgment?.verdict?.rawValue ?? "?")**\(item.withJudgment?.abstained == true ? "（拒答）" : "") \((item.withAmai?.answer ?? "").replacingOccurrences(of: "\n", with: " "))",
                        "- 不提供：**\(item.withoutJudgment?.verdict?.rawValue ?? "?")** \((item.without?.answer ?? "").replacingOccurrences(of: "\n", with: " "))",
                        "- Judge：\(item.withJudgment?.rationale ?? "")", "",
                    ]
                }
                options.writeDetail("\(run.datasetId)-qa.md", text: lines.joined(separator: "\n"))
                files.append("details/\(run.datasetId)-qa.md")
            }
        }
        options.writeDetail("failures.json", ctx.failures)
        files.append("details/failures.json")
        return files
    }

    public static func write(_ result: BenchResult, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try BenchmarkFiles.encoder().encode(result).write(to: directory.appendingPathComponent("result.json"))
        try BenchReport.markdown(result).write(to: directory.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
    }

    public static func load(_ path: URL) throws -> BenchResult {
        var url = path
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue { url = url.appendingPathComponent("result.json") }
        let data = try Data(contentsOf: url)
        struct Probe: Decodable { var schema: String }
        let schema = (try? BenchmarkFiles.decoder().decode(Probe.self, from: data))?.schema
        guard schema == BenchResult.schema else {
            throw Scenario.Invalid(description: "\(url.path) 的格式是 \(schema ?? "未知")，不是 \(BenchResult.schema)。旧格式（amai-bench/1，eval/benchmark/runs）用 `amai-bench legacy report|compare`。")
        }
        return try BenchmarkFiles.decoder().decode(BenchResult.self, from: data)
    }
}
