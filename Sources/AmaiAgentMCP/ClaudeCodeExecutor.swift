import AmaiAgent
import AmaiCore
import Foundation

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
            return await host.finish(.failed, failure: .executorError, errorType: "ProcessLaunch")
        }
        // stderr 一直读掉丢弃（不含在任何记录里）：写满管道的缓冲区会让子进程卡住。
        let drain = Thread {
            while !stderr.fileHandleForReading.availableData.isEmpty {}
        }
        drain.start()
        stdin.fileHandleForWriting.write(Data(request.task.utf8))
        try? stdin.fileHandleForWriting.close()

        // 墙钟上限与取消：到时结束子进程。
        let deadline = await host.remainingWallClock
        let watchdog = Task {
            try? await Task.sleep(for: deadline)
            if !Task.isCancelled, process.isRunning { process.terminate() }
        }
        defer { watchdog.cancel() }

        var parser = StreamParser()
        var stop: AgentStop?
        var lastText = ""
        do {
            for try await line in stdout.fileHandleForReading.bytes.lines {
                if Task.isCancelled { process.terminate(); break }
                for event in parser.consume(line) {
                    switch event {
                    case .newMessage:
                        if let previous = parser.takeCommittedUsage() { await host.recordUsage(previous) }
                        if let refused = await host.beginStep() {
                            stop = refused
                            process.terminate()
                        }
                    case .text(let text):
                        lastText = text
                    case .result:
                        break
                    }
                }
                if stop != nil { break }
            }
        } catch {}
        if let last = parser.takeFinalUsage() { await host.recordUsage(last) }
        // 输出结束后最多等 10 秒；还没退出就强制结束。
        if !(await exited.wait(timeout: .seconds(10))) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            _ = await exited.wait(timeout: .seconds(5))
        }

        if Task.isCancelled { return await host.finish(.cancelled, summary: lastText) }
        if let stop { return await host.finish(stop, summary: lastText) }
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
        enum Event { case newMessage, text(String), result }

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
                for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "text" {
                    if let text = block["text"] as? String, !text.isEmpty { events.append(.text(text)) }
                }
                return events
            case "result":
                resultSubtype = object["subtype"] as? String
                return [.result]
            default:
                return []
            }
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
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            if !first { self.signal() }  // 让还在等的那一支结束（它返回的 true 被丢弃）。
            group.cancelAll()
            return first
        }
    }
}

