import AmaiCore
import Foundation
import Testing
@testable import AmaiBenchmark

// 带模型的评价项经 Hub 驱动：一个小场景、Hub 测试构建里的假引擎（不调用任何模型），跑记忆生成、问答与隐私分类，
// 核对管线是通的、产出的东西与冻结的参照值（`Fixtures/golden/host-model-items-*.json`）相同（运行次数、步数、用量、
// 工具调用的转录、写入、提示词与工具目录的摘要、问答的回答与提示词、分类的结果）。
//
// 参照值是删除进程内驱动之前，同一个场景经进程内驱动（同一份脚本的 Swift 版，`ScriptedExecutor`）取到的值；录制时核对过
// Hub 驱动与它逐项相同（原来的测试就是这两个驱动的对照）。
//
// 假引擎是 Go 的 src/hub/internal/testcontrol/benchscript.go（测试构建里由环境变量选中）；作答模型与分类器同理
// （ScriptedAssistantModel / ScriptedClassifier）。它们走的都是真实的宿主、工具、写入校验与存储：假的只有"决定下一步做什么"那一环。
//
// 改了 Go 的提示词或工具目录时，摘要按预期变化：审阅之后按 `Golden` 的说明从 Hub 一侧重录。

/// 与 Go 的 ScriptedAssistantModel 相同：三段文字，"Scripted "、"answer "、"to: <问题>"（问题是最后一条用户消息的最后一行）。
final class ScriptedAnswerModel: ChatModel, @unchecked Sendable {
    let identifier = "test:scripted-assistant"
    let sendsDataOffDevice = false
    let supportsImages = false
    let supportsTools = false

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let message = request.messages.last { $0.role == .user }?.text ?? ""
        let question = message.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last?.trimmingCharacters(in: .whitespaces) ?? ""
        return AsyncThrowingStream { continuation in
            for delta in ["Scripted ", "answer ", "to: \(question)"] { continuation.yield(.text(delta)) }
            continuation.yield(.finished(ChatUsage()))
            continuation.finish()
        }
    }
}

/// 固定判定的 Judge（评测自己的模型，不经被测系统）。
final class FixedJudge: ChatModel, @unchecked Sendable {
    let identifier = "fake:judge"
    let sendsDataOffDevice = false
    let supportsImages = false
    let supportsTools = false

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.text(#"{"verdict": "correct", "abstained": false, "unsupported_claims": [], "rationale": "r"}"#))
            continuation.yield(.finished(ChatUsage()))
            continuation.finish()
        }
    }
}

@Suite("Hub driver with model items (scripted models)", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct HubModelItemsTests {
    /// 测试构建里的替身：记忆生成、作答、分类都不调用模型。
    static let fakes = [
        "AMAI_HUB_TEST_GENERATION_ENGINE": "scripted", "AMAI_HUB_TEST_ASSISTANT_MODEL": "scripted", "AMAI_HUB_TEST_CLASSIFIER": "scripted",
    ]

    static func hubDriver() throws -> HubDriver {
        var driver = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        driver.environment = fakes
        return driver
    }

    /// 小场景按构造入库 → 记忆生成（假引擎，按评测的游标）→ 问答（假作答、固定的 Judge）。
    /// 读后分类关掉：进程内驱动在替身执行器下不开启它（没有可用的分类器），两边保持一致；它在 Hub 一侧由 Go 的测试覆盖。
    static func run(_ driver: any SUTDriver) async throws -> ScenarioRun {
        let work = HubTestSupport.temporary("model-items")
        var options = RunOptions()
        options.mode = "direct"
        options.engine = .claudeCode(model: "scripted")
        options.readClassification = false
        options.driver = driver
        var qa = QAOptions(answer: .claude("scripted"), judge: .claude("scripted"))
        qa.chatOverride = { judge in judge ? FixedJudge() as any ChatModel : ScriptedAnswerModel() }
        options.qa = qa
        return try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: options, work: work)
    }

    static func scrubbed(_ text: String) -> String {
        text.replacingOccurrences(of: #"\b[obm]-?:?[0-9A-Za-z-]{1,}"#, with: "#", options: .regularExpression)
    }

    /// 每一轮的用量（与 Go 的 BenchScript 相同）。
    static let inputTokensPerRound = 1200

    /// 一次运行里与驱动无关的产出（记忆生成、问答、用量、提示词摘要）。
    static func project(_ run: ScenarioRun, _ g: Golden) async throws {
        // 运行记录：次数、模式、状态、步数、工具调用、用量、写入，逐次。
        let generation = try #require(run.generation)
        #expect(!generation.runs.isEmpty)
        for r in generation.runs {
            #expect(r.status == "completed", "\(r.mode) \(r.status) \(r.error ?? "")")
            #expect(r.inputTokens == r.steps * Self.inputTokensPerRound)
        }
        g.check("generation runs", generation.runs.map { r -> [String: Any] in
            [
                "mode": r.mode, "status": r.status, "steps": r.steps, "toolCalls": r.toolCalls, "invalidToolCalls": r.invalidToolCalls,
                "inputTokens": r.inputTokens, "outputTokens": r.outputTokens, "cachedInputTokens": r.cachedInputTokens,
                "writesAccepted": r.writesAccepted, "writesRejected": r.writesRejected, "rejectReasons": r.rejectReasons,
            ]
        })

        // 工具调用的转录：调用序列、运行序号与结局；读到的概览原文（标识抹掉之后）。
        #expect(!generation.toolCalls.isEmpty)
        g.check("tool calls", generation.toolCalls.map { c -> [String: Any] in
            var out: [String: Any] = ["run": c.run, "tool": c.tool, "isError": c.isError, "argumentKeys": c.arguments.keys.sorted()]
            for key in ["from", "to", "keywords"] where c.arguments[key] != nil { out[key] = c.arguments[key] }
            if c.tool == "get_perception_overview" { out["text"] = Self.scrubbed(c.text) }
            return out
        })

        // 派生数据：活动与记忆的条数。
        #expect(!generation.activities.isEmpty && !generation.memories.isEmpty)
        g.check("derived counts", ["activities": generation.activities.count, "memories": generation.memories.count])

        // 问答：回答；提示词里的记忆块（标识抹掉之后）、召回的证据、来源条数。
        let qa = try #require(run.qa)
        #expect(!qa.items.isEmpty)
        for item in qa.items {
            #expect(item.withAmai?.answer.hasPrefix("Scripted answer to:") == true)
            #expect(item.withAmai?.error == nil && item.without?.error == nil)
            #expect(item.withJudgment != nil)
        }
        g.check("qa items", qa.items.map { i -> [String: Any] in
            [
                "question": i.question.id, "with": i.withAmai?.answer as Any, "without": i.without?.answer as Any,
                "memoryShown": Self.scrubbed(i.withAmai?.memoryShown ?? ""), "recalledEvidence": i.withAmai?.recalledEvidence as Any,
                "sources": i.withAmai?.sources.count as Any,
            ]
        })

        // 场景的题目问不到脚本写下的那条记忆（记忆块是空的）：另问一道问得到的，核对发给模型的用户消息原文。
        // 这次运行没有按需分类：脚本写下的那条活动没有判定过类别，助手的默认授权只有一部分类别，所以读不到它（ADR-0024 决定一）。
        let probe = SUTAskRequest(
            withMemory: true, startsConversation: true, question: "脚本化的记忆生成写下了什么记忆？", now: ScenarioTimeline.range(run.scenario).end.addingTimeInterval(7200),
            language: "Chinese", timeZone: run.scenario.tz.identifier, model: .claude("scripted")
        )
        let answer = try await run.sut.ask(probe)
        #expect(answer.error == nil && answer.prompt.contains("脚本化的记忆生成写下的一条记忆") && !answer.sources.isEmpty)
        g.check("probe", ["answer": answer.answer, "prompt": Self.scrubbed(answer.prompt), "sources": answer.sources] as [String: Any])

        // 用量的评价项（Model）有数值。
        var options = BenchOptions(repository: HubTestSupport.repository, runDirectory: HubTestSupport.temporary("model-eval"))
        options.items = [.model]
        defer { options.cleanup() }
        let ctx = EvalContext(runs: [run], options: options)
        await Bench.evaluate(ctx, includeStress: false)
        let measured = Dictionary(ctx.measurements.compactMap { m in m.value.map { ("\(m.metric)|\(m.variant ?? "")", $0) } }, uniquingKeysWith: { a, _ in a })
        g.check("model measurement keys", measured.keys.sorted())
        for id in [MetricCatalog.totalInputTokens.id, MetricCatalog.totalOutputTokens.id, MetricCatalog.totalModelCalls.id] {
            let key = try #require(measured.keys.first { $0.hasPrefix(id + "|") }, "\(id) is measured")
            #expect((measured[key] ?? 0) > 0, "\(key)")
            g.check("model measurement \(key)", measured[key])
        }

        // 提示词与工具目录的摘要：增量与日终、中文与英文。
        let window = SUTGenerationWindow(mode: "incremental", start: Date(timeIntervalSince1970: 1_795_000_000), end: Date(timeIntervalSince1970: 1_795_001_200))
        var systemPrompts: Set<String> = []
        for mode in ["incremental", "day_close"] {
            for language in ["zh-Hans", "en"] {
                var w = window
                w.mode = mode
                let request = SUTGenerationRequest(window: w, now: w.end, engine: .claudeCode(model: "scripted"), language: language, timeZone: "Asia/Tokyo")
                let record = await run.sut.runGeneration(request)
                #expect(record.promptDigest != nil && record.toolsDigest != nil, "\(mode) \(language)")
                g.check("digests \(mode) \(language)", ["prompt": record.promptDigest as Any, "tools": record.toolsDigest as Any])
                systemPrompts.insert(record.promptDigest ?? "")
            }
        }
        // 系统提示只随语言变（模式在任务提示词里）：两种语言两个摘要。
        #expect(systemPrompts.count == 2, "one system prompt per language")
    }

    @Test("memory generation and QA run through the Hub the same way as the in-process driver did")
    func generationAndQA() async throws {
        let hub = try await Self.run(try Self.hubDriver())
        defer { try? FileManager.default.removeItem(at: hub.directory.deletingLastPathComponent()) }
        let golden = try Golden("host-model-items")
        try await Self.project(hub, golden)
        try golden.finish()
        await hub.sut.destroyStore()
    }

    /// E11 的跑空：第一段的窗口先入库，跑空一次，记下调用次数；然后走完整的 E11 驱动（它自己再入库与跑空）。
    static func classification(_ driver: any SUTDriver, _ g: Golden) async throws {
        let set = try PrivacyDatasets.load(
            PrivacyClassSet.self, from: HubTestSupport.repository.appendingPathComponent("eval/benchmark/datasets/\(PrivacyClassSet.file)")
        )
        let request = SUTClassificationDrainRequest(classifierModel: "sonnet")
        let sut = try await driver.createStore(SUTStoreSpec(directory: nil, ingestOrigin: "e11"))
        let identifier = await sut.classifierIdentifier(request)
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        for (index, window) in set.windows.prefix(5).enumerated() {
            _ = try await PrivacyClassRun.ingest(window, at: base.addingTimeInterval(Double(index) * 60), shift: 0, into: sut)
        }
        let calls = try await sut.drainClassificationQueue(request).classifierCalls
        let report = try await PrivacyClassRun.run(set, sut: sut, request: request)
        await sut.destroyStore()
        let items = report.items.map { "\($0.kind)|\($0.window)|\($0.predicted.map(String.init) ?? "-")" }
        #expect(identifier == "test:scripted-classifier")
        #expect(calls > 0 && !items.isEmpty)
        g.check("classifier", identifier)
        g.check("classifier calls", calls)
        g.check("items", items)
    }

    @Test("the E11 drain gives the levels and the number of classifier calls the in-process driver gave")
    func classification() async throws {
        let golden = try Golden("host-model-items-classification")
        try await Self.classification(try Self.hubDriver(), golden)
        try golden.finish()
    }
}
