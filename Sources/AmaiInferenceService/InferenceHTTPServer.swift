import AmaiCore
import AmaiInference
import AmaiInferenceWire
import Darwin
import Foundation
import Network
import os

public enum InferenceServerError: Error, Equatable, CustomStringConvertible {
    case socketPathTooLong(bytes: Int)
    case socketPathInUse(String)
    case socketPathNotASocket(String)
    case listenerFailed(String)
    case noListener
    case weakToken

    public var description: String {
        switch self {
        case .socketPathTooLong(let bytes):
            "socket path is \(bytes) bytes; macOS allows at most \(InferenceHTTPServer.socketPathLimit)"
        case .socketPathInUse(let path): "another process is already listening on \(path)"
        case .socketPathNotASocket(let path): "\(path) exists and is not a socket; refusing to replace it"
        case .listenerFailed(let reason): "listener failed: \(reason)"
        case .noListener: "no listening address given"
        case .weakToken: "the bearer token must be at least \(InferenceHTTPServer.minimumTokenLength) characters"
        }
    }
}

/// 本地推理服务的 HTTP 入口：最小的 HTTP/1.1（一个连接一个请求），同机的 Unix socket 与/或 TCP。
///
/// 这一层只做传输：鉴权、解析、把 `ChatEvent` 逐条写成 NDJSON、监视客户端断开。模型状态与调度都在
/// `InferenceBackend` 后面（正式实现是原有的 MLX 运行时），多个连接并发到达时由 `InferenceGate` 排队。
///
/// 日志只写元数据（路径、模型、优先级、token 数、耗时），绝不写请求或响应的内容。
public final class InferenceHTTPServer: Sendable {
    /// `sockaddr_un.sun_path` 是 104 字节，含结尾的 NUL。
    public static let socketPathLimit = 103
    public static let minimumTokenLength = 16
    /// 健康检查里"最近有没有交互式请求"的时间窗，与 `InferenceGate.interactiveRecentlyActive` 的缺省值相同。
    public static let interactiveWindowSeconds: TimeInterval = 30

    public struct Configuration: Sendable {
        public var unixSocketPath: String?
        /// TCP 监听地址。端口为 0 时由系统分配。
        public var tcp: (host: String, port: UInt16)?
        public var token: String
        /// 请求正文的上限（图片以 base64 放在 JSON 里）。
        public var maxBodyBytes = 64 * 1024 * 1024
        /// 同时处理的连接数上限；超过时新连接直接得到 503。排队的请求各占一个连接，所以这也是等待队列的上限。
        public var maxConnections = 64

        public init(unixSocketPath: String? = nil, tcp: (host: String, port: UInt16)? = nil, token: String) {
            self.unixSocketPath = unixSocketPath
            self.tcp = tcp
            self.token = token
        }
    }

    public struct Bound: Sendable, Equatable {
        public var unixSocketPath: String?
        public var tcpPort: UInt16?
    }

    private struct State {
        var listeners: [NWListener] = []
        var connections = 0
        var activeRequests = 0
        var nextRequest = 0
        /// 目标路径上的 socket 文件是不是这个服务放上去的。`stop()` 只删自己的，不删别的进程的。
        var ownsSocketFile = false
    }

    private let configuration: Configuration
    private let backend: any InferenceBackend
    private let log: @Sendable (String) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let started = Date()
    private let queue = DispatchQueue(label: "amai.inference.listener")

    public init(configuration: Configuration, backend: any InferenceBackend, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.configuration = configuration
        self.backend = backend
        self.log = log
    }

    // MARK: - 监听

    public func start() async throws -> Bound {
        guard configuration.token.count >= Self.minimumTokenLength else { throw InferenceServerError.weakToken }
        guard configuration.unixSocketPath != nil || configuration.tcp != nil else { throw InferenceServerError.noListener }
        var bound = Bound()
        do {
            if let path = configuration.unixSocketPath {
                try await listenUnix(path)
                bound.unixSocketPath = path
            }
            if let tcp = configuration.tcp {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(tcp.host), port: NWEndpoint.Port(rawValue: tcp.port) ?? .any)
                bound.tcpPort = try await listen(parameters).port?.rawValue
            }
        } catch {
            stop()
            throw error
        }
        return bound
    }

    public func stop() {
        let (listeners, ownsSocketFile) = state.withLock { s -> ([NWListener], Bool) in
            defer {
                s.listeners = []
                s.ownsSocketFile = false
            }
            return (s.listeners, s.ownsSocketFile)
        }
        for listener in listeners { listener.cancel() }
        if ownsSocketFile, let path = configuration.unixSocketPath, Self.isSocket(path) { unlink(path) }
    }

    private func listenUnix(_ path: String) async throws {
        let bytes = path.utf8.count
        guard bytes <= Self.socketPathLimit else { throw InferenceServerError.socketPathTooLong(bytes: bytes) }
        var info = stat()
        if lstat(path, &info) == 0 {
            // 只替换上次留下的、已经没人监听的 socket；别的文件一律不动。
            guard Self.isSocket(path) else { throw InferenceServerError.socketPathNotASocket(path) }
            guard !Self.someoneListens(on: path) else { throw InferenceServerError.socketPathInUse(path) }
            unlink(path)
        }
        // 不留"别人能连上、权限还没收紧"的空档：先在同目录下新建一个只有所有者能进的临时目录，在里面 bind、
        // 改成 0600，再原子地改名到目标路径。不改 umask——umask 是整个进程共享的，改它会让同时在别的线程里
        // 新建的目录也变成 0600（没有执行位，之后在里面写文件会失败）。
        // 临时路径比目标路径长、超出 sun_path 时（目标文件名很短、目录又很深），退回直接在目标路径上 bind 再改权限：
        // 新建 socket 的权限由 umask 决定，缺省的 022 下其他用户本来就没有写（连接）权限。
        let directory = (path as NSString).deletingLastPathComponent
        var template = Array(((directory.isEmpty ? "." : directory) + "/.amai-XXXXXX").utf8CString)
        let staging = template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
        guard let staging else {
            throw InferenceServerError.listenerFailed("could not create a private directory next to \(path) (errno \(errno))")
        }
        let stagedPath = staging + "/s"
        let bindPath = stagedPath.utf8.count <= Self.socketPathLimit ? stagedPath : path
        // 出错时监听本身由 start() 里的 stop() 收回；临时目录（连同里面没能改名过去的 socket 文件）在这里删掉。
        // 改名成功之后临时路径已经不存在，unlink 什么也不做。
        defer {
            unlink(stagedPath)
            rmdir(staging)
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: bindPath)
        _ = try await listen(parameters)
        if bindPath == path { state.withLock { $0.ownsSocketFile = true } }
        guard chmod(bindPath, 0o600) == 0 else {
            throw InferenceServerError.listenerFailed("could not restrict \(path) to its owner")
        }
        if bindPath != path {
            // RENAME_EXCL：期间若有别的进程在目标路径上建了文件，不覆盖它。
            guard renamex_np(bindPath, path, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                if code == EEXIST { throw InferenceServerError.socketPathInUse(path) }
                throw InferenceServerError.listenerFailed("could not move the socket into \(path) (errno \(code))")
            }
            state.withLock { $0.ownsSocketFile = true }
        }
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK, info.st_mode & 0o777 == 0o600 else {
            throw InferenceServerError.listenerFailed("could not restrict \(path) to its owner")
        }
    }

    private func listen(_ parameters: NWParameters) async throws -> NWListener {
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw InferenceServerError.listenerFailed(error.localizedDescription)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task { await self.accept(WireConnection(connection)) }
        }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                let outcome: Result<Void, Error>?
                switch state {
                case .ready: outcome = .success(())
                case .failed(let error), .waiting(let error): outcome = .failure(InferenceServerError.listenerFailed(error.localizedDescription))
                case .cancelled: outcome = .failure(InferenceServerError.listenerFailed("cancelled"))
                default: outcome = nil
                }
                guard let outcome else { return }
                let first = resumed.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(with: outcome) }
            }
            listener.start(queue: queue)
        }
        state.withLock { $0.listeners.append(listener) }
        return listener
    }

    private static func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK
    }

    private static func someoneListens(on path: String) -> Bool {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        _ = withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { strlcpy($0, path, capacity) }
        }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    // MARK: - 连接

    private func accept(_ connection: WireConnection) async {
        let admitted = state.withLock { s -> Bool in
            guard s.connections < configuration.maxConnections else { return false }
            s.connections += 1
            return true
        }
        defer { connection.cancel() }
        guard admitted else {
            try? await connection.start()
            try? await respond(connection, status: 503, error: InferenceWire.ErrorCode.busy, "too many connections")
            return
        }
        defer { state.withLock { $0.connections -= 1 } }
        do {
            try await connection.start()
            try await serve(connection)
        } catch {
            // 连接类的错误：客户端已经不在了，没有人可以告知。
        }
    }

    private func serve(_ connection: WireConnection) async throws {
        var buffer = Data()
        var parsed: (head: HTTPHead, bodyStart: Int)?
        while parsed == nil {
            do {
                parsed = try HTTPFraming.splitHead(buffer)
            } catch {
                return try await respond(connection, status: 400, error: InferenceWire.ErrorCode.badRequest, "malformed request")
            }
            if parsed != nil { break }
            guard buffer.count <= HTTPFraming.headLimit else {
                return try await respond(connection, status: 431, error: InferenceWire.ErrorCode.tooLarge, "request head too large")
            }
            guard let data = try await connection.receive() else { return }
            buffer.append(data)
        }
        guard let (head, bodyStart) = parsed, let (method, path) = head.request else {
            return try await respond(connection, status: 400, error: InferenceWire.ErrorCode.badRequest, "malformed request")
        }
        // 先鉴权，再读正文：没有令牌的连接不能让服务为它缓冲几十兆数据。
        guard authorized(head) else {
            return try await respond(connection, status: 401, error: InferenceWire.ErrorCode.unauthorized, "missing or wrong bearer token")
        }
        let length = head.contentLength ?? 0
        guard length >= 0, length <= configuration.maxBodyBytes, !head.isChunked else {
            return try await respond(connection, status: 413, error: InferenceWire.ErrorCode.tooLarge, "request body too large or not length-delimited")
        }
        var body = Data(buffer[(buffer.startIndex + bodyStart)...])
        while body.count < length {
            guard let data = try await connection.receive() else { return }
            body.append(data)
        }
        body = body.prefix(length)

        switch (method, path) {
        case ("GET", "/v1/health"):
            let active = state.withLock { $0.activeRequests }
            try await respond(connection, InferenceWire.Health(
                status: "ok", wireVersion: InferenceWire.version, backend: LocalInferenceBackend.name, gateBusy: backend.gateBusy,
                activeRequests: active, uptimeSeconds: Date().timeIntervalSince(started),
                interactiveRecentlyActive: backend.interactiveRecentlyActive(within: Self.interactiveWindowSeconds),
                interactiveWindowSeconds: Self.interactiveWindowSeconds
            ))
        case ("GET", "/v1/models"):
            try await respond(connection, InferenceWire.ModelsResponse(models: await backend.models()))
        case ("POST", "/v1/chat"):
            try await chat(connection, body)
        case ("POST", "/v1/prepare"):
            guard let (call, request) = try await decodeChat(connection, body) else { return }
            let priority = Self.priority(call.priority)
            try await tracked(connection, "prepare", model: call.model) {
                await self.backend.prepare(model: call.model, priority: priority, request: request)
            }
        case ("POST", "/v1/reset"):
            guard let call: InferenceWire.ModelCall = try await decode(connection, body), try await installed(connection, call.model) else { return }
            await backend.reset(model: call.model)
            try await respond(connection, [String: String]())
        case ("POST", "/v1/residency"):
            guard let call: InferenceWire.ResidencyCall = try await decode(connection, body), try await installed(connection, call.model) else { return }
            await backend.setResidency(model: call.model, idleUnloadAfter: call.idleUnloadSeconds, warmUp: call.warmUp ?? false)
            try await respond(connection, [String: String]())
        case ("POST", "/v1/embed"):
            try await embed(connection, body)
        case (_, "/v1/health"), (_, "/v1/models"), (_, "/v1/chat"), (_, "/v1/prepare"), (_, "/v1/reset"), (_, "/v1/residency"), (_, "/v1/embed"):
            try await respond(connection, status: 405, error: InferenceWire.ErrorCode.badRequest, "method not allowed")
        default:
            try await respond(connection, status: 404, error: InferenceWire.ErrorCode.notFound, "unknown path")
        }
    }

    private func authorized(_ head: HTTPHead) -> Bool {
        guard let header = head.headers["authorization"], header.hasPrefix("Bearer ") else { return false }
        let given = Array(header.dropFirst("Bearer ".count).utf8)
        let expected = Array(configuration.token.utf8)
        // 不随第一个不同的字节提前返回。
        var difference = UInt8(given.count == expected.count ? 0 : 1)
        for index in 0..<expected.count {
            difference |= expected[index] ^ (index < given.count ? given[index] : 0)
        }
        return difference == 0
    }

    // MARK: - 接口

    private func chat(_ connection: WireConnection, _ body: Data) async throws {
        guard let (call, request) = try await decodeChat(connection, body) else { return }
        let priority = Self.priority(call.priority)
        let id = begin()
        defer { end() }
        let began = Date()
        log("chat #\(id) accepted model=\(call.model) priority=\(priority == .interactive ? "interactive" : "background") messages=\(request.messages.count) tools=\(request.tools.count)")

        let backend = backend
        let done = OSAllocatedUnfairLock(initialState: false)
        // 生成在自己的任务里：客户端断开时取消它——对返回流的迭代随之终止，这正是 `ChatModel` 约定的取消方式，
        // 运行时在下一个 token 处停下并让出闸门。
        let work = Task { () -> String in
            var headSent = false
            func write(_ event: InferenceWire.Event) async throws {
                if !headSent {
                    try await connection.send(HTTPFraming.responseHead(status: 200, contentType: InferenceWire.eventContentType, contentLength: nil))
                    headSent = true
                }
                var line = try JSONEncoder().encode(event)
                line.append(10)
                try await connection.send(HTTPFraming.chunk(line))
            }
            var outcome = "incomplete"
            do {
                for try await event in backend.chat(model: call.model, priority: priority, request: request) {
                    try await write(InferenceWire.Event(event))
                    if case .finished(let usage) = event {
                        outcome = "finished input=\(usage.inputTokens) cached=\(usage.cachedInputTokens) output=\(usage.outputTokens)"
                    }
                }
                if Task.isCancelled { return "cancelled" }
                try await connection.send(HTTPFraming.lastChunk)
            } catch is WireConnectionError {
                return "connection lost"
            } catch {
                if Task.isCancelled { return "cancelled" }
                let wire = Self.wireError(error)
                outcome = "error \(wire.code)"
                try? await write(InferenceWire.Event(type: "error", code: wire.code, message: wire.message))
                try? await connection.send(HTTPFraming.lastChunk)
            }
            return outcome
        }
        let watcher = Task {
            await connection.waitUntilPeerCloses()
            // 正常结束后客户端关闭连接也会走到这里；只有生成还在进行时才是"客户端中途断开"。
            if !done.withLock({ $0 }) {
                self.log("chat #\(id) client disconnected, cancelling")
                work.cancel()
            }
        }
        let outcome = await work.value
        done.withLock { $0 = true }
        log("chat #\(id) \(outcome) after \(Int(Date().timeIntervalSince(began) * 1000)) ms")
        // 正常结束时等客户端读完后自己关闭（最多一小会儿），再收回连接。
        await Self.wait(for: watcher, atMost: .seconds(2))
    }

    private func embed(_ connection: WireConnection, _ body: Data) async throws {
        guard let call: InferenceWire.EmbedCall = try await decode(connection, body) else { return }
        guard call.kind == "query" || call.kind == "passage" else {
            return try await respond(connection, status: 400, error: InferenceWire.ErrorCode.badRequest, "kind must be query or passage")
        }
        if let model = call.model, try await !installed(connection, model) { return }
        let backend = backend
        try await tracked(connection, "embed", model: call.model ?? "default") {
            let result = try await backend.embed(model: call.model, texts: call.texts, kind: call.kind == "query" ? .query : .passage)
            return InferenceWire.EmbedResponse(identifier: result.identifier, vectors: result.vectors)
        }
    }

    /// 不流式的推理调用：结果一次返回；等待期间客户端断开则取消。
    private func tracked<Value: Encodable & Sendable>(
        _ connection: WireConnection, _ name: String, model: String, _ body: @escaping @Sendable () async throws -> Value
    ) async throws {
        let id = begin()
        defer { end() }
        let began = Date()
        let work = Task { try await body() }
        let watcher = Task {
            await connection.waitUntilPeerCloses()
            work.cancel()
        }
        defer { watcher.cancel() }
        let result = await work.result
        let elapsed = Int(Date().timeIntervalSince(began) * 1000)
        switch result {
        case .success(let value):
            log("\(name) #\(id) model=\(model) done after \(elapsed) ms")
            try await respond(connection, value)
        case .failure(let error):
            let wire = Self.wireError(error)
            log("\(name) #\(id) model=\(model) error \(wire.code) after \(elapsed) ms")
            try await respond(connection, status: wire.code == InferenceWire.ErrorCode.modelNotInstalled ? 404 : 500, error: wire.code, wire.message)
        }
    }

    private func tracked(
        _ connection: WireConnection, _ name: String, model: String, _ body: @escaping @Sendable () async -> Void
    ) async throws {
        try await tracked(connection, name, model: model) { () async throws -> [String: String] in
            await body()
            return [:]
        }
    }

    // MARK: - 辅助

    private func decode<Value: Decodable>(_ connection: WireConnection, _ body: Data) async throws -> Value? {
        do {
            return try JSONDecoder().decode(Value.self, from: body)
        } catch {
            // 只说哪里不对，不回显正文。
            try await respond(connection, status: 400, error: InferenceWire.ErrorCode.badRequest, "request body does not match the wire format")
            return nil
        }
    }

    private func installed(_ connection: WireConnection, _ model: String) async throws -> Bool {
        if backend.isInstalled(model: model) { return true }
        try await respond(connection, status: 404, error: InferenceWire.ErrorCode.modelNotInstalled, model)
        return false
    }

    private func decodeChat(_ connection: WireConnection, _ body: Data) async throws -> (InferenceWire.ChatCall, ChatRequest)? {
        guard let call: InferenceWire.ChatCall = try await decode(connection, body) else { return nil }
        guard let request = call.request.chatRequest() else {
            try await respond(connection, status: 400, error: InferenceWire.ErrorCode.badRequest, "unknown message role")
            return nil
        }
        guard try await installed(connection, call.model) else { return nil }
        return (call, request)
    }

    private func begin() -> Int {
        state.withLock { s in
            s.activeRequests += 1
            s.nextRequest += 1
            return s.nextRequest
        }
    }

    private func end() {
        state.withLock { $0.activeRequests -= 1 }
    }

    private func respond<Value: Encodable>(_ connection: WireConnection, status: Int = 200, _ value: Value) async throws {
        let body = try JSONEncoder().encode(value)
        var data = HTTPFraming.responseHead(status: status, contentType: "application/json", contentLength: body.count)
        data.append(body)
        try await connection.send(data)
        // 等客户端读完后关闭，免得数据还没送到连接就被收回。
        let closed = Task { await connection.waitUntilPeerCloses() }
        await Self.wait(for: closed, atMost: .seconds(2))
    }

    private func respond(_ connection: WireConnection, status: Int, error code: String, _ message: String) async throws {
        try await respond(connection, status: status, InferenceWire.ErrorResponse(error: InferenceWire.ErrorBody(code: code, message: message)))
    }

    private static func wait(for task: Task<Void, Never>, atMost duration: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Deadline.sleep(for: duration) }
            await group.next()
            group.cancelAll()
        }
    }

    static func priority(_ priority: InferenceWire.Priority?) -> InferencePriority {
        priority == .background ? .background : .interactive
    }

    static func wireError(_ error: any Error) -> InferenceWire.ErrorBody {
        switch error {
        case ModelProviderError.modelNotInstalled(let tag):
            InferenceWire.ErrorBody(code: InferenceWire.ErrorCode.modelNotInstalled, message: tag)
        case ModelProviderError.loadFailed(let message):
            InferenceWire.ErrorBody(code: InferenceWire.ErrorCode.loadFailed, message: message)
        case ModelProviderError.generationFailed(let message):
            InferenceWire.ErrorBody(code: InferenceWire.ErrorCode.generationFailed, message: message)
        case is CancellationError:
            InferenceWire.ErrorBody(code: InferenceWire.ErrorCode.cancelled, message: "")
        default:
            // 只给类型名：错误描述可能带有请求的内容。
            InferenceWire.ErrorBody(code: InferenceWire.ErrorCode.internal, message: String(describing: type(of: error)))
        }
    }
}
