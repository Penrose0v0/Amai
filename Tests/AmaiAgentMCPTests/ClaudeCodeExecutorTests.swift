import AmaiAgent
import AmaiCore
import Foundation
import Testing
@testable import AmaiAgentMCP

/// 用一个假的 `claude`（shell 脚本，按 stream-json 输出）检验执行器的进程管理：不调用任何模型。
@Suite("Claude Code executor process handling", .serialized)
struct ClaudeCodeExecutorTests {
    static func script(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fake-claude-\(UUID().uuidString)")
        try ("#!/bin/sh\ncat > /dev/null\n" + body).write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
        return url
    }

    static func request(steps: Int) throws -> AgentRunRequest {
        AgentRunRequest(
            systemPrompt: "测试", task: "回复 OK",
            tools: try ToolCatalog([AgentTool(name: "noop", description: "无", parametersJSON: #"{"type":"object","properties":{}}"#, access: .read) { _, _ in .text("") }]),
            budgets: AgentBudgets(maxSteps: steps, maxTokens: 100_000, maxWallClock: .seconds(300))
        )
    }

    static let message = #"{"type":"assistant","message":{"id":"ID","content":[{"type":"text","text":"OK"}],"usage":{"input_tokens":100,"cache_creation_input_tokens":0,"cache_read_input_tokens":40,"output_tokens":2}}}"#

    @Test func aCompletedRunIsRecordedStepByStep() async throws {
        let fake = try Self.script("""
            echo '\(Self.message.replacingOccurrences(of: "ID", with: "m1"))'
            echo '\(Self.message.replacingOccurrences(of: "ID", with: "m2"))'
            echo '{"type":"result","subtype":"success"}'
            """)
        defer { try? FileManager.default.removeItem(at: fake) }
        let executor = ClaudeCodeExecutor(executable: fake, model: "test", relay: ["/usr/bin/true"])
        let result = await executor.run(try Self.request(steps: 5))
        #expect(result.status == .completed)
        #expect(result.record.stepTrace.map(\.inputTokens) == [140, 140] && result.record.stepTrace.map(\.cachedInputTokens) == [40, 40])
        #expect(executor.principal == .cloudEngine("claude-code"))
    }

    /// 超过步数：结束子进程并及时返回（这里曾经卡在 `waitUntilExit`）。
    @Test func exceedingTheStepBudgetStopsTheProcessPromptly() async throws {
        let fake = try Self.script("""
            echo '\(Self.message.replacingOccurrences(of: "ID", with: "m1"))'
            echo '\(Self.message.replacingOccurrences(of: "ID", with: "m2"))'
            sleep 300
            """)
        defer { try? FileManager.default.removeItem(at: fake) }
        let started = ContinuousClock.now
        let result = await ClaudeCodeExecutor(executable: fake, model: "test", relay: ["/usr/bin/true"]).run(try Self.request(steps: 1))
        #expect(result.status == .maxSteps)
        // 远早于子进程自己结束（300 秒）就返回；上限放宽到 120 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(ContinuousClock.now - started < .seconds(120))
    }

    /// stderr 写满管道缓冲区也不会让子进程卡住。
    @Test func aFloodOnStderrDoesNotBlockTheProcess() async throws {
        let fake = try Self.script("""
            head -c 400000 /dev/zero | tr '\\\\0' 'x' 1>&2
            echo '\(Self.message.replacingOccurrences(of: "ID", with: "m1"))'
            echo '{"type":"result","subtype":"success"}'
            """)
        defer { try? FileManager.default.removeItem(at: fake) }
        let result = await ClaudeCodeExecutor(executable: fake, model: "test", relay: ["/usr/bin/true"]).run(try Self.request(steps: 5))
        #expect(result.status == .completed)
    }

    @Test func aMissingExecutableFailsCleanly() async throws {
        let result = await ClaudeCodeExecutor(executable: URL(fileURLWithPath: "/nonexistent/claude"), model: "test", relay: ["/usr/bin/true"])
            .run(try Self.request(steps: 5))
        #expect(result.status == .failed && result.record.failure == .executorError)
    }

    /// 内部入口已经回复了工具调用，CLI 却一直报告"还在等工具"（回复没有送达，2026-11-28 的卡死）：
    /// 执行器在限时之后结束子进程，记为执行器故障，而不是等到墙钟上限。时间线里有完整的经过。
    @Test func anUndeliveredToolResultEndsTheRunEarly() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        // 假的 CLI：从 --mcp-config 里取出套接字与令牌，像转接进程一样连上内部入口，完成一次真实的工具调用，
        // 然后假装没有收到结果——只输出 tool_progress。
        let client = """
            import json, socket, sys, time
            config = json.loads(sys.argv[sys.argv.index("--mcp-config") + 1])["mcpServers"]["amai"]["args"]
            s = socket.socket(socket.AF_UNIX); s.connect(config[-2]); f = s.makefile("rwb")
            def send(m): f.write((json.dumps(m) + "\\n").encode()); f.flush()
            f.write((config[-1] + "\\n").encode())  # 令牌
            send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "fake", "version": "1"}}})
            f.readline()
            send({"jsonrpc": "2.0", "method": "notifications/initialized"})
            print(json.dumps({"type": "assistant", "message": {"id": "m1", "content": [{"type": "tool_use", "name": "mcp__amai__noop"}], "usage": {"input_tokens": 10, "output_tokens": 2}}}), flush=True)
            send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "noop", "arguments": {}}})
            f.readline()
            for _ in range(3000):
                print(json.dumps({"type": "tool_progress"}), flush=True); time.sleep(0.2)
            """
        let clientURL = FileManager.default.temporaryDirectory.appendingPathComponent("fake-claude-\(UUID().uuidString).py")
        try client.write(to: clientURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: clientURL) }
        let fake = try Self.script("exec /usr/bin/python3 \(clientURL.path) \"$@\"\n")
        defer { try? FileManager.default.removeItem(at: fake) }
        var executor = ClaudeCodeExecutor(executable: fake, model: "test", relay: ["/usr/bin/true"])
        executor.undeliveredReplyLimit = .seconds(2)
        let started = ContinuousClock.now
        let result = await executor.run(try Self.request(steps: 5))
        #expect(result.status == .failed && result.record.failure == .executorError)
        // 远早于墙钟上限（300 秒）与假 CLI 自己结束（600 秒）就返回；上限放宽到 120 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(ContinuousClock.now - started < .seconds(120))
        let kinds = result.record.executorTrace.map(\.kind)
        #expect(kinds.contains("mcp.call_replied") && kinds.contains("process.terminate") && kinds.contains("process.exited"))
        #expect(result.record.toolStats["noop"]?.calls == 1)
    }
}
