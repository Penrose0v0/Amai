import Foundation

/// 阶段 4 的开关 `hostReadPath` 与同机 Host 的位置（docs/host-client-architecture.md §8.7）。App 与 amai-mcp 读同一套来源，
/// 环境变量优先：
///
/// | 用途 | UserDefaults 键（App 的偏好；也可以作为启动参数 `-hostReadPath YES`） | 环境变量 |
/// |---|---|---|
/// | 开关 | `hostReadPath`（Bool） | `AMAI_HOST_READ_PATH=1` |
/// | Host 的数据目录（本地令牌、运行信息在这里） | `hostDataDirectory` | `AMAI_HOST_DATA_DIR` |
/// | Host 的 Unix socket | `hostSocket` | `AMAI_HOST_SOCKET` |
/// | 设备身份 | `hostAuth`：`device`（默认）或 `local` | `AMAI_HOST_AUTH` |
///
/// 数据目录与 socket 的默认值与 `amai-host serve` 相同：`~/Library/Application Support/Amai-Host` 与其中的 `host.sock`。
public struct HostConnectionSettings: Equatable, Sendable {
    public enum Auth: String, Equatable, Sendable {
        case device
        case local
    }

    public var socketPath: String
    public var dataDirectory: URL
    public var auth: Auth

    public init(socketPath: String, dataDirectory: URL, auth: Auth) {
        self.socketPath = socketPath
        self.dataDirectory = dataDirectory
        self.auth = auth
    }

    /// App 的偏好域。amai-mcp 由外部 Agent 启动、不在 App 的进程里，按这个域读 App 的设置。
    public static let appDefaultsDomain = "com.amai.app"

    /// 开关关闭时为 nil。
    public static func load(defaults: UserDefaults, environment: [String: String]) -> HostConnectionSettings? {
        guard isEnabled(defaults: defaults, environment: environment) else { return nil }
        return locate(defaults: defaults, environment: environment)
    }

    public static func isEnabled(defaults: UserDefaults, environment: [String: String]) -> Bool {
        if let flag = environment["AMAI_HOST_READ_PATH"], !flag.isEmpty {
            return ["1", "true", "yes", "on"].contains(flag.lowercased())
        }
        return defaults.bool(forKey: "hostReadPath")
    }

    /// Host 的位置（不看开关）。
    public static func locate(defaults: UserDefaults, environment: [String: String]) -> HostConnectionSettings {
        func value(_ key: String, _ variable: String) -> String? {
            if let set = environment[variable], !set.isEmpty { return set }
            return defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dataDirectory = value("hostDataDirectory", "AMAI_HOST_DATA_DIR").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? support.appendingPathComponent("Amai-Host", isDirectory: true)
        let socket = value("hostSocket", "AMAI_HOST_SOCKET").map { ($0 as NSString).expandingTildeInPath }
            ?? dataDirectory.appendingPathComponent("host.sock").path
        let auth = value("hostAuth", "AMAI_HOST_AUTH").flatMap(Auth.init(rawValue:)) ?? .device
        return HostConnectionSettings(socketPath: socket, dataDirectory: dataDirectory, auth: auth)
    }
}
