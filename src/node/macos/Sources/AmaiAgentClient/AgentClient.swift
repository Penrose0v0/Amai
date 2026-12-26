import AmaiCore
import AmaiHubClient
import Foundation

/// Agent 的普通请求（amai-agent 的 docs/api.md「其他接口」）。对话经常驻连接（`AgentLink`）；这些请求不多，每次新开一条连接。
public struct AgentClient: Sendable {
    public let endpoint: AgentEndpoint

    public init(endpoint: AgentEndpoint) { self.endpoint = endpoint }

    /// 会话，最近用过的在前。
    public func sessions(limit: Int = 50) async throws -> [AgentSession] {
        try await call("GET", "/v1/sessions?limit=\(limit)")
    }

    /// 用 Agent 的缺省设置（执行层、工作目录、权限）开始一个会话。
    public func createSession() async throws -> AgentSession {
        try await call("POST", "/v1/sessions", body: [String: String]())
    }

    public func deleteSession(_ id: String) async throws {
        _ = try await exchange("DELETE", "/v1/sessions/\(id)")
    }

    public func messages(in session: String) async throws -> [AgentMessage] {
        try await call("GET", "/v1/sessions/\(session)/messages")
    }

    public func settings() async throws -> AgentSettings {
        try await call("GET", "/v1/settings")
    }

    /// 改设置。Agent 随后以新设置重新开始，连接断开片刻；有任务在执行时拒绝（`busy`）。
    public func change(_ settings: AgentSettingsChange) async throws {
        _ = try await exchange("PATCH", "/v1/settings", body: AgentJSON.encode(settings))
    }

    /// Agent 现在能不能连上 Amai。它要真的去连一次。
    public func amai() async throws -> AgentAmaiState {
        try await call("GET", "/v1/amai")
    }

    /// 让 Agent 不再接受一台配对过的设备。
    public func removeClient(_ id: String) async throws {
        _ = try await exchange("DELETE", "/v1/clients/\(id)")
    }

    func call<Reply: Decodable>(_ method: String, _ path: String, body: (some Encodable)? = String?.none) async throws -> Reply {
        try AgentJSON.decode(Reply.self, try await exchange(method, path, body: body.map { try AgentJSON.encode($0) } ?? Data()))
    }

    /// 一次请求与响应；不是 2xx 时抛出 Agent 给出的错误。
    func exchange(_ method: String, _ path: String, body: Data = Data(), timeout: TimeInterval = 20) async throws -> Data {
        var headers = [("Content-Type", "application/json"), ("Connection", "close")]
        let token = try endpoint.token()
        if !token.isEmpty { headers.append(("Authorization", "Bearer \(token)")) }
        let sent = headers
        let connection = HTTPConnection(to: endpoint.address, pinned: endpoint.pinned())
        defer { connection.cancel() }
        let status: Int, reply: Data
        do {
            (status, reply) = try await Deadline.run(seconds: timeout, timeoutError: { AgentError.unreachable("timed out") }) {
                try await connection.open()
                try await connection.send(method: method, path: path, headers: sent, body: body)
                let head = try await connection.readHead()
                return (head.status, try await connection.readBody(head, limit: 64 << 20))
            }
        } catch {
            throw AgentError.from(error)
        }
        if (200..<300).contains(status) { return reply }
        struct Failure: Decodable { var error: AgentProblem; var attemptsLeft: Int? }
        let failure = try? AgentJSON.decode(Failure.self, reply)
        if status == 401 { throw AgentError.unauthorized }
        if let left = failure?.attemptsLeft { throw WrongPairingCode(attemptsLeft: left) }
        throw AgentError.refused(failure?.error ?? AgentProblem(code: "failed", message: "HTTP \(status)"))
    }
}

/// 只在配对时出现（`AgentPairing`）。
struct WrongPairingCode: Error {
    var attemptsLeft: Int
}
