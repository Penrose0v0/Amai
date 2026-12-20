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
            if let a = base.spec(m.metric), let b = new.spec(m.metric), a.definition != b.definition || a.formula != b.formula || a.unit != b.unit {
                d.verdict = .notComparable
                d.reason = "指标的定义或公式变了"
            } else if o.groundTruth != n.groundTruth {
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

    /// 回归检测的结论。
    public struct CheckOutcome: Sendable {
        /// 变差的指标。
        public var regressions: [MeasurementDelta]
        /// 不通过的隐私硬性条件。
        public var failedGates: [GateResult]
        /// 让这次检测不能下"没有退化"结论的地方：运行错误、该测而没测到或失败的测量、与基线不可比的测量、未测的硬性条件。
        public var incomplete: [String]

        public var passed: Bool { regressions.isEmpty && failedGates.isEmpty && incomplete.isEmpty }
        /// 0 通过；4 有退化或硬性条件不通过；5 没有退化但结果不完整（不能当作通过）。
        public var exitCode: Int32 { !regressions.isEmpty || !failedGates.isEmpty ? 4 : (incomplete.isEmpty ? 0 : 5) }
    }

    /// 回归检测。
    ///
    /// 「必要的测量」= 基线里有数值、并且落在新运行范围里的测量：评价项在新运行选中的评价项里，
    /// 用到的数据集都在新运行选中的场景里（没有用 --scenario 过滤时是全部）。
    /// 合法的 N/A（GPU 时间等）在基线里本来就没有数值，不算必要；基线之后新增的测量也不算。
    public static func check(base: BenchResult, new: BenchResult, deltas: [MeasurementDelta]) -> CheckOutcome {
        var incomplete = (new.errors ?? []).map { "运行错误：\($0)" }
        let items = Set((new.options["items"] ?? "").split(separator: ",").compactMap { EvalItem(rawValue: String($0)) })
        let scenarios = new.options["scenarios"].flatMap { $0 == "all" ? nil : Set($0.split(separator: ",").map(String.init)) }
        func inScope(_ m: Measurement) -> Bool {
            guard let spec = base.spec(m.metric) ?? new.spec(m.metric), items.contains(spec.item) else { return false }
            return scenarios.map { Set(m.datasets).isSubset(of: $0) } ?? true
        }
        let byKey = Dictionary(deltas.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let newByKey = Dictionary(new.measurements.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        func name(_ m: Measurement) -> String { "\((new.spec(m.metric) ?? base.spec(m.metric))?.name ?? m.metric)\(m.variant.map { "〔\($0)〕" } ?? "")" }
        for m in base.measurements where m.status == .measured && inScope(m) {
            guard let n = newByKey[m.key] else { incomplete.append("\(name(m))：新运行里没有这项测量"); continue }
            switch n.status {
            case .measured:
                if byKey[m.key]?.verdict == .notComparable { incomplete.append("\(name(m))：与基线不可比（\(byKey[m.key]?.reason ?? "")）") }
            case .failed: incomplete.append("\(name(m))：失败（\(n.note ?? "")）")
            case .notMeasured, .notApplicable: incomplete.append("\(name(m))：基线有数值，这次没有（\(n.note ?? "")）")
            }
        }
        for n in new.measurements where n.status == .failed && base.measurements.first(where: { $0.key == n.key })?.status != .measured {
            incomplete.append("\(name(n))：失败（\(n.note ?? "")）")
        }

        // 重复运行：合并后的均值可以只来自其中几次（缺的那次被跳过），所以要逐次检查。
        // 运行没有结束、或重复次数不够，都不能判为通过。
        if new.finishedAt == nil { incomplete.append("运行没有结束（result.json 是中途写下的）") }
        if new.repeats > 1 {
            let runs = new.perRepeat ?? []
            if runs.count < new.repeats { incomplete.append("只完成了 \(runs.count)/\(new.repeats) 次重复运行") }
            // 确定性的压力实验按设计只在第一次里跑（数据集类别是 stress），不要求每次都有。
            let stress = Set((new.datasets + base.datasets).filter { $0.kind == "stress" }.map(\.id))
            func singleRun(_ m: Measurement) -> Bool { !m.datasets.isEmpty && m.datasets.allSatisfy(stress.contains) }
            let perRun = runs.map { run in Dictionary(run.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a }) }
            for m in base.measurements where m.status == .measured && inScope(m) && !singleRun(m) {
                let missing = perRun.enumerated().filter { _, run in
                    guard let r = run[m.key] else { return true }
                    return r.status != .measured || r.value == nil
                }.map { $0.offset + 1 }
                if !missing.isEmpty {
                    incomplete.append("\(name(m))：第 \(missing.map(String.init).joined(separator: "、")) 次运行没有数值（合并结果只来自其余几次）")
                }
            }
        }
        if items.contains(.privacy) {
            for g in new.gates where g.passed == nil { incomplete.append("隐私硬性条件 \(new.spec(g.metric)?.name ?? g.metric) 没有测到（\(g.detail)）") }
        }
        return CheckOutcome(regressions: deltas.filter { $0.verdict == .regressed }, failedGates: new.gates.filter { $0.passed == false }, incomplete: incomplete)
    }

    public static func checkMarkdown(_ outcome: CheckOutcome) -> String {
        var lines = ["## 结论", ""]
        if outcome.passed {
            lines.append("✅ 通过：没有指标变差，隐私硬性条件全部通过，基线范围内的测量都完成了。")
        } else {
            if !outcome.failedGates.isEmpty { lines.append("❌ 隐私硬性条件不通过：\(outcome.failedGates.map(\.metric).joined(separator: "、"))") }
            if !outcome.regressions.isEmpty { lines.append("❌ 变差 \(outcome.regressions.count) 项（见上表）") }
            if !outcome.incomplete.isEmpty {
                lines += ["⚠️ 结果不完整（\(outcome.incomplete.count) 处）：不能据此判断没有退化", ""] + outcome.incomplete.map { "- \($0)" }
            }
        }
        return lines.joined(separator: "\n") + "\n"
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
