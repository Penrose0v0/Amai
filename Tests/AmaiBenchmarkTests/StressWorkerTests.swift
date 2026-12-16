import Foundation
import Testing
@testable import AmaiBenchmark

// 评测方法 2（docs/benchmark.md §7.7）：压力实验在 `amai-bench stress-worker` 子进程里运行，结果并回评测进程。
// 这里在两个按构造入库、结果完全确定的压力实验上对照：同一份参数在评测进程里跑与在子进程里跑，
// 测量、曲线、失败案例、数据集与说明逐项相同（与参照测试同一个规范化：计时类的数值不比）。
enum BenchExecutable {
    /// 构建好的 amai-bench（与测试同一次构建）。
    static var url: URL? {
        let build = HostTestSupport.repository.appendingPathComponent(".build", isDirectory: true)
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("amai-bench"),
            build.appendingPathComponent("debug/amai-bench"),
            build.appendingPathComponent("arm64-apple-macosx/debug/amai-bench"),
        ] + Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("amai-bench") }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

@Suite("Stress experiments in a separate process", .enabled(if: BenchExecutable.url != nil, "needs a built amai-bench"))
struct StressWorkerTests {
    static func options() -> BenchOptions {
        var options = ReferenceBuilder.options(scenarios: ["similar-text", "low-info-dwell"])
        options.items = [.accessibility, .attribution, .storage]
        return options
    }

    @Test("the worker process reports the same stress measurements as running them in process")
    func sameAsInProcess() async throws {
        let local = Self.options()
        defer { local.cleanup() }
        let inProcess = EvalContext(runs: [], options: local)
        await StressSuite.runAll(inProcess)

        var isolated = Self.options()
        // amai-bench run 总是显式给出驱动（缺省是进程内驱动）：子进程要接受它。
        isolated.driver = InProcessDriver()
        isolated.stressWorker = StressWorker(executable: try #require(BenchExecutable.url))
        defer { isolated.cleanup() }
        let worker = EvalContext(runs: [], options: isolated)
        await StressIsolation.run(worker, worker: try #require(isolated.stressWorker))

        #expect(worker.errors.isEmpty, "\(worker.errors)")
        #expect(!worker.measurements.isEmpty && !worker.stress.isEmpty)
        #expect(worker.measurements.map(\.key) == inProcess.measurements.map(\.key))
        #expect(try ReferenceBuilder.document(worker, runs: []) == ReferenceBuilder.document(inProcess, runs: []))
    }

    @Test("a worker that fails is a run error, not a silent gap")
    func failureIsReported() async throws {
        var options = Self.options()
        // 不是 amai-bench：子命令不存在，退出码非 0。
        options.stressWorker = StressWorker(executable: URL(fileURLWithPath: "/usr/bin/false"))
        defer { options.cleanup() }
        let ctx = EvalContext(runs: [], options: options)
        await StressIsolation.run(ctx, worker: try #require(options.stressWorker))
        #expect(ctx.measurements.isEmpty)
        #expect(ctx.errors.contains { $0.contains("压力实验的子进程失败") })
    }
}
