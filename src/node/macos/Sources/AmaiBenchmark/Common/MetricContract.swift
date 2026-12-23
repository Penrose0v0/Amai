import Foundation

// 统一指标契约（docs/benchmark.md §3）。
//
// 一个指标分两部分：
//   `MetricSpec`   —— 定义：是什么、怎么算、单位、被测模块、Ground Truth 从哪里来。写在 `MetricCatalog` 里，随结果一起存档。
//   `Measurement`  —— 一次测量：分子、分母、样本数、数据集、条件、数值与不确定性，以及分组统计。
// 没有测到的指标也有一条 `Measurement`（状态 `notMeasured` / `notApplicable`，带原因）：缺失的数据不会被记成 0。

/// 四个评价维度。
public enum Dimension: String, Codable, Sendable, CaseIterable {
    case completeness, correctness, efficiency, effectiveness

    public var title: String {
        switch self {
        case .completeness: "Completeness · 信息完整性"
        case .correctness: "Correctness · 信息正确性"
        case .efficiency: "Efficiency · 资源效率"
        case .effectiveness: "Effectiveness · 下游有效性"
        }
    }
}

/// 十六个评价项。
public enum EvalItem: String, Codable, Sendable, CaseIterable {
    case capture, retention, accessibility, memory
    case recognition, attribution, factuality, consistency, privacy
    case compute, energy, storage, latency, model
    case qa
    case agentQA = "agent_qa"

    public var dimension: Dimension {
        switch self {
        case .capture, .retention, .accessibility, .memory: .completeness
        case .recognition, .attribution, .factuality, .consistency, .privacy: .correctness
        case .compute, .energy, .storage, .latency, .model: .efficiency
        case .qa, .agentQA: .effectiveness
        }
    }

    public var title: String {
        switch self {
        case .capture: "Capture · 采集"
        case .retention: "Retention · 入库保留"
        case .accessibility: "Accessibility · 可达性"
        case .memory: "Memory · 记忆"
        case .recognition: "Recognition · 识别"
        case .attribution: "Attribution · 归属"
        case .factuality: "Factuality · 事实性"
        case .consistency: "Consistency · 一致性"
        case .privacy: "Privacy · 隐私"
        case .compute: "Compute · 计算"
        case .energy: "Energy · 能耗"
        case .storage: "Storage · 存储"
        case .latency: "Latency · 延迟"
        case .model: "Model · 模型用量"
        case .qa: "QA · 问答"
        case .agentQA: "Agent QA · 外部 Agent 经 MCP 问答"
        }
    }
}

/// 被测模块。
public enum TestedModule: String, Codable, Sendable {
    case perception, bridge, store, memory, assistant, system
}

/// Ground Truth 的来源。同一个数字，标准答案从哪里来决定了它有多可信。
public enum GroundTruthSource: String, Codable, Sendable {
    /// 合成场景，答案由构造决定（渲染的文字、窗口归属、出现的时刻）。
    case construction
    /// 合成场景里的判断类标注（"这件事该不该进长期记忆"），由场景作者写下，未经用户复核。
    case authored
    /// 人工标注并复核。
    case human
    /// 标签由模型生成、未经人工盲标确认：只作参考，不作结论。
    case provisional
    /// 判定由模型 Judge 给出（标准答案是合成或人工的），有噪声。
    case judge
    /// 实测（耗时、字节、token），不需要标准答案。
    case measured

    public var label: String {
        switch self {
        case .construction: "合成·按构造"
        case .authored: "合成·作者标注"
        case .human: "人工标注"
        case .provisional: "模型标注·待复核"
        case .judge: "模型 Judge"
        case .measured: "实测"
        }
    }
}

public enum MeasureUnit: String, Codable, Sendable {
    case ratio, count, milliseconds, seconds, megabytes, bytes, watts, joules, tokens, usd, score, percentPoints

    public func format(_ value: Double?) -> String {
        guard let value else { return "—" }
        switch self {
        case .ratio: return String(format: "%.1f%%", value * 100)
        case .percentPoints: return String(format: "%+.1f pp", value * 100)
        case .count, .tokens: return value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
        case .milliseconds: return value < 10 ? String(format: "%.2f ms", value) : String(format: "%.0f ms", value)
        case .seconds: return value < 10 ? String(format: "%.2f s", value) : String(format: "%.1f s", value)
        case .megabytes: return String(format: "%.1f MB", value)
        case .bytes:
            if value >= 1_048_576 { return String(format: "%.2f MB", value / 1_048_576) }
            if value >= 1024 { return String(format: "%.1f KB", value / 1024) }
            return String(format: "%.0f B", value)
        case .watts: return String(format: "%.2f W", value)
        case .joules: return String(format: "%.1f J", value)
        case .usd: return String(format: "$%.4f", value)
        case .score: return String(format: "%.3f", value)
        }
    }
}

public enum MetricDirection: String, Codable, Sendable {
    case higherIsBetter
    case lowerIsBetter
    /// 仅供参考（数量、分布），不判断好坏。
    case info
}

/// 指标的定义。
public struct MetricSpec: Codable, Sendable, Equatable, Identifiable {
    /// 稳定的标识：`<维度>.<评价项>.<名字>`。版本间按它（加上 `Measurement.variant`）对齐。
    public var id: String
    public var item: EvalItem
    public var name: String
    /// 用一两句话说清楚测的是什么、分母是什么。
    public var definition: String
    public var formula: String
    public var unit: MeasureUnit
    public var direction: MetricDirection
    public var modules: [TestedModule]
    public var groundTruth: GroundTruthSource
    /// 硬性条件：任何一次违规都单独判为不通过，不被别的指标抵消。只用于隐私。
    public var hardGate: Bool
    /// 这个指标的由来：迁移自哪个既有评测，或"新增"。
    public var provenance: String

    public var dimension: Dimension { item.dimension }

    public init(
        _ id: String, _ item: EvalItem, _ name: String, definition: String, formula: String, unit: MeasureUnit = .ratio,
        direction: MetricDirection, modules: [TestedModule], gt: GroundTruthSource, hardGate: Bool = false, provenance: String
    ) {
        self.id = "\(item.dimension.rawValue).\(item.rawValue).\(id)"
        self.item = item
        self.name = name
        self.definition = definition
        self.formula = formula
        self.unit = unit
        self.direction = direction
        self.modules = modules
        self.groundTruth = gt
        self.hardGate = hardGate
        self.provenance = provenance
    }
}

/// 一组样本的分布（耗时类指标）。
public struct Distribution: Codable, Sendable, Equatable {
    public var n: Int
    public var mean: Double
    public var sd: Double?
    public var min: Double
    public var p50: Double
    public var p95: Double
    public var max: Double

    public init?(_ values: [Double]) {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        n = s.count
        mean = s.reduce(0, +) / Double(s.count)
        sd = Stats.standardDeviation(s)
        min = s[0]
        max = s[s.count - 1]
        p50 = Stats.percentile(s, 0.5)
        p95 = Stats.percentile(s, 0.95)
    }
}

/// 分组统计：按应用、窗口、场景等。
public struct Breakdown: Codable, Sendable, Equatable {
    public struct Group: Codable, Sendable, Equatable {
        public var key: String
        public var numerator: Double
        public var denominator: Double
        public var value: Double?
        /// 按题目聚类的统计（`ClusterTally`）：这一组的题数与按题数算的 95% 区间。其他统计没有。
        public var clusters: Int?
        public var interval: [Double]?
    }

    /// 分组的维度：`app`、`window`、`scenario`、`stage`、`level` 等。
    public var by: String
    public var groups: [Group]
    /// 各组数值的算术平均（每组一票）。
    public var macro: Double?
    /// 合并分子分母之后的比值（每个样本一票）。
    public var micro: Double?
    /// 最差的一组（按指标方向）。
    public var worst: Group?

    public init(by: String, counts: [(key: String, numerator: Double, denominator: Double)], direction: MetricDirection) {
        self.by = by
        groups = counts.map { Group(key: $0.key, numerator: $0.numerator, denominator: $0.denominator, value: $0.denominator > 0 ? $0.numerator / $0.denominator : nil) }
            .sorted { $0.key < $1.key }
        let values = groups.compactMap(\.value)
        macro = values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        let n = groups.reduce(0) { $0 + $1.numerator }, d = groups.reduce(0) { $0 + $1.denominator }
        micro = d > 0 ? n / d : nil
        let scored = groups.filter { $0.value != nil }
        worst = direction == .lowerIsBetter ? scored.max { $0.value! < $1.value! } : scored.min { $0.value! < $1.value! }
    }
}

public enum MeasurementStatus: String, Codable, Sendable {
    case measured
    /// 这次运行没有测（没选引擎、没有模型、数据集不存在）。
    case notMeasured
    /// 在当前平台 / 配置下无法可靠测量（例如 GPU 时间、订阅计费下的费用）。
    case notApplicable
    case failed
}

/// 一次测量。
public struct Measurement: Codable, Sendable, Equatable {
    public var metric: String
    /// 同一个指标在不同条件下的多次测量用它区分（`stage=store`、`K=5`、`budget=6000`）。nil 是主测量。
    public var variant: String?
    public var status: MeasurementStatus
    /// 没有数值时的原因；有数值时的补充说明。
    public var note: String?
    public var value: Double?
    public var numerator: Double?
    public var denominator: Double?
    /// 样本数（比例类是分母；分布类是样本个数；重复运行时是每次的样本数）。
    public var n: Int?
    /// 重复测量时独立的抽样单位数（题数）；`n` 是作答次数。区间按它算（`ClusteredStats`）。样本各自独立时为 nil。
    public var clusters: Int?
    /// 95% 区间。比例类是 Wilson 区间；重复运行的均值是 均值 ± 1.96·标准误。
    public var interval: [Double]?
    public var distribution: Distribution?
    public var breakdowns: [Breakdown]
    /// 用到的数据集（`DatasetRef.id`）。
    public var datasets: [String]
    public var groundTruth: GroundTruthSource
    /// 适用条件与运行配置（采集间隔、预算、引擎等）。
    public var conditions: String?
    /// 重复运行时每次的值。
    public var samples: [Double]?
    public var sd: Double?
    /// 这条测量的单位与指标的单位不同时写在这里（例如计数类指标下面的一个比例型条件）。
    public var unit: MeasureUnit?

    public var key: String { variant.map { "\(metric)[\($0)]" } ?? metric }

    public init(
        metric: String, variant: String? = nil, status: MeasurementStatus = .measured, note: String? = nil, value: Double? = nil,
        numerator: Double? = nil, denominator: Double? = nil, n: Int? = nil, interval: [Double]? = nil, distribution: Distribution? = nil,
        breakdowns: [Breakdown] = [], datasets: [String] = [], groundTruth: GroundTruthSource, conditions: String? = nil
    ) {
        self.metric = metric
        self.variant = variant
        self.status = status
        self.note = note
        self.value = value
        self.numerator = numerator
        self.denominator = denominator
        self.n = n
        self.interval = interval
        self.distribution = distribution
        self.breakdowns = breakdowns
        self.datasets = datasets
        self.groundTruth = groundTruth
        self.conditions = conditions
    }
}

/// 写测量结果的小工具：从 `MetricSpec` 取 id 与默认的 GT 来源，保证每条结果都对得上一个定义。
public struct MetricWriter: Sendable {
    public let spec: MetricSpec
    public var datasets: [String]
    public var conditions: String?

    public init(_ spec: MetricSpec, datasets: [String] = [], conditions: String? = nil) {
        self.spec = spec
        self.datasets = datasets
        self.conditions = conditions
    }

    /// 比例：分母为 0 时没有数值（不是 0）。
    public func ratio(
        _ numerator: Int, _ denominator: Int, variant: String? = nil, note: String? = nil, gt: GroundTruthSource? = nil,
        breakdowns: [Breakdown] = []
    ) -> Measurement {
        guard denominator > 0 else {
            return Measurement(metric: spec.id, variant: variant, status: .notMeasured, note: [note, "分母为 0：数据集里没有适用的样本"].compactMap { $0 }.joined(separator: "；"),
                               numerator: Double(numerator), denominator: 0, n: 0, datasets: datasets, groundTruth: gt ?? spec.groundTruth, conditions: conditions)
        }
        let w = Stats.wilson(numerator, denominator)
        var m = Measurement(
            metric: spec.id, variant: variant, note: note, value: Double(numerator) / Double(denominator), numerator: Double(numerator),
            denominator: Double(denominator), n: denominator, interval: [w.low, w.high], breakdowns: breakdowns, datasets: datasets,
            groundTruth: gt ?? spec.groundTruth, conditions: conditions
        )
        if spec.unit != .ratio { m.unit = .ratio }
        return m
    }

    /// 数量或单个实测值。
    public func value(_ value: Double, n: Int? = nil, variant: String? = nil, note: String? = nil, gt: GroundTruthSource? = nil, breakdowns: [Breakdown] = []) -> Measurement {
        Measurement(metric: spec.id, variant: variant, note: note, value: value, n: n, breakdowns: breakdowns, datasets: datasets,
                    groundTruth: gt ?? spec.groundTruth, conditions: conditions)
    }

    /// 一组样本：数值取均值（`useMedian` 时取中位数），同时给出 P50 / P95。
    public func samples(_ values: [Double], variant: String? = nil, note: String? = nil, useMedian: Bool = false) -> Measurement {
        guard let d = Distribution(values) else { return missing("没有样本", variant: variant) }
        return Measurement(metric: spec.id, variant: variant, note: note, value: useMedian ? d.p50 : d.mean, n: d.n, distribution: d,
                           datasets: datasets, groundTruth: spec.groundTruth, conditions: conditions)
    }

    public func missing(_ reason: String, variant: String? = nil) -> Measurement {
        Measurement(metric: spec.id, variant: variant, status: .notMeasured, note: reason, datasets: datasets, groundTruth: spec.groundTruth, conditions: conditions)
    }

    /// 运行了但失败（与"没有运行"区分：`check` 把它算作不完整）。
    public func failed(_ reason: String, variant: String? = nil) -> Measurement {
        Measurement(metric: spec.id, variant: variant, status: .failed, note: reason, datasets: datasets, groundTruth: spec.groundTruth, conditions: conditions)
    }

    public func notApplicable(_ reason: String, variant: String? = nil) -> Measurement {
        Measurement(metric: spec.id, variant: variant, status: .notApplicable, note: reason, datasets: datasets, groundTruth: spec.groundTruth, conditions: conditions)
    }
}

public enum Stats {
    /// Wilson 95% 区间。小样本、接近 0 或 1 的比例上比正态近似可靠。
    public static func wilson(_ successes: Int, _ n: Int, z: Double = 1.959964) -> (low: Double, high: Double) {
        guard n > 0 else { return (0, 1) }
        let p = Double(successes) / Double(n), nn = Double(n)
        let denominator = 1 + z * z / nn
        let centre = (p + z * z / (2 * nn)) / denominator
        let half = z * ((p * (1 - p) / nn + z * z / (4 * nn * nn)).squareRoot()) / denominator
        return (max(0, centre - half), min(1, centre + half))
    }

    public static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    /// 样本标准差（n − 1）。
    public static func standardDeviation(_ values: [Double]) -> Double? {
        guard values.count > 1, let m = mean(values) else { return nil }
        return (values.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(values.count - 1)).squareRoot()
    }

    /// 线性插值的分位数；输入须已排序。
    public static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard let first = sorted.first else { return .nan }
        guard sorted.count > 1 else { return first }
        let position = q * Double(sorted.count - 1)
        let low = Int(position.rounded(.down)), high = min(sorted.count - 1, low + 1)
        return sorted[low] + (sorted[high] - sorted[low]) * (position - Double(low))
    }

    public static func median(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : percentile(values.sorted(), 0.5)
    }
}
