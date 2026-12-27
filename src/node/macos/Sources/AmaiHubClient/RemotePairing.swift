import AmaiProtocol
import CryptoKit
import Foundation
import Network
import Security

/// 在这台设备上发起的一次配对（ADR-0027）：请求 → 等已配对的设备确认 → 输入它显示的验证码 → 完成。
///
/// 第一次连接时不知道 Hub 的证书：先看一眼证书记下指纹，之后的请求都固定它，再由验证码的双向证明确认这就是用户要连的 Hub。
/// 证明通过之前得到的一切（包括 Hub 的名称）都未经证实，不保存。
public struct RemotePairing: Sendable {
    public enum State: Sendable, Equatable {
        case pending, approved, completed, denied, expired, failed
    }

    public enum Completion: Sendable, Equatable {
        /// 已配对。`identity` 由调用方保存（钥匙串，按 `address.fingerprint`）。
        case paired(HubDeviceIdentity)
        case wrongCode(attemptsLeft: Int)
    }

    public enum Failure: Error, Sendable, Equatable {
        /// 地址的格式不对。
        case invalidAddress
        /// Hub 接受了验证码，却证明不了自己也知道它：对方不是用户要连的 Hub。
        case hubNotVerified
    }

    /// 地址与看到的证书指纹。配对完成之前未经证实。
    public let address: RemoteHubAddress
    /// Hub 自报的名称：只用来显示。
    public let hubName: String
    public let expiresAt: Date

    private let client: HubClient
    private let key: P256.Signing.PrivateKey
    private let requestId: String
    private let deviceNonce: Data
    private let hubNonce: Data

    /// 缺省的端口：输入的地址没有写端口时用它。
    public static let defaultPort: UInt16 = 47800

    /// 用户输入的地址（可以不写端口）规范成 `主机:端口`；认不出时为 nil。
    public static func normalizedAddress(_ typed: String, defaultPort: UInt16 = defaultPort) -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace || $0 == "/" }) else { return nil }
        let placeholder = String(repeating: "0", count: 64)
        // 没有方括号的 IPv6：整个是主机。
        let bare = text.filter { $0 == ":" }.count > 1 && !text.hasPrefix("[") ? "[\(text)]" : text
        for candidate in [bare, "\(bare):\(defaultPort)"] {
            if let parsed = RemoteHubAddress(address: candidate, fingerprint: placeholder), !parsed.host.hasSuffix("]") { return parsed.text }
        }
        return nil
    }

    /// 向 Hub 请求配对。连不上时抛出 `HubTransportError`，Hub 不接受（请求太多、刚被拒绝过）时抛出 `HubCallError`。
    public static func request(address typed: String, deviceName: String, timeout: TimeInterval = 10) async throws -> RemotePairing {
        guard let normalized = normalizedAddress(typed), let address = try await seenAddress(normalized, timeout: timeout) else {
            throw Failure.invalidAddress
        }
        let client = HubClient(configuration: .init(endpoint: .remote(address), defaultTimeout: timeout), authenticator: NoAuthenticator())
        let key = P256.Signing.PrivateKey()
        var request = Amai_V1_RequestPairingRequest()
        request.deviceName = deviceName
        request.platform = "macos"
        request.devicePublicKey = key.publicKey.x963Representation
        request.deviceNonce = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        let offer: Amai_V1_RequestPairingResponse = try await client.anonymousUnary("amai.v1.PairingService/RequestPairing", request)
        return RemotePairing(
            address: address, hubName: offer.hubName, expiresAt: Date().addingTimeInterval(TimeInterval(offer.expiresInSeconds)),
            client: client, key: key, requestId: offer.requestID, deviceNonce: request.deviceNonce, hubNonce: offer.hubNonce
        )
    }

    /// 看一眼 `address`（`主机:端口`）出示的证书，返回带着它的指纹的地址。不发送任何请求。
    public static func seenAddress(_ address: String, timeout: TimeInterval = 10) async throws -> RemoteHubAddress? {
        guard let parsed = RemoteHubAddress(address: address, fingerprint: String(repeating: "0", count: 64)) else { return nil }
        let fingerprint = try await HubClient.withTimeout(timeout, procedure: "certificate") {
            try await CertificateProbe.fingerprint(host: parsed.host, port: parsed.port)
        }
        return RemoteHubAddress(address: address, fingerprint: fingerprint)
    }

    public func state() async throws -> State {
        var request = Amai_V1_GetPairingRequestRequest()
        request.requestID = requestId
        let reply: Amai_V1_GetPairingRequestResponse = try await client.anonymousUnary("amai.v1.PairingService/GetPairingRequest", request)
        return State(reply.state)
    }

    /// 用户输入了验证码。推导密钥要做二十万次迭代（几十毫秒），不在调用方的执行器上做。
    public func complete(code: String) async throws -> Completion {
        let publicKey = key.publicKey.x963Representation
        let (address, requestId, deviceNonce, hubNonce) = (address, requestId, deviceNonce, hubNonce)
        let computed = await Task.detached(priority: .userInitiated) {
            PairingProof(
                code: code, hubFingerprint: address.fingerprint, devicePublicKey: publicKey, requestId: requestId,
                deviceNonce: deviceNonce, hubNonce: hubNonce
            )
        }.value
        guard let proof = computed else { throw Failure.hubNotVerified }
        var request = Amai_V1_CompletePairingRequest()
        request.requestID = requestId
        request.deviceProof = proof.deviceProof
        let reply: Amai_V1_CompletePairingResponse = try await client.anonymousUnary("amai.v1.PairingService/CompletePairing", request)
        guard reply.accepted else { return .wrongCode(attemptsLeft: Int(reply.attemptsLeft)) }
        // 设备标识会用作发件箱的目录名：只接受普通的标识字符。
        guard proof.verifies(hubProof: reply.hubProof, deviceId: reply.deviceID),
              reply.deviceID.utf8.allSatisfy({ UInt8(ascii: "0")...UInt8(ascii: "9") ~= $0 || UInt8(ascii: "a")...UInt8(ascii: "z") ~= $0
                      || UInt8(ascii: "A")...UInt8(ascii: "Z") ~= $0 || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") })
        else { throw Failure.hubNotVerified }
        return .paired(HubDeviceIdentity(deviceId: reply.deviceID, privateKey: key.rawRepresentation))
    }

    public func close() async { await client.close() }
}

extension RemotePairing.State {
    init(_ state: Amai_V1_PairingState) {
        self = switch state {
        case .pending: .pending
        case .approved: .approved
        case .completed: .completed
        case .denied: .denied
        case .failed: .failed
        default: .expired
        }
    }
}

/// 只做不需要令牌的调用。
struct NoAuthenticator: HubAuthenticator {
    func token(client: HubClient, invalidating rejected: String?) async throws -> String { throw HubAuthError.notPaired }
}

/// 完成一次 TLS 握手，记下对方的叶证书，然后断开。
private enum CertificateProbe {
    static func fingerprint(host: String, port: UInt16) async throws -> String {
        let queue = DispatchQueue(label: "amai.host-client.probe")
        let seen = PinnedTLS(fingerprint: nil)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: seen.parameters(queue: queue))
        defer { connection.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let resumed = ResumeOnce()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: if resumed.claim() { c.resume() }
                    case .failed(let error), .waiting(let error):
                        if resumed.claim() { c.resume(throwing: HubTransportError.connectionFailed("\(error)")) }
                    case .cancelled: if resumed.claim() { c.resume(throwing: CancellationError()) }
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
        guard let fingerprint = seen.seenFingerprint else { throw HubTransportError.malformedResponse("no certificate") }
        return fingerprint
    }
}
