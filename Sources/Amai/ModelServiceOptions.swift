import Foundation

/// 模型设置界面里的缺省值与可选项。调用模型的客户端在 Hub 上；这里的取值与 Hub 的客户端保持一致。
enum ModelServiceOptions {
    static let anthropicDefaultModel = "claude-opus-5-5"
    static let anthropicEfforts = ["low", "medium", "high", "xhigh", "max"]
    static let openAIDefaultBaseURL = URL(string: "https://api.openai.com/v1")!
    /// 空字符串表示不发送 reasoning_effort。
    static let openAIReasoningEfforts = ["", "minimal", "low", "medium", "high"]
    static let claudeCodeModelAliases = ["opus", "sonnet", "haiku"]
    static let claudeCodeDefaultModel = "opus"
    static let chatGPTUsageURL = URL(string: "https://chatgpt.com/#settings")!
}
