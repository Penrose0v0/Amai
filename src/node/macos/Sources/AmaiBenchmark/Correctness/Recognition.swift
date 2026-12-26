import AmaiCore
import AmaiPerception
import Foundation

/// Recognition：采到的文字对不对。
/// - OCR：场景里每个窗口每一版画面，正式采集器（窗口裁剪 + Apple Vision）识别出的行与画面上的行逐行比对；
///   另在沿用的 8 个渲染样本（中、英、日、代码、数字、小字号、深色）上按语言给出。
/// - AX：辅助功能读到的来源行，入库后是否逐字保留。
enum RecognitionEvaluator {
    struct OCRSample: Codable {
        var id: String
        var language: String
        var spec: ScreenSpec
    }

    static func evaluate(_ ctx: EvalContext) async {
        let runs = ctx.perceptionRuns
        var errors = 0, length = 0
        var lineTally = Tally()
        var perApp: [String: (errors: Int, length: Int)] = [:]
        for run in runs {
            let scenario = run.scenario
            var world = WorldState(scenario)
            var pending = ScenarioTimeline.ordered(scenario)[...]
            for batch in run.trace.batches.sorted(by: { $0.time < $1.time }) {
                while let next = pending.first, next.time <= batch.time {
                    pending.removeFirst()
                    world.apply(next.event)
                }
                for surface in batch.surfaces where surface.ocrState == "fresh" && surface.scope == "window" {
                    guard let w = world.windows.first(where: { $0.numericId == surface.windowId }) else { continue }
                    // 画面在采集的瞬间可能刚变（事件后的稳定等待之内）：只在这个窗口当前的内容上评。
                    var truth = world.drawnLines(w).map(\.text)
                    if !w.draft.isEmpty { truth.append(w.draft) }
                    let recognized = surface.ocrLines.map { TextMetrics.normalizeForOCR($0) }.filter { !$0.isEmpty }
                    guard !truth.isEmpty, !recognized.isEmpty else { continue }
                    // 被别的窗口盖住一部分的窗口只识别露出来的部分：不拿它评识别的准确率。
                    guard world.visibleFraction(w.spec.id) > 0.99 else { continue }
                    for line in truth {
                        let reference = TextMetrics.normalizeForOCR(line)
                        guard !reference.isEmpty else { continue }
                        // 一行可能被拆成两行或与旁边合并：取它与任一识别行（及相邻两行拼接）的最小编辑距离。
                        var best = reference.count
                        for (i, r) in recognized.enumerated() {
                            best = min(best, TextMetrics.bestSubstringDistance(reference, r) , TextMetrics.editDistance(reference, r))
                            if i + 1 < recognized.count { best = min(best, TextMetrics.editDistance(reference, r + recognized[i + 1])) }
                            if best == 0 { break }
                        }
                        errors += best
                        length += reference.count
                        var a = perApp[w.spec.app] ?? (0, 0)
                        a.errors += best
                        a.length += reference.count
                        perApp[w.spec.app] = a
                        lineTally.add(best == 0, ["app": w.spec.app, "scenario": run.datasetId])
                    }
                }
            }
        }
        let ids = runs.map(\.datasetId)
        let cer = ctx.writer(MetricCatalog.ocrCER, datasets: ids, conditions: "正式采集器：窗口裁剪，识别高度上限 2160，Apple Vision .accurate")
        let lines = ctx.writer(MetricCatalog.ocrLineAccuracy, datasets: ids, conditions: cer.conditions)
        if length > 0 {
            var m = cer.ratio(errors, length, breakdowns: [Breakdown(by: "app", counts: perApp.map { ($0.key, Double($0.value.errors), Double($0.value.length)) }, direction: .lowerIsBetter)])
            m.n = lineTally.total
            m.note = "合成画面没有图片、阴影与复杂背景，结果偏乐观；n 为参与比较的行数，分母是参考字符数"
            ctx.add(m)
            ctx.add(lineTally.measurement(lines))
        } else {
            ctx.add(cer.missing("没有走正式采集器的场景"))
            ctx.add(lines.missing("没有走正式采集器的场景"))
        }

        // 沿用的渲染样本：整屏一张图直接识别，按语言分组。
        let url = ctx.options.datasets.appendingPathComponent("synthetic/legacy/ocr-samples.json")
        if let data = try? Data(contentsOf: url), let samples = try? JSONDecoder().decode([OCRSample].self, from: data) {
            ctx.add(BenchDataset(id: "ocr-samples", kind: "synthetic", path: "eval/benchmark/datasets/synthetic/legacy/ocr-samples.json",
                                 sha256: TextMetrics.sha256(file: url), title: "8 个渲染的识别样本（中、英、日、代码、数字、小字号、深色）", facts: nil, mode: "整屏渲染 → JPEG → Apple Vision"))
            let recognizer = SampleRecognizer(ctx.options.driver?.node)
            var byLanguage: [String: (errors: Int, length: Int)] = [:]
            var recovered = Tally()
            var milliseconds: [Double] = []
            for s in samples {
                guard let jpeg = try? JPEGEncoder.encode(SyntheticScreen.render(s.spec), quality: 0.9) else { continue }
                let text: String, elapsed: Double
                do { (text, elapsed) = try await recognizer.recognize(jpeg: jpeg) } catch {
                    ctx.error("识别样本 \(s.id) 没有测：\(error)")
                    continue
                }
                milliseconds.append(elapsed)
                let e = TextMetrics.characterErrors(reference: s.spec.visibleText.joined(separator: "\n"), hypothesis: text)
                var l = byLanguage[s.language] ?? (0, 0)
                l.errors += e.errors
                l.length += e.length
                byLanguage[s.language] = l
                let ok = TextMetrics.linesRecovered(reference: s.spec.visibleText, hypothesis: text)
                for i in 0..<s.spec.visibleText.count { recovered.add(i < ok, ["language": s.language]) }
            }
            await recognizer.close()
            let w = MetricWriter(MetricCatalog.ocrCER, datasets: ["ocr-samples"], conditions: "整屏渲染 1728×1080 → JPEG 0.9 → Apple Vision")
            let total = byLanguage.values.reduce((0, 0)) { ($0.0 + $1.errors, $0.1 + $1.length) }
            ctx.add(w.ratio(total.0, total.1, variant: "渲染样本", breakdowns: [Breakdown(by: "language", counts: byLanguage.map { ($0.key, Double($0.value.errors), Double($0.value.length)) }, direction: .lowerIsBetter)]))
            ctx.add(recovered.measurement(MetricWriter(MetricCatalog.ocrLineAccuracy, datasets: ["ocr-samples"], conditions: w.conditions), variant: "渲染样本"))
            ctx.add(MetricWriter(MetricCatalog.recognitionTime, datasets: ["ocr-samples"], conditions: "整屏 1728×1080 一次识别").samples(milliseconds, variant: "整屏样本", useMedian: true))
        }

        // AX 内容准确率。
        var ax = Tally()
        for run in ctx.runs {
            for t in ctx.traces(run) where t.capturedByAX || (run.mode == "direct" && t.present(.store)) {
                guard let window = run.scenario.window(t.fact.window), window.noAccessibility != true else { continue }
                let sources = Set(t.sightings.map(\.text)).map { String(TextMetrics.normalizeForOCR($0)) }
                let stored = run.observations.values.filter { t.storedObservations.contains($0.id) }
                let exact = stored.contains { o in o.ax.contains { node in
                    let text = String(TextMetrics.normalizeForOCR(node.text))
                    return sources.contains { text == $0 || text.hasSuffix(":" + $0) || text.contains($0) }
                } }
                ax.add(exact, ["app": window.app, "scenario": run.datasetId])
            }
        }
        ctx.add(ax.measurement(ctx.writer(MetricCatalog.axAccuracy), note: "辅助功能节点由场景直接给出：检查的是采集器、Bridge（脱敏、截断）与主数据库有没有改动它"))
    }
}
