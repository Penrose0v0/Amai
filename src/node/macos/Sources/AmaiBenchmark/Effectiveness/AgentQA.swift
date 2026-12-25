import AmaiCore
import Foundation

// 外部 Agent 问答（Effectiveness · Agent QA，docs/benchmark.md §7.8）：真实的 Claude Code CLI 经**正式的对外 MCP**
//（`amai-hub mcp` stdio 转发 → Hub 的 Streamable HTTP 端点，令牌决定访问主体 external:mcp:<客户端>）回答场景里的问题。
//
// 三组，除下面一项之外完全相同（模型、推理强度、内置工具、系统提示、提问时刻、问题原文）：
//   - baseline：不接入 Amai；
//   - mcp：接入 Amai 的对外 MCP，自己决定调不调用、怎么检索；问题原文就是用户的话，不提示它使用 Amai；
//   - oracle：不接入 Amai，问题前面附上回答它需要的原始屏幕记录（不附标准答案）。
// 每一次作答都是一个新的 `claude -p` 进程：不保存会话、空的工作目录、不读用户与项目的设置（没有 CLAUDE.md、插件、用户的 MCP）、
// 关掉 Claude Code 自己的 auto-memory，与它自己的历史记忆隔离。评分沿用 QA 的 `QAJudge`（qa-rubric-v1）。

public struct AgentQAOptions: Sendable {
    public enum Group: String, Codable, Sendable, CaseIterable {
        case baseline, mcp, oracle

        public var title: String {
            switch self {
            case .baseline: "Baseline（不接入 Amai）"
            case .mcp: "MCP（接入 Amai）"
            case .oracle: "Oracle（直接给证据）"
            }
        }
    }

    /// Claude Code 的模型（别名或完整名）。三组相同。
    public var model: String
    /// `--effort`；nil 时用 CLI 的缺省值（结果里记下）。
    public var effort: String?
    public var judge: QAOptions.Model
    /// 每道题每组作答几次（每次都是新进程）。
    public var samples = 1
    /// 同时运行的 `claude -p` 进程数（作答与 Judge 各自的上限）。
    public var concurrency = 3
    public var groups: [Group] = Group.allCases
    /// 单次作答的时限。
    public var timeout: TimeInterval = 600
    /// 单次作答的费用上限（`--max-budget-usd`，防止失控的循环）。
    public var budgetUSD = 1.0
    /// 测试用：代替 Judge 的模型。
    public var judgeOverride: (@Sendable () -> any ChatModel)?
    /// 测试用：代替 `claude` 可执行文件。
    public var executable: URL?

    public init(model: String, judge: QAOptions.Model) {
        self.model = model
        self.judge = judge
    }

    public var label: String {
        "作答 claude-code:\(model)\(effort.map { "（effort \($0)）" } ?? "")，Judge \(judge.label)，每题每组 \(samples) 次"
    }
}

/// 一次工具调用：Agent 发出的参数与它看到的结果原文。
public struct AgentToolStep: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    /// 参数（JSON 文本）。
    public var input: String
    /// 工具返回给模型的正文（各文本块拼接）。
    public var result: String
    public var isError: Bool

    public var isAmaiMCP: Bool { name.hasPrefix(AgentQARunner.mcpToolPrefix) }
    /// 去掉前缀的 MCP 工具名（search_memory 等）；不是 Amai 的工具时为原名。
    public var shortName: String { isAmaiMCP ? String(name.dropFirst(AgentQARunner.mcpToolPrefix.count)) : name }
}

public struct AgentUsage: Codable, Sendable, Equatable {
    public var inputTokens = 0
    public var cacheCreationInputTokens = 0
    public var cacheReadInputTokens = 0
    public var outputTokens = 0
    public var costUSD: Double?
    public var turns = 0

    public var totalInputTokens: Int { inputTokens + cacheCreationInputTokens + cacheReadInputTokens }
}

/// 一轮 API 请求（stream-json 里同一个 message id 的 assistant 消息）的输入用量，以及模型在这一轮里发出的工具调用。
public struct AgentRound: Codable, Sendable, Equatable {
    public var id: String
    public var inputTokens = 0
    public var cacheCreationInputTokens = 0
    public var cacheReadInputTokens = 0
    public var amaiCalls = 0
    public var otherCalls = 0

    public var totalInputTokens: Int { inputTokens + cacheCreationInputTokens + cacheReadInputTokens }
}

/// 一次作答的完整记录。
public struct AgentTrial: Codable, Sendable {
    public var question: String
    public var group: AgentQAOptions.Group
    public var sample: Int
    public var prompt: String
    public var answer: String
    /// 作答没有完成时的原因（进程失败、超时、CLI 报错）。
    public var error: String?
    /// CLI 报告的实际模型与版本、会话里可用的工具与 MCP 服务器的状态。
    public var model: String?
    public var cliVersion: String?
    public var tools: [String] = []
    public var mcpServers: [String: String] = [:]
    public var steps: [AgentToolStep] = []
    public var usage = AgentUsage()
    /// 各轮 API 请求（`usage.turns` 是 CLI 自己的计数，不等于请求轮数）。
    public var rounds: [AgentRound] = []
    public var durationMs: Double?
    public var apiDurationMs: Double?
    public var permissionDenials = 0
    /// Judge 看到的"给助手看过的内容"：MCP 组是 Amai 工具返回的正文（展开、去重），Oracle 组是附上的证据，Baseline 为空。
    public var contextShown = ""
    /// 题目依据的每个事实是否出现在 Amai 工具的结果里（只有 MCP 组）。
    public var evidenceObtained: [String: Bool] = [:]
    public var judgment: QAJudgment?

    public var mcpSteps: [AgentToolStep] { steps.filter(\.isAmaiMCP) }
    public var completed: Bool { error == nil }

    /// Amai 工具返回给模型的正文大小。
    public var mcpResultCharacters: Int { mcpSteps.reduce(0) { $0 + $1.result.count } }
    public var mcpResultBytes: Int { mcpSteps.reduce(0) { $0 + $1.result.utf8.count } }

    /// Amai 的工具往返让上下文增长了多少 token：每个只调用了 Amai 工具的轮次，下一轮请求的输入减去这一轮的输入。
    /// 由 API 报告的用量相减得到，不是按字符估算；它包含模型自己发出的工具调用（与保留的思考），所以是返回内容 token 的**上界**。
    /// 有哪一轮同时调用了别的工具时分不开，记为 nil；没有调用 Amai 时是 0。
    public var mcpContextTokens: Int? {
        guard !mcpSteps.isEmpty else { return 0 }
        var sum = 0
        for (i, round) in rounds.enumerated() where round.amaiCalls > 0 {
            guard round.otherCalls == 0, i + 1 < rounds.count else { return nil }
            let growth = rounds[i + 1].totalInputTokens - round.totalInputTokens
            guard growth >= 0 else { return nil }
            sum += growth
        }
        return rounds.contains { $0.amaiCalls > 0 } ? sum : nil
    }
}

/// 参考检索：作答之后，以同一个客户端经同一个对外 MCP，用题目自带的检索词调一次检索工具。区分"检索参数不当"与"检索不到"。
public struct AgentProbe: Codable, Sendable {
    public var question: String
    public var query: String
    public var steps: [AgentToolStep]
    public var evidenceObtained: [String: Bool]
}

/// 题目依据的事实在 Amai 里的状态（作答之后、Hub 关闭之前读）。
public struct AgentFactPresence: Codable, Sendable {
    public var fact: String
    /// 主数据库里有含它的感知数据，或有表达它的活动 / 长期记忆（用户本人的视角）。
    public var inAmai: Bool
    /// 以 MCP 客户端的访问主体读得到：感知数据的内容块、活动或长期记忆（授权与隐私等级之后）。
    public var deliverable: Bool
    /// 在哪些层里（observation / activity / memory），用户本人视角与客户端视角。
    public var layers: [String]
    public var deliverableLayers: [String]

    /// 一道题按这个访问主体的授权能不能答：依据的事实里，凡是 Amai 有的都至少有一层读得到。
    /// Amai 里根本没有的（例如没采集到）不算授权的问题，仍在范围内。缺数据时为 nil。
    static func withinGrants(_ q: Scenario.Question, _ presence: [String: AgentFactPresence]) -> Bool? {
        let states = q.facts.compactMap { presence[$0] }
        guard states.count == q.facts.count else { return nil }
        return states.allSatisfy { !$0.inAmai || $0.deliverable }
    }
}

public struct AgentQAArtifacts: Sendable {
    public var options: AgentQAOptions
    /// 提问的时刻（场景结束后两小时，与助手问答相同）与它的写法。
    public var now: Date
    public var nowText: String
    public var trials: [AgentTrial] = []
    public var probes: [String: AgentProbe] = [:]
    public var presence: [String: AgentFactPresence] = [:]
    /// MCP 客户端的授权（范围与等级上限）。
    public var grants: [SUTGrant] = []
    public var wallSeconds: Double = 0
    public var notes: [String] = []
}

public enum AgentQARunner {
    static let mcpServerName = "amai"
    static let mcpToolPrefix = "mcp__amai__"
    static let client = "bench-agent"
    /// Judge 看到的"Agent 看过的内容"的上限。QA 的 6000 字符按助手提示词的预算定；外部 Agent 几次检索的结果常超过它，截断之后
    /// Judge 会把有依据的说法判成"无依据"，所以放宽（2026-12-23 起；评分规则 qa-rubric-v1 的文字不变）。
    static let judgeMemoryLimit = 60_000

    /// MCP 客户端的授权：与助手的默认授权相同（综合、工作、目标、活动记录、屏幕历史开放到 L1），两种下游在同样的可见范围里比较。
    static let grants: [SUTGrant] = [
        SUTGrant(.memory("general"), maxLevel: 1), SUTGrant(.memory("work"), maxLevel: 1), SUTGrant(.memory("goals"), maxLevel: 1),
        SUTGrant(.activity, maxLevel: 1), SUTGrant(.observation, maxLevel: 1),
    ]

    /// 提问的时刻：场景结束后两小时（与 `QARunnerV2` 相同）。
    static func now(_ scenario: Scenario) -> Date { ScenarioTimeline.range(scenario).end.addingTimeInterval(2 * 3600) }

    static func nowText(_ now: Date, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "EEEE, yyyy-MM-dd HH:mm"
        let seconds = timeZone.secondsFromGMT(for: now)
        let offset = String(format: "UTC%@%02d:%02d", seconds >= 0 ? "+" : "-", abs(seconds) / 3600, abs(seconds) % 3600 / 60)
        return "\(f.string(from: now)) (time zone \(timeZone.identifier), \(offset))"
    }

    /// 三组相同的系统提示附加段：只有提问的时刻。不提 Amai、不提记忆。
    static func dateContext(_ text: String) -> String {
        "The current date and time for this session is \(text). Treat it as \"now\"; it takes precedence over any other current date mentioned above."
    }

    /// Oracle 的证据：题目依据的事实，加上被它们取代的旧值（知识更新题要自己按时间判断），每条是屏幕上的原文与出现的应用、窗口、时间。
    /// 聊天消息带上发送人：辅助功能树里就有（"某人说:…"），MCP 组读得到；不写的话 Oracle 分不清"我订好了"是谁说的。
    static func oracleRecords(_ run: ScenarioRun, question q: Scenario.Question) -> [String] {
        let scenario = run.scenario
        var facts = q.facts
        for update in scenario.updates ?? [] where q.facts.contains(update.new) && !facts.contains(update.old) { facts.insert(update.old, at: 0) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = scenario.tz
        f.dateFormat = "yyyy-MM-dd HH:mm"
        var lines: [String] = []
        var seen = Set<String>()
        for id in facts {
            let sightings = run.sightings.filter { $0.fact == id && $0.capturable }.sorted { $0.start < $1.start }
            for s in sightings where !seen.contains(s.window + "|" + s.text) {
                seen.insert(s.window + "|" + s.text)
                let window = scenario.window(s.window)
                let place = [window?.app, window?.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                let speaker = speaker(scenario, window: s.window, text: s.text).map { " · from \($0)" } ?? ""
                lines.append("- [\(place) · \(f.string(from: s.start))\(speaker)\(s.isDraft ? " · unsent draft" : "")] \(s.text)")
            }
        }
        return lines
    }

    /// 场景里这条消息的发送人（不是聊天消息时没有）。
    static func speaker(_ scenario: Scenario, window: String, text: String) -> String? {
        for event in scenario.events where event.window == window {
            if event.type == "send", event.text == text { return event.speaker }
            if let line = event.lines?.first(where: { $0.text == text }) { return line.speaker }
        }
        return nil
    }

    static func oraclePrompt(_ records: [String], question: String) -> String {
        let body = records.isEmpty ? "(no records related to this question were found)" : records.joined(separator: "\n")
        return "Records from my screen history that are relevant to my question (app · window · time seen):\n\(body)\n\nMy question: \(question)"
    }

    // MARK: 运行

    public static func run(_ run: ScenarioRun, options: AgentQAOptions, work: URL, log: @escaping @Sendable (String) -> Void) async throws -> AgentQAArtifacts {
        let started = Date()
        let questions = run.scenario.questions ?? []
        let now = now(run.scenario)
        let text = nowText(now, timeZone: run.scenario.tz)
        var artifacts = AgentQAArtifacts(options: options, now: now, nowText: text)
        guard !questions.isEmpty else { return artifacts }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        guard let claude = options.executable ?? ClaudeLocator.locate() else { throw GenerationEngine.EngineError.claudeNotFound }

        // MCP 组：打开对外 MCP、签发这个客户端的令牌、写下授权。另外两组的配置是空的。
        let empty = work.appendingPathComponent("mcp-none.json")
        try Data(#"{"mcpServers":{}}"#.utf8).write(to: empty)
        var amai: SUTExternalMCP?
        var amaiConfig = empty
        if options.groups.contains(.mcp) {
            let endpoint = try await run.sut.enableExternalMCP(client: client, grants: grants, tokenDirectory: work.appendingPathComponent("mcp-token", isDirectory: true))
            let config: [String: Any] = ["mcpServers": [mcpServerName: ["type": "stdio", "command": endpoint.executable.path, "args": endpoint.arguments]]]
            amaiConfig = work.appendingPathComponent("mcp-amai.json")
            try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]).write(to: amaiConfig)
            amai = endpoint
            artifacts.grants = grants
        }

        let agent = ClaudeCodeAgent(executable: claude, model: options.model, effort: options.effort, timeout: options.timeout, budgetUSD: options.budgetUSD,
                                    appendSystemPrompt: dateContext(text))
        struct Job: Sendable {
            var question: Scenario.Question
            var group: AgentQAOptions.Group
            var sample: Int
            var prompt: String
            var context: String
        }
        // 题目 × 样本 × 组，组交错排列：三组在相近的负载下运行。
        var jobs: [Job] = []
        for sample in 1...max(1, options.samples) {
            for q in questions {
                for group in options.groups {
                    var prompt = q.question, context = ""
                    // 普通问题没有可附的记录：Oracle 组的输入与 Baseline 相同。
                    if group == .oracle, !q.isGeneral {
                        let records = oracleRecords(run, question: q)
                        prompt = oraclePrompt(records, question: q.question)
                        context = records.isEmpty ? "(the assistant was told that no related records were found)" : records.joined(separator: "\n")
                    }
                    jobs.append(Job(question: q, group: group, sample: sample, prompt: prompt, context: context))
                }
            }
        }
        log("  外部 Agent 问答：\(jobs.count) 次作答（\(questions.count) 题 × \(options.groups.count) 组 × \(max(1, options.samples)) 次），并发 \(options.concurrency)")
        let trialsRoot = work.appendingPathComponent("trials", isDirectory: true)
        let counter = Counter()
        let total = jobs.count, mcpConfig = amaiConfig
        var trials = await bounded(jobs, limit: options.concurrency) { job in
            let directory = trialsRoot.appendingPathComponent("\(job.question.id)-\(job.group.rawValue)-\(job.sample)-\(UUID().uuidString.prefix(8))", isDirectory: true)
            var trial = await agent.ask(job.prompt, mcpConfig: job.group == .mcp ? mcpConfig : empty, allowMCP: job.group == .mcp, workingDirectory: directory)
            trial.question = job.question.id
            trial.group = job.group
            trial.sample = job.sample
            trial.contextShown = job.group == .mcp ? AgentEvidence.shown(trial.mcpSteps) : job.context
            if job.group == .mcp { trial.evidenceObtained = AgentEvidence.obtained(run, question: job.question, steps: trial.mcpSteps) }
            let done = await counter.next()
            log("    [\(done)/\(total)] \(job.question.id) \(job.group.rawValue) #\(job.sample)：\(trial.error ?? "MCP 调用 \(trial.mcpSteps.count) 次，\(Int((trial.durationMs ?? 0) / 1000)) 秒")")
            return trial
        }

        // Judge：与 QA 同一份数据集构造与评分规则。
        log("  外部 Agent 问答：Judge（\(options.judge.label)）")
        let judge = QAJudge(model: try options.judgeOverride?() ?? QARunnerV2.judge(options.judge, work: work))
        _ = await score(&trials, dataset: QARunnerV2.dataset(run, now: now), judge: judge, concurrency: options.concurrency)
        artifacts.trials = trials

        // 作答之后（不影响作答）：参考检索与事实在 Amai 里的状态。
        if let amai {
            log("  外部 Agent 问答：参考检索与事实的可交付性")
            artifacts.probes = await probes(run, endpoint: amai, questions: questions)
            artifacts.presence = try await presence(run, principal: amai.principal, questions: questions)
        }
        artifacts.wallSeconds = Date().timeIntervalSince(started)
        artifacts.notes.append("外部 Agent 问答的提问时刻：\(text)（场景结束后两小时，与助手问答相同；经系统提示附加段告诉 Agent，三组相同；Hub 的对外 MCP 用同一时刻）。")
        return artifacts
    }

    /// 让 Judge 判定还没有结论的作答（已有结论的不动，作答失败的跳过）；返回这次判定的次数。
    /// 首次评分与补评（`AgentQARescore`）走同一条路：同样的提示词、同样的上限。
    static func score(_ trials: inout [AgentTrial], dataset: QADataset, judge: QAJudge, concurrency: Int) async -> Int {
        let items = Dictionary(uniqueKeysWithValues: dataset.items.map { ($0.id, $0) })
        let pending = trials.indices.filter { trials[$0].completed && trials[$0].judgment?.verdict == nil && items[trials[$0].question] != nil }
        let judgments = await bounded(pending.map { ($0, trials[$0]) }, limit: concurrency) { index, trial -> (Int, QAJudgment) in
            let item = items[trial.question]!
            return (index, await judge.judge(item: item, evidence: dataset.evidence(item.evidence), context: dataset.evidence(item.context), previous: [],
                                             memoryShown: trial.contextShown, answer: trial.answer, memoryLimit: judgeMemoryLimit))
        }
        for (index, judgment) in judgments { trials[index].judgment = judgment }
        return pending.count
    }

    /// 一次至多 `limit` 个并发；结果按输入的顺序返回。
    static func bounded<Input: Sendable, Output: Sendable>(_ inputs: [Input], limit: Int, _ body: @escaping @Sendable (Input) async -> Output) async -> [Output] {
        await withTaskGroup(of: (Int, Output).self) { group in
            var results = [Output?](repeating: nil, count: inputs.count)
            var next = 0
            for _ in 0..<min(max(1, limit), inputs.count) {
                let i = next, input = inputs[i]
                group.addTask { (i, await body(input)) }
                next += 1
            }
            while let (i, output) = await group.next() {
                results[i] = output
                if next < inputs.count {
                    let j = next, input = inputs[j]
                    group.addTask { (j, await body(input)) }
                    next += 1
                }
            }
            return results.map { $0! }
        }
    }

    actor Counter {
        var n = 0
        func next() -> Int { n += 1; return n }
    }

    /// 参考检索：每道有依据事实的题用它的检索词调 `search_memory` 与 `search_observations`（同一个客户端，同一个对外 MCP）。
    static func probes(_ run: ScenarioRun, endpoint: SUTExternalMCP, questions: [Scenario.Question]) async -> [String: AgentProbe] {
        var out: [String: AgentProbe] = [:]
        let session: StdioMCPSession
        do { session = try StdioMCPSession(endpoint) } catch { return [:] }
        defer { session.stop() }
        do { try session.initialize() } catch { return [:] }
        var id = 10
        for q in questions where !q.facts.isEmpty {
            guard let query = q.query else { continue }
            var steps: [AgentToolStep] = []
            for (tool, arguments) in [("search_memory", ["query": query]), ("search_observations", ["query": query])] {
                id += 1
                let input = String(decoding: (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
                do {
                    let (text, isError) = try session.callTool(id: id, name: tool, arguments: arguments)
                    steps.append(AgentToolStep(id: "probe-\(id)", name: mcpToolPrefix + tool, input: input, result: text, isError: isError))
                } catch {
                    steps.append(AgentToolStep(id: "probe-\(id)", name: mcpToolPrefix + tool, input: input, result: "\(error)", isError: true))
                }
            }
            out[q.id] = AgentProbe(question: q.id, query: query, steps: steps, evidenceObtained: AgentEvidence.obtained(run, question: q, steps: steps))
        }
        return out
    }

    /// 每个被问到的事实：Amai 里有没有（用户本人），这个客户端读不读得到（它的访问主体）。
    static func presence(_ run: ScenarioRun, principal: SUTPrincipal, questions: [Scenario.Question]) async throws -> [String: AgentFactPresence] {
        let sut = run.sut
        // 产品在客户端来读时才定级、判定类别；没被问到的内容此时还没有判定。先为这个主体判完，再看它读不读得到。
        let askedFacts = Set(questions.flatMap(\.facts)).compactMap { run.scenario.fact($0) }
        let asked = run.observations.values.filter { o in
            askedFacts.contains { fact in
                Evidence.mentions(fact, sources: Array(Set(run.sightings.filter { $0.fact == fact.id }.map(\.text))), in: o.allText)
            }
        }
        try await sut.classify(for: principal, observationIds: asked.map(\.id).sorted())
        var activityQuery = SUTActivityQuery()
        activityQuery.limit = 2000
        var memoryQuery = SUTMemoryQuery()
        memoryQuery.limit = 500
        let ownerActivities = try await sut.searchActivities(activityQuery, as: .owner)
        let ownerMemories = try await sut.searchMemories(memoryQuery, as: .owner)
        let clientActivities = try await sut.searchActivities(activityQuery, as: principal)
        let clientMemories = try await sut.searchMemories(memoryQuery, as: principal)
        var clientObservationText: [String: String] = [:]
        var out: [String: AgentFactPresence] = [:]
        let factIds = Set(questions.flatMap(\.facts))
        for id in factIds.sorted() {
            guard let fact = run.scenario.fact(id) else { continue }
            let sources = Array(Set(run.sightings.filter { $0.fact == id }.map(\.text)))
            func mentions(_ text: String) -> Bool { Evidence.mentions(fact, sources: sources, in: text) }
            var layers: [String] = [], deliverable: [String] = []
            let stored = run.observations.values.filter { mentions($0.allText) }
            if !stored.isEmpty { layers.append("observation") }
            for o in stored {
                if clientObservationText[o.id] == nil {
                    let detail = try await sut.observation(id: o.id, as: principal)
                    clientObservationText[o.id] = ((detail?.blocks ?? []) + (detail?.axBlocks ?? [])).map(\.text).joined(separator: "\n")
                }
                if mentions(clientObservationText[o.id] ?? "") { deliverable.append("observation"); break }
            }
            if ownerActivities.contains(where: { mentions($0.title + "\n" + $0.summary) }) { layers.append("activity") }
            if clientActivities.contains(where: { mentions($0.title + "\n" + $0.summary) }) { deliverable.append("activity") }
            if ownerMemories.contains(where: { $0.status == .active && mentions($0.text) }) { layers.append("memory") }
            if clientMemories.contains(where: { $0.status == .active && mentions($0.text) }) { deliverable.append("memory") }
            out[id] = AgentFactPresence(fact: id, inAmai: !layers.isEmpty, deliverable: !deliverable.isEmpty, layers: layers, deliverableLayers: deliverable)
        }
        return out
    }
}

// MARK: - 证据

enum AgentEvidence {
    /// 工具结果的可读形式：JSON 的每个字符串值各占一行（MCP 的结果是 JSON 文本），不是 JSON 时原样。
    static func flatten(_ text: String) -> [String] {
        guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return text.split(whereSeparator: \.isNewline).map(String.init)
        }
        var lines: [String] = []
        func walk(_ value: Any) {
            switch value {
            case let s as String: lines += s.split(whereSeparator: \.isNewline).map(String.init)
            case let a as [Any]: a.forEach(walk)
            case let d as [String: Any]: d.keys.sorted().forEach { walk(d[$0]!) }
            default: break
            }
        }
        walk(object)
        return lines
    }

    /// Judge 看到的"助手看过的内容"：成功的 Amai 工具结果展开成行、去掉重复（同一条记录常被几次检索返回）。
    static func shown(_ steps: [AgentToolStep]) -> String {
        var seen = Set<String>(), out: [String] = []
        for step in steps where !step.isError {
            for line in flatten(step.result) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
                seen.insert(trimmed)
                out.append(trimmed)
            }
        }
        return out.joined(separator: "\n")
    }

    /// 题目依据的每个事实是否出现在这些工具结果里（与信息漏斗同一个判定：要点匹配或来源行近似出现）。
    static func obtained(_ run: ScenarioRun, question q: Scenario.Question, steps: [AgentToolStep]) -> [String: Bool] {
        let text = steps.filter { !$0.isError }.flatMap { flatten($0.result) }.joined(separator: "\n")
        var out: [String: Bool] = [:]
        for id in q.facts {
            guard let fact = run.scenario.fact(id) else { continue }
            let sources = Array(Set(run.sightings.filter { $0.fact == id }.map(\.text)))
            out[id] = Evidence.mentions(fact, sources: sources, in: text)
        }
        return out
    }
}

// MARK: - Claude Code

/// 一次作答：`claude -p`，stream-json 输出。参数对三组相同，只有 MCP 配置与 `--allowedTools` 不同。
struct ClaudeCodeAgent: Sendable {
    let executable: URL
    let model: String
    let effort: String?
    let timeout: TimeInterval
    let budgetUSD: Double
    let appendSystemPrompt: String

    /// 三组都关掉的内置工具：能碰到这次作答之外的东西（本机其他 Claude 会话、定时任务、远程触发、推送、插件）。
    /// 问答用不到它们，但隔离不能靠"Agent 没有去用"（2026-12-23 起；第一次基线里没有关，轨迹里也没有用过）。
    static let disallowedTools = [
        "ListAgents", "SendMessage", "FetchInboxMessage", "SendToProject", "SendToProjectContext", "SendUserFile", "PushNotification",
        "CronCreate", "CronDelete", "CronList", "RemoteTrigger", "ScheduleWakeup", "SavePlugin", "Workflow",
    ]

    func arguments(mcpConfig: URL, allowMCP: Bool) -> [String] {
        var args = [
            "-p", "--output-format", "stream-json", "--verbose", "--model", model, "--no-session-persistence",
            // 不读用户与本地的设置（权限白名单、插件、钩子）；工作目录是空的，项目设置也没有。
            "--setting-sources", "project",
            // 只用这里给的 MCP：不带用户配置的任何 MCP（包括日常实例的 amai）。
            "--strict-mcp-config", "--mcp-config", mcpConfig.path,
            // 内置工具是 CLI 的缺省集（正常接入的样子）。非交互、没有人批准：需要批准的调用一律拒绝（--permission-prompts none），
            // 不读用户的权限白名单，文件与命令只能碰空的工作目录——读不到评测的数据集、Hub 的数据目录与用户的文件（2026-12-22 实测：
            // 工作目录之外的 Bash head/ls 与 Read 都被拒绝）。只留 ToolSearch 不行：模型会把 Bash 调用写成文字当回答。
            "--disable-slash-commands", "--permission-prompts", "none", "--disallowedTools", Self.disallowedTools.joined(separator: ","),
            "--append-system-prompt", appendSystemPrompt, "--max-budget-usd", String(budgetUSD),
        ]
        if let effort { args += ["--effort", effort] }
        if allowMCP { args += ["--allowedTools", "mcp__\(AgentQARunner.mcpServerName)"] }
        return args
    }

    func ask(_ prompt: String, mcpConfig: URL, allowMCP: Bool, workingDirectory: URL) async -> AgentTrial {
        var trial = AgentTrial(question: "", group: .baseline, sample: 0, prompt: prompt, answer: "")
        do {
            try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        } catch {
            trial.error = "建不了工作目录"
            return trial
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments(mcpConfig: mcpConfig, allowMCP: allowMCP)
        // 只保留基本变量：有 ANTHROPIC_API_KEY 时 `-p` 会改用 API 计费（与 ClaudeCodeJudge 相同）。
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] { environment[key] = ProcessInfo.processInfo.environment[key] }
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        environment["PATH"] = "\(executable.deletingLastPathComponent().path):/usr/bin:/bin:/usr/sbin:/sbin"
        // 关掉 Claude Code 自己的长期记忆（auto-memory）：每道题都不带它的历史，也不会去读、写它的记忆目录。
        environment["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"
        process.environment = environment
        process.currentDirectoryURL = workingDirectory
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let stdout = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }
        let started = Date()
        let exit = ProcessExit(process)
        do { try process.run() } catch {
            trial.error = "启动不了 claude：\(executable.path)"
            return trial
        }
        let timedOut = TimedOutFlag()
        let timer = Task {
            try await Task.sleep(for: .seconds(timeout))
            await timedOut.set()
            process.terminate()
        }
        defer { timer.cancel() }
        try? input.fileHandleForWriting.write(contentsOf: Data(prompt.utf8))
        try? input.fileHandleForWriting.close()
        let data = await stdout.value
        await exit.wait()
        let wall = Date().timeIntervalSince(started) * 1000
        AgentStream.parse(data, into: &trial)
        if trial.durationMs == nil { trial.durationMs = wall }
        if await timedOut.value { trial.error = "超时（\(Int(timeout)) 秒）" }
        else if trial.error == nil, process.terminationStatus != 0, trial.answer.isEmpty { trial.error = "claude 退出码 \(process.terminationStatus)，没有结果" }
        return trial
    }

    actor TimedOutFlag {
        var value = false
        func set() { value = true }
    }
}

/// Claude Code 的 stream-json（`--verbose`）：system/init、assistant（text、tool_use）、user（tool_result）、result。
enum AgentStream {
    static func parse(_ data: Data, into trial: inout AgentTrial) {
        var steps: [AgentToolStep] = []
        var rounds: [AgentRound] = []
        var index: [String: Int] = [:]
        var sawResult = false
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            switch object["type"] as? String {
            case "system" where object["subtype"] as? String == "init":
                trial.model = object["model"] as? String
                trial.cliVersion = object["claude_code_version"] as? String
                trial.tools = object["tools"] as? [String] ?? []
                for server in object["mcp_servers"] as? [[String: Any]] ?? [] {
                    if let name = server["name"] as? String { trial.mcpServers[name] = server["status"] as? String ?? "?" }
                }
            case "assistant":
                let message = object["message"] as? [String: Any]
                // 一轮请求的几个内容块分成几条 assistant 消息，id 与 usage 相同：按 id 合并。
                if let id = message?["id"] as? String, rounds.last?.id != id {
                    let usage = message?["usage"] as? [String: Any] ?? [:]
                    rounds.append(AgentRound(id: id, inputTokens: usage["input_tokens"] as? Int ?? 0, cacheCreationInputTokens: usage["cache_creation_input_tokens"] as? Int ?? 0,
                                             cacheReadInputTokens: usage["cache_read_input_tokens"] as? Int ?? 0))
                }
                for block in message?["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_use" {
                    if message?["id"] is String {
                        if (block["name"] as? String ?? "").hasPrefix(AgentQARunner.mcpToolPrefix) { rounds[rounds.count - 1].amaiCalls += 1 }
                        else { rounds[rounds.count - 1].otherCalls += 1 }
                    }
                    let id = block["id"] as? String ?? UUID().uuidString
                    let inputData = (try? JSONSerialization.data(withJSONObject: block["input"] ?? [String: Any](), options: [.sortedKeys])) ?? Data()
                    index[id] = steps.count
                    steps.append(AgentToolStep(id: id, name: block["name"] as? String ?? "?", input: String(decoding: inputData, as: UTF8.self), result: "", isError: false))
                }
            case "user":
                let message = object["message"] as? [String: Any]
                for block in message?["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_result" {
                    guard let id = block["tool_use_id"] as? String, let i = index[id] else { continue }
                    steps[i].result = text(of: block["content"])
                    steps[i].isError = block["is_error"] as? Bool ?? false
                }
            case "result":
                sawResult = true
                trial.answer = object["result"] as? String ?? ""
                if object["is_error"] as? Bool == true {
                    trial.error = "Claude Code 报错：\(object["subtype"] as? String ?? "")\(trial.answer.isEmpty ? "" : " \(trial.answer.prefix(160))")"
                }
                trial.durationMs = object["duration_ms"] as? Double
                trial.apiDurationMs = object["duration_api_ms"] as? Double
                trial.permissionDenials = (object["permission_denials"] as? [Any])?.count ?? 0
                trial.usage.costUSD = object["total_cost_usd"] as? Double
                trial.usage.turns = object["num_turns"] as? Int ?? 0
                if let usage = object["usage"] as? [String: Any] {
                    trial.usage.inputTokens = usage["input_tokens"] as? Int ?? 0
                    trial.usage.cacheCreationInputTokens = usage["cache_creation_input_tokens"] as? Int ?? 0
                    trial.usage.cacheReadInputTokens = usage["cache_read_input_tokens"] as? Int ?? 0
                    trial.usage.outputTokens = usage["output_tokens"] as? Int ?? 0
                }
            default:
                break
            }
        }
        trial.steps = steps
        trial.rounds = rounds
        if !sawResult, trial.error == nil { trial.error = "没有 result 消息" }
    }

    /// tool_result 的正文：字符串，或文本块的数组（其他类型的块记下类型）。
    static func text(of content: Any?) -> String {
        if let s = content as? String { return s }
        guard let blocks = content as? [[String: Any]] else { return "" }
        return blocks.map { block in
            if let t = block["text"] as? String { return t }
            if let name = block["tool_name"] as? String { return "[\(block["type"] as? String ?? "block"): \(name)]" }
            return "[\(block["type"] as? String ?? "block")]"
        }.joined(separator: "\n")
    }
}

// MARK: - stdio MCP（参考检索用）

/// 产品给外部客户端的 stdio 入口（`amai-hub mcp …`）上的最小客户端：一行一条 JSON-RPC 消息。
final class StdioMCPSession: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()

    init(_ endpoint: SUTExternalMCP) throws {
        process.executableURL = endpoint.executable
        process.arguments = endpoint.arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_") }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            self.lock.withLock { self.buffer.append(data) }
        }
        try process.run()
    }

    struct Failure: Error, CustomStringConvertible { var description: String }

    func initialize() throws {
        _ = try request(id: 1, "initialize", ["protocolVersion": "2025-11-25", "capabilities": [String: Any](), "clientInfo": ["name": "amai-bench", "version": "1"]])
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    func callTool(id: Int, name: String, arguments: [String: Any], timeout: TimeInterval = 120) throws -> (text: String, isError: Bool) {
        let response = try request(id: id, "tools/call", ["name": name, "arguments": arguments], timeout: timeout)
        if let error = response["error"] { throw Failure(description: "JSON-RPC error: \(error)") }
        let result = response["result"] as? [String: Any] ?? [:]
        let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        return (text, result["isError"] as? Bool ?? false)
    }

    private func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        input.fileHandleForWriting.write(data)
    }

    private func request(id: Int, _ method: String, _ params: [String: Any], timeout: TimeInterval = 120) throws -> [String: Any] {
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let line: Data? = lock.withLock {
                guard let newline = buffer.firstIndex(of: 0x0A) else { return nil }
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            guard let line else {
                Thread.sleep(forTimeInterval: 0.002) // 再次调用只有几毫秒，轮询间隔要比它小
                continue
            }
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if (object["id"] as? Int) == id { return object }
        }
        throw Failure(description: "\(method)：\(Int(timeout)) 秒内没有响应")
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate() }
        output.fileHandleForReading.readabilityHandler = nil
    }
}

// MARK: - 明细

/// 每道题、每组、每次作答的轨迹（工具、参数、返回原文）与最终回答，供失败归因的人工复核。只含合成数据。
enum AgentQADetails {
    struct Record: Codable {
        var scenario: String
        var now: String
        var grants: [SUTGrant]
        var trials: [AgentTrial]
        var probes: [AgentProbe]
        var presence: [AgentFactPresence]
    }

    static func write(_ run: ScenarioRun, _ a: AgentQAArtifacts, options: BenchOptions) -> [String] {
        write(run.scenario, id: run.datasetId, a, options: options)
    }

    static func write(_ scenario: Scenario, id: String, _ a: AgentQAArtifacts, options: BenchOptions) -> [String] {
        options.writeDetail("\(id)-agent-qa-trials.json", Record(
            scenario: id, now: a.nowText, grants: a.grants, trials: a.trials, probes: a.probes.values.sorted { $0.question < $1.question },
            presence: a.presence.values.sorted { $0.fact < $1.fact }
        ))
        var lines = ["# \(id) · 外部 Agent 经 MCP 问答（\(a.options.label)）", "", "提问时刻：\(a.nowText)", ""]
        let byQuestion = Dictionary(grouping: a.trials, by: \.question)
        for q in scenario.questions ?? [] {
            lines += ["## \(q.id) \(q.question)", "", "- 期望：\(q.answer)（依据 \(q.facts.isEmpty ? "无" : q.facts.joined(separator: "、"))）"]
            for fact in q.facts {
                if let p = a.presence[fact] {
                    lines.append("- \(fact) 在 Amai：\(p.layers.isEmpty ? "无" : p.layers.joined(separator: "/"))；客户端可读：\(p.deliverableLayers.isEmpty ? "无" : p.deliverableLayers.joined(separator: "/"))")
                }
            }
            if let probe = a.probes[q.id] {
                lines.append("- 参考检索「\(probe.query)」：" + q.facts.map { "\($0) \(probe.evidenceObtained[$0] == true ? "取到" : "未取到")" }.joined(separator: "，"))
            }
            lines.append("")
            for trial in (byQuestion[q.id] ?? []).sorted(by: { ($0.group.rawValue, $0.sample) < ($1.group.rawValue, $1.sample) }) {
                let verdict = trial.judgment?.verdict?.rawValue ?? (trial.error.map { "错误：\($0)" } ?? "未评分")
                let usage = "\(trial.usage.totalInputTokens)/\(trial.usage.outputTokens) tok，\(String(format: "%.1f", (trial.durationMs ?? 0) / 1000)) s"
                lines.append("### \(trial.group.rawValue) #\(trial.sample)：**\(verdict)**\(trial.judgment?.abstained == true ? "（拒答）" : "")（\(usage)）")
                lines.append("")
                for step in trial.steps {
                    let shown = step.result.replacingOccurrences(of: "\n", with: " ")
                    lines.append("- `\(step.shortName)` \(step.input)\(step.isError ? " **出错**" : "") → \(shown.prefix(300))\(shown.count > 300 ? "…（\(shown.count) 字）" : "")")
                }
                if trial.group == .mcp, !q.facts.isEmpty {
                    lines.append("- 证据：" + q.facts.map { "\($0) \(trial.evidenceObtained[$0] == true ? "✓" : "✗")" }.joined(separator: " "))
                }
                lines.append("- 回答：\(trial.answer.replacingOccurrences(of: "\n", with: " "))")
                if let j = trial.judgment {
                    lines.append("- Judge：\(j.rationale)\(j.unsupportedClaims.isEmpty ? "" : "；无依据：\(j.unsupportedClaims.joined(separator: "｜"))")")
                }
                if trial.group == .mcp, trial.judgment?.verdict != nil, trial.judgment?.verdict != .correct {
                    let attribution = AgentAttributor.attribute(trial, question: q, presence: a.presence, probe: a.probes[q.id])
                    lines.append("- 归因：\(attribution.cause.title)（\(attribution.confirmed ? "可确认" : "推测")）\(attribution.detail)")
                }
                lines.append("")
            }
        }
        options.writeDetail("\(id)-agent-qa.md", text: lines.joined(separator: "\n"))
        return ["details/\(id)-agent-qa.md", "details/\(id)-agent-qa-trials.json"]
    }
}
