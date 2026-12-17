import AmaiCore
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
/// | 谁启动 Host | `hostLaunch`：`managed` 或 `external` | `AMAI_HOST_LAUNCH` |
///
/// 阶段 5（一体形态）起缺省是 `managed`：App 从自己的包里启动并监管 `amai-host` 与 `amai-inference`（`HostSupervisor`），
/// Host 原地接管 Swift 应用的 `store/`，位置由 `ManagedHostLayout` 推导（App 与 amai-mcp 相同）。
/// 显式给出了数据目录或 socket（开发与测试连接一个手工启动的 Host）时缺省是 `external`：App 不启动任何进程，
/// 数据目录与 socket 的默认值与 `amai-host serve` 相同（`~/Library/Application Support/Amai-Host` 与其中的 `host.sock`）。
public struct HostConnectionSettings: Equatable, Sendable {
    public enum Launch: String, Equatable, Sendable {
        /// App 启动并监管同机的 Host（一体形态）。
        case managed
        /// Host 由别人启动（开发、测试、独立部署）；App 只连接。
        case external
    }

    public enum Auth: String, Equatable, Sendable {
        case device
        case local
    }

    public var socketPath: String
    public var dataDirectory: URL
    public var auth: Auth
    public var launch: Launch
    /// `managed` 时的完整布局（推理服务、运行文件、日志）；`external` 时为 nil。
    public var managedLayout: ManagedHostLayout?

    public init(socketPath: String, dataDirectory: URL, auth: Auth, launch: Launch = .external, managedLayout: ManagedHostLayout? = nil) {
        self.socketPath = socketPath
        self.dataDirectory = dataDirectory
        self.auth = auth
        self.launch = launch
        self.managedLayout = managedLayout
    }

    /// App 的偏好域（按实例：正式安装 `com.amai.app`，开发变体 `com.amai.app.dev`）。amai-mcp 由外部 Agent 启动、
    /// 不在 App 的进程里，按这个域读 App 的设置。
    public static var appDefaultsDomain: String { AmaiInstance.current.defaultsDomain }

    /// 开关关闭时为 nil。
    public static func load(defaults: UserDefaults, environment: [String: String], instance: AmaiInstance = .current) -> HostConnectionSettings? {
        guard isEnabled(defaults: defaults, environment: environment) else { return nil }
        return locate(defaults: defaults, environment: environment, instance: instance)
    }

    public static func isEnabled(defaults: UserDefaults, environment: [String: String]) -> Bool {
        if let flag = environment["AMAI_HOST_READ_PATH"], !flag.isEmpty {
            return ["1", "true", "yes", "on"].contains(flag.lowercased())
        }
        return defaults.bool(forKey: "hostReadPath")
    }

    /// Host 的位置（不看开关）。数据根目录、外部 Host 的缺省目录与 socket 的 /tmp 退路按实例推导（`AmaiInstance`）。
    public static func locate(defaults: UserDefaults, environment: [String: String], instance: AmaiInstance = .current) -> HostConnectionSettings {
        func value(_ key: String, _ variable: String) -> String? {
            if let set = environment[variable], !set.isEmpty { return set }
            return defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let explicitDirectory = value("hostDataDirectory", "AMAI_HOST_DATA_DIR")
        let explicitSocket = value("hostSocket", "AMAI_HOST_SOCKET")
        let auth = value("hostAuth", "AMAI_HOST_AUTH").flatMap(Auth.init(rawValue:)) ?? .device
        let launch = value("hostLaunch", "AMAI_HOST_LAUNCH").flatMap(Launch.init(rawValue:))
            ?? (explicitDirectory == nil && explicitSocket == nil ? .managed : .external)
        if launch == .managed {
            // `AMAI_SUPPORT_DIR`：App 数据根目录的显式位置（隔离的验证实例与端到端测试用；正式运行不设）。
            let root = environment["AMAI_SUPPORT_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
                ?? instance.supportRoot(in: support)
            let layout = ManagedHostLayout(supportRoot: root, instance: instance)
            return HostConnectionSettings(
                socketPath: layout.hostSocketPath, dataDirectory: layout.dataDirectory, auth: auth, launch: .managed, managedLayout: layout
            )
        }
        let dataDirectory = explicitDirectory.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? support.appendingPathComponent(instance.externalHostDirectoryName, isDirectory: true)
        let socket = explicitSocket.map { ($0 as NSString).expandingTildeInPath }
            ?? dataDirectory.appendingPathComponent("host.sock").path
        return HostConnectionSettings(socketPath: socket, dataDirectory: dataDirectory, auth: auth, launch: .external)
    }
}
