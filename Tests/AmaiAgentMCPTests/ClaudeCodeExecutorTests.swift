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
            budgets: AgentBudgets(maxSteps: steps, maxTokens: 100_000, maxWallClock: .seconds(30))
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
            sleep 30
            """)
        defer { try? FileManager.default.removeItem(at: fake) }
        let started = ContinuousClock.now
        let result = await ClaudeCodeExecutor(executable: fake, model: "test", relay: ["/usr/bin/true"]).run(try Self.request(steps: 1))
        #expect(result.status == .maxSteps)
        #expect(ContinuousClock.now - started < .seconds(20))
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
}
