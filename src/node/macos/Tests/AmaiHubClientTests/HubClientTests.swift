import AmaiProtocol
import CryptoKit
import Foundation
import Testing
@testable import AmaiHubClient

// `AmaiHubClient` 的单元测试：一个最小的 Unix socket 服务端按顺序回放预先写好的响应（不需要 Hub），
// 并记下收到的请求，用来检查请求头、请求体与连接的复用。与真实 Go Hub 的往返在 AmaiBenchmarkTests 的读路径对照测试里。

/// 收到的一次请求。
struct ReceivedRequest: Sendable {
    var line: String
    var headers: [String: String]
    var body: Data
}

/// 按顺序回放响应的服务端。每个响应是一个闭包：拿到请求，返回要写回的字节（nil 表示不回应、直接关闭连接）。
/// 一个响应之后连接保持打开，下一个请求可以复用它；也接受新的连接。
final class FakeServer: @unchecked Sendable {
    typealias Responder = @Sendable (ReceivedRequest) -> [Data]?

    let path: String
    private let directory: String
    private let fd: Int32
    private let lock = NSLock()
    private var responders: [Responder]
    private var received: [ReceivedRequest] = []
    private var accepted = 0

    init(_ responders: [Responder]) throws {
        var template = Array("/tmp/amai-hc-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
        directory = String(cString: made)
        path = directory + "/s"
        self.responders = responders
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, byte) in path.utf8.enumerated() { raw[i] = byte }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) } }
        guard bound == 0, listen(fd, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
        let fd = fd
        // accept() 会一直阻塞：放在自己的线程上，不占 Swift 并发的协作线程池。池里的线程数等于 CPU 核数，
        // 这个套件的十几个服务端同时阻塞在 accept() 上会把池占满，整个测试进程里的 async 代码（包括各处的时限）都停住。
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                // 客户端超时或取消后先断开：之后的写不能让测试进程收到 SIGPIPE。
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                self?.lock.withLock { self?.accepted += 1 }
                Thread.detachNewThread { self?.serve(client) }
            }
        }
    }

    var requests: [ReceivedRequest] { lock.withLock { received } }
    var connections: Int { lock.withLock { accepted } }

    func stop() {
        close(fd)
        try? FileManager.default.removeItem(atPath: directory)
    }

    private func next() -> Responder? {
        lock.withLock { responders.isEmpty ? nil : responders.removeFirst() }
    }

    private func serve(_ client: Int32) {
        var pending = Data()
        defer { close(client) }
        while true {
            // 读到一个完整的请求头 + 请求体。
            var request: ReceivedRequest?
            while request == nil {
                if let end = pending.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: pending[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                    var headers: [String: String] = [:]
                    for line in head.dropFirst() {
                        guard let colon = line.firstIndex(of: ":") else { continue }
                        headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    }
                    let length = headers["content-length"].flatMap(Int.init) ?? 0
                    if pending.count >= end.upperBound + length {
                        let body = Data(pending[end.upperBound..<(end.upperBound + length)])
                        pending.removeSubrange(..<(end.upperBound + length))
                        request = ReceivedRequest(line: head.first ?? "", headers: headers, body: body)
                        break
                    }
                }
                var buffer = [UInt8](repeating: 0, count: 4096)
                let n = read(client, &buffer, buffer.count)
                if n <= 0 { return }
                pending.append(contentsOf: buffer[0..<n])
            }
            guard let request else { return }
            lock.withLock { received.append(request) }
            guard let responder = next(), let pieces = responder(request) else { return }
            for piece in pieces {
                // 空的一段表示写完之后关闭连接（模拟 Hub 中途断开）。
                if piece.isEmpty { return }
                _ = piece.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                usleep(2000)
            }
        }
    }

    // MARK: 响应的写法

    static func response(status: Int = 200, contentType: String = "application/proto", body: Data, extra: String = "") -> Data {
        let head = "HTTP/1.1 \(status) X\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n\(extra)\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    static func chunked(_ pieces: [Data], status: Int = 200, contentType: String) -> [Data] {
        var out = [Data("HTTP/1.1 \(status) X\r\nContent-Type: \(contentType)\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)]
        for piece in pieces {
            var chunk = Data(String(piece.count, radix: 16).utf8)
            chunk.append(Data("\r\n".utf8))
            chunk.append(piece)
            chunk.append(Data("\r\n".utf8))
            out.append(chunk)
        }
        out.append(Data("0\r\n\r\n".utf8))
        return out
    }

    static func envelope(_ flags: UInt8, _ payload: Data) -> Data {
        var data = Data([flags])
        data.append(contentsOf: HubClient.bigEndian(UInt32(payload.count)))
        data.append(payload)
        return data
    }
}

/// 固定令牌（测试用）；记下被作废的令牌。
actor StaticTokens: HubAuthenticator {
    var tokens: [String]
    var invalidated: [String] = []

    init(_ tokens: [String]) { self.tokens = tokens }

    func token(client: HubClient, invalidating rejected: String?) async throws -> String {
        if let rejected {
            invalidated.append(rejected)
            if tokens.count > 1 { tokens.removeFirst() }
        }
        return tokens[0]
    }
}

@Suite("Hub client")
struct HubClientTests {
    static func client(_ server: FakeServer, tokens: [String] = ["t1"], timeout: TimeInterval = 5) -> (HubClient, StaticTokens) {
        let auth = StaticTokens(tokens)
        return (HubClient(configuration: .init(socketPath: server.path, defaultTimeout: timeout), authenticator: auth), auth)
    }

    static func memoryReply(_ id: String) throws -> Data {
        var reply = Amai_V1_GetMemoryResponse()
        reply.memory.id = id
        reply.memory.text = "合成"
        return try reply.serializedData()
    }

    @Test("a remote hub address needs a host, a port and a whole certificate fingerprint")
    func remoteAddress() {
        let pin = String(repeating: "0a", count: 32)
        let named = RemoteHubAddress(address: "hub.local:47800", fingerprint: " \(pin.uppercased())\n")
        #expect(named?.host == "hub.local" && named?.port == 47800 && named?.fingerprint == pin)
        #expect(RemoteHubAddress(address: "[fd00::1]:47800", fingerprint: pin)?.host == "fd00::1")
        for address in ["hub.local", "hub.local:", "hub.local:0", "hub.local:70000", ":47800", "fd00::1:47800", ""] {
            #expect(RemoteHubAddress(address: address, fingerprint: pin) == nil, "\(address)")
        }
        for bad in ["", String(pin.dropLast()), pin + "0", String(repeating: "zz", count: 32)] {
            #expect(RemoteHubAddress(address: "hub.local:1", fingerprint: bad) == nil)
        }
    }

    @Test("a unary call sends the protocol headers and decodes the reply; the connection is reused")
    func unary() async throws {
        let first = try Self.memoryReply("m-1")
        let second = try Self.memoryReply("m-2")
        let server = try FakeServer([
            { _ in [FakeServer.response(body: first)] },
            // 分块传输的响应，且分成两块。
            { _ in FakeServer.chunked([second.prefix(3), second.dropFirst(3)], contentType: "application/proto") },
        ])
        defer { server.stop() }
        let (client, _) = Self.client(server)
        var request = Amai_V1_GetMemoryRequest()
        request.id = "m-1"
        let a: Amai_V1_GetMemoryResponse = try await client.unary("amai.v1.MemoryService/GetMemory", request, headers: ["Amai-Test-Principal": "assistant"])
        #expect(a.memory.id == "m-1" && a.memory.text == "合成")
        let b: Amai_V1_GetMemoryResponse = try await client.unary("amai.v1.MemoryService/GetMemory", request)
        #expect(b.memory.id == "m-2")
        let seen = server.requests
        #expect(seen.count == 2)
        #expect(seen[0].line == "POST /amai.v1.MemoryService/GetMemory HTTP/1.1")
        #expect(seen[0].headers["authorization"] == "Bearer t1")
        #expect(seen[0].headers["amai-protocol-version"] == "1")
        #expect(seen[0].headers["connect-protocol-version"] == "1")
        #expect(seen[0].headers["content-type"] == "application/proto")
        #expect(seen[0].headers["connect-timeout-ms"] == "5000")
        #expect(seen[0].headers["amai-test-principal"] == "assistant")
        #expect(try Amai_V1_GetMemoryRequest(serializedBytes: seen[0].body).id == "m-1")
        #expect(server.connections == 1)
        await client.close()
    }

    @Test("a Connect error becomes a HubCallError with the code and message")
    func errors() async throws {
        let body = Data(#"{"code":"not_found","message":"memory m-9 not found"}"#.utf8)
        let server = try FakeServer([
            { _ in [FakeServer.response(status: 404, contentType: "application/json", body: body)] },
            // 不是 Connect 的错误体：按 HTTP 状态码给出错误码。
            { _ in [FakeServer.response(status: 503, contentType: "text/plain", body: Data("busy".utf8))] },
        ])
        defer { server.stop() }
        let (client, _) = Self.client(server)
        do {
            let _: Amai_V1_GetMemoryResponse = try await client.unary("amai.v1.MemoryService/GetMemory", Amai_V1_GetMemoryRequest())
            Issue.record("expected an error")
        } catch let error as HubCallError {
            #expect(error.code == .notFound && error.message == "memory m-9 not found" && error.httpStatus == 404)
        }
        do {
            let _: Amai_V1_GetMemoryResponse = try await client.unary("amai.v1.MemoryService/GetMemory", Amai_V1_GetMemoryRequest())
            Issue.record("expected an error")
        } catch let error as HubCallError {
            #expect(error.code == .unavailable)
        }
    }

    @Test("an unauthenticated reply invalidates the token and retries once with a new one")
    func renewal() async throws {
        let ok = try Self.memoryReply("m-1")
        let denied = Data(#"{"code":"unauthenticated","message":"unauthenticated"}"#.utf8)
        let server = try FakeServer([
            { _ in [FakeServer.response(status: 401, contentType: "application/json", body: denied)] },
            { _ in [FakeServer.response(body: ok)] },
        ])
        defer { server.stop() }
        let (client, auth) = Self.client(server, tokens: ["old", "new"])
        let reply: Amai_V1_GetMemoryResponse = try await client.unary("amai.v1.MemoryService/GetMemory", Amai_V1_GetMemoryRequest())
        #expect(reply.memory.id == "m-1")
        #expect(server.requests.map { $0.headers["authorization"] } == ["Bearer old", "Bearer new"])
        #expect(await auth.invalidated == ["old"])
    }

    @Test("a call that takes too long times out and the next call still works")
    func timeout() async throws {
        let ok = try Self.memoryReply("m-1")
        let server = try FakeServer([
            { _ in
                Thread.sleep(forTimeInterval: 120)
                return [FakeServer.response(body: ok)]
            },
            { _ in [FakeServer.response(body: ok)] },
        ])
        defer { server.stop() }
        let (client, _) = Self.client(server, timeout: 0.3)
        let started = Date()
        do {
            let _: Amai_V1_GetMemoryResponse = try await client.unary("amai.v1.MemoryService/GetMemory", Amai_V1_GetMemoryRequest())
            Issue.record("expected a timeout")
        } catch let error as HubTransportError {
            #expect(error == .timedOut(procedure: "amai.v1.MemoryService/GetMemory", seconds: 0.3))
        }
        // 远早于服务器回答（120 秒）就返回；上限放宽到 60 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(Date().timeIntervalSince(started) < 60)
        let reply: Amai_V1_GetMemoryResponse = try await client.unary("amai.v1.MemoryService/GetMemory", Amai_V1_GetMemoryRequest(), timeout: 5)
        #expect(reply.memory.id == "m-1")
    }

    @Test("cancelling the calling task cancels the request")
    func cancellation() async throws {
        let server = try FakeServer([
            { _ in
                Thread.sleep(forTimeInterval: 120)
                return nil
            },
        ])
        defer { server.stop() }
        let (client, _) = Self.client(server, timeout: 10)
        let task = Task {
            let _: Amai_V1_GetMemoryResponse = try await client.unary("amai.v1.MemoryService/GetMemory", Amai_V1_GetMemoryRequest())
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let started = Date()
        task.cancel()
        let result = await task.result
        // 远早于服务器回答（120 秒）就返回；上限放宽到 60 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(Date().timeIntervalSince(started) < 60)
        guard case .failure(let error) = result else {
            Issue.record("expected the call to fail")
            return
        }
        #expect(error is CancellationError)
    }

    @Test("a server stream yields each message and ends at the end-of-stream frame")
    func serverStream() async throws {
        func change(_ cursor: String) throws -> Data {
            var reply = Amai_V1_WatchChangesResponse()
            reply.nextCursor = cursor
            return try reply.serializedData()
        }
        // 第一条消息被拆在两个分块里，第二条与结束标记在同一个分块里。
        let one = FakeServer.envelope(0, try change("c1"))
        var last = FakeServer.envelope(0, try change("c2"))
        last.append(FakeServer.envelope(2, Data("{}".utf8)))
        let tail = last
        let server = try FakeServer([
            { _ in FakeServer.chunked([one.prefix(4), one.dropFirst(4), tail], contentType: "application/connect+proto") },
        ])
        defer { server.stop() }
        let (client, _) = Self.client(server)
        var request = Amai_V1_WatchChangesRequest()
        request.cursor = "c0"
        var cursors: [String] = []
        for try await reply in client.serverStream("amai.v1.StatusService/WatchChanges", request, as: Amai_V1_WatchChangesResponse.self) {
            cursors.append(reply.nextCursor)
        }
        #expect(cursors == ["c1", "c2"])
        let sent = try #require(server.requests.first)
        #expect(sent.headers["content-type"] == "application/connect+proto")
        #expect(sent.headers["amai-protocol-version"] == "1")
        // 请求体也是信封。
        #expect(sent.body.first == 0)
        #expect(try Amai_V1_WatchChangesRequest(serializedBytes: sent.body.dropFirst(5)).cursor == "c0")
    }

    @Test("a stream that ends with an error frame throws the Connect error after the messages")
    func streamError() async throws {
        var frames = FakeServer.envelope(0, try Amai_V1_WatchChangesResponse().serializedData())
        frames.append(FakeServer.envelope(2, Data(#"{"error":{"code":"permission_denied","message":"only the owner"}}"#.utf8)))
        let body = frames
        let server = try FakeServer([{ _ in FakeServer.chunked([body], contentType: "application/connect+proto") }])
        defer { server.stop() }
        let (client, _) = Self.client(server)
        var count = 0
        do {
            for try await _ in client.serverStream("amai.v1.StatusService/WatchChanges", Amai_V1_WatchChangesRequest(), as: Amai_V1_WatchChangesResponse.self) {
                count += 1
            }
            Issue.record("expected an error")
        } catch let error as HubCallError {
            #expect(error.code == .permissionDenied && error.message == "only the owner")
        }
        #expect(count == 1)
    }

    @Test("a stream cut off before the end-of-stream frame is an error, not a normal end")
    func streamTruncated() async throws {
        let one = FakeServer.envelope(0, try Amai_V1_WatchChangesResponse().serializedData())
        let server = try FakeServer([
            { _ in [Data("HTTP/1.1 200 X\r\nContent-Type: application/connect+proto\r\nTransfer-Encoding: chunked\r\n\r\n".utf8),
                    Data(String(one.count, radix: 16).utf8) + Data("\r\n".utf8) + one + Data("\r\n".utf8), Data()] },
        ])
        defer { server.stop() }
        let (client, _) = Self.client(server)
        await #expect(throws: HubTransportError.self) {
            for try await _ in client.serverStream("amai.v1.StatusService/WatchChanges", Amai_V1_WatchChangesRequest(), as: Amai_V1_WatchChangesResponse.self) {}
        }
    }

    @Test("the stream of approvals is given up when the hub falls silent")
    func approvalsSilence() async throws {
        let one = FakeServer.envelope(0, try Amai_V1_WatchApprovalsResponse().serializedData())
        // 发来一份之后不再有消息，也不断开（对方的电脑睡着了、网络不通）。
        let server = try FakeServer([
            { _ in [Data("HTTP/1.1 200 X\r\nContent-Type: application/connect+proto\r\nTransfer-Encoding: chunked\r\n\r\n".utf8),
                    Data(String(one.count, radix: 16).utf8) + Data("\r\n".utf8) + one + Data("\r\n".utf8)] },
        ])
        defer { server.stop() }
        let (client, _) = Self.client(server)
        var count = 0
        await #expect(throws: HubTransportError.timedOut(procedure: "amai.v1.DeviceControlService/WatchApprovals", seconds: 0.4)) {
            for try await _ in client.watchDeviceApprovals(silence: 0.4) { count += 1 }
        }
        #expect(count == 1)
    }

    @Test("plain HTTP keeps non-2xx statuses for the caller")
    func plain() async throws {
        let server = try FakeServer([
            { _ in [FakeServer.response(status: 404, contentType: "text/plain", body: Data(), extra: "X-Amai-Image-Unavailable: expired\r\n")] },
        ])
        defer { server.stop() }
        let (client, _) = Self.client(server)
        let response = try await client.http(method: "GET", path: "/v1/observations/o-1/image?max_height=10")
        #expect(response.status == 404 && response.headers["x-amai-image-unavailable"] == "expired")
        #expect(server.requests.first?.line == "GET /v1/observations/o-1/image?max_height=10 HTTP/1.1")
    }
}

@Suite("Device key authentication")
struct DeviceAuthenticationTests {
    @Test("pairs through the local token, logs in with a signature over the nonce, and reuses the token")
    func pairAndLogin() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-hc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("amai-local.secret\n".utf8).write(to: directory.appendingPathComponent("local-token"))

        let nonce = Data((0..<32).map { UInt8($0) })
        let publicKey = KeyBox()
        let server = try FakeServer([
            // 1. 用本地令牌申请配对码。
            { request in
                #expect(request.line == "POST /v1/admin/pairing-codes HTTP/1.1")
                #expect(request.headers["authorization"] == "Bearer amai-local.secret")
                #expect(String(decoding: request.body, as: UTF8.self).contains("owner"))
                return [FakeServer.response(contentType: "application/json", body: Data(#"{"pairing_code":"AAAAA-BBBBB-CCCCC-DDDDD"}"#.utf8))]
            },
            // 2. 配对：登记公钥。
            { request in
                let pair = try? Amai_V1_PairRequest(serializedBytes: request.body)
                #expect(pair?.pairingCode == "AAAAA-BBBBB-CCCCC-DDDDD")
                #expect(request.headers["authorization"] == nil)
                publicKey.set(pair?.devicePublicKey ?? Data())
                var reply = Amai_V1_PairResponse()
                reply.deviceID = "dev-1"
                reply.roles = ["owner"]
                return [FakeServer.response(body: (try? reply.serializedData()) ?? Data())]
            },
            // 3. 取挑战。
            { request in
                #expect((try? Amai_V1_CreateChallengeRequest(serializedBytes: request.body))?.deviceID == "dev-1")
                var reply = Amai_V1_CreateChallengeResponse()
                reply.nonce = nonce
                return [FakeServer.response(body: (try? reply.serializedData()) ?? Data())]
            },
            // 4. 登录：签名能用登记的公钥验证。
            { request in
                let login = try? Amai_V1_LoginRequest(serializedBytes: request.body)
                let key = try? P256.Signing.PublicKey(x963Representation: publicKey.value)
                let signature = try? P256.Signing.ECDSASignature(derRepresentation: login?.signature ?? Data())
                #expect(login?.deviceID == "dev-1" && login?.nonce == nonce)
                #expect(signature.map { key?.isValidSignature($0, for: nonce) ?? false } ?? false)
                var reply = Amai_V1_LoginResponse()
                reply.accessToken = "access-1"
                reply.expiresInSeconds = 900
                return [FakeServer.response(body: (try? reply.serializedData()) ?? Data())]
            },
            // 5、6. 两次普通调用都用同一个令牌。
            { request in
                #expect(request.headers["authorization"] == "Bearer access-1")
                return [FakeServer.response(body: Data())]
            },
            { request in
                #expect(request.headers["authorization"] == "Bearer access-1")
                return [FakeServer.response(body: Data())]
            },
        ])
        defer { server.stop() }
        let store = InMemoryDeviceKeyStore()
        let auth = DeviceKeyAuthenticator(
            keyStore: store, enrollment: .localPairing(LocalTokenAuthenticator(dataDirectory: directory)), deviceName: "test"
        )
        let client = HubClient(configuration: .init(socketPath: server.path, defaultTimeout: 5), authenticator: auth)
        let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        #expect(server.requests.count == 6)
        let saved = try #require(try store.load())
        #expect(saved.deviceId == "dev-1")
        #expect(try P256.Signing.PrivateKey(rawRepresentation: saved.privateKey).publicKey.x963Representation == publicKey.value)
    }

    /// 一个已保存的身份（旧版本机配对的）与只回挑战、登录、普通调用的服务端；`grant` 是补角色请求的回应。
    private static func savedIdentityRun(grant: @escaping FakeServer.Responder) async throws -> [ReceivedRequest] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-hc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("amai-local.secret\n".utf8).write(to: directory.appendingPathComponent("local-token"))
        let key = P256.Signing.PrivateKey()
        let store = InMemoryDeviceKeyStore(HubDeviceIdentity(deviceId: "dev-1", privateKey: key.rawRepresentation))
        let server = try FakeServer([
            grant,
            { _ in
                var reply = Amai_V1_CreateChallengeResponse()
                reply.nonce = Data(repeating: 7, count: 32)
                return [FakeServer.response(body: (try? reply.serializedData()) ?? Data())]
            },
            { _ in
                var reply = Amai_V1_LoginResponse()
                reply.accessToken = "access-1"
                reply.expiresInSeconds = 900
                return [FakeServer.response(body: (try? reply.serializedData()) ?? Data())]
            },
            { _ in [FakeServer.response(body: Data())] },
            { _ in [FakeServer.response(body: Data())] },
        ])
        defer { server.stop() }
        let auth = DeviceKeyAuthenticator(
            keyStore: store, enrollment: .localPairing(LocalTokenAuthenticator(dataDirectory: directory)), deviceName: "test",
            roles: DeviceKeyAuthenticator.localClientRoles
        )
        let client = HubClient(configuration: .init(socketPath: server.path, defaultTimeout: 5), authenticator: auth)
        let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        #expect(try store.load()?.deviceId == "dev-1")
        return server.requests
    }

    @Test("a saved identity first confirms its roles through the local token, once, then logs in with the same device")
    func savedIdentityConfirmsRoles() async throws {
        let requests = try await Self.savedIdentityRun { request in
            #expect(request.line == "POST /v1/admin/devices/dev-1/roles HTTP/1.1")
            #expect(request.headers["authorization"] == "Bearer amai-local.secret")
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: [String]]
            #expect(body?["roles"] == ["sensor", "owner"])
            return [FakeServer.response(contentType: "application/json", body: Data(#"{"device_id":"dev-1","roles":["sensor","owner"]}"#.utf8))]
        }
        #expect(requests.count == 5)
        #expect(requests.filter { $0.line.contains("/roles") }.count == 1)
    }

    @Test("an older hub without the roles endpoint does not stop the device from logging in")
    func olderHubWithoutRolesEndpoint() async throws {
        let requests = try await Self.savedIdentityRun { _ in
            [FakeServer.response(status: 404, contentType: "text/plain", body: Data("404 page not found".utf8))]
        }
        #expect(requests.count == 5)
        #expect(requests.last?.headers["authorization"] == "Bearer access-1")
    }

    @Test("renews the token before it expires")
    func renewBeforeExpiry() async throws {
        let key = P256.Signing.PrivateKey()
        let store = InMemoryDeviceKeyStore(HubDeviceIdentity(deviceId: "dev-1", privateKey: key.rawRepresentation))
        @Sendable func challenge() -> [Data] {
            var reply = Amai_V1_CreateChallengeResponse()
            reply.nonce = Data(repeating: 7, count: 32)
            return [FakeServer.response(body: (try? reply.serializedData()) ?? Data())]
        }
        @Sendable func login(_ token: String) -> [Data] {
            var reply = Amai_V1_LoginResponse()
            reply.accessToken = token
            reply.expiresInSeconds = 100
            return [FakeServer.response(body: (try? reply.serializedData()) ?? Data())]
        }
        let server = try FakeServer([
            { _ in challenge() }, { _ in login("a") }, { _ in [FakeServer.response(body: Data())] },
            { _ in challenge() }, { _ in login("b") }, { _ in [FakeServer.response(body: Data())] },
        ])
        defer { server.stop() }
        let clock = Clock()
        let auth = DeviceKeyAuthenticator(keyStore: store, enrollment: .none, now: { clock.now })
        let client = HubClient(configuration: .init(socketPath: server.path, defaultTimeout: 5), authenticator: auth)
        let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        // 有效期 100 秒：剩余不到五分之一时续期。
        clock.advance(85)
        let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        let used = server.requests.filter { $0.line.contains("StatusService") }.map { $0.headers["authorization"] }
        #expect(used == ["Bearer a", "Bearer b"])
    }

    @Test("without an identity and without a way to pair, authentication fails without contacting the hub")
    func notPaired() async throws {
        let server = try FakeServer([])
        defer { server.stop() }
        let auth = DeviceKeyAuthenticator(keyStore: InMemoryDeviceKeyStore(), enrollment: .none)
        let client = HubClient(configuration: .init(socketPath: server.path, defaultTimeout: 5), authenticator: auth)
        await #expect(throws: HubAuthError.notPaired) {
            let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        }
        #expect(server.requests.isEmpty)
    }

    @Test("the local token is re-read after the hub rejects it")
    func localTokenReread() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-hc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("local-token")
        try Data("amai-local.one".utf8).write(to: file)
        let denied = Data(#"{"code":"unauthenticated"}"#.utf8)
        let server = try FakeServer([
            { _ in [FakeServer.response(body: Data())] },
            { _ in
                // Hub 重启后换了令牌。
                try? Data("amai-local.two".utf8).write(to: file)
                return [FakeServer.response(status: 401, contentType: "application/json", body: denied)]
            },
            { _ in [FakeServer.response(body: Data())] },
        ])
        defer { server.stop() }
        let client = HubClient(configuration: .init(socketPath: server.path, defaultTimeout: 5), authenticator: LocalTokenAuthenticator(tokenFile: file))
        let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        let _: Amai_V1_GetStatusResponse = try await client.unary("amai.v1.StatusService/GetStatus", Amai_V1_GetStatusRequest())
        #expect(server.requests.map { $0.headers["authorization"] } == ["Bearer amai-local.one", "Bearer amai-local.one", "Bearer amai-local.two"])
    }
}

@Suite("Keychain device key store")
struct KeychainStoreTests {
    /// 只在显式要求时碰钥匙串（`AMAI_TEST_KEYCHAIN=1`）：CI 与无界面的会话里钥匙串可能不可用或弹窗。
    @Test("saves, loads and deletes an identity", .enabled(if: ProcessInfo.processInfo.environment["AMAI_TEST_KEYCHAIN"] == "1"))
    func roundTrip() throws {
        let store = KeychainDeviceKeyStore(service: "Amai Host Client Test", account: UUID().uuidString)
        defer { try? store.delete() }
        #expect(try store.load() == nil)
        let identity = HubDeviceIdentity(deviceId: "dev-x", privateKey: P256.Signing.PrivateKey().rawRepresentation)
        try store.save(identity)
        #expect(try store.load() == identity)
        try store.delete()
        #expect(try store.load() == nil)
    }
}

final class KeyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    var value: Data { lock.withLock { data } }
    func set(_ value: Data) { lock.withLock { data = value } }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

@Suite("要用户批准的内容")
struct VisibleTextTests {
    @Test("看不见的字符写出来，其余不变", arguments: [
        ("echo 你好\n\tls -la 👍 é", "echo 你好\n\tls -la 👍 é"),
        ("a\r\u{1b}[2Kb\u{0}", "a\\u{d}\\u{1b}[2Kb\\u{0}"),
        ("safe\u{202e}gpj.exe\u{200b}\u{feff}", "safe\\u{202e}gpj.exe\\u{200b}\\u{feff}"),
        ("x\u{2028}y\u{e000}", "x\\u{2028}y\\u{e000}"),
        ("❤\u{fe0f} q=\u{e0041}\u{e0100}\u{3164}", "❤\u{fe0f} q=\\u{e0041}\\u{e0100}\\u{3164}"),
    ])
    func hiddenCharacters(text: String, shown: String) { #expect(text.showingHiddenCharacters == shown) }
}
