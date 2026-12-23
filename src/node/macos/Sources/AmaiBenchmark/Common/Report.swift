import Foundation

/// 由 `result.json` 生成的 Markdown 报告。按四个评价维度组织；只读结果，不重新计算任何东西。
public enum BenchReport {
    static func escape(_ text: String) -> String { text.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ") }

    static func fraction(_ m: Measurement, _ spec: MetricSpec) -> String {
        guard (m.unit ?? spec.unit) == .ratio, let n = m.numerator, let d = m.denominator else { return "" }
        func f(_ x: Double) -> String { x == x.rounded() ? String(Int(x)) : String(format: "%.1f", x) }
        return "\(f(n))/\(f(d))"
    }

    /// 样本数；重复作答的指标同时写出题数（区间按题数算）。
    static func samples(_ m: Measurement) -> String {
        guard let n = m.n else { return "" }
        return m.clusters.map { "\(n)（\($0) 题）" } ?? String(n)
    }

    static func uncertainty(_ m: Measurement, _ spec: MetricSpec) -> String {
        let unit = m.unit ?? spec.unit
        if let d = m.distribution {
            return "均值 \(unit.format(d.mean)) · P50 \(unit.format(d.p50)) · P95 \(unit.format(d.p95))"
        }
        var parts: [String] = []
        if let i = m.interval, i.count == 2 { parts.append("\(unit.format(i[0]))–\(unit.format(i[1]))") }
        if let sd = m.sd, let samples = m.samples { parts.append("±\(unit == .ratio ? String(format: "%.1f pp", sd * 100) : unit.format(sd))（\(samples.count) 次）") }
        return parts.joined(separator: " ")
    }

    static func arrow(_ d: MetricDirection) -> String {
        switch d {
        case .higherIsBetter: "↑"
        case .lowerIsBetter: "↓"
        case .info: ""
        }
    }

    static func value(_ m: Measurement, _ spec: MetricSpec) -> String {
        switch m.status {
        case .measured: (m.unit ?? spec.unit).format(m.value)
        case .notMeasured: "未测"
        case .notApplicable: "N/A"
        case .failed: "失败"
        }
    }

    public static func markdown(_ r: BenchResult) -> String {
        let formatter = ISO8601DateFormatter()
        var lines = [
            "# Amai Benchmark · \(r.label)", "",
            "- 运行：`\(r.runId)`，\(formatter.string(from: r.startedAt))" + (r.finishedAt.map { "，用时 \(Int($0.timeIntervalSince(r.startedAt))) 秒" } ?? "（未结束）"),
            "- 代码：`\(r.gitCommit ?? "未知")`" + (r.gitDirty == true ? "（**工作区有未提交改动**）" : ""),
            "- 机器：\(r.machine)；重复 \(r.repeats) 次",
            "- 选项：" + r.options.keys.sorted().map { "\($0)=`\(r.options[$0]!)`" }.joined(separator: "，"),
            "- 格式：`\(r.schema)`，评测方法 \(r.method ?? 1)（见 docs/benchmark.md §7.7；资源读数只与同一方法的结果比较）。本报告由 `result.json` 生成；不计算综合总分。", "",
        ]
        if let errors = r.errors, !errors.isEmpty {
            lines += ["## ⚠️ 运行错误：结果不完整", "", "下面的部分没有跑完，相关指标缺失或失败；`amai-bench check` 不会把这次结果判为通过。", ""]
                + errors.map { "- \(escape($0))" } + [""]
        }
        if r.repeats > 1 {
            lines += ["重复 \(r.repeats) 次：数值是各次的均值（± 标准差），每一次的原始测量在 `result.json` 的 `perRepeat`。确定性的压力实验只跑第一次；信息漏斗只列第一次，失败案例标明是第几次。", ""]
        }

        // 隐私硬性条件
        lines += ["## 隐私硬性条件", "", "任何一次违规都单独判为不通过，不被别的指标抵消。", "", "| 条件 | 结论 | 说明 |", "|---|---|---|"]
        for g in r.gates {
            let verdict = g.passed.map { $0 ? "✅ 通过" : "❌ **不通过**" } ?? "— 未测"
            lines.append("| \(r.spec(g.metric)?.name ?? g.metric) | \(verdict) | \(escape(g.detail)) |")
        }

        // 总览
        lines += ["", "## 总览", "", "| 维度 | 评价项 | 已测 / 测量数 | 未测或 N/A |", "|---|---|---|---|"]
        for item in EvalItem.allCases {
            let ms = r.measurements(for: item)
            guard !ms.isEmpty else {
                lines.append("| \(item.dimension.rawValue) | \(item.title) | 0 / 0 | 本次没有选择这个评价项 |")
                continue
            }
            let measured = ms.filter { $0.status == .measured }.count
            let missing = Set(ms.filter { $0.status != .measured }.compactMap { r.spec($0.metric)?.name })
            lines.append("| \(item.dimension.rawValue) | \(item.title) | \(measured) / \(ms.count) | \(missing.sorted().joined(separator: "、")) |")
        }

        if let c = r.comparison {
            let counts = Dictionary(grouping: c.deltas, by: \.verdict).mapValues(\.count)
            lines += [
                "", "## 与 Baseline 的差异", "",
                "基线 `\(c.baseRunId)`（\(c.baseLabel)，代码 `\(c.baseCommit?.prefix(8) ?? "?")`）：变好 \(counts[.improved] ?? 0) · 变差 \(counts[.regressed] ?? 0) · 持平 \(counts[.unchanged] ?? 0) · 不可比 \(counts[.notComparable] ?? 0) · 缺值 \(counts[.missing] ?? 0)。",
                "判定阈值：比例类 2 个百分点，其余按相对 10%；Ground Truth 来源、数据集摘要或运行条件不同的不比较。",
            ]
            let changed = c.deltas.filter { $0.verdict == .regressed || $0.verdict == .improved }
            if changed.isEmpty {
                lines += ["", "没有超过阈值的变化。"]
            } else {
                lines += ["", "| 结论 | 指标 | 基线 | 本次 | 说明 |", "|---|---|---|---|---|"]
                for d in changed {
                    let spec = r.spec(d.metric)
                    lines.append("| \(d.verdict == .regressed ? "⚠️ 变差" : "✅ 变好") | \(spec?.name ?? d.metric)\(d.variant.map { "〔\($0)〕" } ?? "") | \(spec?.unit.format(d.base) ?? "—") | \(spec?.unit.format(d.new) ?? "—") | \(escape(d.reason ?? "")) |")
                }
            }
        }

        // 四个维度
        for dimension in Dimension.allCases {
            lines += ["", "## \(dimension.title)"]
            for item in EvalItem.allCases where item.dimension == dimension {
                let ms = r.measurements(for: item)
                guard !ms.isEmpty else { continue }
                lines += ["", "### \(item.title)", "", "| 指标 | 条件 | 值 | 分子/分母 | n | 不确定性 | GT | 数据集 | 说明 |", "|---|---|---|---|---|---|---|---|---|"]
                for m in ms {
                    guard let spec = r.spec(m.metric) else { continue }
                    lines.append("| \(spec.name) \(arrow(spec.direction)) | \(escape(m.variant ?? "")) | \(value(m, spec)) | \(fraction(m, spec)) | \(samples(m)) | \(uncertainty(m, spec)) | \(m.groundTruth.label) | \(m.datasets.joined(separator: ", ")) | \(escape(m.note ?? "")) |")
                }
                // 分组：分 App、分场景与最差组。
                let grouped = ms.filter { $0.status == .measured && !$0.breakdowns.isEmpty }
                if !grouped.isEmpty {
                    lines += ["", "<details><summary>分组统计（分 App / 分场景 / 最差组）</summary>", "", "| 指标 | 分组维度 | 宏平均 | 微平均 | 最差组 | 各组 |", "|---|---|---|---|---|---|"]
                    for m in grouped {
                        guard let spec = r.spec(m.metric) else { continue }
                        for b in m.breakdowns {
                            let unit = m.unit ?? spec.unit
                            let groups = b.groups.map { g in
                                let clustered = g.clusters.map { "，\($0) 题" + (g.interval.map { "，\(unit.format($0[0]))–\(unit.format($0[1]))" } ?? "") } ?? ""
                                return "\(g.key) \(unit.format(g.value))（\(Int(g.numerator))/\(Int(g.denominator))\(clustered)）"
                            }.joined(separator: "；")
                            let worst = b.worst.map { "\($0.key) \(unit.format($0.value))" } ?? "—"
                            lines.append("| \(spec.name)\(m.variant.map { "〔\(escape($0))〕" } ?? "") | \(b.by) | \(unit.format(b.macro)) | \(unit.format(b.micro)) | \(escape(worst)) | \(escape(groups)) |")
                        }
                    }
                    lines += ["", "</details>"]
                }
                let conditions = Set(ms.compactMap { m in m.conditions.map { "\(r.spec(m.metric)?.name ?? m.metric)\(m.variant.map { "〔\($0)〕" } ?? "")：\($0)" } })
                if !conditions.isEmpty {
                    lines += ["", "<details><summary>运行条件</summary>", ""] + conditions.sorted().map { "- \($0)" } + ["", "</details>"]
                }
            }
        }

        // 信息漏斗
        if !r.funnels.isEmpty {
            lines += ["", "## 信息漏斗", "",
                      "同一批事实在各阶段的去向。每一级只统计对那个事实**适用**的（干扰项不该进记忆；没有题目问到的事实不参与问答）；「第一处缺口」是第一处适用却没有到达的一级；「最终丢失」是从这一级起后面再没有任何一级到达——中间缺了一级、后面又到达的（例如活动记录里没有、长期记忆里有）只算缺口，不算丢失。概览里不直接可见不算缺口，只要还能一步读到。长期记忆之后分成两条并列的下游路径——内置助手、外部 Agent（经对外 MCP）——各自检索、各自回答，「最终丢失」按路径分列；「第一处缺口」是内置助手那一条的。"]
            for f in r.funnels where (f.run ?? 1) == 1 {
                let external = f.rows.contains { $0.lostHereExternal != nil }
                lines += ["", "### \(f.dataset)（\(f.facts) 个事实，\(f.mode == "perception" ? "正式采集器" : "按构造入库")）", "",
                          "| 阶段 | 适用 | 到达 | 保留率 | 第一处缺口 | 最终丢失\(external ? "（内置助手） | 最终丢失（外部 Agent）" : "") |", "|---|---|---|---|---|---|\(external ? "---|" : "")"]
                for row in f.rows {
                    let rate = row.present.map { row.applicable > 0 ? String(format: "%.0f%%", Double($0) / Double(row.applicable) * 100) : "—" } ?? "未运行"
                    lines.append("| \(row.stage.title) | \(row.applicable) | \(row.present.map(String.init) ?? "—") | \(rate) | \((row.firstGapHere ?? []).joined(separator: " ")) | \(row.lostHere.joined(separator: " ")) |"
                        + (external ? " \((row.lostHereExternal ?? []).joined(separator: " ")) |" : ""))
                }
                // 逐事实标记按位置存，列数以这份结果自己的各级为准（旧结果没有外部 Agent 的两级）。
                lines += ["", "<details><summary>逐个事实</summary>", "", "| 事实 | 应用 | " + f.rows.map(\.stage.title).joined(separator: " | ") + " | 最终丢失 | 中间缺口 |\(external ? " 最终丢失（外部 Agent） |" : "")",
                          "|---|---|" + f.rows.map { _ in "---" }.joined(separator: "|") + "|---|---|\(external ? "---|" : "")"]
                for p in f.perFact {
                    lines.append("| \(p.fact) \(escape(String(p.statement.prefix(28)))) | \(p.app) | \(p.marks.joined(separator: " | ")) | \(p.loss ?? "") | \(p.firstGap ?? "") |\(external ? " \(p.externalLoss ?? "") |" : "")")
                }
                lines += ["", "✓ 到达　✗ 没到　– 不适用　? 这一级没有运行", "", "</details>"]
            }
        }

        // 归属混淆矩阵
        if !r.confusions.isEmpty {
            lines += ["", "## 归属混淆矩阵", "", "行是真实的归属，列是被记在谁名下。"]
            for c in r.confusions {
                lines += ["", "### \(c.title)（\(c.dataset)）", "", "| | " + c.columnLabels.joined(separator: " | ") + " |", "|---|" + c.columnLabels.map { _ in "---" }.joined(separator: "|") + "|"]
                for (i, label) in c.rowLabels.enumerated() where i < c.counts.count {
                    lines.append("| **\(label)** | " + c.counts[i].map { $0 == 0 ? "·" : String($0) }.joined(separator: " | ") + " |")
                }
                if let note = c.note { lines += ["", note] }
            }
        }

        // 压力曲线
        if !r.stress.isEmpty {
            lines += ["", "## 压力实验", "", "每个实验只动一个变量。数值是比例时为 0–1。"]
            for s in r.stress {
                lines += ["", "### \(s.title)", ""]
                if let note = s.note { lines += [note, ""] }
                lines += ["| \(s.variable) | " + s.columns.joined(separator: " | ") + " |", "|---|" + s.columns.map { _ in "---" }.joined(separator: "|") + "|"]
                for p in s.points {
                    let cells = s.columns.map { c -> String in
                        guard let v = p.values[c] else { return "—" }
                        return v == v.rounded() && abs(v) >= 2 ? String(Int(v)) : String(format: "%.2f", v)
                    }
                    lines.append("| \(p.level) | " + cells.joined(separator: " | ") + " |")
                }
            }
        }

        // 资源消耗
        if !r.resources.isEmpty {
            lines += ["", "## 资源消耗", "",
                      "各阶段在同一个进程里顺序运行，进程级读数按阶段切开。评测机器上测得；感知阶段含评测装置画合成画面的开销（见 Compute 的说明）。", "",
                      "| 数据集 | 阶段 | 场景时长 | 墙钟 | CPU | 子进程 CPU | 能耗 | GPU | 平均内存 | 峰值内存 |", "|---|---|---|---|---|---|---|---|---|---|"]
            for row in r.resources {
                let x = row.resources
                lines.append("| \(row.dataset) | \(x.stage) | \(x.contentSeconds.map { String(format: "%.0f 分", $0 / 60) } ?? "—") | \(MeasureUnit.seconds.format(x.wallSeconds)) | \(MeasureUnit.seconds.format(x.cpuSeconds)) | \(x.childCpuSeconds > 0.05 ? MeasureUnit.seconds.format(x.childCpuSeconds) : "—") | \(x.energyJoules.map { MeasureUnit.joules.format($0) } ?? "N/A") | \(x.gpuSeconds.map { MeasureUnit.seconds.format($0) } ?? "N/A") | \(MeasureUnit.megabytes.format(x.averageFootprintMB)) | \(MeasureUnit.megabytes.format(x.peakFootprintMB)) |")
            }
        }

        // 失败案例
        if !r.failures.isEmpty {
            lines += ["", "## 主要失败案例", "", "全部内容是合成数据。每个评价项最多列 12 条，完整列表在 `details/failures.json`。"]
            for item in EvalItem.allCases {
                let cases = r.failures.filter { $0.item == item }
                guard !cases.isEmpty else { continue }
                lines += ["", "### \(item.title)（\(cases.count) 条）", ""]
                for c in cases.prefix(12) { lines.append("- \(c.run.map { "〔第 \($0) 次〕" } ?? "")`\(c.dataset)` **\(c.subject)** \(c.cause)：\(escape(c.detail))") }
            }
        }

        // 未测量
        let unmeasured = r.measurements.filter { $0.status != .measured }
        if !unmeasured.isEmpty {
            lines += ["", "## 未测量的指标及原因", "", "没有数值的指标没有被记成 0，也没有用推测的数据代替。", "", "| 指标 | 条件 | 状态 | 原因 |", "|---|---|---|---|"]
            for m in unmeasured {
                lines.append("| \(r.spec(m.metric)?.name ?? m.metric) | \(escape(m.variant ?? "")) | \(m.status == .notApplicable ? "N/A（当前无法可靠测量）" : (m.status == .failed ? "失败" : "本次未测")) | \(escape(m.note ?? "")) |")
            }
        }

        // 数据集与说明
        lines += ["", "## 数据集", "", "| 数据集 | 类别 | 喂入方式 | 事实数 | 摘要 | 说明 |", "|---|---|---|---|---|---|"]
        for d in r.datasets {
            lines.append("| `\(d.id)` | \(d.kind) | \(d.mode ?? "") | \(d.facts.map(String.init) ?? "") | `\(d.sha256.prefix(10))` | \(escape(d.title)) |")
        }
        if !r.notes.isEmpty {
            lines += ["", "## 说明", ""] + r.notes.map { "- \($0)" }
        }
        if !r.details.isEmpty {
            lines += ["", "明细文件：" + r.details.map { "`\($0)`" }.joined(separator: "，")]
        }

        // 指标定义
        lines += ["", "## 附：指标定义", "", "| ID | 指标 | 单位 | 被测模块 | 定义 | 公式 | 默认 GT | 由来 |", "|---|---|---|---|---|---|---|---|"]
        for spec in r.catalog {
            lines.append("| `\(spec.id)` | \(spec.name)\(spec.hardGate ? "（硬性条件）" : "") | \(spec.unit.rawValue) | \(spec.modules.map(\.rawValue).joined(separator: ", ")) | \(escape(spec.definition)) | \(escape(spec.formula)) | \(spec.groundTruth.label) | \(escape(spec.provenance)) |")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
