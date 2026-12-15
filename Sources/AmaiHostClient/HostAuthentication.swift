import AmaiProtocol
import CryptoKit
import Foundation

/// 给请求提供访问令牌。`HostClient` 每个请求前取一次；Host 回 UNAUTHENTICATED 时以 `invalidating` 交回被拒的令牌，
/// 要一个新的（令牌过期、Host 重启后换了本地令牌、设备被重新登记）。
public protocol HostAuthenticator: Sendable {
    func token(client: HostClient, invalidating rejected: String?) async throws -> String
}

// MARK: - 本地引导令牌

/// 同机的本地引导令牌：Host 写在数据目录里的 `local-token`（权限 0600），只在 Unix socket 上、对端是同一用户时有效，
/// 得到本机设备（sensor + owner）。Benchmark 的 Host 驱动沿用这种方式。
///
/// 被拒时重新读一次文件：Host 重启时可能换了令牌。
public actor LocalTokenAuthenticator: HostAuthenticator {
    public static let fileName = "local-token"

    public let tokenFile: URL
    private var cached: String?

    public init(tokenFile: URL) { self.tokenFile = tokenFile }

    public init(dataDirectory: URL) { tokenFile = dataDirectory.appendingPathComponent(Self.fileName) }

    public func token(client: HostClient, invalidating rejected: String?) async throws -> String {
        try current(invalidating: rejected)
    }

    func current(invalidating rejected: String? = nil) throws -> String {
        if let cached, cached != rejected || rejected == nil { return cached }
        let value: String
        do {
            value = try String(contentsOf: tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            throw HostAuthError.localTokenUnavailable(String(describing: type(of: error)))
        }
        guard !value.isEmpty else { throw HostAuthError.localTokenUnavailable("empty token file") }
        cached = value
        return value
    }
}

// MARK: - 设备密钥

/// 一台设备在 Host 上的身份：配对时登记的设备标识与 P-256 私钥。
public struct HostDeviceIdentity: Sendable, Equatable, Codable {
    public var deviceId: String
    /// P-256 私钥的原始表示（`P256.Signing.PrivateKey.rawRepresentation`）。
    public var privateKey: Data

    public init(deviceId: String, privateKey: Data) {
        self.deviceId = deviceId
        self.privateKey = privateKey
    }
}

/// 设备身份的存储。正式运行用钥匙串（`KeychainDeviceKeyStore`），测试里用内存存储。
public protocol HostDeviceKeyStore: Sendable {
    func load() throws -> HostDeviceIdentity?
    func save(_ identity: HostDeviceIdentity) throws
    func delete() throws
}

/// 测试用：只在内存里。
public final class InMemoryDeviceKeyStore: HostDeviceKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var identity: HostDeviceIdentity?

    public init(_ identity: HostDeviceIdentity? = nil) { self.identity = identity }

    public func load() throws -> HostDeviceIdentity? { lock.withLock { identity } }
    public func save(_ identity: HostDeviceIdentity) throws { lock.withLock { self.identity = identity } }
    public func delete() throws { lock.withLock { identity = nil } }
}

/// 没有设备身份时怎样配对。
public enum HostEnrollment: Sendable {
    /// 同机：用本地引导令牌向 Host 申请一次性配对码（`POST /v1/admin/pairing-codes`，只给 owner），再用它配对。
    /// 用户不需要做任何事（§5.4）。
    case localPairing(LocalTokenAuthenticator)
    /// 用户给出的配对码（其他设备；阶段 6）。
    case pairingCode(String)
    /// 不配对：没有身份时报 `HostAuthError.notPaired`。
    case none
}

/// 设备密钥认证：没有身份时先配对（登记公钥），之后用私钥对 Host 的一次性 nonce 签名换取短期令牌（session.proto）。
/// 令牌在过期之前（剩余不到有效期的五分之一或 60 秒）主动续期；被拒时重新登录，登录被拒时（设备被吊销、Host 的数据目录换了）
/// 若有配对方式就丢掉旧身份重新配对一次。
public actor DeviceKeyAuthenticator: HostAuthenticator {
    public let keyStore: any HostDeviceKeyStore
    public let enrollment: HostEnrollment
    public let deviceName: String
    public let platform: String
    /// 配对时申请的角色。界面需要 owner。
    public let roles: [String]
    private let now: @Sendable () -> Date

    private var session: (token: String, renewAt: Date)?
    /// 同一时刻只有一次登录在进行：其余调用等它的结果。
    private var pending: Task<String, Error>?

    public init(
        keyStore: any HostDeviceKeyStore, enrollment: HostEnrollment, deviceName: String = Host.current().localizedName ?? "Mac",
        platform: String = "macos", roles: [String] = ["owner"], now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.keyStore = keyStore
        self.enrollment = enrollment
        self.deviceName = deviceName
        self.platform = platform
        self.roles = roles
        self.now = now
    }

    public func token(client: HostClient, invalidating rejected: String?) async throws -> String {
        if let session, session.token != rejected, now() < session.renewAt { return session.token }
        if let pending { return try await pending.value }
        let task = Task { try await self.login(client: client) }
        pending = task
        defer { pending = nil }
        return try await task.value
    }

    /// 当前保存的设备标识（测试与诊断用）。
    public func deviceId() throws -> String? { try keyStore.load()?.deviceId }

    private func login(client: HostClient) async throws -> String {
        session = nil
        var identity = try loadIdentity()
        var enrolledNow = false
        if identity == nil {
            identity = try await enroll(client: client)
            enrolledNow = true
        }
        guard var current = identity else { throw HostAuthError.notPaired }
        do {
            return try await signIn(client: client, identity: current)
        } catch let HostAuthError.rejected(error) where error.code == .unauthenticated && !enrolledNow {
            // 设备在 Host 上已经不存在或被吊销：有配对方式时重新配对一次。
            guard case .localPairing = enrollment else { throw HostAuthError.rejected(error) }
            try? keyStore.delete()
            current = try await enroll(client: client)
            return try await signIn(client: client, identity: current)
        }
    }

    private func loadIdentity() throws -> HostDeviceIdentity? {
        do { return try keyStore.load() } catch { throw HostAuthError.keyStore(String(describing: error)) }
    }

    private func signIn(client: HostClient, identity: HostDeviceIdentity) async throws -> String {
        let key: P256.Signing.PrivateKey
        do { key = try P256.Signing.PrivateKey(rawRepresentation: identity.privateKey) } catch {
            throw HostAuthError.keyStore("stored device key is not a P-256 key")
        }
        do {
            var challengeRequest = Amai_V1_CreateChallengeRequest()
            challengeRequest.deviceID = identity.deviceId
            let challenge: Amai_V1_CreateChallengeResponse = try await client.anonymousUnary(
                "amai.v1.SessionService/CreateChallenge", challengeRequest
            )
            // CryptoKit 对数据做 SHA-256 再签名，与 Host 的 ecdsa.VerifyASN1(公钥, SHA-256(nonce), 签名) 对应。
            let signature = try key.signature(for: challenge.nonce)
            var loginRequest = Amai_V1_LoginRequest()
            loginRequest.deviceID = identity.deviceId
            loginRequest.nonce = challenge.nonce
            loginRequest.signature = signature.derRepresentation
            let login: Amai_V1_LoginResponse = try await client.anonymousUnary("amai.v1.SessionService/Login", loginRequest)
            let ttl = TimeInterval(max(1, login.expiresInSeconds))
            session = (login.accessToken, now().addingTimeInterval(max(1, ttl - max(ttl / 5, min(60, ttl / 2)))))
            return login.accessToken
        } catch let error as HostCallError {
            throw HostAuthError.rejected(error)
        }
    }

    private func enroll(client: HostClient) async throws -> HostDeviceIdentity {
        let code: String
        switch enrollment {
        case .none: throw HostAuthError.notPaired
        case .pairingCode(let given): code = given
        case .localPairing(let local): code = try await Self.localPairingCode(client: client, local: local, roles: roles)
        }
        let key = P256.Signing.PrivateKey()
        var request = Amai_V1_PairRequest()
        request.pairingCode = code
        request.devicePublicKey = key.publicKey.x963Representation
        request.deviceName = deviceName
        request.platform = platform
        let paired: Amai_V1_PairResponse
        do {
            paired = try await client.anonymousUnary("amai.v1.SessionService/Pair", request)
        } catch let error as HostCallError {
            throw HostAuthError.rejected(error)
        }
        let identity = HostDeviceIdentity(deviceId: paired.deviceID, privateKey: key.rawRepresentation)
        do { try keyStore.save(identity) } catch { throw HostAuthError.keyStore(String(describing: error)) }
        return identity
    }

    /// 用本地令牌申请配对码。响应是 JSON（transport.PairingInfo）。
    static func localPairingCode(client: HostClient, local: LocalTokenAuthenticator, roles: [String]) async throws -> String {
        struct Info: Decodable { var pairing_code: String }
        let body = try JSONEncoder().encode(["roles": roles])
        var rejected: String?
        for _ in 0..<2 {
            let token = try await local.current(invalidating: rejected)
            let response = try await client.http(
                method: "POST", path: "/v1/admin/pairing-codes", bearer: token, contentType: "application/json", body: body,
                timeout: client.configuration.defaultTimeout
            )
            if response.status == 401 {
                rejected = token
                continue
            }
            guard response.status == 200, let info = try? JSONDecoder().decode(Info.self, from: response.body) else {
                throw HostAuthError.rejected(HostCallError.decode(procedure: "POST /v1/admin/pairing-codes", status: response.status, body: response.body))
            }
            return info.pairing_code
        }
        throw HostAuthError.localTokenUnavailable("the host rejected the local token")
    }
}
