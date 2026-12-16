import AmaiBenchmark
import AmaiInference
import Foundation

// amai-bench：Amai 的统一 Benchmark（docs/benchmark.md）。开发用，不随 App 发布。
//
// 新版命令（run / report / compare / check / baseline / list / probe）在文件后半部分；
// `amai-bench legacy …` 是 v0.2.1 的旧管线与旧版评测（结果格式 amai-bench/1），只作对照基线保留。

let legacyUsage = """
用法（旧版评测，结果格式 amai-bench/1，写到 eval/benchmark/runs）：
  amai-bench legacy run [--suites perception,memory,retrieval,qa,e2e,real|all|offline] [--label 名字] [--repeat N]
                 [--output eval/benchmark/runs] [--no-models]
                 [--vision 标签] [--memory-model 标签] [--answer-model 标签] [--judge 标签] [--embedder 标签|none]
                 [--qa-workdir <qa-eval 工作目录>]
                 [--pipeline legacy|new] [--engine claude|mlx] [--engine-model 名字] [--scenarios a,b] [--incremental-span-hours H] [--read-classification]
  amai-bench legacy compare <基线> <新版> [--threshold 0.02] [--output 对比.md]
  amai-bench legacy report <result.json 或目录>
  offline = perception,memory,retrieval（不需要生成模型；memory 只跑时间线检查，retrieval 有向量模型时用它）
--pipeline new：新管线（感知 → Bridge → 主数据库 → 记忆生成 Agent → 导出 Markdown）；缺省 legacy。
  --engine claude（Claude Code，合成数据发给 Anthropic；--engine-model 缺省 opus）或 mlx（本机，缺省 Gemma 4 26B，占满 GPU）。
  --read-classification 记忆生成时对读到的未分类感知数据做隐私分类（与 App 相同，同一个模型；只用于 --engine claude）。
  --scenarios 只跑这些记忆场景（逗号分隔的名字）；--incremental-span-hours 覆盖单次增量运行的最长跨度（缺省 2）。
需要可执行文件旁有 mlx.metallib（swift build 后从 .build/release 或 .build/debug 运行）。
"""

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

/// 只读地取 App 配置里的助手本地模型（与 amai-memory qa-eval 相同的读取方式）。不写配置。
func appAssistantModel() -> String? {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Amai/config.json")
    guard let data = try? Data(contentsOf: url),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let agent = (root["assistant"] as? [String: Any])?["agent"] as? [String: Any] else { return nil }
    return agent["localModelTag"] as? String
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("错误：\(message)\n".utf8))
    exit(2)
}

@MainActor
func runLegacy(_ command: String) async -> Never {
switch command {
case "run":
    let suitesArg = option("--suites") ?? "all"
    let suites: [String] = switch suitesArg {
    case "all": BenchmarkRunner.allSuites
    case "offline": ["perception", "memory", "retrieval"]
    default: suitesArg.split(separator: ",").map(String.init)
    }
    let unknown = suites.filter { !BenchmarkRunner.allSuites.contains($0) }
    guard unknown.isEmpty else { fail("未知的组：\(unknown.joined(separator: ", "))") }
    let label = option("--label") ?? "local"
    let repeats = option("--repeat").flatMap(Int.init) ?? 1
    let output = path(option("--output") ?? "eval/benchmark/runs")
    let qaWorkdir = option("--qa-workdir").map(path)
    let noModels = flag("--no-models")
    let embedderArg = option("--embedder")
    var models = BenchmarkModels(
        vision: option("--vision") ?? LocalInferenceBackend.defaultModelTag,
        memory: option("--memory-model") ?? LocalInferenceBackend.defaultModelTag,
        answer: option("--answer-model") ?? appAssistantModel() ?? LocalInferenceBackend.defaultModelTag,
        judge: option("--judge") ?? "mlx-community/Qwen2.5-7B-Instruct-4bit",
        embedder: embedderArg == "none" ? nil : (embedderArg ?? MLXTextEmbedder.defaultModelTag)
    )
    if noModels { models = BenchmarkModels(embedder: models.embedder) }
    let pipelineArg = option("--pipeline") ?? "legacy"
    guard let pipeline = BenchmarkPipeline(rawValue: pipelineArg) else { fail("未知的管线：\(pipelineArg)") }
    let engineArg = option("--engine")
    let engineModel = option("--engine-model")
    let engine: GenerationEngine? = switch engineArg {
    case nil: nil
    case "claude": .claudeCode(model: engineModel ?? "opus")
    case "mlx": .mlx(tag: engineModel ?? LocalInferenceBackend.largeModelTag)
    default: fail("未知的引擎：\(engineArg!)（claude 或 mlx）")
    }
    if engine != nil, pipeline == .legacy { fail("--engine 只用于 --pipeline new") }
    let scenarioFilter = option("--scenarios").map { Set($0.split(separator: ",").map(String.init)) }
    let incrementalSpan = option("--incremental-span-hours").flatMap(Double.init).map { $0 * 3600 }
    let readClassification = flag("--read-classification")
    if readClassification, engine.map({ if case .claudeCode = $0 { true } else { false } }) != true {
        fail("--read-classification 只用于 --engine claude")
    }
    let checked = models.installedOnly()
    for m in checked.missing { print("注意：模型未下载，相关部分将跳过：\(m)") }
    guard args.isEmpty else { fail("无法识别的参数：\(args.joined(separator: " "))\n\(legacyUsage)") }

    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let safeLabel = label.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "-")
    let runDirectory = output.appendingPathComponent("\(stamp.string(from: Date()))-\(safeLabel)", isDirectory: true)
    let fixtures = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("eval/benchmark/datasets/synthetic/legacy", isDirectory: true)
    guard FileManager.default.fileExists(atPath: fixtures.appendingPathComponent("synthetic-qa.json").path) else {
        fail("找不到 eval/benchmark/datasets/synthetic/legacy：请在仓库根目录运行")
    }
    var ctx = BenchmarkContext(
        fixtures: fixtures, runDirectory: runDirectory, models: checked.models, qaWorkdir: qaWorkdir,
        log: { line in print("  \(line)"); fflush(stdout) }
    )
    ctx.pipeline = pipeline
    ctx.engine = engine
    ctx.relay = [URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath().path, "mcp-relay"]
    ctx.scenarioFilter = scenarioFilter
    ctx.incrementalSpan = incrementalSpan
    ctx.readClassification = readClassification
    print("→ \(runDirectory.path)")
    do {
        let run = try await BenchmarkRunner.run(
            suites: suites, context: ctx, label: label, repeats: repeats,
            options: [
                "suites": suites.joined(separator: ","), "missingModels": checked.missing.joined(separator: ","),
                "scenarios": scenarioFilter.map { $0.sorted().joined(separator: ",") } ?? "all",
                "incrementalSpanHours": incrementalSpan.map { String($0 / 3600) } ?? "default",
                "readClassification": readClassification ? "on" : "off",
            ]
        )
        print("")
        print(BenchmarkReport.markdown(run))
        print("结果：\(runDirectory.appendingPathComponent("result.json").path)\n报告：\(runDirectory.appendingPathComponent("report.md").path)")
        exit(run.suites.contains { $0.status == .failed } ? 3 : 0)
    } catch {
        fail("\(error)")
    }

case "compare":
    let threshold = option("--threshold").flatMap(Double.init) ?? 0.02
    let output = option("--output").map(path)
    guard args.count == 2 else { print(legacyUsage); exit(1) }
    do {
        let base = try BenchmarkRunner.load(path(args[0]))
        let new = try BenchmarkRunner.load(path(args[1]))
        let comparisons = BenchmarkComparison.compare(base: base, new: new, ratioThreshold: threshold)
        let markdown = BenchmarkReport.comparisonMarkdown(base: base, new: new, comparisons: comparisons)
        if let output { try markdown.write(to: output, atomically: true, encoding: .utf8) }
        print(markdown)
        exit(comparisons.contains { $0.verdict == .regressed } ? 4 : 0)
    } catch {
        fail("\(error)")
    }

case "report":
    guard args.count == 1 else { print(legacyUsage); exit(1) }
    do {
        let url = path(args[0])
        let run = try BenchmarkRunner.load(url)
        let directory = url.pathExtension == "json" ? url.deletingLastPathComponent() : url
        try BenchmarkRunner.write(run, to: directory)
        print(BenchmarkReport.markdown(run))
    } catch {
        fail("\(error)")
    }

default:
    print(legacyUsage)
    exit(1)
}
exit(0)
}

// MARK: - 新版（amai-bench/2）

let usage = """
amai-bench：Amai 的统一 Benchmark（docs/benchmark.md）。四个维度、十五个评价项，被测的是应用正式运行的感知、Bridge、主数据库、记忆生成与助手。

  amai-bench run [--dimension completeness,correctness,efficiency,effectiveness] [--item capture,retention,…] [--scenario workday,crowding,…]
                 [--label 名字] [--repeat N] [--output eval/benchmark/results] [--baseline <运行目录>|none]
                 [--engine claude|mlx] [--engine-model 名字] [--incremental-span-minutes 20]
                 [--qa-model 名字] [--judge-model 名字] [--classifier-model 名字] [--driver in-process|host] [--host-binary 路径]
  amai-bench report <运行目录或 result.json>          按 result.json 重新生成 report.md
  amai-bench compare <基线> <新版> [--output 对比.md]   两次运行的差异
  amai-bench check <新版> [--baseline <运行目录>]       回归检测：退出码 0 通过；4 有指标变差或隐私硬性条件不通过；
                                                      5 没有变差但结果不完整（运行错误、基线范围内的测量缺失或失败、与基线不可比）
  amai-bench baseline [set <运行目录>]                 查看 / 登记当前基线（eval/benchmark/results/baseline.json）
  amai-bench list [metrics|datasets]                  指标目录、数据集
  amai-bench probe <场景.json> [--mode perception|direct]   把一个场景跑过采集与入库，打印每个事实的去向
  amai-bench legacy run|compare|report …              v0.2.1 的旧管线与旧版评测（只作对照基线）

不加 --engine 时只运行不需要模型的部分（感知、Bridge、主数据库、概览、检索、隐私、资源）；记忆与问答相关的指标记为未测。
--engine claude：记忆生成经本机的 Claude Code，把**合成数据**发给 Anthropic（--engine-model 缺省 sonnet）。
--engine mlx：本机模型（缺省 Gemma 4 26B），占满 GPU。
--no-read-classification：记忆生成时不做读后分类（缺省与 App 相同：Agent 读到的未分类内容由同一个模型定级；只有 Claude Code 引擎支持）。
--qa-model / --judge-model：问答的作答与评分模型；Claude Code 的模型别名（sonnet、opus、haiku），或 mlx:<标签>。只在选了 --engine 时运行。
--classifier-model：隐私分类器的评测（E11 开发集，约 60 次模型调用）；Claude Code 的模型别名。
--scenario 里写 memory17：另外运行沿用的 17 个记忆整理场景（锚点评分；耗 token，缺省不跑）；--memory-scenarios a,b 只跑其中几个。
--driver：被测系统的驱动（docs/benchmark.md §7.4）。in-process（缺省）：被测系统是本进程里的 Swift 产品代码。
  host：被测系统是独立的 Go Host 进程（amai-host 的测试构建，经 Unix socket 与 Connect 协议驱动）。--host-binary 给出
  已经构建好的可执行文件（go build -tags amai_testcontrol ./cmd/amai-host）；不给时在 host/ 下用 go 构建一个放进临时目录。
  带模型的评价项在 Host 上同样运行（记忆生成、助手问答、隐私分类经 Host，模型来源与进程内驱动相同：本机的 Claude Code）。
  Host 上没有配置本地推理服务：--driver host 不接受 --engine mlx 与 mlx: 开头的 --qa-model（Judge 在评测进程里，不受限）。
所有数据库都建在系统临时目录里，运行结束删除；不读取也不写入用户的数据目录。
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
    text.hasPrefix("mlx:") ? .mlx(String(text.dropFirst(4))) : .claude(text)
}

let baselinePointer = "eval/benchmark/results/baseline.json"

struct BaselinePointer: Codable {
    var runId: String
    var path: String
    var note: String?
}

/// 构建 amai-host 的测试构建（带测试控制服务），放进临时目录。需要 go。
@MainActor
func buildTestHost(_ root: URL) -> URL {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-amai-host-\(UUID().uuidString)")
    let build = Process()
    build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    build.arguments = ["go", "build", "-tags", "amai_testcontrol", "-o", out.path, "./cmd/amai-host"]
    build.currentDirectoryURL = root.appendingPathComponent("host", isDirectory: true)
    print("→ 构建 amai-host 的测试构建：go build -tags amai_testcontrol ./cmd/amai-host")
    do {
        try build.run()
        build.waitUntilExit()
    } catch {
        fail("构建 amai-host 失败（go 在 PATH 里吗？）：\(error)；也可以用 --host-binary 给出已经构建好的可执行文件")
    }
    guard build.terminationStatus == 0 else { fail("构建 amai-host 失败（退出码 \(build.terminationStatus)）") }
    return out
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
    let memoryScenarios = option("--memory-scenarios").map { Set($0.split(separator: ",").map(String.init)) }
    let label = option("--label") ?? "local"
    let repeats = option("--repeat").flatMap(Int.init) ?? 1
    let output = path(option("--output") ?? "eval/benchmark/results")
    let engineArg = option("--engine"), engineModel = option("--engine-model")
    let engine: GenerationEngine? = switch engineArg {
    case nil, "none": nil
    case "claude": .claudeCode(model: engineModel ?? "sonnet")
    case "mlx": .mlx(tag: engineModel ?? LocalInferenceBackend.largeModelTag)
    default: fail("未知的引擎：\(engineArg!)（claude 或 mlx）")
    }
    let span = option("--incremental-span-minutes").flatMap(Double.init) ?? 20
    let qaArg = option("--qa-model"), judgeArg = option("--judge-model")
    let classifier = option("--classifier-model")
    let baselineArg = option("--baseline")
    let noReadClassification = flag("--no-read-classification")
    let driverArg = option("--driver") ?? "in-process"
    let hostBinaryArg = option("--host-binary")
    guard args.isEmpty else { fail("无法识别的参数：\(args.joined(separator: " "))\n\(usage)") }
    // 被测系统的驱动。
    var inProcess = InProcessDriver()
    inProcess.relay = [URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath().path, "mcp-relay"]
    let driver: any SUTDriver
    switch driverArg {
    case "in-process":
        if hostBinaryArg != nil { fail("--host-binary 只用于 --driver host") }
        driver = inProcess
    case "host":
        // 评测起的 Host 没有本地推理服务（docs/benchmark.md §7.4）：本机模型的运行会全部记为"模型不可用"，不如直接说清楚。
        if case .mlx? = engine { fail("--driver host 不接受 --engine mlx：评测起的 Host 没有配置本地推理服务") }
        if let qaArg, qaArg.hasPrefix("mlx:") { fail("--driver host 不接受 mlx: 的 --qa-model：评测起的 Host 没有配置本地推理服务") }
        driver = HostDriver(binary: hostBinaryArg.map(path) ?? buildTestHost(root))
    default:
        fail("未知的驱动：\(driverArg)（in-process 或 host）")
    }
    if qaArg != nil, engine == nil { fail("--qa-model 需要同时选择 --engine：问答评的是记忆生成之后的结果") }

    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let safeLabel = label.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "-")
    let runDirectory = output.appendingPathComponent("\(stamp.string(from: Date()))-\(safeLabel)", isDirectory: true)
    var options = BenchOptions(repository: root, runDirectory: runDirectory)
    options.items = items
    options.scenarios = scenarios
    options.memoryScenarios = memoryScenarios
    options.engine = engine
    options.relay = [URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath().path, "mcp-relay"]
    options.incrementalSpan = span * 60
    options.classifierModel = classifier
    options.readClassification = !noReadClassification
    options.driver = driver
    // 压力实验在子进程里运行（评测方法 2，docs/benchmark.md §7.7）：子进程就是这个可执行文件的 stress-worker 子命令。
    options.stressWorker = StressWorker(
        executable: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
    )
    if let qaArg { options.qa = QAOptions(answer: qaModel(qaArg), judge: qaModel(judgeArg ?? "opus")) }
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
            "classifier": classifier.map { "claude-code:\($0)" } ?? "none",
            "readClassification": engine.map { if case .claudeCode = $0 { return noReadClassification ? "off" : "on" } else { return "off（本机引擎没有合格的分类器）" } } ?? "n/a",
        ])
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
    guard args.count == 1 else { fail("用法：amai-bench probe <场景.json> [--mode perception|direct]") }
    do { try await ScenarioProbe.run(path(args[0]), mode: mode) } catch { fail("\(error)") }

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

case "mcp-relay":
    guard args.count >= 2 else { fail("用法：amai-bench mcp-relay <套接字> <令牌>") }
    exit(BenchmarkRelay.run(socketPath: args[0], token: args[1]))

case "legacy":
    guard let sub = args.first else { print(legacyUsage); exit(1) }
    args.removeFirst()
    await runLegacy(sub)

default:
    print(usage)
    exit(1)
}
