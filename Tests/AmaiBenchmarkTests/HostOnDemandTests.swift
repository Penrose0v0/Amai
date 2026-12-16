import AmaiBenchmark
import AmaiHostClient
import AmaiHostReadPath
import AmaiHostSupervisor
import Darwin
import Foundation
import Testing

// App 不在时的对外 MCP（docs/host-client-architecture.md §8.8）：真实的 amai-mcp（一体形态）在连不上 Host 时按需起一个只读的
// Host（`serve --memory-generation=off --exit-when-idle`）；App 的监管者启动时让它退出、等锁放开，再起自己的 Host。
//
// 每个测试都在后台反复用 lsof 看主数据库被哪些进程打开着，断言任何时刻至多一个；记忆生成看 Host 的状态接口
//（按需的 Host 不运行，App 的 Host 运行）。数据根目录用 `AMAI_SUPPORT_DIR` 指到临时目录，HOME 也指过去：不碰真实的数据。
// 不启动推理服务、没有模型与 Key：App 的 Host 的记忆生成只能写占位时间线，不调用任何模型。

@Suite("On-demand host for MCP while the app is not running", .serialized, .enabled(if: MCPTestSupport.available, "needs go and a built amai-mcp"))
struct HostOnDemandTests {
    /// 一份隔离的一体形态：数据根目录、App 的布局、令牌、启动 amai-mcp 与监管者的配置。
    final class Rig: @unchecked Sendable {
        let root: URL
        let layout: ManagedHostLayout
        let binary: URL
        let environment: [String: String]
        let database: String

        init() throws {
            var template = Array("/tmp/amai-od-XXXXXX".utf8CString)
            guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
            root = URL(fileURLWithPath: String(cString: made), isDirectory: true)
            layout = ManagedHostLayout(supportRoot: root.appendingPathComponent("Amai", isDirectory: true))
            binary = try HostTestSupport.build(tags: [])
            database = layout.dataDirectory.appendingPathComponent("amai.sqlite").path
            var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_") }
            let home = root.appendingPathComponent("home", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            env["HOME"] = home.path
            env["CFFIXED_USER_HOME"] = home.path
            env["AMAI_HOST_READ_PATH"] = "1"
            env["AMAI_HOST_LAUNCH"] = "managed"
            env["AMAI_SUPPORT_DIR"] = layout.supportRoot.path
            env["AMAI_HOST_BIN"] = binary.path
            env["AMAI_MCP_HOST_IDLE"] = "3s"
            env["AMAI_HOST_SECRETS"] = "file"
            env["AMAI_HOST_BACKUP_DIR"] = "off"
            environment = env
        }

        func supervisor(memoryGeneration: Bool, phases: Phases) -> HostSupervisor {
            var configuration = HostSupervisor.Configuration(
                layout: layout, executables: .init(host: binary, inference: nil), swiftRoot: layout.supportRoot,
                memoryDirectory: root.appendingPathComponent("memory", isDirectory: true), clientVersion: "test"
            )
            configuration.environment = environment.filter { !$0.key.hasPrefix("AMAI_HOST_") }
            configuration.environment["AMAI_HOST_BACKUP_DIR"] = "off"
            configuration.secretsInFile = true
            configuration.memoryGenerationOff = !memoryGeneration
            configuration.exitWithParent = true
            configuration.restart.delays = [0.2, 0.5]
            return HostSupervisor(configuration: configuration) { phases.append($0) }
        }

        /// amai-host 的本机命令（经运行中的 Host）。
        func command(_ arguments: [String]) throws {
            let run = Process()
            run.executableURL = binary
            run.arguments = arguments + ["--data-dir", layout.dataDirectory.path, "--socket", layout.hostSocketPath, "--config", layout.hostConfigFile.path]
            run.environment = environment.filter { !$0.key.hasPrefix("AMAI_HOST_") }
            let err = Pipe()
            run.standardError = err
            run.standardOutput = FileHandle.nullDevice
            try run.run()
            let message = err.fileHandleForReading.readDataToEndOfFile()
            run.waitUntilExit()
            guard run.terminationStatus == 0 else { throw HostDriverError.startFailed(String(decoding: message, as: UTF8.self)) }
        }

        func mcp() throws -> StdioMCPClient {
            try StdioMCPClient(executable: try #require(MCPTestSupport.amaiMCP), arguments: ["--client", "agent"], environment: environment)
        }

        func readPath() -> HostReadPath {
            HostReadPath(client: HostClient(
                configuration: .init(socketPath: layout.hostSocketPath, defaultTimeout: 5),
                authenticator: LocalTokenAuthenticator(dataDirectory: layout.dataDirectory)
            ))
        }

        /// 运行信息（host.json）：进程号与是否按需启动。
        func runtime() -> (pid: pid_t, onDemand: Bool)? {
            guard let data = try? Data(contentsOf: layout.dataDirectory.appendingPathComponent("host.json")),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = (object["pid"] as? NSNumber)?.int32Value, kill(pid, 0) == 0
            else { return nil }
            return (pid, object["on_demand"] as? Bool ?? false)
        }

        /// 现在打开着主数据库的进程（lsof）。
        func holders() -> Set<pid_t> {
            let run = Process()
            run.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            run.arguments = ["-t", "--", database]
            let out = Pipe()
            run.standardOutput = out
            run.standardError = FileHandle.nullDevice
            guard (try? run.run()) != nil else { return [] }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            run.waitUntilExit()
            return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) })
        }

        /// 数据目录的锁有没有被持有（试着拿一下就放开）。
        func lockHeld() -> Bool {
            let fd = open(layout.dataDirectory.appendingPathComponent("host.lock").path, O_RDWR)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                flock(fd, LOCK_UN)
                return false
            }
            return true
        }

        /// 记忆生成：Host 状态里的开关与是否在运行（按需的 Host 不运行）。
        func memoryGenerationActive() async -> Bool? {
            guard let status = try? await readPath().status() else { return nil }
            // 按需启动的 Host 以 --memory-generation=off 运行：running 恒为 false、不设引擎可用性。
            return status.memoryGeneration.running || status.memoryGeneration.engineReadiness != .unspecified
        }

        func cleanup() {
            // 留下的按需 Host（测试失败时）：按运行信息结束它。
            if let runtime = runtime() { kill(runtime.pid, SIGKILL) }
            try? FileManager.default.removeItem(at: root)
        }
    }

    final class Phases: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [HostSupervisor.Phase] = []
        func append(_ phase: HostSupervisor.Phase) { lock.withLock { values.append(phase) } }
        var last: HostSupervisor.Phase? { lock.withLock { values.last } }
        var all: [HostSupervisor.Phase] { lock.withLock { values } }
        var isRunning: Bool { if case .running = last { true } else { false } }
    }

    /// 后台反复看主数据库被几个进程打开着，记下最大值与出现过的进程。
    final class Sampler: @unchecked Sendable {
        private let lock = NSLock()
        private var maxHolders = 0
        private var seen: Set<pid_t> = []
        private var task: Task<Void, Never>?

        init(_ rig: Rig) {
            task = Task.detached { [weak self] in
                while !Task.isCancelled {
                    let holders = rig.holders()
                    self?.lock.withLock {
                        self?.maxHolders = max(self?.maxHolders ?? 0, holders.count)
                        self?.seen.formUnion(holders)
                    }
                    try? await Task.sleep(nanoseconds: 30_000_000)
                }
            }
        }

        func stop() -> (max: Int, seen: Set<pid_t>) {
            task?.cancel()
            return lock.withLock { (maxHolders, seen) }
        }
    }

    static func wait(_ timeout: TimeInterval = 60, until condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return await condition()
    }

    /// 发一个请求；拿到错误（交接中的可重试错误）就重发一次。返回出现过的错误数。
    static func call(_ mcp: StdioMCPClient, id: inout Int, _ method: String, _ params: [String: Any] = [:]) throws -> Int {
        var errors = 0
        for _ in 0..<3 {
            id += 1
            let response = try mcp.request(id: id, method, params)
            if response["error"] == nil { return errors }
            errors += 1
        }
        Issue.record("\(method) kept failing")
        return errors
    }

    static func initialize(_ mcp: StdioMCPClient, id: inout Int) throws {
        _ = try call(mcp, id: &id, "initialize", [
            "protocolVersion": "2025-11-25", "capabilities": [String: Any](), "clientInfo": ["name": "on-demand", "version": "1"],
        ])
        try mcp.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    /// 先由 App 的 Host 建好库（全新安装）、打开对外 MCP、给客户端 agent 签发令牌，然后停掉。
    static func prepare(_ rig: Rig) async throws {
        let phases = Phases()
        let supervisor = rig.supervisor(memoryGeneration: false, phases: phases)
        await supervisor.start()
        #expect(await wait { phases.isRunning }, "\(phases.all)")
        try rig.command(["settings", "--mcp", "on"])
        let tokens = rig.layout.dataDirectory.appendingPathComponent("mcp-tokens", isDirectory: true)
        try FileManager.default.createDirectory(at: tokens, withIntermediateDirectories: true)
        try rig.command(["mcp-token", "issue", "--client", "agent", "--out", tokens.appendingPathComponent("agent.token").path])
        await supervisor.stop()
        #expect(!rig.lockHeld())
    }

    @Test("without the app an MCP call starts a read-only host that exits when idle; the app takes over; quitting the app hands back")
    func lifecycle() async throws {
        let rig = try Rig()
        defer { rig.cleanup() }
        try await Self.prepare(rig)
        let sampler = Sampler(rig)
        var id = 0

        // 1. App 不在：MCP 调用成功，起来的是按需的 Host（不运行记忆生成）；客户端退出后它空闲到期、自行退出，锁放开。
        var mcp = try rig.mcp()
        try Self.initialize(mcp, id: &id)
        #expect(try Self.call(mcp, id: &id, "tools/list") == 0)
        let onDemand = try #require(rig.runtime())
        #expect(onDemand.onDemand)
        #expect(rig.lockHeld())
        #expect(rig.holders() == [onDemand.pid])
        #expect(await rig.memoryGenerationActive() == false)
        mcp.stop()
        #expect(await Self.wait(30) { kill(onDemand.pid, 0) != 0 }, "the on-demand host did not exit when idle")
        #expect(!rig.lockHeld())

        // 2. 按需的 Host 正在服务时 App 启动：它被叫退出，App 起自己的 Host；客户端至多看到一次可重试的错误。
        mcp = try rig.mcp()
        try Self.initialize(mcp, id: &id)
        let second = try #require(rig.runtime())
        #expect(second.onDemand)
        let phases = Phases()
        let supervisor = rig.supervisor(memoryGeneration: true, phases: phases)
        await supervisor.start()
        #expect(await Self.wait { phases.isRunning }, "\(phases.all)")
        #expect(kill(second.pid, 0) != 0, "the on-demand host is still running")
        let appHost = try #require(rig.runtime())
        #expect(!appHost.onDemand)
        #expect(try Self.call(mcp, id: &id, "tools/list") <= 1)
        #expect(rig.holders() == [appHost.pid])
        #expect(await Self.wait(20) { await rig.memoryGenerationActive() == true }, "the app's host does not run memory generation")

        // 4. 退出 App：它的 Host 退出；之后的 MCP 调用再次按需起 Host。
        await supervisor.stop()
        #expect(kill(appHost.pid, 0) != 0)
        #expect(try Self.call(mcp, id: &id, "tools/list") <= 1)
        let third = try #require(rig.runtime())
        #expect(third.onDemand && third.pid != appHost.pid)
        #expect(rig.holders() == [third.pid])
        #expect(await rig.memoryGenerationActive() == false)

        // 6. kill -9 按需的 Host：锁随进程放开，App 立即接手。
        kill(third.pid, SIGKILL)
        #expect(await Self.wait(10) { !rig.lockHeld() })
        let again = Phases()
        let restarted = rig.supervisor(memoryGeneration: true, phases: again)
        let started = Date()
        await restarted.start()
        #expect(await Self.wait { again.isRunning }, "\(again.all)")
        #expect(Date().timeIntervalSince(started) < 30)
        let taken = try #require(rig.runtime())
        #expect(!taken.onDemand && rig.holders() == [taken.pid])
        #expect(try Self.call(mcp, id: &id, "tools/list") <= 1)
        mcp.stop()
        await restarted.stop()

        let observed = sampler.stop()
        #expect(observed.max <= 1, "two processes had the database open at once")
        // lsof 一次要几百毫秒，采样是稀疏的；每一阶段上面另有逐个的断言。
        #expect(observed.seen.count >= 2)
    }

    @Test("two amai-mcp clients and the app start together: one host in the end, the others connect to it")
    func concurrentStart() async throws {
        let rig = try Rig()
        defer { rig.cleanup() }
        try await Self.prepare(rig)
        let sampler = Sampler(rig)

        let phases = Phases()
        let supervisor = rig.supervisor(memoryGeneration: true, phases: phases)
        async let a = Task.detached { () throws -> Int in
            let mcp = try rig.mcp()
            defer { mcp.stop() }
            var id = 100
            try Self.initialize(mcp, id: &id)
            return try Self.call(mcp, id: &id, "tools/list")
        }.value
        async let b = Task.detached { () throws -> Int in
            let mcp = try rig.mcp()
            defer { mcp.stop() }
            var id = 200
            try Self.initialize(mcp, id: &id)
            return try Self.call(mcp, id: &id, "tools/list")
        }.value
        await supervisor.start()
        let errors = try await [a, b]
        #expect(await Self.wait { phases.isRunning }, "\(phases.all)")
        #expect(errors.allSatisfy { $0 <= 1 })
        // 最后只剩 App 的 Host 持有数据库与锁；记忆生成只在它那里。
        let host = try #require(rig.runtime())
        #expect(!host.onDemand)
        #expect(await Self.wait(10) { rig.holders() == [host.pid] })
        #expect(await Self.wait(20) { await rig.memoryGenerationActive() == true })
        // 新的客户端直接连到它，不再另起。
        let late = try rig.mcp()
        var id = 300
        try Self.initialize(late, id: &id)
        #expect(try Self.call(late, id: &id, "tools/list") == 0)
        #expect(rig.runtime()?.pid == host.pid)
        late.stop()
        await supervisor.stop()
        let observed = sampler.stop()
        #expect(observed.max <= 1, "two processes had the database open at once")
    }
}
