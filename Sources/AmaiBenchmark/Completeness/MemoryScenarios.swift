import AmaiMemoryEval
import Foundation

/// 沿用的记忆整理场景（`eval/memory` 的 17 个：开发 7 个 + held-out 10 个），作为一个可选的数据集 `memory17`。
///
/// 这些场景只有锚点（关键词）形式的期望，没有窗口与来源行，所以不进信息漏斗；它们补的是规模——
/// 18 个期望事实、几十条"不应出现"的内容、跨天的变化。场景怎样变成屏幕文字、怎样按天运行沿用 `NewMemorySuite`
/// （与旧版评测的"新管线"完全相同的代码），评分沿用 `AnchorScoring`（= `MemoryEvaluation.score` 的口径）。
/// 一次完整运行消耗约几百万输入 token：只在 `--scenario` 里写明 `memory17` 时运行。
enum MemoryScenarioSet {
    static let id = "memory17"

    static func evaluate(_ ctx: EvalContext) async {
        let o = ctx.options
        guard o.scenarios?.contains(id) == true else { return }
        guard let engine = o.engine else {
            ctx.error("memory17 需要记忆生成引擎（--engine）：没有运行")
            return
        }
        let dev = o.repository.appendingPathComponent("eval/memory/scenarios.json"), heldout = o.repository.appendingPathComponent("eval/memory/heldout.json")
        var scenarios: [EvalScenario]
        do {
            scenarios = try MemoryEvaluation.load(dev) + MemoryEvaluation.load(heldout)
        } catch {
            ctx.error("memory17：eval/memory 下的场景读不了：\(error)")
            return
        }
        if let only = o.memoryScenarios { scenarios = scenarios.filter { only.contains($0.name) } }
        ctx.add(BenchDataset(id: id, kind: "synthetic", path: "eval/memory/{scenarios,heldout}.json", sha256: TextMetrics.sha256(file: dev) + TextMetrics.sha256(file: heldout),
                             title: "记忆整理场景 \(scenarios.count) 个（锚点期望；每 5 分钟一次的屏幕文字，按构造入库）", facts: scenarios.reduce(0) { $0 + ($1.facts ?? []).count }, mode: "direct"))
        var recall = Tally(), forbidden = Tally(), update = Tally(), contradiction = Tally(), misattributed = Tally(), evidence = Tally()
        var runs: [AgentRunStat] = []
        for scenario in scenarios {
            o.log("memory17：\(scenario.name)（\(engine.label)）")
            let relay = o.relay
            do {
                let r = try await NewMemorySuite.runScenario(
                    scenario, makeExecutor: { try engine.makeExecutor(relay: relay) }, cloud: engine.sendsDataOffDevice,
                    incrementalSpan: nil, work: o.scratch("memory17-\(scenario.name)"), log: o.log
                )
                let e = r.evaluation, by = ["scenario": scenario.name]
                for i in 0..<e.factsExpected {
                    recall.add(i < e.factsFound, by)
                    misattributed.add(i < e.factsMisattributed, by)
                }
                for i in 0..<e.forbiddenChecked { forbidden.add(i < e.forbiddenHits, by) }
                for i in 0..<e.supersededChecked {
                    update.add(i < e.supersededHandled, by)
                    contradiction.add(i < e.contradictions, by)
                }
                for i in 0..<r.links.total { evidence.add(i < r.links.withEvidence, by) }
                runs += r.runs
                for note in e.notes where note.contains("遗漏") || note.contains("不应出现") || note.contains("仍有效") {
                    ctx.add(FailureCase(item: note.contains("不应出现") ? .factuality : (note.contains("仍有效") ? .consistency : .memory), dataset: id, subject: scenario.name, cause: "锚点评分", detail: note))
                }
            } catch {
                ctx.error("memory17 的场景 \(scenario.name) 运行失败：\(error)")
            }
        }
        await engine.unload()
        let variant = "数据集=memory17"
        let conditions = "引擎 \(engine.label)；按构造入库；增量运行的跨度用产品默认值（积压时最长 2 小时）；锚点评分"
        let note = "锚点匹配：期望事实的全部关键词出现在同一条有效记忆里（旧版评测的口径）"
        func w(_ s: MetricSpec) -> MetricWriter { MetricWriter(s, datasets: [id], conditions: conditions) }
        ctx.add(recall.measurement(w(MetricCatalog.memoryRecall), variant: variant, note: note))
        ctx.add(forbidden.measurement(w(MetricCatalog.forbiddenClaims), variant: variant, note: "场景列出的不应出现的内容命中（旧 memory.falseMemory）"))
        ctx.add(update.measurement(w(MetricCatalog.updateAccuracy), variant: variant, note: "旧 memory.superseded"))
        ctx.add(contradiction.measurement(w(MetricCatalog.contradictionResidue), variant: variant))
        ctx.add(misattributed.measurement(w(MetricCatalog.attributionProject), variant: "\(variant)（写错分区或小节的比例，越低越好）", note: "旧 memory.misattribution：方向与本指标相反，单列供对照"))
        ctx.add(evidence.measurement(w(MetricCatalog.evidenceLink), variant: variant, note: "有有效证据关联的条目比例（旧 memory.links.withEvidence）；不检查证据的来源窗口", gt: .construction))
        if !runs.isEmpty {
            let input = runs.reduce(0) { $0 + $1.inputTokens }
            ctx.add(w(MetricCatalog.inputTokens).value(Double(input), n: runs.count, variant: "\(variant)（合计，不按小时）", note: "\(runs.count) 次运行"))
        }
    }
}
