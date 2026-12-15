import AmaiCore
import AmaiInferenceWire
import Foundation

/// 推理服务的地址。
public enum InferenceEndpoint: Sendable, Equatable {
    /// 同机的 Unix socket。
    case unixSocket(path: String)
    /// TCP（明文 HTTP）。回环地址用于同机；跨设备部署需要先有传输加密，这里没有实现。
    case tcp(host: String, port: UInt16)

    /// 请求是否留在本机。
    public var isOnDevice: Bool {
        switch self {
        case .unixSocket: true
        case .tcp(let host, _): ["127.0.0.1", "::1", "localhost"].contains(host.lowercased())
        }
    }

    var hostHeader: String {
        switch self {
        case .unixSocket: "localhost"
        case .tcp(let host, let port): "\(host):\(port)"
        }
    }
}

public enum RemoteInferenceError: Error, Equatable {
    /// 与 `AmaiInference.ModelProviderError` 的三种情况一一对应（那个类型在模型运行时的 target 里，这里不依赖它）。
    case modelNotInstalled(String)
    case loadFailed(String)
    case generationFailed(String)
    case unauthorized
    /// 服务返回的其他错误。
    case service(code: String, message: String)
    /// 连不上、连接中断。
    case transport(String)
    /// 流在 `finished` 之前就断了，或者响应不是约定的格式。
    case incompleteStream

    init(_ body: InferenceWire.ErrorBody) {
        switch body.code {
        case InferenceWire.ErrorCode.modelNotInstalled: self = .modelNotInstalled(body.message)
        case InferenceWire.ErrorCode.loadFailed: self = .loadFailed(body.message)
        case InferenceWire.ErrorCode.generationFailed: self = .generationFailed(body.message)
        case InferenceWire.ErrorCode.unauthorized: self = .unauthorized
        default: self = .service(code: body.code, message: body.message)
        }
    }
}

/// 推理服务的客户端：每次调用一个连接，断开连接即取消。
public struct InferenceServiceClient: Sendable {
    public let endpoint: InferenceEndpoint
    private let token: String

    public init(endpoint: InferenceEndpoint, token: String) {
        self.endpoint = endpoint
        self.token = token
    }

    // MARK: - 接口

    public func health() async throws -> InferenceWire.Health {
        try await call("GET", "/v1/health", body: Optional<InferenceWire.ModelCall>.none)
    }

    public func models() async throws -> InferenceWire.ModelsResponse {
        try await call("GET", "/v1/models", body: Optional<InferenceWire.ModelCall>.none)
    }

    public func prepare(_ chat: InferenceWire.ChatCall) async throws {
        let _: Empty = try await call("POST", "/v1/prepare", body: chat)
    }

    public func reset(model: String) async throws {
        let _: Empty = try await call("POST", "/v1/reset", body: InferenceWire.ModelCall(model: model))
    }

    public func setResidency(model: String, idleUnloadSeconds: Double?, warmUp: Bool) async throws {
        let _: Empty = try await call(
            "POST", "/v1/residency", body: InferenceWire.ResidencyCall(model: model, idleUnloadSeconds: idleUnloadSeconds, warmUp: warmUp)
        )
    }

    public func embed(_ texts: [String], kind: TextEmbeddingKind, model: String? = nil) async throws -> InferenceWire.EmbedResponse {
        try await call("POST", "/v1/embed", body: InferenceWire.EmbedCall(model: model, texts: texts, kind: kind == .query ? "query" : "passage"))
    }

    /// 流式生成一轮。取消：终止对返回流的迭代即可——连接随之断开，服务端停止生成并让出闸门。
    public func chat(_ chat: InferenceWire.ChatCall) -> AsyncThrowingStream<ChatEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let task = Task {
            let connection = self.connect()
            defer { connection.cancel() }
            do {
                let head = try await self.send("POST", "/v1/chat", body: try JSONEncoder().encode(chat), on: connection)
                guard head.head.status == 200, head.head.isChunked else {
                    throw try await self.failure(head, on: connection)
                }
                var chunks = ChunkedDecoder()
                var lines = LineBuffer()
                var pending: Data? = head.rest
                var finished = false
                while !finished {
                    guard let data = try await self.next(&pending, on: connection) else { break }
                    for piece in try chunks.feed(data) {
                        for line in lines.feed(piece) {
                            let event = try JSONDecoder().decode(InferenceWire.Event.self, from: line)
                            if event.type == "error" {
                                if event.code == InferenceWire.ErrorCode.cancelled { throw CancellationError() }
                                throw RemoteInferenceError(InferenceWire.ErrorBody(code: event.code ?? "", message: event.message ?? ""))
                            }
                            // 不认识的事件类型跳过：以后服务端加新事件时旧客户端照常工作。
                            guard let converted = event.chatEvent else { continue }
                            continuation.yield(converted)
                            if case .finished = converted { finished = true }
                        }
                    }
                    if chunks.isFinished { break }
                }
                guard finished else { throw RemoteInferenceError.incompleteStream }
                continuation.finish()
            } catch {
                continuation.finish(throwing: Task.isCancelled ? CancellationError() : Self.normalize(error))
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: - 传输

    private struct Empty: Codable {}

    private struct Response {
        var head: HTTPHead
        /// 头部之后已经读到的字节。
        var rest: Data
    }

    private func connect() -> WireConnection {
        switch endpoint {
        case .unixSocket(let path): WireConnection(unixSocketPath: path)
        case .tcp(let host, let port): WireConnection(host: host, port: port)
        }
    }

    private func send(_ method: String, _ path: String, body: Data?, on connection: WireConnection) async throws -> Response {
        try await connection.start()
        var request = HTTPFraming.requestHead(
            method: method, path: path, host: endpoint.hostHeader, token: token,
            contentType: body == nil ? nil : "application/json", contentLength: body?.count ?? 0
        )
        if let body { request.append(body) }
        try await connection.send(request)
        var buffer = Data()
        while true {
            if let split = try HTTPFraming.splitHead(buffer) {
                return Response(head: split.head, rest: Data(buffer[(buffer.startIndex + split.bodyStart)...]))
            }
            guard buffer.count <= HTTPFraming.headLimit, let data = try await connection.receive() else {
                throw RemoteInferenceError.incompleteStream
            }
            buffer.append(data)
        }
    }

    private func next(_ pending: inout Data?, on connection: WireConnection) async throws -> Data? {
        if let data = pending {
            pending = nil
            if !data.isEmpty { return data }
        }
        return try await connection.receive()
    }

    private func body(_ response: Response, on connection: WireConnection) async throws -> Data {
        var data = response.rest
        if let length = response.head.contentLength {
            while data.count < length {
                guard let more = try await connection.receive() else { throw RemoteInferenceError.incompleteStream }
                data.append(more)
            }
            return data.prefix(length)
        }
        while let more = try await connection.receive() { data.append(more) }
        return data
    }

    private func failure(_ response: Response, on connection: WireConnection) async throws -> RemoteInferenceError {
        let data = try await body(response, on: connection)
        if let decoded = try? JSONDecoder().decode(InferenceWire.ErrorResponse.self, from: data) {
            return RemoteInferenceError(decoded.error)
        }
        return response.head.status == 401 ? .unauthorized : .service(code: "http_\(response.head.status ?? 0)", message: "")
    }

    private func call<Body: Encodable, Value: Decodable>(_ method: String, _ path: String, body: Body?) async throws -> Value {
        let connection = connect()
        defer { connection.cancel() }
        do {
            let response = try await send(method, path, body: try body.map { try JSONEncoder().encode($0) }, on: connection)
            guard response.head.status == 200 else { throw try await failure(response, on: connection) }
            return try JSONDecoder().decode(Value.self, from: try await self.body(response, on: connection))
        } catch {
            throw Task.isCancelled ? CancellationError() : Self.normalize(error)
        }
    }

    private static func normalize(_ error: any Error) -> any Error {
        switch error {
        case is RemoteInferenceError, is CancellationError: error
        case let error as WireConnectionError: RemoteInferenceError.transport(String(describing: error))
        default: RemoteInferenceError.incompleteStream
        }
    }
}
