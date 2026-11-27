import AmaiCloud
import AmaiCore
import AmaiExtraction
import AmaiMemory
import Foundation

/// 记忆整理模型的界面文字（配置本身在 AmaiCloud）。
extension ConsolidationModelConfiguration.Mode {
    var title: String {
        switch self {
        case .local: String(localized: "本地模型（不联网）")
        case .apiKey: "API Key（Anthropic / OpenAI）"
        case .chatgptPlan: String(localized: "ChatGPT 订阅")
        case .claudeCode: String(localized: "Claude 订阅（本机 Claude Code）")
        }
    }
}

extension ConsolidationModelConfiguration {
    /// 数据发往的服务名称，用于隐私确认。
    var serviceName: String {
        switch mode {
        case .local: String(localized: "本机")
        case .apiKey: provider.displayName
        case .chatgptPlan: "OpenAI（ChatGPT）"
        case .claudeCode: String(localized: "Anthropic（经 Claude Code）")
        }
    }
}

/// 云端模式：把 AmaiCloud 的客户端接到记忆层接口上。
/// 发送前经过外发闸门（ADR-0015）：system 是固定的指令，只做凭据替换；user 部分是记录与记忆（数据），
/// 再逐行做本地 L4 检测，命中的行不发。日志只记录 token 用量，不记录内容。
struct CloudLanguageModel: MemoryLanguageModel {
    let client: any CloudTextClient
    private let log = AmaiLog.logger("memory.cloud")

    var identifier: String { client.identifier }

    func complete(system: String, user: String, maxTokens: Int, schema: OutputSchema?) async throws -> String {
        let request = CloudRequest(
            system: try EgressGate.standard.screen(system).text,
            user: try EgressGate.standard.screenData(user).text,
            maxTokens: maxTokens,
            schemaName: schema?.name,
            schemaJSON: schema?.json
        )
        let started = Date()
        let response = try await client.generate(request)
        log.info("cloud call ok: \(response.inputTokens) in / \(response.outputTokens) out tokens, \(Int(Date().timeIntervalSince(started))) s")
        return response.text
    }
}

/// 某个来源不可用时（例如找不到 Claude Code）的占位实现：调用时报出明确原因。
struct UnavailableLanguageModel: MemoryLanguageModel {
    let identifier: String
    let error: CloudError

    func complete(system: String, user: String, maxTokens: Int, schema: OutputSchema?) async throws -> String {
        throw error
    }
}

/// 构建整理模型需要的共享依赖。
struct ConsolidationModelContext {
    let local: any ModelProvider
    let keychain: KeychainStore
    let chatGPT: ChatGPTSession
    /// Claude Code 子进程的专用空工作目录。
    let claudeWorkdir: URL
}

enum ConsolidationModelFactory {
    static func client(_ config: ConsolidationModelConfiguration, context: ConsolidationModelContext) -> Result<any CloudTextClient, CloudError> {
        switch config.mode {
        case .local:
            return .failure(.local(String(localized: "本地模式没有云端客户端")))
        case .apiKey:
            return .success(config.apiKeyClient(apiKey: context.keychain.apiKey(for: config.provider)))
        case .chatgptPlan:
            return .success(ChatGPTPlanClient(session: context.chatGPT, model: config.chatgptModel, reasoningEffort: config.chatgptReasoningEffort))
        case .claudeCode:
            guard let exe = ClaudeCodeLocator.locate(configured: config.claudeCodePath) else {
                return .failure(.toolNotFound(config.claudeCodePath.isEmpty ? String(localized: "未在常见位置找到 claude，请在设置中指定路径") : config.claudeCodePath))
            }
            return .success(ClaudeCodeClient(executable: exe, model: config.claudeCodeModel, workingDirectory: context.claudeWorkdir))
        }
    }

    static func make(_ config: ConsolidationModelConfiguration, context: ConsolidationModelContext) -> any MemoryLanguageModel {
        if config.mode == .local { return LocalLanguageModel(provider: context.local) }
        switch client(config, context: context) {
        case .success(let client):
            return CloudLanguageModel(client: client)
        case .failure(let error):
            return UnavailableLanguageModel(identifier: "\(config.mode.rawValue):unavailable", error: error)
        }
    }

    /// 菜单与设置窗口中显示的说明。ChatGPT 订阅按官方 UI 规范显示 "Using ChatGPT plan"。
    static func label(_ config: ConsolidationModelConfiguration, localIdentifier: String) -> String {
        switch config.mode {
        case .local:
            return String(localized: "本地 · \(localIdentifier)")
        case .apiKey:
            let model = config.provider == .anthropic ? config.anthropicModel : config.openaiModel
            return "API Key · \(config.provider.displayName) · \(model.isEmpty ? String(localized: "未设置模型") : model)"
        case .chatgptPlan:
            return "Using ChatGPT plan · \(config.chatgptModel.isEmpty ? String(localized: "未选择模型") : config.chatgptModel)"
        case .claudeCode:
            return String(localized: "Claude 订阅（Claude Code）· \(config.claudeCodeModel)")
        }
    }
}
