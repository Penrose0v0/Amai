import AmaiCore
@testable import AmaiDeviceControl
import AmaiHubClient
import AmaiPerception
import Foundation
import Testing

// 设备操控的整条路径（ADR-0031），两种语言各自的正式代码：外部 Agent（amai-mcp，stdio）→ Hub 的 MCP → 授权与批准 →
// 这台 Mac 上的 Node（Attach 的流）→ 执行 → 结果。屏幕是假的，命令是真的（合成的，只写临时文件）。

/// 只读屏幕的替身：给出固定的焦点、屏幕文字与最近状态。
struct FakeLiveContext: LiveContextReading {
    var focusSnapshot = FocusSnapshot(appName: "Notes", bundleId: "com.apple.Notes", windowTitle: "Plan", selectedText: nil, accessibilityGranted: true)
    var text = "Quarterly plan\nfinish the Lumen sync"
    var recent: [RecentTextState] = []

    func focus() async -> FocusSnapshot { focusSnapshot }
    func screen(_ scope: ScreenScope, maxAge: TimeInterval, maxHeight: Int) async throws -> ScreenImage {
        throw LiveContextError.unavailable("no screen in tests")
    }
    func screenText(_ scope: ScreenScope, maxAge: TimeInterval) async throws -> String { text }
    func recentStates() async -> [RecentTextState] { recent }
}

@Suite("device control through a real hub", .serialized, .enabled(if: MCPTestSupport.available, "needs go and a built amai-mcp"))
struct HubDeviceControlTests {
    private static let agent = "external:mcp:amai-agent"

    private struct Case {
        let hub: AdoptedHub
        let client: HubClient
        let device: String
        let node: DeviceControlNode
        let mcp: StdioMCPClient

        func finish() async {
            mcp.stop()
            await node.stop()
            hub.stop()
        }
    }

    private static func start() async throws -> Case {
        let (hub, environment) = try await HubMCPForwardingTests.start(client: "amai-agent")
        // 与 App 相同的角色：既等待操作（sensor），也批准（owner）。
        let client = HubClient(configuration: .init(socketPath: hub.socket), authenticator: DeviceKeyAuthenticator(
            keyStore: InMemoryDeviceKeyStore(), enrollment: .localPairing(LocalTokenAuthenticator(dataDirectory: hub.dataDirectory)),
            deviceName: "This Mac", roles: DeviceKeyAuthenticator.localClientRoles
        ))
        var live = FakeLiveContext()
        live.text = "Quarterly plan\nmy password is hunter2"
        let screen = live
        let own = await OwnWindows()
        let device = MacDevice(
            live: screen, desktop: Desktop(.init(live: screen, privacy: { WindowPrivacyPolicy() }, ownWindows: own, isLocked: { false })),
            opener: Opener(workspace: SystemWorkspace()), commands: CommandRunner(), isLocked: { false }, canReadScreen: { true }, canInput: { false }
        )
        let node = DeviceControlNode(transport: HubDeviceControlTransport(client: client), device: device)
        await node.start()
        for _ in 0..<500 where await node.state != .attached { try await Task.sleep(for: .milliseconds(10)) }
        let caller = try #require(try await client.devices().first(where: \.isCaller))
        let mcp = try StdioMCPClient(executable: #require(MCPTestSupport.amaiMCP), arguments: ["--client", "amai-agent"], environment: environment)
        _ = try mcp.request(id: 1, "initialize", [
            "protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "tests", "version": "1"],
        ])
        try mcp.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return Case(hub: hub, client: client, device: caller.id, node: node, mcp: mcp)
    }

    private static func call(_ id: Int, _ tool: String, _ arguments: [String: Any] = [:]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
    }

    /// 工具返回的文字，以及是不是错误。
    private static func text(_ response: [String: Any]) throws -> (String, Bool) {
        let result = try #require(response["result"] as? [String: Any], "\(response)")
        let content = try #require(result["content"] as? [[String: Any]])
        return (content.compactMap { $0["text"] as? String }.joined(separator: "\n"), result["isError"] as? Bool ?? false)
    }

    @Test("grants, approvals, commands, cancellation and going offline")
    func everything() async throws {
        let c = try await Self.start()
        #expect(await c.node.state == .attached)

        // 配对与读取记忆的授权都不带来操控：什么工具也没有。
        #expect(!HubMCPForwardingTests.toolNames(try #require(try c.mcp.request(id: 2, "tools/list")["result"] as? [String: Any])).contains("run_command"))
        var state = try await c.client.deviceControl()
        #expect(state.attached == [c.device: [.view, .open, .command]] && state.grants.isEmpty)
        await #expect(throws: HubCallError.self) { try await c.client.setDeviceGrant(principal: Self.agent, device: c.device, .command, .allow) }
        try await c.client.setDeviceGrant(principal: Self.agent, device: c.device, .view, .allow)
        try await c.client.setDeviceGrant(principal: Self.agent, device: c.device, .command, .ask)
        state = try await c.client.deviceControl()
        #expect(state.mode(principal: Self.agent, device: c.device, .view) == .allow && state.mode(principal: Self.agent, device: c.device, .command) == .ask)
        #expect(state.mode(principal: Self.agent, device: c.device, .open) == nil)

        // 直接允许的：读取现在的画面，文字经过了设备上的闸门。
        var (text, failed) = try Self.text(try c.mcp.request(id: 3, "tools/call", ["name": "get_current_context", "arguments": [String: Any]()]))
        #expect(!failed && text.contains("Quarterly plan") && text.contains("Notes") && !text.contains("hunter2"))
        // 没有授权的能力：说得清楚。
        (text, failed) = try Self.text(try c.mcp.request(id: 4, "tools/call", ["name": "open_on_device", "arguments": ["application": "Finder"]]))
        #expect(failed, "\(text)")

        // 没有界面连着：要批准的一律拒绝。
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("amai-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        (text, failed) = try Self.text(try c.mcp.request(id: 5, "tools/call", ["name": "run_command", "arguments": ["command": "touch '\(marker.path)'"]]))
        #expect(failed && !FileManager.default.fileExists(atPath: marker.path), "\(text)")

        // 界面连着：看到完整的命令，批准之后执行；结果交回给 Agent。
        var approvals = c.client.watchDeviceApprovals().makeAsyncIterator()
        #expect(try await approvals.next() == HubDeviceApprovals())
        try c.mcp.send(Self.call(6, "run_command", ["command": "echo hello; echo oops >&2; exit 4", "working_directory": "/tmp"]))
        var pending = try #require(try await approvals.next()?.approvals.first)
        #expect(pending.action == .run(command: "echo hello; echo oops >&2; exit 4", directory: "/tmp") && pending.principal == Self.agent)
        #expect(pending.deviceId == c.device && pending.lease == nil && pending.expiresAt > Date())
        try await c.client.decideDeviceApproval(pending.id, .allowOnce)
        (text, failed) = try Self.text(try c.mcp.response(id: 6))
        #expect(!failed && text.contains("hello") && text.contains("oops") && text.contains("\"exit_code\" : 4"), "\(text)")
        // 已经办完的再答一次不算错。
        try await c.client.decideDeviceApproval(pending.id, .deny)

        // 拒绝。
        #expect(try await approvals.next()?.approvals.isEmpty == true)
        try c.mcp.send(Self.call(7, "run_command", ["command": "touch '\(marker.path)'"]))
        pending = try #require(try await approvals.next()?.approvals.first)
        try await c.client.decideDeviceApproval(pending.id, .deny)
        (text, failed) = try Self.text(try c.mcp.response(id: 7))
        #expect(failed && !FileManager.default.fileExists(atPath: marker.path), "\(text)")
        #expect(try await approvals.next()?.approvals.isEmpty == true)

        // Agent 中断正在执行的命令：进程随之结束。
        try c.mcp.send(Self.call(8, "run_command", ["command": "echo $$ > '\(marker.path)'; sleep 60"]))
        pending = try #require(try await approvals.next()?.approvals.first)
        try await c.client.decideDeviceApproval(pending.id, .allowOnce)
        var pid: pid_t?
        for _ in 0..<500 where pid == nil {
            try await Task.sleep(for: .milliseconds(10))
            pid = (try? String(contentsOf: marker, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let running = try #require(pid)
        #expect(kill(running, 0) == 0)
        try c.mcp.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 8]])
        for _ in 0..<500 where kill(running, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(running, 0) == -1)

        // 关掉这台设备上的开关：离线，操作不再到达。
        await c.node.stop()
        for _ in 0..<500 {
            if try await c.client.deviceControl().attached.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        (text, failed) = try Self.text(try c.mcp.request(id: 9, "tools/call", ["name": "get_current_context", "arguments": [String: Any]()]))
        #expect(failed, "\(text)")
        await c.finish()
    }
}
