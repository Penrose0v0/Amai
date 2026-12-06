import AmaiAgent
import AmaiAgentMCP
import AmaiCloud
import AmaiCore
#if canImport(AmaiInference)
import AmaiInference
#endif
import AmaiMemoryAgent
import AmaiPrivacy
import AmaiStore
import Foundation

// amai-agent：记忆生成 Agent 的影子运行（重构 P5、E8）。
//
//   amai-agent synth --store <新目录> [--scenario attribution --variant ocr|window | --scenario session]
//                                          合成的一个上午（不含任何真实数据），经与真实采集相同的脱敏与 L4 检测写入；
//                                          attribution 是 E12 归属与状态判断的场景（两种感知能力各一份）
//   amai-agent shadow --store <目录> --from <时间> --to <时间> [--mode incremental|day_close]
//                     [--executor mlx|claude] [--model <MLX 模型标签 | claude 的模型名>] [--language zh|en|ja]
//                     [--max-steps N] [--trace] [--trace-evidence] [--allow-real-data] [--read-classification]
//                                          --trace-evidence：排查用，只在合成数据库上生效，原样列出模型给出的证据引用
//                                          --read-classification：与 App 相同，运行中读到的未分类数据交给同一个 Claude 模型分类
//   amai-agent privacy-class-eval --model <MLX 模型标签> [--text-model] [--windows-per-batch n] [--blocks-per-batch n] …
//                                           E11：本机 MLX 模型做 L0–L3 分类的评测（只用合成数据集；占用 GPU，先征得同意）
//   amai-agent mcp-relay <套接字> <令牌>    内部 MCP 入口的转接进程（由 claude -p 启动，不直接使用）
//
// - 只在**隔离的**主数据库上运行：拒绝 Application Support 里的正式数据库。
// - `--executor claude` 把感知数据发给 Anthropic（经本机的 Claude Code）：只允许用在 `synth` 建出来的合成数据库上；
//   用在真实数据上必须显式加 `--allow-real-data`（用户另行授权之后）。`--executor mlx`（缺省）只在本机运行。
// - 输出只有数量（状态、步数、token、写入次数与拒绝原因的分布、新建的活动与记忆条数、耗时），不输出任何内容。
//   `--trace` 另外列出每次工具调用的工具名、参数的键与参数校验的问题（字段名与类型），同样不含值。
//   想看写了什么，用 Amai 的界面或 `amai-store` 打开那个临时目录。

@MainActor
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("amai-agent: \(message)\n".utf8))
    exit(2)
}

@MainActor
func value(_ name: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

@MainActor
func parseTime(_ text: String) -> Date? {
    let iso = ISO8601DateFormatter()
    if let date = iso.date(from: text) { return date }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    for pattern in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
        formatter.dateFormat = pattern
        if let date = formatter.date(from: text) { return date }
    }
    return nil
}

/// 记下发给模型的最后一个请求，事后只取出结构信息（工具名、参数的键、参数校验的问题），不取任何内容。
final class TracingChatModel: ChatModel, @unchecked Sendable {
    let base: any ChatModel
    private let lock = NSLock()
    private var last: ChatRequest?

    init(_ base: any ChatModel) { self.base = base }

    var identifier: String { base.identifier }
    var sendsDataOffDevice: Bool { base.sendsDataOffDevice }
    var supportsImages: Bool { base.supportsImages }
    var supportsTools: Bool { base.supportsTools }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        lock.withLock { last = request }
        return base.stream(request)
    }

    /// 排查证据引用的问题用（只允许在合成数据库上）：每次带 `evidence` 的调用给出的引用原样列出，
    /// 以及感知概览返回的前几行（模型就是照着它来引用的）。
    func evidenceTrace() -> [String] {
        guard let messages = lock.withLock({ last?.messages }) else { return [] }
        var lines: [String] = []
        var overviewShown = false
        var names: [String: String] = [:]
        for message in messages {
            switch message.role {
            case .assistant:
                for call in message.toolCalls {
                    names[call.id] = call.name
                    if let evidence = call.arguments["evidence"] { lines.append("  \(call.name) evidence=\(evidence)") }
                }
            case .tool:
                if !overviewShown, let id = message.toolCallId, names[id] == "get_perception_overview" {
                    overviewShown = true
                    lines.append("  get_perception_overview 的结果（前 900 个字符）：")
                    lines.append("    " + String(message.text.prefix(900)).replacingOccurrences(of: "\n", with: "\n    "))
                }
            case .user:
                break
            }
        }
        return lines
    }

    /// 每次工具调用一行：工具名、参数的键（不含值）；参数校验失败时附上问题（字段名与类型，不含值）。
    func trace() -> [String] {
        guard let messages = lock.withLock({ last?.messages }) else { return [] }
        var lines: [String] = []
        var pending: [String: String] = [:]
        for message in messages {
            switch message.role {
            case .assistant:
                for call in message.toolCalls {
                    let keys = call.arguments.keys.sorted().joined(separator: ",")
                    pending[call.id] = "\(call.name)(\(keys))"
                }
            case .tool:
                guard let id = message.toolCallId, let call = pending[id] else { continue }
                let problems = message.text.split(separator: "\n").filter { $0.hasPrefix("- ") || $0.contains("参数不是合法的 JSON") || $0.contains("参数必须是一个 JSON 对象") }
                lines.append(problems.isEmpty ? call : call + "  ✗ " + problems.joined(separator: " "))
            case .user:
                break
            }
        }
        return lines
    }
}

/// 影子运行只允许用在正式数据目录之外。
func isProductionStore(_ url: URL) -> Bool {
    guard let production = try? AmaiPaths.standard().root.standardizedFileURL.resolvingSymlinksInPath().path else { return false }
    let path = url.standardizedFileURL.resolvingSymlinksInPath().path
    return path == production || path.hasPrefix(production + "/")
}

@MainActor
func shadow(_ arguments: [String]) async {
    guard let storeText = value("--store", in: arguments) else { fail("--store <目录> 是必需的") }
    let store = URL(fileURLWithPath: (storeText as NSString).expandingTildeInPath, isDirectory: true)
    if isProductionStore(store) { fail("拒绝在正式数据目录上做影子运行：先用 amai-store ingest --store <临时目录> 建一份") }
    guard FileManager.default.fileExists(atPath: store.appendingPathComponent("amai.sqlite").path) else {
        fail("\(store.path) 里没有 amai.sqlite")
    }
    guard let fromText = value("--from", in: arguments), let from = parseTime(fromText),
          let toText = value("--to", in: arguments), let to = parseTime(toText), to > from
    else { fail("--from / --to 需要可识别的时间，且 to 晚于 from") }
    let mode = GenerationMode(rawValue: value("--mode", in: arguments) ?? "incremental") ?? .incremental
    let useClaude = value("--executor", in: arguments) == "claude"
    let synthetic = FileManager.default.fileExists(atPath: store.appendingPathComponent(SyntheticMorning.marker).path)
    if useClaude, !synthetic, !arguments.contains("--allow-real-data") {
        fail("--executor claude 会把感知数据发给 Anthropic：只允许用在 amai-agent synth 建的合成数据库上（真实数据需要用户授权后加 --allow-real-data）")
    }
    let language: MemoryLanguage = switch value("--language", in: arguments) {
    case "en": .en
    case "ja": .ja
    default: .zhHans
    }

    let database: AmaiDatabase
    do {
        database = try AmaiDatabase(directory: store)
    } catch {
        fail("打不开数据库：\(type(of: error))")
    }
    let model: TracingChatModel?
    let executor: any AgentExecutor
    if useClaude {
        guard let claude = ["/usr/local/bin/claude", "/opt/homebrew/bin/claude"].map(URL.init(fileURLWithPath:))
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) ?? locateClaude()
        else { fail("找不到 claude") }
        let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        executor = ClaudeCodeExecutor(executable: claude, model: value("--model", in: arguments) ?? "opus", relay: [selfPath, "mcp-relay"])
        model = nil
        // 存储层要求有"用户选定了这个云端引擎"的授权才让它读。合成数据库直接写下；
        // 真实数据库只有在用户授权、命令行显式给出 --allow-real-data 时才写下。
        if synthetic || arguments.contains("--allow-real-data") {
            do { try await database.authorizeCloudEngine(executor.principalName) } catch { fail("写不进授权：\(type(of: error))") }
        }
    } else {
        #if canImport(AmaiInference)
        let tag = value("--model", in: arguments) ?? LocalInferenceBackend.largeModelTag
        guard LocalInferenceBackend.isInstalled(tag: tag) else { fail("本机没有模型 \(tag)") }
        let traced = TracingChatModel(MLXChatModel(modelTag: tag, priority: .background))
        model = traced
        executor = NativeLoopExecutor(model: traced)
        #else
        // 只编了 Claude 执行器的构建（不链接 MLX，评测时减轻构建负担）。
        fail("这个构建不含本机模型：用 --executor claude")
        #endif
    }
    var configuration = MemoryGenerationTask.Configuration()
    if let steps = value("--max-steps", in: arguments).flatMap(Int.init) {
        configuration.incrementalBudgets.maxSteps = steps
        configuration.dayCloseBudgets.maxSteps = steps
        configuration.peopleBudgets.maxSteps = steps
    }
    if arguments.contains("--read-classification") {
        guard useClaude else { fail("--read-classification 只配合 --executor claude") }
        var config = ConsolidationModelConfiguration()
        config.mode = .claudeCode
        config.claudeCodeModel = value("--model", in: arguments) ?? "opus"
        guard case .available(let resolved) = MemoryEngineClassifierFactory.make(config, context: .init(keychain: KeychainStore())) else {
            fail("分类器不可用")
        }
        if let name = resolved.principalName {
            do { try await database.authorizeCloudEngine(name) } catch { fail("写不进分类器的授权：\(type(of: error))") }
        }
        let service = PrivacyClassificationService(store: database) { .available(resolved) }
        configuration.readClassification = ReadClassification(
            observations: { await service.classify(observations: $0, trigger: "memory-agent:read", principal: nil) },
            blocks: { await service.classify(blocks: $0, trigger: "memory-agent:overview") }
        )
    }
    let task = MemoryGenerationTask(database: database, executor: executor, language: language, configuration: configuration)
    let before = (try? await database.derivedStatistics()) ?? DerivedStatistics()
    let started = Date()
    let outcome: MemoryGenerationOutcome
    do {
        outcome = try await task.run(GenerationRun(mode: mode, start: from, end: to))
    } catch {
        fail("运行失败：\(type(of: error))")
    }
    let after = (try? await database.derivedStatistics()) ?? DerivedStatistics()
    let writes = (try? await database.runWrites(runId: outcome.runID, as: .owner)) ?? []
    var reasons: [String: Int] = [:]
    for write in writes where !write.accepted { reasons[write.rejectReason ?? "rejected", default: 0] += 1 }
    let record = outcome.result.record
    // 执行器正常结束、但任务没做完时，把原因（稳定的代码）写在状态后面。
    let incompleteNote: String =
        if outcome.result.status == .completed, case .incomplete(let reason) = outcome.completion {
            "（模型自己结束了，但没有做完：\(reason.rawValue)）"
        } else { "" }
    var lines = [
        "run \(outcome.runID)",
        "executor \(executor.identifier) · model \(executor.modelIdentifier) · mode \(mode.rawValue) · \(Int(Date().timeIntervalSince(started))) s",
        "status \(outcome.statusLabel)\(incompleteNote) · steps \(record.steps) · tool calls \(record.toolCalls)",
        "tokens in \(record.usage.inputTokens) / out \(record.usage.outputTokens)",
        "writes accepted \(outcome.writesAccepted) · rejected \(outcome.writesRejected)",
        "activities \(before.activities) → \(after.activities) · memories \(before.memories) → \(after.memories) · links \(before.links) → \(after.links)",
        "people \(before.people) → \(after.people) · person links \(before.personLinks) → \(after.personLinks)",
    ]
    // 只在合成数据库上打印内容：人物、关联与合并建议。
    if arguments.contains("--print-people"), synthetic {
        lines += (try? await SyntheticPeople.report(database)) ?? ["（读不出人物）"]
    }
    if !reasons.isEmpty {
        lines.append("rejections " + reasons.sorted { $0.value > $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
    }
    let invalid = record.toolStats.values.reduce(0) { $0 + $1.invalid } + record.unknownToolCalls
    lines.append("invalid tool calls \(invalid) · unknown tools \(record.unknownToolCalls)")
    lines.append("stop \(record.status.rawValue)\(record.failure.map { " (\($0.rawValue))" } ?? "") · stalled rounds \(record.stalledRounds) · model retries \(record.modelRetries) · truncated results \(record.truncatedToolResults)")
    if arguments.contains("--trace") {
        // 逐步：这一轮的输入 / 缓存命中 / 输出 token，以及每次工具调用的结局与交给模型的结果字符数。只有数量。
        lines.append("steps（输入 token / 其中缓存命中 / 输出 token；工具：结局，结果字符数）：")
        for step in record.stepTrace {
            let tools = step.toolCalls.map { call in
                "\(call.tool) \(call.outcome.rawValue)\(call.rejectReason.map { "(\($0))" } ?? "") \(call.resultCharacters)c"
            }.joined(separator: "; ")
            lines.append("  #\(step.step) in \(step.inputTokens) / cached \(step.cachedInputTokens) / out \(step.outputTokens) · \(tools.isEmpty ? "（没有工具调用）" : tools)")
        }
        if !record.executorTrace.isEmpty {
            lines.append("events（执行器、内部 MCP 与工具的时间线；只有结构信息）：")
            lines += record.executorTrace.map { "  +\($0.ms)ms \($0.kind) \($0.detail ?? "")" }
        }
        if let model {
            lines.append("calls（工具名与参数的键；不含值）：")
            lines += model.trace().map { "  " + $0 }
            // 证据引用的原样内容：只在合成数据库上给（那里没有任何真实内容）。
            if arguments.contains("--trace-evidence"), synthetic {
                lines.append("evidence（合成数据；模型给出的证据引用原样）：")
                lines += model.evidenceTrace()
            }
        }
    }
    // 模型结束时说的话：只在合成数据库上给，用来看"没有调用工具就结束"的运行到底说了什么。
    if arguments.contains("--trace-evidence"), synthetic {
        lines.append("summary（合成数据；模型结束时的文字，前 600 个字符）：")
        lines.append("  " + String(outcome.result.summary.prefix(600)).replacingOccurrences(of: "\n", with: "\n  "))
    }
    print(lines.joined(separator: "\n"))
}

@MainActor
func locateClaude() -> URL? {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let candidates = [home.appendingPathComponent(".local/bin/claude"), home.appendingPathComponent(".claude/local/claude")]
    if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) { return found }
    // nvm 等装在用户目录里的 node 版本。
    let nvm = home.appendingPathComponent(".nvm/versions/node")
    let versions = (try? FileManager.default.contentsOfDirectory(atPath: nvm.path)) ?? []
    return versions.sorted().reversed().map { nvm.appendingPathComponent("\($0)/bin/claude") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }
}

@MainActor
func synth(_ arguments: [String]) async {
    guard let storeText = value("--store", in: arguments) else { fail("--store <新目录> 是必需的") }
    let store = URL(fileURLWithPath: (storeText as NSString).expandingTildeInPath, isDirectory: true)
    if isProductionStore(store) { fail("拒绝写进正式数据目录") }
    if FileManager.default.fileExists(atPath: store.appendingPathComponent("amai.sqlite").path) { fail("\(store.path) 里已经有数据库") }
    if value("--scenario", in: arguments) == "session" {
        // 时间线粒度：同一个项目连续两小时、六件具体的事（期望的切分见 SyntheticSession.gold）。
        do {
            let built = try await SyntheticSession.build(at: store)
            print("synthetic store \(store.path) · scenario session")
            print("captures \(built.captures) · observations \(built.observations)")
            print("range 2026-10-20T14:00:00+09:00 – 2026-10-20T16:00:00+09:00")
        } catch {
            fail("写入失败：\(error)")
        }
        return
    }
    if value("--scenario", in: arguments) == "people" {
        // ADR-0016：一批没有证据关联的已有记忆，用来检验"识别人物"运行（期望的结果见 SyntheticPeople）。
        do {
            let count = try await SyntheticPeople.build(at: store)
            print("synthetic store \(store.path) · scenario people")
            print("memories \(count)")
            print("run with: amai-agent shadow --store … --mode people --from '2026-10-19 09:00' --to '2026-10-19 09:01' --executor claude --print-people")
        } catch {
            fail("写入失败：\(error)")
        }
        return
    }
    if value("--scenario", in: arguments) == "attribution" {
        // E11：归属与状态判断。--variant ocr（整屏识别，旧缓冲的能力）| window（窗口级 + 辅助功能 + 键盘时间）。
        guard let variant = SyntheticAttribution.Variant(rawValue: value("--variant", in: arguments) ?? "") else {
            fail("--variant ocr|window 是必需的")
        }
        do {
            let built = try await SyntheticAttribution.build(at: store, variant: variant)
            print("synthetic store \(store.path) · scenario attribution · variant \(variant.rawValue)")
            print("captures \(built.captures) · observations \(built.observations)")
            print("range 2026-10-20T14:00:00+09:00 – 2026-10-20T15:00:00+09:00")
        } catch {
            fail("写入失败：\(error)")
        }
        return
    }
    do {
        let built = try await SyntheticMorning.build(at: store)
        let formatter = DateFormatter()
        formatter.timeZone = SyntheticMorning.timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXX"
        print("synthetic store \(store.path)")
        print("captures \(built.captures) · observations \(built.observations)")
        print("range \(formatter.string(from: SyntheticMorning.start)) – \(formatter.string(from: SyntheticMorning.start.addingTimeInterval(110 * 60)))")
    } catch {
        fail("写入失败：\(type(of: error))")
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "shadow":
    await shadow(Array(arguments.dropFirst()))
case "synth":
    await synth(Array(arguments.dropFirst()))
case "token-probe":
    let rest = Array(arguments.dropFirst())
    guard let storeText = value("--store", in: rest) else { fail("--store <合成数据库> 是必需的") }
    let store = URL(fileURLWithPath: (storeText as NSString).expandingTildeInPath, isDirectory: true)
    guard FileManager.default.fileExists(atPath: store.appendingPathComponent(SyntheticMorning.marker).path) else { fail("只在合成数据库上探测") }
    guard let claude = locateClaude() else { fail("找不到 claude") }
    await TokenProbe.run(
        store: store, claude: claude, model: value("--model", in: rest) ?? "opus",
        relay: [URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path, "mcp-relay"]
    )
case "privacy-class-eval":
    await privacyClassEval(Array(arguments.dropFirst()))
case "mcp-relay":
    guard arguments.count >= 3 else { fail("用法：amai-agent mcp-relay <套接字> <令牌>") }
    exit(InternalMCPRelay.run(socketPath: arguments[1], token: arguments[2]))
default:
    fail("用法：amai-agent shadow --store <临时目录> --from <时间> --to <时间> [--mode incremental|day_close] [--model <MLX 模型>] [--language zh|en|ja] [--max-steps N]")
}
