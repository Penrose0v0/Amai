import AmaiCore
import Foundation

/// 问答 Judge 用的模型：本机已登录的 Claude Code（`claude -p`）。只在评测进程里、只对合成数据使用。
///
/// 调用方式与已移除的 Swift 客户端（`ClaudeCodeClient` 的对话实现）相同——同样的参数、同样的 stream-json 输入，
/// Judge 看到的内容因此不变，换代前后的评分可比。只取最后的 `result`：Judge 不需要逐段输出。
struct ClaudeCodeJudge: ChatModel {
    let executable: URL
    let model: String
    let workingDirectory: URL
    var timeout: TimeInterval = 300

    var identifier: String { "claude-code:\(model)" }
    var sendsDataOffDevice: Bool { true }
    var supportsImages: Bool { false }
    var supportsTools: Bool { false }

    func resetConversation() async {}
    func prepare(_ request: ChatRequest) async {}

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let text = try await run(request)
                    continuation.yield(.text(text))
                    continuation.yield(.finished(ChatUsage()))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    private func run(_ request: ChatRequest) async throws -> String {
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--model", model, "--system-prompt", request.system, "--tools", "", "--no-session-persistence",
            "--setting-sources", "project", "--strict-mcp-config", "--disable-slash-commands",
        ]
        // 只保留基本变量：有 ANTHROPIC_API_KEY 时 `-p` 会改用 API 计费，而不是订阅额度。
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] { environment[key] = ProcessInfo.processInfo.environment[key] }
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        environment["PATH"] = "\(executable.deletingLastPathComponent().path):/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        process.currentDirectoryURL = workingDirectory
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let stdout = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }
        let exit = ProcessExit(process)
        do { try process.run() } catch { throw Failure(description: "找不到程序：\(executable.path)") }
        let timer = Task {
            try await Task.sleep(for: .seconds(timeout))
            process.terminate()
        }
        defer { timer.cancel() }
        try? input.fileHandleForWriting.write(contentsOf: Self.input(request.messages))
        try? input.fileHandleForWriting.close()
        let data = await withTaskCancellationHandler { await stdout.value } onCancel: { process.terminate() }
        await exit.wait()

        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() where line.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["type"] as? String == "result" else { continue }
            let text = object["result"] as? String ?? ""
            if object["is_error"] as? Bool == true { throw Failure(description: "Claude Code 报错：\(text.prefix(200))") }
            guard !text.isEmpty else { throw Failure(description: "Claude Code 没有返回文字") }
            return text
        }
        throw Failure(description: "Claude Code 退出码 \(process.terminationStatus)，没有结果")
    }

    /// 一行 JSON、一条用户消息；多轮时标出说话人，最后一条是要回答的内容。
    static func input(_ messages: [ChatMessage]) -> Data {
        let text: String
        if messages.count > 1 {
            var lines = ["Conversation so far (reply to the last user message only):", ""]
            for message in messages {
                switch message.role {
                case .user: lines.append("[User]\n\(message.text)\n")
                case .assistant: if !message.text.isEmpty { lines.append("[Assistant]\n\(message.text)\n") }
                case .tool: lines.append("[Tool result: \(message.toolName ?? "tool")]\n\(message.text)\n")
                }
            }
            text = lines.joined(separator: "\n")
        } else {
            text = messages.first?.text ?? ""
        }
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": text]]]]
        var data = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        data.append(0x0A)
        return data
    }
}
