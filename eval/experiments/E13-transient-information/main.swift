import AmaiAgentMCP
import AmaiCore
import Foundation
@testable import AmaiAgent
@testable import AmaiMemoryAgent
@testable import AmaiStore

// E13：短暂但重要的信息能否进入活动与记忆。数据全部由 Scenario.swift 合成。
//
//   E13Transient reach [--seeds N] [--budgets 3000,6000,12000] [--variants a,b]   不用模型：概览里关键信息的可达性
//   E13Transient show --seed S --mode display|window --variant V [--budget C]        打印一份概览
//   E13Transient run --seed S --mode display|window --variant V --out <新目录> [--model opus]
//                                                                                    Claude Code 端到端（只在合成数据上）
//   E13Transient mcp-relay <套接字> <令牌>                                            内部 MCP 入口的转接进程

@MainActor func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("E13: \(message)\n".utf8))
    exit(2)
}

@MainActor func value(_ name: String, _ arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

/// 被比较的概览参数。`baseline` 是重构基线（`base-r2`）的行为。
func parameters(_ variant: String) -> OverviewParameters {
    Variants.all[variant] ?? { fatalError("没有这个配置：\(variant)") }()
}

let range = (Scenario.start, Scenario.start.addingTimeInterval(Scenario.minutes * 60))

// MARK: 概览可达性

struct Reach {
    var text = false
    var hop = false
    var hint = false
}

func overviewReach(
    store: AmaiDatabase, world: Scenario.World, mode: Scenario.Mode, budget: Int, parameters: OverviewParameters
) async throws -> (reach: [String: Reach], overview: PerceptionOverview, rendered: String) {
    let overview = try await store.perceptionOverview(
        from: range.0, to: range.1, budget: .characters(budget), as: .owner, parameters: parameters
    ).overview
    let rendered = overview.rendered(timeZone: Scenario.timeZone)
    let excerpts = Set(overview.allExcerpts.map(\.text))
    var observed: [String] = []
    for id in Set(overview.allObservationIds) {
        guard let detail = try await store.observation(id: id, as: .owner) else { continue }
        observed += detail.blocks.map(\.text)
    }
    let seen = Set(observed)
    var result: [String: Reach] = [:]
    for item in world.gold where !(item.displayOnly && mode == .window) && !item.anchors.isEmpty {
        var reach = Reach()
        reach.text = item.anchors.contains { excerpts.contains(OverviewText.clipped($0, parameters.maxLineScalars)) }
        reach.hop = reach.text || item.anchors.contains { seen.contains($0) }
        reach.hint = rendered.contains(item.app)
        result[item.id] = reach
    }
    return (result, overview, rendered)
}

extension PerceptionOverview {
    var allExcerpts: [Excerpt] { segments.flatMap(\.excerpts) + Variants.extraExcerpts(self) }
    var allObservationIds: [String] { segments.flatMap(\.observationIds) + Variants.extraObservationIds(self) }
}

func scratchDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("e11-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor func reachCommand(_ arguments: [String]) async throws {
    let seeds = Int(value("--seeds", arguments) ?? "20") ?? 20
    let firstSeed = Int(value("--first-seed", arguments) ?? "1") ?? 1
    let budgets = (value("--budgets", arguments) ?? "3000,6000,12000").split(separator: ",").compactMap { Int($0) }
    let variants = (value("--variants", arguments) ?? Variants.order.joined(separator: ",")).split(separator: ",").map(String.init)
    print("# E13 概览可达性（种子 \(firstSeed)–\(firstSeed + seeds - 1)，字符预算）\n")
    print("| 感知 | 预算 | 配置 | 关键：文字 | 关键：一跳 | 关键：应用出现 | 干扰：文字 | 干扰：一跳 | 段数 | 长度 |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    var perItem: [String: [String: (Int, Int, Int)]] = [:]
    for mode in [Scenario.Mode.display, .window] {
        var stores: [(AmaiDatabase, Scenario.World)] = []
        for seed in firstSeed..<(firstSeed + seeds) {
            let world = Scenario.world(seed: UInt64(seed))
            let directory = scratchDirectory()
            stores.append((try await Scenario.build(world, mode: mode, at: directory), world))
        }
        for budget in budgets {
            for variant in variants {
                var key = (0, 0, 0, 0), noise = (0, 0, 0)
                var segments = 0, length = 0
                for (store, world) in stores {
                    let (reach, overview, rendered) = try await overviewReach(
                        store: store, world: world, mode: mode, budget: budget, parameters: parameters(variant)
                    )
                    segments += overview.segments.count
                    length += rendered.unicodeScalars.count
                    for item in world.gold {
                        guard let r = reach[item.id] else { continue }
                        if item.kind == .key {
                            key.0 += 1
                            key.1 += r.text ? 1 : 0
                            key.2 += r.hop ? 1 : 0
                            key.3 += r.hint ? 1 : 0
                            if budget == 6000 {
                                var entry = perItem["\(mode.rawValue) \(variant)", default: [:]][item.id] ?? (0, 0, 0)
                                entry = (entry.0 + 1, entry.1 + (r.text ? 1 : 0), entry.2 + (r.hop ? 1 : 0))
                                perItem["\(mode.rawValue) \(variant)", default: [:]][item.id] = entry
                            }
                        } else {
                            noise.0 += 1
                            noise.1 += r.text ? 1 : 0
                            noise.2 += r.hop ? 1 : 0
                        }
                    }
                }
                func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "–" : "\(Int((Double(a) / Double(b) * 100).rounded()))%" }
                print("| \(mode.rawValue) | \(budget) | \(variant) | \(pct(key.1, key.0)) | \(pct(key.2, key.0)) | \(pct(key.3, key.0)) | \(pct(noise.1, noise.0)) | \(pct(noise.2, noise.0)) | \(segments / stores.count) | \(length / stores.count) |")
            }
        }
    }
    print("\n## 6000 字符下逐条（文字 / 一跳，按种子计）\n")
    for (config, items) in perItem.sorted(by: { $0.key < $1.key }) {
        print("- \(config)：" + items.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.1)/\($0.value.2)/\($0.value.0)" }.joined(separator: "；"))
    }
}

@MainActor func showCommand(_ arguments: [String]) async throws {
    let seed = UInt64(value("--seed", arguments) ?? "1") ?? 1
    let mode = Scenario.Mode(rawValue: value("--mode", arguments) ?? "display") ?? .display
    let budget = Int(value("--budget", arguments) ?? "6000") ?? 6000
    let world = Scenario.world(seed: seed)
    let store = try await Scenario.build(world, mode: mode, at: scratchDirectory())
    let (reach, _, rendered) = try await overviewReach(
        store: store, world: world, mode: mode, budget: budget, parameters: parameters(value("--variant", arguments) ?? "baseline")
    )
    print(rendered)
    for item in world.gold {
        let r = reach[item.id]
        print("\(item.id) @\(Scenario.clock(item.start)) \(Int(item.seconds))s text=\(r?.text ?? false) hop=\(r?.hop ?? false) hint=\(r?.hint ?? false)")
    }
}

/// 概览本身的耗时（读取 + 计算），每个配置跑 10 次取中位数。
@MainActor func perfCommand(_ arguments: [String]) async throws {
    for mode in [Scenario.Mode.display, .window] {
        let world = Scenario.world(seed: 1)
        let store = try await Scenario.build(world, mode: mode, at: scratchDirectory())
        for variant in ["baseline", "full"] {
            var load: [Double] = [], build: [Double] = []
            var blocks = 0
            for _ in 0..<10 {
                let (_, d) = try await store.perceptionOverview(
                    from: range.0, to: range.1, budget: .characters(6000), as: .owner, parameters: parameters(variant)
                )
                load.append(d.loadSeconds * 1000)
                build.append(d.buildSeconds * 1000)
                blocks = d.blocks
            }
            print("\(mode.rawValue) \(variant): blocks \(blocks) load \(String(format: "%.1f", load.sorted()[5])) ms build \(String(format: "%.1f", build.sorted()[5])) ms")
        }
    }
}

// MARK: 端到端

actor ToolLog {
    var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
}

func normalized(_ text: String) -> String {
    String(text.lowercased().unicodeScalars.filter { !$0.properties.isWhitespace }.map(Character.init))
}

func matches(_ item: GoldItem, _ text: String) -> Bool {
    let doc = normalized(text)
    return item.groups.allSatisfy { group in group.contains { doc.contains(normalized($0)) } }
}

@MainActor func runCommand(_ arguments: [String]) async throws {
    let seed = UInt64(value("--seed", arguments) ?? "1") ?? 1
    let mode = Scenario.Mode(rawValue: value("--mode", arguments) ?? "display") ?? .display
    let variant = value("--variant", arguments) ?? "baseline"
    guard let outText = value("--out", arguments) else { fail("--out <新目录>") }
    let out = URL(fileURLWithPath: outText, isDirectory: true)
    guard !FileManager.default.fileExists(atPath: out.path) else { fail("\(out.path) 已存在") }
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let world = Scenario.world(seed: seed)
    let store = try await Scenario.build(world, mode: mode, at: out.appendingPathComponent("store", isDirectory: true))
    let overviewParameters = parameters(variant)

    let claude = URL(fileURLWithPath: value("--claude", arguments) ?? ProcessInfo.processInfo.environment["CLAUDE_PATH"] ?? "/usr/local/bin/claude")
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    let executor = ClaudeCodeExecutor(executable: claude, model: value("--model", arguments) ?? "opus", relay: [selfPath, "mcp-relay"])
    try await store.authorizeCloudEngine(executor.principalName)

    let log = ToolLog()
    let timeZone = Scenario.timeZone
    // 概览工具与产品的同名同说明，只是用这个配置的参数；其余工具原样，外面套一层记录参数（合成数据，可以记值）。
    let overviewGroup: GenerationTools.Group = { environment in
        let base = try OverviewTools.make(database: environment.database, evidence: environment.evidence, timeZone: timeZone)[0]
        return [try AgentTool(name: base.name, description: base.description, parametersJSON: base.parametersJSON, access: .read) { arguments, context in
            await log.add("\(base.name) \(arguments.canonicalJSON)")
            guard let fromText = arguments.string("from"), let from = ObservationTools.parse(fromText, timeZone: timeZone),
                  let toText = arguments.string("to"), let to = ObservationTools.parse(toText, timeZone: timeZone, endOfDay: true), to > from
            else { return .failure("时间不可识别。", code: "invalid_time") }
            let limit = min(arguments.int("max_characters") ?? OverviewTools.defaultCharacters, context.resultCharacterBudget - 200)
            let overview = try await environment.database.perceptionOverview(
                from: from, to: to, budget: .characters(limit), as: context.principal, parameters: overviewParameters
            ).overview
            for excerpt in overview.allExcerpts { await environment.evidence.note(block: excerpt.blockId, in: excerpt.observationId) }
            return .text(overview.rendered(timeZone: timeZone))
        }]
    }
    let logged: [GenerationTools.Group] = GenerationTools.standardGroups.dropFirst().map { group in
        { environment in
            try group(environment).map { tool in
                try AgentTool(name: tool.name, description: tool.description, parametersJSON: tool.parametersJSON, access: tool.access) { arguments, context in
                    await log.add("\(tool.name) \(arguments.canonicalJSON)")
                    return try await tool.handler(arguments, context)
                }
            }
        }
    }
    var configuration = MemoryGenerationTask.Configuration()
    configuration.toolGroups = [overviewGroup] + logged
    let task = MemoryGenerationTask(database: store, executor: executor, language: .zhHans, timeZone: timeZone, configuration: configuration)
    let started = Date()
    let outcome = try await task.run(GenerationRun(mode: .incremental, start: range.0, end: range.1))
    let seconds = Int(Date().timeIntervalSince(started))

    var activityQuery = ActivityQuery()
    activityQuery.from = range.0
    activityQuery.to = range.1
    activityQuery.limit = 50
    let activities = try await store.searchActivities(activityQuery, as: .owner).filter { !$0.origin.hasPrefix("fallback") }
    var memoryQuery = MemoryQuery()
    memoryQuery.limit = 50
    let memories = try await store.searchMemories(memoryQuery, as: .owner)
    let activityText = activities.map { "\($0.title)\n\($0.summary)" }
    let memoryText = memories.map { "\($0.text) \($0.attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))" }

    var report: [String] = []
    var keyRecall = 0, keyMemory = 0, keys = 0, noiseMemory = 0, noiseActivity = 0, noises = 0
    var itemLines: [String] = []
    for item in world.gold where !(item.displayOnly && mode == .window) {
        let inActivity = activityText.contains { matches(item, $0) }
        let inMemory = memoryText.contains { matches(item, $0) }
        if item.kind == .key {
            keys += 1
            keyRecall += inActivity || inMemory ? 1 : 0
            keyMemory += inMemory ? 1 : 0
        } else {
            noises += 1
            noiseMemory += inMemory ? 1 : 0
            noiseActivity += inActivity ? 1 : 0
        }
        itemLines.append("\(item.id) activity=\(inActivity) memory=\(inMemory)")
    }
    let record = outcome.result.record
    let reads = await log.lines
    let summary = [
        "seed \(seed) mode \(mode.rawValue) variant \(variant) status \(outcome.result.status.rawValue) \(seconds)s",
        "key recall \(keyRecall)/\(keys) (in memory \(keyMemory)) · noise in memory \(noiseMemory)/\(noises) · noise in activity \(noiseActivity)/\(noises)",
        "steps \(record.steps) · tool calls \(record.toolCalls) · tokens in \(record.usage.inputTokens) (cached \(record.usage.cachedInputTokens)) out \(record.usage.outputTokens)",
        "writes accepted \(outcome.writesAccepted) rejected \(outcome.writesRejected) · activities \(activities.count) memories \(memories.count)",
        "tools " + reads.map { String($0.split(separator: " ").first ?? "") }.joined(separator: ","),
    ]
    report += summary + ["", "## items"] + itemLines + ["", "## tool calls"] + reads
    report += ["", "## activities"] + activities.map { "[\($0.start) – \($0.end)] \($0.title)\n  \($0.summary)" }
    report += ["", "## memories"] + memories.map { "[\($0.category)/\($0.section ?? "-")] \($0.text) \($0.attributes)" }
    try report.joined(separator: "\n").write(to: out.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
    print(summary.joined(separator: "\n"))
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "reach": try await reachCommand(Array(arguments.dropFirst()))
case "show": try await showCommand(Array(arguments.dropFirst()))
case "perf": try await perfCommand(Array(arguments.dropFirst()))
case "run": try await runCommand(Array(arguments.dropFirst()))
case "mcp-relay":
    guard arguments.count >= 3 else { fail("mcp-relay <套接字> <令牌>") }
    exit(InternalMCPRelay.run(socketPath: arguments[1], token: arguments[2]))
default: fail("用法见 main.swift 开头")
}
