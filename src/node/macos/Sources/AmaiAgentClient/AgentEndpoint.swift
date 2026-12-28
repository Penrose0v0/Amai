import AmaiHubClient
import Foundation
import Network

/// Amai Agent 在哪里、怎样连（amai-agent 的 docs/api.md「谁能访问」）。
public enum AgentEndpoint: Sendable, Equatable {
    /// 这台 Mac 上的 Agent：只监听本机地址，明文 HTTP。令牌在它的数据目录里，只有当前用户能读，每次用时读取。
    case local(port: UInt16, tokenFile: URL)
    /// 另一台机器上的 Agent：TLS 1.3，固定配对时确认过的证书。令牌由这台设备生成、配对时登记（`AgentPairing`）。
    case remote(RemoteHubAddress, token: String)

    func token() throws -> String {
        switch self {
        case .remote(_, let token): return token
        case .local(_, let file):
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { throw AgentError.unreachable("no token at \(file.lastPathComponent)") }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// TLS 的指纹校验；本机的明文连接没有。
    func pinned() -> PinnedTLS? {
        if case .remote(let address, _) = self { PinnedTLS(fingerprint: address.fingerprint) } else { nil }
    }

    var address: NWEndpoint {
        switch self {
        case .local(let port, _): .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        case .remote(let address, _): address.endpoint
        }
    }

    func webSocketURL(_ path: String) -> URL? {
        switch self {
        case .local(let port, _): URL(string: "ws://127.0.0.1:\(port)\(path)")
        case .remote(let address, _): URL(string: "wss://\(address.text)\(path)")
        }
    }
}

public enum AgentError: Error, Sendable, Equatable {
    /// 连不上，或中途断开：Agent 没有运行、那台机器不在线、网络不通。
    case unreachable(String)
    /// 对方出示的证书不是配对时的那一张。
    case identityMismatch
    /// 令牌无效：这台设备已经从 Agent 上移除，要重新配对。
    case unauthorized
    /// 现在没有连接，请求没有发出。
    case notConnected
    /// Agent 拒绝了请求。
    case refused(AgentProblem)
    case malformed(String)
    /// 配对：地址的格式不对。
    case invalidAddress
    /// 配对：对方接受了验证码，却证明不了自己也知道它。
    case notVerified

    /// 传输层的错误换成这里的说法；其余原样返回。
    static func from(_ error: any Error) -> any Error {
        switch error {
        case HubTransportError.hubIdentityMismatch: AgentError.identityMismatch
        case HubTransportError.malformedResponse(let reason): AgentError.malformed(reason)
        case let error as HubTransportError: AgentError.unreachable("\(error)")
        default: error
        }
    }
}

/// Agent 给出的错误。`code` 供程序判断，`message` 是给人看的说明（英文）。
public struct AgentProblem: Sendable, Equatable, Decodable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}
