// E19 原型 Swift 客户端：只用系统框架（Foundation、CryptoKit、Network、Security），不依赖 connect-swift。
// 验证 macOS Client 一侧的可行性：
//   1. URLSession 走 TLS，自签证书按指纹固定；
//   2. CryptoKit 的 P-256 设备密钥：配对、对 nonce 签名登录；
//   3. Connect 的一元调用（JSON）与服务端流（带信封的 JSON）；
//   4. 同机：Network.framework 的 NWConnection 走 Unix socket，手写 HTTP/1.1。
import CryptoKit
import Foundation
import Network

struct HostInfo: Decodable { let tcp, fingerprint, pairing_code, socket, local_token: String }
let dir = CommandLine.arguments[1]
let host = try JSONDecoder().decode(HostInfo.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/host.json")))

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

func call(_ session: URLSession, _ path: String, _ body: [String: Any], token: String? = nil) async throws -> (Int, [String: Any]) {
    var req = URLRequest(url: URL(string: "https://\(host.tcp)/\(path)")!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, resp) = try await session.data(for: req)
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    return ((resp as! HTTPURLResponse).statusCode, json)
}

func percentile(_ v: [Double], _ p: Double) -> Double { let s = v.sorted(); return s[Int(Double(s.count - 1) * p)] }

// 1. 错误的指纹
do {
    let bad = URLSession(configuration: .ephemeral, delegate: Pinning(String(repeating: "0", count: 64)), delegateQueue: nil)
    _ = try await call(bad, "amai.e19.v1.PairingService/Challenge", [:])
    print("wrong fingerprint rejected: false")
} catch { print("wrong fingerprint rejected: true") }

let session = URLSession(configuration: .ephemeral, delegate: Pinning(host.fingerprint), delegateQueue: nil)

// 2. 配对：CryptoKit 的 P-256 密钥（正式实现可换成 SecureEnclave.P256，接口相同）
let key = P256.Signing.PrivateKey()
let (ps, pair) = try await call(session, "amai.e19.v1.PairingService/Pair", [
    "pairingCode": host.pairing_code, "devicePublicKey": key.publicKey.x963Representation.base64EncodedString(), "deviceName": "swift-client",
])
guard ps == 200, let deviceId = pair["deviceId"] as? String else { print("pair failed", ps, pair); exit(1) }
print("paired as", deviceId)

// 3. 登录：对 nonce 签名（Host 用 Go 的 ecdsa.VerifyASN1 校验 CryptoKit 的 DER 签名）
let (_, ch) = try await call(session, "amai.e19.v1.PairingService/Challenge", ["deviceId": deviceId])
let nonce = Data(base64Encoded: ch["nonce"] as! String)!
let sig = try key.signature(for: nonce).derRepresentation
let (ls, login) = try await call(session, "amai.e19.v1.PairingService/Login", ["deviceId": deviceId, "nonce": nonce.base64EncodedString(), "signature": sig.base64EncodedString()])
guard ls == 200, let token = login["accessToken"] as? String else { print("login failed", ls, login); exit(1) }
print("login ok, token length", token.count)
let (ns, _) = try await call(session, "amai.e19.v1.IngestService/SubmitBatch", ["batchId": "x"])
print("no token status:", ns)

// 4. URLSession + TLS：50 KB × 200
let payload = Data((0..<50 * 1024).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
var lat: [Double] = []
var lastAck = ""
for seq in 1...200 {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let (s, r) = try await call(session, "amai.e19.v1.IngestService/SubmitBatch", ["batchId": "sw-tcp-\(seq)", "deviceSeq": seq, "payload": payload], token: token)
    lat.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
    precondition(s == 200)
    lastAck = "\(r["contiguousAck"] ?? "?")"
}
print(String(format: "URLSession+TLS+设备令牌: ack=%@  50KB×200  p50=%.2f ms p95=%.2f ms", lastAck, percentile(lat, 0.5), percentile(lat, 0.95)))

// 5. 服务端流：Connect 的流式协议（application/connect+json，5 字节信封）
var sreq = URLRequest(url: URL(string: "https://\(host.tcp)/amai.e19.v1.StatusService/Watch")!)
sreq.httpMethod = "POST"
sreq.setValue("application/connect+json", forHTTPHeaderField: "Content-Type")
sreq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
let msg = try JSONSerialization.data(withJSONObject: ["count": 1000, "intervalMs": 20])
var env = Data([0]); var len = UInt32(msg.count).bigEndian
env.append(Data(bytes: &len, count: 4)); env.append(msg)
sreq.httpBody = env
let (bytes, sresp) = try await session.bytes(for: sreq)
var buffer = Data(), events = 0
let started = DispatchTime.now().uptimeNanoseconds
var firstAt = 0.0
outer: for try await b in bytes {
    buffer.append(b)
    while buffer.count >= 5 {
        let n = Int(buffer[buffer.startIndex + 1]) << 24 | Int(buffer[buffer.startIndex + 2]) << 16 | Int(buffer[buffer.startIndex + 3]) << 8 | Int(buffer[buffer.startIndex + 4])
        guard buffer.count >= 5 + n else { break }
        buffer.removeFirst(5 + n)
        events += 1
        if events == 1 { firstAt = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6 }
        if events == 5 { break outer }   // 提前结束 = 取消
    }
}
bytes.task.cancel()
print(String(format: "server stream via URLSession.bytes: status %d, received %d events incrementally (first after %.0f ms), then cancelled", (sresp as! HTTPURLResponse).statusCode, events, firstAt))

// 6. 同机：NWConnection 走 Unix socket，HTTP/1.1 keep-alive
final class Box: @unchecked Sendable { var data = Data() }
func udsRoundTrip(_ conn: NWConnection, path: String, body: Data, token: String) async throws -> (Int, Data) {
    var head = "POST /\(path) HTTP/1.1\r\nHost: amai-host\r\nContent-Type: application/json\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(body.count)\r\n\r\n".data(using: .utf8)!
    head.append(body)
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        conn.send(content: head, completion: .contentProcessed { e in if let e { c.resume(throwing: e) } else { c.resume() } })
    }
    let box = Box()
    while true {
        let chunk: Data = try await withCheckedThrowingContinuation { c in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { d, _, _, e in
                if let e { c.resume(throwing: e) } else { c.resume(returning: d ?? Data()) }
            }
        }
        if chunk.isEmpty { throw URLError(.networkConnectionLost) }
        box.data.append(chunk)
        if let r = box.data.range(of: Data("\r\n\r\n".utf8)) {
            let header = String(decoding: box.data[..<r.lowerBound], as: UTF8.self)
            let status = Int(header.split(separator: " ")[1]) ?? 0
            let cl = header.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            let have = box.data.count - r.upperBound
            if have >= cl { return (status, box.data.subdata(in: r.upperBound..<(r.upperBound + cl))) }
        }
    }
}
let conn = NWConnection(to: .unix(path: host.socket), using: .tcp)
conn.start(queue: .global())
var ulat: [Double] = []
var uack = "", udev = ""
for seq in 1...200 {
    let body = try JSONSerialization.data(withJSONObject: ["batchId": "sw-uds-\(seq)", "deviceSeq": seq, "payload": payload])
    let t0 = DispatchTime.now().uptimeNanoseconds
    let (s, d) = try await udsRoundTrip(conn, path: "amai.e19.v1.IngestService/SubmitBatch", body: body, token: host.local_token)
    ulat.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
    precondition(s == 200, "status \(s)")
    let r = try JSONSerialization.jsonObject(with: d) as! [String: Any]
    uack = "\(r["contiguousAck"] ?? "?")"; udev = "\(r["deviceId"] ?? "?")"
}
print(String(format: "NWConnection+Unix socket+本地令牌: device=%@ ack=%@  50KB×200  p50=%.2f ms p95=%.2f ms", udev, uack, percentile(ulat, 0.5), percentile(ulat, 0.95)))
conn.cancel()
