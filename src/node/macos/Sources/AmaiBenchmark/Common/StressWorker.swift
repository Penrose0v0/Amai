import AmaiCore
import Darwin
import Foundation

// 压力实验在独立的子进程里运行（docs/benchmark.md §7.7，评测方法 2）。
//
// 原因（docs/audits/2026-12-16-memory-footprint.md §2、§9）：压力实验只在第 1 次重复里跑，留在评测进程里的内存
//（已释放、未归还的 malloc 内存，以及当时 HubClient 计时器的泄漏）会算进之后各次重复里概览、检索、问答等阶段的资源读数。
// 放到子进程里，资源阶段的读数只含共享场景自己的工作。
//
// 子进程是 `amai-bench stress-worker --request <文件> --output <文件>`：它读同一份数据集、用同样的驱动，运行
// `StressSuite.runAll`，把测量、曲线、数据集、说明、失败案例与运行错误写成 JSON；父进程原样并进自己的评测上下文。
// 评分代码、指标定义与阈值都不变，变的只是在哪个进程里运行。明细文件（概览原文）直接写进同一个运行目录。

/// 怎样启动压力实验的子进程。nil（`BenchOptions.stressWorker`）时压力实验在评测进程里运行（单元测试用）。
public struct StressWorker: Sendable {
    /// `amai-bench` 可执行文件；子命令是 `stress-worker`。
    public var executable: URL

    public init(executable: URL) { self.executable = executable }
}

/// 父进程交给子进程的运行条件：压力实验用到的全部选项。
struct StressWorkerRequest: Codable {
    var repository: String
    var datasets: String
    var runDirectory: String
    var items: [String]
    var scenarios: [String]?
    var incrementalSpan: TimeInterval
    /// Hub 驱动：测试构建的 amai-hub 与给它的环境变量。
    var hubBinary: String?
    var hubEnvironment: [String: String]?
    var hubStartTimeout: TimeInterval?
    /// 被评价的 Node 在另一个进程里时，怎样启动它。
    var node: NodeProgram?
}

/// 子进程的结果：评测上下文里压力实验写下的全部内容。
struct StressWorkerOutput: Codable {
    var measurements: [Measurement]
    var stress: [StressSeries]
    var datasets: [BenchDataset]
    var notes: [String]
    var errors: [String]
    var failures: [FailureCase]
    var confusions: [ConfusionMatrix]
}

public enum StressIsolation {
    /// 在子进程里跑压力实验，结果并进 `ctx`。子进程失败时记为运行错误（结果不完整），不退回在本进程里跑。
    static func run(_ ctx: EvalContext, worker: StressWorker) async {
        let o = ctx.options
        var request = StressWorkerRequest(
            repository: o.repository.path, datasets: o.datasets.path, runDirectory: o.runDirectory.path,
            items: EvalItem.allCases.filter(o.items.contains).map(\.rawValue), scenarios: o.scenarios.map { $0.sorted() },
            incrementalSpan: o.incrementalSpan
        )
        switch o.driver {
        case nil:
            ctx.error("压力实验没有运行：\(BenchError.noDriver)")
            return
        case let hub as HubDriver:
            request.hubBinary = hub.binary.path
            request.hubEnvironment = hub.environment
            request.hubStartTimeout = hub.startTimeout
            request.node = hub.node
        case let other?:
            ctx.error("压力实验没有运行：驱动 \(other.name) 不能交给子进程")
            return
        }
        let exchange = o.scratch("stress-worker")
        let requestFile = exchange.appendingPathComponent("request.json")
        let outputFile = exchange.appendingPathComponent("output.json")
        do {
            try JSONEncoder().encode(request).write(to: requestFile)
        } catch {
            ctx.error("压力实验没有运行：写不了子进程的参数：\(error)")
            return
        }
        o.log("压力实验：在子进程里运行（\(worker.executable.lastPathComponent) stress-worker）")
        let status = await runProcess(worker.executable, ["stress-worker", "--request", requestFile.path, "--output", outputFile.path], log: o.log)
        guard status == 0 else {
            ctx.error("压力实验的子进程失败（退出状态 \(status)）：压力实验的结果缺失")
            return
        }
        let output: StressWorkerOutput
        do {
            output = try JSONDecoder().decode(StressWorkerOutput.self, from: Data(contentsOf: outputFile))
        } catch {
            ctx.error("压力实验的子进程没有留下可读的结果：\(error)")
            return
        }
        merge(output, into: ctx)
    }

    /// 子进程的结果按原来的顺序并进评测上下文（与在本进程里运行时 `StressSuite.runAll` 写下的相同）。
    static func merge(_ output: StressWorkerOutput, into ctx: EvalContext) {
        ctx.add(output.measurements)
        for s in output.stress { ctx.add(s) }
        for d in output.datasets { ctx.add(d) }
        for n in output.notes { ctx.note(n) }
        for e in output.errors { ctx.error(e) }
        for f in output.failures { ctx.add(f) }
        for c in output.confusions { ctx.add(c) }
    }

    /// 子进程一侧：读参数、跑压力实验、写结果。日志写到标准输出，父进程逐行转给自己的日志。
    public static func runWorker(request requestFile: URL, output outputFile: URL) async throws {
        let request = try JSONDecoder().decode(StressWorkerRequest.self, from: Data(contentsOf: requestFile))
        var options = BenchOptions(repository: URL(fileURLWithPath: request.repository), runDirectory: URL(fileURLWithPath: request.runDirectory))
        options.datasets = URL(fileURLWithPath: request.datasets)
        options.items = Set(request.items.compactMap(EvalItem.init(rawValue:)))
        options.scenarios = request.scenarios.map(Set.init)
        options.incrementalSpan = request.incrementalSpan
        if let binary = request.hubBinary {
            var driver = HubDriver(binary: URL(fileURLWithPath: binary))
            driver.environment = request.hubEnvironment ?? [:]
            if let timeout = request.hubStartTimeout { driver.startTimeout = timeout }
            driver.node = request.node
            options.driver = driver
        }
        options.log = { line in print(line); fflush(stdout) }
        defer { options.cleanup() }
        let ctx = EvalContext(runs: [], options: options)
        await StressSuite.runAll(ctx)
        let output = StressWorkerOutput(
            measurements: ctx.measurements, stress: ctx.stress, datasets: ctx.datasets, notes: ctx.notes, errors: ctx.errors,
            failures: ctx.failures, confusions: ctx.confusions
        )
        try JSONEncoder().encode(output).write(to: outputFile, options: .atomic)
    }

    /// 运行子进程直到退出，标准输出逐行转给 `log`。返回退出状态（被信号结束时是负的信号编号；没有启动时是 -1）。
    static func runProcess(_ executable: URL, _ arguments: [String], log: @escaping @Sendable (String) -> Void) async -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        // 标准错误直接给终端：子进程的错误信息不经缓冲。
        let pipe = Pipe()
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            log("压力实验的子进程没有启动：\(error)")
            return -1
        }
        // 在自己的线程上读到 EOF（子进程退出、写端关闭），不占并发线程池；读完再取退出状态。
        let reader = pipe.fileHandleForReading
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                let lines = LineForwarder(log)
                while true {
                    let data = reader.availableData
                    if data.isEmpty { break }
                    lines.feed(data)
                }
                lines.flush()
                continuation.resume()
            }
        }
        while process.isRunning { try? await Deadline.sleep(seconds: 0.05) }
        return process.terminationReason == .uncaughtSignal ? -process.terminationStatus : process.terminationStatus
    }
}

/// 把字节流切成行交给日志。
private final class LineForwarder: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let log: @Sendable (String) -> Void

    init(_ log: @escaping @Sendable (String) -> Void) { self.log = log }

    func feed(_ data: Data) {
        let complete: [String] = lock.withLock {
            buffer.append(data)
            var out: [String] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                out.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
            return out
        }
        for line in complete { log(line) }
    }

    func flush() {
        let rest: Data = lock.withLock {
            defer { buffer = Data() }
            return buffer
        }
        if !rest.isEmpty { log(String(decoding: rest, as: UTF8.self)) }
    }
}
