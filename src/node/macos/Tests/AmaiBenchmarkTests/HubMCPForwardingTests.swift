import AmaiBenchmark
import enum AmaiCore.AccessPrincipal
import enum AmaiCore.AccessScope
@testable import AmaiHubReadPath
import AmaiMemoryUI
import Foundation
import Testing

// amai-mcp 换成 Hub 的薄转发（docs/host-client-architecture.md §8.7）：开关打开时，外部客户端里配置的 `amai-mcp --client <名称>`
// 把进程换成 `amai-hub mcp`，按这个客户端的令牌连 Hub 的对外 MCP。这里起一个正式构建的 Hub 与构建好的 amai-mcp，
// 用三种客户端的收发验证：旧版规范（initialize 握手）、2026-07-28（server/discover，每个请求在 _meta 里带版本），
// 以及 OpenAI Secure MCP Tunnel 的情形——同一个 stdio 子进程收到 server/discover 与重复的 initialize
//（eval/experiments/E22-mcp-tunnel-compat）。任何一条响应都不能是错误。
//
// 需要 go（构建 amai-hub）与已经构建的 amai-mcp（`swift build --product amai-mcp`；`swift test` 会构建它）。

enum MCPTestSupport {
    /// 构建产物里的 amai-mcp。
    static var amaiMCP: URL? {
        let build = HubTestSupport.repository.appendingPathComponent(".build", isDirectory: true)
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("amai-mcp"),
            build.appendingPathComponent("debug/amai-mcp"),
            build.appendingPathComponent("arm64-apple-macosx/debug/amai-mcp"),
        ] + Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("amai-mcp") }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static var available: Bool { HubTestSupport.goAvailable && amaiMCP != nil }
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
        throw HubDriverError.startFailed("no response to \(id); stderr: \(stderr)")
    }

    func request(id: Int, _ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        return try response(id: id)
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        // 先给它一点时间按 stdin 结束自己退出，再 SIGTERM。不用 waitUntilExit：它在并发测试的线程上转 RunLoop，
        // 进程已经退出时偶尔也不返回。
        var deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate() }
        deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
    }
}

@Suite("amai-mcp forwards to the Hub", .serialized, .enabled(if: MCPTestSupport.available, "needs go and a built amai-mcp"))
struct HubMCPForwardingTests {
    static let newVersion = "2026-07-28"
    static var meta: [String: Any] {
        [
            "io.modelcontextprotocol/protocolVersion": newVersion,
            "io.modelcontextprotocol/clientInfo": ["name": "amai-test", "version": "1"],
            "io.modelcontextprotocol/clientCapabilities": [String: Any](),
        ]
    }

    /// 起 Hub（正式构建，MCP 开着），给客户端 `client` 签发令牌，放在约定的位置；返回启动 amai-mcp 用的环境。
    static func start(client: String) async throws -> (AdoptedHub, [String: String]) {
        let hub = try await AdoptedHub(copying: nil)
        try hub.command(["settings"], ["--mcp", "on"])
        let tokens = hub.dataDirectory.appendingPathComponent("mcp-tokens", isDirectory: true)
        try FileManager.default.createDirectory(at: tokens, withIntermediateDirectories: true)
        try hub.command(["mcp-token", "issue"], ["--client", client, "--out", tokens.appendingPathComponent("\(client).token").path])
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_") }
        environment["AMAI_HUB_DATA_DIR"] = hub.dataDirectory.path
        environment["AMAI_HUB_BIN"] = hub.binary.path
        return (hub, environment)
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
        let (hub, environment) = try await Self.start(client: "chatgpt")
        defer { hub.stop() }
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
        let (hub, environment) = try await Self.start(client: "desktop")
        defer { hub.stop() }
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
            // Hub 支持 2026-07-28：之后的请求各自在 _meta 里带版本，不握手。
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
        let (hub, environment) = try await Self.start(client: "known")
        defer { hub.stop() }
        let mcp = try StdioMCPClient(executable: try #require(MCPTestSupport.amaiMCP), arguments: ["--client", "unknown"], environment: environment)
        mcp.process.waitUntilExit()
        #expect(mcp.process.terminationStatus == 2)
    }

    /// 从 v0.3.x 接管过来的授权没有令牌：Hub 就绪之后的一步给每个有授权的 MCP 客户端补上令牌；已有可用令牌的不动，别的主体不签发。
    @Test("MCP clients whose grants came over without a token get one when the hub is ready")
    func tokensForGrantsWithoutOne() async throws {
        let hub = try await AdoptedHub(copying: nil)
        defer { hub.stop() }
        let readPath = hub.readPath()
        let tokens = HubMCPTokens(client: readPath.client, hubDataDirectory: hub.dataDirectory)
        // 直接写授权表（与接管搬过来的授权一样，不经设置页，所以没有令牌）。
        try await readPath.setGrant(principal: .external("mcp:carried"), scope: .memory("work"), level: .personal,
                                    sensitiveConfirmed: false, allowsImages: false)
        try await readPath.setGrant(principal: .external("mcp:carried"), scope: .activity, level: .personal,
                                    sensitiveConfirmed: false, allowsImages: false)
        try await readPath.setGrant(principal: .external("other-agent"), scope: .memory("work"), level: .shareable,
                                    sensitiveConfirmed: false, allowsImages: false)
        let file = tokens.file(for: "carried")
        #expect(!FileManager.default.fileExists(atPath: file.path))

        try await tokens.ensureTokens(forGrants: readPath.grants())
        let token = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!token.isEmpty)
        #expect(try await tokens.records().map(\.client) == ["carried"])

        // 再做一遍（下一次就绪）：令牌不变，Hub 上仍只有一个有效的令牌。
        try await tokens.ensureTokens(forGrants: readPath.grants())
        #expect(try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == token)
        #expect(try await tokens.records().filter { !$0.revoked }.count == 1)
    }

    /// 同一个 Hub 由几台设备上的 App 管理：每台设备只补签、替换自己名下的令牌（ADR-0026）。
    @Test("a device keeps, replaces or leaves MCP tokens according to the device they were issued to")
    func tokenPlanAcrossDevices() {
        typealias Record = HubMCPTokens.Record
        let here = Record(id: "1", client: "a", fingerprint: "f1")
        let laptop = Record(id: "2", client: "a", deviceId: "laptop", fingerprint: "f2")
        func plan(_ records: [Record], file: String? = nil, device: String? = nil, requested: Bool = false) -> HubMCPTokens.Plan {
            HubMCPTokens.plan(for: "a", records: records, fileFingerprint: file, deviceId: device, requested: requested)
        }
        // 手里的令牌还有效：不动（重新配对之后设备 ID 变了也一样）。
        #expect(plan([here, laptop], file: "f1") == .keep)
        #expect(plan([here, laptop], file: "f2", device: "laptop-again") == .keep)
        // 这个 Agent 在别的设备上：例行补签与用户授权都不动它。
        #expect(plan([laptop]) == .leaveToOtherDevice)
        #expect(plan([here], device: "laptop", requested: true) == .leaveToOtherDevice)
        // 文件里的已经失效：只替换自己名下的。
        #expect(plan([here, laptop], file: "gone") == .issue(replacing: ["1"]))
        #expect(plan([here, laptop], file: "gone", device: "laptop") == .issue(replacing: ["2"]))
        // 自己名下有、却没有文件：可能是用命令行签发、交给别的机器的。例行补签不动它，用户授权时另签一个。
        #expect(plan([here, laptop]) == .leaveToOtherDevice)
        #expect(plan([here, laptop], requested: true) == .issue(replacing: []))
        // 哪里都没有：Hub 所在的机器补签（接管过来的授权）；别的设备只在用户授权时签发。
        #expect(plan([]) == .issue(replacing: []))
        #expect(plan([], device: "laptop") == .leaveToOtherDevice)
        #expect(plan([], device: "laptop", requested: true) == .issue(replacing: []))
        // 几台设备共用的 Agent：每台各有自己的令牌。
        #expect(HubMCPTokens.plan(for: "a", records: [here], fileFingerprint: nil, deviceId: "laptop", requested: true, shared: true) == .issue(replacing: []))
        var revoked = here
        revoked.revoked = true
        #expect(plan([revoked], file: "f1") == .issue(replacing: []))
    }

    /// 令牌文件里的不再有效：补签一个，只吊销这台设备名下原来的。
    @Test("a stale token file is replaced")
    func replacesAStaleToken() async throws {
        let hub = try await AdoptedHub(copying: nil)
        defer { hub.stop() }
        let tokens = HubMCPTokens(client: hub.readPath().client, hubDataDirectory: hub.dataDirectory)
        try await tokens.ensureToken(for: "stale")
        let file = tokens.file(for: "stale")
        let first = try String(contentsOf: file, encoding: .utf8)
        #expect(try await tokens.records().map(\.fingerprint) == [tokens.fileFingerprint(for: "stale")])
        try "amai_mcp_stale\n".write(to: file, atomically: true, encoding: .utf8)
        try await tokens.ensureToken(for: "stale")
        #expect(try String(contentsOf: file, encoding: .utf8) != first)
        let records = try await tokens.records()
        #expect(records.map(\.revoked) == [true, false])
        #expect(records.last?.fingerprint == tokens.fileFingerprint(for: "stale"))
    }

    /// 用命令行签发、文件交给了另一台机器的令牌（docs/mcp.md）：App 每次就绪时不作废它，那边才不会突然连不上。
    @Test("a token without a file here keeps working: it may be in use on a machine without the app")
    func keepsATokenThatLeftThisMac() async throws {
        let hub = try await AdoptedHub(copying: nil)
        defer { hub.stop() }
        let readPath = hub.readPath()
        let tokens = HubMCPTokens(client: readPath.client, hubDataDirectory: hub.dataDirectory)
        _ = try await tokens.issue("elsewhere")
        try await readPath.setGrant(principal: .external("mcp:elsewhere"), scope: .memory("work"), level: .personal,
                                    sensitiveConfirmed: false, allowsImages: false)
        try await tokens.ensureTokens(forGrants: readPath.grants())
        #expect(try await tokens.records().map(\.revoked) == [false])
        #expect(!FileManager.default.fileExists(atPath: tokens.file(for: "elsewhere").path))
        // 用户在这台 Mac 上给同名的客户端授权：这里另有一个，那边的照常。
        try await tokens.ensureToken(for: "elsewhere")
        #expect(try await tokens.records().map(\.revoked) == [false, false])
        #expect(try await tokens.records().last?.fingerprint == tokens.fileFingerprint(for: "elsewhere"))
    }

    /// 开关打开时，隐私设置页里给 MCP 客户端加授权、撤销授权的操作经 Hub 签发与吊销令牌，令牌写在 amai-mcp 约定的位置。
    @Test("adding and revoking an MCP client in the privacy settings issues and revokes its hub token")
    func tokensFromTheSettingsPage() async throws {
        let hub = try await AdoptedHub(copying: nil)
        defer { hub.stop() }
        let readPath = hub.readPath()
        let tokens = HubMCPTokens(client: readPath.client, hubDataDirectory: hub.dataDirectory)
        try await tokens.enableMCP()
        let env = PrivacySettingsEnvironment.hub(readPath, mcpTokens: tokens)
        let client = "ui-client"
        let principal = AccessPrincipal.external("mcp:\(client)")
        let file = tokens.file(for: client)
        let fm = FileManager.default

        // 签发：加第一条授权时写出令牌文件（目录 0700，文件 0600）。
        try await env.setGrant(principal, .memory("work"), .personal, false, false)
        let token = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!token.isEmpty)
        #expect((try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect((try fm.attributesOfItem(atPath: tokens.directory.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        // 同一个客户端再加一个范围：令牌不变，Hub 上只有一个有效的令牌。
        try await env.setGrant(principal, .activity, .shareable, false, false)
        #expect(try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == token)
        #expect(try await tokens.records().filter { $0.client == client && !$0.revoked }.count == 1)
        // 别的主体（不是 MCP 客户端）不签发令牌。
        try await env.setGrant(.external("other-agent"), .memory("work"), .shareable, false, false)
        #expect(try await tokens.records().allSatisfy { $0.client == client })

        // 使用：外部客户端照旧用 `amai-mcp --client <名称>`，经 Hub 读到授权范围内的工具。
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AMAI_") }
        environment["AMAI_HUB_DATA_DIR"] = hub.dataDirectory.path
        environment["AMAI_HUB_BIN"] = hub.binary.path
        let binary = try #require(MCPTestSupport.amaiMCP)
        do {
            let mcp = try StdioMCPClient(executable: binary, arguments: ["--client", client], environment: environment)
            defer { mcp.stop() }
            _ = Self.expectResult(try mcp.request(id: 1, "initialize", [
                "protocolVersion": "2025-11-25", "capabilities": [String: Any](), "clientInfo": ["name": "ui", "version": "1"],
            ]), "initialize")
            try mcp.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
            #expect(Self.toolNames(Self.expectResult(try mcp.request(id: 2, "tools/list"), "tools/list")).contains("search_memory"))
            _ = Self.expectResult(try mcp.request(id: 3, "tools/call", ["name": "search_memory", "arguments": ["query": "plan"]]), "tools/call")
        }

        // 撤销一条授权：还有别的授权，令牌保留。
        try await env.removeGrant(principal, .activity)
        #expect(fm.fileExists(atPath: file.path))
        #expect(try await readPath.access(of: principal).ceilings == [.memory("work"): .personal])
        // 不再能读记忆，但还可以操控设备：令牌保留。
        let device = try #require(try await readPath.client.devices().first).id
        try await readPath.client.setDeviceGrant(principal: principal.identifier, device: device, .open, .ask)
        try await env.removeGrant(principal, .memory("work"))
        #expect(fm.fileExists(atPath: file.path))
        // 撤销最后一条：Hub 上的令牌吊销，文件删除。
        try await readPath.client.setDeviceGrant(principal: principal.identifier, device: device, .open, nil)
        try await env.removeGrant(principal, .memory("work"))
        #expect(!fm.fileExists(atPath: file.path))
        #expect(try await tokens.records().filter { $0.client == client && !$0.revoked }.isEmpty)
        // 吊销的令牌连不上 Hub（另存一份交给 amai-mcp）。
        let stale = hub.runtimeDirectory.appendingPathComponent("stale.token")
        try (token + "\n").write(to: stale, atomically: true, encoding: .utf8)
        var staleEnvironment = environment
        staleEnvironment["AMAI_MCP_TOKEN_FILE"] = stale.path
        let mcp = try StdioMCPClient(executable: binary, arguments: ["--client", client], environment: staleEnvironment)
        defer { mcp.stop() }
        try? mcp.send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": "2025-11-25", "capabilities": [String: Any](), "clientInfo": ["name": "ui", "version": "1"],
        ]])
        if let response = try? mcp.response(id: 1, timeout: 15) {
            #expect(response["error"] != nil, "a revoked token still works: \(response)")
        } else {
            mcp.process.waitUntilExit()
            #expect(mcp.process.terminationStatus != 0)
        }
        // 文件不在时（没有授权的客户端）amai-mcp 拒绝而不是退回进程内的实现。
        let missing = try StdioMCPClient(executable: binary, arguments: ["--client", client], environment: environment)
        missing.process.waitUntilExit()
        #expect(missing.process.terminationStatus == 2)
    }
}
