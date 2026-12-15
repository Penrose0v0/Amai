import enum AmaiCore.AmaiLog
import AmaiHostClient
import AmaiHostReadPath
import Foundation

/// 阶段 4 的开关 `hostReadPath`（docs/host-client-architecture.md §8.7）：打开时主窗口与隐私设置页经协议读写一个同机的 Go Host，
/// 关掉就回到进程内的实现。默认关闭。采集与入库仍走进程内的路径；助手面板与 amai-mcp 不在这里。
///
/// 开发者设置，不进配置文件（配置文件的格式不因阶段 4 改变）。读两个来源，环境变量优先：
///
/// | 用途 | UserDefaults 键（也可以作为启动参数 `-hostReadPath YES`） | 环境变量 |
/// |---|---|---|
/// | 开关 | `hostReadPath`（Bool） | `AMAI_HOST_READ_PATH=1` |
/// | Host 的数据目录（本地令牌在这里） | `hostDataDirectory` | `AMAI_HOST_DATA_DIR` |
/// | Host 的 Unix socket | `hostSocket` | `AMAI_HOST_SOCKET` |
/// | 设备身份 | `hostAuth`：`device`（默认）或 `local` | `AMAI_HOST_AUTH` |
///
/// 数据目录与 socket 的默认值与 `amai-host serve` 相同：`~/Library/Application Support/Amai-Host` 与其中的 `host.sock`。
/// `device`：设备密钥存在钥匙串里，第一次连接时用本地令牌向 Host 申请配对码完成本机配对，之后挑战登录、令牌到期前续期；
/// `local`：直接用本地令牌（与 amai-bench 的 Host 驱动相同）。
struct HostReadPathSetting: Equatable {
    enum Auth: String, Equatable {
        case device
        case local
    }

    var socketPath: String
    var dataDirectory: URL
    var auth: Auth

    /// 开关关闭时为 nil。
    static func load(defaults: UserDefaults = .standard, environment: [String: String] = ProcessInfo.processInfo.environment) -> HostReadPathSetting? {
        func value(_ key: String, _ variable: String) -> String? {
            if let set = environment[variable], !set.isEmpty { return set }
            return defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        }
        let enabled: Bool = if let flag = environment["AMAI_HOST_READ_PATH"], !flag.isEmpty {
            ["1", "true", "yes", "on"].contains(flag.lowercased())
        } else {
            defaults.bool(forKey: "hostReadPath")
        }
        guard enabled else { return nil }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dataDirectory = value("hostDataDirectory", "AMAI_HOST_DATA_DIR").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? support.appendingPathComponent("Amai-Host", isDirectory: true)
        let socket = value("hostSocket", "AMAI_HOST_SOCKET").map { ($0 as NSString).expandingTildeInPath }
            ?? dataDirectory.appendingPathComponent("host.sock").path
        let auth = value("hostAuth", "AMAI_HOST_AUTH").flatMap(Auth.init(rawValue:)) ?? .device
        return HostReadPathSetting(socketPath: socket, dataDirectory: dataDirectory, auth: auth)
    }

    /// 按设置建出协议客户端。不连接：第一次调用时才连（Host 没有运行时界面显示错误，不影响启动）。
    func makeReadPath() -> HostReadPath {
        let local = LocalTokenAuthenticator(dataDirectory: dataDirectory)
        let authenticator: any HostAuthenticator = switch auth {
        case .local: local
        case .device:
            DeviceKeyAuthenticator(
                // 按 socket 区分：同一台 Mac 上连不同的 Host（例如隔离的测试 Host）各有各的身份。
                keyStore: KeychainDeviceKeyStore(service: "Amai Host Client", account: socketPath),
                enrollment: .localPairing(local)
            )
        }
        AmaiLog.logger("app").notice("host read path on (auth: \(auth.rawValue, privacy: .public))")
        return HostReadPath(client: HostClient(configuration: .init(socketPath: socketPath), authenticator: authenticator))
    }
}
