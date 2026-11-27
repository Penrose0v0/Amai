import AmaiCore
import Foundation

/// 用 `claude -p --json-schema` 做结构化输出的 `ChatModel`：一次性请求，没有工具与会话；输出保证符合 schema（CLI 负责）。
///
/// `ClaudeCodeClient` 自己的 `ChatModel` 实现走 stream-json、没有 schema；需要严格结构化输出的调用方（L0–L3 隐私分类器）用这一层。
/// 只取最后一条用户消息作为请求正文：调用方是单轮的。
public struct ClaudeCodeSchemaChatModel: ChatModel {
    public let client: ClaudeCodeClient
    public let schemaName: String
    /// nil：不约束输出（与其他后端一样只靠提示词）；评测里用来与约束输出对照。
    public let schemaJSON: String?
    /// 每拿到一次原始输出调用一次（只给评测命令在合成数据上调试用；App 不设）。
    let onResponse: (@Sendable (_ prompt: String, _ output: String) -> Void)?

    public init(
        client: ClaudeCodeClient, schemaName: String, schemaJSON: String?,
        onResponse: (@Sendable (_ prompt: String, _ output: String) -> Void)? = nil
    ) {
        self.client = client
        self.schemaName = schemaName
        self.schemaJSON = schemaJSON
        self.onResponse = onResponse
    }

    public var identifier: String { client.identifier }
    public var sendsDataOffDevice: Bool { true }
    public var supportsImages: Bool { false }
    public var supportsTools: Bool { false }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let client = client, schema = schemaJSON, name = schemaName, onResponse = onResponse
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let user = request.messages.last { $0.role == .user }?.text ?? ""
                    let response = try await client.generate(CloudRequest(
                        system: request.system, user: user, maxTokens: request.maxTokens, schemaName: schema == nil ? nil : name, schemaJSON: schema
                    ))
                    onResponse?(user, response.text)
                    continuation.yield(.text(response.text))
                    continuation.yield(.finished(ChatUsage(inputTokens: response.inputTokens, outputTokens: response.outputTokens, cachedInputTokens: response.cachedInputTokens)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
