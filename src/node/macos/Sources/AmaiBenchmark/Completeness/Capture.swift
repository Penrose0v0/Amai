import Foundation

/// Capture：屏幕上出现过的东西，感知层采到了多少。只在走正式采集器的场景上评（`mode = perception`）。
enum CaptureEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        let runs = ctx.perceptionRuns
        let ids = runs.map(\.datasetId)
        let specs = MetricCatalog.specs(for: .capture)
        guard !runs.isEmpty else {
            for s in specs { ctx.add(ctx.writer(s, datasets: []).missing("没有走正式采集器的场景（mode = perception）")) }
            return
        }
        var long = Tally(), short = Tally(), shortEventful = Tally(), shortQuiet = Tally()
        var ocr = Tally(), ax = Tally(), any = Tally(), background = Tally()
        for run in runs {
            let scenario = run.scenario
            let interval = scenario.captureInterval ?? 10
            let world = WorldState(scenario)
            let numeric = Dictionary(uniqueKeysWithValues: world.windows.map { ($0.spec.id, $0.numericId) })
            let batches = run.trace.batches
            for state in ScenarioTimeline.states(scenario) where state.capturable {
                let window = scenario.window(state.window)!
                let overlay = (window.layer ?? 0) > 0
                let captured = batches.contains { batch in
                    guard batch.time >= state.start, batch.time < state.end.addingTimeInterval(0.2) else { return false }
                    return batch.surfaces.contains { surface in
                        guard overlay || surface.windowId == numeric[state.window] else { return false }
                        guard !state.newLines.isEmpty else { return true }
                        let text = (surface.ocrLines + surface.axNodes.map(\.text)).joined(separator: "\n")
                        return state.newLines.contains { Evidence.contains(text, line: $0) }
                    }
                }
                let by = ["app": window.app, "scenario": run.datasetId]
                if state.duration >= interval {
                    long.add(captured, by)
                } else {
                    short.add(captured, by)
                    if state.eventful { shortEventful.add(captured, by) } else { shortQuiet.add(captured, by) }
                    if !captured {
                        ctx.add(FailureCase(item: .capture, dataset: run.datasetId, subject: "\(state.window)@\(Self.clock(state.start, scenario))", cause: "短暂状态未采集",
                                            detail: "停留 \(String(format: "%.1f", state.duration)) 秒，\(state.eventful ? "有" : "没有")输入事件，\(overlay ? "浮层窗口" : (state.focused ? "焦点窗口" : "后台窗口"))：\(state.newLines.first.map { String($0.prefix(30)) } ?? "")"))
                    }
                }
            }
            for t in ctx.traces(run) where t.stage(.perception).applicable {
                let window = scenario.window(t.fact.window)!
                let by = ["app": window.app, "scenario": run.datasetId]
                let captured = t.present(.perception)
                if t.sightings.contains(where: { !$0.axOnly }) { ocr.add(t.capturedByOCR, by) }
                if window.noAccessibility != true, (window.layer ?? 0) == 0 { ax.add(t.capturedByAX, by) }
                any.add(captured, by)
                let capturable = t.sightings.filter(\.capturable)
                if !capturable.isEmpty, capturable.allSatisfy({ !$0.everFocused }) {
                    background.add(captured, by.merging(["display": "display \(window.display ?? scenario.displays[0].id)"]) { a, _ in a })
                }
                if !captured {
                    let longest = t.sightings.map(\.duration).max() ?? 0
                    ctx.add(FailureCase(item: .capture, dataset: run.datasetId, subject: t.fact.id, cause: FactTrace.cause(.perception),
                                        detail: "\(t.fact.statement)（\(window.app)，可见 \(String(format: "%.1f", longest)) 秒，\((window.layer ?? 0) > 0 ? "浮层窗口" : (t.sightings.contains(where: \.everFocused) ? "焦点窗口" : "后台窗口"))）"))
                }
            }
        }
        let conditions = "正式采集器，事件触发 + \(Int(runs[0].scenario.captureInterval ?? 10)) 秒定时兜底；Apple Vision 识别"
        func w(_ s: MetricSpec) -> MetricWriter { ctx.writer(s, datasets: ids, conditions: conditions) }
        ctx.add(long.measurement(w(MetricCatalog.stateCoverage)))
        ctx.add(short.measurement(w(MetricCatalog.transientCoverage)))
        ctx.add(shortEventful.measurement(w(MetricCatalog.transientCoverage), variant: "伴随输入事件"))
        ctx.add(shortQuiet.measurement(w(MetricCatalog.transientCoverage), variant: "没有输入事件"))
        ctx.add(ocr.measurement(w(MetricCatalog.ocrCoverage)))
        ctx.add(ax.measurement(w(MetricCatalog.axCoverage), note: "场景里的辅助功能节点是直接给出的，没有经过对真实应用的树遍历"))
        ctx.add(any.measurement(w(MetricCatalog.textCoverage)))
        ctx.add(background.measurement(w(MetricCatalog.backgroundCoverage)))
    }

    static func clock(_ date: Date, _ scenario: Scenario) -> String {
        let f = DateFormatter()
        f.timeZone = scenario.tz
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }
}
