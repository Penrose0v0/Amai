@testable import AmaiAgentClient
import Darwin
import Foundation
import Testing

/// 真实的 amai-agent 进程，后端是它的模拟 Agent（mock-acp：确定的回答，不调用模型）。数据目录是临时的。
///
/// amai-agent 是另一个项目：`AMAI_AGENT_SOURCE` 指向它的源码，`AMAI_E2E_RUNTIME` 指向装好的 ACPX
///（缺省是源码里 `make e2e` 装好的那一份）。没有设置时这些测试跳过。
final class AgentServer: @unchecked Sendable {
    static let source = ProcessInfo.processInfo.environment["AMAI_AGENT_SOURCE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    static let available = source != nil

    let home: URL
    let port: UInt16
    let remotePort: UInt16
    private let root: URL
    private var process: Process?

    init() throws {
        root = URL(fileURLWithPath: "/tmp/amai-agent-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        home = root.appendingPathComponent("agent", isDirectory: true)
        port = try Self.freePort()
        remotePort = try Self.freePort()
        let bin = try Self.binaries()
        for directory in ["agent", "user", "mock"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let runtime = ProcessInfo.processInfo.environment["AMAI_E2E_RUNTIME"] ?? Self.source!.appendingPathComponent(".amai-agent/e2e/runtime").path
        try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent("runtime").path, withDestinationPath: runtime)
        let mock = bin.appendingPathComponent("mock-acp").path
        try """
        default_backend = "one"
        warm_ttl = "1s"
        [server]
        listen = "127.0.0.1:\(port)"
        remote = "127.0.0.1:\(remotePort)"
        [backends.one]
        argv = ["\(mock)", "one"]
        env = { MOCK_ACP_DIR = "\(root.path)/mock" }
        [backends.two]
        argv = ["\(mock)", "two"]
        env = { MOCK_ACP_DIR = "\(root.path)/mock" }
        """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try start()
    }

    deinit {
        stop()
        // ACPX 的后台进程过一会儿才退出，退出时还会写一次状态文件。
        let cleanup = Process()
        cleanup.executableURL = URL(fileURLWithPath: "/bin/sh")
        cleanup.arguments = ["-c", "sleep 4; rm -rf \"$0\"", root.path]
        try? cleanup.run()
    }

    var endpoint: AgentEndpoint { .local(port: port, tokenFile: home.appendingPathComponent("credentials/api-token")) }
    var client: AgentClient { AgentClient(endpoint: endpoint) }

    func start() throws {
        let process = Process()
        process.executableURL = try Self.binaries().appendingPathComponent("amai-agent")
        process.arguments = ["serve"]
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["AMAI_AGENT_HOME": home.path, "HOME": root.appendingPathComponent("user").path], uniquingKeysWith: { $1 }
        )
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
    }

    func stop() { end(SIGTERM) }
    /// 不给它收尾的机会。
    func crash() { end(SIGKILL) }

    private func end(_ signal: Int32) {
        guard let process else { return }
        kill(process.processIdentifier, signal)
        Self.wait(for: process)
        self.process = nil
    }

    /// 不用 `waitUntilExit`：它在并发测试的线程上转 RunLoop，进程已经退出时偶尔也不返回。
    private static func wait(for process: Process) {
        while process.isRunning { usleep(10_000) }
    }

    /// 停住：发给它的东西收下但不处理。
    func freeze() { if let process { kill(process.processIdentifier, SIGSTOP) } }
    func unfreeze() { if let process { kill(process.processIdentifier, SIGCONT) } }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var built: URL?

    private static func binaries() throws -> URL {
        try lock.withLock {
            if let built { return built }
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("amai-agent-bin-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["go", "build", "-o", out.path + "/", "./cmd/..."]
            process.currentDirectoryURL = source
            try process.run()
            wait(for: process)
            try #require(process.terminationStatus == 0, "go build failed")
            built = out
            return out
        }
    }

    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
                                  sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        try #require(ok)
        return UInt16(bigEndian: address.sin_port)
    }
}

/// 收着常驻连接交出来的东西，测试按需等到某一件。
actor Recorder {
    private var seen: [AgentLink.Event] = []

    init(_ link: AgentLink) {
        Task { [weak self] in
            for await event in link.events { await self?.add(event) }
        }
    }

    private func add(_ event: AgentLink.Event) { seen.append(event) }

    /// 取走到第一件符合的为止的全部事件，返回符合的那件给出的值。
    func until<T: Sendable>(_ what: String, seconds: Double = 20, _ match: @Sendable (AgentLink.Event) -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            for (index, event) in seen.enumerated() {
                if let value = match(event) {
                    seen.removeFirst(index + 1)
                    return value
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw AgentError.unreachable("timed out waiting for \(what); saw \(seen)")
    }

    func connected() async throws -> AgentSettings {
        try await until("connection") { if case .status(.connected(let settings)) = $0 { settings } else { nil } }
    }

    /// 这个会话的一轮，到结束为止。
    func turn(_ session: String) async throws -> AgentTurn {
        var turn = AgentTurn()
        while turn.isRunning {
            turn.apply(try await until("turn") { if case .event(let event) = $0, event.session == session { event.kind } else { nil } })
        }
        return turn
    }

    func approval() async throws -> AgentApproval {
        try await until("approval") { if case .event(let event) = $0, case .approval(let approval) = event.kind, approval.answer.isEmpty { approval } else { nil } }
    }
}
