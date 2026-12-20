import Foundation

/// 开发时用的探针：把一个场景跑过采集与入库，打印每个事实在各阶段的情况。不写结果文件。
public enum ScenarioProbe {
    public static func run(_ url: URL, mode: String, driver: any SUTDriver) async throws {
        let scenario = try Scenario.load(url)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var options = RunOptions()
        options.mode = mode
        options.driver = driver
        options.log = { print("  \($0)") }
        let started = Date()
        let run = try await ScenarioRunner.run(scenario, datasetId: scenario.id, options: options, work: work)
        print("用时 \(Int(Date().timeIntervalSince(started))) 秒；tick \(run.trace.ticks.count)，批次 \(run.trace.batches.count)，感知数据 \(run.observations.count)")
        var outcomes: [String: Int] = [:]
        for t in run.trace.ticks { outcomes["\(t.trigger)→\(t.outcome)", default: 0] += 1 }
        print(outcomes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "，"))
        let s = run.trace.windowStats
        print("OCR fresh \(s.ocrFresh) reused \(s.ocrReused) deferred \(s.ocrDeferred) failed \(s.ocrFailed)；AX fresh \(s.axFresh) reused \(s.axReused) budgetSkipped \(s.axBudgetSkipped)")
        let traces = FactTraces.build(run)
        for t in traces {
            print("\(t.fact.id) \(t.stages.map { "\($0.stage.rawValue)=\($0.present.map { $0 ? "✓" : "✗" } ?? "-")" }.joined(separator: " "))  \(t.fact.statement.prefix(24))")
        }
        for r in run.resources { print("\(r.stage)：wall \(String(format: "%.1f", r.wallSeconds))s cpu \(String(format: "%.1f", r.cpuSeconds))s energy \(r.energyJoules.map { String(format: "%.1f J", $0) } ?? "—") gpu \(r.gpuSeconds.map { String(format: "%.2f s", $0) } ?? "—") peak \(Int(r.peakFootprintMB)) MB") }
        if let o = run.overviews.first { print("—— 概览（whole）——\n\(o.rendered.prefix(3000))") }
    }
}
