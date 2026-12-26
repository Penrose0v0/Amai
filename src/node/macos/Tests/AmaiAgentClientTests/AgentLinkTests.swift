@testable import AmaiAgentClient
import AmaiHubClient
import Foundation
import Testing

@Suite("与真实的 amai-agent", .enabled(if: AgentServer.available), .timeLimit(.minutes(2)))
struct AgentLinkTests {
    private func open(_ client: AgentClient) async -> (AgentLink, Recorder) {
        var timing = AgentLink.Timing()
        timing.backoff = [.milliseconds(100), .milliseconds(300)]
        let link = AgentLink(client: client, timing: timing)
        let recorder = Recorder(link)
        await link.start()
        return (link, recorder)
    }

    @Test("开始、恢复、中断、重新生成、删除会话")
    func conversation() async throws {
        let server = try AgentServer()
        let (link, seen) = await open(server.client)
        let settings = try await seen.connected()
        #expect(settings.defaultBackend == "one" && settings.backends.contains { $0.name == "two" } && !settings.machine.isEmpty)

        let session = try await link.client.createSession()
        try await link.send(.prompt(session: session.id, text: "你好", context: "Active app: Preview"))
        var turn = try await seen.turn(session.id)
        #expect(turn.prompt == "你好" && turn.text == "echo: 你好" && turn.message?.status == "complete" && turn.problem == nil)
        // 上下文只到模型那里，不进保存的消息。
        try await link.send(.prompt(session: session.id, text: "SEEN Active app: Preview"))
        turn = try await seen.turn(session.id)
        #expect(turn.text == "yes")
        try await link.send(.prompt(session: session.id, text: "LOOK", images: [AgentImage(mime: "image/jpeg", data: Data([1, 2, 3]))]))
        turn = try await seen.turn(session.id)
        #expect(turn.text == "sees image/jpeg of 3 bytes")

        try await link.send(.prompt(session: session.id, text: "SLEEP"))
        _ = try await seen.until("start") { if case .event(let event) = $0, case .started = event.kind { true } else { nil } }
        try await link.send(.prompt(session: session.id, text: "another"))
        let refused = try await seen.until("refusal") { if case .event(let event) = $0, case .rejected(let problem) = event.kind { problem } else { nil } }
        #expect(refused.code == "busy")
        try await link.send(.cancel(session: session.id))
        turn = try await seen.turn(session.id)
        #expect(turn.problem?.code == "canceled")
        try await link.send(.prompt(session: session.id, text: "again", retry: true))
        turn = try await seen.turn(session.id)
        #expect(turn.text == "echo: again")

        let messages = try await link.client.messages(in: session.id)
        #expect(messages.map(\.text) == ["你好", "echo: 你好", "SEEN Active app: Preview", "yes", "LOOK", "sees image/jpeg of 3 bytes", "again", "echo: again"])
        let listed = try await link.client.sessions()
        #expect(listed.first?.id == session.id && listed.first?.title == "你好")
        try await link.client.deleteSession(session.id)
        await #expect(throws: AgentError.refused(AgentProblem(code: "not_found", message: "session \"\(session.id)\": not found"))) {
            try await link.client.messages(in: session.id)
        }
        await link.stop()
    }

    @Test("工具的状态与批准")
    func approvals() async throws {
        let server = try AgentServer()
        let (link, seen) = await open(server.client)
        _ = try await seen.connected()
        let session = try await link.client.createSession()
        for (answer, text) in [(AgentAnswer.once, "run allowed"), (.deny, "run refused"), (.session, "run allowed")] {
            try await link.send(.prompt(session: session.id, text: "RUN touch x"))
            let approval = try await seen.approval()
            #expect(approval.title == "touch x" && approval.kind == "execute" && approval.grant.contains("touch x") && approval.expires > Date())
            try await link.send(.answer(approval: approval.id, answer))
            let turn = try await seen.turn(session.id)
            #expect(turn.text == text && turn.approvals.isEmpty)
        }
        // 刚才允许了本会话，不再询问。
        try await link.send(.prompt(session: session.id, text: "RUN touch x"))
        let turn = try await seen.turn(session.id)
        #expect(turn.text == "run allowed")
        #expect(turn.tools.map(\.status) == [.completed] && turn.tools.first?.title == "touch x")
        await link.stop()
    }

    @Test("断开期间继续执行，重新连上后接着看；Agent 重启后自动连上")
    func reconnecting() async throws {
        let server = try AgentServer()
        let (first, before) = await open(server.client)
        _ = try await before.connected()
        let session = try await first.client.createSession()
        try await first.send(.prompt(session: session.id, text: "RUN make"))
        _ = try await before.approval()
        let (second, after) = await open(server.client)
        let hello = try await after.until("hello") { if case .hello(let hello) = $0 { hello } else { nil } }
        await first.stop()
        let resumed = AgentTurn(try #require(hello.running[session.id]))
        #expect(resumed.prompt == "RUN make" && resumed.isRunning)
        try await second.send(.answer(approval: try #require(resumed.approvals.first).id, .once))
        #expect(try await after.turn(session.id).text == "run allowed")
        await #expect(throws: AgentError.notConnected) { try await first.send(.cancel(session: session.id)) }

        server.stop()
        _ = try await after.until("loss") { if case .status(.connecting(failure: .some(.unreachable))) = $0 { true } else { nil } }
        await #expect(throws: AgentError.notConnected) { try await second.send(.prompt(session: session.id, text: "x")) }
        try server.start()
        _ = try await after.connected()
        #expect(try await second.client.messages(in: session.id).last?.text == "run allowed")

        // 令牌换了（数据目录重建）：说清楚原因，换回来之后自己恢复。
        let file = server.home.appendingPathComponent("credentials/api-token")
        let token = try String(contentsOf: file, encoding: .utf8)
        await second.stop()
        try "not-the-token-of-this-agent".write(to: file, atomically: true, encoding: .utf8)
        await second.start()
        _ = try await after.until("refusal") { if case .status(.connecting(failure: .some(.unauthorized))) = $0 { true } else { nil } }
        try token.write(to: file, atomically: true, encoding: .utf8)
        _ = try await after.connected()
        await second.stop()
    }

    @Test("改设置后 Agent 重新开始，连接自己恢复")
    func settings() async throws {
        let server = try AgentServer()
        let (link, seen) = await open(server.client)
        _ = try await seen.connected()
        try await link.client.change(AgentSettingsChange(defaultBackend: "two"))
        #expect(try await seen.connected().defaultBackend == "two")
        #expect(try await link.client.createSession().backend == "two")
        #expect(try await link.client.amai() == AgentAmaiState(enabled: false, tools: [], error: nil))
        await #expect(throws: AgentError.self) { try await link.client.change(AgentSettingsChange(defaultBackend: "nonsense")) }
        await link.stop()
    }

    @Test("经 TLS 与另一台机器上的 Agent 配对；只认配对时的证书，移除后失效")
    func pairing() async throws {
        let server = try AgentServer()
        let (local, _) = await open(server.client)
        while (try? await server.client.settings()) == nil { try await Task.sleep(for: .milliseconds(50)) }
        await #expect(throws: AgentError.invalidAddress) { _ = try await AgentPairing.request(address: "no spaces allowed", deviceName: "x") }

        let pairing = try await AgentPairing.request(address: "127.0.0.1:\(server.remotePort)", deviceName: "测试 Mac")
        struct Shown: Decodable { var name: String; var code: String }
        let shown: [Shown] = try await server.client.call("GET", "/v1/pairing")
        let code = try #require(shown.first { $0.name == "测试 Mac" }).code
        #expect(try await pairing.complete(code: "0000-0000") == .wrongCode(attemptsLeft: 2))
        guard case .paired(let address, let token) = try await pairing.complete(code: code.lowercased().replacing("-", with: " ")) else {
            Issue.record("not paired"); return
        }
        #expect(address.port == server.remotePort && pairing.expiresAt > Date())
        await #expect(throws: AgentError.self) { try await pairing.complete(code: code) }

        let (link, seen) = await open(AgentClient(endpoint: .remote(address, token: token)))
        #expect(try await seen.connected().fingerprint == address.fingerprint)
        let session = try await link.client.createSession()
        try await link.send(.prompt(session: session.id, text: "from afar"))
        #expect(try await seen.turn(session.id).text == "echo: from afar")

        let other = try #require(RemoteHubAddress(address: address.text, fingerprint: String(repeating: "ab", count: 32)))
        await #expect(throws: AgentError.identityMismatch) { try await AgentClient(endpoint: .remote(other, token: token)).settings() }

        struct Client: Decodable { var id: String }
        let clients: [Client] = try await server.client.call("GET", "/v1/clients")
        _ = try await server.client.exchange("DELETE", "/v1/clients/\(try #require(clients.first).id)")
        await #expect(throws: AgentError.unauthorized) { try await link.client.sessions() }
        await link.stop()
        await local.stop()
    }
}
