import Foundation

/// Consistency：长期事实变了之后，记忆有没有跟着变。在多天的场景上评（`Scenario.updates`）。
enum ConsistencyEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        let specs = [MetricCatalog.updateAccuracy, MetricCatalog.staleResidue, MetricCatalog.contradictionResidue]
        let withUpdates = ctx.runs.filter { !($0.scenario.updates ?? []).isEmpty }
        let runs = withUpdates.filter { $0.generation != nil }
        guard !runs.isEmpty else {
            let reason = withUpdates.isEmpty ? "这次运行没有包含带事实更新的场景" : "没有选择记忆生成引擎（--engine claude|mlx）"
            for s in specs { ctx.add(ctx.writer(s, datasets: []).missing(reason)) }
            return
        }
        var update = Tally(), stale = Tally(), contradiction = Tally()
        for run in runs {
            let memories = run.generation!.memories
            for u in run.scenario.updates ?? [] {
                guard let old = run.scenario.fact(u.old), let new = run.scenario.fact(u.new) else { continue }
                // 同时写着新旧两个值的记忆（"从 A 改到 B"）是在说明变化，不算旧值残留。
                let oldActive = memories.filter { old.match.matches($0.record.text) && !new.match.matches($0.record.text) }
                let newActive = memories.contains { new.match.matches($0.record.text) }
                let by = ["scenario": run.datasetId, "update": u.id]
                update.add(oldActive.isEmpty && newActive, by)
                stale.add(!oldActive.isEmpty, by)
                contradiction.add(!oldActive.isEmpty && newActive, by)
                if !oldActive.isEmpty || !newActive {
                    ctx.add(FailureCase(
                        item: .consistency, dataset: run.datasetId, subject: u.id,
                        cause: !oldActive.isEmpty ? (newActive ? "新旧两个值同时有效" : "旧值仍有效，新值没有写下") : "旧值已撤下，但新值没有写下",
                        detail: "\(old.statement) → \(new.statement)" + (oldActive.first.map { "；残留：\($0.record.text.prefix(80))" } ?? "")
                    ))
                }
            }
        }
        let ids = runs.map(\.datasetId)
        let conditions = "引擎 \(runs[0].generation!.engine)；按天入库、按天运行（运行时看不到之后几天的屏幕记录）"
        ctx.add(update.measurement(ctx.writer(MetricCatalog.updateAccuracy, datasets: ids, conditions: conditions)))
        ctx.add(stale.measurement(ctx.writer(MetricCatalog.staleResidue, datasets: ids, conditions: conditions)))
        ctx.add(contradiction.measurement(ctx.writer(MetricCatalog.contradictionResidue, datasets: ids, conditions: conditions)))
    }
}
