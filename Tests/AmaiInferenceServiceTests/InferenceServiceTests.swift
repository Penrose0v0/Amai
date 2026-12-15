import AmaiCore
import AmaiInference
import AmaiInferenceClient
import AmaiInferenceWire
import Foundation
import os
import Testing
@testable import AmaiInferenceService

/// 不需要权重：用假的运行时验证线上格式、鉴权、流式输出、断开即取消与错误的对应。
/// 真实模型上的行为对照在 `eval/experiments/E20-mlx-inference-service`。
final class FakeBackend: InferenceBackend, @unchecked Sendable {
    struct Call: Equatable {
        var model: String
        var priority: InferencePriority
        var request: ChatRequest
    }

    enum Script {
        case events([ChatEvent])
        case failure(ModelProviderError)
        /// 每 10 毫秒一个增量，直到被取消。
        case endless
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _terminated = 0
    private var _resets: [String] = []
    var script: Script = .events([.text("he"), .text("llo"), .finished(ChatUsage(inputTokens: 12, outputTokens: 2, cachedInputTokens: 7))])
    var installed: Set<String> = ["test/model"]

    var calls: [Call] { lock.withLock { _calls } }
    var terminated: Int { lock.withLock { _terminated } }
    var resets: [String] { lock.withLock { _resets } }

    func isInstalled(model: String) -> Bool { installed.contains(model) }

    func chat(model: String, priority: InferencePriority, request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        lock.withLock { _calls.append(Call(model: model, priority: priority, request: request)) }
        let script = script
        let (stream, continuation) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let task = Task {
            switch script {
            case .events(let events):
                for event in events { continuation.yield(event) }
                continuation.finish()
            case .failure(let error):
                continuation.yield(.text("partial"))
                continuation.finish(throwing: error)
            case .endless:
                while !Task.isCancelled {
                    continuation.yield(.text("x"))
                    try? await Task.sleep(for: .milliseconds(10))
                }
                continuation.finish(throwing: CancellationError())
            }
        }
        continuation.onTermination = { [weak self] reason in
            task.cancel()
            if case .cancelled = reason { self?.noteTerminated() }
        }
        return stream
    }

    private func noteTerminated() { lock.withLock { _terminated += 1 } }

    func prepare(model: String, priority: InferencePriority, request: ChatRequest) async {
        lock.withLock { _calls.append(Call(model: model, priority: priority, request: request)) }
    }

    func reset(model: String) async { lock.withLock { _resets.append(model) } }

    func setResidency(model: String, idleUnloadAfter seconds: TimeInterval?, warmUp: Bool) async {}

    func embed(model: String?, texts: [String], kind: TextEmbeddingKind) async throws -> (identifier: String, vectors: [[Float]]) {
        ("fake:embedder", texts.map { [Float($0.count), kind == .query ? 1 : 0, 0.1] })
    }

    func models() async -> [InferenceWire.ModelInfo] {
        [InferenceWire.ModelInfo(
            tag: "test/model", identifier: "mlx:model", kind: "chat", displayName: "Test", diskGB: 1, memoryGB: 1, verified: true,
            installed: true, loaded: false
        )]
    }

    var gateBusy: Bool { false }

    var interactiveActive = false
    private var _windows: [TimeInterval] = []
    var windows: [TimeInterval] { lock.withLock { _windows } }

    func interactiveRecentlyActive(within seconds: TimeInterval) -> Bool {
        lock.withLock { _windows.append(seconds) }
        return interactiveActive
    }
}

@Suite("Inference service", .serialized)
struct InferenceServiceTests {
    static let token = "test-token-0123456789abcdef"

    static func socketPath() -> String {
        "/tmp/amai-inf-\(UUID().uuidString.prefix(8)).sock"
    }

    static func withServer<T>(
        _ backend: FakeBackend, tcp: Bool = false,
        _ body: (InferenceServiceClient, InferenceHTTPServer.Bound) async throws -> T
    ) async throws -> T {
        let path = socketPath()
        let server = InferenceHTTPServer(
            configuration: .init(unixSocketPath: path, tcp: tcp ? ("127.0.0.1", 0) : nil, token: token), backend: backend
        )
        let bound = try await server.start()
        defer { server.stop() }
        return try await body(InferenceServiceClient(endpoint: .unixSocket(path: path), token: token), bound)
    }

    static func collect(_ stream: AsyncThrowingStream<ChatEvent, Error>) async throws -> [ChatEvent] {
        var events: [ChatEvent] = []
        for try await event in stream { events.append(event) }
        return events
    }

    static let request = ChatRequest(
        system: "规则。\nRules with \"quotes\" and \u{1F600}.",
        tools: [ChatToolSpec(name: "search", description: "Search.", parametersJSON: #"{"type":"object","properties":{"q":{"type":"string"}}}"#)],
        messages: [
            .user("看这张图", images: [ChatImage(jpeg: Data([0xFF, 0xD8, 0x00, 0xFF]), perceptualHash: UInt64.max)]),
            ChatMessage(
                role: .assistant, text: "", toolCalls: [ChatToolCall(id: "call_1", name: "search", argumentsJSON: "")],
                providerState: "opaque"
            ),
            .tool("[]", call: ChatToolCall(id: "call_1", name: "search", argumentsJSON: "")),
        ],
        maxTokens: 77, temperature: 0, ephemeral: true
    )

    @Test("a ChatRequest survives the wire format unchanged, including a 64-bit image hash and an unparseable tool call")
    func requestRoundTrip() throws {
        let data = try JSONEncoder().encode(InferenceWire.ChatCall(model: "m", priority: .background, request: InferenceWire.Request(Self.request)))
        let decoded = try JSONDecoder().decode(InferenceWire.ChatCall.self, from: data)
        #expect(decoded.request.chatRequest() == Self.request)
        #expect(decoded.priority == .background)
    }

    @Test("omitted fields take the ChatRequest defaults; an unknown role is rejected")
    func requestDefaults() throws {
        let minimal = try JSONDecoder().decode(
            InferenceWire.ChatCall.self, from: Data(#"{"model":"m","request":{"system":"s","messages":[{"role":"user","text":"hi"}]}}"#.utf8)
        )
        #expect(minimal.request.chatRequest() == ChatRequest(system: "s", messages: [.user("hi")]))
        #expect(InferenceHTTPServer.priority(minimal.priority) == .interactive)
        let unknown = try JSONDecoder().decode(
            InferenceWire.Request.self, from: Data(#"{"system":"s","messages":[{"role":"developer","text":"hi"}]}"#.utf8)
        )
        #expect(unknown.chatRequest() == nil)
    }

    @Test("every ChatEvent survives the wire format")
    func eventRoundTrip() throws {
        let events: [ChatEvent] = [
            .text("a\nb"), .toolCall(ChatToolCall(id: "c", name: "n", argumentsJSON: #"{"k":["v"]}"#)), .providerState("p"),
            .finished(ChatUsage(inputTokens: 3, outputTokens: 2, cachedInputTokens: 1)),
        ]
        for event in events {
            let data = try JSONEncoder().encode(InferenceWire.Event(event))
            #expect(!data.contains(10))
            #expect(try JSONDecoder().decode(InferenceWire.Event.self, from: data).chatEvent == event)
        }
    }

    @Test("chunked bodies decode the same however the bytes are split")
    func chunkedDecoding() throws {
        var encoded = Data()
        let pieces = ["{\"a\":1}\n", "{\"b\":\"\u{4E2D}\u{6587}\"}\n", String(repeating: "x", count: 300) + "\n"]
        for piece in pieces { encoded.append(HTTPFraming.chunk(Data(piece.utf8))) }
        encoded.append(HTTPFraming.lastChunk)
        for step in [1, 2, 7, 64, encoded.count] {
            var decoder = ChunkedDecoder()
            var lines = LineBuffer()
            var output: [String] = []
            var offset = 0
            while offset < encoded.count {
                let end = min(offset + step, encoded.count)
                for body in try decoder.feed(encoded.subdata(in: offset..<end)) {
                    output += lines.feed(body).map { String(decoding: $0, as: UTF8.self) + "\n" }
                }
                offset = end
            }
            #expect(decoder.isFinished)
            #expect(output == pieces)
        }
    }

    @Test("a chat streams the backend's events in order, with model, priority and request passed through")
    func chatStreams() async throws {
        let backend = FakeBackend()
        try await Self.withServer(backend) { client, _ in
            let model = RemoteChatModel(client: client, modelTag: "test/model", priority: .background)
            #expect(model.identifier == "mlx:model")
            #expect(model.sendsDataOffDevice == false)
            let events = try await Self.collect(model.stream(Self.request))
            #expect(events == [.text("he"), .text("llo"), .finished(ChatUsage(inputTokens: 12, outputTokens: 2, cachedInputTokens: 7))])
            #expect(backend.calls == [.init(model: "test/model", priority: .background, request: Self.request)])
            await model.resetConversation()
            #expect(backend.resets == ["test/model"])
            await model.prepare(Self.request)
            #expect(backend.calls.count == 2)
        }
    }

    @Test("the unix socket is owner-only, and the same interface works over loopback TCP")
    func transports() async throws {
        let backend = FakeBackend()
        try await Self.withServer(backend, tcp: true) { client, bound in
            var info = stat()
            #expect(lstat(try #require(bound.unixSocketPath), &info) == 0)
            #expect(info.st_mode & 0o777 == 0o600)
            let port = try #require(bound.tcpPort)
            let tcp = InferenceServiceClient(endpoint: .tcp(host: "127.0.0.1", port: port), token: Self.token)
            #expect(try await tcp.health().status == "ok")
            #expect(try await tcp.models().cacheScope == "model")
            let events = try await Self.collect(RemoteChatModel(client: tcp, modelTag: "test/model").stream(Self.request))
            #expect(events.count == 3)
            let embedded = try await client.embed(["ab", "abc"], kind: .query)
            #expect(embedded.vectors == [[2, 1, 0.1], [3, 1, 0.1]])
        }
    }

    @Test("health reports whether an interactive request was recently active, with the window it used")
    func interactiveActivity() async throws {
        let backend = FakeBackend()
        try await Self.withServer(backend) { client, _ in
            var health = try await client.health()
            #expect(health.interactiveRecentlyActive == false)
            #expect(health.interactiveWindowSeconds == 30)
            backend.interactiveActive = true
            health = try await client.health()
            #expect(health.interactiveRecentlyActive == true)
            #expect(backend.windows == [30, 30])
        }
        // 早于这个字段的服务给出的健康信息照常解码。
        let old = try JSONDecoder().decode(InferenceWire.Health.self, from: Data(
            #"{"status":"ok","wireVersion":1,"backend":"mlx","gateBusy":false,"activeRequests":0,"uptimeSeconds":1}"#.utf8
        ))
        #expect(old.interactiveRecentlyActive == nil && old.interactiveWindowSeconds == nil)
    }

    @Test("a wrong token is refused before anything reaches the backend")
    func authentication() async throws {
        let backend = FakeBackend()
        try await Self.withServer(backend) { client, _ in
            let wrong = InferenceServiceClient(endpoint: client.endpoint, token: "wrong-token-0123456789abcdef")
            await #expect(throws: RemoteInferenceError.unauthorized) { _ = try await wrong.health() }
            await #expect(throws: RemoteInferenceError.unauthorized) {
                _ = try await Self.collect(RemoteChatModel(client: wrong, modelTag: "test/model").stream(Self.request))
            }
            #expect(backend.calls.isEmpty)
        }
    }

    @Test("errors keep their kind across the service: not installed, a failure mid-stream")
    func errors() async throws {
        let backend = FakeBackend()
        try await Self.withServer(backend) { client, _ in
            await #expect(throws: RemoteInferenceError.modelNotInstalled("missing/model")) {
                _ = try await Self.collect(RemoteChatModel(client: client, modelTag: "missing/model").stream(Self.request))
            }
            #expect(backend.calls.isEmpty)
            backend.script = .failure(.generationFailed("boom"))
            await #expect(throws: RemoteInferenceError.generationFailed("boom")) {
                _ = try await Self.collect(RemoteChatModel(client: client, modelTag: "test/model").stream(Self.request))
            }
        }
    }

    @Test("ending the iteration disconnects, and the server cancels the generation")
    func cancellation() async throws {
        let backend = FakeBackend()
        backend.script = .endless
        try await Self.withServer(backend) { client, _ in
            var received = 0
            for try await _ in RemoteChatModel(client: client, modelTag: "test/model").stream(Self.request) {
                received += 1
                if received == 3 { break }
            }
            let deadline = Date().addingTimeInterval(2)
            while backend.terminated == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(backend.terminated == 1)
            let settle = Date().addingTimeInterval(2)
            while try await client.health().activeRequests != 0, Date() < settle { try await Task.sleep(for: .milliseconds(5)) }
            #expect(try await client.health().activeRequests == 0)
        }
    }

    @Test("a socket path over the macOS limit, an existing regular file and a weak token are refused at startup")
    func startupChecks() async throws {
        let long = "/tmp/" + String(repeating: "a", count: 100) + ".sock"
        await #expect(throws: InferenceServerError.self) {
            _ = try await InferenceHTTPServer(configuration: .init(unixSocketPath: long, token: Self.token), backend: FakeBackend()).start()
        }
        let file = Self.socketPath()
        try Data("keep".utf8).write(to: URL(fileURLWithPath: file))
        defer { try? FileManager.default.removeItem(atPath: file) }
        await #expect(throws: InferenceServerError.socketPathNotASocket(file)) {
            _ = try await InferenceHTTPServer(configuration: .init(unixSocketPath: file, token: Self.token), backend: FakeBackend()).start()
        }
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "keep")
        await #expect(throws: InferenceServerError.weakToken) {
            _ = try await InferenceHTTPServer(configuration: .init(unixSocketPath: Self.socketPath(), token: "short"), backend: FakeBackend()).start()
        }
    }

    @Test("the socket is owner-only both when staged in a private directory and when a short name near the length limit is bound in place")
    func socketPlacement() async throws {
        // 监听在一个临时目录里建好再改名过去；临时路径放不下 sun_path 时退回直接 bind。两条路都不改进程的 umask
        // （进程级的状态；并行测试里改它会让别的测试新建的目录失去执行位，见 InferenceHTTPServer.listenUnix），这里不读也不设 umask。
        let directory = "/tmp/amai-inf-" + String(repeating: "d", count: 80) + "-\(UUID().uuidString.prefix(4))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        for path in [Self.socketPath(), directory + "/s"] {
            #expect(path.utf8.count <= InferenceHTTPServer.socketPathLimit)
            let server = InferenceHTTPServer(configuration: .init(unixSocketPath: path, token: Self.token), backend: FakeBackend())
            _ = try await server.start()
            var info = stat()
            #expect(lstat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)
            #expect(try await InferenceServiceClient(endpoint: .unixSocket(path: path), token: Self.token).health().status == "ok")
            server.stop()
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty)
    }

    @Test("a second server cannot take over a socket that is still being served")
    func socketInUse() async throws {
        let backend = FakeBackend()
        try await Self.withServer(backend) { _, bound in
            let path = try #require(bound.unixSocketPath)
            await #expect(throws: InferenceServerError.socketPathInUse(path)) {
                _ = try await InferenceHTTPServer(configuration: .init(unixSocketPath: path, token: Self.token), backend: FakeBackend()).start()
            }
        }
    }
}
