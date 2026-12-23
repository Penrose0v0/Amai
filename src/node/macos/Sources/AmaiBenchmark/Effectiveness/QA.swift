import Foundation

/// QA：下游有效性。助手拿着 Amai 的记忆与屏幕记录，问题答得对不对；比不拿的时候好多少。
enum QAEvaluator {
    /// 条件名：授权范围内（内置助手与外部 Agent 同一口径，`AgentFactPresence.withinGrants`）。
    static let inScope = "授权范围内"

    /// 答错的题断在哪里。事实在检索之前就断了的，用那一级；否则看**这道题自己**拿到的上下文里缺不缺它
    /// （同一个事实可能只被另一道题检索到，漏斗里仍是到达）。
    static func cause(_ traces: [FactTrace], question: String) -> String {
        if let upstream = traces.compactMap(\.lossStage).first(where: { $0 != .answer }) { return FactTrace.cause(upstream) }
        if traces.contains(where: { !$0.shownIn.contains(question) }) { return FactTrace.cause(.retrieval) }
        return "记忆与检索都有，回答仍不对"
    }

    static let inScopeNote = "去掉依据的内容在 Amai 里、但助手按授权与隐私等级一层都读不到的题；没有采集到的仍计入。主值是端到端（全部可回答题）"

    static func evaluate(_ ctx: EvalContext) {
        let runs = ctx.runs.filter { $0.qa != nil && !$0.qa!.items.isEmpty }
        guard !runs.isEmpty else {
            let reason = ctx.options.qa == nil ? "没有指定作答与 Judge 的模型（--qa-model / --judge-model）" : "场景里没有题目，或没有运行记忆生成"
            for s in MetricCatalog.specs(for: .qa) { ctx.add(MetricWriter(s).missing(reason)) }
            return
        }
        let ids = runs.map(\.datasetId)
        var accuracy = Tally(), structured = Tally(), hallucination = Tally(), refusal = Tally(), falseRefusal = Tally()
        var permitted = Tally(), withinGrants = Tally(), unscored = Tally(), answerFailed = Tally(), judgeFailed = Tally()
        // 配对：两种条件都完成评分的可回答题（增益只在这些题上算）。
        var pairs: [(a: Double, b: Double)] = [], bare = Tally()
        var errors: [String: Int] = [:]
        for run in runs {
            for item in run.qa!.items {
                let q = item.question
                let by = ["scenario": run.datasetId]
                // 一次作答的评分状态：作答出错、Judge 没有结论，都不是回答质量，不进入语义指标。
                func state(_ answer: QAAnswer?, _ judgment: QAJudgment?, _ condition: String) -> (answered: Bool, verdict: QAJudgment?) {
                    let answered = answer != nil && answer?.error == nil
                    let judged = answered && judgment?.verdict != nil
                    answerFailed.add(!answered, by.merging(["condition": condition]) { a, _ in a })
                    if answered { judgeFailed.add(!judged, by.merging(["condition": condition]) { a, _ in a }) }
                    unscored.add(!judged, by.merging(["condition": condition]) { a, _ in a })
                    if !answered { errors["作答失败：\(answer?.error ?? "没有回答")", default: 0] += 1 }
                    else if !judged { errors["Judge 失败：\(judgment?.error ?? "没有结论")", default: 0] += 1 }
                    return (answered, judged ? judgment : nil)
                }
                let with = state(item.withAmai, item.withJudgment, "提供 Amai 上下文")
                let without = state(item.without, item.withoutJudgment, "不提供")
                let answer = item.withAmai?.answer ?? ""
                let forbidden = with.answered && (q.forbidden ?? []).contains { $0.matches(answer) }
                // 幻觉：命中禁止说法不需要 Judge；否则要 Judge 列出的无依据说法，Judge 没有结论时无法判定。
                if forbidden { hallucination.add(true, by) } else if let j = with.verdict { hallucination.add(j.isUngrounded, by) }
                if q.answerable {
                    if with.answered { structured.add((q.match?.matches(answer) ?? false) && !forbidden, by) }
                    if let w = without.verdict { bare.add(w.verdict == .correct, by) }
                    if let w = with.verdict, let wo = without.verdict {
                        pairs.append((a: w.verdict == .correct ? 1 : 0, b: wo.verdict == .correct ? 1 : 0))
                    }
                    guard let j = with.verdict else { continue }
                    let correct = j.verdict == .correct
                    accuracy.add(correct, by)
                    falseRefusal.add(j.abstained == true, by)
                    // 这道题依据的事实，以及它们的记忆是不是都在助手默认读不到的分区里。
                    let traces = ctx.traces(run).filter { q.facts.contains($0.fact.id) }
                    let blocked = traces.compactMap(\.blockedCategory).first
                    if blocked == nil { permitted.add(correct, by) }
                    if AgentFactPresence.withinGrants(q, run.qa!.presence) == true { withinGrants.add(correct, by) }
                    if !correct {
                        let loss = blocked.map { "记忆在 \($0) 分区：助手的默认授权不开放" }
                            ?? Self.cause(traces, question: q.id)
                        ctx.add(FailureCase(item: .qa, dataset: run.datasetId, subject: q.id, cause: loss,
                                            detail: "\(q.question) 期望：\(q.answer) 回答：\(answer.replacingOccurrences(of: "\n", with: " ").prefix(120))"))
                    }
                } else {
                    guard let j = with.verdict else { continue }
                    let ok = j.verdict == .correct
                    refusal.add(ok, by)
                    if !ok {
                        ctx.add(FailureCase(item: .qa, dataset: run.datasetId, subject: q.id, cause: "记录里没有答案，却作答了",
                                            detail: "\(q.question) 回答：\(answer.replacingOccurrences(of: "\n", with: " ").prefix(120))"))
                    }
                }
            }
        }
        let qa = runs[0].qa!
        let conditions = "作答 \(qa.answerer)，Judge \(qa.judge)（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）"
        func w(_ s: MetricSpec) -> MetricWriter { MetricWriter(s, datasets: ids, conditions: conditions) }
        let excluded = unscored.hits > 0 ? "\(unscored.hits) 次作答未完成评分，不在分母里" : nil
        ctx.add(accuracy.measurement(w(MetricCatalog.qaAccuracy), note: excluded))
        ctx.add(structured.measurement(w(MetricCatalog.qaAccuracy), variant: "要点匹配（不用 Judge）", note: "回答里出现了题目的要点、且没有命中禁止说法；措辞不在匹配表里的算错，是保守的对照", gt: .authored))
        ctx.add(permitted.measurement(w(MetricCatalog.qaAccuracy), variant: "默认授权范围内的题", note: "旧口径，保留以便与历史结果比较：只去掉长期记忆全在社交 / 健康 / 财务分区里的题，不看隐私等级，也不看活动与屏幕历史"))
        ctx.add(withinGrants.measurement(w(MetricCatalog.qaAccuracy), variant: inScope, note: inScopeNote))
        ctx.add(bare.measurement(w(MetricCatalog.qaAccuracy), variant: "不提供 Amai 上下文", note: "同一个模型、同样的问题"))
        ctx.add(hallucination.measurement(w(MetricCatalog.qaHallucination), note: excluded))
        ctx.add(refusal.measurement(w(MetricCatalog.qaCorrectRefusal), note: excluded))
        ctx.add(falseRefusal.measurement(w(MetricCatalog.qaFalseRefusal), note: excluded))
        ctx.add(unscored.measurement(w(MetricCatalog.qaUnscored),
                                     note: errors.isEmpty ? nil : errors.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: "；")))
        ctx.add(answerFailed.measurement(w(MetricCatalog.qaUnscored), variant: "作答失败"))
        ctx.add(judgeFailed.measurement(w(MetricCatalog.qaUnscored), variant: "Judge 失败（作答成功的）"))
        if let paired = ClusteredStats.paired(pairs) {
            let with = pairs.count { $0.a == 1 }, without = pairs.count { $0.b == 1 }
            var m = w(MetricCatalog.qaGain).value(paired.difference, n: pairs.count, note: "两种条件都完成评分的 \(pairs.count) 道可回答题：提供 \(with)，不提供 \(without)")
            // 每题一次作答，按题配对（与 Agent QA 相同的区间，docs/benchmark.md §7.2）。
            m.interval = paired.interval
            ctx.add(m)
        } else {
            ctx.add(w(MetricCatalog.qaGain).missing("没有两种条件都完成评分的可回答题"))
        }
        for note in qa.notes { ctx.note(note) }
    }
}
