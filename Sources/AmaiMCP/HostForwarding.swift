import AmaiCore
import AmaiHostClient
import Foundation

/// amai-mcp 换成 Host 的薄转发（docs/host-client-architecture.md §8.3 阶段 4）。
///
/// 开关 `hostReadPath` 打开时（与 App 读同一套设置，`HostConnectionSettings`），amai-mcp 不再自己打开主数据库，而是把进程换成
/// `amai-host mcp`：它把 stdin 上的每条 MCP 帧转发到运行中的 Host 的对外 MCP（Streamable HTTP，经 Unix socket），回复写回 stdout。
/// 外部客户端里配置的命令（`amai-mcp --client <名称>`）不用改；同一个 stdio 子进程上的 `server/discover` 与重复的 `initialize`
///（OpenAI Secure MCP Tunnel，eval/experiments/E22-mcp-tunnel-compat）由 Host 的无状态 MCP 处理。
///
/// 客户端的权限隔离不变：Host 上每个客户端一个令牌（`amai-host mcp-token issue --client <名称>`），令牌决定访问主体
/// `external:mcp:<名称>`（与 `--client` 的主体同名），只读。amai-mcp 自己不签发令牌，只按约定的位置找到这个客户端的令牌文件：
///
/// 1. `--token-file <路径>`；
/// 2. 环境变量 `AMAI_MCP_TOKEN_FILE`；
/// 3. `<Host 的数据目录>/mcp-tokens/<客户端名>.token`（`amai-host mcp-token issue --client <名称> --out` 写到这里）。
///
/// 找不到令牌时不退回进程内的实现（那样会绕过 Host 的令牌），以退出码 2 结束并在 stderr 说明怎么签发。
/// `amai-host` 的位置：`--host-binary`、环境变量 `AMAI_HOST_BIN`、包里与 amai-mcp 同一目录的那一份（解析符号链接）；
/// Host 由别人启动（`hostLaunch` 为 `external`）时最后再找 `PATH`。
///
/// 一体形态（`managed`）下带 `--start-host`：App 没有运行时由转发进程按需起一个只读的 Host（`serve --memory-generation=off
/// --exit-when-idle`，缺省空闲 10 分钟；`AMAI_MCP_HOST_IDLE` 可改），v0.3 里"App 退出后 MCP 仍可用"因此不退化。
///
/// 开关关闭时（或带 `--in-process`）行为与以前完全相同。
public enum HostForwarding {
    public enum Plan: Equatable {
        /// 开关关闭：进程内的 amai-mcp。
        case inProcess
        /// 把进程换成 `executable arguments`，环境里加上 `environment`。
        case forward(executable: String, arguments: [String], environment: [String: String])
        /// 开关打开但没法转发：说明原因（写 stderr），不退回进程内的实现。
        case failure(String)
    }

    /// App 的偏好域：amai-mcp 由外部 Agent 启动、不在 App 的进程里，按这个域读开关。
    public static var appDefaultsDomain: String { HostConnectionSettings.appDefaultsDomain }

    /// - Parameters:
    ///   - arguments: amai-mcp 的命令行（含程序名）。
    ///   - executablePath: amai-mcp 自己的路径（找同目录的 amai-host）。
    ///   - isExecutable: 测试注入。
    public static func plan(
        arguments: [String], environment: [String: String], defaults: UserDefaults, executablePath: String,
        instance: AmaiInstance = .current,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Plan {
        func argument(_ name: String) -> String? {
            guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        guard !arguments.contains("--in-process"), HostConnectionSettings.isEnabled(defaults: defaults, environment: environment) else {
            return .inProcess
        }
        let host = HostConnectionSettings.locate(defaults: defaults, environment: environment, instance: instance)
        let client = clientName(argument("--client"))

        let tokenFile: String
        if let given = argument("--token-file") ?? environment["AMAI_MCP_TOKEN_FILE"].flatMap({ $0.isEmpty ? nil : $0 }) {
            tokenFile = (given as NSString).expandingTildeInPath
        } else {
            tokenFile = host.dataDirectory.appendingPathComponent("mcp-tokens", isDirectory: true).appendingPathComponent("\(client).token").path
        }
        guard fileExists(tokenFile) else {
            return .failure("""
                Amai now serves MCP from the Amai Host, which needs a token for each client. No token for "\(client)" at \(tokenFile). \
                Issue one with: amai-host mcp-token issue --client \(client) --out "\(tokenFile)"
                """)
        }

        var candidates: [String] = []
        if let given = argument("--host-binary") ?? environment["AMAI_HOST_BIN"].flatMap({ $0.isEmpty ? nil : $0 }) {
            candidates.append((given as NSString).expandingTildeInPath)
        } else {
            // 包里的 amai-host（与 amai-mcp 同在 Amai.app/Contents/MacOS）：与 App 同一个版本。amai-mcp 经符号链接启动时先解析链接。
            candidates.append(bundledHost(executablePath: executablePath))
            // App 监管的 Host（一体形态）只用包里的那一份：PATH 里另一个版本的 amai-host 可能说不同的协议。
            if host.launch == .external {
                candidates += (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/amai-host" }
            }
        }
        guard let binary = candidates.first(where: isExecutable) else {
            return .failure("Amai now serves MCP from the Amai Host, but the amai-host program was not found (set AMAI_HOST_BIN or pass --host-binary).")
        }
        // `amai-host mcp` 从数据目录里的运行信息找到 Host 的对外 MCP 端点；令牌经文件传，不出现在进程列表里。
        var forwarded = [binary, "mcp", "--token-file", tokenFile]
        if host.launch == .managed, let layout = host.managedLayout {
            // 一体形态：App 没有运行（Host 不在）时转发进程自己把 Host 起来——只读、不运行记忆生成、空闲后自行退出；
            // 数据目录的锁保证同一时刻只有一个 Host，App 启动时让它退出、再起自己的（docs/host-client-architecture.md §8.8）。
            forwarded += [
                "--start-host", "--host-socket", layout.hostSocketPath, "--host-config", layout.hostConfigFile.path,
                "--swift-root", layout.supportRoot.path, "--app-lock", layout.supervisorLockFile.path,
                "--host-log", layout.logDirectory.appendingPathComponent("host-on-demand.log").path,
            ]
            if let idle = environment["AMAI_MCP_HOST_IDLE"], !idle.isEmpty {
                forwarded += ["--idle-exit", idle]
            }
        }
        var forwardedEnvironment = ["AMAI_HOST_DATA_DIR": host.dataDirectory.path]
        // 开发变体：按需起的 Host（继承这个环境）用开发变体自己的钥匙串前缀，不碰正式安装的 Host 凭据。正式变体不加，与以前完全相同。
        if !instance.isOfficial {
            forwardedEnvironment["AMAI_HOST_KEYRING_PREFIX"] = instance.hostKeyringPrefix
        }
        return .forward(executable: binary, arguments: forwarded, environment: forwardedEnvironment)
    }

    /// 包里的 amai-host：与（解析过符号链接的）amai-mcp 在同一个目录。
    public static func bundledHost(executablePath: String) -> String {
        URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("amai-host").path
    }

    /// 与 amai-mcp 进程内的写法相同：只留字母、数字与 `-_.`，最长 64，空时为 default。
    public static func clientName(_ raw: String?) -> String {
        let cleaned = raw.map { String($0.filter { $0.isLetter || $0.isNumber || "-_.".contains($0) }.prefix(64)) } ?? ""
        return cleaned.isEmpty ? "default" : cleaned
    }

    /// 按计划把当前进程换成 `amai-host mcp`。只在失败时返回（返回错误说明）。stdin / stdout / stderr 原样交给新进程。
    public static func exec(executable: String, arguments: [String], environment: [String: String]) -> String {
        for (key, value) in environment { setenv(key, value, 1) }
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        execv(executable, &argv)
        return "cannot start \(executable): \(String(cString: strerror(errno)))"
    }
}
