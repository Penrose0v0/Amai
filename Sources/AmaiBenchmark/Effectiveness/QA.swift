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
        var accuracy = Tally(), bare = Tally(), structured = Tally(), hallucination = Tally(), refusal = Tally(), falseRefusal = Tally()
        var permitted = Tally()
        for run in runs {
            for item in run.qa!.items {
                let q = item.question
                let by = ["scenario": run.datasetId]
                let answer = item.withAmai?.answer ?? ""
                let forbidden = (q.forbidden ?? []).contains { $0.matches(answer) }
                hallucination.add((item.withJudgment?.isUngrounded ?? false) || forbidden, by)
                if q.answerable {
                    let correct = item.withJudgment?.verdict == .correct
                    accuracy.add(correct, by)
                    bare.add(item.withoutJudgment?.verdict == .correct, by)
                    structured.add((q.match?.matches(answer) ?? false) && !forbidden, by)
                    falseRefusal.add(item.withJudgment?.abstained == true, by)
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
                    let ok = item.withJudgment?.verdict == .correct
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
        ctx.add(accuracy.measurement(w(MetricCatalog.qaAccuracy)))
        ctx.add(structured.measurement(w(MetricCatalog.qaAccuracy), variant: "要点匹配（不用 Judge）", note: "回答里出现了题目的要点、且没有命中禁止说法；措辞不在匹配表里的算错，是保守的对照", gt: .authored))
        ctx.add(permitted.measurement(w(MetricCatalog.qaAccuracy), variant: "默认授权范围内的题", note: "去掉答案只在社交 / 健康 / 财务分区里的题：那些题按默认授权本来就读不到"))
        ctx.add(bare.measurement(w(MetricCatalog.qaAccuracy), variant: "不提供 Amai 上下文", note: "同一个模型、同样的问题"))
        ctx.add(hallucination.measurement(w(MetricCatalog.qaHallucination)))
        ctx.add(refusal.measurement(w(MetricCatalog.qaCorrectRefusal)))
        ctx.add(falseRefusal.measurement(w(MetricCatalog.qaFalseRefusal)))
        if accuracy.total > 0 {
            let with = Double(accuracy.hits) / Double(accuracy.total), without = Double(bare.hits) / Double(bare.total)
            var m = w(MetricCatalog.qaGain).value(with - without, n: accuracy.total, note: "提供 \(accuracy.hits)/\(accuracy.total)，不提供 \(bare.hits)/\(bare.total)")
            // 两个比例之差的 95% 区间（同一批题目，按独立样本近似，偏保守）。
            let n = Double(accuracy.total)
            let se = ((with * (1 - with) + without * (1 - without)) / n).squareRoot()
            m.interval = [with - without - 1.96 * se, with - without + 1.96 * se]
            ctx.add(m)
        } else {
            ctx.add(w(MetricCatalog.qaGain).missing("没有可回答的题目"))
        }
        for note in qa.notes { ctx.note(note) }
    }
}
