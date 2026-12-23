import AmaiHubClient
import Darwin
import Foundation
import Security

/// 一体形态下 App 对 `amai-hub`（Hub）的启动与监管（docs/host-client-architecture.md §5.10、§8.3 阶段 5）。
/// 内置的推理服务（`amai-inference`）已经移除：模型都是外部服务，由 Hub 直接调用（docs/project-structure-plan.md §5）。
///
/// 方式是**子进程**（不是 SMAppService 的 LaunchAgent），理由见 docs/host-client-architecture.md §8.8：崩溃重启的退避与界面状态
/// 由 App 掌握；退出 App 即停止全部后台处理（与 v0.3 的单进程行为一致）；日志与资源归属在 Amai 名下；不在用户的 launchd 域里
/// 登记任何东西，隔离实例可以完整验证。Hub 与 Node 仍是独立的程序，只经契约通信（ADR-0019）；独立形态由 Homebrew 登记 LaunchAgent。
///
/// 启动顺序：清理上一次 App 异常退出留下的子进程（以及上一版本的推理服务留下的进程与文件）→ `amai-hub adoption run`（接管 Swift 的主数据库；
/// 已经接管过时立即返回；上一次中途被杀时先恢复再接管）→ `amai-hub serve` → `Hello` 握手（协议版本兼容才算就绪）。
/// 意外退出按退避重启（Hub 每次重启都先走一遍 adoption run，它在已接管时什么都不做）。
public actor HubSupervisor {
    public enum Phase: Equatable, Sendable {
        case idle
        /// 正在接管 Swift 的主数据库（备份、演练、核对；数据多时要几分钟）。
        case adopting
        case starting
        /// Hub 正在升级主数据库（改写已有数据，耗时随数据增长）。percent 是它报告的进度。期间不能提供数据，也不能算超时。
        case upgradingDatabase(percent: Int)
        case running(HubHandshake)
        /// Hub 意外退出，第 attempt 次重启在 delay 秒之后。
        case restarting(attempt: Int, delay: TimeInterval, reason: String)
        /// 不再自动重试：程序不在包里、接管失败、有没迁移的 v0.2 数据、版本不兼容、启动配置被拒绝。
        case failed(Failure)
        case stopped

        /// 采集也要停：有没迁移的 v0.2 数据时，Hub 要等用户装 v0.3.x 完成迁移之后才会启动，采到的内容没有去处。
        /// 其余失败时照常采集：内容留在发件箱里，Hub 恢复之后补传。
        public var stopsCapture: Bool { self == .failed(.legacyData) }
    }

    public enum Failure: Equatable, Sendable {
        case missingExecutable(String)
        /// 接管失败（数据库保持接管前的状态）。detail 是 amai-hub 给出的说明（没有内容）。
        case adoption(String)
        /// 数据库正被其他进程使用（另一个 Amai，或旧版本进程内模式的 amai-mcp）。
        case databaseInUse
        /// 有 Amai v0.2.x 的旧数据还没迁移（`adoption run` 退出码 4）：要先装 v0.3.x 在应用内迁移。什么都没有改动。
        case legacyData
        case incompatible(HubHandshake)
        /// 升级数据库反复失败、中断或停住。每次都整体回滚，数据库与升级之前相同。
        case databaseUpgrade
        /// 磁盘空间不够升级数据库，什么都没有改动。
        case diskSpace
        /// serve 以用法或配置错误（退出码 2）连续退出。
        case rejected(Int32)
    }

    public struct Executables: Sendable, Equatable {
        public var hub: URL
        public init(hub: URL) {
            self.hub = hub
        }

        /// 包里的 Hub（`Contents/MacOS`，与 App 同一个版本）。
        public static func bundled(in bundle: Bundle = .main) -> Executables {
            Executables(hub: bundle.bundleURL.appendingPathComponent("Contents/MacOS/amai-hub"))
        }

        /// 上一版本的包里的推理服务（与 Hub 同目录）：升级之后它可能还在运行，只用来识别并结束它。
        var legacyInference: URL { hub.deletingLastPathComponent().appendingPathComponent("amai-inference") }
        /// 改名之前的 Hub（v0.3.x 的包里叫 `amai-host`）：升级之后它可能还在运行，只用来识别并结束它。
        var legacyHub: URL { hub.deletingLastPathComponent().appendingPathComponent("amai-host") }
    }

    public struct Configuration: Sendable {
        public var layout: ManagedHubLayout
        public var executables: Executables
        /// Swift 应用的数据根目录（config.json、index/）与 Markdown 记忆目录：接管时备份与导入用。
        public var swiftRoot: URL
        public var memoryDirectory: URL
        public var clientVersion: String
        public var restart = RestartPolicy()
        /// 启动之后多久还握不上手就当作失败（杀掉重启）。接管不算在内。
        public var readinessTimeout: TimeInterval = 60
        /// Hub 报告过升级数据库的进度之后，进度停住多久当作卡住（杀掉重来；数据库整体回滚）。升级本身没有总时限。
        public var upgradeStallTimeout: TimeInterval = 180
        /// 凭据存在 Hub 数据目录里的文件中，不进系统钥匙串（隔离的验证实例用）。
        public var secretsInFile = false
        /// Hub 在系统钥匙串里的服务名前缀（`AMAI_HUB_KEYRING_PREFIX`）。nil 时用 Hub 的缺省 `com.amai.host`（正式安装）；
        /// 开发变体传 `com.amai.host.dev`（`AmaiInstance.hubKeyringPrefix`），不读写正式安装的 Hub 凭据。
        public var hubKeyringPrefix: String?
        /// 子进程的环境（缺省：本进程的环境，去掉 AMAI_HUB_*）。
        public var environment: [String: String]
        /// 本次进程不运行记忆生成（`serve --memory-generation=off`；验证用）。
        public var memoryGenerationOff = false
        /// Hub 在监管它的进程消失后自行退出（`serve --exit-with-parent`）。只给测试用：测试进程被杀时不留下 Hub。
        /// App 不设（缺省 false）：App 监管的 Hub 的生命周期不因此改变。
        public var exitWithParent = false

        public init(layout: ManagedHubLayout, executables: Executables, swiftRoot: URL, memoryDirectory: URL, clientVersion: String) {
            self.layout = layout
            self.executables = executables
            self.swiftRoot = swiftRoot
            self.memoryDirectory = memoryDirectory
            self.clientVersion = clientVersion
            environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HUB_") }
        }
    }

    public nonisolated let configuration: Configuration
    public private(set) var phase: Phase = .idle {
        didSet { if phase != oldValue { onPhase(phase) } }
    }

    private let onPhase: @Sendable (Phase) -> Void
    private var hub: Child?
    private var hubAttempts = 0
    private var rejectedExits = 0
    /// 升级数据库连续没有完成的次数（失败、崩溃、停住）。
    private var failedUpgrades = 0
    private var stopping = false
    private var restartTask: Task<Void, Never>?
    private var readinessTask: Task<Void, Never>?
    /// 给同步的收尾（`terminateNow`）用：当前子进程的进程号。
    private let pids = PIDBox()
    /// 运行期间持有的 `supervisor.lock`（flock）：告诉 `amai-hub mcp --start-hub` App 在，不要另起按需的 Hub。
    private var supervisorLock: Int32 = -1
    /// serve 因为数据目录的锁在别人手里（退出码 3）连续退出的次数。
    private var lockHeldExits = 0

    public init(configuration: Configuration, onPhase: @escaping @Sendable (Phase) -> Void = { _ in }) {
        self.configuration = configuration
        self.onPhase = onPhase
    }

    // MARK: 启动与停止

    public func start() async {
        guard !stopping, hub == nil, case .idle = phase else { return }
        let layout = configuration.layout
        guard FileManager.default.isExecutableFile(atPath: configuration.executables.hub.path) else {
            phase = .failed(.missingExecutable(configuration.executables.hub.path))
            return
        }
        do {
            for dir in [layout.dataDirectory, layout.runDirectory, layout.logDirectory] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try layout.prepareSocketDirectory()
            if !FileManager.default.fileExists(atPath: layout.hubConfigFile.path) {
                // 空的启动配置：Hub 不去读缺省位置（Amai-Host/host.toml）里不相干的配置；用户可以在这里加 listen 等项。
                try Data("# amai-hub 的启动配置（App 启动 Hub 时用）。见 src/hub/cmd/amai-hub/config.go。\n".utf8)
                    .write(to: layout.hubConfigFile, options: .atomic)
            }
        } catch {
            phase = .failed(.adoption("cannot prepare \(layout.runDirectory.path): \(error)"))
            return
        }
        acquireSupervisorLock()
        await reapOrphans()
        removeLegacyInferenceFiles()
        await startHub()
    }

    /// 退出 App、重新启动、升级之前：SIGTERM，等它们优雅关闭（Hub 有 20 秒的总时限），到期 SIGKILL。
    public func stop(timeout: TimeInterval = 25) async {
        stopping = true
        restartTask?.cancel()
        readinessTask?.cancel()
        let children = [hub].compactMap { $0 }
        for child in children where child.process.isRunning { child.process.terminate() }
        let deadline = Date().addingTimeInterval(timeout)
        while children.contains(where: { $0.process.isRunning }), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        for child in children where child.process.isRunning { kill(child.process.processIdentifier, SIGKILL) }
        hub = nil
        pids.clear()
        removePIDFiles()
        releaseSupervisorLock()
        // /tmp 下的短 socket 目录：Hub 退出时删掉了自己的 socket，空了就不留。
        if configuration.layout.socketDirectory.path.hasPrefix("/tmp/") {
            rmdir(configuration.layout.socketDirectory.path)
        }
        phase = .stopped
    }

    /// App 正在被终止、来不及异步收尾时（willTerminate）：给子进程发 SIGTERM，不等待。
    public nonisolated func terminateNow() {
        for pid in pids.all() { kill(pid, SIGTERM) }
    }

    // MARK: Hub

    private func startHub() async {
        guard !stopping else { return }
        let layout = configuration.layout
        // 按需启动的 Hub（App 不在时 amai-mcp 起的）还在：让它完全退出、放开数据目录的锁，之后才接管与启动自己的。
        await retireOnDemandHub()
        // 每次启动之前都走一遍接管：第一次接管 Swift 的数据库；之后已是 Hub 持有时立即返回；上一次中途被杀时先恢复再接管。
        phase = .adopting
        switch await runAdoption() {
        case .ok:
            break
        case .inUse:
            phase = .failed(.databaseInUse)
            return
        case .legacyData:
            phase = .failed(.legacyData)
            return
        case .failed(let detail):
            phase = .failed(.adoption(detail))
            return
        }
        guard !stopping else { return }
        phase = .starting
        // 备份目录不显式传：Hub 取缺省的 `<数据目录>-backups`（`Amai/store-backups`），只表示位置。显式给出会让定时备份
        // 缺省开启（独立形态的语义）；一体形态下定时备份默认关闭，开关在 Hub 的设置表里（docs/host-client-architecture.md §11.4）。
        var arguments = [
            "serve", "--config", layout.hubConfigFile.path, "--data-dir", layout.dataDirectory.path,
            "--socket", layout.hubSocketPath, "--listen", "off",
        ]
        if configuration.memoryGenerationOff { arguments.append("--memory-generation=off") }
        if configuration.exitWithParent { arguments.append("--exit-with-parent") }
        var environment = configuration.environment
        if configuration.secretsInFile { environment["AMAI_HUB_SECRETS"] = "file" }
        if let prefix = configuration.hubKeyringPrefix { environment["AMAI_HUB_KEYRING_PREFIX"] = prefix }
        do {
            let child = try Child.launch(
                executable: configuration.executables.hub, arguments: arguments, environment: environment,
                log: layout.logDirectory.appendingPathComponent("host.log"),
                pidFile: layout.runDirectory.appendingPathComponent("host.pid")
            ) { [weak self] status, reason in
                Task { await self?.hubExited(status: status, reason: reason) }
            }
            hub = child
            pids.set(.hub, child.process.processIdentifier)
            readinessTask = Task { [weak self] in await self?.awaitReadiness(child) }
        } catch {
            scheduleHubRestart(reason: "launch: \(error)")
        }
    }

    private func awaitReadiness(_ child: Child) async {
        let client = HubClient(
            configuration: .init(socketPath: configuration.layout.hubSocketPath, defaultTimeout: 5),
            authenticator: LocalTokenAuthenticator(dataDirectory: configuration.layout.dataDirectory)
        )
        var deadline = Date().addingTimeInterval(configuration.readinessTimeout)
        var progress: DatabaseUpgradeProgress?
        while !Task.isCancelled, child.process.isRunning, Date() < deadline {
            if let handshake = try? await client.hello(clientName: "Amai", clientVersion: configuration.clientVersion, timeout: 2) {
                guard hub === child else { return }
                if handshake.isCompatible(clientProtocol: client.configuration.protocolVersion) {
                    rejectedExits = 0
                    lockHeldExits = 0
                    failedUpgrades = 0
                    phase = .running(handshake)
                } else {
                    // 版本不兼容：不重启（重启也一样），停掉它，界面说明。
                    phase = .failed(.incompatible(handshake))
                    stopping = true
                    child.process.terminate()
                }
                return
            }
            // 正在升级数据库：只要进度还在更新就继续等。
            if let current = DatabaseUpgradeProgress.read(configuration.layout.dataDirectory),
               current.pid == child.process.processIdentifier, current != progress {
                guard hub === child else { return }
                progress = current
                deadline = Date().addingTimeInterval(configuration.upgradeStallTimeout)
                if !stopping { phase = .upgradingDatabase(percent: current.percent) }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard !Task.isCancelled, hub === child, child.process.isRunning else { return }
        // 起来了但一直握不上手，或升级的进度停住了：杀掉，按崩溃处理。
        child.process.terminate()
    }

    private func hubExited(status: Int32, reason: Process.TerminationReason) {
        guard let child = hub else { return }
        hub = nil
        pids.set(.hub, nil)
        readinessTask?.cancel()
        guard !stopping else { return }
        if Date().timeIntervalSince(child.startedAt) >= configuration.restart.stableAfter { hubAttempts = 0 }
        if reason == .exit, status == Self.lockHeldExitStatus {
            // 数据目录的锁在别的进程手里（多半是刚刚起来的按需 Hub）：让它退出，马上再试；一直拿不到就报告数据库被占用。
            lockHeldExits += 1
            if lockHeldExits > 10 {
                phase = .failed(.databaseInUse)
                return
            }
            restartTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                await self?.startHub()
            }
            return
        }
        if reason == .exit, status == 2 {
            // 用法或配置错误（数据目录里是 Swift 的库、socket 路径太长……）：重启前再走一遍接管；连续两次就不再重试。
            rejectedExits += 1
            if rejectedExits >= configuration.restart.maxRejectedExits {
                phase = .failed(.rejected(status))
                return
            }
        }
        if reason == .exit, status == Self.diskSpaceExitStatus {
            phase = .failed(.diskSpace)
            return
        }
        // 升级没有完成：每次都从头开始（整个升级是一个事务），重试几次仍不行就停下来说明，不无限地重来。
        let interrupted = if case .upgradingDatabase = phase { true } else { false }
        if interrupted || (reason == .exit && status == Self.databaseUpgradeExitStatus) {
            failedUpgrades += 1
            if failedUpgrades >= configuration.restart.maxFailedUpgrades {
                phase = .failed(.databaseUpgrade)
                return
            }
        }
        let description = reason == .uncaughtSignal ? "signal \(status)" : "exit \(status)"
        scheduleHubRestart(reason: description)
    }

    private func scheduleHubRestart(reason: String) {
        hubAttempts += 1
        let delay = configuration.restart.delay(forAttempt: hubAttempts)
        phase = .restarting(attempt: hubAttempts, delay: delay, reason: reason)
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.startHub()
        }
    }

    // MARK: 接管

    enum AdoptionResult: Equatable { case ok, inUse, legacyData, failed(String) }

    /// `amai-hub adoption run --json`。数据库正被别人使用时（App 自己刚关上数据库、还没放开）稍等重试几次。
    private func runAdoption() async -> AdoptionResult {
        let layout = configuration.layout
        let arguments = [
            "adoption", "run", "--data-dir", layout.dataDirectory.path, "--swift-root", configuration.swiftRoot.path,
            "--memory-dir", configuration.memoryDirectory.path, "--json",
        ]
        var attempt = -1
        while attempt < 3 {
            attempt += 1
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            guard !stopping else { return .failed("stopped") }
            let result = await Self.runToCompletion(
                executable: configuration.executables.hub, arguments: arguments, environment: configuration.environment,
                log: layout.logDirectory.appendingPathComponent("host.log")
            )
            switch result {
            case .success(let output) where output.status == 0:
                return .ok
            case .success(let output) where output.status == Self.lockHeldExitStatus:
                // 锁在别人手里：按需启动的 Hub 就让它退出，再试。
                await retireOnDemandHub()
                // 那个 Hub 正在升级数据库：不打断，等它做完（之后它有了运行信息，下一轮让它退出）。
                if await waitForUpgradeElsewhere() { attempt = 0 }
                continue
            case .success(let output) where output.status == Self.legacyDataExitStatus:
                return .legacyData
            case .success(let output):
                let message = (try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any])?["error"] as? String
                    ?? "exit \(output.status)"
                if message.contains("in use") { continue }
                return .failed(message)
            case .failure(let error):
                return .failed("\(error)")
            }
        }
        return .inUse
    }

    struct Output: Sendable {
        var status: Int32
        var stdout: Data
    }

    /// 运行一个短命的命令直到结束：stdout 收进内存（只有 JSON 报告），stderr 追加到日志。
    static func runToCompletion(executable: URL, arguments: [String], environment: [String: String], log: URL) async -> Result<Output, Error> {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            let out = Pipe()
            process.standardOutput = out
            process.standardError = (try? LogFile.open(log)) ?? FileHandle.nullDevice
            let collected = DataBox()
            out.fileHandleForReading.readabilityHandler = { handle in collected.append(handle.availableData) }
            process.terminationHandler = { finished in
                out.fileHandleForReading.readabilityHandler = nil
                collected.append(out.fileHandleForReading.readDataToEndOfFile())
                continuation.resume(returning: .success(Output(status: finished.terminationStatus, stdout: collected.data)))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: .failure(error))
            }
        }
    }

    // MARK: 按需启动的 Hub 与数据目录的锁

    /// `amai-hub serve` 与 `adoption` 拿不到数据目录的锁（`<数据目录>/host.lock` 的 flock）时的退出码。
    static let lockHeldExitStatus: Int32 = 3
    /// `amai-hub adoption run` 发现没迁移的 v0.2.x 数据、拒绝接管时的退出码（src/hub/cmd/amai-hub 的 exitLegacyData）。
    static let legacyDataExitStatus: Int32 = 4

    /// `amai-hub serve` 升级数据库失败（数据库没有变化）、磁盘空间不够升级时的退出码（src/hub/cmd/amai-hub 的 exitDatabaseUpgrade、exitDiskSpace）。
    static let databaseUpgradeExitStatus: Int32 = 5
    static let diskSpaceExitStatus: Int32 = 6

    /// 按需启动的 Hub 正在升级数据库时等它做完；进度停住或进程不在了就不再等。返回有没有等过。
    private func waitForUpgradeElsewhere() async -> Bool {
        var progress: DatabaseUpgradeProgress?
        var deadline = Date()
        while !stopping, let current = DatabaseUpgradeProgress.read(configuration.layout.dataDirectory), kill(current.pid, 0) == 0 {
            if current != progress {
                progress = current
                deadline = Date().addingTimeInterval(configuration.upgradeStallTimeout)
                phase = .upgradingDatabase(percent: current.percent)
            }
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if progress != nil, !stopping { phase = .adopting }
        return progress != nil
    }

    private func acquireSupervisorLock() {
        guard supervisorLock < 0 else { return }
        let fd = open(configuration.layout.supervisorLockFile.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return }
        // amai-mcp 的探测会短暂地拿一下这把锁：等一会儿再试。另一个 App 实例持有它时不强求（那个实例的 Hub 自己处理）。
        for _ in 0..<40 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                supervisorLock = fd
                return
            }
            usleep(50_000)
        }
        close(fd)
    }

    private func releaseSupervisorLock() {
        guard supervisorLock >= 0 else { return }
        flock(supervisorLock, LOCK_UN)
        close(supervisorLock)
        supervisorLock = -1
    }

    /// 数据目录里的运行信息说这是按需启动的 Hub（`on_demand`）、进程还在、而且确实是 Hub（包里的那一份，或名字是 amai-hub、
    /// 改名之前的 amai-host）时：SIGTERM，等它退出
    ///（宽限 25 秒，之后 SIGKILL），再等数据目录的锁放开。不是按需的 Hub（另一个 App 的）不碰。
    func retireOnDemandHub() async {
        let dataDirectory = configuration.layout.dataDirectory
        guard let data = try? Data(contentsOf: dataDirectory.appendingPathComponent("host.json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              info["on_demand"] as? Bool == true,
              let pid = (info["pid"] as? NSNumber).map({ pid_t($0.int32Value) }), pid > 1, kill(pid, 0) == 0,
              let executable = Self.executablePath(of: pid),
              executable == configuration.executables.hub.resolvingSymlinksInPath().path
                || ["amai-hub", "amai-host"].contains(URL(fileURLWithPath: executable).lastPathComponent)
        else { return }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(25)
        while kill(pid, 0) == 0, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        // 进程不在了，内核随之放开它的 flock；再确认一次锁确实可拿（不拿着）。
        let lockFile = dataDirectory.appendingPathComponent("host.lock").path
        for _ in 0..<100 {
            if !Self.lockHeld(lockFile) { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// 别的进程持有这个文件的 flock。试着拿一下就放开。
    static func lockHeld(_ path: String) -> Bool {
        let fd = open(path, O_RDWR)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    // MARK: 上一次留下的进程

    /// App 被强制退出（或崩溃）时子进程留了下来：按 pid 文件找到它们，确认是这个包里的程序之后结束掉，再重新启动。
    /// 上一版本的推理服务（`inference.pid`）与改名之前的 `amai-host` 也一样：升级换掉了包，它们的可执行文件路径仍是包里原来的位置。
    private func reapOrphans() async {
        let layout = configuration.layout
        let executables = configuration.executables
        let candidates: [(URL, [URL])] = [
            (layout.runDirectory.appendingPathComponent("host.pid"), [executables.hub, executables.legacyHub]),
            (layout.runDirectory.appendingPathComponent("inference.pid"), [executables.legacyInference]),
        ]
        for (pidFile, programs) in candidates {
            defer { try? FileManager.default.removeItem(at: pidFile) }
            guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
                  let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1,
                  let running = Self.executablePath(of: pid),
                  programs.contains(where: { $0.resolvingSymlinksInPath().path == running })
            else { continue }
            kill(pid, SIGTERM)
            for _ in 0..<250 where kill(pid, 0) == 0 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private func removePIDFiles() {
        try? FileManager.default.removeItem(at: configuration.layout.runDirectory.appendingPathComponent("host.pid"))
    }

    /// 上一版本的推理服务留下的 socket、令牌与日志（进程已在 `reapOrphans` 里结束）。Hugging Face 缓存里下载过的模型不碰：
    /// 那是用户的文件，可能也给别的程序用。
    private func removeLegacyInferenceFiles() {
        let layout = configuration.layout
        unlink(layout.legacyInferenceSocketPath)
        try? FileManager.default.removeItem(at: layout.legacyInferenceTokenFile)
        try? FileManager.default.removeItem(at: layout.logDirectory.appendingPathComponent("inference.log"))
    }
}

/// Hub 升级数据库期间写在数据目录里的进度（src/hub/internal/app/startup.go）。
struct DatabaseUpgradeProgress: Equatable, Decodable {
    var pid: pid_t
    var percent: Int
    var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case pid, percent
        case updatedAt = "updated_at"
    }

    static func read(_ dataDirectory: URL) -> DatabaseUpgradeProgress? {
        guard let data = try? Data(contentsOf: dataDirectory.appendingPathComponent("host-startup.json")),
              let progress = try? JSONDecoder().decode(DatabaseUpgradeProgress.self, from: data), progress.pid > 1
        else { return nil }
        return progress
    }
}

/// 崩溃重启的退避。
public struct RestartPolicy: Sendable, Equatable {
    /// 第 n 次连续重启前等待的秒数（超出的取最后一个）。
    public var delays: [TimeInterval] = [1, 2, 5, 10, 30, 60]
    /// 运行超过这么久之后的退出不再累计（计数归零）。
    public var stableAfter: TimeInterval = 60
    /// serve 以退出码 2（用法或配置错误）连续退出多少次之后不再重试。
    public var maxRejectedExits = 2
    /// 升级数据库连续多少次没有完成之后不再重试。
    public var maxFailedUpgrades = 3

    public init() {}

    public func delay(forAttempt attempt: Int) -> TimeInterval {
        guard !delays.isEmpty else { return 1 }
        return delays[min(max(attempt, 1), delays.count) - 1]
    }
}

/// 一个被监管的子进程。
final class Child: @unchecked Sendable {
    let process: Process
    let startedAt: Date

    private init(process: Process) {
        self.process = process
        startedAt = Date()
    }

    static func launch(
        executable: URL, arguments: [String], environment: [String: String], log: URL, pidFile: URL,
        onExit: @escaping @Sendable (Int32, Process.TerminationReason) -> Void
    ) throws -> Child {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try LogFile.open(log)
        process.terminationHandler = { finished in onExit(finished.terminationStatus, finished.terminationReason) }
        try process.run()
        try? Data("\(process.processIdentifier)\n".utf8).write(to: pidFile, options: .atomic)
        return Child(process: process)
    }
}

/// 子进程的 stderr 日志：追加写；启动时超过上限就把旧的改名为 .1（只留一份）。Hub 与推理服务的日志按设计不含内容。
enum LogFile {
    static let maxBytes: Int64 = 5 << 20

    static func open(_ url: URL) throws -> FileHandle {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int64, size > maxBytes {
            let old = url.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }
}

final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    func append(_ data: Data) { lock.withLock { buffer.append(data) } }
    var data: Data { lock.withLock { buffer } }
}

final class PIDBox: @unchecked Sendable {
    enum Slot { case hub }
    private let lock = NSLock()
    private var values: [Slot: pid_t] = [:]
    func set(_ slot: Slot, _ pid: pid_t?) { lock.withLock { values[slot] = pid } }
    func clear() { lock.withLock { values.removeAll() } }
    func all() -> [pid_t] { lock.withLock { Array(values.values) } }
}
