import Foundation

// 一次运行的结果（`result.json`，schema amai-bench/2）。它是唯一的结果真源：`report.md` 只由它生成。

public struct BenchDataset: Codable, Sendable, Equatable {
    public var id: String
    /// synthetic / stress / real-world
    public var kind: String
    public var path: String
    public var sha256: String
    public var title: String
    public var facts: Int?
    /// 这次运行里它是怎样喂给管线的：perception（正式采集器）/ direct（按构造入库）/ 其他说明。
    public var mode: String?
}

public struct ConfusionMatrix: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    /// 行 = 真实归属，列 = 被记在谁名下。最后一列可以是"未出现"。
    public var rowLabels: [String]
    public var columnLabels: [String]
    public var counts: [[Int]]
    public var dataset: String
    public var note: String?
}

public struct FailureCase: Codable, Sendable, Equatable {
    public var item: EvalItem
    public var dataset: String
    /// 事实、反例或题目的 ID。
    public var subject: String
    public var cause: String
    public var detail: String
    /// 重复运行时是第几次（从 1 起）；只跑一次时为 nil。
    public var run: Int?
}

public struct GateResult: Codable, Sendable, Equatable {
    public var metric: String
    public var passed: Bool?
    public var detail: String
}

public struct ResourceRow: Codable, Sendable, Equatable {
    public var dataset: String
    public var resources: StageResources
}

/// 压力实验的一条曲线：自变量的各档与对应的测量值。
public struct StressSeries: Codable, Sendable, Equatable {
    public struct Point: Codable, Sendable, Equatable {
        public var level: String
        public var values: [String: Double]
    }

    public var id: String
    public var title: String
    public var variable: String
    public var columns: [String]
    public var points: [Point]
    public var note: String?
}

public struct BaselineComparison: Codable, Sendable {
    public var baseRunId: String
    public var baseLabel: String
    public var baseCommit: String?
    public var deltas: [MeasurementDelta]

    public init(baseRunId: String, baseLabel: String, baseCommit: String?, deltas: [MeasurementDelta]) {
        self.baseRunId = baseRunId
        self.baseLabel = baseLabel
        self.baseCommit = baseCommit
        self.deltas = deltas
    }
}

public struct BenchResult: Codable, Sendable {
    public static let schema = "amai-bench/2"
    /// 评测方法的版本（运行方式，不是评分）。1（结果文件里没有这个字段）：压力实验与资源阶段在同一个评测进程里，
    /// 场景的 Hub 留到这一次重复的评价结束；2：压力实验在独立的子进程里，每个场景取数完成就关掉它的 Hub（docs/benchmark.md §7.7）。
    public static let currentMethod = 2

    public var schema = BenchResult.schema
    /// 见 `currentMethod`。旧的结果文件没有这个字段，读出来是 nil，即方法 1。
    public var method: Int? = BenchResult.currentMethod
    public var runId: String
    public var label: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var gitCommit: String?
    public var gitDirty: Bool?
    public var machine: String
    public var repeats: Int
    public var options: [String: String]
    public var datasets: [BenchDataset] = []
    public var catalog: [MetricSpec] = MetricCatalog.all
    public var measurements: [Measurement] = []
    public var funnels: [FunnelTable] = []
    public var confusions: [ConfusionMatrix] = []
    public var stress: [StressSeries] = []
    public var failures: [FailureCase] = []
    public var gates: [GateResult] = []
    public var resources: [ResourceRow] = []
    public var notes: [String] = []
    /// 运行错误：数据集读不了、场景或压力实验跑失败。有错误时这次结果不完整，`check` 不会判为通过。
    public var errors: [String]?
    /// 重复运行时每一次的原始测量（`measurements` 是合并后的）。只跑一次时为 nil。
    public var perRepeat: [[Measurement]]?
    /// 明细文件（相对运行目录）。
    public var details: [String] = []
    /// 与指定基线的对比（运行时给了 `--baseline`，或仓库里登记了基线）。存在结果里，报告只读结果文件。
    public var comparison: BaselineComparison?

    public func spec(_ id: String) -> MetricSpec? { catalog.first { $0.id == id } }
    public func measurements(for item: EvalItem) -> [Measurement] {
        measurements.filter { m in spec(m.metric)?.item == item }
    }
}

/// 累计一个比例指标：总数，以及按若干维度分组的分子分母。
public struct Tally: Sendable {
    public private(set) var hits = 0
    public private(set) var total = 0
    private var groups: [String: [String: (hit: Int, total: Int)]] = [:]

    public init() {}

    public mutating func add(_ ok: Bool, _ by: [String: String] = [:]) {
        total += 1
        if ok { hits += 1 }
        for (dimension, key) in by {
            var g = groups[dimension, default: [:]][key] ?? (0, 0)
            g.total += 1
            if ok { g.hit += 1 }
            groups[dimension, default: [:]][key] = g
        }
    }

    public func breakdowns(_ direction: MetricDirection) -> [Breakdown] {
        groups.keys.sorted().map { dimension in
            Breakdown(by: dimension, counts: groups[dimension]!.map { ($0.key, Double($0.value.hit), Double($0.value.total)) }, direction: direction)
        }
    }

    public func measurement(_ w: MetricWriter, variant: String? = nil, note: String? = nil, gt: GroundTruthSource? = nil) -> Measurement {
        w.ratio(hits, total, variant: variant, note: note, gt: gt, breakdowns: breakdowns(w.spec.direction))
    }
}

/// 评估器共用的输入与输出收集处。
public final class EvalContext: @unchecked Sendable {
    public let runs: [ScenarioRun]
    public let traces: [String: [FactTrace]]
    public let options: BenchOptions
    private let lock = NSLock()
    private var _measurements: [Measurement] = []
    private var _confusions: [ConfusionMatrix] = []
    private var _failures: [FailureCase] = []
    private var _stress: [StressSeries] = []
    private var _notes: [String] = []
    private var _datasets: [BenchDataset] = []
    private var _errors: [String] = []

    public init(runs: [ScenarioRun], options: BenchOptions) {
        self.runs = runs
        self.options = options
        var traces: [String: [FactTrace]] = [:]
        for run in runs { traces[run.datasetId] = FactTraces.build(run) }
        self.traces = traces
    }

    /// 走正式采集器的共享场景（感知阶段的指标只在这些运行上有意义）。
    public var perceptionRuns: [ScenarioRun] { runs.filter { $0.mode == "perception" } }
    public var datasetIds: [String] { runs.map(\.datasetId) }
    public func traces(_ run: ScenarioRun) -> [FactTrace] { traces[run.datasetId] ?? [] }
    public func writer(_ spec: MetricSpec, datasets: [String]? = nil, conditions: String? = nil) -> MetricWriter {
        MetricWriter(spec, datasets: datasets ?? datasetIds, conditions: conditions)
    }

    public func add(_ m: Measurement) { lock.withLock { _measurements.append(m) } }
    public func add(_ ms: [Measurement]) { lock.withLock { _measurements += ms } }
    public func add(_ c: ConfusionMatrix) { lock.withLock { _confusions.append(c) } }
    public func add(_ f: FailureCase) { lock.withLock { _failures.append(f) } }
    public func add(_ s: StressSeries) { lock.withLock { _stress.append(s) } }
    public func add(_ d: BenchDataset) { lock.withLock { if !_datasets.contains(where: { $0.id == d.id }) { _datasets.append(d) } } }
    public func note(_ text: String) { lock.withLock { if !_notes.contains(text) { _notes.append(text) } } }
    /// 运行错误（数据集读不了、实验跑失败）：同时记进说明，并让这次结果标为不完整。
    public func error(_ text: String) { lock.withLock { if !_errors.contains(text) { _errors.append(text) } } }

    public var measurements: [Measurement] { lock.withLock { _measurements } }
    public var confusions: [ConfusionMatrix] { lock.withLock { _confusions } }
    public var failures: [FailureCase] { lock.withLock { _failures } }
    public var stress: [StressSeries] { lock.withLock { _stress } }
    public var notes: [String] { lock.withLock { _notes } }
    public var datasets: [BenchDataset] { lock.withLock { _datasets } }
    public var errors: [String] { lock.withLock { _errors } }
}

public struct BenchOptions: Sendable {
    public var repository: URL
    public var datasets: URL
    public var runDirectory: URL
    public var items: Set<EvalItem> = Set(EvalItem.allCases)
    /// 只跑这些场景（数据集 id）；nil 为全部。
    public var scenarios: Set<String>?
    public var engine: GenerationEngine?
    public var qa: QAOptions?
    /// 外部 Agent 经对外 MCP 的问答（§7.8）；nil 时不运行。
    public var agentQA: AgentQAOptions?
    /// 隐私分类器评测用的模型（Claude Code 的模型别名）；nil 时不运行。
    public var classifierModel: String?
    public var incrementalSpan: TimeInterval = 20 * 60
    /// 记忆生成时做读后分类（App 的行为）。
    public var readClassification = true
    /// 被测系统的驱动（`HubDriver`）。需要被测系统的评价项在没有驱动时记为运行错误。
    public var driver: (any SUTDriver)?
    /// 压力实验在哪里运行：给了就在子进程里（`amai-bench stress-worker`，评测方法 2）；nil 时在评测进程里（单元测试用）。
    public var stressWorker: StressWorker?
    /// 每次重复、每个场景结束时把主数据库（合成数据）的快照留在明细目录里：查"为什么读不到"时要看当时的等级与类别。
    public var keepsDatabases = false
    public var log: @Sendable (String) -> Void = { _ in }
    let scratchRoot: URL

    public init(repository: URL, runDirectory: URL) {
        self.repository = repository
        datasets = repository.appendingPathComponent("eval/benchmark/datasets", isDirectory: true)
        self.runDirectory = runDirectory
        scratchRoot = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-\(UUID().uuidString)", isDirectory: true)
    }

    /// 不经共享场景、自己建库的评价项（访问矩阵、隐私分类）用的驱动。
    func sutDriver() throws -> any SUTDriver {
        guard let driver else { throw BenchError.noDriver }
        return driver
    }

    public func wants(_ item: EvalItem) -> Bool { items.contains(item) }
    public func wants(scenario id: String) -> Bool { scenarios?.contains(id) ?? true }

    /// 临时目录（系统临时目录下，运行结束删除）。所有数据库都建在这里，不碰用户的数据目录。
    public func scratch(_ name: String) -> URL {
        let url = scratchRoot.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public func cleanup() { try? FileManager.default.removeItem(at: scratchRoot) }

    public var detailsDirectory: URL { runDirectory.appendingPathComponent("details", isDirectory: true) }

    public func writeDetail(_ name: String, text: String) {
        try? FileManager.default.createDirectory(at: detailsDirectory, withIntermediateDirectories: true)
        try? text.write(to: detailsDirectory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    public func writeDetail<T: Encodable>(_ name: String, _ value: T) {
        try? FileManager.default.createDirectory(at: detailsDirectory, withIntermediateDirectories: true)
        try? BenchmarkFiles.encoder().encode(value).write(to: detailsDirectory.appendingPathComponent(name))
    }
}

enum BenchError: Error, CustomStringConvertible {
    case noDriver

    var description: String {
        switch self {
        case .noDriver: "没有被测系统的驱动（HubDriver）"
        }
    }
}
