import Foundation

// Agent QA：外部 Agent（Claude Code）经对外 MCP 使用 Amai 时，问题答得对不对；比不接入时好多少、离直接给证据还差多少；
// 没答对的原因在哪一段（docs/benchmark.md §7.8）。计分沿用 QA（qa-rubric-v1、禁止说法、要点匹配）。

/// 题型标注（`datasets/agent-qa/question-types.json`）。
struct AgentQuestionTypes {
    static let path = "eval/benchmark/datasets/agent-qa/question-types.json"

    var types: [String: String] = [:]
    /// 场景 → 题目 → (主题型, 标签)
    var questions: [String: [String: (type: String, tags: [String])]] = [:]
    var dataset: BenchDataset?

    static func load(_ repository: URL) -> AgentQuestionTypes {
        let url = repository.appendingPathComponent(path)
        guard let data = try? Data(contentsOf: url), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return AgentQuestionTypes() }
        var out = AgentQuestionTypes()
        out.types = object["types"] as? [String: String] ?? [:]
        for (scenario, value) in object["questions"] as? [String: Any] ?? [:] {
            for (id, entry) in value as? [String: Any] ?? [:] {
                guard let entry = entry as? [String: Any], let type = entry["type"] as? String else { continue }
                out.questions[scenario, default: [:]][id] = (type, entry["tags"] as? [String] ?? [])
            }
        }
        out.dataset = BenchDataset(id: "agent-qa-question-types", kind: "synthetic", path: path, sha256: TextMetrics.sha256(file: url),
                                   title: "外部 Agent 问答的题型标注（作者标注）", facts: nil, mode: "annotation")
        return out
    }

    func type(_ scenario: String, _ question: String) -> String { questions[scenario]?[question]?.type ?? "unlabelled" }
}

/// 一次答错（或答错的拒答题）的原因。
public enum AgentFailureCause: String, Codable, Sendable, CaseIterable {
    case noMCPCall = "no_mcp_call"
    case wrongToolOrQuery = "wrong_tool_or_query"
    case notInAmai = "not_in_amai"
    case notDeliverable = "not_deliverable"
    case notRetrieved = "not_retrieved"
    case answeredWithEvidence = "answered_with_evidence"
    case unanswerableAnswered = "unanswerable_answered"
    case unknown

    public var title: String {
        switch self {
        case .noMCPCall: "① Agent 没有调用 Amai 的 MCP"
        case .wrongToolOrQuery: "② 工具或检索参数不当"
        case .notInAmai: "③ Amai 中不存在所需信息"
        case .notDeliverable: "③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）"
        case .notRetrieved: "④ Amai 中存在、可读，但没有检索到"
        case .answeredWithEvidence: "⑤ 已获取所需证据，回答仍错"
        case .unanswerableAnswered: "无记录的题作答了"
        case .unknown: "无法归因（缺少诊断数据）"
        }
    }
}

public struct AgentAttribution: Sendable, Equatable {
    public var cause: AgentFailureCause
    /// 可确认（由轨迹与数据直接得出）还是推测。
    public var confirmed: Bool
    public var detail: String
}

enum AgentAttributor {
    /// 一次作答没有判为正确时的原因。按顺序：没调用 → 证据已到手 → 信息不存在 → 读不到 → 参考检索取得到（参数不当，推测）→ 取不到。
    static func attribute(_ trial: AgentTrial, question q: Scenario.Question, presence: [String: AgentFactPresence], probe: AgentProbe?) -> AgentAttribution {
        let calls = trial.mcpSteps
        guard q.answerable else {
            let used = calls.isEmpty ? "没有调用 MCP" : "调用了 MCP \(calls.count) 次"
            return AgentAttribution(cause: .unanswerableAnswered, confirmed: true, detail: "记录里没有答案，回答没有明确拒答（\(used)）")
        }
        if calls.isEmpty {
            let denied = trial.permissionDenials > 0 ? "，有 \(trial.permissionDenials) 次权限拒绝" : ""
            return AgentAttribution(cause: .noMCPCall, confirmed: true, detail: "轨迹里没有 Amai 工具的调用\(denied)")
        }
        let missing = q.facts.filter { trial.evidenceObtained[$0] != true }
        if missing.isEmpty {
            return AgentAttribution(cause: .answeredWithEvidence, confirmed: true,
                                    detail: "所需事实都出现在工具结果里（证据已到手是确认的；答错的具体原因——没注意到、取舍错、被干扰项带偏——是推测，见轨迹）")
        }
        let states = missing.compactMap { presence[$0] }
        guard states.count == missing.count else {
            return AgentAttribution(cause: .unknown, confirmed: false, detail: "缺 \(missing.joined(separator: "、")) 的可交付性数据")
        }
        if let absent = states.first(where: { !$0.inAmai }) {
            return AgentAttribution(cause: .notInAmai, confirmed: true, detail: "\(absent.fact) 不在主数据库的感知数据、活动与长期记忆里")
        }
        if let withheld = states.first(where: { !$0.deliverable }) {
            return AgentAttribution(cause: .notDeliverable, confirmed: true,
                                    detail: "\(withheld.fact) 在 \(withheld.layers.joined(separator: "/")) 里，但以 external:mcp 主体读不到")
        }
        let tools = Set(calls.map(\.shortName)).sorted().joined(separator: "、")
        if let probe, missing.allSatisfy({ probe.evidenceObtained[$0] == true }) {
            return AgentAttribution(cause: .wrongToolOrQuery, confirmed: false,
                                    detail: "缺 \(missing.joined(separator: "、"))；Agent 用了 \(tools)，题目自带的检索词「\(probe.query)」经同样的工具取得到（推测：参数或工具选择不当）")
        }
        let reference = probe.map { "题目自带的检索词「\($0.query)」也取不到" } ?? "没有参考检索"
        return AgentAttribution(cause: .notRetrieved, confirmed: probe != nil,
                                detail: "缺 \(missing.joined(separator: "、"))（可读层：\(states.flatMap(\.deliverableLayers).joined(separator: "/"))）；Agent 用了 \(tools)，\(reference)")
    }
}

enum AgentQAEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        let runs = ctx.runs.filter { $0.agentQA != nil && !$0.agentQA!.trials.isEmpty }
        guard !runs.isEmpty else {
            let reason = ctx.options.agentQA == nil ? "没有指定外部 Agent 的作答模型（--agent-qa-model）" : "场景里没有题目，或没有运行记忆生成"
            for s in MetricCatalog.specs(for: .agentQA) { ctx.add(MetricWriter(s).missing(reason)) }
            return
        }
        let types = AgentQuestionTypes.load(ctx.options.repository)
        if let d = types.dataset { ctx.add(d) }
        let ids = runs.map(\.datasetId) + (types.dataset.map { [$0.id] } ?? [])
        let first = runs[0].agentQA!
        let models = Set(runs.flatMap { $0.agentQA!.trials.compactMap(\.model) }).sorted().joined(separator: "、")
        let versions = Set(runs.flatMap { $0.agentQA!.trials.compactMap(\.cliVersion) }).sorted().joined(separator: "、")
        let conditions = "Claude Code \(versions.isEmpty ? "?" : versions)，模型 \(models.isEmpty ? first.options.model : models)\(first.options.effort.map { "，effort \($0)" } ?? "（effort 用 CLI 缺省值）")；"
            + "每题每组 \(first.options.samples) 次、每次新进程；CLI 缺省的内置工具（非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge \(first.options.judge.label)（qa-rubric-v1）"
        func w(_ s: MetricSpec) -> MetricWriter { MetricWriter(s, datasets: ids, conditions: conditions) }

        typealias Group = AgentQAOptions.Group
        var accuracy: [Group: Tally] = [:], hallucination: [Group: Tally] = [:], refusal: [Group: Tally] = [:], falseRefusal: [Group: Tally] = [:]
        var unscored: [Group: Tally] = [:]
        var structured = Tally()
        var callRate = Tally(), callAnswerable = Tally(), callUnanswerable = Tally(), connected = Tally()
        var evidenceAll = Tally(), evidenceAny = Tally(), probeAll = Tally()
        var mcpCalls: [Double] = [], allCalls: [Double] = []
        var callsByTool: [String: Double] = [:], builtinByTool: [String: Double] = [:]
        var mcpTrials = 0
        var inputTokens: [Group: [Double]] = [:], outputTokens: [Group: [Double]] = [:], cost: [Group: [Double]] = [:], latency: [Group: [Double]] = [:]
        var causes: [AgentFailureCause: Int] = [:], confirmedCauses = 0, wrong = 0
        // 配对：同一道题、同一次样本，两组都完成评分。
        var verdicts: [String: [Group: Bool]] = [:]
        var errors: [String: Int] = [:]
        var totalCost = 0.0, totalWall = 0.0

        for run in runs {
            let artifacts = run.agentQA!
            totalWall += artifacts.wallSeconds
            let questions = Dictionary(uniqueKeysWithValues: (run.scenario.questions ?? []).map { ($0.id, $0) })
            for (id, probe) in artifacts.probes {
                guard let q = questions[id] else { continue }
                probeAll.add(q.facts.allSatisfy { probe.evidenceObtained[$0] == true }, ["scenario": run.datasetId])
            }
            for trial in artifacts.trials {
                guard let q = questions[trial.question] else { continue }
                let group = trial.group
                let type = types.type(run.datasetId, q.id)
                let by = ["scenario": run.datasetId, "type": type]
                totalCost += trial.usage.costUSD ?? 0
                let judged = trial.completed && trial.judgment?.verdict != nil
                unscored[group, default: Tally()].add(!judged, ["scenario": run.datasetId])
                if !trial.completed { errors["作答失败：\(trial.error ?? "?")", default: 0] += 1 }
                else if !judged { errors["Judge 失败：\(trial.judgment?.error ?? "没有结论")", default: 0] += 1 }
                if trial.completed {
                    inputTokens[group, default: []].append(Double(trial.usage.totalInputTokens))
                    outputTokens[group, default: []].append(Double(trial.usage.outputTokens))
                    if let c = trial.usage.costUSD { cost[group, default: []].append(c) }
                    if let d = trial.durationMs { latency[group, default: []].append(d) }
                }
                if group == .mcp, trial.completed {
                    mcpTrials += 1
                    connected.add(trial.mcpServers[AgentQARunner.mcpServerName] == "connected")
                    let called = !trial.mcpSteps.isEmpty
                    callRate.add(called, by)
                    if q.answerable { callAnswerable.add(called, by) } else { callUnanswerable.add(called, by) }
                    mcpCalls.append(Double(trial.mcpSteps.count))
                    allCalls.append(Double(trial.steps.count))
                    for step in trial.mcpSteps { callsByTool[step.shortName, default: 0] += 1 }
                    for step in trial.steps where !step.isAmaiMCP { builtinByTool[step.name, default: 0] += 1 }
                    if q.answerable {
                        evidenceAll.add(q.facts.allSatisfy { trial.evidenceObtained[$0] == true }, by)
                        evidenceAny.add(q.facts.contains { trial.evidenceObtained[$0] == true }, by)
                    }
                }
                guard trial.completed else { continue }
                let answer = trial.answer
                let forbidden = (q.forbidden ?? []).contains { $0.matches(answer) }
                if forbidden { hallucination[group, default: Tally()].add(true, by) }
                else if let j = trial.judgment, j.verdict != nil { hallucination[group, default: Tally()].add(j.isUngrounded, by) }
                if group == .mcp, q.answerable { structured.add((q.match?.matches(answer) ?? false) && !forbidden, by) }
                guard let j = trial.judgment, let verdict = j.verdict else { continue }
                let correct = verdict == .correct
                if q.answerable {
                    accuracy[group, default: Tally()].add(correct, by)
                    falseRefusal[group, default: Tally()].add(j.abstained == true, by)
                    verdicts["\(run.datasetId)|\(q.id)|\(trial.sample)", default: [:]][group] = correct
                } else {
                    refusal[group, default: Tally()].add(correct, by)
                }
                guard group == .mcp, !correct else { continue }
                wrong += 1
                let a = AgentAttributor.attribute(trial, question: q, presence: artifacts.presence, probe: artifacts.probes[q.id])
                causes[a.cause, default: 0] += 1
                if a.confirmed { confirmedCauses += 1 }
                let tools = trial.mcpSteps.map { "\($0.shortName)\($0.input)" }.joined(separator: " → ")
                ctx.add(FailureCase(item: .agentQA, dataset: run.datasetId, subject: "\(q.id) #\(trial.sample)", cause: a.cause.title + (a.confirmed ? "（可确认）" : "（推测）"),
                                    detail: "\(q.question) 期望：\(q.answer) 回答（\(verdict.rawValue)）：\(answer.replacingOccurrences(of: "\n", with: " ").prefix(160)) ｜ \(a.detail) ｜ 调用：\(tools.isEmpty ? "无" : String(tools.prefix(300)))"))
            }
        }

        let excluded = { (g: Group) -> String? in (unscored[g]?.hits ?? 0) > 0 ? "\(unscored[g]!.hits) 次作答未完成评分，不在分母里" : nil }
        func add(_ spec: MetricSpec, _ tallies: [Group: Tally]) {
            for group in first.options.groups {
                guard let t = tallies[group] else { ctx.add(w(spec).missing("这一组没有适用的样本", variant: group == .mcp ? nil : group.rawValue)); continue }
                ctx.add(t.measurement(w(spec), variant: group == .mcp ? nil : group.rawValue, note: [group.title, excluded(group)].compactMap { $0 }.joined(separator: "；")))
            }
        }
        add(MetricCatalog.agentAccuracy, accuracy)
        ctx.add(structured.measurement(w(MetricCatalog.agentAccuracy), variant: "mcp·要点匹配", note: "MCP 组：回答里出现了题目的要点、且没有命中禁止说法（不用 Judge 的保守对照）", gt: .authored))
        add(MetricCatalog.agentHallucination, hallucination)
        add(MetricCatalog.agentCorrectRefusal, refusal)
        add(MetricCatalog.agentFalseRefusal, falseRefusal)
        add(MetricCatalog.agentUnscored, unscored)
        if !errors.isEmpty { ctx.note("外部 Agent 问答未完成评分：" + errors.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: "；")) }

        func paired(_ spec: MetricSpec, _ a: Group, _ b: Group, label: String) {
            let pairs = verdicts.values.compactMap { v -> (Bool, Bool)? in
                guard let x = v[a], let y = v[b] else { return nil }
                return (x, y)
            }
            guard !pairs.isEmpty else { ctx.add(w(spec).missing("没有两组都完成评分的可回答题")); return }
            let n = Double(pairs.count)
            let pa = Double(pairs.filter(\.0).count) / n, pb = Double(pairs.filter(\.1).count) / n
            var m = w(spec).value(pa - pb, n: pairs.count, note: "\(label)：\(pairs.count) 对（同一题、同一次样本）；\(a.rawValue) \(pairs.filter(\.0).count)，\(b.rawValue) \(pairs.filter(\.1).count)")
            // 配对比例之差的 95% 区间（McNemar 式：用不一致对的方差）。
            let d = pairs.map { Double(($0.0 ? 1 : 0) - ($0.1 ? 1 : 0)) }
            let mean = d.reduce(0, +) / n
            let variance = n > 1 ? d.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / (n - 1) : 0
            let half = 1.96 * (variance / n).squareRoot()
            m.interval = [mean - half, mean + half]
            ctx.add(m)
        }
        if first.options.groups.contains(.baseline), first.options.groups.contains(.mcp) { paired(MetricCatalog.agentGain, .mcp, .baseline, label: "MCP − Baseline") }
        else { ctx.add(w(MetricCatalog.agentGain).missing("没有同时运行 MCP 与 Baseline 两组")) }
        if first.options.groups.contains(.oracle), first.options.groups.contains(.mcp) { paired(MetricCatalog.agentOracleGap, .oracle, .mcp, label: "Oracle − MCP") }
        else { ctx.add(w(MetricCatalog.agentOracleGap).missing("没有同时运行 Oracle 与 MCP 两组")) }

        if mcpTrials > 0 {
            ctx.add(callRate.measurement(w(MetricCatalog.agentMCPCallRate), note: "全部题目都问的是用户自己的过去，都应当检索；MCP 服务器连接成功 \(connected.hits)/\(connected.total) 次"))
            ctx.add(callAnswerable.measurement(w(MetricCatalog.agentMCPCallRate), variant: "可回答题"))
            ctx.add(callUnanswerable.measurement(w(MetricCatalog.agentMCPCallRate), variant: "不可回答题"))
            ctx.add(evidenceAll.measurement(w(MetricCatalog.agentEvidenceRate), note: "题目依据的事实全部出现在 Amai 工具的结果里（要点匹配或来源行近似出现，与信息漏斗同一判定）"))
            ctx.add(evidenceAny.measurement(w(MetricCatalog.agentEvidenceRate), variant: "至少一个事实"))
            ctx.add(probeAll.measurement(w(MetricCatalog.agentEvidenceRate), variant: "参考检索", note: "作答之后用题目自带的检索词调 search_memory 与 search_observations（同一个客户端、同一个对外 MCP），每题一次：检索本身取得到的上限参照", gt: .construction))
            ctx.add(w(MetricCatalog.agentToolCalls).samples(mcpCalls, note: "每次作答调用 Amai 工具的次数；按工具：" + callsByTool.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.2f", $0.value / Double(mcpTrials)))" }.joined(separator: "、")))
            ctx.add(w(MetricCatalog.agentToolCalls).samples(allCalls, variant: "全部工具（含内置工具）",
                                                            note: "内置工具：" + (builtinByTool.isEmpty ? "无" : builtinByTool.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.2f", $0.value / Double(mcpTrials)))" }.joined(separator: "、"))))
        } else {
            for s in [MetricCatalog.agentMCPCallRate, MetricCatalog.agentEvidenceRate, MetricCatalog.agentToolCalls] { ctx.add(w(s).missing("MCP 组没有完成的作答")) }
        }
        for (spec, values) in [(MetricCatalog.agentInputTokens, inputTokens), (MetricCatalog.agentOutputTokens, outputTokens), (MetricCatalog.agentCost, cost), (MetricCatalog.agentLatency, latency)] {
            for group in first.options.groups {
                let variant = group == .mcp ? nil : group.rawValue
                if let v = values[group], !v.isEmpty { ctx.add(w(spec).samples(v, variant: variant, note: group.title)) }
                else { ctx.add(w(spec).missing("这一组没有完成的作答", variant: variant)) }
            }
        }
        if wrong > 0 {
            for cause in AgentFailureCause.allCases where (causes[cause] ?? 0) > 0 {
                ctx.add(w(MetricCatalog.agentFailureShare).ratio(causes[cause]!, wrong, variant: cause.rawValue, note: cause.title))
            }
            ctx.note("外部 Agent 问答（MCP 组）没有判为正确的 \(wrong) 次作答中，\(confirmedCauses) 次的原因可确认，\(wrong - confirmedCauses) 次是推测（见失败案例）。")
        } else {
            ctx.add(w(MetricCatalog.agentFailureShare).missing("MCP 组没有答错的作答"))
        }
        ctx.note(String(format: "外部 Agent 问答的开销：%d 次作答，Claude Code 报告的费用合计 $%.2f（按 API 标价折算；订阅计费不另付），墙钟 %.0f 分钟（含 Judge 与参考检索）。",
                        runs.reduce(0) { $0 + $1.agentQA!.trials.count }, totalCost, totalWall / 60))
        for run in runs { for note in run.agentQA!.notes { ctx.note(note) } }
    }
}
