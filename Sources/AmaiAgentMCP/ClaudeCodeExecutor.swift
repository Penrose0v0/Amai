import AmaiAgent
import AmaiCore
import Foundation
import os

/// Claude Code CLI（`claude -p`）作为 Agent Runtime（方案 §5.6）。
///
/// - 关闭 CLI 的全部内置工具（`--tools ""`），只连接这次运行的内部 MCP 入口；不加载用户的 MCP、设置、钩子、技能与斜杠命令；
///   工作目录是一个新建的空目录；不保存会话。
/// - 所有工具调用都经过 `AgentRunHost`：参数校验、预算、写入审计与原生循环相同。
/// - 每条 assistant 消息算一步：第一次看到这条消息时 `beginStep`，宿主要求停止就结束子进程；用量取这条消息最后报告的 usage。
/// - 内容会离开本机（Anthropic），访问主体是 `.cloudEngine`：存储层要求有用户选定这个引擎时写下的授权。
/// - 子进程的环境只保留基本变量，不传 `ANTHROPIC_API_KEY`（`-p` 模式下有 Key 会改用 API 计费）。
public struct ClaudeCodeExecutor: AgentExecutor {
    public let identifier = "claude-code"
    public let executable: URL
    /// `claude --model` 的取值（如 `opus`、`sonnet`）。
    public let model: String
    public let principalName: String
    /// 转接进程：可执行文件与它的子命令（`[<可执行文件>, "mcp-relay"]`）。CLI 以 stdio 启动它。
    public let relay: [String]
    /// 全部调用都已回复之后，CLI 仍在等工具结果超过这么久，就认为回复没有送达。
    /// CLI 约每 30 秒报告一次 `tool_progress`，所以实际在 120–150 秒之间判定。
    public var undeliveredReplyLimit: Duration = .seconds(120)

    public init(executable: URL, model: String, relay: [String], principalName: String = "claude-code") {
        self.executable = executable
        self.model = model
        self.relay = relay
        self.principalName = principalName
    }

    public var modelIdentifier: String { "claude-code:\(model)" }
    public var capabilities: AgentCapabilities {
        AgentCapabilities(supportsImageToolResults: false, runsOnDevice: false, sendsDataOffDevice: true)
    }

    public func run(_ request: AgentRunRequest, onEvent: AgentEventHandler?) async -> AgentResult {
        let host = AgentRunHost(request: request, executor: self, onEvent: onEvent)
        let endpoint: InternalMCPEndpoint
        do {
            endpoint = try InternalMCPEndpoint(host: host)
        } catch {
            return await host.finish(.failed, failure: .executorError, errorType: "InternalMCPEndpoint")
        }
        endpoint.start()
        defer { Task { await endpoint.stop() } }

        let workdir = FileManager.default.temporaryDirectory.appendingPathComponent("amai-claude-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workdir) }

        let config: [String: Any] = ["mcpServers": ["amai": [
            "type": "stdio", "command": relay[0], "args": Array(relay.dropFirst()) + [endpoint.socketPath, endpoint.token],
        ]]]
        let configJSON = String(decoding: (try? JSONSerialization.data(withJSONObject: config)) ?? Data(), as: UTF8.self)
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = workdir
        process.environment = Self.environment(executable: executable)
        process.arguments = [
            "-p", "--output-format", "stream-json", "--verbose",
            "--model", model,
            "--system-prompt", request.effectiveSystemPrompt,
            "--tools", "",
            "--mcp-config", configJSON, "--strict-mcp-config",
            "--allowedTools", "mcp__amai",
            "--permission-mode", "dontAsk",
            "--no-session-persistence", "--setting-sources", "project", "--disable-slash-commands",
        ]
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        // 退出用终止回调等待，不在异步上下文里同步阻塞（`waitUntilExit` 在这里会卡住）。
        let exited = ProcessExit()
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            host.trace("process.launch_failed")
            return await host.finish(.failed, failure: .executorError, errorType: "ProcessLaunch")
        }
        host.trace("process.launched", "pid=\(process.processIdentifier) model=\(model)")
        // stderr 一直读掉（内容不进任何记录，只计字节数）：写满管道的缓冲区会让子进程卡住。
        let stderrBytes = OSAllocatedUnfairLock(initialState: 0)
        let drain = Thread {
            while true {
                let chunk = stderr.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                stderrBytes.withLock { $0 += chunk.count }
            }
        }
        drain.start()
        stdin.fileHandleForWriting.write(Data(request.task.utf8))
        try? stdin.fileHandleForWriting.close()

        // 墙钟上限与取消：到时结束子进程。
        let deadline = await host.remainingWallClock
        let watchdog = Task {
            try? await Deadline.sleep(for: deadline)
            if !Task.isCancelled, process.isRunning {
                host.trace("watchdog.terminate", "wallclock")
                process.terminate()
            }
        }
        defer { watchdog.cancel() }
        // 长时间没有任何进展（流里没有新事件、宿主也没有记下事件）时，每分钟记一次在等什么：
        // 上一条事件是什么、有没有工具在执行或排队、子进程是否还活着、stderr 有多少字节。
        let stallMonitor = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.stallReportInterval)
                if Task.isCancelled { break }
                let (seconds, kind) = host.sinceLastTrace
                guard seconds >= Self.stallReportInterval.secondsValue - 1 else { continue }
                let slot = await host.toolSlotState
                host.trace(
                    "stall",
                    "idle=\(Int(seconds))s after=\(kind) toolRunning=\(slot.running) queued=\(slot.waiting) alive=\(process.isRunning) stderrBytes=\(stderrBytes.withLock { $0 })"
                )
            }
        }
        defer { stallMonitor.cancel() }

        var parser = StreamParser(allowedWords: Self.diagnosticWords(request.tools))
        var stop: AgentStop?
        var undelivered = false
        var lastText = ""
        do {
            for try await line in stdout.fileHandleForReading.bytes.lines {
                if Task.isCancelled { host.trace("process.terminate", "cancelled"); process.terminate(); break }
                for event in parser.consume(line) {
                    switch event {
                    case .newMessage:
                        if let previous = parser.takeCommittedUsage() { await host.recordUsage(previous) }
                        if let refused = await host.beginStep() {
                            stop = refused
                            host.trace("process.terminate", "host_stop=\(refused.status.rawValue)")
                            process.terminate()
                        }
                    case .text(let text):
                        lastText = text
                    case .result:
                        break
                    case .toolProgress:
                        // 内部入口已经回复了全部调用、没有工具在执行，CLI 却还在等工具结果：回复没有送达
                        //（2026-11-28 的交错写入就是这样）。不再等到墙钟上限，结束并记为执行器故障。
                        let (seconds, kind) = host.sinceLastTrace
                        guard kind == "mcp.call_replied", seconds >= undeliveredReplyLimit.secondsValue else { break }
                        let slot = await host.toolSlotState
                        guard !slot.running, slot.waiting == 0 else { break }
                        host.trace("process.terminate", "tool results not delivered for \(Int(seconds))s")
                        undelivered = true
                        process.terminate()
                    case .trace(let kind, let detail):
                        host.trace(kind, detail)
                    }
                }
                if stop != nil || undelivered { break }
            }
            host.trace("stream.eof")
        } catch {
            host.trace("stream.error", String(describing: type(of: error)))
        }
        if let last = parser.takeFinalUsage() { await host.recordUsage(last) }
        // 输出结束后最多等 10 秒；还没退出就强制结束。
        if !(await exited.wait(timeout: .seconds(10))) {
            host.trace("process.kill", "no exit 10s after eof")
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            _ = await exited.wait(timeout: .seconds(5))
        }
        host.trace(
            "process.exited",
            process.isRunning ? "still running" : "status=\(process.terminationStatus) reason=\(process.terminationReason == .uncaughtSignal ? "signal" : "exit") stderrBytes=\(stderrBytes.withLock { $0 })"
        )

        if Task.isCancelled { return await host.finish(.cancelled, summary: lastText) }
        if let stop { return await host.finish(stop, summary: lastText) }
        if undelivered { return await host.finish(.failed, failure: .executorError, errorType: "ToolResultNotDelivered", summary: lastText) }
        if let refused = await host.checkpoint() { return await host.finish(refused, summary: lastText) }
        switch parser.resultSubtype {
        case "success":
            return await host.finish(.completed, summary: lastText)
        case "error_max_turns":
            return await host.finish(.maxSteps, summary: lastText)
        default:
            return await host.finish(.failed, failure: .modelError, errorType: parser.resultSubtype ?? "NoResult", summary: lastText)
        }
    }

    /// 多久没有进展就记一次 `stall`。
    static let stallReportInterval: Duration = .seconds(60)


    /// 校验错误里常见的类别词，加上这次运行全部工具的名称与参数名。
    static let validationWords: Set<String> = [
        "InputValidationError", "required", "too_big", "too_small", "invalid_type", "invalid_enum_value", "invalid_string",
        "maxItems", "minItems", "maxLength", "minLength", "maximum", "minimum", "enum", "expected", "received",
        "string", "number", "integer", "array", "object", "boolean", "undefined", "null", "unrecognized_keys",
        "missing", "invalid", "unexpected", "type", "format", "length", "items", "long", "short", "exceeds",
        // CLI 解析工具参数失败时的说明（"JSON parse failed"，模型给的参数不是合法的 JSON）。
        "json", "parse", "parsed", "failed", "valid", "you", "sent", "first", "bytes",
    ]

    static func diagnosticWords(_ catalog: ToolCatalog) -> Set<String> {
        var words = validationWords
        for tool in catalog.tools {
            words.insert(tool.name)
            guard let schema = try? JSONSerialization.jsonObject(with: Data(tool.parametersJSON.utf8)) as? [String: Any],
                  let properties = schema["properties"] as? [String: Any]
            else { continue }
            words.formUnion(properties.keys)
        }
        return words
    }

    static func environment(executable: URL, parent: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] {
            if let value = parent[key] { env[key] = value }
        }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        env["PATH"] = "\(executable.deletingLastPathComponent().path):/usr/bin:/bin:/usr/sbin:/sbin"
        return env
    }

    /// `--output-format stream-json` 的解析。同一条 assistant 消息可能分成几行（每个内容块一行），按消息 id 合并；
    /// 用量取这条消息最后报告的值。Anthropic 的 `input_tokens` 不含缓存部分：输入合计 = input + cache_creation + cache_read。
    struct StreamParser {
        /// `trace`：只用于诊断的结构信息（事件种类、工具名、子类型、状态码），见 `AgentTraceEvent`。
        /// `toolProgress`：CLI 还在等某个工具的结果（每隔一段时间报告一次）。不进时间线，免得淹没其他事件。
        enum Event { case newMessage, text(String), result, toolProgress, trace(String, String?) }

        /// 工具出错时，错误文字里可以进时间线的词：工具的参数名与校验类别（见 `diagnosticWords`）。其余一律不记。
        var allowedWords: Set<String> = []
        private var currentId: String?
        private var currentUsage: ChatUsage?
        private var committed: ChatUsage?
        private(set) var resultSubtype: String?

        mutating func consume(_ line: String) -> [Event] {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["type"] as? String
            else { return [] }
            switch type {
            case "assistant":
                guard let message = object["message"] as? [String: Any] else { return [] }
                var events: [Event] = []
                let id = message["id"] as? String ?? UUID().uuidString
                if id != currentId {
                    if currentUsage != nil { committed = currentUsage }
                    currentId = id
                    currentUsage = nil
                    events.append(.newMessage)
                }
                if let usage = message["usage"] as? [String: Any] { currentUsage = Self.usage(usage) }
                var blocks: [String] = []
                for block in message["content"] as? [[String: Any]] ?? [] {
                    let blockType = block["type"] as? String ?? "?"
                    if blockType == "text", let text = block["text"] as? String, !text.isEmpty { events.append(.text(text)) }
                    // 工具名来自目录（mcp__amai__<工具>），不是模型自由输出的内容；其他块只记类型。
                    if blockType == "tool_use", let name = block["name"] as? String {
                        blocks.append("tool_use:" + Self.toolName(name))
                    } else {
                        blocks.append(blockType)
                    }
                }
                let stopReason = message["stop_reason"] as? String
                events.append(.trace("stream.assistant", "msg=\(id.suffix(6)) \(blocks.joined(separator: ","))\(stopReason.map { " stop=\($0)" } ?? "")"))
                return events
            case "user":
                // CLI 把工具结果作为 user 消息回传给模型：说明 CLI 收到了内部 MCP 入口的回复。
                let content = (object["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                let results = content.filter { $0["type"] as? String == "tool_result" }
                let failed = results.filter { $0["is_error"] as? Bool == true }
                var detail = "tool_results=\(results.count) errors=\(failed.count)"
                // 出错的原因（多半是 CLI 自己按 schema 拒绝了参数，调用没有到达 Amai）：只取白名单里的词。
                let words = failed.flatMap { Self.words(in: Self.text(of: $0["content"]), allowed: allowedWords) }
                if !words.isEmpty { detail += " reason=" + words.joined(separator: ",") }
                // 错误文字的形状：白名单里的词原样，其余的词、数字、文字都换成占位符，只留标点与结构。
                if let first = failed.first { detail += " shape=" + Self.shape(of: Self.text(of: first["content"]), allowed: allowedWords) }
                return [.trace("stream.user", detail)]
            case "system":
                let subtype = object["subtype"] as? String ?? "?"
                var parts = ["subtype=\(subtype)"]
                // api_retry：CLI 正在重试 API 请求（过载、限流、鉴权、网络）。只记次数、状态码与错误类别。
                for key in ["attempt", "max_retries", "retry_delay_ms", "error_status"] {
                    if let value = object[key] as? Int { parts.append("\(key)=\(value)") }
                }
                if let error = object["error"] as? String, error.count <= 48 { parts.append("error=\(error)") }
                if subtype == "init", let servers = object["mcp_servers"] as? [[String: Any]] {
                    parts.append("mcp=" + servers.map { "\($0["name"] as? String ?? "?"):\($0["status"] as? String ?? "?")" }.joined(separator: ","))
                }
                return [.trace("stream.system", parts.joined(separator: " "))]
            case "result":
                resultSubtype = object["subtype"] as? String
                let isError = object["is_error"] as? Bool ?? false
                let turns = object["num_turns"] as? Int
                return [.result, .trace("stream.result", "subtype=\(resultSubtype ?? "?") is_error=\(isError)\(turns.map { " turns=\($0)" } ?? "")")]
            case "tool_progress":
                return [.toolProgress]
            default:
                return [.trace("stream.other", String(type.prefix(32)))]
            }
        }

        /// `mcp__amai__get_overview` → `get_overview`。
        static func text(of content: Any?) -> String {
            if let text = content as? String { return text }
            let blocks = content as? [[String: Any]] ?? []
            return blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        }

        /// 按出现顺序取出白名单里的词（不分大小写，记成小写；去重，最多 16 个）。
        static func words(in text: String, allowed: Set<String>) -> [String] {
            let allowed = Set(allowed.map { $0.lowercased() })
            var seen: [String] = []
            for token in text.split(whereSeparator: { !($0.isLetter && $0.isASCII) && $0 != "_" }) {
                let word = token.lowercased()
                if allowed.contains(word), !seen.contains(word) { seen.append(word) }
                if seen.count >= 16 { break }
            }
            return seen
        }

        /// 错误文字的形状（前 300 个字符）：白名单里的词原样保留（小写），其他 ASCII 词记为 `w`，数字串记为 `9`，
        /// 其他文字（中日文等）每串记为 `字`，空白压成一个空格，标点保留。看得出错误的结构，看不出内容。
        static func shape(of text: String, allowed: Set<String>) -> String {
            let allowed = Set(allowed.map { $0.lowercased() })
            var out = ""
            var word = ""
            var kind = 0  // 0 无，1 ASCII 词，2 数字，3 其他文字
            func flush() {
                switch kind {
                case 1: out += allowed.contains(word.lowercased()) ? word.lowercased() : "w"
                case 2: out += "9"
                case 3: out += "字"
                default: break
                }
                word = ""
                kind = 0
            }
            for character in text.prefix(300) {
                let next: Int
                if character.isASCII, character.isLetter || character == "_" { next = 1 }
                else if character.isASCII, character.isNumber { next = character.isNumber && kind == 1 ? 1 : 2 }
                else if character.isLetter || character.isNumber { next = 3 }
                else { next = 0 }
                if next != kind { flush() }
                if next == 0 {
                    if character.isWhitespace { if !out.hasSuffix(" ") { out += " " } } else { out.append(character) }
                } else {
                    kind = next
                    word.append(character)
                }
            }
            flush()
            return out.replacingOccurrences(of: "\n", with: " ")
        }

        /// 只保留小写字母、数字与下划线（目录里的工具名都是这种形式），其他的记为占位名，免得模型编造的名称带出内容。
        static func toolName(_ name: String) -> String {
            let bare = name.hasPrefix("mcp__amai__") ? String(name.dropFirst("mcp__amai__".count)) : name
            let plain = (1...48).contains(bare.utf8.count) && bare.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F }
            return plain ? bare : AgentEvent.unknownToolName
        }

        mutating func takeCommittedUsage() -> ChatUsage? {
            defer { committed = nil }
            return committed
        }

        mutating func takeFinalUsage() -> ChatUsage? {
            defer { currentUsage = nil }
            return currentUsage
        }

        static func usage(_ object: [String: Any]) -> ChatUsage {
            let input = object["input_tokens"] as? Int ?? 0
            let creation = object["cache_creation_input_tokens"] as? Int ?? 0
            let read = object["cache_read_input_tokens"] as? Int ?? 0
            return ChatUsage(inputTokens: input + creation + read, outputTokens: object["output_tokens"] as? Int ?? 0, cachedInputTokens: read)
        }
    }
}

/// 子进程退出的信号：终止回调里 `signal()`，异步一侧带时限地等。
final class ProcessExit: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func signal() {
        let pending = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            done = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in pending { waiter.resume(returning: true) }
    }

    /// 退出了返回 true；到时限仍没有退出返回 false。
    func wait(timeout: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let already = self.lock.withLock { () -> Bool in
                        if self.done { return true }
                        self.waiters.append(continuation)
                        return false
                    }
                    if already { continuation.resume(returning: true) }
                }
            }
            group.addTask {
                try? await Deadline.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            if !first { self.signal() }  // 让还在等的那一支结束（它返回的 true 被丢弃）。
            group.cancelAll()
            return first
        }
    }
}


extension Duration {
    var secondsValue: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
