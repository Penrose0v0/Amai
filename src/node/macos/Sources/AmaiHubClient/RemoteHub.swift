import Foundation

/// 这台设备配对过的远程 Hub（只记一个，最近配对的）。地址与标识在 App 的偏好里（amai-mcp 也读），私钥在钥匙串里、按证书指纹存放。
public struct RemoteHub: Equatable, Sendable {
    public var address: RemoteHubAddress
    /// 这台设备在它上面的标识。
    public var deviceId: String
    /// 配对时它自报的名称，只用来显示。
    public var name: String

    public init(address: RemoteHubAddress, deviceId: String, name: String) {
        self.address = address
        self.deviceId = deviceId
        self.name = name
    }

    private enum Key {
        static let launch = "hostLaunch", address = "hostRemoteAddress", fingerprint = "hostRemoteFingerprint"
        static let device = "hostRemoteDevice", name = "hostRemoteName"
    }

    /// 配对过的 Hub，不管现在是否在用。
    public static func known(in defaults: UserDefaults) -> RemoteHub? {
        guard let text = defaults.string(forKey: Key.address), let fingerprint = defaults.string(forKey: Key.fingerprint),
              let address = RemoteHubAddress(address: text, fingerprint: fingerprint),
              let device = defaults.string(forKey: Key.device), !device.isEmpty
        else { return nil }
        return RemoteHub(address: address, deviceId: device, name: defaults.string(forKey: Key.name) ?? address.host)
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(address.text, forKey: Key.address)
        defaults.set(address.fingerprint, forKey: Key.fingerprint)
        defaults.set(deviceId, forKey: Key.device)
        defaults.set(name, forKey: Key.name)
    }

    /// 下次启动时用远程的 Hub 还是这台 Mac 上的。
    public static func setInUse(_ remote: Bool, defaults: UserDefaults) {
        if remote { defaults.set(HubConnectionSettings.Launch.remote.rawValue, forKey: Key.launch) } else { defaults.removeObject(forKey: Key.launch) }
    }

    /// 远程 Hub 在这台设备上的目录名：证书指纹的前 16 位。
    public static func key(_ fingerprint: String) -> String { String(fingerprint.prefix(16)) }

    public static let directoryName = "remote-hubs"

    /// 远程 Hub 在这台设备上的目录：`<数据根目录>/remote-hubs/<指纹前 16 位>`（发件箱、外部 MCP 客户端的令牌）。
    public static func directory(root: URL, fingerprint: String) -> URL {
        root.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(key(fingerprint), isDirectory: true)
    }
}
