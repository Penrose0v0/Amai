import AmaiBenchmark
import Foundation

// amai-bench：Amai 的统一 Benchmark（docs/benchmark.md）。开发用，不随 App 发布。
// 被测系统是 Go 的 Hub（amai-hub 的测试构建）；采集与封装是 Node 的正式代码，在评测进程里运行（Swift），或由另一个进程承担（Rust）。
// v0.2.1 的旧管线与旧版评测（`amai-bench legacy`，结果格式 amai-bench/1）随 Swift 后端一起移除，最后一个能运行它的提交是 171ff95。

var args = Array(CommandLine.arguments.dropFirst())

@MainActor
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

@MainActor
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

func path(_ text: String) -> URL { URL(fileURLWithPath: (text as NSString).expandingTildeInPath) }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("错误：\(message)\n".utf8))
    exit(2)
}

let usage = """
amai-bench：Amai 的统一 Benchmark（docs/benchmark.md）。四个维度、十六个评价项，被测的是 Node 的感知与封装，以及 Hub 的入库、主数据库、记忆生成、助手与对外 MCP。

  amai-bench run [--dimension completeness,correctness,efficiency,effectiveness] [--item capture,retention,…] [--scenario workday,crowding,…]
                 [--label 名字] [--repeat N] [--output eval/benchmark/results] [--baseline <运行目录>|none]
                 [--engine claude] [--engine-model 名字] [--incremental-span-minutes 20]
                 [--qa-model 名字] [--judge-model 名字] [--classifier-model 名字] [--hub-binary 路径]
                 [--node swift|rust] [--node-binary 路径]
                 [--agent-qa-model 名字] [--agent-qa-effort 级别] [--agent-qa-samples N] [--agent-qa-concurrency N]
                 [--agent-qa-groups baseline,mcp,oracle] [--keep-databases]
  amai-bench report <运行目录或 result.json>          按 result.json 重新生成 report.md
  amai-bench rescore <运行目录> [--label 后缀]          补评 Agent QA 里没有 Judge 结论的作答并重算统计，写进新目录（缺省后缀 rescored）；
                                                      不重新作答，不改原运行；需要它的 details/
  amai-bench compare <基线> <新版> [--output 对比.md]   两次运行的差异
  amai-bench check <新版> [--baseline <运行目录>]       回归检测：退出码 0 通过；4 有指标变差或隐私硬性条件不通过；
                                                      5 没有变差但结果不完整（运行错误、基线范围内的测量缺失或失败、与基线不可比）
  amai-bench baseline [set <运行目录>]                 查看 / 登记当前基线（eval/benchmark/results/baseline.json）
  amai-bench list [metrics|datasets]                  指标目录、数据集
  amai-bench probe <场景.json> [--mode perception|direct] [--hub-binary 路径] [--node swift|rust] [--node-binary 路径]
                                                      把一个场景跑过采集与入库，打印每个事实的去向

不加 --engine 时只运行不需要模型的部分（感知、Bridge、主数据库、概览、检索、隐私、资源）；记忆与问答相关的指标记为未测。
--engine claude：记忆生成经本机的 Claude Code，把**合成数据**发给 Anthropic（--engine-model 缺省 sonnet）。
--no-read-classification：记忆生成时不做读后分类（缺省与 App 相同：Agent 读到的未分类内容由同一个模型定级）。
--qa-model / --judge-model：问答的作答与评分模型，Claude Code 的模型别名（sonnet、opus、haiku）。只在选了 --engine 时运行。
--agent-qa-model：外部 Agent 问答（Effectiveness · Agent QA，docs/benchmark.md §7.8）。真实的 Claude Code CLI 经 Hub 的对外 MCP
  回答场景里的问题，分 Baseline（不接入）、MCP（接入）、Oracle（直接给证据）三组；每次作答一个新进程。只在选了 --engine 时运行；
  Judge 用 --judge-model（缺省 opus）。--agent-qa-effort 是 Claude Code 的 --effort（不给时用 CLI 缺省值）；
  --agent-qa-samples 每题每组作答几次（缺省 1）；--agent-qa-concurrency 同时运行的 claude 进程数（缺省 3）。
--classifier-model：隐私分类器的评测（E11 开发集，约 60 次模型调用）；Claude Code 的模型别名。
--hub-binary：被测的 Hub（amai-hub 的测试构建，经 Unix socket 与 Connect 协议驱动，docs/benchmark.md §7.4）。
  不给时在 src/hub/ 下用 go 构建一个放进临时目录（go build -tags amai_testcontrol ./cmd/amai-hub）。
--node：评价哪一个 Node 的感知与封装。swift（缺省）在评测进程里运行；rust 是跨平台 Node，由 --node-binary 给出的 amai-node-probe
  （src/node 下 cargo build --release -p amai-node-probe）在另一个进程里承担，场景、画面与评分相同（docs/benchmark.md §7.13）。
--keep-databases：每次重复、每个场景结束时把主数据库的快照留在 details/<场景>-<第几次>.sqlite（只有合成数据，不提交）。
所有数据库都建在系统临时目录里，运行结束删除（除上面这一项）；不读取也不写入用户的数据目录。
"""

@MainActor
func repositoryRoot() -> URL {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    guard FileManager.default.fileExists(atPath: root.appendingPathComponent("eval/benchmark/datasets").path) else {
        fail("找不到 eval/benchmark/datasets：请在仓库根目录运行")
    }
    return root
}

func qaModel(_ text: String) -> QAOptions.Model {
    if text.hasPrefix("mlx:") { fail("内置的本地模型已经移除：--qa-model / --judge-model 只接受 Claude Code 的模型别名") }
    return .claude(text)
}

let baselinePointer = "eval/benchmark/results/baseline.json"

struct BaselinePointer: Codable {
    var runId: String
    var path: String
    var note: String?
}

/// 构建 amai-hub 的测试构建（带测试控制服务），放进临时目录。需要 go。
@MainActor
func buildTestHub(_ root: URL) -> URL {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-amai-hub-\(UUID().uuidString)")
    let build = Process()
    build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    build.arguments = ["go", "build", "-tags", "amai_testcontrol", "-o", out.path, "./cmd/amai-hub"]
    build.currentDirectoryURL = root.appendingPathComponent("src/hub", isDirectory: true)
    print("→ 构建 amai-hub 的测试构建：go build -tags amai_testcontrol ./cmd/amai-hub")
    do {
        try build.run()
        build.waitUntilExit()
    } catch {
        fail("构建 amai-hub 失败（go 在 PATH 里吗？）：\(error)；也可以用 --hub-binary 给出已经构建好的可执行文件")
    }
    guard build.terminationStatus == 0 else { fail("构建 amai-hub 失败（退出码 \(build.terminationStatus)）") }
    return out
}

/// 被评价的 Node：nil 是评测进程里的 Swift 实现。
@MainActor
func nodeProgram() -> NodeProgram? {
    let kind = option("--node") ?? "swift", binary = option("--node-binary")
    switch kind {
    case "swift":
        guard binary == nil else { fail("--node-binary 要与 --node rust 一起用") }
        return nil
    case "rust":
        guard let binary else { fail("--node rust 需要用 --node-binary 给出 amai-node-probe（src/node 下 cargo build --release -p amai-node-probe）") }
        return NodeProgram(binary: path(binary))
    default:
        fail("未知的 Node：\(kind)（swift、rust）")
    }
}

@MainActor
func registeredBaseline(_ root: URL) -> URL? {
    guard let data = try? Data(contentsOf: root.appendingPathComponent(baselinePointer)),
          let pointer = try? JSONDecoder().decode(BaselinePointer.self, from: data) else { return nil }
    return root.appendingPathComponent(pointer.path)
}

guard let command = args.first else {
    print(usage)
    exit(1)
}
args.removeFirst()

switch command {
case "run":
    let root = repositoryRoot()
    var items = Set(EvalItem.allCases)
    if let dimensions = option("--dimension") {
        let wanted = dimensions.split(separator: ",").map(String.init)
        let unknown = wanted.filter { Dimension(rawValue: $0) == nil }
        guard unknown.isEmpty else { fail("未知的维度：\(unknown.joined(separator: ", "))") }
        items = Set(EvalItem.allCases.filter { wanted.contains($0.dimension.rawValue) })
    }
    if let list = option("--item") {
        let wanted = list.split(separator: ",").map(String.init)
        let unknown = wanted.filter { EvalItem(rawValue: $0) == nil }
        guard unknown.isEmpty else { fail("未知的评价项：\(unknown.joined(separator: ", "))（可选：\(EvalItem.allCases.map(\.rawValue).joined(separator: ", "))）") }
        items = Set(wanted.compactMap(EvalItem.init(rawValue:)))
    }
    let scenarios = option("--scenario").map { Set($0.split(separator: ",").map(String.init)) }
    let label = option("--label") ?? "local"
    let repeats = option("--repeat").flatMap(Int.init) ?? 1
    let output = path(option("--output") ?? "eval/benchmark/results")
    let engineArg = option("--engine"), engineModel = option("--engine-model")
    let engine: GenerationEngine? = switch engineArg {
    case nil, "none": nil
    case "claude": .claudeCode(model: engineModel ?? "sonnet")
    default: fail("未知的引擎：\(engineArg!)（claude；内置的本地模型已经移除）")
    }
    let span = option("--incremental-span-minutes").flatMap(Double.init) ?? 20
    let qaArg = option("--qa-model"), judgeArg = option("--judge-model")
    let classifier = option("--classifier-model")
    let baselineArg = option("--baseline")
    let noReadClassification = flag("--no-read-classification")
    let keepDatabases = flag("--keep-databases")
    let hubBinaryArg = option("--hub-binary")
    let node = nodeProgram()
    let agentModel = option("--agent-qa-model"), agentEffort = option("--agent-qa-effort")
    let agentSamples = option("--agent-qa-samples").flatMap(Int.init), agentConcurrency = option("--agent-qa-concurrency").flatMap(Int.init)
    let agentGroups = option("--agent-qa-groups")
    guard args.isEmpty else { fail("无法识别的参数：\(args.joined(separator: " "))\n\(usage)") }
    // 被测系统：Hub 的测试构建。
    var driver = HubDriver(binary: hubBinaryArg.map(path) ?? buildTestHub(root))
    driver.node = node
    if qaArg != nil, engine == nil { fail("--qa-model 需要同时选择 --engine：问答评的是记忆生成之后的结果") }
    if agentModel != nil, engine == nil { fail("--agent-qa-model 需要同时选择 --engine：外部 Agent 读的是记忆生成之后的数据库") }

    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let safeLabel = label.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "-")
    let runDirectory = output.appendingPathComponent("\(stamp.string(from: Date()))-\(safeLabel)", isDirectory: true)
    var options = BenchOptions(repository: root, runDirectory: runDirectory)
    options.items = items
    options.scenarios = scenarios
    options.engine = engine
    options.incrementalSpan = span * 60
    options.classifierModel = classifier
    options.readClassification = !noReadClassification
    options.driver = driver
    options.keepsDatabases = keepDatabases
    // 压力实验在子进程里运行（评测方法 2，docs/benchmark.md §7.7）：子进程就是这个可执行文件的 stress-worker 子命令。
    options.stressWorker = StressWorker(
        executable: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
    )
    if let qaArg { options.qa = QAOptions(answer: qaModel(qaArg), judge: qaModel(judgeArg ?? "opus")) }
    if let agentModel {
        var agent = AgentQAOptions(model: agentModel, judge: qaModel(judgeArg ?? "opus"))
        agent.effort = agentEffort
        if let agentSamples { agent.samples = max(1, agentSamples) }
        if let agentConcurrency { agent.concurrency = max(1, agentConcurrency) }
        if let agentGroups {
            let wanted = agentGroups.split(separator: ",").map(String.init)
            let groups = wanted.compactMap(AgentQAOptions.Group.init(rawValue:))
            guard groups.count == wanted.count, !groups.isEmpty else { fail("未知的组：\(agentGroups)（baseline、mcp、oracle）") }
            agent.groups = AgentQAOptions.Group.allCases.filter(groups.contains)
        }
        options.agentQA = agent
    }
    options.log = { line in print("  \(line)"); fflush(stdout) }
    print("→ \(runDirectory.path)")
    do {
        var result = try await Bench.run(options, label: label, repeats: repeats, cli: [
            "items": EvalItem.allCases.filter(items.contains).map(\.rawValue).joined(separator: ","),
            "scenarios": scenarios.map { $0.sorted().joined(separator: ",") } ?? "all",
            "engine": engine?.label ?? "none",
            "driver": driver.name,
            "incrementalSpanMinutes": String(Int(span)),
            "qa": options.qa?.label ?? "none",
            "agentQA": options.agentQA.map { "\($0.label)，组 \($0.groups.map(\.rawValue).joined(separator: ","))，并发 \($0.concurrency)" } ?? "none",
            "classifier": classifier.map { "claude-code:\($0)" } ?? "none",
            "readClassification": engine == nil ? "n/a" : (noReadClassification ? "off" : "on"),
            // Swift 时不写：与已有的结果保持一样。
        ].merging(node == nil ? [:] : ["node": "rust"]) { $1 })
        let baseline = baselineArg == "none" ? nil : (baselineArg.map(path) ?? registeredBaseline(root))
        if let baseline {
            // 基线读不了时说出来（并记进结果），不静默地少一段对比。
            do {
                let base = try Bench.load(baseline)
                if base.runId != result.runId {
                    result.comparison = BaselineComparison(baseRunId: base.runId, baseLabel: base.label, baseCommit: base.gitCommit, deltas: BenchCompare.compare(base: base, new: result))
                }
            } catch {
                print("注意：基线 \(baseline.path) 读不了，结果里没有与基线的对比：\(error)")
                result.notes.append("基线 \(baseline.lastPathComponent) 读不了，没有写入与基线的对比：\(error)")
            }
            try Bench.write(result, to: runDirectory)
        }
        print("")
        let measured = result.measurements.filter { $0.status == .measured }.count
        print("测量 \(measured)/\(result.measurements.count) 项有数值；失败案例 \(result.failures.count) 条")
        for g in result.gates {
            print("隐私硬性条件 · \(result.spec(g.metric)?.name ?? g.metric)：\(g.passed.map { $0 ? "通过" : "不通过" } ?? "未测")（\(g.detail)）")
        }
        print("结果：\(runDirectory.appendingPathComponent("result.json").path)\n报告：\(runDirectory.appendingPathComponent("report.md").path)")
        if let errors = result.errors { print("运行错误 \(errors.count) 处：结果不完整"); for e in errors { print("  ✗ \(e)") } }
        exit(result.errors == nil ? 0 : 3)
    } catch {
        fail("\(error)")
    }

case "report":
    guard args.count == 1 else { print(usage); exit(1) }
    do {
        let url = path(args[0])
        let result = try Bench.load(url)
        let directory = url.pathExtension == "json" ? url.deletingLastPathComponent() : url
        try BenchReport.markdown(result).write(to: directory.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        print(directory.appendingPathComponent("report.md").path)
    } catch {
        fail("\(error)")
    }

case "rescore":
    let root = repositoryRoot()
    let label = option("--label")
    guard args.count == 1 else { print(usage); exit(1) }
    do {
        let source = path(args[0])
        let output = root.appendingPathComponent("eval/benchmark/results/\(source.lastPathComponent)\(label.map { "-\($0)" } ?? "-rescored")", isDirectory: true)
        let result = try await AgentQARescore.run(source, options: BenchOptions(repository: root, runDirectory: output)) { print("  \($0)"); fflush(stdout) }
        print(result.notes[0])
        print("结果：\(output.appendingPathComponent("result.json").path)")
    } catch {
        fail("\(error)")
    }

case "compare":
    let output = option("--output").map(path)
    guard args.count == 2 else { print(usage); exit(1) }
    do {
        let base = try Bench.load(path(args[0])), new = try Bench.load(path(args[1]))
        let deltas = BenchCompare.compare(base: base, new: new)
        let markdown = BenchCompare.markdown(base: base, new: new, deltas: deltas)
        if let output { try markdown.write(to: output, atomically: true, encoding: .utf8) }
        print(markdown)
    } catch {
        fail("\(error)")
    }

case "check":
    let root = repositoryRoot()
    let baselineArg = option("--baseline")
    guard args.count == 1 else { print(usage); exit(1) }
    do {
        let new = try Bench.load(path(args[0]))
        guard let baseline = baselineArg.map(path) ?? registeredBaseline(root) else { fail("没有登记基线：用 --baseline 指定，或先运行 amai-bench baseline set <运行目录>") }
        let base = try Bench.load(baseline)
        let deltas = BenchCompare.compare(base: base, new: new)
        let outcome = BenchCompare.check(base: base, new: new, deltas: deltas)
        print(BenchCompare.markdown(base: base, new: new, deltas: deltas, heading: "# 回归检测"))
        print(BenchCompare.checkMarkdown(outcome))
        exit(outcome.exitCode)
    } catch {
        fail("\(error)")
    }

case "baseline":
    let root = repositoryRoot()
    if args.first == "set" {
        guard args.count == 2 else { fail("用法：amai-bench baseline set <运行目录>") }
        do {
            let result = try Bench.load(path(args[1]))
            let relative = "eval/benchmark/results/\(result.runId)"
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).appendingPathComponent("result.json").path) else {
                fail("基线必须是 eval/benchmark/results 下的一次运行")
            }
            let pointer = BaselinePointer(runId: result.runId, path: relative, note: "\(result.label)，代码 \(result.gitCommit ?? "?")\(result.gitDirty == true ? "（有未提交改动）" : "")，引擎 \(result.options["engine"] ?? "none")")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(pointer).write(to: root.appendingPathComponent(baselinePointer))
            print("基线：\(result.runId)")
        } catch {
            fail("\(error)")
        }
    } else if let url = registeredBaseline(root), let result = try? Bench.load(url) {
        print("基线：\(result.runId)（\(result.label)，代码 \(result.gitCommit ?? "?")，引擎 \(result.options["engine"] ?? "none")）")
    } else {
        print("还没有登记基线")
    }

case "list":
    let root = repositoryRoot()
    if args.first == "datasets" {
        let options = BenchOptions(repository: root, runDirectory: root)
        let shared: [(scenario: Scenario, dataset: BenchDataset)]
        do { shared = try Bench.scenarios(options) } catch { fail("\(error)") }
        for (scenario, dataset) in shared {
            print("\(dataset.kind)\t\(scenario.id)\t\(scenario.facts.count) 个事实\t\(scenario.title)")
        }
        let stress = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("eval/benchmark/datasets/stress").path)) ?? []
        for name in stress.sorted() where name.hasSuffix(".json") { print("stress\t\(name.dropLast(5))") }
        let privacy = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("eval/benchmark/datasets/privacy").path)) ?? []
        for name in privacy.sorted() where name.hasSuffix(".json") { print("synthetic\t\(name.dropLast(5))") }
    } else {
        for dimension in Dimension.allCases {
            print("\n\(dimension.title)")
            for item in EvalItem.allCases where item.dimension == dimension {
                print("  \(item.title)")
                for spec in MetricCatalog.specs(for: item) { print("    \(spec.id)\t\(spec.name)\(spec.hardGate ? "（硬性条件）" : "")") }
            }
        }
    }

case "probe":
    let mode = option("--mode") ?? "perception"
    let hubBinaryArg = option("--hub-binary")
    let node = nodeProgram()
    guard args.count == 1 else { fail("用法：amai-bench probe <场景.json> [--mode perception|direct] [--hub-binary 路径] [--node swift|rust] [--node-binary 路径]") }
    var driver = HubDriver(binary: hubBinaryArg.map(path) ?? buildTestHub(repositoryRoot()))
    driver.node = node
    do { try await ScenarioProbe.run(path(args[0]), mode: mode, driver: driver) } catch { fail("\(error)") }

case "stress-worker":
    // 内部子命令：`run` 在子进程里跑压力实验时调用（StressIsolation）。不单独使用。
    guard let request = option("--request").map(path), let output = option("--output").map(path), args.isEmpty else {
        fail("用法（内部）：amai-bench stress-worker --request <文件> --output <文件>")
    }
    do {
        try await StressIsolation.runWorker(request: request, output: output)
        exit(0)
    } catch {
        fail("\(error)")
    }

default:
    print(usage)
    exit(1)
}
