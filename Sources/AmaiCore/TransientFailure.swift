import Foundation

// 模型调用的"瞬时失败"契约。
//
// 错误类型定义在各 Provider 的模块里（`CloudError` 等），调用方（Agent 循环、助手）看不到它们，
// 也不应该依赖它们。这里给出一个跨模块可见的标记：错误自己说明"换个时间重发同一份请求有没有可能成功"。
// 是否真的重发由调用方决定——只有调用方知道重放是否安全（例如已经显示给用户的文字不能重放）。

/// 一个错误是否属于瞬时失败，以及服务端建议等多久。
public protocol TransientFailure: Error {
    /// 重发同一份请求有可能成功：网络错误、限流、服务端过载、流在结束之前中断。
    /// 鉴权失败、参数错误、内容被拒这类重发也不会变的失败为 false。
    var isTransient: Bool { get }
    /// 服务端要求的等待时间（`Retry-After`），秒。没有给出时为 nil。
    var retryAfter: TimeInterval? { get }
    /// 错误的类别，写进运行记录与日志（如 `network`、`rate_limited`、`server_503`）。
    /// 只能是固定的短代码，**不得**带有请求、响应或错误描述的内容。
    var failureCategory: String { get }
    /// 失败的这次调用已知消耗的用量（服务端在流中断之前报告过的）。不知道时为 nil。
    var consumedUsage: ChatUsage? { get }
}

extension TransientFailure {
    public var retryAfter: TimeInterval? { nil }
    public var consumedUsage: ChatUsage? { nil }
}

/// 网络层的错误（`URLError`）：连接类的失败是瞬时的，其余（证书、URL 不合法等）不是。
///
/// 不让 `URLError` 遵循 `TransientFailure`：它经 `NSError` 桥接，装进 `any Error` 之后
/// `as? any TransientFailure` 的动态转换不成立（实测），所以在 `FailureClassification` 里单独判断。
enum TransientURLError {
    static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed:
            true
        default:
            false
        }
    }
}

/// 一次失败按 `TransientFailure` 归类的结果。
public struct FailureClassification: Sendable, Equatable {
    public var isTransient: Bool
    public var retryAfter: TimeInterval?
    public var category: String
    public var consumedUsage: ChatUsage?

    public init(isTransient: Bool, retryAfter: TimeInterval? = nil, category: String, consumedUsage: ChatUsage? = nil) {
        self.isTransient = isTransient
        self.retryAfter = retryAfter
        self.category = category
        self.consumedUsage = consumedUsage
    }

    /// 认两种错误：遵循 `TransientFailure` 的，以及 `URLError`。其余一律不是瞬时的：不认识的失败不重试。
    public init(_ error: any Error) {
        if let failure = error as? any TransientFailure {
            self.init(
                isTransient: failure.isTransient, retryAfter: failure.isTransient ? failure.retryAfter : nil,
                category: failure.failureCategory, consumedUsage: failure.consumedUsage
            )
        } else if let urlError = error as? URLError {
            let transient = TransientURLError.isTransient(urlError)
            self.init(isTransient: transient, category: transient ? "network" : "url_error")
        } else {
            self.init(isTransient: false, category: error is CancellationError ? "cancelled" : "other")
        }
    }
}

/// HTTP `Retry-After` 头的解析（RFC 9110 §10.2.3）：秒数，或一个 HTTP 日期。
public enum RetryAfter {
    /// - Returns: 从 `now` 起要等的秒数（不小于零）；头不存在或无法解析时为 nil。
    public static func seconds(from header: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        // 秒数：规范要求非负整数；有的服务给小数，一并接受。不接受符号、指数与 inf / nan。
        if value.utf8.allSatisfy({ (0x30...0x39).contains($0) || $0 == 0x2E }) {
            guard value.utf8.filter({ $0 == 0x2E }).count <= 1, let seconds = Double(value), seconds.isFinite else { return nil }
            return seconds
        }
        guard let date = httpDate(value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    /// RFC 9110 的三种日期写法：IMF-fixdate、RFC 850、asctime。
    static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}
