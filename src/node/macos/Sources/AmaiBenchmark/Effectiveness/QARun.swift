import AmaiCore
import Foundation

// 问答这一段：场景跑完记忆生成之后，用**正式的助手管线**（Hub 上的助手，访问主体是 `assistant`，授权是新安装的默认值）
// 回答场景里的问题；再用同一个模型、同样的问题、不给任何 Amai 上下文答一遍，两者之差是"Amai 问答增益"。
// 评分是 `Scoring/` 里的 `QARunner` / `QAJudge`（qa-rubric-v1）。
//
// 助手是被测系统的一部分：每一轮经 `SystemUnderTest.ask`（带"现在"，返回发给模型的用户消息原文）。
// Judge 是评测自己的模型，不经被测系统。

public struct QAOptions: Sendable {
    public enum Model: Sendable, Equatable, Codable {
        /// 本机的 Claude Code（Claude 订阅）。内容发给 Anthropic：只用于合成数据。
        case claude(String)

        public var label: String {
            switch self {
            case .claude(let m): "claude-code:\(m)"
            }
        }
    }

    public var answer: Model
    public var judge: Model
    /// 测试用：代替 Judge 的模型（参数总是 true：作答在被测系统里）。
    public var chatOverride: (@Sendable (_ judge: Bool) -> any ChatModel)?

    public init(answer: Model, judge: Model) {
        self.answer = answer
        self.judge = judge
    }

    public var label: String { "作答 \(answer.label)，Judge \(judge.label)" }
}

public struct QAArtifacts: Sendable {
    public struct Item: Sendable {
        public var question: Scenario.Question
        /// 提供 Amai 上下文时的回答与判定。
        public var withAmai: QAAnswer?
        public var withJudgment: QAJudgment?
        /// 不提供任何 Amai 上下文时的回答与判定。
        public var without: QAAnswer?
        public var withoutJudgment: QAJudgment?
    }

    public var items: [Item]
    public var answerer: String
    public var judge: String
    /// 题目依据的每个事实：Amai 里有没有、助手这个访问主体读不读得到（作答之后读）。
    public var presence: [String: AgentFactPresence] = [:]
    public var notes: [String] = []
}

/// 内置助手问答的明细（`<场景>-qa-answers.json`）。只含合成数据。
struct QADetailRecord: Codable {
    struct Item: Codable {
        var question: String
        var withAmai: QAAnswer?
        var withJudgment: QAJudgment?
        var without: QAAnswer?
        var withoutJudgment: QAJudgment?
    }

    var items: [Item]
    var presence: [AgentFactPresence]

    init(_ qa: QAArtifacts) {
        items = qa.items.map { Item(question: $0.question.id, withAmai: $0.withAmai, withJudgment: $0.withJudgment, without: $0.without, withoutJudgment: $0.withoutJudgment) }
        presence = qa.presence.values.sorted { $0.fact < $1.fact }
    }
}

/// 作答的一方是被测系统：每一轮经 `SystemUnderTest.ask`。
struct SUTResponder: QAResponder {
    let sut: any SystemUnderTest
    let withMemory: Bool
    let now: Date
    let language: String
    let timeZone: String
    let model: QAOptions.Model

    func ask(_ question: String, startsConversation: Bool) async throws -> QATurn {
        let answer = try await sut.ask(SUTAskRequest(
            withMemory: withMemory, startsConversation: startsConversation, question: question, now: now, language: language, timeZone: timeZone, model: model
        ))
        var turn = QATurn()
        turn.answer = answer.answer
        turn.error = answer.error
        turn.sources = answer.sources.map { QATurn.Source(id: $0.id, file: $0.file, section: $0.section, date: $0.date) }
        turn.prompt = answer.prompt
        turn.prepareMs = answer.prepareMs
        turn.totalMs = answer.totalMs
        turn.preparationMs = answer.preparationMs
        turn.memoryMs = answer.memoryMs
        turn.firstTextMs = answer.firstTextMs
        return turn
    }
}

enum QARunnerV2 {
    static func judge(_ model: QAOptions.Model, work: URL) throws -> any ChatModel {
        switch model {
        case .claude(let name):
            guard let claude = ClaudeLocator.locate() else { throw GenerationEngine.EngineError.claudeNotFound }
            return ClaudeCodeJudge(executable: claude, model: name, workingDirectory: work.appendingPathComponent("judge-cwd", isDirectory: true))
        }
    }

    static func dataset(_ run: ScenarioRun, now: Date) -> QADataset { dataset(run.scenario, sightings: run.sightings, now: now) }

    static func dataset(_ scenario: Scenario, sightings: [FactSighting], now: Date) -> QADataset {
        // Judge 看到的证据：事实的陈述与它在屏幕上的原文。
        // 日期与时刻是它第一次出现的时候（2026-12-23 之前一律写场景的第一天：多天的场景里会误导 Judge）。
        let day = DateFormatter(), clock = DateFormatter()
        for f in [day, clock] { f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = scenario.tz }
        day.dateFormat = "yyyy-MM-dd"
        clock.dateFormat = "HH:mm"
        let evidence = scenario.facts.map { f in
            let first = sightings.filter { $0.fact == f.id }.map(\.start).min()
            return QAEvidence(
                id: f.id, kind: .userNote, category: .daily, file: "scenario:\(scenario.window(f.window)?.app ?? f.window)",
                date: first.map(day.string) ?? scenario.date, time: first.map(clock.string) ?? "",
                text: ([f.statement] + sightings.filter { $0.fact == f.id }.map(\.text)).joined(separator: "；")
            )
        }
        let items = (scenario.questions ?? []).map { q in
            QAItem(
                // 普通问题也有标准答案（不依赖记录），按可回答的题评；错误前提题用评分规则里已有的 falsePremise 一类，证据是能推翻前提的事实。
                id: q.id, conversation: q.id, turn: 1, type: q.answerable || q.isGeneral ? .fact : .unanswerable,
                subtype: q.isFalsePremise ? "falsePremise" : (q.unrecorded ? "notRecorded" : (q.isGeneral ? "general" : "scenario")),
                language: scenario.language ?? "zh", question: q.question, expectedAnswer: q.answer,
                keyPoints: q.match?.all.compactMap(\.first) ?? [], evidence: q.facts, context: [], absentTerms: [], maxOverlap: 0
            )
        }
        var egress = QAEgress()
        egress.generator = "hand-written (\(scenario.id))"
        return QADataset(createdAt: now, now: now, timeZone: scenario.timeZone, memoryDigest: scenario.digest, seed: 0,
                         evidence: evidence, items: items, egress: egress, unfilledSlots: 0)
    }

    static func run(_ run: ScenarioRun, options: QAOptions, work: URL, log: @Sendable (String) -> Void) async throws -> QAArtifacts {
        // 不需要个人上下文的普通问题只用来看外部 Agent 会不会多余地调用 MCP；内置助手每次都检索，不参与这一类。
        let questions = (run.scenario.questions ?? []).filter { !$0.isGeneral }
        guard !questions.isEmpty else { return QAArtifacts(items: [], answerer: options.answer.label, judge: options.judge.label) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let range = ScenarioTimeline.range(run.scenario)
        let now = range.end.addingTimeInterval(2 * 3600)
        var dataset = dataset(run, now: now)
        let asked = Set(questions.map(\.id))
        dataset.items.removeAll { !asked.contains($0.id) }
        let language = run.scenario.language == "en" ? "English" : "Chinese"

        // 助手的授权：新安装的默认值（综合、工作、目标、活动记录、屏幕历史开放到 L1）。
        // 检索的分区、索引与两个会话（提供 / 不提供 Amai 上下文，同一个作答模型）由被测系统在第一次提问时建好。
        let sut = run.sut
        try await sut.syncAssistantDefaultGrants()
        func responder(withMemory: Bool) -> SUTResponder {
            SUTResponder(sut: sut, withMemory: withMemory, now: now, language: language, timeZone: run.scenario.tz.identifier, model: options.answer)
        }
        var with: [String: QAAnswer] = [:], without: [String: QAAnswer] = [:]
        log("  问答：提供 Amai 上下文，\(questions.count) 道题")
        try await QARunner.run(dataset: dataset, responder: responder(withMemory: true), record: { with[$0.item] = $0 })
        log("  问答：不提供 Amai 上下文（同一个模型、同样的问题）")
        try await QARunner.run(dataset: dataset, responder: responder(withMemory: false), record: { without[$0.item] = $0 })

        log("  问答：Judge")
        let judge = QAJudge(model: try options.chatOverride?(true) ?? Self.judge(options.judge, work: work))
        var withJudgments: [String: QAJudgment] = [:], withoutJudgments: [String: QAJudgment] = [:]
        _ = await judge.judgeAll(dataset: dataset, answers: with) { withJudgments[$0.item] = $0 }
        _ = await judge.judgeAll(dataset: dataset, answers: without) { withoutJudgments[$0.item] = $0 }

        return QAArtifacts(
            items: questions.map { q in
                .init(question: q, withAmai: with[q.id], withJudgment: withJudgments[q.id], without: without[q.id], withoutJudgment: withoutJudgments[q.id])
            },
            answerer: options.answer.label, judge: options.judge.label,
            presence: try await AgentQARunner.presence(run, principal: .assistant, questions: questions),
            notes: ["助手的授权是新安装的默认值：综合、工作、目标、活动记录、屏幕历史开放到 L1；社交、健康、财务不开放。"]
        )
    }
}
