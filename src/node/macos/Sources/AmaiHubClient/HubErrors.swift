import Foundation

/// Connect 协议的错误码（https://connectrpc.com/docs/protocol#error-codes）。不认识的原样保留。
public enum HubErrorCode: Hashable, Sendable, CustomStringConvertible {
    case canceled, unknown, invalidArgument, deadlineExceeded, notFound, alreadyExists, permissionDenied, resourceExhausted
    case failedPrecondition, aborted, outOfRange, unimplemented, `internal`, unavailable, dataLoss, unauthenticated
    /// 不在上面的取值（包括 HTTP 层的失败，写作 `http_<状态码>`）。
    case other(String)

    public init(_ name: String) {
        switch name {
        case "canceled": self = .canceled
        case "unknown": self = .unknown
        case "invalid_argument": self = .invalidArgument
        case "deadline_exceeded": self = .deadlineExceeded
        case "not_found": self = .notFound
        case "already_exists": self = .alreadyExists
        case "permission_denied": self = .permissionDenied
        case "resource_exhausted": self = .resourceExhausted
        case "failed_precondition": self = .failedPrecondition
        case "aborted": self = .aborted
        case "out_of_range": self = .outOfRange
        case "unimplemented": self = .unimplemented
        case "internal": self = .internal
        case "unavailable": self = .unavailable
        case "data_loss": self = .dataLoss
        case "unauthenticated": self = .unauthenticated
        default: self = .other(name)
        }
    }

    public var name: String {
        switch self {
        case .canceled: "canceled"
        case .unknown: "unknown"
        case .invalidArgument: "invalid_argument"
        case .deadlineExceeded: "deadline_exceeded"
        case .notFound: "not_found"
        case .alreadyExists: "already_exists"
        case .permissionDenied: "permission_denied"
        case .resourceExhausted: "resource_exhausted"
        case .failedPrecondition: "failed_precondition"
        case .aborted: "aborted"
        case .outOfRange: "out_of_range"
        case .unimplemented: "unimplemented"
        case .internal: "internal"
        case .unavailable: "unavailable"
        case .dataLoss: "data_loss"
        case .unauthenticated: "unauthenticated"
        case .other(let name): name
        }
    }

    public var description: String { name }

    /// HTTP 状态码到 Connect 错误码（Connect 协议规定的对应；响应体不是 Connect 的错误 JSON 时用）。
    static func fromHTTP(_ status: Int) -> HubErrorCode {
        switch status {
        case 400: .invalidArgument
        case 401: .unauthenticated
        case 403: .permissionDenied
        case 404: .notFound
        case 408: .deadlineExceeded
        case 409: .aborted
        case 412: .failedPrecondition
        case 413: .resourceExhausted
        case 429: .unavailable
        case 431: .resourceExhausted
        case 501: .unimplemented
        case 502, 503, 504: .unavailable
        default: .other("http_\(status)")
        }
    }
}

/// Hub 拒绝了一次调用：Connect 的错误码与说明。说明不含内容（Hub 的约定：只有字段名、标识与原因类别）。
public struct HubCallError: Error, CustomStringConvertible, Sendable, Equatable {
    public var procedure: String
    public var httpStatus: Int
    public var code: HubErrorCode
    public var message: String

    public init(procedure: String, httpStatus: Int, code: HubErrorCode, message: String) {
        self.procedure = procedure
        self.httpStatus = httpStatus
        self.code = code
        self.message = message
    }

    public var description: String {
        "Hub 拒绝了 \(procedure)：\(code)（HTTP \(httpStatus)）\(message.isEmpty ? "" : "：\(message)")"
    }

    /// Connect 的错误体是 JSON：`{"code": "...", "message": "..."}`。读不出时按 HTTP 状态码给出错误码。
    public static func decode(procedure: String, status: Int, body: Data) -> HubCallError {
        struct Body: Decodable { var code: String?; var message: String?; var error: String? }
        let decoded = try? JSONDecoder().decode(Body.self, from: body)
        let code = (decoded?.code ?? decoded?.error).map(HubErrorCode.init) ?? HubErrorCode.fromHTTP(status)
        return HubCallError(procedure: procedure, httpStatus: status, code: code, message: decoded?.message ?? "")
    }
}

/// 传输层的失败：连不上、连接中途断开、响应格式不对、超时。都不是 Hub 的业务结论。
public enum HubTransportError: Error, CustomStringConvertible, Sendable, Equatable {
    case connectionFailed(String)
    /// 对方出示的证书不是配对时固定的那一张：不是这个 Hub，或 Hub 换了身份（需要重新配对）。请求没有发出。
    case hubIdentityMismatch
    case malformedResponse(String)
    case closed
    /// 调用超过了给定的时限（`HubClient` 的超时）。
    case timedOut(procedure: String, seconds: Double)

    public var description: String {
        switch self {
        case .connectionFailed(let reason): "连不上 Hub：\(reason)"
        case .hubIdentityMismatch: "对方不是配对时的那个 Hub（证书指纹不符）"
        case .malformedResponse(let reason): "Hub 的响应格式不对：\(reason)"
        case .closed: "Hub 关闭了连接"
        case .timedOut(let procedure, let seconds): "\(procedure) 在 \(seconds) 秒内没有完成"
        }
    }
}

/// 设备身份与认证的失败。
public enum HubAuthError: Error, CustomStringConvertible, Sendable, Equatable {
    /// 读不到本地引导令牌（Hub 没有运行过、数据目录不对、权限不够）。
    case localTokenUnavailable(String)
    /// 设备还没有配对，也没有可用的配对方式。
    case notPaired
    /// 设备密钥的存储读写失败（钥匙串）。
    case keyStore(String)
    /// 配对或登录被 Hub 拒绝。
    case rejected(HubCallError)

    public var description: String {
        switch self {
        case .localTokenUnavailable(let reason): "读不到 Hub 的本地令牌：\(reason)"
        case .notPaired: "这台设备还没有与 Hub 配对"
        case .keyStore(let reason): "设备密钥的存储出错：\(reason)"
        case .rejected(let error): "Hub 拒绝了设备认证：\(error)"
        }
    }
}
