@testable import AmaiMCP
import AmaiCore
import AmaiHubClient
import Foundation
import Testing

/// amai-mcp 是 Hub 的薄转发：按客户端的令牌把进程换成 `amai-hub mcp`。
@Suite struct HubForwardingTests {
    static func defaults(_ values: [String: Any] = [:]) -> UserDefaults {
        let suite = "amai-mcp-forwarding-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        for (key, value) in values { defaults.set(value, forKey: key) }
        return defaults
    }

    static func plan(
        _ arguments: [String], environment: [String: String] = [:], defaults: UserDefaults = defaults(),
        files: Set<String> = [], executables: Set<String> = [], instance: AmaiInstance = .official
    ) -> HubForwarding.Plan {
        HubForwarding.plan(
            arguments: ["/opt/amai/amai-mcp"] + arguments, environment: environment, defaults: defaults, executablePath: "/opt/amai/amai-mcp",
            instance: instance, isExecutable: { executables.contains($0) }, fileExists: { files.contains($0) }
        )
    }

    /// 开发变体（Amai Dev.app 里的 amai-mcp）：令牌、socket、锁与日志都在 Amai-Dev 下；按需起的 Hub 用开发变体的钥匙串前缀。
    @Test func theDevInstanceForwardsToItsOwnHub() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let layout = ManagedHubLayout(supportRoot: support.appendingPathComponent("Amai-Dev", isDirectory: true), instance: .dev)
        let store = layout.dataDirectory.path
        #expect(store == support.appendingPathComponent("Amai-Dev/store").path)
        let token = store + "/mcp-tokens/claude.token"
        let plan = Self.plan(
            ["--client", "claude"], files: [token], executables: ["/opt/amai/amai-hub"], instance: .dev
        )
        #expect(plan == .forward(
            executable: "/opt/amai/amai-hub", arguments: [
                "/opt/amai/amai-hub", "mcp", "--token-file", token, "--start-hub", "--hub-socket", layout.hubSocketPath,
                "--hub-config", layout.hubConfigFile.path, "--swift-root", layout.supportRoot.path,
                "--app-lock", layout.supervisorLockFile.path,
                "--hub-log", layout.logDirectory.appendingPathComponent("host-on-demand.log").path,
            ],
            environment: ["AMAI_HUB_DATA_DIR": store, "AMAI_HUB_KEYRING_PREFIX": "com.amai.host.dev"]
        ))
        // 正式安装的令牌文件不会被开发变体当作自己的。
        let officialToken = support.appendingPathComponent("Amai/store/mcp-tokens/claude.token").path
        guard case .failure = Self.plan(
            ["--client", "claude"], files: [officialToken], executables: ["/opt/amai/amai-hub"], instance: .dev
        ) else {
            Issue.record("the dev instance picked up the official instance's token")
            return
        }
    }

    /// App 连接的是另一台 Mac 上的 Hub：经 TLS、固定指纹，用那个 Hub 的令牌，不在本机起 Hub。
    @Test func forwardsToARemoteHub() throws {
        let fingerprint = String(repeating: "0123456789abcdef", count: 4)
        let defaults = Self.defaults()
        let hub = RemoteHub(address: try #require(RemoteHubAddress(address: "[fd00::2]:47800", fingerprint: fingerprint)), deviceId: "dev-1", name: "Pro")
        hub.save(to: defaults)
        let token = "/amai/remote-hubs/0123456789abcdef/mcp-tokens/claude.token"
        let environment = ["AMAI_SUPPORT_DIR": "/amai"]
        // 只是配对过、没有在用：仍是本机的 Hub。
        #expect(HubConnectionSettings.locate(defaults: defaults, environment: environment).launch == .managed)
        RemoteHub.setInUse(true, defaults: defaults)
        #expect(Self.plan(["--client", "claude"], environment: environment, defaults: defaults, files: [token], executables: ["/opt/amai/amai-hub"]) == .forward(
            executable: "/opt/amai/amai-hub", arguments: [
                "/opt/amai/amai-hub", "mcp", "--url", "https://[fd00::2]:47800/mcp", "--fingerprint", fingerprint, "--token-file", token,
            ], environment: [:]
        ))
        // 本机 Hub 的令牌不拿去给远程的 Hub。
        guard case .failure = Self.plan(
            ["--client", "claude"], environment: environment, defaults: defaults, files: ["/amai/store/mcp-tokens/claude.token"],
            executables: ["/opt/amai/amai-hub"]
        ) else {
            Issue.record("used the local hub's token")
            return
        }
        RemoteHub.setInUse(false, defaults: defaults)
        #expect(HubConnectionSettings.locate(defaults: defaults, environment: environment).launch == .managed)
        #expect(RemoteHub.known(in: defaults) == hub)
    }

    /// 总是转发给 Hub：旧的开关与已经删除的 `--in-process` 都不会让它退回别的实现。
    @Test func alwaysForwardsToTheHub() {
        for arguments in [["--in-process"], ["--client", "claude"]] {
            guard case .failure = Self.plan(arguments, environment: ["AMAI_HUB_READ_PATH": "0"], defaults: Self.defaults(["hostReadPath": false])) else {
                Issue.record("without a token amai-mcp must fail instead of running anything else")
                return
            }
        }
    }

    @Test func forwardsWithTheClientsOwnToken() {
        let environment = ["AMAI_HUB_DATA_DIR": "/data/hub"]
        let token = "/data/hub/mcp-tokens/claude.token"
        // amai-hub 与 amai-mcp 在同一目录。
        #expect(Self.plan(["--client", "claude"], environment: environment, files: [token], executables: ["/opt/amai/amai-hub"]) == .forward(
            executable: "/opt/amai/amai-hub", arguments: ["/opt/amai/amai-hub", "mcp", "--token-file", token],
            environment: ["AMAI_HUB_DATA_DIR": "/data/hub"]
        ))
        // Hub 的数据目录也可以来自 App 的偏好；显式的令牌文件与 amai-hub 位置优先。
        let explicit = Self.plan(
            ["--client", "claude", "--token-file", "/tmp/t.token", "--hub-binary", "/usr/local/bin/amai-hub"],
            defaults: Self.defaults(["hostDataDirectory": "/data/other"]),
            files: ["/tmp/t.token"], executables: ["/usr/local/bin/amai-hub"]
        )
        #expect(explicit == .forward(
            executable: "/usr/local/bin/amai-hub", arguments: ["/usr/local/bin/amai-hub", "mcp", "--token-file", "/tmp/t.token"],
            environment: ["AMAI_HUB_DATA_DIR": "/data/other"]
        ))
        // 外部客户端的配置里还写着改名之前的参数与变量名（--host-binary、AMAI_HOST_DATA_DIR、AMAI_HOST_BIN）：照样生效。
        #expect(Self.plan(
            ["--client", "claude", "--host-binary", "/usr/local/bin/amai-hub"], environment: ["AMAI_HOST_DATA_DIR": "/data/hub"],
            files: [token], executables: ["/usr/local/bin/amai-hub"]
        ) == .forward(
            executable: "/usr/local/bin/amai-hub", arguments: ["/usr/local/bin/amai-hub", "mcp", "--token-file", token],
            environment: ["AMAI_HUB_DATA_DIR": "/data/hub"]
        ))
        #expect(Self.plan(
            ["--client", "claude"], environment: ["AMAI_HOST_DATA_DIR": "/data/hub", "AMAI_HOST_BIN": "/usr/local/bin/amai-hub"],
            files: [token], executables: ["/usr/local/bin/amai-hub"]
        ) == .forward(
            executable: "/usr/local/bin/amai-hub", arguments: ["/usr/local/bin/amai-hub", "mcp", "--token-file", token],
            environment: ["AMAI_HUB_DATA_DIR": "/data/hub"]
        ))
        // 客户端名的清理与进程内相同（它决定令牌文件名）。
        #expect(HubForwarding.clientName("claude desktop/../x") == "claudedesktop..x")
        #expect(HubForwarding.clientName(nil) == "default")
    }

    /// 一体形态（没有显式给出 Hub 的位置）：令牌在 App 管理的 Hub 的数据目录（<Application Support>/Amai/store）里，
    /// amai-hub 只用包里与 amai-mcp 同目录的那一份，不去 PATH 里找另一个版本。
    @Test func managedHubUsesTheBundledBinaryAndTheStoreDirectory() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let layout = ManagedHubLayout(supportRoot: support.appendingPathComponent("Amai", isDirectory: true))
        let store = layout.dataDirectory.path
        let token = store + "/mcp-tokens/claude.token"
        let environment = ["PATH": "/usr/local/bin"]
        // App 不在时按需起 Hub：带上 socket、启动配置、Swift 根目录与日志的位置。
        #expect(Self.plan(["--client", "claude"], environment: environment, files: [token], executables: ["/opt/amai/amai-hub"]) == .forward(
            executable: "/opt/amai/amai-hub", arguments: [
                "/opt/amai/amai-hub", "mcp", "--token-file", token, "--start-hub", "--hub-socket", layout.hubSocketPath,
                "--hub-config", layout.hubConfigFile.path, "--swift-root", layout.supportRoot.path,
                "--app-lock", layout.supervisorLockFile.path,
                "--hub-log", layout.logDirectory.appendingPathComponent("host-on-demand.log").path,
            ],
            environment: ["AMAI_HUB_DATA_DIR": store]
        ))
        guard case .failure = Self.plan(["--client", "claude"], environment: environment, files: [token], executables: ["/usr/local/bin/amai-hub"]) else {
            Issue.record("a managed hub must not fall back to an amai-hub on PATH")
            return
        }
    }

    @Test func withoutTokenOrHubItFailsInsteadOfFallingBack() {
        let environment = ["AMAI_HUB_DATA_DIR": "/data/hub"]
        guard case .failure(let message) = Self.plan(["--client", "claude"], environment: environment, executables: ["/opt/amai/amai-hub"]) else {
            Issue.record("expected a failure without a token")
            return
        }
        #expect(message.contains("mcp-token issue --client claude"))
        guard case .failure = Self.plan(["--client", "claude"], environment: environment, files: ["/data/hub/mcp-tokens/claude.token"]) else {
            Issue.record("expected a failure without amai-hub")
            return
        }
    }
}
