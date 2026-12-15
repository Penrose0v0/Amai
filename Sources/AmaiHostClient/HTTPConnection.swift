import Foundation
import Network

// 同机 Host 的一条连接：Network.framework 的 NWConnection 走 Unix socket，手写 HTTP/1.1（keep-alive）。
// URLSession 不支持 Unix socket，只用系统框架就要自己说 HTTP/1.1（E19，eval/experiments/E19-protocol-auth-transport）。
//
// 一条连接同一时刻只承载一个请求：一元调用读完响应后放回连接池；服务端流独占一条连接直到流结束。
// 响应体可以是 Content-Length 或分块传输（Go 的 net/http 在响应超过缓冲区、或处理器中途 Flush 时用分块）。

/// 一次 HTTP 响应的头部。键是小写的头名。
struct HTTPHead: Sendable {
    var status: Int
    var headers: [String: String]

    var isChunked: Bool { headers["transfer-encoding"]?.lowercased().contains("chunked") == true }
    var contentLength: Int? { headers["content-length"].flatMap(Int.init) }
    var closesConnection: Bool { headers["connection"]?.lowercased() == "close" }
}

final class HTTPConnection: @unchecked Sendable {
    let socketPath: String
    private let queue: DispatchQueue
    private let connection: NWConnection
    /// 只由持有这条连接的一个调用者读写（连接池保证）。
    private var buffer = Data()
    /// 分块传输里当前块还剩多少字节没读（流式读取用）。
    private var chunkRemaining = 0
    /// Content-Length 的响应体还剩多少字节没读；还没开始读时为 nil。
    private var lengthRemaining: Int?
    private var bodyDone = false
    private(set) var isBroken = false

    init(socketPath: String) {
        self.socketPath = socketPath
        queue = DispatchQueue(label: "amai.host-client.connection")
        connection = NWConnection(to: .unix(path: socketPath), using: .tcp)
    }

    deinit { connection.cancel() }

    func cancel() {
        isBroken = true
        connection.cancel()
    }

    func open() async throws {
        let conn = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let resumed = ResumeOnce()
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready: if resumed.claim() { c.resume() }
                    case .failed(let error), .waiting(let error):
                        if resumed.claim() { c.resume(throwing: HostTransportError.connectionFailed("\(error)")) }
                    case .cancelled: if resumed.claim() { c.resume(throwing: CancellationError()) }
                    default: break
                    }
                }
                conn.start(queue: queue)
            }
        } onCancel: {
            conn.cancel()
        }
        conn.stateUpdateHandler = nil
    }

    // MARK: 发送

    func send(method: String, path: String, headers: [(String, String)], body: Data) async throws {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: amai-host\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(body.count)\r\n\r\n"
        var request = Data(head.utf8)
        request.append(body)
        let conn = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                conn.send(content: request, completion: .contentProcessed { error in
                    if let error { c.resume(throwing: HostTransportError.connectionFailed("\(error)")) } else { c.resume() }
                })
            }
        } onCancel: {
            conn.cancel()
        }
        bodyDone = false
        chunkRemaining = 0
        lengthRemaining = nil
    }

    // MARK: 接收

    func readHead() async throws -> HTTPHead {
        let statusLine = try await line()
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let status = Int(parts[1]) else {
            throw HostTransportError.malformedResponse("status line")
        }
        var headers: [String: String] = [:]
        while true {
            let header = try await line()
            if header.isEmpty { break }
            guard let colon = header.firstIndex(of: ":") else { throw HostTransportError.malformedResponse("header") }
            headers[header[..<colon].lowercased()] = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return HTTPHead(status: status, headers: headers)
    }

    /// 读完整个响应体，上限 `limit` 字节（超过时断开连接并报错，不把无界的数据读进内存）。
    func readBody(_ head: HTTPHead, limit: Int) async throws -> Data {
        var body = Data()
        while let piece = try await readBodyPiece(head) {
            body.append(piece)
            guard body.count <= limit else {
                cancel()
                throw HostTransportError.malformedResponse("response body exceeds \(limit) bytes")
            }
        }
        return body
    }

    /// 流式读取：返回下一段响应体，读完时返回 nil。
    func readBodyPiece(_ head: HTTPHead) async throws -> Data? {
        if bodyDone { return nil }
        if head.isChunked {
            if chunkRemaining == 0 {
                let sizeLine = try await line()
                guard let size = Int(sizeLine.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? "", radix: 16) else {
                    throw HostTransportError.malformedResponse("chunk size")
                }
                if size == 0 {
                    // 尾部的头（没有用到），到空行为止。
                    while try await !line().isEmpty {}
                    bodyDone = true
                    return nil
                }
                chunkRemaining = size
            }
            if buffer.isEmpty { try await receive() }
            let take = min(chunkRemaining, buffer.count)
            let out = Data(buffer.prefix(take))
            buffer.removeFirst(take)
            chunkRemaining -= take
            if chunkRemaining == 0 {
                guard try await line().isEmpty else { throw HostTransportError.malformedResponse("chunk terminator") }
            }
            return out
        }
        if let length = head.contentLength {
            let remaining = lengthRemaining ?? length
            if remaining == 0 {
                bodyDone = true
                return nil
            }
            if buffer.isEmpty { try await receive() }
            let take = min(remaining, buffer.count)
            let out = Data(buffer.prefix(take))
            buffer.removeFirst(take)
            lengthRemaining = remaining - take
            if remaining - take == 0 { bodyDone = true }
            return out
        }
        if head.status == 204 || head.status == 304 {
            bodyDone = true
            return nil
        }
        throw HostTransportError.malformedResponse("neither a content length nor chunked encoding")
    }

    private func receive() async throws {
        let conn = connection
        let chunk: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, complete, error in
                    if let error { c.resume(throwing: HostTransportError.connectionFailed("\(error)")) }
                    else if let data, !data.isEmpty { c.resume(returning: data) }
                    else if complete { c.resume(throwing: HostTransportError.closed) }
                    else { c.resume(returning: Data()) }
                }
            }
        } onCancel: {
            conn.cancel()
        }
        buffer.append(chunk)
    }

    /// 从缓冲里取出一行（不含 CRLF）；不够时再读。一行的长度有上限。
    private func line() async throws -> String {
        while true {
            if let r = buffer.range(of: Data("\r\n".utf8)) {
                let text = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                return text
            }
            guard buffer.count < 64 * 1024 else { throw HostTransportError.malformedResponse("header line too long") }
            try await receive()
        }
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
