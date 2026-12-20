import AmaiModels
import AmaiCore
import Foundation

/// 记忆模型来源的界面文字（配置本身在 AmaiModels；类型名里的 Consolidation 来自旧架构的"记忆整理"，为兼容配置文件保留）。
/// 内置的本地模型已经移除（`.local` 只剩在旧配置里，读作未配置）；本机运行的模型经 OpenAI 兼容接口接入。
extension ConsolidationModelConfiguration.Mode {
    /// 界面上可选的来源。
    static let selectable: [ConsolidationModelConfiguration.Mode] = [.apiKey, .chatgptPlan, .claudeCode]

    var title: String {
        switch self {
        case .local: String(localized: "未选择")
        case .apiKey: String(localized: "API Key 或模型服务（Anthropic / OpenAI 兼容）")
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
        case .apiKey:
            provider == .openai && !usesDefaultOpenAIEndpoint ? endpointHost : provider.displayName
        case .chatgptPlan: "OpenAI（ChatGPT）"
        case .claudeCode: String(localized: "Anthropic（经 Claude Code）")
        }
    }

    /// 调用这个来源时，内容会不会离开 Amai Hub 所在的机器（D9）。OpenAI 兼容接口指向本机地址（localhost、127.0.0.0/8、::1）
    /// 时不会：这时不需要确认发送范围，也不要求 API Key。规则与 Hub 的 `domain.IsOnDeviceURL` 相同；Hub 给出了结论时以 Hub 为准。
    var sendsDataOffDevice: Bool {
        switch mode {
        case .local: false
        case .apiKey: provider == .anthropic || !Self.isOnDevice(openaiBaseURL)
        case .chatgptPlan, .claudeCode: true
        }
    }

    /// 没有 API Key 也能用：自定义的 OpenAI 兼容地址（本机的 Ollama、llama.cpp 等通常不要 Key；需要时由服务自己拒绝）。
    var apiKeyOptional: Bool {
        mode == .apiKey && provider == .openai && !usesDefaultOpenAIEndpoint
    }

    var usesDefaultOpenAIEndpoint: Bool {
        let trimmed = openaiBaseURL.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || URL(string: trimmed)?.host == ModelServiceOptions.openAIDefaultBaseURL.host
    }

    private var endpointHost: String {
        URL(string: openaiBaseURL.trimmingCharacters(in: .whitespaces))?.host ?? openaiBaseURL
    }

    /// 服务地址是否在本机：主机名 localhost，或回环地址。局域网里的其他机器算远程。
    static func isOnDevice(_ address: String) -> Bool {
        guard var host = URL(string: address.trimmingCharacters(in: .whitespaces))?.host?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host == "::1" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.first == "127" && parts.allSatisfy { UInt8($0) != nil }
    }
}

enum ConsolidationModelFactory {
    /// 菜单与设置窗口中显示的说明。ChatGPT 订阅按官方 UI 规范显示 "Using ChatGPT plan"。nil 是还没有选。
    static func label(_ config: ConsolidationModelConfiguration?) -> String {
        guard let config else { return String(localized: "未选择") }
        switch config.mode {
        case .local:
            return String(localized: "未选择")
        case .apiKey:
            let model = config.provider == .anthropic ? config.anthropicModel : config.openaiModel
            let service = config.provider == .openai && !config.usesDefaultOpenAIEndpoint ? config.serviceName : config.provider.displayName
            return "API Key · \(service) · \(model.isEmpty ? String(localized: "未设置模型") : model)"
        case .chatgptPlan:
            return "Using ChatGPT plan · \(config.chatgptModel.isEmpty ? String(localized: "未选择模型") : config.chatgptModel)"
        case .claudeCode:
            return String(localized: "Claude 订阅（Claude Code）· \(config.claudeCodeModel)")
        }
    }
}
