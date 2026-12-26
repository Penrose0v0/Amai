import AmaiHubClient
import CryptoKit
import Foundation

/// 把这台设备与另一台机器上的 Agent 配对（docs/api.md「配对」）：请求 → 那台机器显示 8 位码 → 用户在这里输入。
///
/// 双方的证明与 Amai 的设备配对相同（`PairingProof`，ADR-0027），公钥的位置上是令牌的散列：令牌由这台设备生成，Agent 只存散列。
/// 证明绑着这台设备看到的证书，所以中间有人时会失败；完成之前得到的一切都未经证实，不保存。
public struct AgentPairing: Sendable {
    public enum Completion: Sendable, Equatable {
        /// 已配对：由调用方保存地址（带着证书指纹）与令牌。`client` 是 Agent 给这台设备的编号，取消配对时用。
        case paired(RemoteHubAddress, token: String, client: String)
        case wrongCode(attemptsLeft: Int)
    }

    /// 输入的地址没有写端口时用它。
    public static let defaultPort: UInt16 = 7718

    public let address: RemoteHubAddress
    public let expiresAt: Date
    private let client: AgentClient
    private let token: String
    private let id: String
    private let ownNonce: Data
    private let theirNonce: Data

    public static func request(address typed: String, deviceName: String) async throws -> AgentPairing {
        guard let normalized = RemotePairing.normalizedAddress(typed, defaultPort: defaultPort) else { throw AgentError.invalidAddress }
        let seen: RemoteHubAddress?
        do { seen = try await RemotePairing.seenAddress(normalized) } catch { throw AgentError.from(error) }
        guard let address = seen else { throw AgentError.invalidAddress }
        let token = random(32).map { String(format: "%02x", $0) }.joined()
        let nonce = random(32)
        struct Request: Encodable { var name: String; var tokenSha256: String; var nonce: Data }
        struct Offer: Decodable { var id: String; var nonce: Data; var expiresIn: Int }
        let client = AgentClient(endpoint: .remote(address, token: ""))
        let offer: Offer = try await client.call("POST", "/v1/pair", body: Request(
            name: deviceName, tokenSha256: hash(token).map { String(format: "%02x", $0) }.joined(), nonce: nonce
        ))
        return AgentPairing(
            address: address, expiresAt: Date().addingTimeInterval(TimeInterval(offer.expiresIn)),
            client: client, token: token, id: offer.id, ownNonce: nonce, theirNonce: offer.nonce
        )
    }

    /// 用户输入了验证码。推导密钥要几十毫秒，不在调用方的执行器上做。
    public func complete(code: String) async throws -> Completion {
        let pairing = self
        guard let proof = await Task.detached(priority: .userInitiated, operation: {
            PairingProof(
                code: code, hubFingerprint: pairing.address.fingerprint, devicePublicKey: Self.hash(pairing.token), requestId: pairing.id,
                deviceNonce: pairing.ownNonce, hubNonce: pairing.theirNonce
            )
        }).value else { throw AgentError.notVerified }
        struct Request: Encodable { var proof: Data }
        struct Reply: Decodable { var client: String; var proof: Data }
        do {
            let reply: Reply = try await client.call("POST", "/v1/pair/\(id)", body: Request(proof: proof.deviceProof))
            guard proof.verifies(hubProof: reply.proof, deviceId: reply.client) else { throw AgentError.notVerified }
            return .paired(address, token: token, client: reply.client)
        } catch let error as WrongPairingCode {
            return .wrongCode(attemptsLeft: error.attemptsLeft)
        }
    }

    private static func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    }

    private static func hash(_ token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }
}
