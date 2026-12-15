import AmaiAgent
import AmaiCore
import AmaiPrivacy
import Foundation
import Testing
@testable import AmaiBenchmark

// 带模型的评价项经 Host 驱动：同一个小场景、同一个假引擎（不调用任何模型），分别用进程内驱动与 Host 驱动跑记忆生成、
// 问答与隐私分类，核对管线是通的、两边产出的东西一样（运行次数、步数、用量、工具调用的转录、写入、提示词与工具目录的摘要、
// 问答的回答与提示词、分类的结果）。
//
// 假引擎在两边是同一份脚本：Go 的 host/internal/testcontrol/benchscript.go（测试构建里由环境变量选中）与这里的 `BenchScript`。
// 作答模型与分类器同理（ScriptedAssistantModel / ScriptedClassifier）。它们走的都是真实的宿主、工具、写入校验与存储：
// 假的只有"决定下一步做什么"那一环。

/// 与 Go 的 BenchScript 逐字相同的脚本（见 host/internal/testcontrol/benchscript.go）。
enum BenchScript {
    static let usagePerRound = ChatUsage(inputTokens: 1200, outputTokens: 80)

    static func json(_ value: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func script(task: String) -> ScriptedExecutor.Script {
        let match = task.firstMatch(of: #/(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) 到 (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})/#)
        let from = match.map { String($0.output.1) }, to = match.map { String($0.output.2) }
        return { round, previous in
            switch round {
            case 0:
                guard let from, let to else { return .finish("任务里没有时间范围") }
                return .calls([.init("get_perception_overview", argumentsJSON: json(["from": from, "to": to]))])
            case 1:
                guard let from, let to, let ref = (previous.first?.text ?? "").firstMatch(of: #/b:\d+/#).map({ String($0.output) }) else {
                    return .finish("概览里没有可以引用的内容")
                }
                return .calls([
                    .init("search_observations", argumentsJSON: json(["keywords": "Orion"])),
                    .init("upsert_activity", argumentsJSON: json([
                        "start": from, "end": to, "title": "脚本化的活动", "summary": "脚本化的记忆生成写下的活动", "privacy_level": 1, "evidence": [ref],
                    ])),
                    .init("create_memory", argumentsJSON: json([
                        "category": "work", "section": "脚本", "text": "脚本化的记忆生成写下的一条记忆", "privacy_level": 1, "evidence": [ref],
                    ])),
                ])
            default:
                return .finish("完成")
            }
        }
    }

    /// 主体与 Claude Code 相同（claude-code，云端，不支持图像结果）。
    struct Executor: AgentExecutor {
        let identifier = "scripted"
        let modelIdentifier = "scripted"
        let principalName = "claude-code"
        var capabilities: AgentCapabilities { AgentCapabilities(supportsImageToolResults: false, runsOnDevice: false, sendsDataOffDevice: true) }

        func run(_ request: AgentRunRequest, onEvent: AgentEventHandler?) async -> AgentResult {
            await ScriptedExecutor(
                principalName: principalName, sendsDataOffDevice: true, supportsImageToolResults: false, usagePerRound: usagePerRound,
                script: script(task: request.task)
            ).run(request, onEvent: onEvent)
        }
    }
}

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

/// 与 Go 的 ScriptedClassifier 相同：内容块 L1、应用 L0、窗口标题 L1。
struct ScriptedClassifier: PrivacyClassifying {
    let identifier = "test:scripted-classifier"

    func classify(_ batch: PrivacyClassificationBatch) async throws -> PrivacyClassificationResult {
        var levels: [PrivacyTarget: PrivacyLevel] = [:]
        for target in batch.targets {
            if case .app = target { levels[target] = PrivacyLevel(rawValue: 0)! } else { levels[target] = PrivacyLevel(rawValue: 1)! }
        }
        return PrivacyClassificationResult(levels: levels)
    }
}

@Suite("Host driver with model items (scripted models)", .serialized, .enabled(if: HostTestSupport.goAvailable, "needs go to build amai-host"))
struct HostModelItemsTests {
    /// 测试构建里的替身：记忆生成、作答、分类都不调用模型。
    static let fakes = [
        "AMAI_HOST_TEST_GENERATION_ENGINE": "scripted", "AMAI_HOST_TEST_ASSISTANT_MODEL": "scripted", "AMAI_HOST_TEST_CLASSIFIER": "scripted",
    ]

    static func hostDriver() throws -> HostDriver {
        var driver = HostDriver(binary: try HostTestSupport.build(tags: ["amai_testcontrol"]))
        driver.environment = fakes
        return driver
    }

    static func inProcessDriver() -> InProcessDriver {
        var driver = InProcessDriver()
        driver.executorOverride = { BenchScript.Executor() }
        driver.chatOverride = { ScriptedAnswerModel() }
        driver.classifierOverride = { ScriptedClassifier() }
        return driver
    }

    /// 小场景按构造入库 → 记忆生成（假引擎，按评测的游标）→ 问答（假作答、固定的 Judge）。
    /// 读后分类关掉：进程内驱动在替身执行器下不开启它（没有可用的分类器），两边保持一致；它在 Host 一侧由 Go 的测试覆盖。
    static func run(_ driver: any SUTDriver) async throws -> ScenarioRun {
        let work = HostTestSupport.temporary("model-items")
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

    @Test("memory generation and QA run through the Host the same way as in process")
    func generationAndQA() async throws {
        let host = try await Self.run(try Self.hostDriver())
        let local = try await Self.run(Self.inProcessDriver())
        defer {
            try? FileManager.default.removeItem(at: host.directory.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: local.directory.deletingLastPathComponent())
        }

        // 运行记录：次数、模式、状态、步数、工具调用、用量、写入，逐次相同。
        let h = try #require(host.generation), l = try #require(local.generation)
        #expect(!l.runs.isEmpty && h.runs.count == l.runs.count)
        for (hr, lr) in zip(h.runs, l.runs) {
            #expect(hr.mode == lr.mode && hr.status == lr.status && hr.status == "completed", "\(hr.mode) \(hr.status) \(hr.error ?? "")")
            #expect(hr.steps == lr.steps && hr.toolCalls == lr.toolCalls && hr.invalidToolCalls == lr.invalidToolCalls)
            #expect(hr.inputTokens == lr.inputTokens && hr.outputTokens == lr.outputTokens && hr.cachedInputTokens == lr.cachedInputTokens)
            #expect(hr.writesAccepted == lr.writesAccepted && hr.writesRejected == lr.writesRejected && hr.rejectReasons == lr.rejectReasons)
            #expect(hr.inputTokens == hr.steps * BenchScript.usagePerRound.inputTokens)
        }

        // 工具调用的转录：同样的调用序列，同样的运行序号与结局；读到的概览原文（标识抹掉之后）相同。
        #expect(!l.toolCalls.isEmpty && h.toolCalls.count == l.toolCalls.count)
        for (hc, lc) in zip(h.toolCalls, l.toolCalls) {
            #expect(hc.run == lc.run && hc.tool == lc.tool && hc.isError == lc.isError)
            #expect(Set(hc.arguments.keys) == Set(lc.arguments.keys))
            for key in ["from", "to", "keywords"] where lc.arguments[key] != nil { #expect(hc.arguments[key] == lc.arguments[key]) }
            if lc.tool == "get_perception_overview" { #expect(Self.scrubbed(hc.text) == Self.scrubbed(lc.text)) }
        }

        // 派生数据：同样多的活动与记忆。
        #expect(h.activities.count == l.activities.count && !l.activities.isEmpty)
        #expect(h.memories.count == l.memories.count && !l.memories.isEmpty)

        // 问答：同样的回答；提示词里的记忆块（标识抹掉之后）相同，召回的证据相同，来源条数相同。
        let hq = try #require(host.qa), lq = try #require(local.qa)
        #expect(!lq.items.isEmpty && hq.items.count == lq.items.count)
        for (hi, li) in zip(hq.items, lq.items) {
            #expect(hi.withAmai?.answer == li.withAmai?.answer && (li.withAmai?.answer ?? "").hasPrefix("Scripted answer to:"))
            #expect(hi.without?.answer == li.without?.answer)
            #expect(hi.withAmai?.error == nil && hi.without?.error == nil)
            #expect(Self.scrubbed(hi.withAmai?.memoryShown ?? "") == Self.scrubbed(li.withAmai?.memoryShown ?? ""),
                    "\(hi.question.id)\nHOST<<\(hi.withAmai?.memoryShown ?? "")>>\nLOCAL<<\(li.withAmai?.memoryShown ?? "")>>")
            #expect(hi.withAmai?.recalledEvidence == li.withAmai?.recalledEvidence)
            #expect(hi.withAmai?.sources.count == li.withAmai?.sources.count)
            #expect(hi.withJudgment != nil && li.withJudgment != nil)
        }

        // 场景的题目问不到脚本写下的那条记忆（两边的记忆块都是空的）：另问一道问得到的，核对发给模型的用户消息原文。
        let probe = SUTAskRequest(
            withMemory: true, startsConversation: true, question: "脚本化的记忆生成写下了什么记忆？", now: ScenarioTimeline.range(local.scenario).end.addingTimeInterval(7200),
            language: "Chinese", timeZone: local.scenario.tz.identifier, model: .claude("scripted")
        )
        let hp = try await host.sut.ask(probe), lp = try await local.sut.ask(probe)
        #expect(hp.error == nil && lp.error == nil && hp.answer == lp.answer)
        #expect(lp.prompt.contains("脚本化的记忆生成写下的一条记忆") && Self.scrubbed(hp.prompt) == Self.scrubbed(lp.prompt), "HOST<<\(hp.prompt)>>\nLOCAL<<\(lp.prompt)>>")
        #expect(hp.sources == lp.sources && !lp.sources.isEmpty)

        // 用量的评价项（Model）两边都有数值且相同。
        func modelMeasurements(_ run: ScenarioRun) async throws -> [String: Double] {
            var options = BenchOptions(repository: HostTestSupport.repository, runDirectory: HostTestSupport.temporary("model-eval"))
            options.items = [.model]
            defer { options.cleanup() }
            let ctx = EvalContext(runs: [run], options: options)
            await Bench.evaluate(ctx, includeStress: false)
            return Dictionary(ctx.measurements.compactMap { m in m.value.map { ("\(m.metric)|\(m.variant ?? "")", $0) } }, uniquingKeysWith: { a, _ in a })
        }
        let hm = try await modelMeasurements(host), lm = try await modelMeasurements(local)
        for id in [MetricCatalog.totalInputTokens.id, MetricCatalog.totalOutputTokens.id, MetricCatalog.totalModelCalls.id] {
            let key = try #require(lm.keys.first { $0.hasPrefix(id + "|") }, "\(id) is measured in process")
            #expect(hm[key] == lm[key] && (lm[key] ?? 0) > 0, "\(key)")
        }
        #expect(Set(hm.keys) == Set(lm.keys))

        // 提示词与工具目录的摘要：增量与日终、中文与英文，两种驱动相同。
        let window = SUTGenerationWindow(mode: "incremental", start: Date(timeIntervalSince1970: 1_795_000_000), end: Date(timeIntervalSince1970: 1_795_001_200))
        var digests: [String: (String?, String?)] = [:]
        for mode in ["incremental", "day_close"] {
            for language in ["zh-Hans", "en"] {
                var w = window
                w.mode = mode
                let request = SUTGenerationRequest(window: w, now: w.end, engine: .claudeCode(model: "scripted"), language: language, timeZone: "Asia/Tokyo")
                let hr = await host.sut.runGeneration(request), lr = await local.sut.runGeneration(request)
                #expect(lr.promptDigest != nil && lr.toolsDigest != nil, "\(mode) \(language) in process")
                #expect(hr.promptDigest == lr.promptDigest && hr.toolsDigest == lr.toolsDigest, "\(mode) \(language)")
                digests["\(mode)|\(language)"] = (hr.promptDigest, hr.toolsDigest)
            }
        }
        // 系统提示只随语言变（模式在任务提示词里）：两种语言两个摘要。
        #expect(Set(digests.values.map { $0.0 ?? "" }).count == 2, "one system prompt per language")
        await host.sut.destroyStore()
    }

    @Test("the E11 drain gives the same levels and the same number of classifier calls on both drivers")
    func classification() async throws {
        let set = try PrivacyDatasets.load(
            PrivacyClassSet.self, from: HostTestSupport.repository.appendingPathComponent("eval/benchmark/datasets/\(PrivacyClassSet.file)")
        )
        let request = SUTClassificationDrainRequest(classifierModel: "sonnet")
        func run(_ driver: any SUTDriver) async throws -> (items: [String], calls: Int, identifier: String?) {
            let sut = try await driver.createStore(SUTStoreSpec(directory: nil, ingestOrigin: "e11"))
            let identifier = await sut.classifierIdentifier(request)
            // 第一段的窗口先入库，跑空一次，记下调用次数；然后走完整的 E11 驱动（它自己再入库与跑空）。
            let base = Date(timeIntervalSince1970: 1_790_000_000)
            for (index, window) in set.windows.prefix(5).enumerated() {
                _ = try await PrivacyClassRun.ingest(window, at: base.addingTimeInterval(Double(index) * 60), shift: 0, into: sut)
            }
            let calls = try await sut.drainClassificationQueue(request).classifierCalls
            let report = try await PrivacyClassRun.run(set, sut: sut, request: request)
            await sut.destroyStore()
            return (report.items.map { "\($0.kind)|\($0.window)|\($0.predicted.map(String.init) ?? "-")" }, calls, identifier)
        }
        let host = try await run(try Self.hostDriver())
        let local = try await run(Self.inProcessDriver())
        #expect(host.identifier == "test:scripted-classifier" && local.identifier == host.identifier)
        #expect(local.calls > 0 && host.calls == local.calls)
        #expect(!local.items.isEmpty && host.items == local.items)
    }
}
