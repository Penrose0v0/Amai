import AmaiCore
import Foundation

// 记忆模型与助手设置用到的值类型。调用模型的客户端都在 Hub 上（Go）；Node 只保存配置、显示状态与错误。

/// 外部模型服务的提供商（ADR-0004）。
public enum CloudProvider: String, Codable, Sendable, CaseIterable {
    case anthropic
    case openai

    public var displayName: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        }
    }
}

/// 错误信息中绝不包含 API Key 或请求内容。
public enum CloudError: Error, Equatable, CustomStringConvertible {
    case missingAPIKey(CloudProvider)
    case missingModel(CloudProvider)
    case unauthorized(String)
    case badRequest(String)
    /// 限流（HTTP 429）。`retryAfter` 是服务端 `Retry-After` 头给出的等待秒数。
    case rateLimited(retryAfter: TimeInterval? = nil)
    /// 服务端错误（HTTP 5xx，以及 408 请求超时）。`retryAfter` 同上（503 常带这个头）。
    case server(Int, retryAfter: TimeInterval? = nil)
    case network(String)
    /// 流式响应在结束之前失败，而服务端此前已经报告了这次调用的用量：原因照旧，用量随错误带出，
    /// 调用方据此把这次失败的调用计入用量统计。
    indirect case interrupted(CloudError, usage: ChatUsage)
    /// 安全策略拒绝（Anthropic `stop_reason: refusal` / OpenAI `message.refusal`）。
    case refusal(String?)
    /// 输出达到上限被截断。
    case truncated
    case invalidResponse
    /// 订阅额度用尽（ChatGPT `subscription_sharing_usage_limit_exceeded` / Claude 订阅限额）。
    case planUsageLimit(String)
    /// 订阅套餐不符合使用条件。
    case planNotEligible(String)
    /// 需要（重新）登录：ChatGPT 未登录或会话已失效，或 Claude Code 未登录。
    case signInRequired(String)
    /// 本机找不到 Claude Code 程序。
    case toolNotFound(String)
    /// 本地子进程或回调服务失败。
    case local(String)

    public var description: String {
        switch self {
        case .missingAPIKey(let p): String(localized: "未设置 \(p.displayName) API Key")
        case .missingModel(let p): String(localized: "未设置 \(p.displayName) 模型")
        case .unauthorized(let m): String(localized: "API Key 无效或无权限：\(m)")
        case .badRequest(let m): String(localized: "请求被拒绝：\(m)")
        case .rateLimited: String(localized: "请求过于频繁（429），稍后重试")
        case .server(let code, _): String(localized: "服务端错误（\(code)），稍后重试")
        case .network(let m): String(localized: "网络错误：\(m)")
        case .interrupted(let cause, _): cause.description
        case .refusal(let m): String(localized: "模型拒绝回答") + (m.map { "：\($0)" } ?? "")
        case .truncated: String(localized: "输出被截断（达到 max_tokens）")
        case .invalidResponse: String(localized: "无法解析服务端响应")
        case .planUsageLimit(let m): String(localized: "订阅额度已用尽") + (m.isEmpty ? "" : "：\(m)")
        case .planNotEligible(let m): String(localized: "当前订阅套餐不能用于此功能") + (m.isEmpty ? "" : "：\(m)")
        case .signInRequired(let m): String(localized: "需要登录：\(m)")
        case .toolNotFound(let m): String(localized: "找不到程序：\(m)")
        case .local(let m): String(localized: "本地错误：\(m)")
        }
    }
}

/// ChatGPT 订阅账户的登录状态（ADR-0005）。登录与令牌都在 Hub 上。
public struct ChatGPTAccountStatus: Sendable, Equatable {
    public var signedIn: Bool
    public var email: String?
    public var planUsageGranted: Bool
    public var needsWelcome: Bool

    public init(signedIn: Bool, email: String?, planUsageGranted: Bool, needsWelcome: Bool) {
        self.signedIn = signedIn
        self.email = email
        self.planUsageGranted = planUsageGranted
        self.needsWelcome = needsWelcome
    }
}

/// ChatGPT 订阅可用的一个模型（`GET /v1/models`）。
public struct ChatGPTModel: Sendable, Equatable, Identifiable {
    public let slug: String
    public let displayName: String
    public var id: String { slug }

    public init(slug: String, displayName: String) {
        self.slug = slug
        self.displayName = displayName
    }
}

/// Hub 所在机器上 Claude Code 程序的检测结果。
public struct ClaudeCodeStatus: Sendable, Equatable {
    public let executable: URL
    public let version: String
    public let loggedIn: Bool
    /// 例如 `claude.ai`、`api_key`。只有 `claude.ai` 才使用订阅额度。
    public let authMethod: String?
    /// 例如 `pro`、`max`。
    public let subscriptionType: String?

    public var usesSubscription: Bool { loggedIn && authMethod == "claude.ai" }

    public init(executable: URL, version: String, loggedIn: Bool, authMethod: String?, subscriptionType: String?) {
        self.executable = executable
        self.version = version
        self.loggedIn = loggedIn
        self.authMethod = authMethod
        self.subscriptionType = subscriptionType
    }
}

/// 记忆整理（与记忆生成、按需隐私分类）使用的模型（ADR-0004 / ADR-0005）。界面文字（`Mode.title`、`serviceName`）在 App 里。
/// 保存在 Hub 的设置里；API Key 与 ChatGPT 令牌不在这里，由 Hub 保管。
public struct ConsolidationModelConfiguration: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        /// 未配置。旧版表示内置的本机 MLX 模型；内置推理移除之后只剩这个含义，取值不变，保持旧配置可读。
        case local
        /// Anthropic / OpenAI 兼容服务，API Key 可选（ADR-0004）。
        case apiKey
        /// ChatGPT 订阅额度，经官方 Sign in with ChatGPT（ADR-0005）。
        case chatgptPlan
        /// Claude 订阅额度，经已登录的 Claude Code CLI（ADR-0005）。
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
    public var openaiBaseURL = "https://api.openai.com/v1"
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
}
