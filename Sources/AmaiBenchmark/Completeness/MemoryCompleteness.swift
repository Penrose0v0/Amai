import Foundation

/// Memory：该进活动记录、该进长期记忆的事实，记忆生成写下了多少；以及中间一级——Agent 到底读到了没有。
enum MemoryEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        let runs = ctx.runs.filter { $0.generation != nil }
        let specs = [MetricCatalog.agentRead, MetricCatalog.activityRecall, MetricCatalog.memoryRecall]
        guard !runs.isEmpty else {
            for s in specs { ctx.add(ctx.writer(s, datasets: []).missing("没有选择记忆生成引擎（--engine claude|mlx）")) }
            return
        }
        let ids = runs.map(\.datasetId)
        var read = Tally(), activity = Tally(), memory = Tally()
        for run in runs {
            for t in ctx.traces(run) {
                let app = run.scenario.window(t.fact.window)?.app ?? "?"
                let by = ["app": app, "scenario": run.datasetId, "importance": t.fact.importance ?? "normal"]
                if t.isRelevant, t.present(.store) { read.add(!t.readTools.isEmpty, by) }
                for (stage, expected) in [(FunnelStage.activity, t.fact.expect?.activity == true), (.memory, t.fact.expect?.memory == true)] where expected {
                    let present = t.present(stage)
                    if stage == .activity { activity.add(present, by) } else { memory.add(present, by) }
                    if !present {
                        // 缺在哪一级：到这一级为止的第一处缺口，不一定是记忆生成的问题。
                        let cause = FactTrace.cause(t.firstGap(upTo: stage) ?? stage)
                        ctx.add(FailureCase(item: .memory, dataset: run.datasetId, subject: t.fact.id, cause: cause,
                                            detail: "\(t.fact.statement)（\(app)；期望进\(stage == .activity ? "活动记录" : "长期记忆")）"))
                    }
                }
            }
        }
        let engine = runs[0].generation!.engine
        let conditions = "引擎 \(engine)；增量运行每 \(Int(ctx.options.incrementalSpan / 60)) 分钟一段 + 日终"
        ctx.add(read.measurement(ctx.writer(MetricCatalog.agentRead, datasets: ids, conditions: conditions)))
        ctx.add(activity.measurement(ctx.writer(MetricCatalog.activityRecall, datasets: ids, conditions: conditions),
                                     note: "要点组匹配活动的标题与摘要，且时间对得上（±30 分钟）；改写后要点写法不在匹配表里的会被算作遗漏"))
        ctx.add(memory.measurement(ctx.writer(MetricCatalog.memoryRecall, datasets: ids, conditions: conditions),
                                   note: "要点组匹配有效记忆的正文；「该不该进记忆」是场景作者的判断"))
    }
}
