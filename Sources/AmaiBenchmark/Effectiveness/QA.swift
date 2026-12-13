import AmaiQAEval
import Foundation

/// QA：下游有效性。助手拿着 Amai 的记忆与屏幕记录，问题答得对不对；比不拿的时候好多少。
enum QAEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        let runs = ctx.runs.filter { $0.qa != nil && !$0.qa!.items.isEmpty }
        guard !runs.isEmpty else {
            let reason = ctx.options.qa == nil ? "没有指定作答与 Judge 的模型（--qa-model / --judge-model）" : "场景里没有题目，或没有运行记忆生成"
            for s in MetricCatalog.specs(for: .qa) { ctx.add(MetricWriter(s).missing(reason)) }
            return
        }
        let ids = runs.map(\.datasetId)
        var accuracy = Tally(), structured = Tally(), hallucination = Tally(), refusal = Tally(), falseRefusal = Tally()
        var permitted = Tally(), unscored = Tally(), answerFailed = Tally(), judgeFailed = Tally()
        // 配对：两种条件都完成评分的可回答题（增益只在这些题上算）。
        var pairedWith = Tally(), pairedWithout = Tally(), bare = Tally()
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
                        pairedWith.add(w.verdict == .correct, by)
                        pairedWithout.add(wo.verdict == .correct, by)
                    }
                    guard let j = with.verdict else { continue }
                    let correct = j.verdict == .correct
                    accuracy.add(correct, by)
                    falseRefusal.add(j.abstained == true, by)
                    // 这道题依据的事实，以及它们的记忆是不是都在助手默认读不到的分区里。
                    let traces = ctx.traces(run).filter { q.facts.contains($0.fact.id) }
                    let blocked = traces.compactMap(\.blockedCategory).first
                    if blocked == nil { permitted.add(correct, by) }
                    if !correct {
                        let loss = blocked.map { "记忆在 \($0) 分区：助手的默认授权不开放" }
                            ?? traces.compactMap(\.lossStage).first.map(FactTrace.cause) ?? "记忆与检索都有，回答仍不对"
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
        ctx.add(permitted.measurement(w(MetricCatalog.qaAccuracy), variant: "默认授权范围内的题", note: "去掉答案只在社交 / 健康 / 财务分区里的题：那些题按默认授权本来就读不到"))
        ctx.add(bare.measurement(w(MetricCatalog.qaAccuracy), variant: "不提供 Amai 上下文", note: "同一个模型、同样的问题"))
        ctx.add(hallucination.measurement(w(MetricCatalog.qaHallucination), note: excluded))
        ctx.add(refusal.measurement(w(MetricCatalog.qaCorrectRefusal), note: excluded))
        ctx.add(falseRefusal.measurement(w(MetricCatalog.qaFalseRefusal), note: excluded))
        ctx.add(unscored.measurement(w(MetricCatalog.qaUnscored),
                                     note: errors.isEmpty ? nil : errors.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: "；")))
        ctx.add(answerFailed.measurement(w(MetricCatalog.qaUnscored), variant: "作答失败"))
        ctx.add(judgeFailed.measurement(w(MetricCatalog.qaUnscored), variant: "Judge 失败（作答成功的）"))
        if pairedWith.total > 0 {
            let with = Double(pairedWith.hits) / Double(pairedWith.total), without = Double(pairedWithout.hits) / Double(pairedWithout.total)
            var m = w(MetricCatalog.qaGain).value(with - without, n: pairedWith.total, note: "两种条件都完成评分的 \(pairedWith.total) 道可回答题：提供 \(pairedWith.hits)，不提供 \(pairedWithout.hits)")
            // 两个比例之差的 95% 区间（同一批题目，按独立样本近似，偏保守）。
            let n = Double(pairedWith.total)
            let se = ((with * (1 - with) + without * (1 - without)) / n).squareRoot()
            m.interval = [with - without - 1.96 * se, with - without + 1.96 * se]
            ctx.add(m)
        } else {
            ctx.add(w(MetricCatalog.qaGain).missing("没有两种条件都完成评分的可回答题"))
        }
        for note in qa.notes { ctx.note(note) }
    }
}
