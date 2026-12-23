import Foundation

// 重复测量的统计（docs/benchmark.md §7.2）。
//
// 同一道题作答几次，得到的不是几个独立的样本：题目难不难、Amai 里有没有这件事，对这几次是共同的。把每次作答当作独立样本，
// 区间会偏窄（模拟：名义 95% 的区间实际只覆盖 73%–92%）。这里以**题目**为抽样单位：
//   - 比例：Wilson 区间，样本量取题数。重复作答只让每道题的估计更稳，不增加样本量——等于按"同一题的几次作答完全相关"算，
//     实际相关性低于 1 时偏保守（模拟的覆盖率 95%–99.7%）；0% 与 100% 时区间也不会退化成一个点。
//   - 配对差：每道题先取两组各自的正确率，再用 Newcombe 的配对混合区间（两个 Wilson 区间按题目级的相关系数合并）；
//     另给出题目级的符号置换检验（两组没有差别时，每道题的差的符号可以任意翻转）。
// 它们只回答"换一批同类的题会怎样"。同一场景的题共享一次记忆生成，场景之间、记忆生成重复之间的波动不在区间里。

/// 按题目聚类的比例：总的分子分母、每道题的分子分母，以及分组统计（每组带自己的题数与区间）。
public struct ClusterTally: Sendable {
    struct Count: Sendable, Equatable {
        var hits = 0
        var total = 0
        mutating func add(_ ok: Bool) {
            total += 1
            if ok { hits += 1 }
        }
        var rate: Double { total > 0 ? Double(hits) / Double(total) : 0 }
    }

    private(set) var overall = Count()
    private(set) var clusters: [String: Count] = [:]
    /// 维度 → 组 → 题目 → 计数
    private var groups: [String: [String: [String: Count]]] = [:]

    public init() {}

    public var hits: Int { overall.hits }
    public var total: Int { overall.total }

    public mutating func add(_ ok: Bool, cluster: String, _ by: [String: String] = [:]) {
        overall.add(ok)
        clusters[cluster, default: Count()].add(ok)
        for (dimension, key) in by { groups[dimension, default: [:]][key, default: [:]][cluster, default: Count()].add(ok) }
    }

    public func breakdowns(_ direction: MetricDirection) -> [Breakdown] {
        groups.keys.sorted().map { dimension in
            var out = Breakdown(by: dimension, counts: groups[dimension]!.map { key, clusters in
                (key, Double(clusters.values.reduce(0) { $0 + $1.hits }), Double(clusters.values.reduce(0) { $0 + $1.total }))
            }, direction: direction)
            for i in out.groups.indices {
                let clusters = groups[dimension]![out.groups[i].key]!
                out.groups[i].clusters = clusters.count
                out.groups[i].interval = out.groups[i].value.map { ClusteredStats.interval(rate: $0, clusters: clusters.count) }
            }
            if let worst = out.worst { out.worst = out.groups.first { $0.key == worst.key } }
            return out
        }
    }

    public func measurement(_ w: MetricWriter, variant: String? = nil, note: String? = nil, gt: GroundTruthSource? = nil) -> Measurement {
        var m = w.ratio(hits, total, variant: variant, note: note, gt: gt, breakdowns: breakdowns(w.spec.direction))
        guard total > 0, let value = m.value else { return m }
        m.clusters = clusters.count
        m.interval = ClusteredStats.interval(rate: value, clusters: clusters.count)
        return m
    }
}

public enum ClusteredStats {
    /// 比例的 95% Wilson 区间，样本量是题数（`rate` 可以不是 k/n 的整数倍）。
    public static func interval(rate p: Double, clusters: Int) -> [Double] {
        guard clusters > 0 else { return [0, 1] }
        let z = 1.959964, n = Double(clusters)
        let denominator = 1 + z * z / n
        let centre = (p + z * z / (2 * n)) / denominator
        let half = z * (p * (1 - p) / n + z * z / (4 * n * n)).squareRoot() / denominator
        // p 是 0 或 1 时，端点按定义就是 0 或 1（浮点误差会差一点点，区间不能把点估计排除在外）。
        return [p <= 0 ? 0 : max(0, centre - half), p >= 1 ? 1 : min(1, centre + half)]
    }

    public struct Paired: Sendable, Equatable {
        /// a − b（各题正确率的平均之差：每道题一票）。
        public var difference: Double
        public var interval: [Double]
        /// 题目级符号置换检验的双侧 p 值。
        public var pValue: Double
        public var clusters: Int
        /// 两组正确率不同的题数。
        public var discordant: Int
    }

    /// 配对差。`pairs` 每项是一道题在两种条件下的正确率。
    public static func paired(_ pairs: [(a: Double, b: Double)]) -> Paired? {
        guard !pairs.isEmpty else { return nil }
        let n = Double(pairs.count)
        let pa = pairs.reduce(0) { $0 + $1.a } / n, pb = pairs.reduce(0) { $0 + $1.b } / n
        let ia = interval(rate: pa, clusters: pairs.count), ib = interval(rate: pb, clusters: pairs.count)
        let va = pairs.reduce(0) { $0 + ($1.a - pa) * ($1.a - pa) }, vb = pairs.reduce(0) { $0 + ($1.b - pb) * ($1.b - pb) }
        let covariance = pairs.reduce(0) { $0 + ($1.a - pa) * ($1.b - pb) }
        // 一组的每道题都一样时相关系数没有定义：按 0 算（对正相关的配对偏保守）。
        let rho = va > 1e-12 && vb > 1e-12 ? covariance / (va * vb).squareRoot() : 0
        func width(_ x: Double, _ y: Double) -> Double { max(0, x * x - 2 * rho * x * y + y * y).squareRoot() }
        let d = pa - pb
        return Paired(
            difference: d, interval: [max(-1, d - width(pa - ia[0], ib[1] - pb)), min(1, d + width(ia[1] - pa, pb - ib[0]))],
            pValue: signFlip(pairs.map { $0.a - $0.b }), clusters: pairs.count, discordant: pairs.filter { abs($0.a - $0.b) > 1e-12 }.count
        )
    }

    /// 符号置换检验：没有差别时每道题的差取正取负机会相同。差不为 0 的题不超过 16 道时穷举，否则用固定种子抽样 20 000 次。
    static func signFlip(_ differences: [Double]) -> Double {
        let d = differences.filter { abs($0) > 1e-12 }
        guard !d.isEmpty else { return 1 }
        let observed = abs(d.reduce(0, +)) - 1e-9
        if d.count <= 16 {
            var extreme = 0
            for mask in 0..<(1 << d.count) {
                var sum = 0.0
                for (i, x) in d.enumerated() { sum += mask & (1 << i) == 0 ? x : -x }
                if abs(sum) >= observed { extreme += 1 }
            }
            return Double(extreme) / Double(1 << d.count)
        }
        var generator = SplitMix(state: 20_261_223)
        let rounds = 20_000
        var extreme = 0
        for _ in 0..<rounds {
            var sum = 0.0, bits: UInt64 = 0, left = 0
            for x in d {
                if left == 0 { bits = generator.next(); left = 64 }
                sum += bits & 1 == 0 ? x : -x
                bits >>= 1
                left -= 1
            }
            if abs(sum) >= observed { extreme += 1 }
        }
        return Double(extreme + 1) / Double(rounds + 1)
    }

    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
