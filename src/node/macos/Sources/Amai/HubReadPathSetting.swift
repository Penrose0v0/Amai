import enum AmaiCore.AmaiLog
import struct AmaiCore.AmaiInstance
import AmaiHubClient
import AmaiHubReadPath
import Foundation

/// App 与 Hub 的连接（docs/host-client-architecture.md §8.7）：主窗口、隐私设置页、助手面板、记忆模型与记忆生成的设置
/// 经协议读写同机的 Hub，采集经发件箱提交给 Hub。App 不打开主数据库，也没有进程内的实现可以退回。
///
/// 开发者设置，不进配置文件。来源与默认值见 `HubConnectionSettings`（amai-mcp 读同一套）。
/// `device`：设备密钥存在钥匙串里，第一次连接时用本地令牌向 Hub 申请配对码完成本机配对，之后挑战登录、令牌到期前续期；
/// `local`：直接用本地令牌（与 amai-bench 的 Hub 驱动相同）。
/// Hub 在另一台机器上时（`remote`）经 TLS 连接，身份是配对时存进钥匙串的那一个；没有本地令牌，被吊销之后只能重新配对。
struct HubReadPathSetting: Equatable {
    var connection: HubConnectionSettings

    var socketPath: String { connection.socketPath }
    var dataDirectory: URL { connection.dataDirectory }
    var auth: HubConnectionSettings.Auth { connection.auth }
    /// 在另一台机器上的 Hub（配对过、正在用）。
    var remote: RemoteHub? { connection.remote }

    static func load(defaults: UserDefaults = .standard, environment: [String: String] = ProcessInfo.processInfo.environment) -> HubReadPathSetting {
        HubReadPathSetting(connection: HubConnectionSettings.locate(defaults: defaults, environment: environment))
    }

    /// 按设置建出协议客户端。不连接：第一次调用时才连（Hub 没有运行时界面显示错误，不影响启动）。
    func makeReadPath() -> HubReadPath {
        if let remote {
            AmaiLog.logger("app").notice("hub connection (remote)")
            let authenticator = DeviceKeyAuthenticator(
                keyStore: DevicesModel.keyStore(remote.address), enrollment: .none, roles: DeviceKeyAuthenticator.localClientRoles
            )
            return HubReadPath(client: HubClient(configuration: .init(endpoint: .remote(remote.address)), authenticator: authenticator))
        }
        let local = LocalTokenAuthenticator(dataDirectory: dataDirectory)
        let authenticator: any HubAuthenticator = switch auth {
        case .local: local
        case .device:
            DeviceKeyAuthenticator(
                // 按 socket 区分：同一台 Mac 上连不同的 Hub（例如隔离的测试 Hub）各有各的身份。
                keyStore: KeychainDeviceKeyStore(service: AmaiInstance.current.hubDeviceKeyService, account: socketPath),
                enrollment: .localPairing(local),
                // 本机 Node 既是采集设备（上报要 sensor）又是界面（owner）。旧版只申请了 owner 的身份在登录前经本地令牌补齐。
                roles: DeviceKeyAuthenticator.localClientRoles
            )
        }
        AmaiLog.logger("app").notice("hub connection (auth: \(auth.rawValue, privacy: .public))")
        return HubReadPath(client: HubClient(configuration: .init(socketPath: socketPath), authenticator: authenticator))
    }
}
