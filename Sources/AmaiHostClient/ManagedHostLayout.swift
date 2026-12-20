import AmaiCore
import CryptoKit
import Darwin
import Foundation

/// 一体形态（docs/host-client-architecture.md §5.10）下由 App 启动与监管的 Hub 的位置。App 与 amai-mcp 用同一套推导。
///
/// - Host 的数据目录就是 Swift 应用原来的 `store/`（主数据库与图像都在原处，§8.4"不变的东西"），Host 原地接管。
/// - Unix socket 的路径受 `sun_path` 的 104 字节限制（含结尾的 0，最多 103 字节）。缺省放在数据目录里
///   （`store/host.sock`，Host 的对外 MCP 是同目录的 `host-mcp.sock`）；
///   主目录很长、放不下时改放 `/tmp/amai-<uid>-<数据目录的哈希>/`（开发变体是 `/tmp/amai-dev-…`；只有当前用户可进，启动前检查属主与权限）。
/// - 运行用的文件（Host 的启动配置）在 `<Swift 根目录>/host-run/`，日志在 `<Swift 根目录>/logs/`。
/// - 内置的推理服务（`amai-inference`）已经移除：它留下的 socket 与令牌文件只用来清理（`legacyInference…`）。
public struct ManagedHostLayout: Equatable, Sendable {
    /// Swift 应用的数据根目录（`~/Library/Application Support/Amai`）。
    public let supportRoot: URL
    /// Host 的数据目录：`<根目录>/store`。
    public let dataDirectory: URL
    /// 放 socket 的目录（数据目录，或 `/tmp` 下的短路径）。
    public let socketDirectory: URL
    public let hostSocketPath: String
    /// Host 的对外 MCP 的 socket（Host 的缺省：`<host socket 去掉扩展名>-mcp.sock`）。
    public let mcpSocketPath: String
    /// 上一版本的推理服务的 socket（只用来清理）。
    public let legacyInferenceSocketPath: String
    /// 运行用的文件：Host 的启动配置。
    public let runDirectory: URL
    /// 上一版本的推理服务的令牌（只用来清理）。
    public let legacyInferenceTokenFile: URL
    public let hostConfigFile: URL
    public let logDirectory: URL
    /// App 的监管者在运行期间持有它的 flock（进程死亡时内核释放）。`amai-host mcp --start-host` 见到它被持有时
    /// 不起按需的 Host，只等 App 的 Host。
    public let supervisorLockFile: URL

    /// sun_path 是 104 字节，含结尾的 0。
    public static let socketPathLimit = 103

    public init(supportRoot: URL, uid: uid_t = getuid(), instance: AmaiInstance = .current) {
        let root = supportRoot.standardizedFileURL
        self.supportRoot = root
        dataDirectory = root.appendingPathComponent("store", isDirectory: true)
        runDirectory = root.appendingPathComponent("host-run", isDirectory: true)
        logDirectory = root.appendingPathComponent("logs", isDirectory: true)
        legacyInferenceTokenFile = runDirectory.appendingPathComponent("inference.token")
        hostConfigFile = runDirectory.appendingPathComponent("host.toml")
        supervisorLockFile = runDirectory.appendingPathComponent("supervisor.lock")
        let preferred = dataDirectory
        if Self.fits(preferred) {
            socketDirectory = preferred
        } else {
            let digest = SHA256.hash(data: Data(dataDirectory.path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
            socketDirectory = URL(fileURLWithPath: "/tmp/\(instance.socketFallbackPrefix)-\(uid)-\(digest)", isDirectory: true)
        }
        hostSocketPath = socketDirectory.appendingPathComponent("host.sock").path
        mcpSocketPath = socketDirectory.appendingPathComponent("host-mcp.sock").path
        legacyInferenceSocketPath = socketDirectory.appendingPathComponent("inference.sock").path
    }

    /// 三个 socket 放进 dir 是否都不超过限制。`inference.sock` 已经不用，仍按它算：socket 目录的位置与上一版本相同。
    static func fits(_ dir: URL) -> Bool {
        ["host.sock", "host-mcp.sock", "inference.sock"].allSatisfy {
            dir.appendingPathComponent($0).path.utf8.count <= socketPathLimit
        }
    }

    /// socket 目录在 /tmp 下时，确认它是当前用户自己的、只有自己可进的真目录（不是别人预先放好的链接）。不存在时建出来。
    public func prepareSocketDirectory() throws {
        guard socketDirectory.path.hasPrefix("/tmp/") else { return }
        let path = socketDirectory.path
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw POSIXError(.EPERM) }
        if info.st_mode & 0o077 != 0 { chmod(path, 0o700) }
    }
}

/// 握手（`SessionService.Hello`）的结论：Host 的版本与协议版本是否与这个 Client 兼容（docs §6.5）。
public struct HostHandshake: Equatable, Sendable {
    public var hostVersion: String
    public var protocolVersion: Int
    public var minClientProtocolVersion: Int

    /// 这个 Client 能接受的最低 Host 协议版本。
    public static let minHostProtocolVersion = 1

    public init(hostVersion: String, protocolVersion: Int, minClientProtocolVersion: Int) {
        self.hostVersion = hostVersion
        self.protocolVersion = protocolVersion
        self.minClientProtocolVersion = minClientProtocolVersion
    }

    /// clientProtocol 是这个 Client 说的协议版本（`HostClient.Configuration.protocolVersion`）。
    public func isCompatible(clientProtocol: Int) -> Bool {
        protocolVersion >= Self.minHostProtocolVersion && clientProtocol >= minClientProtocolVersion
    }
}
