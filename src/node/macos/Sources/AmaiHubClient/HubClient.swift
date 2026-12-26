import AmaiCore
import Foundation
import SwiftProtobuf

/// Hub 的协议客户端：同机的 Unix socket 或到其他机器的 TLS（`HubEndpoint`）上的 Connect 一元调用与服务端流（`application/proto` /
/// `application/connect+proto`），加上普通的 HTTP 请求（图像的读取与上传、管理端点）。
///
/// - 每个需要认证的请求都带 `Authorization: Bearer <令牌>` 与 `Amai-Protocol-Version`（session.proto 的约定）；
///   令牌由 `HubAuthenticator` 给出。Hub 回 UNAUTHENTICATED 时换一个令牌重试一次（令牌过期、Hub 重启后本地令牌换了）。
/// - 超时：每次调用有时限（默认取配置），同时以 `Connect-Timeout-Ms` 告诉 Hub；到时取消请求并报 `HubTransportError.timedOut`。
/// - 取消：调用方的 Task 被取消时断开这次请求用的连接，Hub 随之取消处理（connect-go 按连接断开取消 context）。
/// - 错误：Hub 的结论是 `HubCallError`（Connect 错误码与说明），传输层的失败是 `HubTransportError`，认证是 `HubAuthError`。
///
/// 访问主体由连接的认证得出（同机：对端凭据加令牌；其他设备：配对登记的设备密钥换来的令牌），请求里没有主体字段。
public final class HubClient: Sendable {
    public struct Configuration: Sendable {
        /// Hub 在哪里。
        public var endpoint: HubEndpoint
        /// 这个 Node 说的协议版本（`Amai-Protocol-Version`）。
        public var protocolVersion: Int
        /// 没有单独给出时限的调用用它。
        public var defaultTimeout: TimeInterval
        /// 同时在途的一元调用数（Hub 的每设备上限是 4，流也占位置）。
        public var maxConcurrentUnary: Int
        /// 一元调用响应体的上限：超过时断开，不把无界的数据读进内存。
        public var maxResponseBytes: Int
        /// 服务端流里单条消息的上限。
        public var maxStreamMessageBytes: Int

        public init(
            endpoint: HubEndpoint, protocolVersion: Int = 1, defaultTimeout: TimeInterval = 30, maxConcurrentUnary: Int = 3,
            maxResponseBytes: Int = 256 << 20, maxStreamMessageBytes: Int = 64 << 20
        ) {
            self.endpoint = endpoint
            self.protocolVersion = protocolVersion
            self.defaultTimeout = defaultTimeout
            self.maxConcurrentUnary = maxConcurrentUnary
            self.maxResponseBytes = maxResponseBytes
            self.maxStreamMessageBytes = maxStreamMessageBytes
        }

        /// 同机的 Hub：Unix socket。
        public init(
            socketPath: String, protocolVersion: Int = 1, defaultTimeout: TimeInterval = 30, maxConcurrentUnary: Int = 3,
            maxResponseBytes: Int = 256 << 20, maxStreamMessageBytes: Int = 64 << 20
        ) {
            self.init(
                endpoint: .unixSocket(socketPath), protocolVersion: protocolVersion, defaultTimeout: defaultTimeout,
                maxConcurrentUnary: maxConcurrentUnary, maxResponseBytes: maxResponseBytes, maxStreamMessageBytes: maxStreamMessageBytes
            )
        }
    }

    /// 普通 HTTP 请求的响应。头名是小写的。
    public struct HTTPResponse: Sendable {
        public var status: Int
        public var headers: [String: String]
        public var body: Data
    }

    public let configuration: Configuration
    let authenticator: any HubAuthenticator
    let pool: ConnectionPool

    public init(configuration: Configuration, authenticator: any HubAuthenticator) {
        self.configuration = configuration
        self.authenticator = authenticator
        pool = ConnectionPool(endpoint: configuration.endpoint, limit: configuration.maxConcurrentUnary)
    }

    /// 关掉空闲的连接。在途的调用不受影响。
    public func close() async { await pool.closeAll() }

    // MARK: 一元调用

    /// Connect 一元调用。`procedure` 写作 `amai.v1.MemoryService/GetMemory`。`headers` 是附加的请求头（测试构建的读取主体等）。
    public func unary<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, as _: Reply.Type = Reply.self, timeout: TimeInterval? = nil, headers: [String: String] = [:]
    ) async throws -> Reply {
        try await unaryWithHeaders(procedure, request, as: Reply.self, timeout: timeout, headers: headers).reply
    }

    /// 同上，另外返回响应头（小写的头名）。
    public func unaryWithHeaders<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, as _: Reply.Type = Reply.self, timeout: TimeInterval? = nil, headers: [String: String] = [:]
    ) async throws -> (reply: Reply, headers: [String: String]) {
        let body: Data = try request.serializedData()
        let seconds = timeout ?? configuration.defaultTimeout
        var extra = headers
        extra["Content-Type"] = "application/proto"
        extra["Connect-Protocol-Version"] = "1"
        extra["Connect-Timeout-Ms"] = String(Int((seconds * 1000).rounded(.up)))
        let sent = extra
        let response = try await authenticated(procedure: procedure, timeout: seconds) { token in
            try await self.exchange(method: "POST", path: "/" + procedure, headers: self.merge(sent, token: token), body: body)
        }
        guard response.status == 200 else {
            throw HubCallError.decode(procedure: procedure, status: response.status, body: response.body)
        }
        return (try Reply(serializedBytes: response.body), response.headers)
    }

    /// 不带令牌的一元调用：只给 `SessionService` 的 Hello、Pair、CreateChallenge、Login 用。
    public func anonymousUnary<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, as _: Reply.Type = Reply.self, timeout: TimeInterval? = nil
    ) async throws -> Reply {
        let body: Data = try request.serializedData()
        let seconds = timeout ?? configuration.defaultTimeout
        let headers = [
            ("Content-Type", "application/proto"), ("Connect-Protocol-Version", "1"),
            ("Amai-Protocol-Version", String(configuration.protocolVersion)),
        ]
        let response = try await Self.withTimeout(seconds, procedure: procedure) {
            try await self.exchange(method: "POST", path: "/" + procedure, headers: headers, body: body)
        }
        guard response.status == 200 else {
            throw HubCallError.decode(procedure: procedure, status: response.status, body: response.body)
        }
        return try Reply(serializedBytes: response.body)
    }

    // MARK: 普通 HTTP

    /// 带认证的普通 HTTP 请求（`GET /v1/observations/{id}/image`、`PUT /v1/blobs/{sha256}`、管理端点）。
    /// 非 2xx 的状态原样返回，由调用方判断（图像的 404 是正常的结论）；只有 401 会换令牌重试一次。
    public func http(
        method: String, path: String, contentType: String? = nil, body: Data = Data(), timeout: TimeInterval? = nil, headers: [String: String] = [:]
    ) async throws -> HTTPResponse {
        var extra = headers
        if let contentType { extra["Content-Type"] = contentType }
        let sent = extra
        return try await authenticated(procedure: "\(method) \(path)", timeout: timeout ?? configuration.defaultTimeout) { token in
            try await self.exchange(method: method, path: path, headers: self.merge(sent, token: token), body: body)
        }
    }

    /// 只带给定令牌的普通请求（设备认证用本地令牌申请配对码）。不重试。
    func http(method: String, path: String, bearer: String, contentType: String?, body: Data, timeout: TimeInterval) async throws -> HTTPResponse {
        var extra: [String: String] = [:]
        if let contentType { extra["Content-Type"] = contentType }
        let sent = extra
        return try await Self.withTimeout(timeout, procedure: "\(method) \(path)") {
            try await self.exchange(method: method, path: path, headers: self.merge(sent, token: bearer), body: body)
        }
    }

    // MARK: 服务端流

    /// Connect 服务端流。返回的序列在 Hub 发完时结束；Hub 以错误结束时抛出 `HubCallError`。
    /// 取消迭代（或丢弃序列）即断开连接，Hub 随之取消处理。流没有总时限（`WatchChanges` 可以一直开着）；
    /// `firstMessageTimeout` 限制建立连接到收到响应头的时间。
    public func serverStream<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, as _: Reply.Type = Reply.self, headers: [String: String] = [:],
        firstMessageTimeout: TimeInterval? = nil
    ) -> AsyncThrowingStream<Reply, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runStream(
                        procedure, request, headers: headers, headTimeout: firstMessageTimeout ?? self.configuration.defaultTimeout
                    ) { (reply: Reply) in continuation.yield(reply) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runStream<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, headers: [String: String], headTimeout: TimeInterval, yield: (Reply) -> Void
    ) async throws {
        var envelope = Data()
        let message: Data = try request.serializedData()
        envelope.append(0)
        envelope.append(contentsOf: Self.bigEndian(UInt32(message.count)))
        envelope.append(message)
        var extra = headers
        extra["Content-Type"] = "application/connect+proto"
        extra["Connect-Protocol-Version"] = "1"
        let sent = extra
        let body = envelope

        var rejected: String?
        for attempt in 0..<2 {
            let token = try await authenticator.token(client: self, invalidating: rejected)
            let connection = HTTPConnection(endpoint: configuration.endpoint)
            defer { connection.cancel() }
            let head = try await Self.withTimeout(headTimeout, procedure: procedure) { () async throws -> HTTPHead in
                try await connection.open()
                try await connection.send(method: "POST", path: "/" + procedure, headers: self.merge(sent, token: token), body: body)
                return try await connection.readHead()
            }
            guard head.status == 200 else {
                let body = (try? await connection.readBody(head, limit: 1 << 20)) ?? Data()
                let error = HubCallError.decode(procedure: procedure, status: head.status, body: body)
                if error.code == .unauthenticated, attempt == 0 {
                    rejected = token
                    continue
                }
                throw error
            }
            var parser = EnvelopeParser(limit: configuration.maxStreamMessageBytes)
            while let piece = try await connection.readBodyPiece(head) {
                parser.append(piece)
                while let frame = try parser.next() {
                    if frame.flags & 0x02 != 0 {
                        if let error = try Self.endOfStreamError(procedure: procedure, frame.payload) { throw error }
                        return
                    }
                    guard frame.flags & 0x01 == 0 else { throw HubTransportError.malformedResponse("compressed stream message") }
                    yield(try Reply(serializedBytes: frame.payload))
                }
            }
            // 没有收到结束标记就断开了：不能当作正常结束。
            throw HubTransportError.closed
        }
        throw HubTransportError.closed
    }

    /// 结束消息是 JSON：`{"error": {"code": "...", "message": "..."}, "metadata": {...}}`；没有 error 表示正常结束。
    static func endOfStreamError(procedure: String, _ payload: Data) throws -> HubCallError? {
        struct End: Decodable {
            struct Failure: Decodable { var code: String?; var message: String? }
            var error: Failure?
        }
        guard !payload.isEmpty else { return nil }
        guard let end = try? JSONDecoder().decode(End.self, from: payload) else {
            throw HubTransportError.malformedResponse("end-of-stream message")
        }
        guard let error = end.error else { return nil }
        return HubCallError(procedure: procedure, httpStatus: 200, code: HubErrorCode(error.code ?? "unknown"), message: error.message ?? "")
    }

    // MARK: 内部

    /// 带令牌执行一次请求；Hub 回 401（UNAUTHENTICATED）时作废这个令牌，换一个再试一次。
    private func authenticated(
        procedure: String, timeout: TimeInterval, _ send: @escaping @Sendable (String) async throws -> HTTPResponse
    ) async throws -> HTTPResponse {
        let token = try await authenticator.token(client: self, invalidating: nil)
        let first = try await Self.withTimeout(timeout, procedure: procedure) { try await send(token) }
        guard first.status == 401 else { return first }
        let renewed = try await authenticator.token(client: self, invalidating: token)
        return try await Self.withTimeout(timeout, procedure: procedure) { try await send(renewed) }
    }

    /// 在连接池里的一条连接上走一次请求与响应。
    private func exchange(method: String, path: String, headers: [(String, String)], body: Data) async throws -> HTTPResponse {
        let (connection, isNew) = try await pool.acquire()
        do {
            if isNew { try await connection.open() }
            try await connection.send(method: method, path: path, headers: headers, body: body)
            let head = try await connection.readHead()
            // HEAD 的响应没有响应体（Go 的 net/http 也不给 Content-Length）：不读，否则会把它当成格式错误。
            let data = method == "HEAD" ? Data() : try await connection.readBody(head, limit: configuration.maxResponseBytes)
            await pool.release(connection, reusable: !head.closesConnection)
            return HTTPResponse(status: head.status, headers: head.headers, body: data)
        } catch {
            // 半途出错的连接不再复用。复用的连接可能已被 Hub 按空闲超时关掉，或者 Hub 进程重启过（一体形态下 App 监管的
            // Hub 崩溃后被重新拉起，池里的连接指向已经不在的进程）：在新连接上重试一次（请求没有到达新的进程）。
            connection.cancel()
            await pool.release(connection, reusable: false)
            if !isNew, !Task.isCancelled, let transport = error as? HubTransportError {
                switch transport {
                case .closed, .connectionFailed:
                    return try await exchange(method: method, path: path, headers: headers, body: body)
                case .malformedResponse, .timedOut, .hubIdentityMismatch:
                    break
                }
            }
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// 令牌、协议版本与附加的头。
    private func merge(_ headers: [String: String], token: String) -> [(String, String)] {
        var out = [("Authorization", "Bearer \(token)"), ("Amai-Protocol-Version", String(configuration.protocolVersion))]
        out += headers.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        return out
    }

    static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    /// 在时限内完成 `operation`，否则取消它并报超时。调用方被取消时一并取消。
    ///
    /// 计时器是 `Deadline` 的 dispatch 计时器，不是与操作赛跑的 `Task.sleep`：后者被取消之后要到原定时限才释放，
    /// 每次调用留下约 0.7 KB，时限长、调用多时会积累（docs/audits/2026-12-16-memory-footprint.md §2.2）。
    static func withTimeout<T: Sendable>(_ seconds: TimeInterval, procedure: String, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Deadline.run(
            seconds: max(0.001, seconds),
            timeoutError: { HubTransportError.timedOut(procedure: procedure, seconds: seconds) },
            operation
        )
    }
}

/// Connect 流的信封：1 字节标志、4 字节大端长度、消息体。
struct EnvelopeParser {
    struct Frame {
        var flags: UInt8
        var payload: Data
    }

    let limit: Int
    private var buffer = Data()

    init(limit: Int) { self.limit = limit }

    mutating func append(_ data: Data) { buffer.append(data) }

    mutating func next() throws -> Frame? {
        guard buffer.count >= 5 else { return nil }
        let bytes = [UInt8](buffer.prefix(5))
        let length = Int(bytes[1]) << 24 | Int(bytes[2]) << 16 | Int(bytes[3]) << 8 | Int(bytes[4])
        guard length <= limit else { throw HubTransportError.malformedResponse("stream message exceeds \(limit) bytes") }
        guard buffer.count >= 5 + length else { return nil }
        let start = buffer.startIndex
        let payload = Data(buffer[(start + 5)..<(start + 5 + length)])
        buffer.removeSubrange(start..<(start + 5 + length))
        return Frame(flags: bytes[0], payload: payload)
    }
}
