import Foundation
import Testing
@testable import AmaiBenchmark

// 对外 MCP 首次读取的测量（docs/benchmark.md §7.12）：真实的 Hub、stdio 转发与存储，记忆生成与分类用不调用模型的替身。

@Suite("First and repeated MCP reads", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct MCPLatencyTests {
    @Test("every tool is measured on a fresh copy: the first read classifies, the repeated one does not, and the scenario's own store stays untouched")
    func scripted() async throws {
        let work = HubTestSupport.temporary("mcp-latency")
        defer { try? FileManager.default.removeItem(at: work) }
        var driver = try HubModelItemsTests.hubDriver()
        driver.environment["AMAI_HUB_TEST_MCP_CLASSIFIER"] = "scripted"
        var options = RunOptions()
        options.mode = "direct"
        options.engine = .claudeCode(model: "scripted")
        options.driver = driver
        options.mcpLatency = true
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: options, work: work)
        let artifacts = try #require(run.mcpLatency)
        #expect(artifacts.failures.isEmpty, "\(artifacts.failures)")
        #expect(Set(artifacts.samples.map(\.tool)) == Set(MCPLatencyRunner.tools))
        for s in artifacts.samples {
            #expect(!s.first.isError && !s.again.isError, "\(s.tool) \(s.arguments)")
            #expect(s.first.milliseconds > 0 && s.again.milliseconds > 0)
            #expect(s.again.modelCalls == 0 && s.again.events.isEmpty, "\(s.tool): the repeated read classified again")
            #expect(s.first.events.allSatisfy { $0.trigger == "downstream:\(s.tool)" })
            #expect((s.first.modelCalls > 0) == !s.first.events.isEmpty)
        }
        // 屏幕内容在记忆生成之后还没有判定类别：第一次读一定要分类。
        #expect(artifacts.samples.filter { $0.tool == "get_observation" }.allSatisfy { $0.first.modelCalls > 0 })
        #expect(artifacts.coverage.map(\.layer) == ["memory", "activity", "block", "title"])
        #expect(artifacts.coverage.allSatisfy { $0.total > 0 && $0.settled <= $0.total && $0.leveled <= $0.total })

        // 场景自己的库没有因为测量而多分类。
        let after = try await run.sut.onDemandClassification(after: 0, maxLevel: 1)
        #expect(after.coverage == artifacts.coverage)
        #expect(after.modelCalls == 0)
        await run.sut.destroyStore()

        let ctx = EvalContext(runs: [run], options: BenchOptions(repository: HubTestSupport.repository, runDirectory: work))
        MCPLatencyEvaluator.latency(ctx)
        MCPLatencyEvaluator.model(ctx)
        #expect(ctx.errors.isEmpty)
        for tool in MCPLatencyRunner.tools {
            for spec in [MetricCatalog.mcpFirstCall, MetricCatalog.mcpRepeatCall, MetricCatalog.mcpModelCalls] {
                #expect(ctx.measurements.contains { $0.metric == spec.id && $0.variant == tool && $0.status == .measured }, "\(spec.id) \(tool)")
            }
        }
        #expect(ctx.measurements.first { $0.metric == MetricCatalog.onDemandCompletion.id }?.value == 1)
    }

    @Test("numbers are aggregated per tool; a failed measurement makes the run incomplete; without a run every metric says why")
    func aggregation() {
        func cost(_ ms: Double, calls: Int = 0, requested: Int = 0, classified: Int = 0) -> MCPCallCost {
            let event = SUTClassificationEvent(id: 1, trigger: "downstream:get_memory", classifier: "c", contexts: 1, requested: requested, classified: classified,
                                               joined: 0, outcome: requested == classified ? "ok" : "partial", milliseconds: 1, inputTokens: 10, cachedInputTokens: 0, outputTokens: 1)
            return MCPCallCost(milliseconds: ms, isError: false, characters: 1, modelCalls: calls, events: requested > 0 ? [event] : [])
        }
        let artifacts = MCPLatencyArtifacts(
            engine: "e", grants: [], coverage: [SUTClassificationCoverage(layer: "block", total: 10, leveled: 6, withTopics: 2, settled: 4)],
            samples: [
                MCPReadSample(tool: "get_memory", arguments: "{}", first: cost(1000, calls: 3, requested: 10, classified: 10), again: cost(5)),
                MCPReadSample(tool: "get_memory", arguments: "{}", first: cost(3000, calls: 5, requested: 10, classified: 5), again: cost(7, calls: 1)),
                MCPReadSample(tool: "get_timeline", arguments: "{}", first: cost(20), again: cost(6)),
            ],
            failures: ["tiny get_evidence：timeout"]
        )
        let ctx = EvalContext(runs: [], options: BenchOptions(repository: HubTestSupport.repository, runDirectory: FileManager.default.temporaryDirectory))
        MCPLatencyEvaluator.add(ctx, artifacts: [artifacts], datasets: ["tiny"])
        func value(_ spec: MetricSpec, _ variant: String? = nil) -> Double? { ctx.measurements.first { $0.metric == spec.id && $0.variant == variant }?.value }
        #expect(value(MetricCatalog.mcpFirstCall) == 1000)
        #expect(value(MetricCatalog.mcpFirstCall, "get_memory") == 2000)
        #expect(value(MetricCatalog.mcpRepeatCall, "get_timeline") == 6)
        #expect(value(MetricCatalog.mcpModelCalls, "get_memory") == 4)
        #expect(abs((value(MetricCatalog.mcpModelCalls, "再次调用") ?? 0) - 1.0 / 3) < 1e-9)
        #expect(value(MetricCatalog.onDemandCompletion) == 0.75)
        #expect(value(MetricCatalog.classificationCoverage, "屏幕内容块") == 0.4)
        #expect(ctx.measurements.first { $0.metric == MetricCatalog.mcpFirstCall.id && $0.variant == "get_evidence" }?.status == .notMeasured)
        #expect(ctx.errors.count == 1)

        let none = EvalContext(runs: [], options: BenchOptions(repository: HubTestSupport.repository, runDirectory: FileManager.default.temporaryDirectory))
        MCPLatencyEvaluator.latency(none)
        MCPLatencyEvaluator.model(none)
        #expect(none.measurements.count == 5 && none.measurements.allSatisfy { $0.status == .notMeasured && $0.note != nil })
    }

    @Test("arguments are spread evenly over what is there")
    func spread() {
        #expect(MCPLatencyRunner.spread([1, 2], 3) == [1, 2])
        #expect(MCPLatencyRunner.spread(Array(0..<9), 3) == [1, 4, 7])
        #expect(MCPLatencyRunner.spread(Array(0..<10), 1) == [5])
    }
}
