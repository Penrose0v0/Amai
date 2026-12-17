import AmaiHostClient
import Darwin
import Foundation
import Security

/// 一体形态下 App 对 `amai-host` 与 `amai-inference` 的启动与监管（docs/host-client-architecture.md §5.10、§8.3 阶段 5）。
///
/// 方式是**子进程**（不是 SMAppService 的 LaunchAgent），理由见 docs/host-client-architecture.md §8.8：崩溃重启的退避与界面状态
/// 由 App 掌握；退出 App 即停止全部后台处理（与 v0.3 的单进程行为一致）；日志与资源归属在 Amai 名下；不在用户的 launchd 域里
/// 登记任何东西，隔离实例可以完整验证。Host 与 Client 仍是独立的程序，只经契约通信（ADR-0019）；独立形态由 Homebrew 登记 LaunchAgent。
///
/// 启动顺序：清理上一次 App 异常退出留下的子进程 → 推理服务（有的话）→ `amai-host adoption run`（接管 Swift 的主数据库；
/// 已经接管过时立即返回；上一次中途被杀时先恢复再接管）→ `amai-host serve` → `Hello` 握手（协议版本兼容才算就绪）。
/// 意外退出按退避重启（Host 每次重启都先走一遍 adoption run，它在已接管时什么都不做）。
public actor HostSupervisor {
    public enum Phase: Equatable, Sendable {
        case idle
        /// 正在接管 Swift 的主数据库（备份、演练、核对；数据多时要几分钟）。
        case adopting
        case starting
        case running(HostHandshake)
        /// Host 意外退出，第 attempt 次重启在 delay 秒之后。
        case restarting(attempt: Int, delay: TimeInterval, reason: String)
        /// 不再自动重试：程序不在包里、接管失败、版本不兼容、启动配置被拒绝。
        case failed(Failure)
        case stopped
    }

    public enum Failure: Equatable, Sendable {
        case missingExecutable(String)
        /// 接管失败（数据库保持接管前的状态）。detail 是 amai-host 给出的说明（没有内容）。
        case adoption(String)
        /// 数据库正被其他进程使用（另一个 Amai、进程内模式的 amai-mcp）。
        case databaseInUse
        case incompatible(HostHandshake)
        /// serve 以用法或配置错误（退出码 2）连续退出。
        case rejected(Int32)
    }

    public struct Executables: Sendable, Equatable {
        public var host: URL
        public var inference: URL?
        public init(host: URL, inference: URL?) {
            self.host = host
            self.inference = inference
        }

        /// 包里的两个程序（`Contents/MacOS`，与 App 同一个版本）。推理服务不在包里（开发构建）时为 nil。
        public static func bundled(in bundle: Bundle = .main) -> Executables {
            let dir = bundle.bundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let inference = dir.appendingPathComponent("amai-inference")
            return Executables(
                host: dir.appendingPathComponent("amai-host"),
                inference: FileManager.default.isExecutableFile(atPath: inference.path) ? inference : nil
            )
        }
    }

    public struct Configuration: Sendable {
        public var layout: ManagedHostLayout
        public var executables: Executables
        /// Swift 应用的数据根目录（config.json、index/）与 Markdown 记忆目录：接管时备份与导入用。
        public var swiftRoot: URL
        public var memoryDirectory: URL
        public var clientVersion: String
        public var restart = RestartPolicy()
        /// 启动之后多久还握不上手就当作失败（杀掉重启）。接管不算在内。
        public var readinessTimeout: TimeInterval = 60
        /// 凭据存在 Host 数据目录里的文件中，不进系统钥匙串（隔离的验证实例用）。
        public var secretsInFile = false
        /// Host 在系统钥匙串里的服务名前缀（`AMAI_HOST_KEYRING_PREFIX`）。nil 时用 Host 的缺省 `com.amai.host`（正式安装）；
        /// 开发变体传 `com.amai.host.dev`（`AmaiInstance.hostKeyringPrefix`），不读写正式安装的 Host 凭据。
        public var hostKeyringPrefix: String?
        /// 子进程的环境（缺省：本进程的环境，去掉 AMAI_HOST_* 与 AMAI_INFERENCE_*）。
        public var environment: [String: String]
        /// 本次进程不运行记忆生成（`serve --memory-generation=off`；验证用）。
        public var memoryGenerationOff = false
        /// Host 在监管它的进程消失后自行退出（`serve --exit-with-parent`）。只给测试用：测试进程被杀时不留下 Host。
        /// App 不设（缺省 false）：App 监管的 Host 的生命周期不因此改变。
        public var exitWithParent = false

        public init(layout: ManagedHostLayout, executables: Executables, swiftRoot: URL, memoryDirectory: URL, clientVersion: String) {
            self.layout = layout
            self.executables = executables
            self.swiftRoot = swiftRoot
            self.memoryDirectory = memoryDirectory
            self.clientVersion = clientVersion
            environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_HOST_") && !$0.key.hasPrefix("AMAI_INFERENCE_") }
        }
    }

    public nonisolated let configuration: Configuration
    public private(set) var phase: Phase = .idle {
        didSet { if phase != oldValue { onPhase(phase) } }
    }

    private let onPhase: @Sendable (Phase) -> Void
    private var host: Child?
    private var inference: Child?
    private var hostAttempts = 0
    private var inferenceAttempts = 0
    private var rejectedExits = 0
    private var stopping = false
    private var restartTask: Task<Void, Never>?
    private var inferenceRestartTask: Task<Void, Never>?
    private var readinessTask: Task<Void, Never>?
    /// 给同步的收尾（`terminateNow`）用：当前子进程的进程号。
    private let pids = PIDBox()
    /// 运行期间持有的 `supervisor.lock`（flock）：告诉 `amai-host mcp --start-host` App 在，不要另起按需的 Host。
    private var supervisorLock: Int32 = -1
    /// serve 因为数据目录的锁在别人手里（退出码 3）连续退出的次数。
    private var lockHeldExits = 0

    public init(configuration: Configuration, onPhase: @escaping @Sendable (Phase) -> Void = { _ in }) {
        self.configuration = configuration
        self.onPhase = onPhase
    }

    // MARK: 启动与停止

    public func start() async {
        guard !stopping, host == nil, case .idle = phase else { return }
        let layout = configuration.layout
        guard FileManager.default.isExecutableFile(atPath: configuration.executables.host.path) else {
            phase = .failed(.missingExecutable(configuration.executables.host.path))
            return
        }
        do {
            for dir in [layout.dataDirectory, layout.runDirectory, layout.logDirectory] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try layout.prepareSocketDirectory()
            if !FileManager.default.fileExists(atPath: layout.hostConfigFile.path) {
                // 空的启动配置：Host 不去读缺省位置（Amai-Host/host.toml）里不相干的配置；用户可以在这里加 listen 等项。
                try Data("# amai-host 的启动配置（App 启动 Host 时用）。见 host/cmd/amai-host/config.go。\n".utf8)
                    .write(to: layout.hostConfigFile, options: .atomic)
            }
        } catch {
            phase = .failed(.adoption("cannot prepare \(layout.runDirectory.path): \(error)"))
            return
        }
        acquireSupervisorLock()
        await reapOrphans()
        if configuration.executables.inference != nil {
            startInference()
        }
        await startHost()
    }

    /// 退出 App、重新启动、升级之前：SIGTERM，等它们优雅关闭（Host 有 20 秒的总时限），到期 SIGKILL。
    public func stop(timeout: TimeInterval = 25) async {
        stopping = true
        restartTask?.cancel()
        inferenceRestartTask?.cancel()
        readinessTask?.cancel()
        let children = [host, inference].compactMap { $0 }
        for child in children where child.process.isRunning { child.process.terminate() }
        let deadline = Date().addingTimeInterval(timeout)
        while children.contains(where: { $0.process.isRunning }), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        for child in children where child.process.isRunning { kill(child.process.processIdentifier, SIGKILL) }
        host = nil
        inference = nil
        pids.clear()
        removePIDFiles()
        releaseSupervisorLock()
        // /tmp 下的短 socket 目录：Host 与推理服务退出时删掉了各自的 socket，空了就不留。
        if configuration.layout.socketDirectory.path.hasPrefix("/tmp/") {
            rmdir(configuration.layout.socketDirectory.path)
        }
        phase = .stopped
    }

    /// App 正在被终止、来不及异步收尾时（willTerminate）：给子进程发 SIGTERM，不等待。
    public nonisolated func terminateNow() {
        for pid in pids.all() { kill(pid, SIGTERM) }
    }

    // MARK: 推理服务

    private func startInference() {
        guard !stopping, let executable = configuration.executables.inference else { return }
        let layout = configuration.layout
        do {
            try Self.writeToken(to: layout.inferenceTokenFile)
            unlink(layout.inferenceSocketPath)
            let child = try Child.launch(
                executable: executable,
                arguments: ["--socket", layout.inferenceSocketPath, "--token-file", layout.inferenceTokenFile.path],
                environment: configuration.environment,
                log: layout.logDirectory.appendingPathComponent("inference.log"),
                pidFile: layout.runDirectory.appendingPathComponent("inference.pid")
            ) { [weak self] status, reason in
                Task { await self?.inferenceExited(status: status, reason: reason) }
            }
            inference = child
            pids.set(.inference, child.process.processIdentifier)
        } catch {
            scheduleInferenceRestart()
        }
    }

    private func inferenceExited(status: Int32, reason: Process.TerminationReason) {
        guard let child = inference else { return }
        inference = nil
        pids.set(.inference, nil)
        guard !stopping else { return }
        if Date().timeIntervalSince(child.startedAt) >= configuration.restart.stableAfter { inferenceAttempts = 0 }
        scheduleInferenceRestart()
    }

    private func scheduleInferenceRestart() {
        inferenceAttempts += 1
        let delay = configuration.restart.delay(forAttempt: inferenceAttempts)
        inferenceRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.startInference()
        }
    }

    // MARK: Host

    private func startHost() async {
        guard !stopping else { return }
        let layout = configuration.layout
        // 按需启动的 Host（App 不在时 amai-mcp 起的）还在：让它完全退出、放开数据目录的锁，之后才接管与启动自己的。
        await retireOnDemandHost()
        // 每次启动之前都走一遍接管：第一次接管 Swift 的数据库；之后已是 Host 持有时立即返回；上一次中途被杀时先恢复再接管。
        phase = .adopting
        switch await runAdoption() {
        case .ok:
            break
        case .inUse:
            phase = .failed(.databaseInUse)
            return
        case .failed(let detail):
            phase = .failed(.adoption(detail))
            return
        }
        guard !stopping else { return }
        phase = .starting
        // 备份目录不显式传：Host 取缺省的 `<数据目录>-backups`（`Amai/store-backups`），只表示位置。显式给出会让定时备份
        // 缺省开启（独立形态的语义）；一体形态下定时备份默认关闭，开关在 Host 的设置表里（docs/host-client-architecture.md §11.4）。
        var arguments = [
            "serve", "--config", layout.hostConfigFile.path, "--data-dir", layout.dataDirectory.path,
            "--socket", layout.hostSocketPath, "--listen", "off",
        ]
        if configuration.memoryGenerationOff { arguments.append("--memory-generation=off") }
        if configuration.exitWithParent { arguments.append("--exit-with-parent") }
        var environment = configuration.environment
        if configuration.executables.inference != nil {
            environment["AMAI_HOST_INFERENCE"] = "unix:" + layout.inferenceSocketPath
            environment["AMAI_HOST_INFERENCE_TOKEN_FILE"] = layout.inferenceTokenFile.path
        }
        if configuration.secretsInFile { environment["AMAI_HOST_SECRETS"] = "file" }
        if let prefix = configuration.hostKeyringPrefix { environment["AMAI_HOST_KEYRING_PREFIX"] = prefix }
        do {
            let child = try Child.launch(
                executable: configuration.executables.host, arguments: arguments, environment: environment,
                log: layout.logDirectory.appendingPathComponent("host.log"),
                pidFile: layout.runDirectory.appendingPathComponent("host.pid")
            ) { [weak self] status, reason in
                Task { await self?.hostExited(status: status, reason: reason) }
            }
            host = child
            pids.set(.host, child.process.processIdentifier)
            readinessTask = Task { [weak self] in await self?.awaitReadiness(child) }
        } catch {
            scheduleHostRestart(reason: "launch: \(error)")
        }
    }

    private func awaitReadiness(_ child: Child) async {
        let client = HostClient(
            configuration: .init(socketPath: configuration.layout.hostSocketPath, defaultTimeout: 5),
            authenticator: LocalTokenAuthenticator(dataDirectory: configuration.layout.dataDirectory)
        )
        let deadline = Date().addingTimeInterval(configuration.readinessTimeout)
        while !Task.isCancelled, child.process.isRunning, Date() < deadline {
            if let handshake = try? await client.hello(clientName: "Amai", clientVersion: configuration.clientVersion, timeout: 2) {
                guard host === child else { return }
                if handshake.isCompatible(clientProtocol: client.configuration.protocolVersion) {
                    rejectedExits = 0
                    lockHeldExits = 0
                    phase = .running(handshake)
                } else {
                    // 版本不兼容：不重启（重启也一样），停掉它，界面说明。
                    phase = .failed(.incompatible(handshake))
                    stopping = true
                    child.process.terminate()
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard !Task.isCancelled, host === child, child.process.isRunning else { return }
        // 起来了但一直握不上手：杀掉，按崩溃处理。
        child.process.terminate()
    }

    private func hostExited(status: Int32, reason: Process.TerminationReason) {
        guard let child = host else { return }
        host = nil
        pids.set(.host, nil)
        readinessTask?.cancel()
        guard !stopping else { return }
        if Date().timeIntervalSince(child.startedAt) >= configuration.restart.stableAfter { hostAttempts = 0 }
        if reason == .exit, status == Self.lockHeldExitStatus {
            // 数据目录的锁在别的进程手里（多半是刚刚起来的按需 Host）：让它退出，马上再试；一直拿不到就报告数据库被占用。
            lockHeldExits += 1
            if lockHeldExits > 10 {
                phase = .failed(.databaseInUse)
                return
            }
            restartTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                await self?.startHost()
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
        let description = reason == .uncaughtSignal ? "signal \(status)" : "exit \(status)"
        scheduleHostRestart(reason: description)
    }

    private func scheduleHostRestart(reason: String) {
        hostAttempts += 1
        let delay = configuration.restart.delay(forAttempt: hostAttempts)
        phase = .restarting(attempt: hostAttempts, delay: delay, reason: reason)
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.startHost()
        }
    }

    // MARK: 接管

    enum AdoptionResult: Equatable { case ok, inUse, failed(String) }

    /// `amai-host adoption run --json`。数据库正被别人使用时（App 自己刚关上数据库、还没放开）稍等重试几次。
    private func runAdoption() async -> AdoptionResult {
        let layout = configuration.layout
        let arguments = [
            "adoption", "run", "--data-dir", layout.dataDirectory.path, "--swift-root", configuration.swiftRoot.path,
            "--memory-dir", configuration.memoryDirectory.path, "--json",
        ]
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            guard !stopping else { return .failed("stopped") }
            let result = await Self.runToCompletion(
                executable: configuration.executables.host, arguments: arguments, environment: configuration.environment,
                log: layout.logDirectory.appendingPathComponent("host.log")
            )
            switch result {
            case .success(let output) where output.status == 0:
                return .ok
            case .success(let output) where output.status == Self.lockHeldExitStatus:
                // 锁在别人手里：按需启动的 Host 就让它退出，再试。
                await retireOnDemandHost()
                continue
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

    // MARK: 按需启动的 Host 与数据目录的锁

    /// `amai-host serve` 与 `adoption` 拿不到数据目录的锁（`<数据目录>/host.lock` 的 flock）时的退出码。
    static let lockHeldExitStatus: Int32 = 3

    private func acquireSupervisorLock() {
        guard supervisorLock < 0 else { return }
        let fd = open(configuration.layout.supervisorLockFile.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return }
        // amai-mcp 的探测会短暂地拿一下这把锁：等一会儿再试。另一个 App 实例持有它时不强求（那个实例的 Host 自己处理）。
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

    /// 数据目录里的运行信息说这是按需启动的 Host（`on_demand`）、进程还在、而且确实是 amai-host（包里的那一份，或名字是 amai-host）时：SIGTERM，等它退出
    ///（宽限 25 秒，之后 SIGKILL），再等数据目录的锁放开。不是按需的 Host（另一个 App 的）不碰。
    func retireOnDemandHost() async {
        let dataDirectory = configuration.layout.dataDirectory
        guard let data = try? Data(contentsOf: dataDirectory.appendingPathComponent("host.json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              info["on_demand"] as? Bool == true,
              let pid = (info["pid"] as? NSNumber).map({ pid_t($0.int32Value) }), pid > 1, kill(pid, 0) == 0,
              let executable = Self.executablePath(of: pid),
              executable == configuration.executables.host.resolvingSymlinksInPath().path
                || URL(fileURLWithPath: executable).lastPathComponent == "amai-host"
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
    private func reapOrphans() async {
        let layout = configuration.layout
        let candidates: [(URL, URL?)] = [
            (layout.runDirectory.appendingPathComponent("host.pid"), configuration.executables.host),
            (layout.runDirectory.appendingPathComponent("inference.pid"), configuration.executables.inference),
        ]
        for (pidFile, executable) in candidates {
            defer { try? FileManager.default.removeItem(at: pidFile) }
            guard let executable,
                  let text = try? String(contentsOf: pidFile, encoding: .utf8),
                  let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1,
                  Self.executablePath(of: pid) == executable.resolvingSymlinksInPath().path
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
        for name in ["host.pid", "inference.pid"] {
            try? FileManager.default.removeItem(at: configuration.layout.runDirectory.appendingPathComponent(name))
        }
    }

    /// 推理服务的令牌：每次启动重新生成，只有当前用户可读（amai-inference 拒绝权限更宽的文件）。
    static func writeToken(to url: URL) throws {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw POSIXError(.EIO) }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw POSIXError(.EIO)
        }
        guard rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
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

/// 子进程的 stderr 日志：追加写；启动时超过上限就把旧的改名为 .1（只留一份）。Host 与推理服务的日志按设计不含内容。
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
    enum Slot { case host, inference }
    private let lock = NSLock()
    private var values: [Slot: pid_t] = [:]
    func set(_ slot: Slot, _ pid: pid_t?) { lock.withLock { values[slot] = pid } }
    func clear() { lock.withLock { values.removeAll() } }
    func all() -> [pid_t] { lock.withLock { Array(values.values) } }
}
