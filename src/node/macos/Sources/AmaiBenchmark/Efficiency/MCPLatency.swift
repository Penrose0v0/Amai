import Foundation

// 对外 MCP 首次读取的代价（Efficiency · Latency 与 Model，docs/benchmark.md §7.12）。
//
// 产品在外部客户端来读时才给内容定级、判定类别：第一次读要等记忆模型，之后的读取只是查库。这里对六个工具各取几组参数，
// 每一组都在**同一份数据库快照的新副本**上、另起一个 Hub 测量：
//   1. 首次调用：经正式的 stdio 转发（`amai-hub mcp`）调用一次，计客户端看到的耗时；
//   2. 再次调用：同一个会话里立刻用同样的参数再调一次。
// 每次调用前后读一次模型调用计数与分类事件。不在场景自己的库上测：那会先把内容分好，改变之后的问答评测；
// 也不在同一个副本上接着测下一组：前一组已经分好的内容会让后一组看起来更快。

/// 一次工具调用的耗时与它触发的分类。
public struct MCPCallCost: Codable, Sendable, Equatable {
    public var milliseconds: Double
    /// 工具返回了错误（例如这个客户端读不到这一条）。
    public var isError: Bool
    public var characters: Int
    public var modelCalls: Int
    public var events: [SUTClassificationEvent]
}

public struct MCPReadSample: Codable, Sendable, Equatable {
    public var tool: String
    /// 参数（JSON 文本）。
    public var arguments: String
    public var first: MCPCallCost
    public var again: MCPCallCost
}

public struct MCPLatencyArtifacts: Codable, Sendable {
    public var engine: String
    public var grants: [SUTGrant]
    /// 首次读取之前（快照里）各层的分类覆盖。
    public var coverage: [SUTClassificationCoverage] = []
    public var samples: [MCPReadSample] = []
    /// 没有测成的调用（Hub 起不来、超时）。
    public var failures: [String] = []
}

enum MCPLatencyRunner {
    static let tools = ["search_memory", "get_timeline", "get_memory", "get_evidence", "search_observations", "get_observation"]
    static let client = "bench-latency"
    /// 每个工具取几组参数。
    static let argumentsPerTool = 3
    /// 单次调用的时限。`get_evidence` 依次最多做四次判定，每次请求至多等 90 秒。
    static let callTimeout: TimeInterval = 400
    /// 授权与外部 Agent 问答、助手的默认值相同：只开放一部分类别，读之前既要定级也要判定类别。
    static var grants: [SUTGrant] { AgentQARunner.grants }
    static let maxLevel = 1

    struct Call: Sendable, Equatable {
        var tool: String
        var arguments: [String: String]

        var json: String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        }
    }

    /// 要测的调用：参数只由场景与数据库里的内容决定（用户本人的视角），没有内容可读的工具不出现。
    static func calls(_ run: ScenarioRun) async throws -> [Call] {
        var out: [Call] = []
        let limit = argumentsPerTool
        let searches = Array(run.searches.prefix(limit))
        out += searches.map { Call(tool: "search_memory", arguments: ["query": $0.query]) }
        out += searches.map { Call(tool: "search_observations", arguments: ["query": $0.query]) }

        let activities = try await ScenarioRunner.activities(run.sut)
        let days = Array(Set(activities.map(\.day))).sorted()
        out += spread(days, limit).map { Call(tool: "get_timeline", arguments: ["date": $0]) }

        let granted: [String] = grants.compactMap { if case .memory(let category) = $0.scope { category } else { nil } }
        let memories = try await ScenarioRunner.activeMemories(run.sut).filter { granted.contains($0.category) }
        out += granted.filter { c in memories.contains { $0.category == c } }.prefix(limit).map { Call(tool: "get_memory", arguments: ["category": $0]) }

        // 证据：两条活动、一条长期记忆（两种来源的判定步骤不同）。
        out += spread(activities.map(\.id), limit - 1).map { Call(tool: "get_evidence", arguments: ["kind": "activity", "id": $0]) }
        out += spread(memories.map(\.id), 1).map { Call(tool: "get_evidence", arguments: ["kind": "memory", "id": $0]) }

        // 单条感知数据：检索的第一条命中（客户端平时就是这样拿到标识的）；场景没有检索词时按时间取。
        var observations: [String] = []
        for hit in run.searches.compactMap(\.hits.first?.id) where !observations.contains(hit) { observations.append(hit) }
        if observations.isEmpty { observations = spread(run.observations.values.sorted { ($0.time, $0.id) < ($1.time, $1.id) }.map(\.id), limit) }
        out += observations.prefix(limit).map { Call(tool: "get_observation", arguments: ["id": $0]) }
        return out
    }

    /// 从一个有序的列表里均匀取至多 n 个。
    static func spread<T>(_ items: [T], _ n: Int) -> [T] {
        guard items.count > n else { return items }
        return (0..<n).map { items[($0 * 2 + 1) * items.count / (2 * n)] }
    }

    static func run(_ run: ScenarioRun, engine: GenerationEngine, options: RunOptions, work: URL) async throws -> MCPLatencyArtifacts {
        var out = MCPLatencyArtifacts(engine: engine.label, grants: grants)
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let snapshot = work.appendingPathComponent("snapshot.sqlite")
        try await run.sut.snapshotDatabase(to: snapshot)
        defer { try? fm.removeItem(at: snapshot) }
        out.coverage = try await run.sut.onDemandClassification(after: 0, maxLevel: maxLevel).coverage
        let calls = try await calls(run)
        let driver = try ScenarioRunner.driver(options)
        for (i, call) in calls.enumerated() {
            let directory = work.appendingPathComponent("copy-\(i)", isDirectory: true)
            do {
                let sample = try await measure(call, engine: engine, driver: driver, snapshot: snapshot, directory: directory, now: AgentQARunner.now(run.scenario))
                options.log("  [\(i + 1)/\(calls.count)] \(call.tool)：首次 \(Int(sample.first.milliseconds)) 毫秒（模型调用 \(sample.first.modelCalls) 次），再次 \(Int(sample.again.milliseconds)) 毫秒")
                out.samples.append(sample)
            } catch {
                options.log("  ✗ [\(i + 1)/\(calls.count)] \(call.tool)：\(error)")
                out.failures.append("\(run.datasetId) \(call.tool)：\(error)")
            }
            try? fm.removeItem(at: directory)
        }
        return out
    }

    static func measure(_ call: Call, engine: GenerationEngine, driver: any SUTDriver, snapshot: URL, directory: URL, now: Date) async throws -> MCPReadSample {
        let store = directory.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: snapshot, to: store.appendingPathComponent("amai.sqlite"))
        let sut = try await driver.createStore(SUTStoreSpec(directory: store, storesImages: false, writesSyntheticMarker: true, scratch: directory, externalNow: now))
        do {
            // 按需分类用的记忆模型是评测的设置，不在快照里：与场景的 Hub 相同地配置。
            _ = try await sut.enableReadClassification(engine: engine)
            let endpoint = try await sut.enableExternalMCP(client: client, grants: grants, tokenDirectory: directory.appendingPathComponent("token", isDirectory: true))
            let session = try StdioMCPSession(endpoint)
            defer { session.stop() }
            // 握手在计时之前完成：量的是工具调用，不是客户端启动。
            try session.initialize()
            var seen = try await sut.onDemandClassification(after: 0, maxLevel: maxLevel)
            func once(_ id: Int) async throws -> MCPCallCost {
                let started = DispatchTime.now().uptimeNanoseconds
                let reply = try session.callTool(id: id, name: call.tool, arguments: call.arguments, timeout: callTimeout)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                let after = try await sut.onDemandClassification(after: seen.lastEventId, maxLevel: maxLevel)
                defer { seen = after.events.isEmpty ? SUTOnDemandClassification(modelCalls: after.modelCalls, events: seen.events, coverage: after.coverage) : after }
                return MCPCallCost(milliseconds: ms, isError: reply.isError, characters: reply.text.count, modelCalls: after.modelCalls - seen.modelCalls, events: after.events)
            }
            let first = try await once(10), again = try await once(11)
            await sut.destroyStore()
            return MCPReadSample(tool: call.tool, arguments: call.json, first: first, again: again)
        } catch {
            await sut.destroyStore()
            throw error
        }
    }
}

// MARK: - 指标

enum MCPLatencyEvaluator {
    static let layerNames = ["memory": "长期记忆", "activity": "活动记录", "block": "屏幕内容块", "title": "窗口标题"]

    static func latency(_ ctx: EvalContext) {
        let runs = ctx.runs.filter { $0.mcpLatency != nil }
        let specs = [MetricCatalog.mcpFirstCall, MetricCatalog.mcpRepeatCall, MetricCatalog.classificationCoverage, MetricCatalog.onDemandCompletion]
        guard !runs.isEmpty else { return missing(ctx, specs) }
        latency(ctx, artifacts: runs.compactMap(\.mcpLatency), datasets: runs.map(\.datasetId))
    }

    static func add(_ ctx: EvalContext, artifacts: [MCPLatencyArtifacts], datasets: [String]) {
        latency(ctx, artifacts: artifacts, datasets: datasets)
        model(ctx, artifacts: artifacts, datasets: datasets)
    }

    static func latency(_ ctx: EvalContext, artifacts: [MCPLatencyArtifacts], datasets ids: [String]) {
        let samples = artifacts.flatMap(\.samples)
        for f in artifacts.flatMap(\.failures) { ctx.error("MCP 首次读取的测量失败：\(f)") }
        let conditions = conditions(artifacts[0])

        func calls(_ spec: MetricSpec, _ cost: KeyPath<MCPReadSample, MCPCallCost>) {
            let w = MetricWriter(spec, datasets: ids, conditions: conditions)
            let all = samples.map { $0[keyPath: cost] }
            guard let d = Distribution(all.map(\.milliseconds)) else { return ctx.add(w.missing("没有测成任何一次调用")) }
            let classified = all.filter { $0.modelCalls > 0 }.count, errors = all.filter(\.isError).count
            ctx.add(w.samples(all.map(\.milliseconds), note: "六个工具合计；其中 \(classified)/\(all.count) 次触发了模型分类，\(errors) 次返回“读不到”一类的错误（耗时照算）；最长 \(Int(d.max)) 毫秒", useMedian: true))
            ctx.add(w.value(d.p95, n: d.n, variant: "全部工具 P95"))
            for tool in MCPLatencyRunner.tools {
                let mine = samples.filter { $0.tool == tool }.map { $0[keyPath: cost] }
                ctx.add(mine.isEmpty ? w.missing("场景里没有这个工具可读的内容", variant: tool)
                    : w.samples(mine.map(\.milliseconds), variant: tool, note: "触发模型分类 \(mine.filter { $0.modelCalls > 0 }.count)/\(mine.count) 次", useMedian: true))
            }
        }
        calls(MetricCatalog.mcpFirstCall, \.first)
        calls(MetricCatalog.mcpRepeatCall, \.again)

        let coverage = MetricWriter(MetricCatalog.classificationCoverage, datasets: ids, conditions: conditions)
        for layer in ["memory", "activity", "block", "title"] {
            let rows = artifacts.flatMap(\.coverage).filter { $0.layer == layer }
            func sum(_ k: KeyPath<SUTClassificationCoverage, Int>) -> Int { rows.reduce(0) { $0 + $1[keyPath: k] } }
            let topics = layer == "memory" ? "长期记忆按所在分区授权，不需要判定类别" : "已判定类别 \(sum(\.withTopics))"
            ctx.add(coverage.ratio(sum(\.settled), sum(\.total), variant: layerNames[layer], note: "已有等级 \(sum(\.leveled))/\(sum(\.total))，\(topics)"))
        }

        let events = samples.flatMap(\.first.events)
        let requested = events.reduce(0) { $0 + $1.requested }
        ctx.add(MetricWriter(MetricCatalog.onDemandCompletion, datasets: ids, conditions: conditions)
            .ratio(events.reduce(0) { $0 + min($1.classified, $1.requested) }, requested,
                   note: "\(events.count) 次分类请求，其中没有全部完成的 \(events.filter { $0.outcome != "ok" }.count) 次（单个窗口的待分类块超过单次上限时按设计只分一部分）"))
    }

    static func model(_ ctx: EvalContext) {
        let runs = ctx.runs.filter { $0.mcpLatency != nil }
        guard !runs.isEmpty else { return missing(ctx, [MetricCatalog.mcpModelCalls]) }
        model(ctx, artifacts: runs.compactMap(\.mcpLatency), datasets: runs.map(\.datasetId))
    }

    static func model(_ ctx: EvalContext, artifacts: [MCPLatencyArtifacts], datasets: [String]) {
        let samples = artifacts.flatMap(\.samples)
        let w = MetricWriter(MetricCatalog.mcpModelCalls, datasets: datasets, conditions: conditions(artifacts[0]))
        guard !samples.isEmpty else { return ctx.add(w.missing("没有测成任何一次调用")) }
        let input = samples.flatMap(\.first.events).reduce(0) { $0 + $1.inputTokens }, output = samples.flatMap(\.first.events).reduce(0) { $0 + $1.outputTokens }
        ctx.add(w.samples(samples.map { Double($0.first.modelCalls) },
                          note: "首次调用；合计 \(samples.reduce(0) { $0 + $1.first.modelCalls }) 次模型调用，输入 \(input)、输出 \(output) token"))
        ctx.add(w.samples(samples.map { Double($0.again.modelCalls) }, variant: "再次调用",
                          note: "不为 0 说明第一次没有把要读的内容全部分好（单次上限、失败或超时）"))
        for tool in MCPLatencyRunner.tools {
            let mine = samples.filter { $0.tool == tool }
            ctx.add(mine.isEmpty ? w.missing("场景里没有这个工具可读的内容", variant: tool) : w.samples(mine.map { Double($0.first.modelCalls) }, variant: tool))
        }
    }

    static func conditions(_ a: MCPLatencyArtifacts) -> String {
        "引擎 \(a.engine)；客户端只开放综合、工作、目标、活动记录、屏幕历史到 L1；每次调用都在同一份数据库快照的新副本上，经 amai-hub mcp 转发，不含握手"
    }

    static func missing(_ ctx: EvalContext, _ specs: [MetricSpec]) {
        for s in specs { ctx.add(MetricWriter(s).missing("没有测量：需要选择记忆生成引擎（--engine claude）并开启读后分类")) }
    }
}
