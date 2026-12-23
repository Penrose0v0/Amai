import AmaiCore
import Foundation
import Testing
@testable import AmaiBenchmark

// 外部 Agent 问答（docs/benchmark.md §7.8）：stream-json 的解析、证据判定、失败归因的规则，以及在真实 Hub（测试构建）上
// 经正式的对外 MCP 走完一遍（作答方是一个输出 stream-json 的假 `claude`，不调用任何模型）。

@Suite("Agent QA: stream parsing, evidence and attribution")
struct AgentQAUnitTests {
    static let stream = """
    {"type":"system","subtype":"init","model":"claude-sonnet-5-6","claude_code_version":"2.1.355","tools":["ToolSearch","mcp__amai__search_memory"],"mcp_servers":[{"name":"amai","status":"connected"}]}
    {"type":"assistant","message":{"content":[{"type":"text","text":"Let me check."},{"type":"tool_use","id":"t1","name":"ToolSearch","input":{"query":"select:mcp__amai__search_memory"}}]}}
    {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"tool_reference","tool_name":"mcp__amai__search_memory"}]}]}}
    {"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"mcp__amai__search_memory","input":{"query":"Orion 发布日","limit":5}}]}}
    {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":[{"type":"text","text":"{\\"results\\":[{\\"content\\":\\"赵敏：Orion 的发布日推迟到 12 月 19 日\\\\n第二行\\",\\"date\\":\\"2026-11-20\\"}]}"}],"is_error":false}]}}
    {"type":"result","subtype":"success","is_error":false,"result":"12 月 19 日。","duration_ms":4200,"duration_api_ms":3900,"num_turns":3,"total_cost_usd":0.031,"permission_denials":[],"usage":{"input_tokens":10,"cache_creation_input_tokens":2000,"cache_read_input_tokens":3000,"output_tokens":120}}
    """

    @Test("stream-json gives the model, tools, each tool call with its result, the answer and the usage")
    func parse() {
        var trial = AgentTrial(question: "Q1", group: .mcp, sample: 1, prompt: "", answer: "")
        AgentStream.parse(Data(Self.stream.utf8), into: &trial)
        #expect(trial.error == nil)
        #expect(trial.model == "claude-sonnet-5-6" && trial.cliVersion == "2.1.355")
        #expect(trial.mcpServers["amai"] == "connected")
        #expect(trial.steps.map(\.name) == ["ToolSearch", "mcp__amai__search_memory"])
        #expect(trial.steps[0].result == "[tool_reference: mcp__amai__search_memory]")
        #expect(trial.mcpSteps.count == 1 && trial.mcpSteps[0].shortName == "search_memory")
        #expect(trial.mcpSteps[0].input == #"{"limit":5,"query":"Orion 发布日"}"#)
        #expect(trial.answer == "12 月 19 日。")
        #expect(trial.usage.totalInputTokens == 5010 && trial.usage.outputTokens == 120 && trial.usage.turns == 3)
        #expect(trial.usage.costUSD == 0.031 && trial.durationMs == 4200)
    }

    @Test("a stream without a result message is an unfinished answer, not an empty one")
    func noResult() {
        var trial = AgentTrial(question: "Q1", group: .mcp, sample: 1, prompt: "", answer: "")
        AgentStream.parse(Data(Self.stream.split(separator: "\n").dropLast().joined(separator: "\n").utf8), into: &trial)
        #expect(trial.error != nil && !trial.completed)
    }

    @Test("tool results are flattened from JSON into lines and de-duplicated for the Judge")
    func flatten() {
        let json = #"{"results":[{"content":"a\nb","sources":["2026-11-20"]},{"content":"a"}],"partial":false}"#
        #expect(AgentEvidence.flatten(json) == ["a", "b", "2026-11-20", "a"])
        #expect(AgentEvidence.flatten("plain\ntext") == ["plain", "text"])
        let step = AgentToolStep(id: "1", name: "mcp__amai__search_memory", input: "{}", result: json, isError: false)
        let failed = AgentToolStep(id: "2", name: "mcp__amai__get_timeline", input: "{}", result: "secret error", isError: true)
        #expect(AgentEvidence.shown([step, step, failed]) == "a\nb\n2026-11-20")
    }

    @Test("all three groups get the same flags except the MCP configuration and the allowed tools")
    func arguments() {
        let agent = ClaudeCodeAgent(executable: URL(fileURLWithPath: "/bin/claude"), model: "sonnet", effort: "medium", timeout: 60, budgetUSD: 1,
                                    appendSystemPrompt: AgentQARunner.dateContext("Friday"))
        let none = agent.arguments(mcpConfig: URL(fileURLWithPath: "/n.json"), allowMCP: false)
        let amai = agent.arguments(mcpConfig: URL(fileURLWithPath: "/a.json"), allowMCP: true)
        for args in [none, amai] {
            #expect(args.contains("--strict-mcp-config") && args.contains("--no-session-persistence"))
            #expect(!args.contains("--tools"))
            #expect(args[args.firstIndex(of: "--permission-prompts")! + 1] == "none")
            #expect(args[args.firstIndex(of: "--setting-sources")! + 1] == "project")
            #expect(args[args.firstIndex(of: "--effort")! + 1] == "medium")
        }
        #expect(!none.contains("--allowedTools"))
        #expect(amai[amai.firstIndex(of: "--allowedTools")! + 1] == "mcp__amai")
        // 系统提示的附加段只有时刻：不提 Amai、记忆或工具。
        let context = AgentQARunner.dateContext("Friday").lowercased()
        #expect(!context.contains("amai") && !context.contains("memory") && !context.contains("tool"))
    }

    static func question(answerable: Bool = true) -> Scenario.Question {
        Scenario.Question(id: "Q1", question: "Orion 发布日？", answer: "12 月 19 日", facts: answerable ? ["B2"] : [], match: nil, forbidden: nil, query: "Orion 发布日")
    }

    static func trial(calls: Int, obtained: Bool?) -> AgentTrial {
        var t = AgentTrial(question: "Q1", group: .mcp, sample: 1, prompt: "", answer: "")
        t.steps = (0..<calls).map { AgentToolStep(id: "\($0)", name: "mcp__amai__search_observations", input: #"{"query":"发布"}"#, result: "[]", isError: false) }
        if let obtained { t.evidenceObtained = ["B2": obtained] }
        return t
    }

    static func presence(inAmai: Bool, deliverable: Bool) -> [String: AgentFactPresence] {
        ["B2": AgentFactPresence(fact: "B2", inAmai: inAmai, deliverable: deliverable, layers: inAmai ? ["observation"] : [], deliverableLayers: deliverable ? ["observation"] : [])]
    }

    static func probe(_ obtained: Bool) -> AgentProbe {
        AgentProbe(question: "Q1", query: "Orion 发布日", steps: [], evidenceObtained: ["B2": obtained])
    }

    @Test("attribution: no call, evidence in hand, missing, withheld, retrievable with the reference query, not retrievable")
    func attribution() {
        let q = Self.question()
        func cause(_ t: AgentTrial, _ p: [String: AgentFactPresence], _ probe: AgentProbe?) -> AgentAttribution {
            AgentAttributor.attribute(t, question: q, presence: p, probe: probe)
        }
        let ok = Self.presence(inAmai: true, deliverable: true)
        #expect(cause(Self.trial(calls: 0, obtained: nil), ok, Self.probe(true)).cause == .noMCPCall)
        #expect(cause(Self.trial(calls: 0, obtained: nil), ok, nil).confirmed)
        let withEvidence = cause(Self.trial(calls: 2, obtained: true), ok, Self.probe(true))
        #expect(withEvidence.cause == .answeredWithEvidence && withEvidence.confirmed)
        #expect(cause(Self.trial(calls: 1, obtained: false), Self.presence(inAmai: false, deliverable: false), Self.probe(false)).cause == .notInAmai)
        #expect(cause(Self.trial(calls: 1, obtained: false), Self.presence(inAmai: true, deliverable: false), Self.probe(false)).cause == .notDeliverable)
        // 参考检索词取得到：推测为参数不当，不是确认的。
        let query = cause(Self.trial(calls: 1, obtained: false), ok, Self.probe(true))
        #expect(query.cause == .wrongToolOrQuery && !query.confirmed)
        let retrieval = cause(Self.trial(calls: 1, obtained: false), ok, Self.probe(false))
        #expect(retrieval.cause == .notRetrieved && retrieval.confirmed)
        // 没有诊断数据时不硬归。
        #expect(cause(Self.trial(calls: 1, obtained: false), [:], nil).cause == .unknown)
        #expect(AgentAttributor.attribute(Self.trial(calls: 1, obtained: nil), question: Self.question(answerable: false), presence: [:], probe: nil).cause == .unanswerableAnswered)
    }

    @Test("the question-type annotation covers every question of the shared scenarios")
    func questionTypes() throws {
        let root = HubTestSupport.repository
        let types = AgentQuestionTypes.load(root)
        #expect(types.dataset != nil)
        for name in ["workday", "update-3day"] {
            let scenario = try Scenario.load(root.appendingPathComponent("eval/benchmark/datasets/synthetic/\(name).json"))
            for q in scenario.questions ?? [] {
                let type = types.type(scenario.id, q.id)
                #expect(types.types[type] != nil, "\(scenario.id) \(q.id) has no known type")
                #expect((type == "abstention") == !q.answerable, "\(scenario.id) \(q.id): abstention must match unanswerable")
            }
        }
    }
}

/// 按回答里有没有标准答案判定：含 "12 月 19" 为 correct，否则 incorrect 且拒答。
final class ContainsJudge: ChatModel, @unchecked Sendable {
    let identifier = "fake:contains-judge"
    let sendsDataOffDevice = false
    let supportsImages = false
    let supportsTools = false

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let prompt = request.messages.last?.text ?? ""
        let answer = prompt.components(separatedBy: "ASSISTANT'S ANSWER:").last ?? ""
        let reply = answer.contains("12 月 19")
            ? #"{"verdict": "correct", "abstained": false, "unsupported_claims": [], "rationale": "r"}"#
            : #"{"verdict": "incorrect", "abstained": true, "unsupported_claims": [], "rationale": "r"}"#
        return AsyncThrowingStream { continuation in
            continuation.yield(.text(reply))
            continuation.yield(.finished(ChatUsage()))
            continuation.finish()
        }
    }
}

@Suite("Agent QA through the Hub's external MCP", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct AgentQAHubTests {
    /// 假的 `claude`：按参数与输入决定扮演哪一组，输出 stream-json。MCP 组"调用"一次 search_observations（结果是写死的），
    /// Baseline 说没有记录，Oracle 照抄证据。
    static func fakeClaude(_ directory: URL) throws -> URL {
        let script = directory.appendingPathComponent("claude")
        let body = #"""
        #!/bin/bash
        input=$(cat)
        mcp=no; for a in "$@"; do [ "$a" = "--allowedTools" ] && mcp=yes; done
        echo '{"type":"system","subtype":"init","model":"fake-model","claude_code_version":"0.0.0","tools":["ToolSearch"],"mcp_servers":[]}'
        if [ $mcp = yes ]; then
          echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"mcp__amai__search_observations","input":{"query":"Orion"}}]}}'
          echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"{\"results\":[{\"text\":\"Orion 的发布日推迟到 12 月 19 日\"}]}"}]}]}}'
          answer="12 月 19 日"
        elif echo "$input" | grep -q "Records from my screen history"; then
          answer="按记录是 12 月 19 日"
        else
          answer="我没有这方面的记录。"
        fi
        echo "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"$answer\",\"duration_ms\":1000,\"num_turns\":1,\"total_cost_usd\":0.01,\"permission_denials\":[],\"usage\":{\"input_tokens\":1,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":5}}"
        """#
        try Data(body.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test("three groups answer, the formal MCP serves the reference query, and the evaluator scores and attributes them")
    func endToEnd() async throws {
        let fixture = try await EvaluatorTests.ingest()
        defer { try? FileManager.default.removeItem(at: fixture.work) }
        var run = fixture.run
        // 屏幕记录开放到 L1（合成场景没有跑分类）：外部主体读得到它们。
        for o in run.observations.values {
            try await run.sut.setBlockPrivacy(ids: o.blocks.map(\.id), level: 1)
            try await run.sut.setContextPrivacy(observationId: o.id, field: "app", level: 1)
            try await run.sut.setContextPrivacy(observationId: o.id, field: "title", level: 1)
        }
        // Oracle 的证据：题目依据的 B2，加上被它取代的 B（更新题要自己按时间判断）。
        let records = AgentQARunner.oracleRecords(run, question: run.scenario.questions![0])
        #expect(records.count == 2 && records[0].contains("12 月 12") && records[1].contains("12 月 19"))

        var options = AgentQAOptions(model: "fake", judge: .claude("fake"))
        options.executable = try Self.fakeClaude(fixture.work)
        options.judgeOverride = { ContainsJudge() }
        options.samples = 2
        let artifacts = try await AgentQARunner.run(run, options: options, work: fixture.work.appendingPathComponent("agent-qa"), log: { _ in })
        #expect(artifacts.trials.count == 6)
        #expect(artifacts.trials.allSatisfy { $0.completed })
        let mcp = artifacts.trials.filter { $0.group == .mcp }
        #expect(mcp.allSatisfy { $0.evidenceObtained["B2"] == true && $0.mcpSteps.count == 1 })
        // 参考检索经真的 `amai-hub mcp` 转发，以 external:mcp:bench-agent 读到 B2。
        let probe = try #require(artifacts.probes["Q1"])
        #expect(probe.steps.count == 2 && probe.evidenceObtained["B2"] == true, "\(probe.steps)")
        let presence = try #require(artifacts.presence["B2"])
        #expect(presence.inAmai && presence.deliverable && presence.deliverableLayers.contains("observation"))
        #expect(artifacts.grants.count == 5)

        run.agentQA = artifacts
        var benchOptions = BenchOptions(repository: HubTestSupport.repository, runDirectory: fixture.work)
        benchOptions.agentQA = options
        let ctx = EvalContext(runs: [run], options: benchOptions)
        AgentQAEvaluator.evaluate(ctx)
        func m(_ spec: MetricSpec, _ variant: String? = nil) throws -> AmaiBenchmark.Measurement { try #require(ctx.measurements.first { $0.metric == spec.id && $0.variant == variant }) }
        #expect(try m(MetricCatalog.agentAccuracy).value == 1)
        #expect(try m(MetricCatalog.agentAccuracy, "baseline").value == 0)
        #expect(try m(MetricCatalog.agentAccuracy, "oracle").value == 1)
        #expect(try m(MetricCatalog.agentGain).value == 1 && m(MetricCatalog.agentGain).n == 2)
        #expect(try m(MetricCatalog.agentOracleGap).value == 0)
        #expect(try m(MetricCatalog.agentFalseRefusal, "baseline").value == 1)
        #expect(try m(MetricCatalog.agentMCPCallRate).value == 1)
        #expect(try m(MetricCatalog.agentEvidenceRate).value == 1)
        #expect(try m(MetricCatalog.agentEvidenceRate, "参考检索").value == 1)
        #expect(try m(MetricCatalog.agentToolCalls).value == 1)
        #expect(try m(MetricCatalog.agentLatency).status == .measured)
        #expect(try m(MetricCatalog.agentFailureShare).status == .notMeasured)
        // 明细：轨迹与归因写得出来。
        let files = AgentQADetails.write(run, artifacts, options: benchOptions)
        #expect(files.count == 2)
        let markdown = try String(contentsOf: benchOptions.detailsDirectory.appendingPathComponent("tiny-agent-qa.md"), encoding: .utf8)
        #expect(markdown.contains("search_observations") && markdown.contains("参考检索"))
    }
}
