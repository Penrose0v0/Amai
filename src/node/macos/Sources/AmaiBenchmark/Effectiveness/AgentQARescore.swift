import AmaiCore
import Foundation

/// 从一次运行保存的作答明细补评并重算 Agent QA（`amai-bench rescore`）：不重新作答、不启动被测系统。
///
/// 只有没有 Judge 结论的作答交给 Judge（同一个模型、同一版评分规则、同样的提示词），已有的结论原样保留；统计用当前的评分代码与场景文件重算。
/// 结果写进新的目录，原来的运行不改。Agent QA 之外的测量、漏斗与资源读数沿用原运行。
public enum AgentQARescore {
    public struct Failure: Error, CustomStringConvertible { public var description: String }

    /// 沿用原运行时要去掉、由重算给出的说明（按开头识别）。
    static let recomputedNotes = ["外部 Agent 问答未完成评分", "外部 Agent 问答里 ", "外部 Agent 问答（MCP 组）没有判为正确的"]

    public static func run(_ source: URL, options: BenchOptions, judgeOverride: (@Sendable () -> any ChatModel)? = nil, log: @escaping @Sendable (String) -> Void) async throws -> BenchResult {
        var result = try Bench.load(source)
        let original = result
        guard result.repeats == 1 else { throw Failure(description: "只支持没有重复（--repeat 1）的运行") }
        guard source.standardizedFileURL != options.runDirectory.standardizedFileURL, !FileManager.default.fileExists(atPath: options.runDirectory.path) else {
            throw Failure(description: "输出目录已经存在：\(options.runDirectory.path)")
        }
        var options = options
        options.scenarios = Set(original.datasets.filter { $0.mode == "perception" }.map(\.id))
        let work = options.scratch("rescore")
        defer { options.cleanup() }

        var inputs: [AgentQAEvaluator.Input] = [], rescored: [String] = [], changed: [String] = []
        for (scenario, file) in try Bench.scenarios(options) {
            let saved = source.appendingPathComponent("details/\(scenario.id)-agent-qa-trials.json")
            guard FileManager.default.fileExists(atPath: saved.path) else { throw Failure(description: "缺少作答明细 \(saved.lastPathComponent)（details/ 不在 git 里，只有运行过的机器上有）") }
            let record = try BenchmarkFiles.decoder().decode(AgentQADetails.Record.self, from: Data(contentsOf: saved))
            var artifacts = try self.artifacts(record, scenario: scenario, original: original)
            artifacts.options.judgeOverride = judgeOverride
            let judge = QAJudge(model: try judgeOverride?() ?? QARunnerV2.judge(artifacts.options.judge, work: work))
            let pending = artifacts.trials.filter { $0.completed && $0.judgment?.verdict == nil }
            if !pending.isEmpty { log("\(scenario.id)：补评 \(pending.count) 次（\(artifacts.options.judge.label)）") }
            // 排除名单只影响事实"能不能采集"的标记，不影响 Judge 看到的证据。
            let dataset = QARunnerV2.dataset(scenario, sightings: ScenarioTimeline.sightings(scenario, excluded: { _ in false }), now: artifacts.now)
            _ = await AgentQARunner.score(&artifacts.trials, dataset: dataset, judge: judge, concurrency: artifacts.options.concurrency)
            let rubrics = Set(artifacts.trials.compactMap { $0.judgment?.rubric })
            guard rubrics.count <= 1 else { throw Failure(description: "评分规则的版本不一致：\(rubrics.sorted())") }
            for p in pending {
                let j = artifacts.trials.first { $0.question == p.question && $0.group == p.group && $0.sample == p.sample }?.judgment
                rescored.append("\(scenario.id) \(p.question) \(p.group.rawValue) #\(p.sample) \(j?.verdict?.rawValue ?? "仍未评分（\(j?.error ?? "?")）")")
            }
            inputs.append(.init(datasetId: scenario.id, scenario: scenario, agentQA: artifacts))
            if let i = result.datasets.firstIndex(where: { $0.id == file.id }) {
                if result.datasets[i].sha256 != file.sha256 { changed.append(scenario.id) }
                result.datasets[i] = file
            }
        }
        guard Set(inputs.map(\.datasetId)) == options.scenarios else { throw Failure(description: "原运行的场景在仓库里找不全") }

        let ctx = EvalContext(runs: [], options: options)
        AgentQAEvaluator.evaluate(ctx, inputs)
        let agentMetrics = Set(MetricCatalog.specs(for: .agentQA).map(\.id))
        result.measurements = original.measurements.filter { !agentMetrics.contains($0.metric) } + ctx.measurements
        if let m = try assistantInScope(original, inputs) {
            let i = result.measurements.lastIndex { $0.metric == m.metric }!
            result.measurements.insert(m, at: i + 1)
        }
        result.failures = original.failures.filter { $0.item != .agentQA } + ctx.failures
        let git = BenchEnvironment.gitState()
        result.runId = options.runDirectory.lastPathComponent
        result.options["rescoredFrom"] = original.runId
        result.options["rescoredWith"] = "\(git.commit ?? "?")\(git.dirty == true ? "（有未提交改动）" : "")"
        result.comparison = nil
        result.notes = original.notes.filter { note in !recomputedNotes.contains { note.hasPrefix($0) } }
            + ctx.notes.filter { note in recomputedNotes.contains { note.hasPrefix($0) } }
        result.notes.insert("由 \(original.runId) 补评并重算：没有重新作答，原运行没有改动。补评 \(rescored.count) 次（\(rescored.isEmpty ? "无" : rescored.joined(separator: "；"))）；其余 Judge 结论原样保留。"
            + "Agent QA 的统计与失败归因全部重算；其他测量、漏斗、内置问答的失败归因沿用原运行。"
            + (changed.isEmpty ? "" : "场景文件在原运行之后有改动（\(changed.joined(separator: "、"))），这里按现在的计分规则。"), at: 0)

        // 明细：先抄原运行的，再用补评之后的覆盖 Agent QA 与失败案例。
        try FileManager.default.createDirectory(at: options.runDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source.appendingPathComponent("details"), to: options.detailsDirectory)
        for input in inputs { _ = AgentQADetails.write(input.scenario, id: input.datasetId, input.agentQA, options: options) }
        options.writeDetail("failures.json", result.failures)
        try Bench.write(result, to: options.runDirectory)
        return result
    }

    /// 保存的明细还原成评分要的结构，并确认它与现在的场景文件是同一批题。
    static func artifacts(_ record: AgentQADetails.Record, scenario: Scenario, original: BenchResult) throws -> AgentQAArtifacts {
        let questions = Dictionary(uniqueKeysWithValues: (scenario.questions ?? []).map { ($0.id, $0) })
        guard Set(record.trials.map(\.question)) == Set(questions.keys) else { throw Failure(description: "\(scenario.id) 的题目与保存的作答对不上") }
        // MCP 组与 Baseline 的提示就是问题原文；改过问题的话，旧的作答不能按新题评。
        if let t = record.trials.first(where: { $0.group != .oracle && $0.prompt != questions[$0.question]!.question }) {
            throw Failure(description: "\(scenario.id) \(t.question) 的问题在作答之后改过")
        }
        let now = AgentQARunner.now(scenario)
        guard AgentQARunner.nowText(now, timeZone: scenario.tz) == record.now else { throw Failure(description: "\(scenario.id) 的提问时刻变了：\(record.now)") }
        let judges = Set(record.trials.compactMap { $0.judgment?.judge })
        let prefix = "claude-code:"
        guard judges.count == 1, let judge = judges.first, judge.hasPrefix(prefix) || judge.hasPrefix("fake:") else {
            throw Failure(description: "认不出原来的 Judge：\(judges.sorted())")
        }
        let summary = original.options["agentQA"] ?? ""
        let model = summary.firstMatch(of: /作答 claude-code:([^（，]+)/).map { String($0.1) } ?? "?"
        var options = AgentQAOptions(model: model, judge: .claude(judge.hasPrefix(prefix) ? String(judge.dropFirst(prefix.count)) : judge))
        options.effort = summary.firstMatch(of: /effort ([^）]+)）/).map { String($0.1) }
        options.samples = record.trials.map(\.sample).max() ?? 1
        let groups = Set(record.trials.map(\.group))
        options.groups = AgentQAOptions.Group.allCases.filter(groups.contains)
        var out = AgentQAArtifacts(options: options, now: now, nowText: record.now)
        out.trials = record.trials
        out.probes = Dictionary(uniqueKeysWithValues: record.probes.map { ($0.question, $0) })
        out.presence = Dictionary(uniqueKeysWithValues: record.presence.map { ($0.fact, $0) })
        out.grants = record.grants
        return out
    }

    /// 内置助手在授权范围内的正确率。助手与评测客户端的授权相同，可交付性可以共用；旧运行没有保存逐题的判定，
    /// 所以从失败案例还原：只有可回答题全部评过分、而且失败案例的条数与正确率对得上时才给出。
    static func assistantInScope(_ original: BenchResult, _ inputs: [AgentQAEvaluator.Input]) throws -> Measurement? {
        let ms = original.measurements.filter { $0.metric == MetricCatalog.qaAccuracy.id }
        guard !ms.contains(where: { $0.variant == QAEvaluator.inScope }), let end = ms.first(where: { $0.variant == nil }),
              let correct = end.numerator, let total = end.denominator else { return nil }
        let wrong = Set(original.failures.filter { $0.item == .qa }.map { "\($0.dataset)|\($0.subject)" })
        var tally = Tally(), answerable = 0, missed = 0
        for input in inputs {
            for q in input.scenario.questions ?? [] where q.answerable {
                let ok = !wrong.contains("\(input.datasetId)|\(q.id)")
                answerable += 1
                if !ok { missed += 1 }
                if AgentFactPresence.withinGrants(q, input.agentQA.presence) == true { tally.add(ok, ["scenario": input.datasetId]) }
            }
        }
        guard Double(answerable) == total, Double(missed) == total - correct else { return nil }
        let writer = MetricWriter(MetricCatalog.qaAccuracy, datasets: end.datasets, conditions: end.conditions)
        return tally.measurement(writer, variant: QAEvaluator.inScope, note: QAEvaluator.inScopeNote + "（由失败案例还原）")
    }
}
