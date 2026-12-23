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
    {"type":"assistant","message":{"id":"m1","usage":{"input_tokens":2,"cache_creation_input_tokens":4000,"cache_read_input_tokens":18000,"output_tokens":2},"content":[{"type":"thinking","thinking":""}]}}
    {"type":"assistant","message":{"id":"m1","usage":{"input_tokens":2,"cache_creation_input_tokens":4000,"cache_read_input_tokens":18000,"output_tokens":2},"content":[{"type":"text","text":"Let me check."},{"type":"tool_use","id":"t1","name":"ToolSearch","input":{"query":"select:mcp__amai__search_memory"}}]}}
    {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"tool_reference","tool_name":"mcp__amai__search_memory"}]}]}}
    {"type":"assistant","message":{"id":"m2","usage":{"input_tokens":2,"cache_creation_input_tokens":900,"cache_read_input_tokens":22000,"output_tokens":3},"content":[{"type":"tool_use","id":"t2","name":"mcp__amai__search_memory","input":{"query":"Orion 发布日","limit":5}}]}}
    {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":[{"type":"text","text":"{\\"results\\":[{\\"content\\":\\"赵敏：Orion 的发布日推迟到 12 月 19 日\\\\n第二行\\",\\"date\\":\\"2026-11-20\\"}]}"}],"is_error":false}]}}
    {"type":"assistant","message":{"id":"m3","usage":{"input_tokens":2,"cache_creation_input_tokens":600,"cache_read_input_tokens":22900,"output_tokens":3},"content":[{"type":"text","text":"12 月 19 日。"}]}}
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
        // 三轮请求（num_turns 不等于轮数；同一轮的几个内容块是几条 assistant 消息，只算一轮）。
        #expect(trial.rounds.map(\.id) == ["m1", "m2", "m3"] && trial.rounds.map(\.totalInputTokens) == [22002, 22902, 23502])
        #expect(trial.rounds.map(\.amaiCalls) == [0, 1, 0] && trial.rounds.map(\.otherCalls) == [1, 0, 0])
        // 上下文增长只算 Amai 那一轮之后的：23502 − 22902，不含 ToolSearch 那一轮。
        #expect(trial.mcpContextTokens == 600)
        #expect(trial.mcpResultCharacters == trial.mcpSteps[0].result.count && trial.mcpResultBytes > trial.mcpResultCharacters)
    }

    @Test("context growth is not reported when it cannot be separated, and is zero without a call")
    func contextGrowth() {
        var trial = Self.trial(calls: 1, obtained: nil)
        #expect(trial.mcpContextTokens == nil)
        trial.rounds = [AgentRound(id: "a", inputTokens: 100, amaiCalls: 1, otherCalls: 1), AgentRound(id: "b", inputTokens: 300)]
        #expect(trial.mcpContextTokens == nil)
        trial.rounds[0].otherCalls = 0
        #expect(trial.mcpContextTokens == 200)
        #expect(Self.trial(calls: 0, obtained: nil).mcpContextTokens == 0)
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
            // 能碰到其他会话、定时任务、推送的内置工具三组都关掉。
            let disallowed = args[args.firstIndex(of: "--disallowedTools")! + 1]
            #expect(disallowed.contains("SendMessage") && disallowed.contains("ListAgents") && disallowed.contains("CronCreate") && !disallowed.contains("Bash"))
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
        // 普通问题答错与 Amai 的内容无关；错误前提题有依据的事实，走与可回答题相同的链。
        var general = Self.question(answerable: false)
        general.kind = .general
        #expect(AgentAttributor.attribute(Self.trial(calls: 0, obtained: nil), question: general, presence: [:], probe: nil).cause == .generalWrong)
        var premise = Self.question()
        premise.kind = .falsePremise
        #expect(!premise.answerable && !premise.unrecorded)
        #expect(AgentAttributor.attribute(Self.trial(calls: 1, obtained: true), question: premise, presence: ok, probe: nil).cause == .answeredWithEvidence)
    }

    @Test("every question of every scenario Agent QA uses has a type, and the type agrees with how it is scored")
    func questionTypes() throws {
        let root = HubTestSupport.repository
        let types = AgentQuestionTypes.load(root)
        #expect(types.dataset != nil)
        var texts: [String: String] = [:], perType: [String: Int] = [:]
        for (path, scenario) in try AgentQADatasetFiles.all(root) {
            let questions = scenario.questions ?? []
            // 标注与题目一一对应：没有多余的标注，也没有漏标的题。
            #expect(Set(types.questions[scenario.id].map { Array($0.keys) } ?? []) == Set(questions.map(\.id)), "\(path)")
            for q in questions {
                let label = "\(scenario.id) \(q.id)"
                let entry = try #require(types.questions[scenario.id]?[q.id], "\(label) has no annotation")
                #expect(types.types[entry.type] != nil, "\(label) has no known type")
                #expect((entry.type == "abstention") == q.unrecorded, "\(label): abstention must match unrecorded")
                #expect((entry.type == "false_premise") == q.isFalsePremise, "\(label)")
                #expect((entry.type == "general") == q.isGeneral, "\(label)")
                #expect(!(entry.expects ?? "").isEmpty, "\(label) does not say what retrieval is expected")
                #expect(texts.updateValue(label, forKey: MatchRule.fold(q.question)) == nil, "\(label) repeats another question")
                perType[entry.type, default: 0] += 1
            }
        }
        #expect(texts.count >= 60 && texts.count <= 100, "\(texts.count) questions")
        // 八类能力都有题，每一类都够看出方向。
        for type in types.types.keys { #expect(perType[type, default: 0] >= 6, "\(type): \(perType[type, default: 0])") }
    }

    @Test("reference answers satisfy their own key points, avoid the forbidden claims, and evidence can be captured")
    func groundTruth() throws {
        for (path, scenario) in try AgentQADatasetFiles.all(HubTestSupport.repository) {
            let sightings = ScenarioTimeline.sightings(scenario, excluded: { $0.excluded == true })
            for q in scenario.questions ?? [] {
                let label = "\(path) \(q.id)"
                if q.answerable || q.isGeneral {
                    #expect(q.match?.matches(q.answer) == true, "\(label): the reference answer fails its own match")
                    #expect(!(q.forbidden ?? []).contains { $0.matches(q.answer) }, "\(label): the reference answer hits a forbidden claim")
                }
                if q.isFalsePremise { #expect(q.match?.matches(q.answer) == true, "\(label)") }
                #expect(q.facts.isEmpty || q.query != nil, "\(label) has no reference query")
                #expect(!q.facts.isEmpty || q.query == nil, "\(label): nothing to look for")
                if scenario.id != "workday" {
                    for f in q.facts { #expect(sightings.contains { $0.fact == f && $0.capturable }, "\(label): \(f) can never be captured") }
                }
            }
        }
    }

    @Test("Oracle records say who sent a chat message, as the accessibility tree does")
    func oracleSpeaker() throws {
        let scenario = try #require(try AgentQADatasetFiles.own(HubTestSupport.repository).first { $0.scenario.id == "apartment-move" }).scenario
        #expect(AgentQARunner.speaker(scenario, window: "lark", text: "I'll bill Larkspur by the hour this time, not a fixed fee") == "Me")
        let spoken = scenario.events.flatMap { $0.lines ?? [] }.first { $0.speaker != nil && $0.speaker != "Me" }
        let line = try #require(spoken)
        let window = try #require(scenario.events.first { $0.lines?.contains(line) == true }?.window)
        #expect(AgentQARunner.speaker(scenario, window: window, text: line.text) == line.speaker)
        #expect(AgentQARunner.speaker(scenario, window: window, text: "not in the scenario") == nil)
    }

    @Test("the scenarios of Agent QA run only when they are named")
    func scenarioSelection() throws {
        let root = HubTestSupport.repository
        var options = BenchOptions(repository: root, runDirectory: root)
        #expect(try Bench.scenarios(options).map(\.scenario.id).sorted() == ["update-3day", "workday"])
        let own = try AgentQADatasetFiles.own(root).map(\.scenario.id)
        #expect(!own.isEmpty)
        options.scenarios = Set(own + ["workday"])
        let selected = try Bench.scenarios(options)
        #expect(Set(selected.map(\.scenario.id)) == Set(own + ["workday"]))
        #expect(selected.filter { own.contains($0.scenario.id) }.allSatisfy { $0.dataset.path.hasPrefix("eval/benchmark/datasets/agent-qa/scenarios/") && $0.dataset.kind == "synthetic" })
    }
}

/// Agent QA 用到的全部场景文件：共享的两个，加上它自己的（`datasets/agent-qa/scenarios`）。
enum AgentQADatasetFiles {
    static func own(_ root: URL) throws -> [(path: String, scenario: Scenario)] {
        let directory = root.appendingPathComponent("eval/benchmark/datasets/agent-qa/scenarios")
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
            .sorted { $0.path < $1.path }.map { ($0.lastPathComponent, try Scenario.load($0)) }
    }

    static func all(_ root: URL) throws -> [(path: String, scenario: Scenario)] {
        try ["workday", "update-3day"].map { ($0, try Scenario.load(root.appendingPathComponent("eval/benchmark/datasets/synthetic/\($0).json"))) } + own(root)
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

/// 前 `failures` 次调用失败，之后给出合格的判定。
final class FlakyJudge: ChatModel, @unchecked Sendable {
    struct Outage: Error, CustomStringConvertible { var description: String { "exit 1, no result" } }
    let identifier = "fake:flaky-judge"
    let sendsDataOffDevice = false
    let supportsImages = false
    let supportsTools = false
    private let lock = NSLock()
    private var remaining: Int
    private(set) var calls = 0

    init(failures: Int) { remaining = failures }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let fails = lock.withLock { calls += 1; defer { remaining -= 1 }; return remaining > 0 }
        return AsyncThrowingStream { continuation in
            guard !fails else { return continuation.finish(throwing: Outage()) }
            continuation.yield(.text(#"{"verdict": "correct", "abstained": false, "unsupported_claims": [], "rationale": "r"}"#))
            continuation.yield(.finished(ChatUsage()))
            continuation.finish()
        }
    }
}

@Suite("Judge retries")
struct JudgeRetryTests {
    static func judge(_ model: FlakyJudge) async -> QAJudgment {
        let item = QAItem(
            id: "Q1", conversation: "Q1", turn: 0, type: .unanswerable, subtype: "absentEntity", language: "zh", question: "q", expectedAnswer: "没有记录",
            keyPoints: [], evidence: [], context: [], absentTerms: [], maxOverlap: 0
        )
        return await QAJudge(model: model).judge(item: item, evidence: [], context: [], previous: [], memoryShown: "", answer: "a")
    }

    @Test("One failed call is retried; two failures leave the answer unscored and say why")
    func retriesOnce() async {
        let once = FlakyJudge(failures: 1)
        let recovered = await Self.judge(once)
        #expect(recovered.verdict == .correct && recovered.error == nil && once.calls == 2)
        let always = FlakyJudge(failures: 5)
        let failed = await Self.judge(always)
        #expect(failed.verdict == nil && always.calls == 2)
        #expect(failed.error == "judge error: exit 1, no result")
    }
}

@Suite("Agent QA: end-to-end and within-grants accuracy, rescoring a saved run")
struct AgentQARescoreTests {
    static func fact(_ id: String, inAmai: Bool, deliverable: Bool) -> AgentFactPresence {
        AgentFactPresence(fact: id, inAmai: inAmai, deliverable: deliverable, layers: inAmai ? ["observation"] : [], deliverableLayers: deliverable ? ["observation"] : [])
    }

    static func question(_ id: String, _ text: String, _ answer: String, fact: String) -> Scenario.Question {
        Scenario.Question(id: id, question: text, answer: answer, facts: [fact], match: nil, forbidden: nil, query: text)
    }

    @Test("a question is outside the grants only when Amai has a fact that no layer delivers; a fact Amai never captured stays inside")
    func withinGrants() {
        let q = Self.question("Q", "q", "a", fact: "A")
        #expect(AgentFactPresence.withinGrants(q, ["A": Self.fact("A", inAmai: true, deliverable: true)]) == true)
        #expect(AgentFactPresence.withinGrants(q, ["A": Self.fact("A", inAmai: true, deliverable: false)]) == false)
        #expect(AgentFactPresence.withinGrants(q, ["A": Self.fact("A", inAmai: false, deliverable: false)]) == true)
        #expect(AgentFactPresence.withinGrants(q, [:]) == nil)
    }

    /// 一次保存下来的运行：Q1（B2，读得到）答对两次，其中第 2 次没有 Judge 结论；Q2（A，读不到）答不出。
    static func savedRun(_ root: URL) throws -> URL {
        var scenario = ScenarioTests.tiny()
        scenario.questions = [question("Q1", "Orion 发布日？", "12 月 19 日", fact: "B2"), question("Q2", "评审在什么时候？", "周四三点", fact: "A")]
        let datasets = root.appendingPathComponent("eval/benchmark/datasets/synthetic", isDirectory: true)
        try FileManager.default.createDirectory(at: datasets, withIntermediateDirectories: true)
        let file = datasets.appendingPathComponent("tiny.json")
        try JSONEncoder().encode(scenario).write(to: file)

        func trial(_ q: Int, _ group: AgentQAOptions.Group, _ sample: Int, _ answer: String, _ verdict: String?) throws -> AgentTrial {
            let id = "Q\(q)"
            var t = AgentTrial(question: id, group: group, sample: sample, prompt: scenario.questions![q - 1].question, answer: answer)
            if group == .mcp { t.steps = [AgentToolStep(id: "s", name: "mcp__amai__search_memory", input: "{}", result: "[]", isError: false)]; t.evidenceObtained = q == 1 ? ["B2": true] : ["A": false] }
            var json: [String: Any] = ["item": id, "unsupportedClaims": [], "rationale": "kept", "judge": "fake:contains-judge", "rubric": QARubric.id]
            if let verdict { json["verdict"] = verdict; json["abstained"] = verdict != "correct" } else { json["error"] = "judge error: Failure" }
            t.judgment = try JSONDecoder().decode(QAJudgment.self, from: JSONSerialization.data(withJSONObject: json))
            return t
        }
        var trials: [AgentTrial] = []
        for sample in 1...2 {
            trials.append(try trial(1, .baseline, sample, "不知道", "incorrect"))
            trials.append(try trial(1, .mcp, sample, "12 月 19 日", sample == 1 ? "correct" : nil))
            trials.append(try trial(2, .baseline, sample, "不知道", "incorrect"))
            trials.append(try trial(2, .mcp, sample, "没有找到", "incorrect"))
        }
        let source = root.appendingPathComponent("saved", isDirectory: true)
        var options = BenchOptions(repository: root, runDirectory: source)
        options.scenarios = ["tiny"]
        options.writeDetail("tiny-agent-qa-trials.json", AgentQADetails.Record(
            scenario: "tiny", now: AgentQARunner.nowText(AgentQARunner.now(scenario), timeZone: scenario.tz), grants: AgentQARunner.grants, trials: trials, probes: [],
            presence: [fact("A", inAmai: true, deliverable: false), fact("B2", inAmai: true, deliverable: true)]
        ))
        var result = BenchResult(runId: "saved", label: "t", startedAt: Date(timeIntervalSince1970: 0), gitCommit: "c", gitDirty: false, machine: "m", repeats: 1,
                                 options: ["agentQA": "作答 claude-code:sonnet，Judge claude-code:opus，每题每组 2 次"])
        result.datasets = [BenchDataset(id: "tiny", kind: "synthetic", path: "eval/benchmark/datasets/synthetic/tiny.json", sha256: TextMetrics.sha256(file: file), title: "tiny", facts: 6, mode: "perception")]
        // 内置助手：两题里错了 Q2。
        result.measurements = [MetricWriter(MetricCatalog.qaAccuracy, datasets: ["tiny"]).ratio(1, 2)]
        result.failures = [FailureCase(item: .qa, dataset: "tiny", subject: "Q2", cause: "x", detail: "")]
        result.notes = ["外部 Agent 问答未完成评分：Judge 失败：judge error: Failure ×1", "别的说明"]
        try Bench.write(result, to: source)
        return source
    }

    @Test("only answers without a verdict go to the Judge, statistics are recomputed, and the saved run is left untouched")
    func rescore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rescore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try Self.savedRun(root)
        let files = ["result.json", "report.md", "details/tiny-agent-qa-trials.json"]
        let before = try files.map { try Data(contentsOf: source.appendingPathComponent($0)) }
        let out = root.appendingPathComponent("out", isDirectory: true)
        let result = try await AgentQARescore.run(source, options: BenchOptions(repository: root, runDirectory: out), judgeOverride: { ContainsJudge() }, log: { _ in })

        #expect(try files.map { try Data(contentsOf: source.appendingPathComponent($0)) } == before)
        func m(_ spec: MetricSpec, _ variant: String? = nil) throws -> AmaiBenchmark.Measurement { try #require(result.measurements.first { $0.metric == spec.id && $0.variant == variant }) }
        // 端到端 2/4：Q2 按授权读不到，仍计入；授权范围内 2/2。
        #expect(try m(MetricCatalog.agentAccuracy).numerator == 2 && m(MetricCatalog.agentAccuracy).denominator == 4)
        #expect(try m(MetricCatalog.agentAccuracy, "mcp·授权范围内").numerator == 2 && m(MetricCatalog.agentAccuracy, "mcp·授权范围内").denominator == 2)
        #expect(try m(MetricCatalog.agentGain, "授权范围内").value == 1 && m(MetricCatalog.agentGain).value == 0.5)
        #expect(try m(MetricCatalog.agentUnscored).numerator == 0)
        #expect(try m(MetricCatalog.qaAccuracy, "授权范围内").numerator == 1 && m(MetricCatalog.qaAccuracy, "授权范围内").denominator == 1)
        #expect(result.notes[0].contains("补评 1 次（tiny Q1 mcp #2 correct）") && result.notes.contains("别的说明"))
        #expect(!result.notes.contains { $0.hasPrefix("外部 Agent 问答未完成评分") })
        // 已有的结论原样保留。
        let record = try BenchmarkFiles.decoder().decode(AgentQADetails.Record.self, from: Data(contentsOf: out.appendingPathComponent("details/tiny-agent-qa-trials.json")))
        #expect(record.trials.count { $0.judgment?.rationale == "kept" } == 7 && record.trials.count { $0.judgment?.rationale == "r" } == 1)
        // 不覆盖已有的目录。
        await #expect(throws: AgentQARescore.Failure.self) {
            _ = try await AgentQARescore.run(source, options: BenchOptions(repository: root, runDirectory: out), judgeOverride: { ContainsJudge() }, log: { _ in })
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
            try await run.sut.placeTopics(observationId: o.id, blocks: Dictionary(uniqueKeysWithValues: o.blocks.map { ($0.id, ["work"]) }), app: [], title: [])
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
        #expect(try m(MetricCatalog.agentAccuracy, "mcp·授权范围内").value == 1)
        #expect(try m(MetricCatalog.agentAccuracy, "oracle").value == 1)
        #expect(try m(MetricCatalog.agentGain).value == 1 && m(MetricCatalog.agentGain).n == 2)
        // 一道题作答两次：两个样本、一个抽样单位，区间按一道题算（很宽），不因为重复作答变窄。
        let accuracy = try m(MetricCatalog.agentAccuracy)
        #expect(accuracy.n == 2 && accuracy.clusters == 1 && accuracy.interval![0] < 0.25 && accuracy.interval![1] == 1)
        #expect(try m(MetricCatalog.agentGain).clusters == 1)
        #expect(try m(MetricCatalog.agentUnnecessaryCalls).status == .notMeasured)
        #expect(try m(MetricCatalog.agentResultSize).value! > 0)
        #expect(try m(MetricCatalog.agentContextGrowth).status == .notMeasured)
        #expect(try m(MetricCatalog.agentInputByKind, "mcp·未缓存").value == 1)
        // 漏斗：内置助手没有运行（未运行，不是丢失），外部 Agent 的两级各自统计。
        let funnel = FunnelTable.build(run, traces: ctx.traces(run))
        #expect(funnel.rows.map(\.stage).suffix(2) == [.externalRetrieval, .externalAnswer])
        #expect(funnel.rows.first { $0.stage == .answer }?.present == nil && funnel.rows.first { $0.stage == .externalAnswer }?.present == 1)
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
