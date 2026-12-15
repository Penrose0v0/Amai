import Foundation
import Network
import SwiftProtobuf

// 同机的 Host 连接：Network.framework 的 NWConnection 走 Unix socket，手写 HTTP/1.1（keep-alive），
// 上面说 Connect 协议的一元调用（`application/proto`）。做法来自 E19（eval/experiments/E19-protocol-auth-transport）：
// URLSession 不支持 Unix socket，只用系统框架就要自己说 HTTP/1.1。
//
// 只实现评测用到的部分：一元调用、普通的 PUT（图像上传）。响应体可以是 Content-Length 或分块传输（Go 的 net/http
// 在响应超过缓冲区时用分块）。服务端流（Connect 的 5 字节信封）评测用不到，没有实现。
//
// 请求按顺序一个一个地走同一条连接（评测本来就是顺序调用的）；连接断了下一次请求重连。

/// Host 返回的错误：Connect 的错误码（`not_found`、`permission_denied`、`unimplemented` 等）与说明。说明不含内容（Host 的约定）。
public struct HostCallError: Error, CustomStringConvertible, Sendable {
    public var procedure: String
    public var httpStatus: Int
    public var code: String
    public var message: String

    public var description: String { "Host 拒绝了 \(procedure)：\(code)（HTTP \(httpStatus)）\(message.isEmpty ? "" : "：\(message)")" }
}

public enum HostConnectionError: Error, CustomStringConvertible {
    case connectionFailed(String)
    case malformedResponse(String)
    case closed

    public var description: String {
        switch self {
        case .connectionFailed(let reason): "连不上 Host 的 Unix socket：\(reason)"
        case .malformedResponse(let reason): "Host 的响应格式不对：\(reason)"
        case .closed: "Host 关闭了连接"
        }
    }
}

final class HostConnection: @unchecked Sendable {
    struct Response {
        var status: Int
        /// 键是小写的头名。
        var headers: [String: String]
        var body: Data
    }

    let socketPath: String
    private let token: String
    private let protocolVersion: Int
    private let queue = DispatchQueue(label: "amai-bench.host-connection")
    private let gate = SerialGate()
    /// 只在持有 `gate` 时读写。
    private var connection: NWConnection?
    private var buffer = Data()

    init(socketPath: String, token: String, protocolVersion: Int = 1) {
        self.socketPath = socketPath
        self.token = token
        self.protocolVersion = protocolVersion
    }

    deinit { connection?.cancel() }

    func close() async {
        await gate.acquire()
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        await gate.release()
    }

    // MARK: Connect

    /// 一元调用。`principal` 是测试构建的读取主体（请求头 Amai-Test-Principal）；nil 时按本地令牌（owner）读。
    func unary<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, principal: String? = nil, as _: Reply.Type = Reply.self
    ) async throws -> (reply: Reply, headers: [String: String]) {
        let body: Data = try request.serializedData()
        var headers = ["Content-Type": "application/proto", "Connect-Protocol-Version": "1"]
        if let principal { headers["Amai-Test-Principal"] = principal }
        let response = try await send(method: "POST", path: "/" + procedure, headers: headers, body: body)
        guard response.status == 200 else { throw Self.error(procedure, response) }
        return (try Reply(serializedBytes: response.body), response.headers)
    }

    /// Connect 的错误体是 JSON：`{"code": "...", "message": "..."}`。
    static func error(_ procedure: String, _ response: Response) -> HostCallError {
        struct Body: Decodable { var code: String?; var message: String?; var error: String? }
        let decoded = try? JSONDecoder().decode(Body.self, from: response.body)
        return HostCallError(
            procedure: procedure, httpStatus: response.status, code: decoded?.code ?? decoded?.error ?? "http_\(response.status)", message: decoded?.message ?? ""
        )
    }

    /// 普通的 HTTP 请求（图像上传）。
    func plain(method: String, path: String, contentType: String, body: Data) async throws -> Response {
        try await send(method: method, path: path, headers: ["Content-Type": contentType], body: body)
    }

    // MARK: HTTP/1.1

    private func send(method: String, path: String, headers: [String: String], body: Data) async throws -> Response {
        await gate.acquire()
        do {
            let response = try await exchange(method: method, path: path, headers: headers, body: body)
            await gate.release()
            return response
        } catch {
            // 半途出错的连接不再复用。
            connection?.cancel()
            connection = nil
            buffer.removeAll()
            await gate.release()
            throw error
        }
    }

    private func exchange(method: String, path: String, headers: [String: String], body: Data) async throws -> Response {
        let conn = try await connected()
        var head = "\(method) \(path) HTTP/1.1\r\nHost: amai-host\r\nAuthorization: Bearer \(token)\r\nAmai-Protocol-Version: \(protocolVersion)\r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(body.count)\r\n\r\n"
        var request = Data(head.utf8)
        request.append(body)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            conn.send(content: request, completion: .contentProcessed { error in
                if let error { c.resume(throwing: HostConnectionError.connectionFailed("\(error)")) } else { c.resume() }
            })
        }
        let response = try await readResponse(conn)
        if response.headers["connection"]?.lowercased() == "close" {
            conn.cancel()
            connection = nil
            buffer.removeAll()
        }
        return response
    }

    private func connected() async throws -> NWConnection {
        if let connection { return connection }
        let conn = NWConnection(to: .unix(path: socketPath), using: .tcp)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let resumed = ResumeOnce()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: if resumed.claim() { c.resume() }
                case .failed(let error), .waiting(let error):
                    if resumed.claim() { c.resume(throwing: HostConnectionError.connectionFailed("\(error)")) }
                case .cancelled: if resumed.claim() { c.resume(throwing: HostConnectionError.closed) }
                default: break
                }
            }
            conn.start(queue: queue)
        }
        conn.stateUpdateHandler = nil
        connection = conn
        buffer.removeAll()
        return conn
    }

    private func receive(_ conn: NWConnection) async throws {
        let chunk: Data = try await withCheckedThrowingContinuation { c in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, complete, error in
                if let error { c.resume(throwing: HostConnectionError.connectionFailed("\(error)")) }
                else if let data, !data.isEmpty { c.resume(returning: data) }
                else if complete { c.resume(throwing: HostConnectionError.closed) }
                else { c.resume(returning: Data()) }
            }
        }
        buffer.append(chunk)
    }

    /// 从缓冲里取出一行（不含 CRLF）；不够时再读。
    private func line(_ conn: NWConnection) async throws -> String {
        while true {
            if let r = buffer.range(of: Data("\r\n".utf8)) {
                let text = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                return text
            }
            try await receive(conn)
        }
    }

    private func bytes(_ conn: NWConnection, _ count: Int) async throws -> Data {
        while buffer.count < count { try await receive(conn) }
        let out = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return out
    }

    private func readResponse(_ conn: NWConnection) async throws -> Response {
        let statusLine = try await line(conn)
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let status = Int(parts[1]) else {
            throw HostConnectionError.malformedResponse("status line")
        }
        var headers: [String: String] = [:]
        while true {
            let header = try await line(conn)
            if header.isEmpty { break }
            guard let colon = header.firstIndex(of: ":") else { throw HostConnectionError.malformedResponse("header") }
            headers[header[..<colon].lowercased()] = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Data()
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            while true {
                let sizeLine = try await line(conn)
                guard let size = Int(sizeLine.split(separator: ";")[0].trimmingCharacters(in: .whitespaces), radix: 16) else {
                    throw HostConnectionError.malformedResponse("chunk size")
                }
                if size == 0 {
                    // 尾部的头（没有用到），到空行为止。
                    while try await !line(conn).isEmpty {}
                    break
                }
                body.append(try await bytes(conn, size))
                guard try await line(conn).isEmpty else { throw HostConnectionError.malformedResponse("chunk terminator") }
            }
        } else if let length = headers["content-length"].flatMap(Int.init) {
            body = try await bytes(conn, length)
        } else if status != 204 && status != 304 {
            throw HostConnectionError.malformedResponse("neither a content length nor chunked encoding")
        }
        return Response(status: status, headers: headers, body: body)
    }
}

/// 一次只放一个调用者进去的门（异步的互斥）。
actor SerialGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

/// 回调只恢复一次 continuation。
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }
}
