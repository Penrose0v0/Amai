import Foundation

/// Accessibility：入库的信息，记忆生成 Agent 看不看得到——概览里直接写着、一步能读到、检索得到。
enum AccessibilityEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        var directLive = Tally(), directWhole = Tally(), hopLive = Tally(), hopWhole = Tally()
        for run in ctx.runs {
            for t in ctx.traces(run) where t.isRelevant && t.present(.store) {
                let app = run.scenario.window(t.fact.window)?.app ?? "?"
                let by = ["app": app, "scenario": run.datasetId]
                if let v = t.overviewDirectLive { directLive.add(v, by) }
                if let v = t.reachableLive { hopLive.add(v, by) }
                if let v = t.overviewDirectWhole { directWhole.add(v, by) }
                if let v = t.reachableWhole { hopWhole.add(v, by) }
                if t.reachableLive == false {
                    ctx.add(FailureCase(item: .accessibility, dataset: run.datasetId, subject: t.fact.id, cause: FactTrace.cause(.reachable), detail: "\(t.fact.statement)（\(app)）"))
                }
            }
        }
        let budget = ctx.runs.first?.overviews.first?.budget ?? 6000
        let span = Int(ctx.options.incrementalSpan / 60)
        let live = "概览预算 \(budget) 字符；按增量运行的节奏每 \(span) 分钟一段"
        let whole = "概览预算 \(budget) 字符；整个场景一次（积压时的情形）"
        ctx.add(directLive.measurement(ctx.writer(MetricCatalog.overviewDirect, conditions: live)))
        ctx.add(directWhole.measurement(ctx.writer(MetricCatalog.overviewDirect, conditions: whole), variant: "整个场景一次"))
        ctx.add(hopLive.measurement(ctx.writer(MetricCatalog.overviewOneHop, conditions: live)))
        ctx.add(hopWhole.measurement(ctx.writer(MetricCatalog.overviewOneHop, conditions: whole), variant: "整个场景一次"))

        // 检索。
        let samples = ctx.runs.flatMap { run in run.searches.filter { $0.relevantTotal > 0 }.map { (run.datasetId, $0) } }
        let searchConditions = "searchObservations，关键词任一命中（match = any）"
        for k in [1, 5, 10] {
            var hit = Tally()
            for (dataset, s) in samples { hit.add(s.hits.prefix(k).contains { $0.relevant }, ["scenario": dataset]) }
            ctx.add(hit.measurement(ctx.writer(MetricCatalog.searchHit, conditions: searchConditions), variant: "K=\(k)"))
            let recalls = samples.compactMap { $0.1.recall(at: k) }
            let relevant = samples.map(\.1.relevantTotal)
            let m = ctx.writer(MetricCatalog.searchRecall, conditions: searchConditions).samples(recalls, variant: "K=\(k)",
                note: "每题的相关内容 \(relevant.min() ?? 0)–\(relevant.max() ?? 0) 条（共 \(relevant.reduce(0, +)) 条）；K 小于相关内容数的题，Recall@K 到不了 1")
            ctx.add(m)
        }
        for (dataset, s) in samples where !s.hits.prefix(10).contains(where: \.relevant) {
            ctx.add(FailureCase(item: .accessibility, dataset: dataset, subject: s.question, cause: "检索前 10 条里没有答案", detail: "检索词「\(s.query)」，返回 \(s.hits.count) 条"))
        }
    }
}
