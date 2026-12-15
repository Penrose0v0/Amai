import AmaiBenchmark
import Foundation
import Testing

// amai-mcp 换成 Host 的薄转发（docs/host-client-architecture.md §8.7）：开关打开时，外部客户端里配置的 `amai-mcp --client <名称>`
// 把进程换成 `amai-host mcp`，按这个客户端的令牌连 Host 的对外 MCP。这里起一个正式构建的 Host 与构建好的 amai-mcp，
// 用三种客户端的收发验证：旧版规范（initialize 握手）、2026-07-28（server/discover，每个请求在 _meta 里带版本），
// 以及 OpenAI Secure MCP Tunnel 的情形——同一个 stdio 子进程收到 server/discover 与重复的 initialize
//（eval/experiments/E22-mcp-tunnel-compat）。任何一条响应都不能是错误。
//
// 需要 go（构建 amai-host）与已经构建的 amai-mcp（`swift build --product amai-mcp`；`swift test` 会构建它）。

enum MCPTestSupport {
    /// 构建产物里的 amai-mcp。
    static var amaiMCP: URL? {
        let build = HostTestSupport.repository.appendingPathComponent(".build", isDirectory: true)
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("amai-mcp"),
            build.appendingPathComponent("debug/amai-mcp"),
            build.appendingPathComponent("arm64-apple-macosx/debug/amai-mcp"),
        ] + Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("amai-mcp") }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static var available: Bool { HostTestSupport.goAvailable && amaiMCP != nil }
}

/// 一个 stdio MCP 子进程：一行一条 JSON-RPC 消息。
final class StdioMCPClient: @unchecked Sendable {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var stderrText = Data()

    init(executable: URL, arguments: [String], environment: [String: String]) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            self.lock.withLock { self.buffer.append(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            self.lock.withLock { self.stderrText.append(data) }
        }
        try process.run()
    }

    func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        input.fileHandleForWriting.write(data)
    }

    /// 读到 id 对应的那条响应（跳过通知）。
    func response(id: Int, timeout: TimeInterval = 30) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let line: Data? = lock.withLock {
                guard let newline = buffer.firstIndex(of: 0x0A) else { return nil }
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            guard let line else {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if (object["id"] as? Int) == id { return object }
        }
        let stderr = lock.withLock { String(decoding: stderrText, as: UTF8.self) }
        throw HostDriverError.startFailed("no response to \(id); stderr: \(stderr)")
    }

    func request(id: Int, _ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        return try response(id: id)
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
    }
}

@Suite("amai-mcp forwards to the Host", .serialized, .enabled(if: MCPTestSupport.available, "needs go and a built amai-mcp"))
struct HostMCPForwardingTests {
    static let newVersion = "2026-07-28"
    static var meta: [String: Any] {
        [
            "io.modelcontextprotocol/protocolVersion": newVersion,
            "io.modelcontextprotocol/clientInfo": ["name": "amai-test", "version": "1"],
            "io.modelcontextprotocol/clientCapabilities": [String: Any](),
        ]
    }

    /// 起 Host（正式构建，MCP 开着），给客户端 `client` 签发令牌，放在约定的位置；返回启动 amai-mcp 用的环境。
    static func start(client: String) async throws -> (AdoptedHost, [String: String]) {
        let host = try await AdoptedHost(copying: nil)
        try host.command(["settings"], ["--mcp", "on"])
        let tokens = host.dataDirectory.appendingPathComponent("mcp-tokens", isDirectory: true)
        try FileManager.default.createDirectory(at: tokens, withIntermediateDirectories: true)
        try host.command(["mcp-token", "issue"], ["--client", client, "--out", tokens.appendingPathComponent("\(client).token").path])
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_") }
        environment["AMAI_HOST_READ_PATH"] = "1"
        environment["AMAI_HOST_DATA_DIR"] = host.dataDirectory.path
        environment["AMAI_HOST_BIN"] = host.binary.path
        return (host, environment)
    }

    static func expectResult(_ response: [String: Any], _ label: String) -> [String: Any] {
        #expect(response["error"] == nil, "\(label): \(response)")
        return response["result"] as? [String: Any] ?? [:]
    }

    static func toolNames(_ result: [String: Any]) -> [String] {
        (result["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    @Test("the OpenAI tunnel sequence on one stdio process: discover, initialize, tools, initialize again")
    func tunnel() async throws {
        let (host, environment) = try await Self.start(client: "chatgpt")
        defer { host.stop() }
        let mcp = try StdioMCPClient(executable: try #require(MCPTestSupport.amaiMCP), arguments: ["--client", "chatgpt"], environment: environment)
        defer { mcp.stop() }
        for round in 0..<2 {
            let base = round * 10
            let discovered = Self.expectResult(try mcp.request(id: base + 1, "server/discover", ["_meta": Self.meta]), "discover")
            #expect(discovered["supportedVersions"] != nil)
            let initialized = Self.expectResult(try mcp.request(id: base + 2, "initialize", [
                "protocolVersion": "2025-11-25", "capabilities": [String: Any](), "clientInfo": ["name": "tunnel", "version": "1"],
            ]), "initialize")
            #expect(initialized["protocolVersion"] as? String == "2025-11-25")
            try mcp.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
            let tools = Self.expectResult(try mcp.request(id: base + 3, "tools/list"), "tools/list")
            #expect(Self.toolNames(tools).contains("search_memory"))
            _ = Self.expectResult(try mcp.request(id: base + 4, "initialize", [
                "protocolVersion": "2025-11-25", "capabilities": [String: Any](), "clientInfo": ["name": "tunnel", "version": "1"],
            ]), "initialize again")
            let again = Self.expectResult(try mcp.request(id: base + 5, "tools/list"), "tools/list again")
            #expect(Self.toolNames(again) == Self.toolNames(tools))
        }
        let call = Self.expectResult(try mcp.request(id: 99, "tools/call", ["name": "search_memory", "arguments": ["query": "Stripe"]]), "tools/call")
        #expect(call["content"] != nil)
    }

    @Test("an old-spec client (initialize handshake) and a 2026-07-28 client (server/discover)")
    func bothSpecVersions() async throws {
        let (host, environment) = try await Self.start(client: "desktop")
        defer { host.stop() }
        let binary = try #require(MCPTestSupport.amaiMCP)

        for version in ["2025-06-18", "2025-11-25"] {
            let old = try StdioMCPClient(executable: binary, arguments: ["--client", "desktop"], environment: environment)
            defer { old.stop() }
            let initialized = Self.expectResult(try old.request(id: 1, "initialize", [
                "protocolVersion": version, "capabilities": [String: Any](), "clientInfo": ["name": "old", "version": "1"],
            ]), "initialize \(version)")
            #expect(initialized["protocolVersion"] as? String == version)
            try old.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
            #expect(Self.toolNames(Self.expectResult(try old.request(id: 2, "tools/list"), "tools/list")).contains("search_memory"))
            _ = Self.expectResult(try old.request(id: 3, "tools/call", ["name": "search_memory", "arguments": ["query": "plan"]]), "tools/call")
        }

        let new = try StdioMCPClient(executable: binary, arguments: ["--client", "desktop"], environment: environment)
        defer { new.stop() }
        let discovered = Self.expectResult(try new.request(id: 1, "server/discover", ["_meta": Self.meta]), "discover")
        let versions = discovered["supportedVersions"] as? [String] ?? []
        #expect(!versions.isEmpty)
        if versions.contains(Self.newVersion) {
            // Host 支持 2026-07-28：之后的请求各自在 _meta 里带版本，不握手。
            #expect(Self.toolNames(Self.expectResult(try new.request(id: 2, "tools/list", ["_meta": Self.meta]), "tools/list")).contains("search_memory"))
            _ = Self.expectResult(try new.request(id: 3, "tools/call", [
                "name": "search_memory", "arguments": ["query": "plan"], "_meta": Self.meta,
            ]), "tools/call")
        } else {
            // 没有共同的新版本：按规范退回 initialize。
            _ = Self.expectResult(try new.request(id: 2, "initialize", [
                "protocolVersion": versions[0], "capabilities": [String: Any](), "clientInfo": ["name": "new", "version": "1"],
            ]), "fallback initialize")
        }
    }

    @Test("with the switch on but no token for the client, amai-mcp refuses instead of opening the database itself")
    func missingToken() async throws {
        let (host, environment) = try await Self.start(client: "known")
        defer { host.stop() }
        let mcp = try StdioMCPClient(executable: try #require(MCPTestSupport.amaiMCP), arguments: ["--client", "unknown"], environment: environment)
        mcp.process.waitUntilExit()
        #expect(mcp.process.terminationStatus == 2)
    }
}
