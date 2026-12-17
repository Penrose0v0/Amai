@testable import AmaiMCP
import AmaiCore
import AmaiHostClient
import Foundation
import Testing

/// amai-mcp 在开关 hostReadPath 打开时换成 Host 的薄转发；关闭时与以前完全相同（进程内）。
@Suite struct HostForwardingTests {
    static func defaults(_ values: [String: Any] = [:]) -> UserDefaults {
        let suite = "amai-mcp-forwarding-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        for (key, value) in values { defaults.set(value, forKey: key) }
        return defaults
    }

    static func plan(
        _ arguments: [String], environment: [String: String] = [:], defaults: UserDefaults = defaults(),
        files: Set<String> = [], executables: Set<String> = [], instance: AmaiInstance = .official
    ) -> HostForwarding.Plan {
        HostForwarding.plan(
            arguments: ["/opt/amai/amai-mcp"] + arguments, environment: environment, defaults: defaults, executablePath: "/opt/amai/amai-mcp",
            instance: instance, isExecutable: { executables.contains($0) }, fileExists: { files.contains($0) }
        )
    }

    /// 开发变体（Amai Dev.app 里的 amai-mcp）：令牌、socket、锁与日志都在 Amai-Dev 下；按需起的 Host 用开发变体的钥匙串前缀。
    @Test func theDevInstanceForwardsToItsOwnHost() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let layout = ManagedHostLayout(supportRoot: support.appendingPathComponent("Amai-Dev", isDirectory: true), instance: .dev)
        let store = layout.dataDirectory.path
        #expect(store == support.appendingPathComponent("Amai-Dev/store").path)
        let token = store + "/mcp-tokens/claude.token"
        let plan = Self.plan(
            ["--client", "claude"], environment: ["AMAI_HOST_READ_PATH": "1"], files: [token], executables: ["/opt/amai/amai-host"], instance: .dev
        )
        #expect(plan == .forward(
            executable: "/opt/amai/amai-host", arguments: [
                "/opt/amai/amai-host", "mcp", "--token-file", token, "--start-host", "--host-socket", layout.hostSocketPath,
                "--host-config", layout.hostConfigFile.path, "--swift-root", layout.supportRoot.path,
                "--app-lock", layout.supervisorLockFile.path,
                "--host-log", layout.logDirectory.appendingPathComponent("host-on-demand.log").path,
            ],
            environment: ["AMAI_HOST_DATA_DIR": store, "AMAI_HOST_KEYRING_PREFIX": "com.amai.host.dev"]
        ))
        // 正式安装的令牌文件不会被开发变体当作自己的。
        let officialToken = support.appendingPathComponent("Amai/store/mcp-tokens/claude.token").path
        guard case .failure = Self.plan(
            ["--client", "claude"], environment: ["AMAI_HOST_READ_PATH": "1"], files: [officialToken], executables: ["/opt/amai/amai-host"], instance: .dev
        ) else {
            Issue.record("the dev instance picked up the official instance's token")
            return
        }
    }

    @Test func switchOffKeepsTheInProcessServer() {
        #expect(Self.plan(["--client", "claude"]) == .inProcess)
        #expect(Self.plan(["--client", "claude"], environment: ["AMAI_HOST_READ_PATH": "0"], defaults: Self.defaults(["hostReadPath": true])) == .inProcess)
        // 开关打开但显式要求进程内（诊断用）。
        #expect(Self.plan(["--in-process"], environment: ["AMAI_HOST_READ_PATH": "1"]) == .inProcess)
    }

    @Test func switchOnForwardsWithTheClientsOwnToken() {
        let environment = ["AMAI_HOST_READ_PATH": "1", "AMAI_HOST_DATA_DIR": "/data/host"]
        let token = "/data/host/mcp-tokens/claude.token"
        // amai-host 与 amai-mcp 在同一目录。
        #expect(Self.plan(["--client", "claude"], environment: environment, files: [token], executables: ["/opt/amai/amai-host"]) == .forward(
            executable: "/opt/amai/amai-host", arguments: ["/opt/amai/amai-host", "mcp", "--token-file", token],
            environment: ["AMAI_HOST_DATA_DIR": "/data/host"]
        ))
        // App 的偏好也能打开开关；显式的令牌文件与 amai-host 位置优先。
        let explicit = Self.plan(
            ["--client", "claude", "--token-file", "/tmp/t.token", "--host-binary", "/usr/local/bin/amai-host"],
            defaults: Self.defaults(["hostReadPath": true, "hostDataDirectory": "/data/other"]),
            files: ["/tmp/t.token"], executables: ["/usr/local/bin/amai-host"]
        )
        #expect(explicit == .forward(
            executable: "/usr/local/bin/amai-host", arguments: ["/usr/local/bin/amai-host", "mcp", "--token-file", "/tmp/t.token"],
            environment: ["AMAI_HOST_DATA_DIR": "/data/other"]
        ))
        // 客户端名的清理与进程内相同（它决定令牌文件名）。
        #expect(HostForwarding.clientName("claude desktop/../x") == "claudedesktop..x")
        #expect(HostForwarding.clientName(nil) == "default")
    }

    /// 一体形态（没有显式给出 Host 的位置）：令牌在 App 管理的 Host 的数据目录（<Application Support>/Amai/store）里，
    /// amai-host 只用包里与 amai-mcp 同目录的那一份，不去 PATH 里找另一个版本。
    @Test func managedHostUsesTheBundledBinaryAndTheStoreDirectory() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let layout = ManagedHostLayout(supportRoot: support.appendingPathComponent("Amai", isDirectory: true))
        let store = layout.dataDirectory.path
        let token = store + "/mcp-tokens/claude.token"
        let environment = ["AMAI_HOST_READ_PATH": "1", "PATH": "/usr/local/bin"]
        // App 不在时按需起 Host：带上 socket、启动配置、Swift 根目录与日志的位置。
        #expect(Self.plan(["--client", "claude"], environment: environment, files: [token], executables: ["/opt/amai/amai-host"]) == .forward(
            executable: "/opt/amai/amai-host", arguments: [
                "/opt/amai/amai-host", "mcp", "--token-file", token, "--start-host", "--host-socket", layout.hostSocketPath,
                "--host-config", layout.hostConfigFile.path, "--swift-root", layout.supportRoot.path,
                "--app-lock", layout.supervisorLockFile.path,
                "--host-log", layout.logDirectory.appendingPathComponent("host-on-demand.log").path,
            ],
            environment: ["AMAI_HOST_DATA_DIR": store]
        ))
        guard case .failure = Self.plan(["--client", "claude"], environment: environment, files: [token], executables: ["/usr/local/bin/amai-host"]) else {
            Issue.record("a managed host must not fall back to an amai-host on PATH")
            return
        }
    }

    @Test func switchOnWithoutTokenOrHostFailsInsteadOfFallingBack() {
        let environment = ["AMAI_HOST_READ_PATH": "1", "AMAI_HOST_DATA_DIR": "/data/host"]
        guard case .failure(let message) = Self.plan(["--client", "claude"], environment: environment, executables: ["/opt/amai/amai-host"]) else {
            Issue.record("expected a failure without a token")
            return
        }
        #expect(message.contains("mcp-token issue --client claude"))
        guard case .failure = Self.plan(["--client", "claude"], environment: environment, files: ["/data/host/mcp-tokens/claude.token"]) else {
            Issue.record("expected a failure without amai-host")
            return
        }
    }
}
