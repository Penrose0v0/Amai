import AmaiCore
import Foundation

/// 同机 Hub 的位置（docs/host-client-architecture.md §8.7）。App 只在 Hub 模式下运行（原来的开关 `hostReadPath` 已经删除，
/// 偏好里残留的这个键不再读取）。App 与 amai-mcp 读同一套来源，环境变量优先：
///
/// | 用途 | UserDefaults 键（App 的偏好；也可以作为启动参数 `-hostSocket <路径>`；键名是改名之前的，持久化的名字不改） | 环境变量 |
/// |---|---|---|
/// | Hub 的数据目录（本地令牌、运行信息在这里） | `hostDataDirectory` | `AMAI_HUB_DATA_DIR` |
/// | Hub 的 Unix socket | `hostSocket` | `AMAI_HUB_SOCKET` |
/// | 设备身份 | `hostAuth`：`device`（默认）或 `local` | `AMAI_HUB_AUTH` |
/// | 谁启动 Hub | `hostLaunch`：`managed`、`external` 或 `remote` | `AMAI_HUB_LAUNCH` |
/// | 配对过的远程 Hub（`remote`） | `hostRemoteAddress`、`hostRemoteFingerprint`、`hostRemoteDevice`、`hostRemoteName` | — |
///
/// 缺省是 `managed`（一体形态）：App 从自己的包里启动并监管 `amai-hub`（`HubSupervisor`），
/// Hub 原地接管 Swift 应用的 `store/`，位置由 `ManagedHubLayout` 推导（App 与 amai-mcp 相同）。
/// 显式给出了数据目录或 socket（开发与测试连接一个手工启动的 Hub）时缺省是 `external`：App 不启动任何进程，
/// 数据目录与 socket 的默认值与 `amai-hub serve` 相同（`~/Library/Application Support/Amai-Host` 与其中的 `host.sock`）。
///
/// `remote`：连接另一台机器上的 Hub（配对之后由 App 写入，`RemoteHub`）。这台 Mac 上不启动 Hub，本机 Hub 的数据留在原处不动。
public struct HubConnectionSettings: Equatable, Sendable {
    public enum Launch: String, Equatable, Sendable {
        /// App 启动并监管同机的 Hub（一体形态）。
        case managed
        /// Hub 由别人启动（开发、测试、独立部署）；App 只连接。
        case external
        /// Hub 在另一台机器上，经 TLS 连接（配对过，`remote` 给出地址与身份）。
        case remote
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
    public var managedLayout: ManagedHubLayout?
    /// `remote` 时的 Hub；这时 `dataDirectory` 是它在这台设备上的目录（外部 MCP 客户端的令牌），`socketPath` 为空。
    public var remote: RemoteHub?

    public init(
        socketPath: String, dataDirectory: URL, auth: Auth, launch: Launch = .external, managedLayout: ManagedHubLayout? = nil, remote: RemoteHub? = nil
    ) {
        self.socketPath = socketPath
        self.dataDirectory = dataDirectory
        self.auth = auth
        self.launch = launch
        self.managedLayout = managedLayout
        self.remote = remote
    }

    /// App 的偏好域（按实例：正式安装 `com.amai.app`，开发变体 `com.amai.app.dev`）。amai-mcp 由外部 Agent 启动、
    /// 不在 App 的进程里，按这个域读 App 的设置。
    public static var appDefaultsDomain: String { AmaiInstance.current.defaultsDomain }

    /// Hub 的位置。数据根目录、外部 Hub 的缺省目录与 socket 的 /tmp 退路按实例推导（`AmaiInstance`）。
    public static func locate(defaults: UserDefaults, environment: [String: String], instance: AmaiInstance = .current) -> HubConnectionSettings {
        // 外部客户端（amai-mcp）的配置里可能还写着改名之前的变量名（`AMAI_HOST_…`），照样接受。
        func value(_ key: String, _ variable: String) -> String? {
            for name in [variable, variable.replacingOccurrences(of: "AMAI_HUB_", with: "AMAI_HOST_")] {
                if let set = environment[name], !set.isEmpty { return set }
            }
            return defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let explicitDirectory = value("hostDataDirectory", "AMAI_HUB_DATA_DIR")
        let explicitSocket = value("hostSocket", "AMAI_HUB_SOCKET")
        let auth = value("hostAuth", "AMAI_HUB_AUTH").flatMap(Auth.init(rawValue:)) ?? .device
        let inferred: Launch = explicitDirectory == nil && explicitSocket == nil ? .managed : .external
        var launch = value("hostLaunch", "AMAI_HUB_LAUNCH").flatMap(Launch.init(rawValue:)) ?? inferred
        // `AMAI_SUPPORT_DIR`：App 数据根目录的显式位置（隔离的验证实例与端到端测试用；正式运行不设）。
        let root = environment["AMAI_SUPPORT_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? instance.supportRoot(in: support)
        if launch == .remote {
            if let remote = RemoteHub.known(in: defaults) {
                return HubConnectionSettings(
                    socketPath: "", dataDirectory: RemoteHub.directory(root: root, fingerprint: remote.address.fingerprint), auth: .device,
                    launch: .remote, remote: remote
                )
            }
            // 配对信息不完整：按没有选过处理。
            launch = inferred
        }
        if launch == .managed {
            let layout = ManagedHubLayout(supportRoot: root, instance: instance)
            return HubConnectionSettings(
                socketPath: layout.hubSocketPath, dataDirectory: layout.dataDirectory, auth: auth, launch: .managed, managedLayout: layout
            )
        }
        let dataDirectory = explicitDirectory.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? support.appendingPathComponent(instance.externalHubDirectoryName, isDirectory: true)
        let socket = explicitSocket.map { ($0 as NSString).expandingTildeInPath }
            ?? dataDirectory.appendingPathComponent("host.sock").path
        return HubConnectionSettings(socketPath: socket, dataDirectory: dataDirectory, auth: auth, launch: .external)
    }
}
