import Foundation
import Security

/// 设备身份存在登录钥匙串里（通用密码项，只在这台设备、解锁后可读，不随 iCloud 钥匙串同步）。
/// 项的内容是 `HostDeviceIdentity` 的 JSON：设备标识与 P-256 私钥。私钥不离开钥匙串之外的地方，不写日志。
///
/// `account` 区分不同的 Host（例如按 socket 路径或 Host 证书指纹）：同一台 Mac 连两个 Host 时各有各的身份。
public struct KeychainDeviceKeyStore: HostDeviceKeyStore {
    public let service: String
    public let account: String

    public init(service: String = "Amai Host Client", account: String) {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func load() throws -> HostDeviceIdentity? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw KeychainFailure(status: status) }
        return try JSONDecoder().decode(HostDeviceIdentity.self, from: data)
    }

    public func save(_ identity: HostDeviceIdentity) throws {
        let data = try JSONEncoder().encode(identity)
        let update = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainFailure(status: update) }
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
    }

    public func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainFailure(status: status) }
    }

    /// 钥匙串的错误码（`OSStatus`）。不带内容。
    public struct KeychainFailure: Error, CustomStringConvertible {
        public let status: OSStatus
        public var description: String { "keychain status \(status)" }
    }
}
