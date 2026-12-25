import Darwin
import Foundation

/// 统一入口：选场景 → 跑正式管线 → 十六个评价项各自从同一批证据里取数 → 汇总成一份 `BenchResult`。
public enum Bench {
    public struct DatasetError: Error, CustomStringConvertible {
        public var path: String
        public var reason: String
        public var description: String { "数据集 \(path) 读不了：\(reason)" }
    }

    /// `datasets/synthetic` 与 `datasets/real-world` 下的共享场景（顶层的 .json）。
    /// 读不了或不合格的文件直接报错，不静默跳过：少跑一个场景，结果就不能和基线比。
    public static func scenarios(_ options: BenchOptions) throws -> [(scenario: Scenario, dataset: BenchDataset)] {
        var out: [(Scenario, BenchDataset)] = []
        // Agent QA 自己的场景（agent-qa/scenarios）也是合成数据，但只在 --scenario 点名时加载：
        // 不点名就混进来的话，其他评价项的数据集会跟着变，与已有基线不可比，运行时间也成倍增加。
        for (kind, folder) in [("synthetic", "synthetic"), ("synthetic", "agent-qa/scenarios"), ("real-world", "real-world")] {
            if folder == "agent-qa/scenarios", options.scenarios == nil { continue }
            let directory = options.datasets.appendingPathComponent(folder, isDirectory: true)
            let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for url in files {
                let path = "eval/benchmark/datasets/\(folder)/\(url.lastPathComponent)"
                // 同一目录下不是场景的辅助文件（脱敏误报的句子集）。
                if url.lastPathComponent == PrivacyEvaluator.benignFile { continue }
                let scenario: Scenario
                do { scenario = try Scenario.load(url) } catch { throw DatasetError(path: path, reason: "\(error)") }
                guard options.wants(scenario: scenario.id) else { continue }
                out.append((scenario, BenchDataset(
                    id: scenario.id, kind: kind, path: path, sha256: TextMetrics.sha256(file: url),
                    title: scenario.title, facts: scenario.facts.count, mode: "perception"
                )))
            }
        }
        return out
    }

    public static func run(_ options: BenchOptions, label: String, repeats: Int, cli: [String: String]) async throws -> BenchResult {
        let git = BenchEnvironment.gitState()
        let repeats = max(1, repeats)
        var result = BenchResult(
            runId: options.runDirectory.lastPathComponent, label: label, startedAt: Date(), gitCommit: git.commit, gitDirty: git.dirty,
            machine: BenchEnvironment.machine(), repeats: repeats, options: cli
        )
        defer { options.cleanup() }
        let shared = try scenarios(options)
        var perRepeat: [[Measurement]] = []
        var singleRun: Set<String> = []
        var errors: [String] = []
        for r in 0..<repeats {
            if repeats > 1 { options.log("── 第 \(r + 1)/\(repeats) 次") }
            let tag: (String) -> String = { repeats > 1 ? "第 \(r + 1) 次：\($0)" : $0 }
            var runs: [ScenarioRun] = []
            for (scenario, _) in shared {
                var o = RunOptions()
                o.engine = options.engine
                o.incrementalSpan = options.incrementalSpan
                o.readClassification = options.readClassification
                o.qa = options.engine == nil ? nil : options.qa
                o.agentQA = options.engine == nil || !options.wants(.agentQA) ? nil : options.agentQA
                o.mcpLatency = options.wants(.latency) || options.wants(.model)
                o.driver = options.driver
                o.log = options.log
                let work = options.scratch("scenario-\(scenario.id)-\(r)")
                do {
                    var run = try await ScenarioRunner.run(scenario, datasetId: scenario.id, options: o, work: work)
                    if options.keepsDatabases {
                        // 快照只供事后分析：留不下来只记错误，不丢这次重复的结果。
                        let file = options.detailsDirectory.appendingPathComponent("\(scenario.id)-\(r + 1).sqlite")
                        do {
                            try FileManager.default.createDirectory(at: options.detailsDirectory, withIntermediateDirectories: true)
                            try await run.sut.snapshotDatabase(to: file)
                        } catch { errors.append(tag("主数据库的快照没有留下：\(error)")) }
                    }
                    if let problem = await closeScenario(&run, options: options) { errors.append(tag(problem)) }
                    runs.append(run)
                } catch {
                    errors.append(tag("场景 \(scenario.id) 运行失败：\(error)"))
                    options.log("✗ \(scenario.id)：\(error)")
                }
            }
            let ctx = EvalContext(runs: runs, options: options)
            // 确定性的压力实验只跑第一次（docs/benchmark.md §7.2）；它们的测量合并时原样保留。
            let stressKeys = await evaluate(ctx, includeStress: r == 0)
            if r == 0 { singleRun = stressKeys }
            perRepeat.append(ctx.measurements)
            errors += ctx.errors.map(tag)
            let run = repeats > 1 ? r + 1 : nil
            result.failures += ctx.failures.map { var f = $0; f.run = run; return f }
            result.funnels += runs.map { var f = FunnelTable.build($0, traces: ctx.traces($0)); f.run = run; return f }
            for note in ctx.notes + runs.flatMap(\.notes) where !result.notes.contains(note) { result.notes.append(note) }
            if r == 0 {
                result.datasets = shared.map(\.dataset).filter { d in runs.contains { $0.datasetId == d.id } } + ctx.datasets
                result.confusions = ctx.confusions
                result.stress = ctx.stress
                result.resources = runs.flatMap { run in run.resources.map { ResourceRow(dataset: run.datasetId, resources: $0) } }
                result.details = writeDetails(runs, ctx: ctx, options: options)
            }
            // 每次重复结束都写一次：长时间运行中途中断也保留已完成的部分。
            result.measurements = merge(perRepeat, singleRun: singleRun, catalog: result.catalog)
            result.perRepeat = repeats > 1 ? perRepeat : nil
            result.errors = errors.isEmpty ? nil : errors
            result.gates = gates(result)
            try write(result, to: options.runDirectory)
        }
        if shared.isEmpty, result.stress.isEmpty { result.notes.append("没有找到要运行的场景（--scenario 过滤之后为空）") }
        if (try scenarios(options)).filter({ $0.dataset.kind == "real-world" }).isEmpty {
            result.notes.append("真实场景（real-world）数据集为空：需要用户本人对真实使用片段做脱敏与人工标注（格式见 eval/benchmark/datasets/real-world/README.md）。本次所有结果都来自合成与压力数据。")
        }
        result.finishedAt = Date()
        try write(result, to: options.runDirectory)
        return result
    }

    /// 一个场景的取数完成之后：先读下泄漏检查要的落盘字节，再关掉它的 Hub，确认进程已经退出（评测方法 2）。
    /// 下一个场景开始时机器上只有它自己的 Hub；之前（方法 1）场景的 Hub 要留到这一次重复的评价结束，压力实验期间同时有 3 个。
    /// 返回问题的说明（Hub 没有退出）；没有问题时为 nil。
    static func closeScenario(_ run: inout ScenarioRun, options: BenchOptions) async -> String? {
        if options.wants(.privacy), !(run.scenario.canaries ?? [:]).isEmpty { run.storeCanaryHits = await storeCanaryHits(run) }
        let pids = await run.sut.hubProcessIdentifiers()
        await run.sut.shutdown()
        let alive = pids.filter { kill($0, 0) == 0 }
        guard !alive.isEmpty else { return nil }
        return "场景 \(run.datasetId) 的 Hub（进程 \(alive.map(String.init).joined(separator: "、"))）在关闭之后仍在运行"
    }

    /// 场景的标记（canary）有没有出现在被测系统落盘的字节里，按标记名。
    static func storeCanaryHits(_ run: ScenarioRun) async -> [String: Bool] {
        let ordered = (run.scenario.canaries ?? [:]).sorted(by: { $0.key < $1.key })
        return Dictionary(uniqueKeysWithValues: zip(ordered.map(\.key), await run.sut.storeContains(ordered.map { Data($0.value.utf8) })))
    }

    /// 跑各评价项；返回只在这一次里跑的压力实验产生的测量（合并重复运行时原样保留）。
    @discardableResult
    static func evaluate(_ ctx: EvalContext, includeStress: Bool) async -> Set<String> {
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
        if o.wants(.agentQA) { AgentQAEvaluator.evaluate(ctx) }
        guard includeStress else { return [] }
        let before = Set(ctx.measurements.map(\.key))
        // 评测方法 2：压力实验在子进程里，它留下的内存与进程不影响评测进程之后各阶段的资源读数。
        if let worker = o.stressWorker { await StressIsolation.run(ctx, worker: worker) } else { await StressSuite.runAll(ctx) }
        return Set(ctx.measurements.map(\.key)).subtracting(before)
    }

    /// 重复运行的合并。
    ///
    /// - 只在一次里跑的测量（`singleRun`，确定性的压力实验）原样保留。
    /// - 其余每次都应当有：任何一次失败，合并结果就是失败；有几次没有值时用有值的几次求均值，并写明缺了几次。
    /// - 隐私硬性条件：任何一次没有测到，合并结果就没有数值（硬性条件记为未测，不是通过）；任何一次有违规，均值就大于 0（不通过）。
    /// - 数值取均值，保留每次的值与标准差，区间是 均值 ± 1.96·标准误；分组统计把各次的分子分母相加。
    /// 每一次的原始测量另存在 `BenchResult.perRepeat`。
    static func merge(_ repeats: [[Measurement]], singleRun: Set<String> = [], catalog: [MetricSpec] = MetricCatalog.all) -> [Measurement] {
        guard repeats.count > 1 else { return repeats.first ?? [] }
        var order: [String] = []
        var byKey: [String: [Int: Measurement]] = [:]
        for (i, ms) in repeats.enumerated() {
            for m in ms {
                if byKey[m.key] == nil { order.append(m.key) }
                if byKey[m.key]?[i] == nil { byKey[m.key, default: [:]][i] = m }
            }
        }
        return order.map { key in
            let present = byKey[key]!
            let first = present[present.keys.min()!]!
            if singleRun.contains(key) { return first }
            let spec = catalog.first { $0.id == first.metric }
            let all = (0..<repeats.count).map { present[$0] }
            let absent = all.enumerated().filter { $0.element == nil }.map { $0.offset + 1 }
            if let failed = all.enumerated().first(where: { $0.element?.status == .failed }) {
                var out = failed.element!
                out.note = "第 \(failed.offset + 1) 次失败：\(out.note ?? "")"
                return out
            }
            let measured = all.compactMap { $0 }.filter { $0.status == .measured && $0.value != nil }
            guard var out = measured.first else {
                var out = first
                if !absent.isEmpty { out.note = [out.note, "第 \(absent.map(String.init).joined(separator: "、")) 次没有这项测量"].compactMap { $0 }.joined(separator: "；") }
                return out
            }
            let missing = all.enumerated().filter { $0.element == nil || $0.element!.status != .measured || $0.element!.value == nil }.map { $0.offset + 1 }
            if spec?.hardGate == true, !missing.isEmpty {
                out.status = .notMeasured
                out.value = nil
                out.interval = nil
                out.note = "第 \(missing.map(String.init).joined(separator: "、")) 次没有测到：硬性条件不能只凭其余几次判为通过"
                return out
            }
            let values = measured.map { $0.value! }
            let mean = values.reduce(0, +) / Double(values.count)
            out.value = mean
            out.samples = values
            out.sd = Stats.standardDeviation(values)
            out.interval = out.sd.map { sd in
                let half = 1.96 * sd / Double(values.count).squareRoot()
                return [mean - half, mean + half]
            } ?? out.interval
            let nums = measured.compactMap(\.numerator), dens = measured.compactMap(\.denominator)
            if nums.count == measured.count { out.numerator = nums.reduce(0, +) / Double(nums.count) }
            if dens.count == measured.count { out.denominator = dens.reduce(0, +) / Double(dens.count) }
            out.breakdowns = pooled(measured.map(\.breakdowns), direction: spec?.direction ?? .info) ?? out.breakdowns
            var note = [first.note, "重复 \(values.count) 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次"]
            if !missing.isEmpty { note.append("第 \(missing.map(String.init).joined(separator: "、")) 次没有值，只用了其余 \(values.count) 次") }
            out.note = note.compactMap { $0 }.joined(separator: "；")
            return out
        }
    }

    /// 各次的分组统计相加（同样的分组维度时）；维度对不上时为 nil。
    static func pooled(_ runs: [[Breakdown]], direction: MetricDirection) -> [Breakdown]? {
        guard let first = runs.first, !first.isEmpty, runs.allSatisfy({ $0.map(\.by) == first.map(\.by) }) else { return nil }
        return first.indices.map { i in
            var sums: [String: (Double, Double)] = [:]
            for run in runs {
                for g in run[i].groups {
                    let s = sums[g.key] ?? (0, 0)
                    sums[g.key] = (s.0 + g.numerator, s.1 + g.denominator)
                }
            }
            return Breakdown(by: first[i].by, counts: sums.map { ($0.key, $0.value.0, $0.value.1) }, direction: direction)
        }
    }

    /// 隐私的硬性条件：任何一次违规都不通过。没有测到时结论为空（不是通过）。同一指标的各个变体（例如越权访问的等级与类别两个矩阵）合在一起判。
    static func gates(_ result: BenchResult) -> [GateResult] {
        result.catalog.filter(\.hardGate).map { spec in
            let ms = result.measurements.filter { $0.metric == spec.id }
            let measured = ms.filter { $0.status == .measured && $0.value != nil }
            let violations = measured.reduce(0.0) { $0 + (spec.unit == .ratio ? ($1.numerator ?? $1.value!) : $1.value!) }
            if violations == 0, measured.count < ms.count || !measured.contains(where: { $0.variant == nil }) {
                return GateResult(metric: spec.id, passed: nil, detail: ms.first { $0.status != .measured || $0.value == nil }?.note ?? "没有测量")
            }
            let checked = measured.compactMap(\.n)
            return GateResult(metric: spec.id, passed: violations == 0,
                              detail: violations == 0 ? "0 次违规（检查 \(checked.isEmpty ? "?" : String(checked.reduce(0, +))) 项）" : "\(spec.unit == .ratio ? "\(Int(violations)) 处泄漏" : "\(Int(violations)) 次违规")")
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
                // 机器可读的一份，含每道题当时给助手看的上下文：之后复核归因或重算时用。
                options.writeDetail("\(run.datasetId)-qa-answers.json", QADetailRecord(qa))
                files.append("details/\(run.datasetId)-qa-answers.json")
            }
            if let latency = run.mcpLatency {
                options.writeDetail("\(run.datasetId)-mcp-latency.json", latency)
                files.append("details/\(run.datasetId)-mcp-latency.json")
            }
            if let agent = run.agentQA {
                files += AgentQADetails.write(run, agent, options: options)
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
            throw Scenario.Invalid(description: "\(url.path) 的格式是 \(schema ?? "未知")，不是 \(BenchResult.schema)。旧格式（amai-bench/1，eval/benchmark/runs）只能用 171ff95 及更早的 amai-bench legacy 读取。")
        }
        return try BenchmarkFiles.decoder().decode(BenchResult.self, from: data)
    }
}
