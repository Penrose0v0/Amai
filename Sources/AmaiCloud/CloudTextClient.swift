import AmaiCore
import Foundation

/// 云端文本模型提供商（ADR-0004）。只用于记忆整理；抽取层始终本地。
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

/// 一次文本生成请求。`schemaJSON` 为 JSON Schema 的序列化字符串，
/// 提供时用 API 的结构化输出保证返回合法 JSON。
public struct CloudRequest: Sendable, Equatable {
    public var system: String
    public var user: String
    public var maxTokens: Int
    public var schemaName: String?
    public var schemaJSON: String?

    public init(system: String, user: String, maxTokens: Int, schemaName: String? = nil, schemaJSON: String? = nil) {
        self.system = system
        self.user = user
        self.maxTokens = maxTokens
        self.schemaName = schemaName
        self.schemaJSON = schemaJSON
    }
}

public struct CloudResponse: Sendable, Equatable {
    public let text: String
    public let model: String
    public let inputTokens: Int
    public let outputTokens: Int
    /// 命中缓存的输入 token（包含在 `inputTokens` 里）。不报告的后端为 0。
    public var cachedInputTokens: Int = 0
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

    /// 非流式路径的重试判定，与 `TransientFailure.isTransient` 是同一个定义。
    var isRetryable: Bool { isTransient }

    /// 把 `Retry-After` 给出的等待时间记到错误上。只有限流与服务端错误带这个信息。
    func withRetryAfter(_ seconds: TimeInterval?) -> CloudError {
        guard let seconds else { return self }
        switch self {
        case .rateLimited: return .rateLimited(retryAfter: seconds)
        case .server(let code, _): return .server(code, retryAfter: seconds)
        default: return self
        }
    }

    /// 瞬时失败发生之前服务端已经报告过用量时，把用量附在错误上；没有用量、或错误不是瞬时的，原样返回。
    func attaching(_ usage: ChatUsage) -> CloudError {
        guard isTransient, usage != ChatUsage() else { return self }
        if case .interrupted = self { return self }
        return .interrupted(self, usage: usage)
    }
}

/// 哪些云端错误值得重发同一份请求（`docs/host-client-architecture.md` §12.2）。
///
/// 瞬时：网络错误（含流在结束之前中断）、限流（429）、服务端错误（5xx、408）。
/// 不是瞬时：鉴权与登录、参数错误、内容被拒、输出被截断、订阅额度用尽、本地错误——重发同一份请求结果不会变。
/// 这里只回答"重发有没有可能成功"；重放是否安全由调用方判断（助手在已经输出文字之后不重放）。
extension CloudError: TransientFailure {
    public var isTransient: Bool {
        switch self {
        case .rateLimited, .server, .network: true
        case .interrupted(let cause, _): cause.isTransient
        default: false
        }
    }

    public var retryAfter: TimeInterval? {
        switch self {
        case .rateLimited(let seconds), .server(_, let seconds): seconds
        case .interrupted(let cause, _): cause.retryAfter
        default: nil
        }
    }

    public var consumedUsage: ChatUsage? {
        if case .interrupted(_, let usage) = self { return usage }
        return nil
    }

    public var failureCategory: String {
        switch self {
        case .missingAPIKey: "missing_api_key"
        case .missingModel: "missing_model"
        case .unauthorized: "unauthorized"
        case .badRequest: "bad_request"
        case .rateLimited: "rate_limited"
        case .server(let code, _): "server_\(code)"
        case .network: "network"
        case .interrupted(let cause, _): cause.failureCategory
        case .refusal: "refusal"
        case .truncated: "truncated"
        case .invalidResponse: "invalid_response"
        case .planUsageLimit: "plan_usage_limit"
        case .planNotEligible: "plan_not_eligible"
        case .signInRequired: "sign_in_required"
        case .toolNotFound: "tool_not_found"
        case .local: "local"
        }
    }
}

public protocol CloudTextClient: Sendable {
    /// 例如 `anthropic:claude-opus-5-5`。写入整理日志。
    var identifier: String { get }
    func generate(_ request: CloudRequest) async throws -> CloudResponse
}

// MARK: - Transport

/// HTTP 发送与重试。`sleep` 可注入，测试中不真正等待。
public struct HTTPTransport: Sendable {
    public var session: URLSession
    public var maxRetries: Int
    public var sleep: @Sendable (TimeInterval) async -> Void

    public init(
        session: URLSession = .shared,
        maxRetries: Int = 2,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) {
        self.session = session
        self.maxRetries = maxRetries
        self.sleep = sleep
    }

    /// 429、5xx 与网络错误按 2、4 秒退避重试；其余状态码交给 `mapError` 转成错误。
    func send(
        _ request: URLRequest,
        mapError: (Int, Data) -> CloudError
    ) async throws -> Data {
        var attempt = 0
        while true {
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
                if (200..<300).contains(http.statusCode) { return data }
                throw mapError(http.statusCode, data)
            } catch let error as CloudError {
                guard error.isRetryable, attempt < maxRetries else { throw error }
            } catch let error as URLError {
                let mapped = CloudError.network(error.code == .timedOut ? String(localized: "请求超时") : "\(error.code.rawValue)")
                guard attempt < maxRetries else { throw mapped }
            }
            attempt += 1
            await sleep(pow(2, Double(attempt)))
        }
    }

    static func errorMessage(_ data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        if let err = obj["error"] as? [String: Any], let message = err["message"] as? String {
            return String(message.prefix(200))
        }
        return ""
    }

    static func standardError(status: Int, data: Data) -> CloudError {
        let message = errorMessage(data)
        switch status {
        case 401, 403: return .unauthorized(message)
        case 429: return .rateLimited()
        // 408：服务端等请求超时，重发即可，与 5xx 同样处理。
        case 408, 500...599: return .server(status)
        default: return .badRequest(message.isEmpty ? "HTTP \(status)" : message)
        }
    }
}
