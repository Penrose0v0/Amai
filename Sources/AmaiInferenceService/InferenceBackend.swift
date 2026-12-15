import AmaiCore
import AmaiInference
import AmaiInferenceWire
import Foundation

/// 推理服务背后的模型运行时。正式实现是 `MLXInferenceBackend`；测试用假的实现验证协议、取消与并发，不需要权重。
public protocol InferenceBackend: Sendable {
    /// 模型权重是否在本机。不在时服务直接拒绝请求，不为它创建任何运行时状态。
    func isInstalled(model: String) -> Bool
    func chat(model: String, priority: InferencePriority, request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error>
    func prepare(model: String, priority: InferencePriority, request: ChatRequest) async
    func reset(model: String) async
    func setResidency(model: String, idleUnloadAfter seconds: TimeInterval?, warmUp: Bool) async
    /// `model` 为 nil 时用默认的向量模型。返回模型标识与向量。
    func embed(model: String?, texts: [String], kind: TextEmbeddingKind) async throws -> (identifier: String, vectors: [[Float]])
    func models() async -> [InferenceWire.ModelInfo]
    /// 推理闸门此刻是否被占用。
    var gateBusy: Bool { get }
    /// 是否有交互式请求正在进行、在排队，或刚在 `seconds` 秒内结束。只读，不参与调度。
    func interactiveRecentlyActive(within seconds: TimeInterval) -> Bool
}

/// 现有的 MLX 运行时，原样使用：对话走 `MLXChatModel`（即 `LocalModelHost.chat`），所以前缀缓存、
/// 工具调用的修复、思考块过滤、按需加载、空闲卸载、内存压力卸载与 `InferenceGate` 的排队都是原来那套代码。
/// 这里不持有任何模型状态。
public struct MLXInferenceBackend: InferenceBackend {
    public init() {}

    public func isInstalled(model: String) -> Bool {
        LocalInferenceBackend.isInstalled(tag: model)
    }

    public func chat(model: String, priority: InferencePriority, request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        MLXChatModel(modelTag: model, priority: priority).stream(request)
    }

    public func prepare(model: String, priority: InferencePriority, request: ChatRequest) async {
        await MLXChatModel(modelTag: model, priority: priority).prepare(request)
    }

    public func reset(model: String) async {
        await MLXChatModel(modelTag: model).resetConversation()
    }

    public func setResidency(model: String, idleUnloadAfter seconds: TimeInterval?, warmUp: Bool) async {
        let host = LocalModelRuntime.host(for: model)
        await host.setIdleUnload(after: seconds)
        if warmUp { await host.warmUp() }
    }

    public func embed(model: String?, texts: [String], kind: TextEmbeddingKind) async throws -> (identifier: String, vectors: [[Float]]) {
        let embedder = MLXTextEmbedder(modelTag: model ?? MLXTextEmbedder.defaultModelTag)
        return (embedder.identifier, try await embedder.embed(texts, kind: kind))
    }

    public func models() async -> [InferenceWire.ModelInfo] {
        var result: [InferenceWire.ModelInfo] = []
        for option in LocalModelCatalog.all {
            let installed = LocalInferenceBackend.isInstalled(tag: option.tag)
            // 没安装的模型不去碰运行时的登记表（表项不会被移除）。
            let loaded = installed ? await LocalModelRuntime.host(for: option.tag).isLoaded : false
            result.append(InferenceWire.ModelInfo(
                tag: option.tag, identifier: "mlx:" + (option.tag.split(separator: "/").last.map(String.init) ?? option.tag), kind: "chat",
                displayName: option.displayName, diskGB: option.diskGB, memoryGB: option.memoryGB, verified: option.verified,
                installed: installed, loaded: loaded
            ))
        }
        let embedder = MLXTextEmbedder()
        result.append(InferenceWire.ModelInfo(
            tag: embedder.modelTag, identifier: embedder.identifier, kind: "embedding", displayName: "Qwen3 Embedding 0.6B",
            diskGB: nil, memoryGB: nil, verified: nil, installed: embedder.isAvailable, loaded: nil
        ))
        return result
    }

    public var gateBusy: Bool { InferenceGate.shared.isBusy }

    public func interactiveRecentlyActive(within seconds: TimeInterval) -> Bool {
        InferenceGate.shared.interactiveRecentlyActive(within: seconds)
    }
}
