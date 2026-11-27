import Foundation

/// 记忆整理（与记忆生成、按需隐私分类）使用的模型（ADR-0004 / ADR-0005）。放在 AmaiCloud：App 与对外 MCP 进程都要按它构造模型。
/// 界面文字（`Mode.title`、`serviceName`）在 App 里。
///保存在 `config.json` 的 `consolidationModel` 字段；
/// API Key 与 ChatGPT 令牌不在这里，只存钥匙串。抽取层不受此配置影响，始终本地。
public struct ConsolidationModelConfiguration: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        /// 本机 MLX 模型（默认，不联网）。
        case local
        /// Anthropic / OpenAI API Key（ADR-0004）。
        case apiKey
        /// ChatGPT 订阅额度，经官方 Sign in with ChatGPT（ADR-0005）。
        case chatgptPlan
        /// Claude 订阅额度，经本机已登录的 Claude Code CLI（ADR-0005）。
        case claudeCode

        public var isCloud: Bool { self != .local }

        /// 兼容 ADR-0004 的旧值 `cloud`。
        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = raw == "cloud" ? .apiKey : (Mode(rawValue: raw) ?? .local)
        }
    }

    public var mode: Mode = .local
    public var provider: CloudProvider = .anthropic
    /// 记忆系统的推荐模型（2026-11-28，用户确认的统一模型方案）：隐私分类、活动记录与长期记忆都用这一个模型。
    /// - Claude：Sonnet 5.5（E14：质量满足要求、消耗最低）。
    /// - OpenAI：GPT-6.2 Sol、推理强度 low——依据官方的模型定位暂定，**尚未经 Amai 专项评测**。
    public static let recommendedAnthropicModel = "claude-sonnet-5-5"
    public static let recommendedClaudeCodeModel = "sonnet"
    public static let recommendedChatGPTModel = "gpt-6.2-sol"
    public static let recommendedOpenAIReasoningEffort = "low"

    public var anthropicModel = recommendedAnthropicModel
    public var anthropicEffort = "high"
    public var openaiModel = ""
    /// 空字符串表示不发送 reasoning_effort（非推理模型不接受该参数）。
    public var openaiReasoningEffort = ""
    public var openaiBaseURL = OpenAIClient.defaultBaseURL.absoluteString
    /// ChatGPT 订阅模型的 slug（来自 `GET /v1/models`）。
    public var chatgptModel = ""
    /// ChatGPT 订阅请求的推理强度；空字符串表示不发送。
    public var chatgptReasoningEffort = recommendedOpenAIReasoningEffort
    public var claudeCodeModel = recommendedClaudeCodeModel
    /// Claude Code 程序路径；为空时自动查找。
    public var claudeCodePath = ""

    public static let `default` = ConsolidationModelConfiguration()

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case mode, provider, anthropicModel, anthropicEffort, openaiModel, openaiReasoningEffort, openaiBaseURL
        case chatgptModel, chatgptReasoningEffort, claudeCodeModel, claudeCodePath
    }

    /// 缺字段补默认值，未知取值回退默认，避免一处写错导致整份配置失效。
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? d.mode
        provider = (try? c.decodeIfPresent(CloudProvider.self, forKey: .provider)) ?? d.provider
        anthropicModel = (try? c.decodeIfPresent(String.self, forKey: .anthropicModel)) ?? d.anthropicModel
        anthropicEffort = (try? c.decodeIfPresent(String.self, forKey: .anthropicEffort)) ?? d.anthropicEffort
        openaiModel = (try? c.decodeIfPresent(String.self, forKey: .openaiModel)) ?? d.openaiModel
        openaiReasoningEffort = (try? c.decodeIfPresent(String.self, forKey: .openaiReasoningEffort)) ?? d.openaiReasoningEffort
        openaiBaseURL = (try? c.decodeIfPresent(String.self, forKey: .openaiBaseURL)) ?? d.openaiBaseURL
        chatgptModel = (try? c.decodeIfPresent(String.self, forKey: .chatgptModel)) ?? d.chatgptModel
        chatgptReasoningEffort = (try? c.decodeIfPresent(String.self, forKey: .chatgptReasoningEffort)) ?? d.chatgptReasoningEffort
        claudeCodeModel = (try? c.decodeIfPresent(String.self, forKey: .claudeCodeModel)) ?? d.claudeCodeModel
        claudeCodePath = (try? c.decodeIfPresent(String.self, forKey: .claudeCodePath)) ?? d.claudeCodePath
    }

    /// API Key 模式的客户端。Key 缺失时客户端在调用时报错。
    public func apiKeyClient(apiKey: String?) -> any CloudTextClient {
        switch provider {
        case .anthropic:
            return AnthropicClient(
                apiKey: apiKey ?? "",
                model: anthropicModel.trimmingCharacters(in: .whitespaces),
                effort: anthropicEffort.isEmpty ? nil : anthropicEffort
            )
        case .openai:
            return OpenAIClient(
                apiKey: apiKey ?? "",
                model: openaiModel.trimmingCharacters(in: .whitespaces),
                reasoningEffort: openaiReasoningEffort.isEmpty ? nil : openaiReasoningEffort,
                baseURL: URL(string: openaiBaseURL.trimmingCharacters(in: .whitespaces)) ?? OpenAIClient.defaultBaseURL
            )
        }
    }
}
