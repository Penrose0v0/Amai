import AmaiAssistant
import AmaiCloud
import AmaiCore
import AmaiInference
import AmaiMemory
import AmaiQAEval
import AmaiStore
import Foundation

// 问答这一段：场景跑完记忆生成之后，用**正式的助手管线**（`AssistantSession` + 主数据库来源 `DatabaseMemorySource`，
// 访问主体是 `assistant`，授权是新安装的默认值）回答场景里的问题；再用同一个模型、同样的问题、不给任何 Amai 上下文答一遍，
// 两者之差是"Amai 问答增益"。评分沿用 `AmaiQAEval` 的 `QARunner` / `QAJudge` / `QAReport`（qa-rubric-v1）。

public struct QAOptions: Sendable {
    public enum Model: Sendable, Equatable {
        /// 本机的 Claude Code（Claude 订阅）。内容发给 Anthropic：只用于合成数据。
        case claude(String)
        /// 本机 MLX 模型。占用 GPU。
        case mlx(String)

        public var label: String {
            switch self {
            case .claude(let m): "claude-code:\(m)"
            case .mlx(let tag): "mlx:\(tag)"
            }
        }
    }

    public var answer: Model
    public var judge: Model
    /// 测试用：代替作答与 Judge 的模型（参数是"是不是 Judge"）。与 `RunOptions.executorOverride` 同样的用途。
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
    public var notes: [String] = []
}

enum QARunnerV2 {
    static func chat(_ model: QAOptions.Model, work: URL, judge: Bool) throws -> any ChatModel {
        switch model {
        case .claude(let name):
            guard let claude = ClaudeLocator.locate() else { throw GenerationEngine.EngineError.claudeNotFound }
            return ClaudeCodeClient(executable: claude, model: name, workingDirectory: work.appendingPathComponent(judge ? "judge-cwd" : "answer-cwd", isDirectory: true))
        case .mlx(let tag):
            guard LocalInferenceBackend.isInstalled(tag: tag) else { throw GenerationEngine.EngineError.modelNotInstalled(tag) }
            return judge ? MLXTextChatModel(modelTag: tag) : MLXChatModel(modelTag: tag)
        }
    }

    static func dataset(_ run: ScenarioRun, now: Date) -> QADataset {
        let scenario = run.scenario
        // Judge 看到的证据：事实的陈述与它在屏幕上的原文。
        let evidence = scenario.facts.map { f in
            QAEvidence(
                id: f.id, kind: .userNote, category: .daily, file: "scenario:\(scenario.window(f.window)?.app ?? f.window)", date: scenario.date, time: "",
                text: ([f.statement] + run.sightings.filter { $0.fact == f.id }.map(\.text)).joined(separator: "；")
            )
        }
        let items = (scenario.questions ?? []).map { q in
            QAItem(
                id: q.id, conversation: q.id, turn: 1, type: q.answerable ? .fact : .unanswerable, subtype: q.answerable ? "scenario" : "notRecorded",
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
        let questions = run.scenario.questions ?? []
        guard !questions.isEmpty else { return QAArtifacts(items: [], answerer: options.answer.label, judge: options.judge.label) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let range = ScenarioTimeline.range(run.scenario)
        let now = range.end.addingTimeInterval(2 * 3600)
        let dataset = dataset(run, now: now)
        let language = run.scenario.language == "en" ? "English" : "Chinese"

        // 助手的授权：新安装的默认值（综合、工作、目标、活动记录、屏幕历史开放到 L1）。
        let access = AssistantAccess.default
        try await run.database.syncAssistantGrants(access)
        var categories = Set(access.memoryCategories.compactMap(MemoryCategory.init(rawValue:)))
        if access.grantsActivity { categories.insert(.daily) }
        let indexRoot = work.appendingPathComponent("recall", isDirectory: true)
        try FileManager.default.createDirectory(at: indexRoot, withIntermediateDirectories: true)
        let index = MemoryIndex(root: indexRoot, database: try MemoryIndexDatabase(path: work.appendingPathComponent("recall.sqlite").path), timeZone: run.scenario.tz)
        let source = DatabaseMemorySource(
            database: run.database, principal: .assistant, categories: categories, index: index, embedder: nil, timeZone: run.scenario.tz
        )

        let model = try options.chatOverride?(false) ?? chat(options.answer, work: work, judge: false)
        var with: [String: QAAnswer] = [:], without: [String: QAAnswer] = [:]
        log("  问答：提供 Amai 上下文，\(questions.count) 道题")
        let session = AssistantSession(model: model, memorySource: source, live: nil, builder: ContextBuilder(language: language), clock: QAFixedClock(date: now))
        try await QARunner(dataset: dataset, session: session).run(record: { with[$0.item] = $0 })
        log("  问答：不提供 Amai 上下文（同一个模型、同样的问题）")
        let bare = AssistantSession(model: model, memorySource: nil, live: nil, builder: ContextBuilder(language: language), clock: QAFixedClock(date: now))
        try await QARunner(dataset: dataset, session: bare).run(record: { without[$0.item] = $0 })
        if case .mlx(let tag) = options.answer { await MLXModelProvider(modelTag: tag).unload(reason: "benchmark qa answering finished") }

        log("  问答：Judge")
        let judge = QAJudge(model: try options.chatOverride?(true) ?? chat(options.judge, work: work, judge: true))
        var withJudgments: [String: QAJudgment] = [:], withoutJudgments: [String: QAJudgment] = [:]
        _ = await judge.judgeAll(dataset: dataset, answers: with) { withJudgments[$0.item] = $0 }
        _ = await judge.judgeAll(dataset: dataset, answers: without) { withoutJudgments[$0.item] = $0 }
        if case .mlx(let tag) = options.judge { await MLXModelProvider(modelTag: tag).unload(reason: "benchmark qa judging finished") }

        return QAArtifacts(
            items: questions.map { q in
                .init(question: q, withAmai: with[q.id], withJudgment: withJudgments[q.id], without: without[q.id], withoutJudgment: withoutJudgments[q.id])
            },
            answerer: options.answer.label, judge: options.judge.label,
            notes: ["助手的授权是新安装的默认值：综合、工作、目标、活动记录、屏幕历史开放到 L1；社交、健康、财务不开放。"]
        )
    }
}
