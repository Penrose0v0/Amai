import AmaiCloud
import AmaiCore
import Foundation

/// 记忆模型来源的界面文字（配置本身在 AmaiCloud；类型名里的 Consolidation 来自旧架构的"记忆整理"，为兼容配置文件保留）。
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

/// 构建云端客户端需要的共享依赖。
struct ConsolidationModelContext {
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
