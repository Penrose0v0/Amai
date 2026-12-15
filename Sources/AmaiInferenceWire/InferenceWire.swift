import AmaiCore
import Foundation

/// 本地推理服务（`amai-inference`）的线上格式，版本 1。
///
/// 以 `ChatModel` 契约为准，而不是 OpenAI 兼容的格式：请求是无状态的完整 `ChatRequest`，
/// 响应逐条给出 `ChatEvent`，前缀缓存、工具调用与 Gemma 的修复都在服务进程里原样发生。
///
/// 单独定义 DTO 而不是直接给 `AmaiCore` 的类型加 `Codable`：线上格式要让 Go 的 Host 也能实现，
/// 不应随 `AmaiCore` 里类型的内部调整而悄悄变化。
///
/// **缓存按什么持有**：现有实现里 KV cache 属于模型（`LocalModelHost`，一个模型标签一个），不属于会话：
/// 每个模型只有一组前缀缓存，靠"新提示词与缓存里的 token 的最长公共前缀"决定复用多少，没有会话键。
/// 所以接口上也没有会话键——加一个不起作用的字段只会让调用方以为不同会话的缓存互不影响。
/// 同一个模型上交替进行的两段对话会互相顶掉对方的缓存，与进程内的行为相同。
public enum InferenceWire {
    public static let version = 1
    public static let eventContentType = "application/x-ndjson"

    public enum Priority: String, Codable, Sendable, Equatable {
        case interactive
        case background
    }

    public struct Tool: Codable, Sendable, Equatable {
        public var name: String
        public var description: String
        /// JSON Schema（object）的序列化字符串，与 `ChatToolSpec.parametersJSON` 相同：原样传给模型的对话模板。
        public var parametersJSON: String
    }

    public struct Image: Codable, Sendable, Equatable {
        /// JPEG，base64。
        public var jpeg: Data
        /// 十进制字符串：64 位无符号整数在 JSON 数字里会丢精度。
        public var perceptualHash: String?
    }

    public struct ToolCall: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        /// 参数对象的 JSON 字符串。读不出来的调用是空字符串（见 `LocalModelHost.recover`），不是合法的 JSON，必须原样传递。
        public var argumentsJSON: String
    }

    public struct Message: Codable, Sendable, Equatable {
        public var role: String
        public var text: String
        public var images: [Image]?
        public var toolCalls: [ToolCall]?
        public var toolCallId: String?
        public var toolName: String?
        public var providerState: String?
    }

    public struct Request: Codable, Sendable, Equatable {
        public var system: String
        public var tools: [Tool]?
        public var messages: [Message]
        public var maxTokens: Int?
        public var temperature: Float?
        public var ephemeral: Bool?
    }

    /// `POST /v1/chat` 与 `POST /v1/prepare` 的请求体。
    public struct ChatCall: Codable, Sendable, Equatable {
        /// 模型标签（Hugging Face Hub 的仓库 id）。
        public var model: String
        /// 缺省为 interactive，与 `MLXChatModel` 的缺省相同。
        public var priority: Priority?
        public var request: Request

        public init(model: String, priority: Priority?, request: Request) {
            self.model = model
            self.priority = priority
            self.request = request
        }
    }

    public struct Usage: Codable, Sendable, Equatable {
        public var inputTokens: Int
        public var outputTokens: Int
        public var cachedInputTokens: Int
    }

    /// 流式响应里的一行。`type`：`text`、`toolCall`、`providerState`、`finished`、`error`。
    /// `finished` 或 `error` 之后流结束；两者都没有出现就断开的流是不完整的。
    public struct Event: Codable, Sendable, Equatable {
        public var type: String
        public var text: String?
        public var toolCall: ToolCall?
        public var providerState: String?
        public var usage: Usage?
        public var code: String?
        public var message: String?

        public init(
            type: String, text: String? = nil, toolCall: ToolCall? = nil, providerState: String? = nil,
            usage: Usage? = nil, code: String? = nil, message: String? = nil
        ) {
            self.type = type
            self.text = text
            self.toolCall = toolCall
            self.providerState = providerState
            self.usage = usage
            self.code = code
            self.message = message
        }
    }

    public enum ErrorCode {
        public static let modelNotInstalled = "model_not_installed"
        public static let loadFailed = "load_failed"
        public static let generationFailed = "generation_failed"
        public static let cancelled = "cancelled"
        public static let badRequest = "bad_request"
        public static let unauthorized = "unauthorized"
        public static let notFound = "not_found"
        public static let tooLarge = "too_large"
        public static let busy = "busy"
        public static let `internal` = "internal"
    }

    public struct ErrorBody: Codable, Sendable, Equatable {
        public var code: String
        public var message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }
    }

    public struct ErrorResponse: Codable, Sendable, Equatable {
        public var error: ErrorBody

        public init(error: ErrorBody) { self.error = error }
    }

    /// `POST /v1/reset` 的请求体：丢掉这个模型的全部对话缓存。
    public struct ModelCall: Codable, Sendable, Equatable {
        public var model: String

        public init(model: String) { self.model = model }
    }

    /// `POST /v1/residency`：对应 `LocalModelHost.setIdleUnload` 与 `warmUp`（助手把对话模型设为常驻）。
    public struct ResidencyCall: Codable, Sendable, Equatable {
        public var model: String
        /// 空闲多少秒后卸载；缺省（null）表示常驻。
        public var idleUnloadSeconds: Double?
        public var warmUp: Bool?

        public init(model: String, idleUnloadSeconds: Double?, warmUp: Bool?) {
            self.model = model
            self.idleUnloadSeconds = idleUnloadSeconds
            self.warmUp = warmUp
        }
    }

    public struct EmbedCall: Codable, Sendable, Equatable {
        /// 缺省为服务的默认向量模型。
        public var model: String?
        public var texts: [String]
        /// `query` 或 `passage`。
        public var kind: String

        public init(model: String?, texts: [String], kind: String) {
            self.model = model
            self.texts = texts
            self.kind = kind
        }
    }

    public struct EmbedResponse: Codable, Sendable, Equatable {
        public var identifier: String
        public var vectors: [[Float]]

        public init(identifier: String, vectors: [[Float]]) {
            self.identifier = identifier
            self.vectors = vectors
        }
    }

    public struct ModelInfo: Codable, Sendable, Equatable {
        public var tag: String
        /// 写入活动记录 `provider` 字段的标识，例如 `mlx:gemma-4-e4b-it-4bit`。
        public var identifier: String
        /// `chat` 或 `embedding`。
        public var kind: String
        public var displayName: String
        public var diskGB: Int?
        public var memoryGB: Int?
        public var verified: Bool?
        public var installed: Bool
        /// 向量模型的加载状态现有实现没有公开，为 null。
        public var loaded: Bool?

        public init(
            tag: String, identifier: String, kind: String, displayName: String, diskGB: Int?, memoryGB: Int?,
            verified: Bool?, installed: Bool, loaded: Bool?
        ) {
            self.tag = tag
            self.identifier = identifier
            self.kind = kind
            self.displayName = displayName
            self.diskGB = diskGB
            self.memoryGB = memoryGB
            self.verified = verified
            self.installed = installed
            self.loaded = loaded
        }
    }

    public struct ModelsResponse: Codable, Sendable, Equatable {
        public var models: [ModelInfo]
        /// 对话缓存的持有维度：恒为 `model`（见本文件开头的说明）。
        public var cacheScope: String

        public init(models: [ModelInfo], cacheScope: String = "model") {
            self.models = models
            self.cacheScope = cacheScope
        }
    }

    public struct Health: Codable, Sendable, Equatable {
        public var status: String
        public var wireVersion: Int
        public var backend: String
        /// 推理闸门此刻是否被占用（有生成、预填充或向量计算在进行）。
        public var gateBusy: Bool
        /// 已经收下、还没有结束的推理请求数（含在闸门前排队的）。
        public var activeRequests: Int
        public var uptimeSeconds: Double
        /// 是否有交互式请求正在进行、在排队，或刚在 `interactiveWindowSeconds` 秒内结束
        /// （`InferenceGate.interactiveRecentlyActive` 的结果）。后台任务据此整批推迟。
        /// 只读的观察口，不参与调度。早于这个字段的服务不给出它（null）。
        public var interactiveRecentlyActive: Bool?
        /// 上一项判断用的时间窗，秒。
        public var interactiveWindowSeconds: Double?

        public init(
            status: String, wireVersion: Int, backend: String, gateBusy: Bool, activeRequests: Int, uptimeSeconds: Double,
            interactiveRecentlyActive: Bool? = nil, interactiveWindowSeconds: Double? = nil
        ) {
            self.status = status
            self.wireVersion = wireVersion
            self.backend = backend
            self.gateBusy = gateBusy
            self.activeRequests = activeRequests
            self.uptimeSeconds = uptimeSeconds
            self.interactiveRecentlyActive = interactiveRecentlyActive
            self.interactiveWindowSeconds = interactiveWindowSeconds
        }
    }
}

// MARK: - 与 AmaiCore 类型的互换

extension InferenceWire.Request {
    public init(_ request: ChatRequest) {
        self.init(
            system: request.system,
            tools: request.tools.map { InferenceWire.Tool(name: $0.name, description: $0.description, parametersJSON: $0.parametersJSON) },
            messages: request.messages.map(InferenceWire.Message.init),
            maxTokens: request.maxTokens, temperature: request.temperature, ephemeral: request.ephemeral
        )
    }

    /// 缺省值与 `ChatRequest.init` 相同。角色不认识时返回 nil。
    public func chatRequest() -> ChatRequest? {
        var converted: [ChatMessage] = []
        for message in messages {
            guard let value = message.chatMessage() else { return nil }
            converted.append(value)
        }
        return ChatRequest(
            system: system,
            tools: (tools ?? []).map { ChatToolSpec(name: $0.name, description: $0.description, parametersJSON: $0.parametersJSON) },
            messages: converted, maxTokens: maxTokens ?? 2048, temperature: temperature ?? 0.3, ephemeral: ephemeral ?? false
        )
    }
}

extension InferenceWire.Message {
    public init(_ message: ChatMessage) {
        self.init(
            role: message.role.rawValue, text: message.text,
            images: message.images.isEmpty ? nil : message.images.map {
                InferenceWire.Image(jpeg: $0.jpeg, perceptualHash: $0.perceptualHash.map(String.init))
            },
            toolCalls: message.toolCalls.isEmpty ? nil : message.toolCalls.map(InferenceWire.ToolCall.init),
            toolCallId: message.toolCallId, toolName: message.toolName, providerState: message.providerState
        )
    }

    public func chatMessage() -> ChatMessage? {
        guard let role = ChatMessage.Role(rawValue: role) else { return nil }
        return ChatMessage(
            role: role, text: text,
            images: (images ?? []).map { ChatImage(jpeg: $0.jpeg, perceptualHash: $0.perceptualHash.flatMap(UInt64.init)) },
            toolCalls: (toolCalls ?? []).map(\.chatToolCall),
            toolCallId: toolCallId, toolName: toolName, providerState: providerState
        )
    }
}

extension InferenceWire.ToolCall {
    public init(_ call: ChatToolCall) {
        self.init(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON)
    }

    public var chatToolCall: ChatToolCall {
        ChatToolCall(id: id, name: name, argumentsJSON: argumentsJSON)
    }
}

extension InferenceWire.Event {
    public init(_ event: ChatEvent) {
        switch event {
        case .text(let delta):
            self.init(type: "text", text: delta)
        case .toolCall(let call):
            self.init(type: "toolCall", toolCall: InferenceWire.ToolCall(call))
        case .providerState(let state):
            self.init(type: "providerState", providerState: state)
        case .finished(let usage):
            self.init(type: "finished", usage: InferenceWire.Usage(
                inputTokens: usage.inputTokens, outputTokens: usage.outputTokens, cachedInputTokens: usage.cachedInputTokens
            ))
        }
    }

    /// `error` 与不认识的类型返回 nil。
    public var chatEvent: ChatEvent? {
        switch type {
        case "text": text.map(ChatEvent.text)
        case "toolCall": toolCall.map { .toolCall($0.chatToolCall) }
        case "providerState": providerState.map(ChatEvent.providerState)
        case "finished":
            usage.map { .finished(ChatUsage(
                inputTokens: $0.inputTokens, outputTokens: $0.outputTokens, cachedInputTokens: $0.cachedInputTokens
            )) }
        default: nil
        }
    }
}
