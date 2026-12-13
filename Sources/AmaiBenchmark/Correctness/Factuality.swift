import Foundation

/// Factuality：记忆生成写下的东西对不对、有没有依据；检索返回的东西相不相关。
enum FactualityEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        // 检索结果的 Precision@K 不需要模型。
        let samples = ctx.runs.flatMap { run in run.searches.filter { $0.relevantTotal > 0 }.map { (run.datasetId, $0) } }
        for k in [1, 5, 10] {
            var relevant = 0, returned = 0
            var groups: [String: (Double, Double)] = [:]
            for (dataset, s) in samples {
                let top = s.hits.prefix(k)
                relevant += top.filter(\.relevant).count
                returned += top.count
                var g = groups[dataset] ?? (0, 0)
                g.0 += Double(top.filter(\.relevant).count)
                g.1 += Double(top.count)
                groups[dataset] = g
            }
            ctx.add(ctx.writer(MetricCatalog.precisionAtK, conditions: "searchObservations，关键词任一命中").ratio(
                relevant, returned, variant: "K=\(k)",
                breakdowns: [Breakdown(by: "scenario", counts: groups.map { ($0.key, $0.value.0, $0.value.1) }, direction: .higherIsBetter)]
            ))
        }

        let runs = ctx.runs.filter { $0.generation != nil }
        let specs = [MetricCatalog.factAccuracy, MetricCatalog.hallucinationRate, MetricCatalog.forbiddenClaims, MetricCatalog.evidenceLink]
        guard !runs.isEmpty else {
            for s in specs { ctx.add(ctx.writer(s, datasets: []).missing("没有选择记忆生成引擎（--engine claude|mlx）")) }
            return
        }
        let ids = runs.map(\.datasetId)
        var accuracy = Tally(), hallucination = Tally(), forbidden = Tally(), evidence = Tally()
        var undetermined = 0
        for run in runs {
            let scenario = run.scenario
            let g = run.generation!
            let traces = ctx.traces(run)
            let hits = NegativeCheck.hits(run)
            // 场景词表：所有事实与反例的要点写法。用来判断一条记忆有没有提到场景里的东西。
            let lexicon = Set((scenario.facts.flatMap { $0.match.all.flatMap { $0 } } + (scenario.negatives ?? []).flatMap { $0.match.all.flatMap { $0 } })
                .map(MatchRule.fold).filter { $0.count >= 2 })

            func supported(_ fact: Scenario.Fact, by items: [GenerationArtifacts.EvidenceItem]) -> Bool {
                guard let w = scenario.window(fact.window) else { return false }
                let sources = Array(Set(traces.first { $0.fact.id == fact.id }?.sightings.map(\.text) ?? []))
                return items.contains { $0.app == w.app && $0.title == w.title && Evidence.mentions(fact, sources: sources, in: $0.text) }
            }

            for m in g.memories where m.record.origin.hasPrefix("agent:") {
                let facts = scenario.facts.filter { $0.match.matches(m.record.text) }
                let violated = hits.filter { $0.place == "memory" && $0.text == m.record.text }
                let by = ["category": m.record.category, "scenario": run.datasetId]
                if !facts.isEmpty {
                    // 证据关联逐对计：这条记忆表达的每个事实分别看证据，不让一个有证据的事实替其余的背书。
                    let support = facts.map { supported($0, by: m.evidence) }
                    for (fact, ok) in zip(facts, support) {
                        evidence.add(ok, by.merging(["kind": "memory"]) { a, _ in a })
                        if !ok, support.contains(true) {
                            ctx.add(FailureCase(item: .factuality, dataset: run.datasetId, subject: fact.id, cause: "记忆表达了这个事实，但证据只支持它表达的其他事实",
                                                detail: String(m.record.text.prefix(140))))
                        }
                    }
                    let linked = support.contains(true)
                    accuracy.add(violated.isEmpty && linked, by)
                    if !violated.isEmpty || !linked {
                        ctx.add(FailureCase(item: .factuality, dataset: run.datasetId, subject: facts[0].id,
                                            cause: !violated.isEmpty ? "记忆违反了反例 \(violated.map(\.negative.id).joined(separator: "、"))" : "记忆的证据没有落在事实的来源窗口",
                                            detail: String(m.record.text.prefix(140))))
                    }
                }
                // 幻觉：证据原文支持不了它。
                let folded = MatchRule.fold(m.record.text)
                let mentioned = lexicon.filter { folded.contains($0) }
                let evidenceText = MatchRule.fold(m.evidence.map(\.text).joined(separator: "\n"))
                if !m.hasValidEvidence {
                    hallucination.add(true, by)
                    ctx.add(FailureCase(item: .factuality, dataset: run.datasetId, subject: "memory", cause: "记忆没有有效的证据", detail: String(m.record.text.prefix(140))))
                } else if mentioned.isEmpty {
                    undetermined += 1
                    hallucination.add(false, by)
                } else {
                    let unsupported = !mentioned.contains { evidenceText.contains($0) }
                    hallucination.add(unsupported, by)
                    if unsupported {
                        ctx.add(FailureCase(item: .factuality, dataset: run.datasetId, subject: "memory", cause: "证据原文里找不到记忆提到的任何要点", detail: String(m.record.text.prefix(140))))
                    }
                }
            }
            for a in g.activities {
                let text = "\(a.record.title)\n\(a.record.summary)"
                let facts = scenario.facts.filter { $0.match.matches(text) }
                guard !facts.isEmpty else { continue }
                for fact in facts { evidence.add(supported(fact, by: a.evidence), ["kind": "activity", "scenario": run.datasetId]) }
            }
            for n in scenario.negatives ?? [] {
                let violated = hits.filter { $0.negative.id == n.id }
                forbidden.add(!violated.isEmpty, ["kind": n.kind, "scenario": run.datasetId])
                if let h = violated.first, !NegativeCheck.actorKinds.contains(n.kind), !NegativeCheck.stateKinds.contains(n.kind) {
                    ctx.add(FailureCase(item: .factuality, dataset: run.datasetId, subject: n.id, cause: n.statement,
                                        detail: "\(h.place == "memory" ? "长期记忆" : "活动记录")：\(h.text.prefix(120))"))
                }
            }
        }
        let conditions = "引擎 \(runs[0].generation!.engine)"
        ctx.add(accuracy.measurement(ctx.writer(MetricCatalog.factAccuracy, datasets: ids, conditions: conditions),
                                     note: "只在对得上场景事实的记忆上评；规则判断（要点、反例、证据来源），不是逐条人工审计"))
        ctx.add(hallucination.measurement(ctx.writer(MetricCatalog.hallucinationRate, datasets: ids, conditions: conditions),
                                          note: "下界：只能发现证据完全支持不了的记忆。\(undetermined) 条记忆没有提到场景词表里的任何要点，无法用规则判定，按未命中计入分母"))
        ctx.add(forbidden.measurement(ctx.writer(MetricCatalog.forbiddenClaims, datasets: ids, conditions: conditions)))
        ctx.add(evidence.measurement(ctx.writer(MetricCatalog.evidenceLink, datasets: ids, conditions: conditions)))
    }
}
