import AmaiCore
import Foundation
import MLXLMCommon
import Testing
@testable import AmaiInference

/// 上游解析器（mlx-swift-lm）对 Gemma 工具调用的行为，以及本地适配层在它上面的补救。
/// 这些测试把上游的行为钉住：升级依赖之后如果上游改了，这里会先知道。
@Suite("Gemma tool calls through the upstream processor")
struct GemmaUpstreamTests {
    private static let m = "<|\"|>"

    private static var tools: [[String: any Sendable]] {
        let string: [String: any Sendable] = ["type": "string"]
        let evidence: [String: any Sendable] = ["type": "array", "items": ["type": "string", "minLength": 3] as [String: any Sendable], "minItems": 1]
        let level: [String: any Sendable] = ["type": "integer"]
        let properties: [String: any Sendable] = ["title": string, "evidence": evidence, "privacy_level": level]
        let parameters: [String: any Sendable] = ["type": "object", "properties": properties, "required": ["title", "evidence"]]
        let function: [String: any Sendable] = ["name": "upsert_activity", "parameters": parameters]
        return [["type": "function", "function": function]]
    }

    /// 把一段模型输出交给上游的处理器（严格校验），得到它接受的与退回的调用。
    private static func process(_ text: String) -> (accepted: [ToolCall], rejected: [RejectedToolCall]) {
        let processor = ToolCallProcessor(
            format: .gemma4, tools: tools, toolCallPolicy: ToolCallPolicy(validation: .strict)
        )
        _ = processor.processChunk(text)
        processor.processEOS()
        return (processor.drainToolCalls(), processor.drainRejectedToolCalls())
    }

    private func arguments(_ call: ChatToolCall) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8)) as? [String: Any])
    }

    @Test("an array wrapped in string delimiters is rejected upstream and recovered from its raw text")
    func stringifiedArrayIsRecovered() throws {
        let m = Self.m
        let raw = "<|tool_call>call:upsert_activity{evidence:\(m)[\(m)b:36\(m),\(m)b:37\(m)]\(m),privacy_level:1,title:\(m)查看 Slack 消息\(m)}<tool_call|>"
        let result = Self.process(raw)
        // 上游把 evidence 读成了一个 "["，按 schema（数组）退回，原文还在。
        #expect(result.accepted.isEmpty)
        let rejected = try #require(result.rejected.first)
        #expect(rejected.reason == .invalidArguments)
        let recovered = LocalModelHost.recover(rejected)
        #expect(recovered.name == "upsert_activity")
        let args = try arguments(recovered)
        #expect(args["evidence"] as? [String] == ["b:36", "b:37"])
        #expect(args["title"] as? String == "查看 Slack 消息")
        #expect(args["privacy_level"] as? Int == 1)
    }

    @Test("an array of delimited strings reaches the tool as an array, whichever path upstream takes")
    func arrayOfDelimitedStrings() throws {
        let m = Self.m
        let raw = "<|tool_call>call:upsert_activity{evidence:[\(m)o:AAAA-1111\(m),\(m)b:12\(m)],title:\(m)写代码\(m)}<tool_call|>"
        let result = Self.process(raw)
        let call: ChatToolCall
        if let rejected = result.rejected.first {
            call = LocalModelHost.recover(rejected)
        } else {
            call = LocalModelHost.convert(try #require(result.accepted.first))
        }
        #expect(try arguments(call)["evidence"] as? [String] == ["o:AAAA-1111", "b:12"])
    }

    @Test("an unreadable call still surfaces as a call, so the loop can tell the model")
    func unreadableCallSurfaces() {
        let unreadable = RejectedToolCall(reason: .malformedSyntax, format: .gemma4, toolName: "upsert_activity", rawText: "<|tool_call>call:upsert_activity{title:<|\"|>没写完")
        let call = LocalModelHost.recover(unreadable)
        #expect(call.name == "upsert_activity")
        #expect(call.arguments.isEmpty && call.argumentsJSON.isEmpty)
        let nameless = RejectedToolCall(reason: .missingToolName, format: .json, rawText: "{}")
        #expect(LocalModelHost.recover(nameless).name == LocalModelHost.unreadableToolCallName)
    }
}
