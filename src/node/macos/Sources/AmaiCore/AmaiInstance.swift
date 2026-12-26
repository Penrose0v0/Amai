import Foundation

/// 这个进程属于哪一个 Amai 实例：正式安装（缺省）还是从仓库打包的开发变体（docs/switch-to-host.md「实例隔离」）。
///
/// 两个实例可以同时装在一台 Mac 上。凡是两者可能共用的名字与路径——包标识符与偏好域、数据根目录、记忆目录、钥匙串服务名、
/// Hub 的钥匙串前缀、socket 的 /tmp 退路、日志 subsystem——都从这里推导，**正式变体的每一项与以前的硬编码值逐项相同**
///（`AmaiInstanceTests` 逐项核对），日常数据因此原样可用。
///
/// 变体从哪里来（第一个给出合法值的为准）：
/// 1. 本进程所在的 App 包的 Info.plist 里的 `AmaiInstanceVariant`（`scripts/bundle.sh` 写入；正式包没有这个键）。
///    包里的辅助程序（`amai-mcp`、`amai-hub`）在 `Contents/MacOS` 里，按自己的可执行文件路径（解析符号链接）找到同一份 Info.plist，
///    所以外部客户端直接启动的 `amai-mcp` 也属于它所在的包。
/// 2. 环境变量 `AMAI_INSTANCE`（`official` / `dev`）：App 启动子进程时传下去；不在任何包里的命令行工具与测试也可以用它。
/// 3. 都没有时是正式变体。
public struct AmaiInstance: Sendable, Equatable, CustomStringConvertible {
    public enum Variant: String, Sendable, CaseIterable {
        case official
        case dev
    }

    public let variant: Variant

    public init(variant: Variant) {
        self.variant = variant
    }

    public static let official = AmaiInstance(variant: .official)
    public static let dev = AmaiInstance(variant: .dev)

    /// Info.plist 里的变体键。
    public static let infoPlistKey = "AmaiInstanceVariant"
    /// 环境变量。
    public static let environmentKey = "AMAI_INSTANCE"

    public var isOfficial: Bool { variant == .official }
    public var isDev: Bool { variant == .dev }
    public var description: String { variant.rawValue }

    // MARK: 身份

    /// 包标识符。UserDefaults 的偏好域、TCC 授权都按它归属。
    public var bundleIdentifier: String {
        switch variant {
        case .official: "com.amai.app"
        case .dev: "com.amai.app.dev"
        }
    }

    /// 偏好域。不在 App 进程里的 `amai-mcp` 按它读 App 的设置。
    public var defaultsDomain: String { bundleIdentifier }

    /// 界面上的名字（包的 CFBundleName / CFBundleDisplayName）。
    public var displayName: String {
        switch variant {
        case .official: "Amai"
        case .dev: "Amai Dev"
        }
    }

    // MARK: 数据

    /// `~/Library/Application Support/` 下数据根目录的名字。
    public var supportDirectoryName: String {
        switch variant {
        case .official: "Amai"
        case .dev: "Amai-Dev"
        }
    }

    /// 数据根目录：`<Application Support>/<supportDirectoryName>`。
    public func supportRoot(in applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent(supportDirectoryName, isDirectory: true)
    }

    /// `hubLaunch` 为 `external`、又没有显式给出数据目录时 Hub 数据目录的缺省（与 `amai-hub serve` 的缺省同名）。
    public var externalHubDirectoryName: String {
        switch variant {
        case .official: "Amai-Host"
        case .dev: "Amai-Dev-Host"
        }
    }

    /// 配置文件里没有写记忆目录时的缺省（`config.json` 的 `memory.root`，支持 `~`）。Markdown 导出也写在这里。
    public var defaultMemoryRootPath: String {
        switch variant {
        case .official: "~/.amai/memory"
        case .dev: "~/.amai-dev/memory"
        }
    }

    // MARK: 钥匙串

    /// App 的钥匙串条目的服务名前缀（`<前缀>.anthropic` 等，`KeychainStore`）。
    public var keychainServicePrefix: String { bundleIdentifier }

    /// Go Hub 的钥匙串服务名前缀（`amai-hub serve` 的 `keyring_prefix`，缺省 `com.amai.host`）。
    public var hubKeyringPrefix: String {
        switch variant {
        case .official: "com.amai.host"
        case .dev: "com.amai.host.dev"
        }
    }

    /// App 连同机 Hub 用的设备密钥的钥匙串服务名（账户是 socket 路径）。
    public var hubDeviceKeyService: String {
        switch variant {
        case .official: "Amai Host Client"
        case .dev: "Amai Dev Host Client"
        }
    }

    // MARK: 进程间

    /// 允许其他设备连接时，Hub 监听的端口。正式版的与输入地址时省略的端口相同（`RemotePairing.defaultPort`）；
    /// 开发变体另用一个，两个实例可以同时打开。
    public var hubNetworkPort: UInt16 {
        switch variant {
        case .official: 47800
        case .dev: 47810
        }
    }

    /// socket 路径放不进 `sun_path` 时 `/tmp` 下退路目录名的前缀：`/tmp/<前缀>-<uid>-<哈希>/`。
    public var socketFallbackPrefix: String {
        switch variant {
        case .official: "amai"
        case .dev: "amai-dev"
        }
    }

    /// 统一日志的 subsystem。
    public var logSubsystem: String { bundleIdentifier }

    // MARK: 解析

    /// 按上面说明的顺序决定变体。`infoDictionaries` 依次查看，第一个带合法变体键的为准。
    public static func resolve(infoDictionaries: [[String: Any]?], environment: [String: String]) -> AmaiInstance {
        for info in infoDictionaries {
            if let raw = info?[infoPlistKey] as? String, let variant = Variant(rawValue: raw) {
                return AmaiInstance(variant: variant)
            }
        }
        if let raw = environment[environmentKey], let variant = Variant(rawValue: raw.lowercased()) {
            return AmaiInstance(variant: variant)
        }
        return .official
    }

    /// 可执行文件（解析符号链接后）在 `X.app/Contents/MacOS/` 里时，返回 `X.app/Contents/Info.plist` 的内容。
    public static func enclosingBundleInfo(executablePath: String) -> [String: Any]? {
        let executable = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents" else { return nil }
        let plist = contents.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plist) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// 本进程的实例。启动时决定一次。
    public static let current: AmaiInstance = {
        let executable = Bundle.main.executablePath ?? CommandLine.arguments.first ?? ""
        return resolve(
            infoDictionaries: [Bundle.main.infoDictionary, enclosingBundleInfo(executablePath: executable)],
            environment: ProcessInfo.processInfo.environment
        )
    }()
}
