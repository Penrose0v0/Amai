import Foundation

/// 两次运行的对比与回归检测。
public struct MeasurementDelta: Codable, Sendable {
    public enum Verdict: String, Codable, Sendable {
        case improved, regressed, unchanged, info
        /// 两边的 Ground Truth 来源或数据集摘要不同：数字不能直接比较。
        case notComparable
        /// 只在一边有数值。
        case missing
    }

    public var key: String
    public var metric: String
    public var variant: String?
    public var base: Double?
    public var new: Double?
    public var delta: Double?
    public var verdict: Verdict
    public var reason: String?
}

public enum BenchCompare {
    /// 判定为"有变化"的最小差值：比例类 2 个百分点；其余按相对 10%。
    public static func compare(base: BenchResult, new: BenchResult, ratioThreshold: Double = 0.02, relativeThreshold: Double = 0.10) -> [MeasurementDelta] {
        let old = Dictionary(base.measurements.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let digests = { (r: BenchResult) in Dictionary(r.datasets.map { ($0.id, $0.sha256) }, uniquingKeysWith: { a, _ in a }) }
        let oldDigests = digests(base), newDigests = digests(new)
        var seen = Set<String>()
        var out: [MeasurementDelta] = []
        for m in new.measurements + base.measurements where seen.insert(m.key).inserted {
            let n = new.measurements.first { $0.key == m.key }, o = old[m.key]
            guard let spec = new.spec(m.metric) ?? base.spec(m.metric) else { continue }
            var d = MeasurementDelta(key: m.key, metric: m.metric, variant: m.variant, base: o?.value, new: n?.value, delta: nil, verdict: .missing, reason: nil)
            guard let o, let n else {
                d.reason = o == nil ? "基线没有这项测量" : "新版本没有这项测量"
                out.append(d)
                continue
            }
            guard let x = o.value, let y = n.value, o.status == .measured, n.status == .measured else {
                d.reason = o.value == nil && n.value == nil ? "两边都没有数值" : "一边没有数值"
                out.append(d)
                continue
            }
            d.delta = y - x
            if o.groundTruth != n.groundTruth {
                d.verdict = .notComparable
                d.reason = "Ground Truth 来源不同：\(o.groundTruth.label) → \(n.groundTruth.label)"
            } else if Set(o.datasets) != Set(n.datasets) || n.datasets.contains(where: { oldDigests[$0] != newDigests[$0] }) {
                d.verdict = .notComparable
                d.reason = "数据集不同（集合或内容摘要变了）"
            } else if o.conditions != n.conditions {
                d.verdict = .notComparable
                d.reason = "运行条件不同"
            } else if spec.direction == .info {
                d.verdict = .info
            } else {
                let significant: Bool
                switch n.unit ?? spec.unit {
                case .ratio, .percentPoints, .score: significant = abs(y - x) >= ratioThreshold - 1e-12
                default: significant = x == 0 ? y != 0 : abs(y - x) / abs(x) >= relativeThreshold
                }
                if !significant {
                    d.verdict = .unchanged
                } else {
                    d.verdict = (spec.direction == .higherIsBetter ? y > x : y < x) ? .improved : .regressed
                    // 差值落在不确定性之内：提示可能是噪声（结论仍按阈值给出）。
                    if let a = o.interval, let b = n.interval, a.count == 2, b.count == 2, a[0] <= b[1], b[0] <= a[1] {
                        d.reason = "两边的 95% 区间重叠，可能是噪声"
                    } else if let sd = n.sd, abs(y - x) < 2 * sd {
                        d.reason = "差值小于重复运行标准差的 2 倍，可能是噪声"
                    }
                }
                // 硬性条件：出现新的违规一定算变差，不看阈值。
                if spec.hardGate, (n.numerator ?? y) > (o.numerator ?? x) {
                    d.verdict = .regressed
                    d.reason = "隐私硬性条件：违规增加"
                }
            }
            out.append(d)
        }
        return out
    }

    /// 回归检测的结论：有变差的指标，或新版本有不通过的硬性条件。
    public static func hasRegression(_ deltas: [MeasurementDelta], new: BenchResult) -> Bool {
        deltas.contains { $0.verdict == .regressed } || new.gates.contains { $0.passed == false }
    }

    public static func markdown(base: BenchResult, new: BenchResult, deltas: [MeasurementDelta], heading: String = "# Benchmark 对比") -> String {
        func describe(_ r: BenchResult) -> String {
            "`\(r.runId)`（\(r.label)，代码 `\(r.gitCommit?.prefix(8) ?? "?")`\(r.gitDirty == true ? "，有未提交改动" : "")，引擎 \(r.options["engine"] ?? "none")）"
        }
        func name(_ d: MeasurementDelta) -> String {
            let spec = new.spec(d.metric) ?? base.spec(d.metric)
            return "\(spec?.name ?? d.metric)\(d.variant.map { "〔\($0)〕" } ?? "")"
        }
        func value(_ d: MeasurementDelta, _ v: Double?) -> String { (new.spec(d.metric) ?? base.spec(d.metric))?.unit.format(v) ?? "—" }
        func change(_ d: MeasurementDelta) -> String {
            guard let delta = d.delta, let unit = (new.spec(d.metric) ?? base.spec(d.metric))?.unit else { return "" }
            switch unit {
            case .ratio, .percentPoints: return String(format: "%+.1f pp", delta * 100)
            default:
                guard let b = d.base, b != 0 else { return String(format: "%+.2f", delta) }
                return String(format: "%+.0f%%", delta / abs(b) * 100)
            }
        }
        let counts = Dictionary(grouping: deltas, by: \.verdict).mapValues(\.count)
        var lines = [
            heading, "",
            "- 基线：\(describe(base))", "- 新版：\(describe(new))",
            "- 判定阈值：比例类 2 个百分点，其余按相对 10%。Ground Truth 来源、数据集摘要或运行条件不同的测量标为不可比，不给结论。", "",
            "变好 \(counts[.improved] ?? 0) · 变差 \(counts[.regressed] ?? 0) · 持平 \(counts[.unchanged] ?? 0) · 不可比 \(counts[.notComparable] ?? 0) · 缺值 \(counts[.missing] ?? 0) · 仅供参考 \(counts[.info] ?? 0)",
        ]
        let failed = new.gates.filter { $0.passed == false }
        if !failed.isEmpty {
            lines += ["", "**隐私硬性条件不通过**：" + failed.map { "\(new.spec($0.metric)?.name ?? $0.metric)（\($0.detail)）" }.joined(separator: "；")]
        }
        for (verdict, title) in [(MeasurementDelta.Verdict.regressed, "变差"), (.improved, "变好")] {
            let rows = deltas.filter { $0.verdict == verdict }
            guard !rows.isEmpty else { continue }
            lines += ["", "## \(title)", "", "| 指标 | 基线 | 新版 | 变化 | 说明 |", "|---|---|---|---|---|"]
            for d in rows { lines.append("| \(name(d)) | \(value(d, d.base)) | \(value(d, d.new)) | \(change(d)) | \(d.reason ?? "") |") }
        }
        let other = deltas.filter { $0.verdict == .notComparable || $0.verdict == .missing }
        if !other.isEmpty {
            lines += ["", "## 不可比或缺值", ""]
            for d in other { lines.append("- \(name(d))：\(d.reason ?? "")") }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
