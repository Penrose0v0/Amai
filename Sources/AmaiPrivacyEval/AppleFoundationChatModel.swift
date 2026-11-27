import AmaiCore
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Apple Foundation Models（系统自带的本机模型）的 `ChatModel` 适配，只用于 E11 的对比。
///
/// 只用 `SystemLanguageModel.default`（本机），不用 Private Cloud Compute（那是离开设备的）。
/// 一次性请求：每次新建会话，没有工具、没有图像。系统模型的上下文窗口很小（约 4k token），批次需要相应地小。
/// SDK 没有这个框架、系统低于 macOS 26，或模型不可用（未开启 Apple Intelligence、模型资源未就绪）时，`stream` 直接报错。
/// 若之后决定正式采用，它应当移到模型运行时（AmaiInference），与本机 MLX 模型共用调度。
public struct AppleFoundationChatModel: ChatModel {
    public enum Failure: Error, Equatable {
        case unavailable(String)
    }

    public let identifier = "apple:system-language-model"
    public let sendsDataOffDevice = false
    public let supportsImages = false
    public let supportsTools = false

    public init() {}

    /// 当前系统上的可用状态（只读状态，不加载模型、不做推理）。
    public static func availability() -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return "available"
            case .unavailable(let reason): return "unavailable: \(reason)"
            }
        }
        return "unavailable: requires macOS 26"
        #else
        return "unavailable: FoundationModels is not in this SDK"
        #endif
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let text = try await Self.respond(request)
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

    static func respond(_ request: ChatRequest) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let model = SystemLanguageModel.default
            guard case .available = model.availability else { throw Failure.unavailable(availability()) }
            let session = LanguageModelSession(model: model, instructions: request.system)
            let prompt = request.messages.last { $0.role == .user }?.text ?? ""
            let options = GenerationOptions(temperature: Double(request.temperature), maximumResponseTokens: request.maxTokens)
            return try await session.respond(to: prompt, options: options).content
        }
        #endif
        throw Failure.unavailable(availability())
    }
}
