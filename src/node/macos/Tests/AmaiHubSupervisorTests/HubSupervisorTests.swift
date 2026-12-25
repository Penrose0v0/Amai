import AmaiCore
@testable import AmaiHubClient
@testable import AmaiHubSupervisor
import Foundation
import Testing

// 监管逻辑的单元测试：用 shell 脚本冒充 amai-hub（接管立即成功、serve 立即崩溃或一直运行），不启动真实的 Hub。
// 真实 amai-hub 的端到端（接管合成库、握手、kill -9 之后重启、停止）在 AmaiBenchmarkTests 的 HubSupervisorIntegrationTests。

@Suite("Managed hub layout")
struct ManagedHubLayoutTests {
    @Test func socketsLiveInTheDataDirectoryWhenTheyFit() {
        let layout = ManagedHubLayout(supportRoot: URL(fileURLWithPath: "/Users/someone/Library/Application Support/Amai"), uid: 501)
        #expect(layout.dataDirectory.path == "/Users/someone/Library/Application Support/Amai/store")
        #expect(layout.hubSocketPath == "/Users/someone/Library/Application Support/Amai/store/host.sock")
        #expect(layout.mcpSocketPath == "/Users/someone/Library/Application Support/Amai/store/host-mcp.sock")
        #expect(layout.legacyInferenceSocketPath == "/Users/someone/Library/Application Support/Amai/store/inference.sock")
        #expect(layout.legacyInferenceTokenFile.path == "/Users/someone/Library/Application Support/Amai/host-run/inference.token")
    }

    @Test func longHomesFallBackToAShortPerUserDirectory() {
        let long = "/Users/" + String(repeating: "x", count: 60) + "/Library/Application Support/Amai"
        let layout = ManagedHubLayout(supportRoot: URL(fileURLWithPath: long), uid: 501)
        #expect(layout.dataDirectory.path == long + "/store")
        #expect(layout.socketDirectory.path.hasPrefix("/tmp/amai-501-"))
        for path in [layout.hubSocketPath, layout.mcpSocketPath, layout.legacyInferenceSocketPath] {
            #expect(path.utf8.count <= ManagedHubLayout.socketPathLimit)
        }
        // 同一个数据目录总是同一个短目录（amai-mcp 与 App 各自推导出同一个位置）。
        #expect(ManagedHubLayout(supportRoot: URL(fileURLWithPath: long), uid: 501) == layout)
        #expect(ManagedHubLayout(supportRoot: URL(fileURLWithPath: long + "2"), uid: 501).socketDirectory != layout.socketDirectory)
    }

    @Test func theShortDirectoryMustBeOwnedByThisUser() throws {
        let long = FileManager.default.temporaryDirectory.appendingPathComponent(String(repeating: "y", count: 80) + UUID().uuidString)
        let layout = ManagedHubLayout(supportRoot: long)
        defer { try? FileManager.default.removeItem(at: layout.socketDirectory) }
        try layout.prepareSocketDirectory()
        var info = stat()
        #expect(lstat(layout.socketDirectory.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(info.st_uid == getuid())
    }

    @Test func managedIsTheDefaultOnlyWithoutAnExplicitHub() {
        let defaults = UserDefaults(suiteName: "amai-supervisor-tests-\(UUID().uuidString)")!
        let managed = HubConnectionSettings.locate(defaults: defaults, environment: [:])
        #expect(managed.launch == .managed)
        #expect(managed.dataDirectory.lastPathComponent == "store")
        #expect(managed.managedLayout?.hubSocketPath == managed.socketPath)
        let external = HubConnectionSettings.locate(defaults: defaults, environment: ["AMAI_HUB_SOCKET": "/tmp/h.sock"])
        #expect(external.launch == .external)
        #expect(external.managedLayout == nil)
        let forced = HubConnectionSettings.locate(defaults: defaults, environment: ["AMAI_HUB_SOCKET": "/tmp/h.sock", "AMAI_HUB_LAUNCH": "managed"])
        #expect(forced.launch == .managed)
    }

    /// 实例隔离：正式变体推导出的每个位置与引入 AmaiInstance 之前相同；开发变体的全部位置都在它自己的根下，与正式变体没有交集。
    @Test func theOfficialInstanceKeepsTheLegacyLayoutAndTheDevInstanceIsDisjoint() {
        let home = "/Users/someone"
        let support = URL(fileURLWithPath: home + "/Library/Application Support", isDirectory: true)
        let official = ManagedHubLayout(supportRoot: AmaiInstance.official.supportRoot(in: support), uid: 501, instance: .official)
        // 与 socketsLiveInTheDataDirectoryWhenTheyFit 里写死的旧值逐项相同（按路径比较：URL 的相等还看结尾的斜杠）。
        let legacy = home + "/Library/Application Support/Amai"
        #expect(official.supportRoot.path == legacy)
        #expect(official.dataDirectory.path == legacy + "/store")
        #expect(official.hubSocketPath == legacy + "/store/host.sock")
        #expect(official.mcpSocketPath == legacy + "/store/host-mcp.sock")
        #expect(official.legacyInferenceSocketPath == legacy + "/store/inference.sock")
        #expect(official.runDirectory.path == legacy + "/host-run")
        #expect(official.legacyInferenceTokenFile.path == legacy + "/host-run/inference.token")
        #expect(official.hubConfigFile.path == legacy + "/host-run/host.toml")
        #expect(official.supervisorLockFile.path == legacy + "/host-run/supervisor.lock")
        #expect(official.logDirectory.path == legacy + "/logs")

        let dev = ManagedHubLayout(supportRoot: AmaiInstance.dev.supportRoot(in: support), uid: 501, instance: .dev)
        let devRoot = home + "/Library/Application Support/Amai-Dev/"
        let devPaths = [
            dev.supportRoot.path + "/", dev.dataDirectory.path, dev.hubSocketPath, dev.mcpSocketPath, dev.legacyInferenceSocketPath,
            dev.runDirectory.path, dev.legacyInferenceTokenFile.path, dev.hubConfigFile.path, dev.supervisorLockFile.path, dev.logDirectory.path,
        ]
        let officialPaths = [
            official.supportRoot.path, official.dataDirectory.path, official.hubSocketPath, official.mcpSocketPath, official.legacyInferenceSocketPath,
            official.runDirectory.path, official.legacyInferenceTokenFile.path, official.hubConfigFile.path, official.supervisorLockFile.path,
            official.logDirectory.path,
        ]
        for path in devPaths {
            #expect(path.hasPrefix(devRoot), "\(path) is outside the dev root")
            #expect(!officialPaths.contains { path == $0 || path.hasPrefix($0 + "/") }, "\(path) overlaps the official layout")
        }

        // 主目录很长、socket 退到 /tmp：两个实例的退路目录名不同（数据目录不同，哈希也不同）。
        let long = "/Users/" + String(repeating: "x", count: 60) + "/Library/Application Support"
        let longOfficial = ManagedHubLayout(supportRoot: URL(fileURLWithPath: long + "/Amai"), uid: 501, instance: .official)
        let longDev = ManagedHubLayout(supportRoot: URL(fileURLWithPath: long + "/Amai-Dev"), uid: 501, instance: .dev)
        #expect(longOfficial.socketDirectory.path.hasPrefix("/tmp/amai-501-"))
        #expect(longDev.socketDirectory.path.hasPrefix("/tmp/amai-dev-501-"))
        #expect(longOfficial.socketDirectory != longDev.socketDirectory)
    }

    /// HubConnectionSettings 按实例推导：正式变体仍是 Amai/store 与 Amai-Host，开发变体是 Amai-Dev/store 与 Amai-Dev-Host。
    @Test func connectionSettingsFollowTheInstance() {
        let defaults = UserDefaults(suiteName: "amai-supervisor-tests-\(UUID().uuidString)")!
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let official = HubConnectionSettings.locate(defaults: defaults, environment: [:], instance: .official)
        #expect(official.dataDirectory.path == support.appendingPathComponent("Amai/store").path)
        #expect(official.socketPath == support.appendingPathComponent("Amai/store/host.sock").path || official.socketPath.hasPrefix("/tmp/amai-"))
        let dev = HubConnectionSettings.locate(defaults: defaults, environment: [:], instance: .dev)
        #expect(dev.dataDirectory.path == support.appendingPathComponent("Amai-Dev/store").path)
        #expect(dev.socketPath.hasPrefix(support.appendingPathComponent("Amai-Dev/").path) || dev.socketPath.hasPrefix("/tmp/amai-dev-"))
        let officialExternal = HubConnectionSettings.locate(defaults: defaults, environment: ["AMAI_HUB_LAUNCH": "external"], instance: .official)
        #expect(officialExternal.dataDirectory.path == support.appendingPathComponent("Amai-Host").path)
        let devExternal = HubConnectionSettings.locate(defaults: defaults, environment: ["AMAI_HUB_LAUNCH": "external"], instance: .dev)
        #expect(devExternal.dataDirectory.path == support.appendingPathComponent("Amai-Dev-Host").path)
        // 测试进程是正式变体：偏好域仍是 com.amai.app。
        if ProcessInfo.processInfo.environment[AmaiInstance.environmentKey] == nil {
            #expect(HubConnectionSettings.appDefaultsDomain == "com.amai.app")
        }
    }

    @Test func handshakeCompatibility() {
        #expect(HubHandshake(hostVersion: "1", protocolVersion: 1, minClientProtocolVersion: 1).isCompatible(clientProtocol: 1))
        #expect(!HubHandshake(hostVersion: "9", protocolVersion: 3, minClientProtocolVersion: 2).isCompatible(clientProtocol: 1))
        #expect(!HubHandshake(hostVersion: "0", protocolVersion: 0, minClientProtocolVersion: 0).isCompatible(clientProtocol: 1))
    }
}

@Suite("Restart policy")
struct RestartPolicyTests {
    @Test func backoffGrowsAndCaps() {
        let policy = RestartPolicy()
        #expect((1...8).map(policy.delay(forAttempt:)) == [1, 2, 5, 10, 30, 60, 60, 60])
        #expect(policy.delay(forAttempt: 0) == 1)
    }
}

@Suite("Hub supervisor", .serialized)
struct HubSupervisorTests {
    /// 一个冒充 amai-hub 的脚本。`serve` 的行为由 mode 决定；每次 serve 在 calls 文件里记一行。
    static func fakeHub(_ dir: URL, serve: String, adoption: String = #"echo '{"outcome":"already_host"}'; exit 0"#) throws -> URL {
        let script = dir.appendingPathComponent("amai-hub")
        let text = """
            #!/bin/sh
            case "$1" in
              adoption) \(adoption) ;;
              serve) echo serve >> "\(dir.path)/calls"; \(serve) ;;
            esac
            """
        try Data(text.utf8).write(to: script)
        chmod(script.path, 0o755)
        return script
    }

    static func configuration(_ root: URL, hub: URL) -> HubSupervisor.Configuration {
        var configuration = HubSupervisor.Configuration(
            layout: ManagedHubLayout(supportRoot: root), executables: .init(hub: hub),
            swiftRoot: root, memoryDirectory: root.appendingPathComponent("memory"), clientVersion: "test"
        )
        configuration.restart.delays = [0.05, 0.1, 0.2]
        configuration.restart.stableAfter = 30
        configuration.readinessTimeout = 2
        return configuration
    }

    static func root() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("amai-sup-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    final class Phases: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [HubSupervisor.Phase] = []
        func append(_ phase: HubSupervisor.Phase) { lock.withLock { values.append(phase) } }
        var all: [HubSupervisor.Phase] { lock.withLock { values } }
    }

    static func wait(until condition: () -> Bool, timeout: TimeInterval = 10) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func missingExecutableFailsWithoutRetrying() async {
        let root = Self.root()
        let supervisor = HubSupervisor(configuration: Self.configuration(root, hub: root.appendingPathComponent("nope")))
        await supervisor.start()
        #expect(await supervisor.phase == .failed(.missingExecutable(root.appendingPathComponent("nope").path)))
    }

    @Test func crashesAreRestartedWithBackoff() async throws {
        let root = Self.root()
        let hub = try Self.fakeHub(root, serve: "exit 1")
        let phases = Phases()
        let supervisor = HubSupervisor(configuration: Self.configuration(root, hub: hub)) { phases.append($0) }
        await supervisor.start()
        await Self.wait { phases.all.filter { if case .restarting = $0 { true } else { false } }.count >= 3 }
        await supervisor.stop(timeout: 2)
        let restarts = phases.all.compactMap { phase -> (Int, TimeInterval)? in
            if case .restarting(let attempt, let delay, _) = phase { return (attempt, delay) }
            return nil
        }
        #expect(restarts.count >= 3)
        #expect(restarts.prefix(3).map(\.0) == [1, 2, 3])
        #expect(restarts.prefix(3).map(\.1) == [0.05, 0.1, 0.2])
        // 每次重启前都走一遍接管：接管之后才有 serve。
        #expect(phases.all.contains(.adopting))
        let calls = try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)
        #expect(calls.split(separator: "\n").count >= 3)
        #expect(await supervisor.phase == .stopped)
    }

    /// 开发变体的钥匙串前缀经环境变量交给 serve；不设时（正式安装）环境里没有这一项，Hub 用它的缺省 com.amai.host。
    @Test func theKeyringPrefixReachesServeOnlyWhenSet() async throws {
        for prefix in [String?.none, "com.amai.host.dev"] {
            let root = Self.root()
            let record = root.appendingPathComponent("keyring-prefix")
            let hub = try Self.fakeHub(root, serve: #"printf '%s' "${AMAI_HUB_KEYRING_PREFIX-unset}" > "\#(record.path)"; exit 2"#)
            var configuration = Self.configuration(root, hub: hub)
            configuration.hubKeyringPrefix = prefix
            let supervisor = HubSupervisor(configuration: configuration)
            await supervisor.start()
            await Self.wait { if case .failed = supervisor.phaseSnapshot() { true } else { false } }
            #expect(try String(contentsOf: record, encoding: .utf8) == (prefix ?? "unset"))
        }
    }

    @Test func rejectedStartsStopRetrying() async throws {
        let root = Self.root()
        let hub = try Self.fakeHub(root, serve: "exit 2")
        let supervisor = HubSupervisor(configuration: Self.configuration(root, hub: hub))
        await supervisor.start()
        await Self.wait { if case .failed = supervisor.phaseSnapshot() { true } else { false } }
        #expect(await supervisor.phase == .failed(.rejected(2)))
    }

    /// 冒充的 Hub 在升级数据库：把进度写进数据目录（shell 的 $$ 就是子进程的进程号），步数与每步的秒数可调。
    static func upgrading(_ root: URL, steps: Int, every seconds: Double, then: String, pid: String = "$$") -> String {
        let file = ManagedHubLayout(supportRoot: root).dataDirectory.appendingPathComponent("host-startup.json").path
        return #"i=1; while [ $i -le \#(steps) ]; do printf '{"pid":%s,"state":"upgrading_database","percent":%s,"updated_at":"%s"}' "#
            + #""\#(pid)" $i $i > "\#(file).tmp"; mv "\#(file).tmp" "\#(file)"; sleep \#(seconds); i=$((i+1)); done; \#(then)"#
    }

    /// 升级数据库没有总时限：进度还在更新时不当作超时，界面看得到进度。
    @Test func aDatabaseUpgradeMayTakeLongerThanTheReadinessTimeout() async throws {
        let root = Self.root()
        let hub = try Self.fakeHub(root, serve: Self.upgrading(root, steps: 12, every: 0.3, then: "exit 6"))
        var configuration = Self.configuration(root, hub: hub)
        configuration.readinessTimeout = 1
        configuration.upgradeStallTimeout = 1.5
        let phases = Phases()
        let supervisor = HubSupervisor(configuration: configuration) { phases.append($0) }
        await supervisor.start()
        await Self.wait { if case .failed = supervisor.phaseSnapshot() { true } else { false } }
        // 走完了全部 12 步（3.6 秒）才以自己的退出码结束，没有被中途杀掉重来。
        #expect(await supervisor.phase == .failed(.diskSpace))
        #expect(phases.all.contains(.upgradingDatabase(percent: 12)))
        #expect(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8) == "serve\n")
    }

    /// 进度停住：杀掉重来，几次之后停下来说明，不无限重试。留下的进度文件属于别的进程时不当作进度。
    @Test func aStalledUpgradeIsRetriedAFewTimesThenReported() async throws {
        let root = Self.root()
        let hub = try Self.fakeHub(root, serve: Self.upgrading(root, steps: 2, every: 0.1, then: "exec sleep 30"))
        var configuration = Self.configuration(root, hub: hub)
        configuration.upgradeStallTimeout = 0.5
        let supervisor = HubSupervisor(configuration: configuration)
        await supervisor.start()
        await Self.wait { if case .failed = supervisor.phaseSnapshot() { true } else { false } }
        #expect(await supervisor.phase == .failed(.databaseUpgrade))
        #expect(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8) == "serve\nserve\nserve\n")

        let other = Self.root()
        let stale = try Self.fakeHub(other, serve: Self.upgrading(other, steps: 1, every: 0.1, then: "exec sleep 30", pid: "1"))
        var short = Self.configuration(other, hub: stale)
        short.readinessTimeout = 0.5
        let phases = Phases()
        let second = HubSupervisor(configuration: short) { phases.append($0) }
        await second.start()
        await Self.wait { phases.all.contains { if case .restarting = $0 { true } else { false } } }
        await second.stop(timeout: 2)
        #expect(!phases.all.contains { if case .upgradingDatabase = $0 { true } else { false } })
    }

    @Test func aFailedUpgradeIsRetriedThenReported() async throws {
        let root = Self.root()
        let supervisor = HubSupervisor(configuration: Self.configuration(root, hub: try Self.fakeHub(root, serve: "exit 5")))
        await supervisor.start()
        await Self.wait { if case .failed = supervisor.phaseSnapshot() { true } else { false } }
        #expect(await supervisor.phase == .failed(.databaseUpgrade))
        #expect(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8) == "serve\nserve\nserve\n")
    }

    /// 数据目录的锁在按需启动的 Hub 手里、它正在升级数据库：等它做完再接着走，不报告"数据库被占用"。
    @Test func anUpgradeInAnotherHubIsWaitedFor() async throws {
        let root = Self.root()
        let layout = ManagedHubLayout(supportRoot: root)
        try FileManager.default.createDirectory(at: layout.dataDirectory, withIntermediateDirectories: true)
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sh")
        let status = layout.dataDirectory.appendingPathComponent("host-startup.json").path
        other.arguments = ["-c", Self.upgrading(root, steps: 8, every: 0.4, then: "rm -f \"\(status)\"")]
        try other.run()
        await Self.wait { FileManager.default.fileExists(atPath: status) }
        let hub = try Self.fakeHub(root, serve: "exit 6", adoption: "if [ -f \"\(status)\" ]; then exit 3; fi; exit 0")
        let phases = Phases()
        let supervisor = HubSupervisor(configuration: Self.configuration(root, hub: hub)) { phases.append($0) }
        await supervisor.start()
        await Self.wait { if case .failed = supervisor.phaseSnapshot() { true } else { false } }
        // 不用 waitUntilExit()：在并发线程池的线程上它可能等不到退出通知，一直不返回（2026-12-26 遇到）。
        await Self.wait { !other.isRunning }
        #expect(await supervisor.phase == .failed(.diskSpace)) // 接管放行之后走到了 serve
        #expect(phases.all.contains(.upgradingDatabase(percent: 8)))
    }

    /// v0.2 的数据还没迁移：接管以退出码 4 拒绝，不重试、不启动 serve（数据没有任何改动，由 Hub 的接管测试保证）。
    @Test func unmigratedLegacyDataIsReportedAndServeNeverStarts() async throws {
        let root = Self.root()
        let hub = try Self.fakeHub(root, serve: "exit 0", adoption: #"echo '{"error":"adopt: data from Amai v0.2.x has not been migrated"}'; exit 4"#)
        let supervisor = HubSupervisor(configuration: Self.configuration(root, hub: hub))
        await supervisor.start()
        #expect(await supervisor.phase == .failed(.legacyData))
        #expect(await supervisor.phase.stopsCapture)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("calls").path))
    }

    /// 从带内置推理的版本升级上来：上一次运行留下的推理服务进程被结束，它的 socket、令牌与日志被删掉。
    @Test func leftoversOfTheRemovedInferenceServiceAreCleanedUp() async throws {
        let root = Self.root()
        let hub = try Self.fakeHub(root, serve: "exit 2")
        let inference = root.appendingPathComponent("amai-inference")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: inference)
        let orphan = Process()
        orphan.executableURL = inference
        orphan.arguments = ["30"]
        try orphan.run()
        let layout = ManagedHubLayout(supportRoot: root)
        try FileManager.default.createDirectory(at: layout.runDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: layout.logDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: layout.dataDirectory, withIntermediateDirectories: true)
        try Data("\(orphan.processIdentifier)\n".utf8).write(to: layout.runDirectory.appendingPathComponent("inference.pid"))
        try Data("token".utf8).write(to: layout.legacyInferenceTokenFile)
        try Data("log".utf8).write(to: layout.logDirectory.appendingPathComponent("inference.log"))
        try Data().write(to: URL(fileURLWithPath: layout.legacyInferenceSocketPath))
        let supervisor = HubSupervisor(configuration: Self.configuration(root, hub: hub))
        await supervisor.start()
        await Self.wait { !orphan.isRunning }
        #expect(!orphan.isRunning)
        await Self.wait { if case .failed = supervisor.phaseSnapshot() { true } else { false } }
        #expect(!FileManager.default.fileExists(atPath: layout.legacyInferenceTokenFile.path))
        #expect(!FileManager.default.fileExists(atPath: layout.legacyInferenceSocketPath))
        #expect(!FileManager.default.fileExists(atPath: layout.logDirectory.appendingPathComponent("inference.log").path))
        #expect(!FileManager.default.fileExists(atPath: layout.runDirectory.appendingPathComponent("inference.pid").path))
        await supervisor.stop(timeout: 2)
    }

    @Test func adoptionFailureIsReportedAndServeNeverStarts() async throws {
        let root = Self.root()
        let hub = try Self.fakeHub(root, serve: "exit 0", adoption: #"echo '{"error":"adopt: integrity check failed"}'; exit 1"#)
        let supervisor = HubSupervisor(configuration: Self.configuration(root, hub: hub))
        await supervisor.start()
        #expect(await supervisor.phase == .failed(.adoption("adopt: integrity check failed")))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("calls").path))
    }

    @Test func aHungHubIsKilledAfterTheReadinessTimeoutAndStopTerminatesChildren() async throws {
        let root = Self.root()
        // serve 一直运行但从不监听：握手超时后被杀，按崩溃重启。
        let hub = try Self.fakeHub(root, serve: "exec sleep 30")
        let phases = Phases()
        var configuration = Self.configuration(root, hub: hub)
        configuration.readinessTimeout = 0.5
        let supervisor = HubSupervisor(configuration: configuration) { phases.append($0) }
        await supervisor.start()
        await Self.wait { phases.all.contains { if case .restarting = $0 { true } else { false } } }
        #expect(phases.all.contains { if case .restarting = $0 { true } else { false } })
        let pidFile = root.appendingPathComponent("host-run/host.pid")
        await Self.wait { FileManager.default.fileExists(atPath: pidFile.path) }
        let pid = pid_t((try? String(contentsOf: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        await supervisor.stop(timeout: 2)
        if pid > 0 { #expect(kill(pid, 0) != 0) }
        #expect(!FileManager.default.fileExists(atPath: pidFile.path))
    }

    @Test func orphansFromAPreviousRunAreReapedButOtherProcessesAreLeftAlone() async throws {
        let root = Self.root()
        // "这个包里的程序"：复制一份 sleep 冒充 amai-hub（它不认识 adoption，接管随后失败，这里只看清理）。
        let hub = root.appendingPathComponent("amai-hub")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: hub)
        let orphan = Process()
        orphan.executableURL = hub
        orphan.arguments = ["30"]
        try orphan.run()
        // 另一个不相干的进程，pid 写进旧版推理服务的 pid 文件：路径不是包里的程序，不能被杀。
        let stranger = Process()
        stranger.executableURL = URL(fileURLWithPath: "/bin/sleep")
        stranger.arguments = ["30"]
        try stranger.run()
        defer { stranger.terminate() }
        let layout = ManagedHubLayout(supportRoot: root)
        try FileManager.default.createDirectory(at: layout.runDirectory, withIntermediateDirectories: true)
        try Data("\(orphan.processIdentifier)\n".utf8).write(to: layout.runDirectory.appendingPathComponent("host.pid"))
        try Data("\(stranger.processIdentifier)\n".utf8).write(to: layout.runDirectory.appendingPathComponent("inference.pid"))
        var configuration = Self.configuration(root, hub: hub)
        configuration.restart.delays = [60]
        let supervisor = HubSupervisor(configuration: configuration)
        await supervisor.start()
        await Self.wait { !orphan.isRunning }
        #expect(!orphan.isRunning)
        #expect(stranger.isRunning)
        await supervisor.stop(timeout: 2)
    }

    /// 从改名之前的版本升级上来：旧包里的 `amai-host`（与 amai-hub 同目录）留在 host.pid 里的进程同样被结束。
    @Test func aHubLeftRunningUnderItsFormerNameIsReaped() async throws {
        let root = Self.root()
        let hub = try Self.fakeHub(root, serve: "exit 2")
        let former = hub.deletingLastPathComponent().appendingPathComponent("amai-host")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: former)
        let orphan = Process()
        orphan.executableURL = former
        orphan.arguments = ["30"]
        try orphan.run()
        defer { if orphan.isRunning { orphan.terminate() } }
        let layout = ManagedHubLayout(supportRoot: root)
        try FileManager.default.createDirectory(at: layout.runDirectory, withIntermediateDirectories: true)
        try Data("\(orphan.processIdentifier)\n".utf8).write(to: layout.runDirectory.appendingPathComponent("host.pid"))
        var configuration = Self.configuration(root, hub: hub)
        configuration.restart.delays = [60]
        let supervisor = HubSupervisor(configuration: configuration)
        await supervisor.start()
        await Self.wait { !orphan.isRunning }
        #expect(!orphan.isRunning)
        await supervisor.stop(timeout: 2)
    }
}

extension HubSupervisor {
    /// 测试用：在非隔离的闭包里读阶段。
    nonisolated func phaseSnapshot() -> Phase {
        let box = PhaseBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            box.value = await self.phase
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }
}

final class PhaseBox: @unchecked Sendable {
    var value: HubSupervisor.Phase = .idle
}
