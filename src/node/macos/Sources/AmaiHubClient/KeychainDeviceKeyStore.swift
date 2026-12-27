import Foundation

/// 设备身份存在登录钥匙串里（`KeychainItem`）。项的内容是 `HubDeviceIdentity` 的 JSON：设备标识与 P-256 私钥。
/// 私钥不离开钥匙串之外的地方，不写日志。
///
/// `account` 区分不同的 Hub（例如按 socket 路径或 Hub 证书指纹）：同一台 Mac 连两个 Hub 时各有各的身份。
public struct KeychainDeviceKeyStore: HubDeviceKeyStore {
    public typealias KeychainFailure = KeychainItem.Failure

    private let item: KeychainItem

    public init(service: String = "Amai Host Client", account: String) {
        item = KeychainItem(service: service, account: account)
    }

    public func load() throws -> HubDeviceIdentity? {
        try item.load().map { try JSONDecoder().decode(HubDeviceIdentity.self, from: $0) }
    }

    public func save(_ identity: HubDeviceIdentity) throws { try item.save(JSONEncoder().encode(identity)) }

    public func delete() throws { try item.delete() }
}
