// 互操作测试用的最小 Swift Client：只用系统框架（Foundation、CryptoKit、Network、Security），没有生成代码，
// 也不依赖 connect-swift。对测试里启动的 Host 完成：
//   1. 经 TLS（URLSession，按证书指纹固定）配对、取挑战、用 CryptoKit 的 P-256 密钥签名登录；
//   2. 经 TLS 提交一个最小的批次；
//   3. 经 Unix socket（NWConnection，手写 HTTP/1.1）用本地令牌提交另一个批次。
// 全部请求与响应都是 Connect 一元调用的**二进制 protobuf**编码（Content-Type: application/proto），
// 消息由下面几十行的手写编解码器按 proto/amai/v1 的字段编号拼出。
//
// 用法：swift-interop <tls 地址> <Host 指纹> <配对码> <socket 路径> <本地令牌>
import CryptoKit
import Foundation
import Network

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
guard arguments.count == 6 else {
    print("usage: swift-interop <tls address> <fingerprint> <pairing code> <socket> <local token>")
    exit(2)
}
let (address, fingerprint, pairingCode, socketPath, localToken) = (arguments[1], arguments[2], arguments[3], arguments[4], arguments[5])

// MARK: protobuf（只有这里用得到的部分：varint 与 length-delimited）

struct Writer {
    var data = Data()
    mutating func varint(_ value: UInt64) {
        var v = value
        while v >= 0x80 { data.append(UInt8(v & 0x7f) | 0x80); v >>= 7 }
        data.append(UInt8(v))
    }
    mutating func int(_ field: Int, _ value: Int64) {
        guard value != 0 else { return }
        varint(UInt64(field << 3)); varint(UInt64(bitPattern: value))
    }
    mutating func bytes(_ field: Int, _ value: Data) {
        varint(UInt64(field << 3 | 2)); varint(UInt64(value.count)); data.append(value)
    }
    mutating func string(_ field: Int, _ value: String) { bytes(field, Data(value.utf8)) }
    mutating func message(_ field: Int, _ build: (inout Writer) -> Void) {
        var nested = Writer(); build(&nested); bytes(field, nested.data)
    }
}

enum Value { case varint(UInt64), bytes(Data) }

func parse(_ input: Data) -> [Int: [Value]] {
    var out: [Int: [Value]] = [:]
    let bytes = [UInt8](input)
    var i = 0
    func readVarint() -> UInt64 {
        var value: UInt64 = 0, shift: UInt64 = 0
        while i < bytes.count {
            let b = bytes[i]; i += 1
            value |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { break }
            shift += 7
        }
        return value
    }
    while i < bytes.count {
        let key = readVarint()
        let field = Int(key >> 3)
        switch key & 7 {
        case 0: out[field, default: []].append(.varint(readVarint()))
        case 2:
            let length = Int(readVarint())
            guard i + length <= bytes.count else { return out }
            out[field, default: []].append(.bytes(Data(bytes[i..<(i + length)]))); i += length
        case 1: i += 8
        case 5: i += 4
        default: return out
        }
    }
    return out
}

func bytesField(_ message: [Int: [Value]], _ field: Int) -> Data {
    if case .bytes(let d)? = message[field]?.first { return d }
    return Data()
}

func intField(_ message: [Int: [Value]], _ field: Int) -> UInt64 {
    if case .varint(let v)? = message[field]?.first { return v }
    return 0
}

// MARK: 契约里的消息

/// SubmitRequest{stream_id=1, records=2[StreamRecord{seq=1, batch=2}]}，批次里一个窗口级的面、一行文字。
func submitRequest(stream: String, seq: Int64, line: String, title: String) -> Data {
    var request = Writer()
    request.string(1, stream)
    request.message(2) { record in
        record.int(1, seq)
        record.message(2) { batch in
            batch.string(1, UUID().uuidString)                       // batch_id
            batch.message(2) { time in                                // time: DeviceTime
                time.message(1) { $0.int(1, Int64(Date().timeIntervalSince1970)) }   // wall_time.seconds
                time.string(2, TimeZone.current.identifier)
            }
            batch.message(3) { $0.string(1, "manual") }             // trigger.kind
            batch.message(7) { surface in                             // surfaces
                surface.string(1, UUID().uuidString)                  // surface_id
                surface.int(2, 2)                                     // scope = SCOPE_WINDOW
                surface.message(5) { app in
                    app.string(1, "macos"); app.string(2, "com.example.SwiftInterop"); app.string(3, "SwiftInterop")
                }
                surface.string(6, title)                              // window_title
                surface.message(9) { text in                          // text: TextContent
                    text.int(1, 1)                                    // state = STATE_FRESH
                    text.message(3) { $0.string(1, line) }            // blocks[0].text
                }
            }
            batch.int(10, 2)                                          // redaction_version
            batch.string(11, "rules-2")                               // l4_rules_version
            batch.int(12, 1)                                          // modality = MODALITY_SCREEN
        }
    }
    return request.data
}

/// SubmitResponse{results=1[RecordResult{seq=1, disposition=2}], contiguous_ack=2}
func describe(_ response: Data) -> String {
    let message = parse(response)
    let result = parse(bytesField(message, 1))
    return "seq=\(intField(result, 1)) disposition=\(intField(result, 2)) ack=\(intField(message, 2))"
}

// MARK: TLS：URLSession，按证书指纹固定

final class Pinning: NSObject, URLSessionDelegate, @unchecked Sendable {
    let fingerprint: String
    init(_ f: String) { fingerprint = f }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let der = SecCertificateCopyData(leaf) as Data
        let hex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        return hex == fingerprint ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }
}

func call(_ session: URLSession, _ procedure: String, _ body: Data, token: String? = nil) async throws -> (Int, Data) {
    var request = URLRequest(url: URL(string: "https://\(address)/\(procedure)")!)
    request.httpMethod = "POST"
    request.setValue("application/proto", forHTTPHeaderField: "Content-Type")
    request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
    request.setValue("1", forHTTPHeaderField: "Amai-Protocol-Version")
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    request.httpBody = body
    let (data, response) = try await session.data(for: request)
    return ((response as! HTTPURLResponse).statusCode, data)
}

func require(_ status: Int, _ what: String, _ body: Data) {
    guard status == 200 else {
        print("FAILED \(what): HTTP \(status) \(String(decoding: body, as: UTF8.self))")
        exit(1)
    }
}

// 指纹不对的会话连不上。
do {
    let wrong = URLSession(configuration: .ephemeral, delegate: Pinning(String(repeating: "0", count: 64)), delegateQueue: nil)
    _ = try await call(wrong, "amai.v1.SessionService/Hello", Data())
    print("wrong-fingerprint rejected=false")
} catch {
    print("wrong-fingerprint rejected=true")
}

let session = URLSession(configuration: .ephemeral, delegate: Pinning(fingerprint), delegateQueue: nil)

// Hello：HelloResponse{protocol_version=1, min_client_protocol_version=2}
var hello = Writer()
hello.int(1, 1); hello.string(3, "swift-interop"); hello.string(5, "macos")
let (helloStatus, helloBody) = try await call(session, "amai.v1.SessionService/Hello", hello.data)
require(helloStatus, "hello", helloBody)
print("hello protocol=\(intField(parse(helloBody), 1)) min-client=\(intField(parse(helloBody), 2))")

// Pair：PairRequest{pairing_code=1, device_public_key=2, device_name=3, platform=4} → PairResponse{device_id=1}
let key = P256.Signing.PrivateKey()
var pair = Writer()
pair.string(1, pairingCode); pair.bytes(2, key.publicKey.x963Representation); pair.string(3, "swift-interop"); pair.string(4, "macos")
let (pairStatus, pairBody) = try await call(session, "amai.v1.SessionService/Pair", pair.data)
require(pairStatus, "pair", pairBody)
let deviceID = String(decoding: bytesField(parse(pairBody), 1), as: UTF8.self)
print("paired device=\(deviceID)")

// CreateChallenge → nonce；Login：LoginRequest{device_id=1, nonce=2, signature=3} → LoginResponse{access_token=1}
var challenge = Writer()
challenge.string(1, deviceID)
let (challengeStatus, challengeBody) = try await call(session, "amai.v1.SessionService/CreateChallenge", challenge.data)
require(challengeStatus, "challenge", challengeBody)
let nonce = bytesField(parse(challengeBody), 1)
var login = Writer()
login.string(1, deviceID); login.bytes(2, nonce); login.bytes(3, try key.signature(for: nonce).derRepresentation)
let (loginStatus, loginBody) = try await call(session, "amai.v1.SessionService/Login", login.data)
require(loginStatus, "login", loginBody)
let token = String(decoding: bytesField(parse(loginBody), 1), as: UTF8.self)
print("login token-length=\(token.count)")

// 没有令牌的提交被拒。
let (anonymousStatus, _) = try await call(session, "amai.v1.IngestService/Submit", submitRequest(stream: "swift-tls", seq: 1, line: "x", title: "x"))
print("no-token status=\(anonymousStatus)")

// 经 TLS 提交。
let (submitStatus, submitBody) = try await call(
    session, "amai.v1.IngestService/Submit",
    submitRequest(stream: "swift-tls", seq: 1, line: "来自 Swift 的一行（TLS）", title: "Swift 互操作"), token: token)
require(submitStatus, "submit over TLS", submitBody)
print("tls-submit \(describe(submitBody))")

// MARK: Unix socket：NWConnection，手写 HTTP/1.1

final class Buffer: @unchecked Sendable { var data = Data() }

func socketCall(_ connection: NWConnection, _ procedure: String, _ body: Data, token: String) async throws -> (Int, Data) {
    var head = Data("POST /\(procedure) HTTP/1.1\r\nHost: amai-host\r\nContent-Type: application/proto\r\nConnect-Protocol-Version: 1\r\nAmai-Protocol-Version: 1\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
    head.append(body)
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        connection.send(content: head, completion: .contentProcessed { e in if let e { c.resume(throwing: e) } else { c.resume() } })
    }
    let buffer = Buffer()
    while true {
        let chunk: Data = try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { d, _, _, e in
                if let e { c.resume(throwing: e) } else { c.resume(returning: d ?? Data()) }
            }
        }
        if chunk.isEmpty { throw URLError(.networkConnectionLost) }
        buffer.data.append(chunk)
        if let range = buffer.data.range(of: Data("\r\n\r\n".utf8)) {
            let header = String(decoding: buffer.data[..<range.lowerBound], as: UTF8.self)
            let status = Int(header.split(separator: " ")[1]) ?? 0
            let length = header.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            if buffer.data.count - range.upperBound >= length {
                return (status, buffer.data.subdata(in: range.upperBound..<(range.upperBound + length)))
            }
        }
    }
}

let connection = NWConnection(to: .unix(path: socketPath), using: .tcp)
connection.start(queue: .global())
let (socketStatus, socketBody) = try await socketCall(
    connection, "amai.v1.IngestService/Submit",
    submitRequest(stream: "swift-uds", seq: 1, line: "来自 Swift 的一行（Unix socket）", title: "Swift 互操作"), token: localToken)
require(socketStatus, "submit over the unix socket", socketBody)
print("uds-submit \(describe(socketBody))")
// 设备令牌在 socket 上同样可用。
let (deviceOverSocket, deviceOverSocketBody) = try await socketCall(
    connection, "amai.v1.IngestService/Submit",
    submitRequest(stream: "swift-tls", seq: 2, line: "第二条（设备令牌经 socket）", title: "Swift 互操作"), token: token)
require(deviceOverSocket, "device token over the unix socket", deviceOverSocketBody)
print("uds-device-submit \(describe(deviceOverSocketBody))")
connection.cancel()
print("done")
