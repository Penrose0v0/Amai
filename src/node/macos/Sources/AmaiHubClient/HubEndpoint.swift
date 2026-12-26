import CryptoKit
import Foundation
import Network
import Security

/// Hub 在哪里、怎样连（docs/host-client-architecture.md §6.2、§6.3）。
public enum HubEndpoint: Sendable, Equatable {
    /// 同机：Unix socket，明文；身份由文件权限、对端用户与令牌保证。
    case unixSocket(String)
    /// 其他设备：TCP 上的 TLS 1.3，按 Hub 的证书指纹固定。
    case remote(RemoteHubAddress)
}

/// 另一台机器上的 Hub：地址与它的证书指纹。没有"第一次连接时信任"：指纹来自带外通道（`amai-hub pair` 的输出），
/// 或在配对时看到、并由验证码的双向证明确认过（`RemotePairing`，ADR-0027）。
public struct RemoteHubAddress: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    /// Hub 证书 DER 的 SHA-256（小写十六进制，64 个字符）。
    public let fingerprint: String

    /// - Parameter address: `主机:端口`；IPv6 写作 `[::1]:47800`。格式不对或指纹不是 64 位十六进制时返回 nil。
    public init?(address: String, fingerprint: String) {
        guard let colon = address.lastIndex(of: ":"), let port = UInt16(address[address.index(after: colon)...]), port > 0 else { return nil }
        var host = String(address[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        } else if host.contains(":") {
            // 没有方括号的 IPv6：分不清哪里是端口。
            return nil
        }
        let normalized = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty, normalized.utf8.count == 64, normalized.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        self.host = host
        self.port = port
        self.fingerprint = normalized
    }

    /// `主机:端口`，IPv6 带方括号。
    public var text: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    package var endpoint: NWEndpoint { .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!) }
}

/// 一条 TLS 连接的指纹校验。只看叶证书的指纹：Hub 的证书是自签的，不做链校验，也不看名称与系统的信任设置
///（系统信任的证书指纹不符照样拒绝）。TLS 握手同时证明对方持有这张证书的私钥。
package final class PinnedTLS: @unchecked Sendable {
    /// nil：接受任何证书，只记下它的指纹（配对前看一眼证书用，之后的连接都固定记下的指纹）。
    private let fingerprint: String?
    private let lock = NSLock()
    private var mismatch = false
    private var seen: String?

    package init(fingerprint: String?) { self.fingerprint = fingerprint }

    /// 握手时对方出示的叶证书的指纹。
    var seenFingerprint: String? { lock.withLock { seen } }

    /// 握手时见到的是别的证书：不是普通的连接失败，重试也不会好。
    package var sawAnotherCertificate: Bool { lock.withLock { mismatch } }

    package func parameters(queue: DispatchQueue) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        // 会话恢复时不再出示证书，校验回调也就不会被调用：关掉，让每条连接都校验指纹。
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        sec_protocol_options_set_verify_block(options, { [self] _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            let presented = chain?.first.map { Self.fingerprint(of: SecCertificateCopyData($0) as Data) }
            let matches = presented != nil && (fingerprint == nil || presented == fingerprint)
            lock.withLock {
                seen = presented
                if !matches { mismatch = true }
            }
            complete(matches)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // 对方不声不响地消失（拔网线、睡眠）时，空闲的长连接（服务端流）也能发现。
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        return NWParameters(tls: tls, tcp: tcp)
    }

    static func fingerprint(of der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }
}
