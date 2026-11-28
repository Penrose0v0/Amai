import AmaiAgent
import AmaiCore
import Darwin
import Foundation
import MCP
import System
import Testing
@testable import AmaiAgentMCP

/// 内部 MCP 入口：经套接字连上的 MCP 客户端调用的工具，走的是同一个宿主（参数校验、审计）。
@Suite("Internal MCP endpoint", .serialized)
struct InternalMCPEndpointTests {
    static func catalog() throws -> ToolCatalog {
        try ToolCatalog([
            AgentTool(name: "echo", description: "回显。", parametersJSON: #"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}"#, access: .read) { arguments, _ in
                .text("echo: " + (arguments.string("text") ?? ""))
            },
            AgentTool(name: "save", description: "写入。", parametersJSON: #"{"type":"object","properties":{"evidence":{"type":"array","items":{"type":"string","maxLength":70}}},"required":["evidence"]}"#, access: .write) { arguments, _ in
                .text("saved \((arguments.strings("evidence") ?? []).count)", writeTarget: WriteTarget(kind: "memory", id: "m-1", operation: "create"))
            },
        ])
    }

    static func host() throws -> AgentRunHost {
        AgentRunHost(
            request: AgentRunRequest(systemPrompt: "", task: "", tools: try catalog(), budgets: AgentBudgets(maxSteps: 4, maxTokens: 10_000, maxWallClock: .seconds(30))),
            executor: ScriptedExecutor(actions: [])
        )
    }

    static func connect(_ path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in path.utf8.enumerated() { raw[index] = byte }
        }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        return fd
    }

    @Test func toolsAreServedThroughTheHost() async throws {
        let host = try Self.host()
        let endpoint = try InternalMCPEndpoint(host: host)
        endpoint.start()
        let fd = Self.connect(endpoint.socketPath)
        let line = Array((endpoint.token + "\n").utf8)
        #expect(write(fd, line, line.count) == line.count)
        let client = Client(name: "test", version: "1")
        _ = try await client.connect(transport: StdioTransport(input: FileDescriptor(rawValue: fd), output: FileDescriptor(rawValue: dup(fd))))
        let tools = try await client.listTools().tools
        #expect(tools.map(\.name).sorted() == ["echo", "save"])
        let echoed = try await client.callTool(name: "echo", arguments: ["text": "hi"])
        #expect(echoed.isError != true)
        // 不合格的参数在宿主里就被拒绝，工具没有执行。
        let invalid = try await client.callTool(name: "echo", arguments: [:])
        #expect(invalid.isError == true)
        // 字符串写法的证据被宿主放宽为数组。
        let saved = try await client.callTool(name: "save", arguments: ["evidence": "b:1, b:2"])
        #expect(saved.isError != true)
        let result = await host.finish(.completed)
        #expect(result.record.toolCalls == 3)
        #expect(result.record.writes.map(\.accepted) == [true])
        await client.disconnect()
        await endpoint.stop()
        #expect(!FileManager.default.fileExists(atPath: endpoint.socketPath))
    }

    @Test func aWrongTokenIsRefused() async throws {
        let host = try Self.host()
        let endpoint = try InternalMCPEndpoint(host: host)
        endpoint.start()
        let fd = Self.connect(endpoint.socketPath)
        let line = Array("not-the-token\n".utf8)
        _ = write(fd, line, line.count)
        // 入口关掉了连接：读到 EOF。
        var byte: UInt8 = 0
        #expect(read(fd, &byte, 1) == 0)
        close(fd)
        #expect(await host.finish(.completed).record.toolCalls == 0)
        await endpoint.stop()
    }

    @Test func theStreamParserCountsMessagesAndUsage() {
        var parser = ClaudeCodeExecutor.StreamParser()
        let lines = [
            #"{"type":"system","subtype":"init"}"#,
            #"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"先看概览"}],"usage":{"input_tokens":10,"cache_creation_input_tokens":5000,"cache_read_input_tokens":0,"output_tokens":3}}}"#,
            #"{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","name":"mcp__amai__echo"}],"usage":{"input_tokens":10,"cache_creation_input_tokens":5000,"cache_read_input_tokens":0,"output_tokens":40}}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result"}]}}"#,
            #"{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"完成"}],"usage":{"input_tokens":2,"cache_creation_input_tokens":300,"cache_read_input_tokens":5000,"output_tokens":20}}}"#,
            #"{"type":"result","subtype":"success"}"#,
        ]
        var messages = 0
        var usages: [ChatUsage] = []
        for line in lines {
            for event in parser.consume(line) {
                if case .newMessage = event {
                    messages += 1
                    if let committed = parser.takeCommittedUsage() { usages.append(committed) }
                }
            }
        }
        if let last = parser.takeFinalUsage() { usages.append(last) }
        #expect(messages == 2)
        #expect(usages == [ChatUsage(inputTokens: 5010, outputTokens: 40, cachedInputTokens: 0), ChatUsage(inputTokens: 5302, outputTokens: 20, cachedInputTokens: 5000)])
        #expect(parser.resultSubtype == "success")
    }

    /// 时间线只记结构：工具名、子类型、状态码；工具出错的原因只取白名单里的词（参数名与校验类别），不带内容。
    @Test func theTimelineKeepsStructureButNoContent() throws {
        var parser = ClaudeCodeExecutor.StreamParser(allowedWords: ClaudeCodeExecutor.diagnosticWords(try Self.catalog()))
        let lines = [
            #"{"type":"system","subtype":"api_retry","attempt":2,"max_retries":10,"retry_delay_ms":4000,"error_status":529,"error":"overloaded"}"#,
            #"{"type":"assistant","message":{"id":"msg_abcdef","content":[{"type":"tool_use","name":"mcp__amai__save","input":{"evidence":["屏幕上的秘密"]}}],"stop_reason":"tool_use"}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"InputValidationError: save failed: The parameter `evidence` is too_big (maxItems 40). 屏幕上的秘密 alice@example.com"}]}}"#,
            #"{"type":"tool_progress"}"#,
            #"{"type":"something_new","secret":"x"}"#,
        ]
        var traces: [String] = []
        var progress = 0
        for line in lines {
            for event in parser.consume(line) {
                if case .trace(let kind, let detail) = event { traces.append(kind + " " + (detail ?? "")) }
                if case .toolProgress = event { progress += 1 }
            }
        }
        #expect(traces == [
            "stream.system subtype=api_retry attempt=2 max_retries=10 retry_delay_ms=4000 error_status=529 error=overloaded",
            "stream.assistant msg=abcdef tool_use:save stop=tool_use",
            "stream.user tool_results=1 errors=1 reason=inputvalidationerror,save,failed,evidence,too_big,maxitems shape=inputvalidationerror: save failed: w w `evidence` w too_big (maxitems 9). 字 w@w.w",
            "stream.other something_new",
        ])
        #expect(progress == 1)
        #expect(!traces.joined().contains("秘密") && !traces.joined().contains("alice"))
    }
}
