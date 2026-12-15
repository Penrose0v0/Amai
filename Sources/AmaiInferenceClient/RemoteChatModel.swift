import AmaiCore
import AmaiInferenceWire
import Foundation

/// 经推理服务（`amai-inference`）使用本地模型的 `ChatModel`：与进程内的 `MLXChatModel` 同一个契约，
/// 调用方（记忆生成的 `NativeLoopExecutor`、助手）不需要知道模型在哪个进程里。
///
/// 与 `MLXChatModel` 的差别只在两处，都不在 `ChatModel` 契约之内：
/// - 错误类型是 `RemoteInferenceError`（情况与 `ModelProviderError` 一一对应，另加连接类的错误）；
/// - 没有 `prefixStats` 这类只供测试读取的属性——缓存命中数在每轮的 `ChatUsage.cachedInputTokens` 里。
public struct RemoteChatModel: ChatModel {
    public let identifier: String
    public let sendsDataOffDevice: Bool
    /// 目录中的模型全部是视觉语言模型（与 `MLXChatModel` 相同）。
    public let supportsImages = true
    public let supportsTools = true
    public let modelTag: String
    public let priority: InferenceWire.Priority
    private let client: InferenceServiceClient

    /// - Parameter sendsDataOffDevice: 缺省按地址判断：Unix socket 与回环地址为 false，其他地址为 true。
    public init(
        client: InferenceServiceClient, modelTag: String, priority: InferenceWire.Priority = .interactive,
        sendsDataOffDevice: Bool? = nil
    ) {
        self.client = client
        self.modelTag = modelTag
        self.priority = priority
        // 与 `MLXModelProvider.identifier(for:)` 相同：活动记录里的 provider 字段不因换了调用方式而变。
        self.identifier = "mlx:" + (modelTag.split(separator: "/").last.map(String.init) ?? modelTag)
        self.sendsDataOffDevice = sendsDataOffDevice ?? !client.endpoint.isOnDevice
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        client.chat(InferenceWire.ChatCall(model: modelTag, priority: priority, request: InferenceWire.Request(request)))
    }

    public func resetConversation() async {
        try? await client.reset(model: modelTag)
    }

    public func prepare(_ request: ChatRequest) async {
        try? await client.prepare(InferenceWire.ChatCall(model: modelTag, priority: priority, request: InferenceWire.Request(request)))
    }
}
