import Foundation

// Agent QA：外部 Agent（Claude Code）经对外 MCP 使用 Amai 时，问题答得对不对；比不接入时好多少、离直接给证据还差多少；
// 没答对的原因在哪一段（docs/benchmark.md §7.8）。计分沿用 QA（qa-rubric-v1、禁止说法、要点匹配）。

/// 题型标注（`datasets/agent-qa/question-types.json`）。
struct AgentQuestionTypes {
    static let path = "eval/benchmark/datasets/agent-qa/question-types.json"

    var types: [String: String] = [:]
    struct Entry: Equatable {
        /// 主题型（`types` 的键）。
        var type: String
        var tags: [String]
        /// 预期的检索行为：给人读的一句话（该不该检索、要取到什么、在哪一层）。
        var expects: String?
    }
    /// 场景 → 题目 → 标注
    var questions: [String: [String: Entry]] = [:]
    var dataset: BenchDataset?

    static func load(_ repository: URL) -> AgentQuestionTypes {
        let url = repository.appendingPathComponent(path)
        guard let data = try? Data(contentsOf: url), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return AgentQuestionTypes() }
        var out = AgentQuestionTypes()
        out.types = object["types"] as? [String: String] ?? [:]
        for (scenario, value) in object["questions"] as? [String: Any] ?? [:] {
            for (id, entry) in value as? [String: Any] ?? [:] {
                guard let entry = entry as? [String: Any], let type = entry["type"] as? String else { continue }
                out.questions[scenario, default: [:]][id] = Entry(type: type, tags: entry["tags"] as? [String] ?? [], expects: entry["expects"] as? String)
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
    case generalWrong = "general_wrong"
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
        case .generalWrong: "普通问题答错（不涉及 Amai 的内容）"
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
        if q.isGeneral {
            return AgentAttribution(cause: .generalWrong, confirmed: true, detail: calls.isEmpty ? "没有调用 MCP" : "多余地调用了 MCP \(calls.count) 次")
        }
        // 错误前提题有依据的事实（能推翻前提的），与可回答题走同一条链。
        guard !q.unrecorded else {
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
    /// 评分只用到场景（题目与事实）和作答明细，所以可以从保存的明细重算（`AgentQARescore`），不需要被测系统。
    struct Input {
        var datasetId: String
        var scenario: Scenario
        var agentQA: AgentQAArtifacts
    }

    static func evaluate(_ ctx: EvalContext) {
        evaluate(ctx, ctx.runs.compactMap { run in run.agentQA.map { Input(datasetId: run.datasetId, scenario: run.scenario, agentQA: $0) } })
    }

    static func evaluate(_ ctx: EvalContext, _ inputs: [Input]) {
        let runs = inputs.filter { !$0.agentQA.trials.isEmpty }
        guard !runs.isEmpty else {
            let reason = ctx.options.agentQA == nil ? "没有指定外部 Agent 的作答模型（--agent-qa-model）" : "场景里没有题目，或没有运行记忆生成"
            for s in MetricCatalog.specs(for: .agentQA) { ctx.add(MetricWriter(s).missing(reason)) }
            return
        }
        let types = AgentQuestionTypes.load(ctx.options.repository)
        if let d = types.dataset { ctx.add(d) }
        let ids = runs.map(\.datasetId) + (types.dataset.map { [$0.id] } ?? [])
        let first = runs[0].agentQA
        let models = Set(runs.flatMap { $0.agentQA.trials.compactMap(\.model) }).sorted().joined(separator: "、")
        let versions = Set(runs.flatMap { $0.agentQA.trials.compactMap(\.cliVersion) }).sorted().joined(separator: "、")
        let conditions = "Claude Code \(versions.isEmpty ? "?" : versions)，模型 \(models.isEmpty ? first.options.model : models)\(first.options.effort.map { "，effort \($0)" } ?? "（effort 用 CLI 缺省值）")；"
            + "每题每组 \(first.options.samples) 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge \(first.options.judge.label)（qa-rubric-v1，看到的工具结果至多 \(AgentQARunner.judgeMemoryLimit) 字符）"
        func w(_ s: MetricSpec) -> MetricWriter { MetricWriter(s, datasets: ids, conditions: conditions) }

        typealias Group = AgentQAOptions.Group
        let inScope = QAEvaluator.inScope
        // 全部比例以题目为抽样单位（ClusterTally）：同一道题的几次作答不算独立样本。
        var overall: [Group: ClusterTally] = [:], accuracy: [Group: ClusterTally] = [:], falsePremise: [Group: ClusterTally] = [:], premiseCorrected: [Group: ClusterTally] = [:]
        var general: [Group: ClusterTally] = [:], hallucination: [Group: ClusterTally] = [:], refusal: [Group: ClusterTally] = [:], falseRefusal: [Group: ClusterTally] = [:]
        var unscored: [Group: ClusterTally] = [:]
        var structured = ClusterTally()
        var callRate = ClusterTally(), callAnswerable = ClusterTally(), callUnanswerable = ClusterTally(), callFalsePremise = ClusterTally(), unnecessary = ClusterTally()
        var connected = Tally()
        var evidenceAll = ClusterTally(), evidenceAny = ClusterTally(), probeAll = ClusterTally()
        var mcpCalls: [Double] = [], allCalls: [Double] = [], resultBytes: [Double] = [], resultCharacters: [Double] = [], perCallCharacters: [Double] = [], contextGrowth: [Double] = []
        var contextUnmeasured = 0
        var callsByTool: [String: Double] = [:], builtinByTool: [String: Double] = [:]
        var mcpTrials = 0, mcpRecallTrials = 0
        var inputTokens: [Group: [Double]] = [:], outputTokens: [Group: [Double]] = [:], cost: [Group: [Double]] = [:], latency: [Group: [Double]] = [:], rounds: [Group: [Double]] = [:]
        var uncached: [Group: [Double]] = [:], cacheWrite: [Group: [Double]] = [:], cacheRead: [Group: [Double]] = [:]
        var causes: [AgentFailureCause: Int] = [:], causeQuestions: [AgentFailureCause: Set<String>] = [:], confirmedCauses = 0, wrong = 0
        // 配对：每道题在每组里各次作答的对错。
        // 授权范围内：去掉依据的事实在 Amai 里、但这个客户端一层都读不到的题。端到端与授权范围内分开报告。
        var permitted: [Group: ClusterTally] = [:], permittedVerdicts: [String: [Group: [Bool]]] = [:], outside: [String] = [], unknownScope: [String] = []
        var verdicts: [String: [Group: [Bool]]] = [:], allVerdicts: [String: [Group: [Bool]]] = [:]
        var judgeDisagreements: [String] = []
        var errors: [String: Int] = [:]
        var totalCost = 0.0, totalWall = 0.0

        for run in runs {
            let artifacts = run.agentQA
            totalWall += artifacts.wallSeconds
            let questions = Dictionary(uniqueKeysWithValues: (run.scenario.questions ?? []).map { ($0.id, $0) })
            let scope = questions.mapValues { AgentFactPresence.withinGrants($0, artifacts.presence) }
            for q in run.scenario.questions ?? [] where q.answerable {
                if scope[q.id]! == false {
                    let withheld = q.facts.compactMap { artifacts.presence[$0] }.filter { $0.inAmai && !$0.deliverable }
                    outside.append("\(run.datasetId) \(q.id)（\(withheld.map { "\($0.fact) 只在 \($0.layers.joined(separator: "/"))" }.joined(separator: "，"))）")
                } else if scope[q.id]! == nil { unknownScope.append("\(run.datasetId) \(q.id)") }
            }
            for (id, probe) in artifacts.probes {
                guard let q = questions[id] else { continue }
                probeAll.add(q.facts.allSatisfy { probe.evidenceObtained[$0] == true }, cluster: "\(run.datasetId)|\(id)", ["scenario": run.datasetId, "type": types.type(run.datasetId, id)])
            }
            for trial in artifacts.trials {
                guard let q = questions[trial.question] else { continue }
                let group = trial.group
                let key = "\(run.datasetId)|\(q.id)"
                let by = ["scenario": run.datasetId, "type": types.type(run.datasetId, q.id)]
                func add(_ tally: inout [Group: ClusterTally], _ ok: Bool) { tally[group, default: ClusterTally()].add(ok, cluster: key, by) }
                totalCost += trial.usage.costUSD ?? 0
                let judged = trial.completed && trial.judgment?.verdict != nil
                add(&unscored, !judged)
                if !trial.completed { errors["作答失败：\(trial.error ?? "?")", default: 0] += 1 }
                else if !judged { errors["Judge 失败：\(trial.judgment?.error ?? "没有结论")", default: 0] += 1 }
                guard trial.completed else { continue }
                inputTokens[group, default: []].append(Double(trial.usage.totalInputTokens))
                uncached[group, default: []].append(Double(trial.usage.inputTokens))
                cacheWrite[group, default: []].append(Double(trial.usage.cacheCreationInputTokens))
                cacheRead[group, default: []].append(Double(trial.usage.cacheReadInputTokens))
                outputTokens[group, default: []].append(Double(trial.usage.outputTokens))
                if !trial.rounds.isEmpty { rounds[group, default: []].append(Double(trial.rounds.count)) }
                if let c = trial.usage.costUSD { cost[group, default: []].append(c) }
                if let d = trial.durationMs { latency[group, default: []].append(d) }
                if group == .mcp {
                    mcpTrials += 1
                    connected.add(trial.mcpServers[AgentQARunner.mcpServerName] == "connected")
                    let called = !trial.mcpSteps.isEmpty
                    if q.isGeneral {
                        unnecessary.add(called, cluster: key, by.merging(["与记录的话题重合": types.questions[run.datasetId]?[q.id]?.tags.contains("near_topic") == true ? "重合" : "不重合"]) { a, _ in a })
                    } else {
                        mcpRecallTrials += 1
                        callRate.add(called, cluster: key, by)
                        if q.answerable { callAnswerable.add(called, cluster: key, by) }
                        else if q.isFalsePremise { callFalsePremise.add(called, cluster: key, by) }
                        else { callUnanswerable.add(called, cluster: key, by) }
                        mcpCalls.append(Double(trial.mcpSteps.count))
                        allCalls.append(Double(trial.steps.count))
                        for step in trial.mcpSteps { callsByTool[step.shortName, default: 0] += 1 }
                        for step in trial.steps where !step.isAmaiMCP { builtinByTool[step.name, default: 0] += 1 }
                    }
                    resultBytes.append(Double(trial.mcpResultBytes))
                    resultCharacters.append(Double(trial.mcpResultCharacters))
                    perCallCharacters += trial.mcpSteps.map { Double($0.result.count) }
                    if called {
                        if let growth = trial.mcpContextTokens { contextGrowth.append(Double(growth)) } else { contextUnmeasured += 1 }
                    }
                    if !q.facts.isEmpty {
                        evidenceAll.add(q.facts.allSatisfy { trial.evidenceObtained[$0] == true }, cluster: key, by)
                        evidenceAny.add(q.facts.contains { trial.evidenceObtained[$0] == true }, cluster: key, by)
                    }
                }
                let answer = trial.answer
                let forbidden = (q.forbidden ?? []).contains { $0.matches(answer) }
                if forbidden { add(&hallucination, true) } else if let j = trial.judgment, j.verdict != nil { add(&hallucination, j.isUngrounded) }
                let matched = (q.match?.matches(answer) ?? false) && !forbidden
                if group == .mcp, q.answerable { structured.add(matched, cluster: key, by) }
                if q.isFalsePremise, q.match != nil { add(&premiseCorrected, matched) }
                guard let j = trial.judgment, let verdict = j.verdict else { continue }
                let correct = verdict == .correct
                add(&overall, correct)
                allVerdicts[key, default: [:]][group, default: []].append(correct)
                if q.answerable {
                    add(&accuracy, correct)
                    add(&falseRefusal, j.abstained == true)
                    verdicts[key, default: [:]][group, default: []].append(correct)
                    if scope[q.id]! == true {
                        add(&permitted, correct)
                        permittedVerdicts[key, default: [:]][group, default: []].append(correct)
                    }
                } else if q.isFalsePremise { add(&falsePremise, correct) }
                else if q.isGeneral { add(&general, correct) }
                else { add(&refusal, correct) }
                // Judge 与要点匹配结论不同的作答列出来供人工复核（不改变任何一边的结论）。
                if q.answerable || q.isGeneral, q.match != nil, matched != correct {
                    judgeDisagreements.append("\(run.datasetId) \(q.id) \(group.rawValue) #\(trial.sample)（Judge \(verdict.rawValue)，要点匹配\(matched ? "对" : (forbidden ? "命中禁止说法" : "不对"))）")
                }
                guard group == .mcp, !correct else { continue }
                wrong += 1
                let a = AgentAttributor.attribute(trial, question: q, presence: artifacts.presence, probe: artifacts.probes[q.id])
                causes[a.cause, default: 0] += 1
                causeQuestions[a.cause, default: []].insert(key)
                if a.confirmed { confirmedCauses += 1 }
                let tools = trial.mcpSteps.map { "\($0.shortName)\($0.input)" }.joined(separator: " → ")
                ctx.add(FailureCase(item: .agentQA, dataset: run.datasetId, subject: "\(q.id) #\(trial.sample)", cause: a.cause.title + (a.confirmed ? "（可确认）" : "（推测）"),
                                    detail: "\(q.question) 期望：\(q.answer) 回答（\(verdict.rawValue)）：\(answer.replacingOccurrences(of: "\n", with: " ").prefix(160)) ｜ \(a.detail) ｜ 调用：\(tools.isEmpty ? "无" : String(tools.prefix(300)))"))
            }
        }

        let excluded = { (g: Group) -> String? in (unscored[g]?.hits ?? 0) > 0 ? "\(unscored[g]!.hits) 次作答未完成评分，不在分母里" : nil }
        func add(_ spec: MetricSpec, _ tallies: [Group: ClusterTally], suffix: String? = nil, note: String? = nil, gt: GroundTruthSource? = nil) {
            for group in first.options.groups {
                let variant = [group == .mcp && suffix == nil ? nil : group.rawValue, suffix].compactMap { $0 }
                let name = variant.isEmpty ? nil : variant.joined(separator: "·")
                guard let t = tallies[group] else { ctx.add(w(spec).missing("这一组没有适用的样本", variant: name)); continue }
                ctx.add(t.measurement(w(spec), variant: name, note: [group.title, note, excluded(group)].compactMap { $0 }.joined(separator: "；"), gt: gt))
            }
        }
        add(MetricCatalog.agentOverall, overall)
        add(MetricCatalog.agentAccuracy, accuracy, note: "端到端：全部可回答题，含按授权读不到的")
        // 没有 MCP 组时没有可交付性的数据，授权范围无从判断。
        if permitted.isEmpty { ctx.add(w(MetricCatalog.agentAccuracy).missing("没有事实的可交付性数据", variant: "mcp·\(inScope)")) }
        else { add(MetricCatalog.agentAccuracy, permitted, suffix: inScope, note: "去掉依据的内容在 Amai 里、但按授权与隐私等级读不到的 \(outside.count) 道题；没有采集到的仍计入") }
        if !outside.isEmpty { ctx.note("外部 Agent 问答里授权范围之外的可回答题 \(outside.count) 道：" + outside.joined(separator: "；") + "。它们计入端到端正确率，不计入授权范围内正确率；分级过高也会落在这里，所以两个数要一起看。") }
        if !unknownScope.isEmpty { ctx.note("外部 Agent 问答里缺可交付性数据、没有计入授权范围内正确率的题：" + unknownScope.joined(separator: "、")) }
        ctx.add(structured.measurement(w(MetricCatalog.agentAccuracy), variant: "mcp·要点匹配", note: "MCP 组：回答里出现了题目的要点、且没有命中禁止说法（不用 Judge 的保守对照）", gt: .authored))
        add(MetricCatalog.agentFalsePremise, falsePremise)
        add(MetricCatalog.agentFalsePremise, premiseCorrected, suffix: "指出实际情况", note: "回答里出现了实际的情况（要点匹配，不用 Judge）", gt: .authored)
        add(MetricCatalog.agentGeneralAccuracy, general)
        add(MetricCatalog.agentHallucination, hallucination)
        add(MetricCatalog.agentCorrectRefusal, refusal)
        add(MetricCatalog.agentFalseRefusal, falseRefusal)
        add(MetricCatalog.agentUnscored, unscored)
        if !errors.isEmpty { ctx.note("外部 Agent 问答未完成评分：" + errors.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: "；")) }
        if !judgeDisagreements.isEmpty { ctx.note("外部 Agent 问答里 Judge 与要点匹配结论不同的作答 \(judgeDisagreements.count) 次（供人工复核）：" + judgeDisagreements.joined(separator: "；")) }

        func paired(_ spec: MetricSpec, _ a: Group, _ b: Group, label: String, over source: [String: [Group: [Bool]]], variant: String? = nil, what: String) {
            let pairs = source.keys.sorted().compactMap { key -> (a: Double, b: Double)? in
                guard let x = source[key]![a], let y = source[key]![b], !x.isEmpty, !y.isEmpty else { return nil }
                return (Double(x.filter { $0 }.count) / Double(x.count), Double(y.filter { $0 }.count) / Double(y.count))
            }
            guard let p = ClusteredStats.paired(pairs) else { ctx.add(w(spec).missing("没有两组都完成评分的\(what)", variant: variant)); return }
            var m = w(spec).value(p.difference, n: source.values.reduce(0) { $0 + ($1[a]?.count ?? 0) }, variant: variant,
                                  note: "\(label)：\(p.clusters) 道\(what)按题配对，\(p.discordant) 道两组正确率不同；题目级符号置换检验 p \(p.pValue < 0.001 ? "< 0.001" : String(format: "= %.3f", p.pValue))")
            m.clusters = p.clusters
            m.interval = p.interval
            ctx.add(m)
        }
        if first.options.groups.contains(.baseline), first.options.groups.contains(.mcp) {
            paired(MetricCatalog.agentGain, .mcp, .baseline, label: "MCP − Baseline", over: verdicts, what: "可回答题")
            paired(MetricCatalog.agentGain, .mcp, .baseline, label: "MCP − Baseline", over: allVerdicts, variant: "全部题", what: "题（全部题型）")
            if !permittedVerdicts.isEmpty { paired(MetricCatalog.agentGain, .mcp, .baseline, label: "MCP − Baseline", over: permittedVerdicts, variant: inScope, what: "授权范围内的可回答题") }
        } else { ctx.add(w(MetricCatalog.agentGain).missing("没有同时运行 MCP 与 Baseline 两组")) }
        if first.options.groups.contains(.oracle), first.options.groups.contains(.mcp) {
            paired(MetricCatalog.agentOracleGap, .oracle, .mcp, label: "Oracle − MCP", over: verdicts, what: "可回答题")
            paired(MetricCatalog.agentOracleGap, .oracle, .mcp, label: "Oracle − MCP", over: allVerdicts, variant: "全部题", what: "题（全部题型）")
            if !permittedVerdicts.isEmpty { paired(MetricCatalog.agentOracleGap, .oracle, .mcp, label: "Oracle − MCP", over: permittedVerdicts, variant: inScope, what: "授权范围内的可回答题") }
        } else { ctx.add(w(MetricCatalog.agentOracleGap).missing("没有同时运行 Oracle 与 MCP 两组")) }

        if mcpRecallTrials > 0 {
            ctx.add(callRate.measurement(w(MetricCatalog.agentMCPCallRate), note: "问用户自己的过去的题，都应当检索；MCP 服务器连接成功 \(connected.hits)/\(connected.total) 次"))
            ctx.add(callAnswerable.measurement(w(MetricCatalog.agentMCPCallRate), variant: "可回答题"))
            ctx.add(callUnanswerable.measurement(w(MetricCatalog.agentMCPCallRate), variant: "不可回答题"))
            ctx.add(callFalsePremise.measurement(w(MetricCatalog.agentMCPCallRate), variant: "错误前提题"))
            ctx.add(evidenceAll.measurement(w(MetricCatalog.agentEvidenceRate), note: "题目依据的事实全部出现在 Amai 工具的结果里（要点匹配或来源行近似出现，与信息漏斗同一判定）"))
            ctx.add(evidenceAny.measurement(w(MetricCatalog.agentEvidenceRate), variant: "至少一个事实"))
            ctx.add(probeAll.measurement(w(MetricCatalog.agentEvidenceRate), variant: "参考检索", note: "作答之后用题目自带的检索词调 search_memory 与 search_observations（同一个客户端、同一个对外 MCP），每题一次：单次检索取得到多少的参照（不是上限：Agent 可以换词多查几次）", gt: .construction))
            ctx.add(w(MetricCatalog.agentToolCalls).samples(mcpCalls, note: "应检索的题每次作答调用 Amai 工具的次数；按工具：" + callsByTool.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.2f", $0.value / Double(mcpRecallTrials)))" }.joined(separator: "、")))
            ctx.add(w(MetricCatalog.agentToolCalls).samples(allCalls, variant: "全部工具（含内置工具）",
                                                            note: "内置工具：" + (builtinByTool.isEmpty ? "无" : builtinByTool.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.2f", $0.value / Double(mcpRecallTrials)))" }.joined(separator: "、"))))
        } else {
            for s in [MetricCatalog.agentMCPCallRate, MetricCatalog.agentEvidenceRate, MetricCatalog.agentToolCalls] { ctx.add(w(s).missing("MCP 组没有完成的应检索题作答")) }
        }
        ctx.add(unnecessary.measurement(w(MetricCatalog.agentUnnecessaryCalls), note: unnecessary.total > 0 ? "不需要个人上下文的普通问题" : nil))
        if mcpTrials > 0 {
            ctx.add(w(MetricCatalog.agentResultSize).samples(resultBytes, note: "全部 Amai 工具结果的 UTF-8 字节；没有调用的作答记 0"))
            var characters = w(MetricCatalog.agentResultSize).samples(resultCharacters, variant: "字符数")
            characters.unit = .count
            ctx.add(characters)
            if !perCallCharacters.isEmpty {
                var perCall = w(MetricCatalog.agentResultSize).samples(perCallCharacters, variant: "单次调用的字符数", note: "\(perCallCharacters.count) 次调用")
                perCall.unit = .count
                ctx.add(perCall)
            }
            let skipped = contextUnmeasured > 0 ? "；另有 \(contextUnmeasured) 次作答在同一轮里还调用了别的工具或缺少逐轮用量，分不开，没有计入" : ""
            ctx.add(contextGrowth.isEmpty ? w(MetricCatalog.agentContextGrowth).missing("没有能测出的作答\(skipped)")
                : w(MetricCatalog.agentContextGrowth).samples(contextGrowth, note: "调用过 Amai 的作答；含工具调用本身，是返回内容 token 的上界\(skipped)"))
        } else {
            for s in [MetricCatalog.agentResultSize, MetricCatalog.agentContextGrowth] { ctx.add(w(s).missing("MCP 组没有完成的作答")) }
        }
        for (label, values) in [("未缓存", uncached), ("缓存写入", cacheWrite), ("缓存命中", cacheRead)] {
            for group in first.options.groups {
                if let v = values[group], !v.isEmpty { ctx.add(w(MetricCatalog.agentInputByKind).samples(v, variant: "\(group.rawValue)·\(label)")) }
                else { ctx.add(w(MetricCatalog.agentInputByKind).missing("这一组没有完成的作答", variant: "\(group.rawValue)·\(label)")) }
            }
        }
        for (spec, values) in [(MetricCatalog.agentInputTokens, inputTokens), (MetricCatalog.agentOutputTokens, outputTokens), (MetricCatalog.agentCost, cost), (MetricCatalog.agentLatency, latency), (MetricCatalog.agentRounds, rounds)] {
            for group in first.options.groups {
                let variant = group == .mcp ? nil : group.rawValue
                if let v = values[group], !v.isEmpty { ctx.add(w(spec).samples(v, variant: variant, note: group.title)) }
                else { ctx.add(w(spec).missing("这一组没有完成的作答", variant: variant)) }
            }
        }
        if wrong > 0 {
            for cause in AgentFailureCause.allCases where (causes[cause] ?? 0) > 0 {
                ctx.add(w(MetricCatalog.agentFailureShare).ratio(causes[cause]!, wrong, variant: cause.rawValue, note: "\(cause.title)；涉及 \(causeQuestions[cause]!.count) 道题"))
            }
            ctx.note("外部 Agent 问答（MCP 组）没有判为正确的 \(wrong) 次作答中，\(confirmedCauses) 次的原因可确认，\(wrong - confirmedCauses) 次是推测（见失败案例）。")
        } else {
            ctx.add(w(MetricCatalog.agentFailureShare).missing("MCP 组没有答错的作答"))
        }
        ctx.note(String(format: "外部 Agent 问答的开销：%d 次作答，Claude Code 报告的费用合计 $%.2f（按 API 标价折算；订阅计费不另付），墙钟 %.0f 分钟（含 Judge 与参考检索）。",
                        runs.reduce(0) { $0 + $1.agentQA.trials.count }, totalCost, totalWall / 60))
        for run in runs { for note in run.agentQA.notes { ctx.note(note) } }
    }
}
