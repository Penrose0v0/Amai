import enum AmaiCore.AmaiLog
import struct AmaiCore.AmaiInstance
import AmaiHostClient
import AmaiHostReadPath
import Foundation

/// 阶段 4 的开关 `hostReadPath`（docs/host-client-architecture.md §8.7）：打开时主窗口、隐私设置页、助手面板、记忆模型与记忆生成的设置
/// 经协议读写一个同机的 Go Host（本机的记忆生成不运行），采集经发件箱提交给 Host（阶段 5，本机主数据库不再写入感知数据），
/// 关掉就回到进程内的实现。默认关闭。
///
/// 开发者设置，不进配置文件（配置文件的格式不因阶段 4 改变）。来源与默认值见 `HostConnectionSettings`（amai-mcp 读同一套）。
/// `device`：设备密钥存在钥匙串里，第一次连接时用本地令牌向 Host 申请配对码完成本机配对，之后挑战登录、令牌到期前续期；
/// `local`：直接用本地令牌（与 amai-bench 的 Host 驱动相同）。
struct HostReadPathSetting: Equatable {
    var connection: HostConnectionSettings

    var socketPath: String { connection.socketPath }
    var dataDirectory: URL { connection.dataDirectory }
    var auth: HostConnectionSettings.Auth { connection.auth }

    /// 开关关闭时为 nil。
    static func load(defaults: UserDefaults = .standard, environment: [String: String] = ProcessInfo.processInfo.environment) -> HostReadPathSetting? {
        HostConnectionSettings.load(defaults: defaults, environment: environment).map(HostReadPathSetting.init(connection:))
    }

    /// 按设置建出协议客户端。不连接：第一次调用时才连（Host 没有运行时界面显示错误，不影响启动）。
    func makeReadPath() -> HostReadPath {
        let local = LocalTokenAuthenticator(dataDirectory: dataDirectory)
        let authenticator: any HostAuthenticator = switch auth {
        case .local: local
        case .device:
            DeviceKeyAuthenticator(
                // 按 socket 区分：同一台 Mac 上连不同的 Host（例如隔离的测试 Host）各有各的身份。
                keyStore: KeychainDeviceKeyStore(service: AmaiInstance.current.hostDeviceKeyService, account: socketPath),
                enrollment: .localPairing(local),
                // 本机 Client 既是采集设备（上报要 sensor）又是界面（owner）。旧版只申请了 owner 的身份在登录前经本地令牌补齐。
                roles: DeviceKeyAuthenticator.localClientRoles
            )
        }
        AmaiLog.logger("app").notice("host read path on (auth: \(auth.rawValue, privacy: .public))")
        return HostReadPath(client: HostClient(configuration: .init(socketPath: socketPath), authenticator: authenticator))
    }
}
