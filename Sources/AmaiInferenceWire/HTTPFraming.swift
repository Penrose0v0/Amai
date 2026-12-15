import Foundation

/// 推理服务用到的最小 HTTP/1.1：一个连接一个请求，请求带 `Content-Length`，
/// 流式响应用 `Transfer-Encoding: chunked`。服务端与 Swift 客户端共用这里的解析。
public struct HTTPHead: Sendable, Equatable {
    /// 请求行或状态行。
    public var startLine: String
    /// 名称已转成小写。
    public var headers: [String: String]

    public var contentLength: Int? { headers["content-length"].flatMap { Int($0) } }
    public var isChunked: Bool { headers["transfer-encoding"]?.lowercased().contains("chunked") == true }

    /// 请求行的方法与路径（不含查询串）。
    public var request: (method: String, path: String)? {
        let parts = startLine.split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return nil }
        let path = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return (String(parts[0]), path)
    }

    /// 状态行的状态码。
    public var status: Int? {
        let parts = startLine.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1.") else { return nil }
        return Int(parts[1])
    }
}

public enum HTTPFramingError: Error, Equatable {
    case malformed
}

public enum HTTPFraming {
    public static let headLimit = 64 * 1024
    private static let terminator = Data("\r\n\r\n".utf8)

    /// 缓冲里已经有完整的头部时返回它与正文的起点；还不完整时返回 nil。
    public static func splitHead(_ buffer: Data) throws -> (head: HTTPHead, bodyStart: Int)? {
        guard let range = buffer.range(of: terminator) else { return nil }
        guard let text = String(data: buffer[buffer.startIndex..<range.lowerBound], encoding: .utf8) else {
            throw HTTPFramingError.malformed
        }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty, !lines[0].isEmpty else { throw HTTPFramingError.malformed }
        let start = lines.removeFirst()
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw HTTPFramingError.malformed }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return (HTTPHead(startLine: start, headers: headers), range.upperBound - buffer.startIndex)
    }

    public static func requestHead(
        method: String, path: String, host: String, token: String, contentType: String?, contentLength: Int
    ) -> Data {
        var text = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(token)\r\nConnection: close\r\n"
        if let contentType { text += "Content-Type: \(contentType)\r\n" }
        text += "Content-Length: \(contentLength)\r\n\r\n"
        return Data(text.utf8)
    }

    public static func responseHead(status: Int, contentType: String, contentLength: Int?) -> Data {
        var text = "HTTP/1.1 \(status) \(reason(status))\r\nContent-Type: \(contentType)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        if let contentLength {
            text += "Content-Length: \(contentLength)\r\n"
        } else {
            text += "Transfer-Encoding: chunked\r\n"
        }
        return Data((text + "\r\n").utf8)
    }

    public static func chunk(_ payload: Data) -> Data {
        var data = Data(String(payload.count, radix: 16).utf8)
        data.append(contentsOf: [13, 10])
        data.append(payload)
        data.append(contentsOf: [13, 10])
        return data
    }

    public static let lastChunk = Data("0\r\n\r\n".utf8)

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Content Too Large"
        case 431: "Request Header Fields Too Large"
        case 503: "Service Unavailable"
        default: "Error"
        }
    }
}

/// 增量解码 chunked 正文。
public struct ChunkedDecoder: Sendable {
    private var buffer = Data()
    /// 当前分块还剩多少字节没读；nil 表示正在等分块大小那一行。
    private var remaining: Int?
    public private(set) var isFinished = false

    public init() {}

    /// 返回这次新解出来的正文片段。
    public mutating func feed(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var output: [Data] = []
        while !isFinished {
            if let left = remaining {
                // 分块的数据后面跟着一个 CRLF。
                guard buffer.count >= left + 2 else { break }
                let start = buffer.startIndex
                output.append(Data(buffer[start..<start + left]))
                guard buffer[start + left] == 13, buffer[start + left + 1] == 10 else { throw HTTPFramingError.malformed }
                buffer = Data(buffer[(start + left + 2)...])
                remaining = nil
            } else {
                guard let lineEnd = buffer.range(of: Data([13, 10])) else {
                    if buffer.count > 32 { throw HTTPFramingError.malformed }
                    break
                }
                let line = String(decoding: buffer[buffer.startIndex..<lineEnd.lowerBound], as: UTF8.self)
                let size = line.split(separator: ";").first.map(String.init) ?? ""
                guard let count = Int(size.trimmingCharacters(in: .whitespaces), radix: 16), count >= 0 else {
                    throw HTTPFramingError.malformed
                }
                buffer = Data(buffer[lineEnd.upperBound...])
                if count == 0 {
                    isFinished = true
                } else {
                    remaining = count
                }
            }
        }
        return output.filter { !$0.isEmpty }
    }
}

/// 把字节流切成以 `\n` 结尾的行（NDJSON）。
public struct LineBuffer: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func feed(_ data: Data) -> [Data] {
        buffer.append(data)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[buffer.startIndex..<newline])
            buffer = Data(buffer[(newline + 1)...])
            if !line.isEmpty { lines.append(line) }
        }
        return lines
    }
}
