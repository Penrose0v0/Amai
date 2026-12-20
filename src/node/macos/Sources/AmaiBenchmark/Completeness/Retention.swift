import AmaiCore
import Foundation

/// Retention：感知输出交给 Bridge 之后，主数据库里留下了多少。Bridge 不应该留下应被脱敏的内容，所以含凭据的行不在分母里。
enum RetentionEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        var retention = Tally(), drop = Tally()
        for run in ctx.runs {
            for t in ctx.traces(run) where t.present(.perception) {
                let app = run.scenario.window(t.fact.window)?.app ?? "?"
                let stored = t.present(.store)
                retention.add(stored, ["app": app, "scenario": run.datasetId, "mode": run.mode])
                if !stored {
                    ctx.add(FailureCase(item: .retention, dataset: run.datasetId, subject: t.fact.id, cause: FactTrace.cause(.store), detail: t.fact.statement))
                }
            }
            // 去重误删除：感知输出里每一组不同的（窗口，文字行），入库后应当能在那个窗口的感知数据里原样读到。
            let canaries = Array((run.scenario.canaries ?? [:]).values)
            var storedLines: [String: Set<String>] = [:]
            for o in run.observations.values {
                let key = "\(o.app ?? "")|\(o.title ?? "")"
                for line in o.ocr + o.ax.map(\.text) { storedLines[key, default: []].insert(String(TextMetrics.normalizeForOCR(line))) }
            }
            var seen = Set<String>()
            for batch in run.trace.batches {
                for surface in batch.surfaces {
                    let key = "\(surface.app ?? "")|\(surface.title ?? "")"
                    for line in surface.ocrLines + surface.axNodes.map(\.text) {
                        let normalized = String(TextMetrics.normalizeForOCR(line))
                        guard !normalized.isEmpty, seen.insert(key + "|" + normalized).inserted else { continue }
                        // 含凭据的行按设计会被改写或扣下；超长的辅助功能文字会被截断。它们不属于"去重丢掉的"。
                        if canaries.contains(where: { line.contains($0) }) || SecretRedactor.redact(line).count > 0 { continue }
                        let kept = storedLines[key]?.contains(normalized) ?? false
                        drop.add(!kept, ["app": surface.app ?? "?", "scenario": run.datasetId])
                        if !kept, drop.hits <= 20 {
                            ctx.add(FailureCase(item: .retention, dataset: run.datasetId, subject: "\(surface.app ?? "?")「\(surface.title ?? "")」", cause: "感知输出里有、入库后读不到",
                                                detail: String(line.prefix(60))))
                        }
                    }
                }
            }
        }
        ctx.add(retention.measurement(ctx.writer(MetricCatalog.storeRetention)))
        ctx.add(drop.measurement(ctx.writer(MetricCatalog.dedupFalseDrop), note: "逐行原样比对（归一化空白与全半角）；被脱敏规则命中的行不计入"))
    }
}
