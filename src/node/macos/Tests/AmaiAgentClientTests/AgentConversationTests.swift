@testable import AmaiAgentClient
import Foundation
import Testing

@MainActor
@Suite("面板里的对话，与真实的 amai-agent", .enabled(if: AgentServer.available), .timeLimit(.minutes(2)))
struct AgentConversationTests {
    private static var timing: AgentLink.Timing {
        var timing = AgentLink.Timing()
        timing.backoff = [.milliseconds(100), .milliseconds(300)]
        timing.patience = 2
        return timing
    }

    @MainActor
    private struct Panel {
        let state: AgentState
        let conversation: AgentConversation

        init(_ server: AgentServer, patience: Duration = .seconds(15)) {
            state = AgentState(timing: timing)
            conversation = AgentConversation(state, patience: patience)
            state.use(server.endpoint)
        }

        var texts: [[String]] { conversation.exchanges.map { [$0.question, $0.answer] } }
        var statuses: [AgentConversation.Exchange.Status] { conversation.exchanges.map(\.status) }

        func ask(_ text: String, retry: Bool = false) async throws {
            try await conversation.send(text, retry: retry)
            try await idle()
        }

        func idle() async throws { try await until("idle") { !conversation.isBusy } }

        /// 从现在起不再自动重连，直到 `connect`。
        func disconnect() async throws {
            await state.link?.stop()
            try await until("disconnected") { !state.isConnected }
        }

        func connect() async throws {
            await state.link?.start()
            try await until("connected") { state.isConnected }
        }

        func until(_ what: String, _ condition: @MainActor () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(20)
            while !condition() {
                guard Date() < deadline else { throw AgentError.unreachable("timed out waiting for: \(what); \(conversation.exchanges)") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    @Test("提问、接着问、重新生成、恢复与新对话")
    func asking() async throws {
        let server = try AgentServer()
        let panel = Panel(server)
        let conversation = panel.conversation
        // Agent 还在启动：等它。
        try await conversation.send("SEEN Active app: Preview") {
            #expect(panel.statuses == [.sending])
            return .init(context: "Active app: Preview")
        }
        try await panel.idle()
        #expect(panel.texts == [["SEEN Active app: Preview", "yes"]] && panel.statuses == [.complete])
        try await panel.ask("second")
        #expect(panel.statuses == [.complete, .complete])
        let ids = conversation.exchanges.map(\.id)

        try await panel.ask("again", retry: true)
        #expect(panel.texts == [["SEEN Active app: Preview", "yes"], ["again", "echo: again"]])
        #expect(conversation.exchanges[0].id == ids[0] && conversation.exchanges[1].id != ids[1])

        let session = try #require(conversation.session)
        conversation.startNew()
        #expect(conversation.exchanges.isEmpty && conversation.session == nil)
        try await panel.ask("other")
        #expect(conversation.session?.id != session.id)
        try await conversation.open(session)
        #expect(panel.texts == [["SEEN Active app: Preview", "yes"], ["again", "echo: again"]] && panel.statuses == [.complete, .complete])

        // 停用之后什么都不剩，也发不出去。
        panel.state.use(nil)
        #expect(conversation.session == nil && panel.state.status == .stopped)
        await #expect(throws: AgentError.notConnected) { try await conversation.send("x") }
    }

    @Test("换到别的对话时，正在执行的一轮继续，回来接着看")
    func switching() async throws {
        let server = try AgentServer()
        let panel = Panel(server)
        let conversation = panel.conversation
        try await conversation.send("RUN make")
        let session = try #require(conversation.session)
        try await panel.until("question") { !panel.state.questions.isEmpty }
        conversation.startNew()
        #expect(!conversation.isBusy)
        try await panel.ask("meanwhile")
        #expect(panel.texts == [["meanwhile", "echo: meanwhile"]])

        try await conversation.open(session)
        #expect(panel.texts == [["RUN make", ""]] && panel.statuses == [.running])
        let question = try #require(panel.state.questions.first)
        #expect(question.session == session.id && question.approval.title == "make")
        try await panel.state.answer(question, .once)
        #expect(panel.state.questions.isEmpty)
        try await panel.idle()
        #expect(panel.texts == [["RUN make", "run allowed"]] && conversation.exchanges[0].tools.map(\.status) == [.completed])
    }

    @Test("中断：还没有发出的撤回，执行中的停下")
    func cancelling() async throws {
        let server = try AgentServer()
        let panel = Panel(server)
        let conversation = panel.conversation
        try await panel.ask("first")
        // 正在读取屏幕时按了停止。
        for retry in [false, true] {
            await #expect(throws: CancellationError.self) {
                try await conversation.send("second", retry: retry) {
                    #expect(panel.texts.last == ["second", ""] && panel.texts.count == (retry ? 1 : 2))
                    try! await conversation.cancel()
                    return .init()
                }
            }
            #expect(panel.texts == [["first", "echo: first"]] && !conversation.isBusy)
        }

        try await conversation.send("SLEEP")
        try await conversation.cancel()
        try await panel.idle()
        #expect(panel.statuses == [.complete, .interrupted])
        // 已经发出、还没有开始时按停止：开始之后马上中断。
        server.freeze()
        let sending = Task { try await conversation.send("SLEEP", retry: true) }
        try await panel.until("sent") { conversation.isBusy }
        try await Task.sleep(for: .milliseconds(200))
        try await conversation.cancel()
        server.unfreeze()
        try await sending.value
        try await panel.idle()
        #expect(panel.statuses == [.complete, .interrupted])
        try await panel.ask("after")
        #expect(panel.texts.last == ["after", "echo: after"])
    }

    @Test("断开：执行中的一轮重新连上后接着看；没有到的还给用户；到了的不会再发一次")
    func disconnecting() async throws {
        let server = try AgentServer()
        let panel = Panel(server)
        let conversation = panel.conversation
        try await panel.ask("first")
        let kept = conversation.exchanges[0].id
        try await conversation.send("RUN make")
        try await panel.until("question") { !panel.state.questions.isEmpty }
        // 有另一个客户端连着，询问不会因为这里断开而作废。
        let other = Panel(server)
        try await other.until("connected") { !other.state.questions.isEmpty }
        try await panel.disconnect()
        #expect(panel.state.questions.isEmpty && panel.statuses == [.complete, .running])
        try await panel.connect()
        try await panel.until("question again") { !panel.state.questions.isEmpty }
        try await panel.disconnect()
        try await other.state.answer(try #require(other.state.questions.first), .once)
        try await other.until("finished") { other.state.turns.isEmpty }
        try await panel.connect()
        try await panel.idle()
        #expect(panel.texts == [["first", "echo: first"], ["RUN make", "run allowed"]] && conversation.exchanges[0].id == kept)

        // 发出之后、得到确认之前断开；它已经到了 Agent 那里。
        server.freeze()
        var sending = Task { try await conversation.send("arrived") }
        try await Task.sleep(for: .milliseconds(200))
        await panel.state.link?.stop()
        server.unfreeze()
        try await Task.sleep(for: .milliseconds(200))
        try await panel.connect()
        try await sending.value
        try await panel.idle()
        #expect(panel.texts.suffix(2) == [["RUN make", "run allowed"], ["arrived", "echo: arrived"]])

        // 同样的时刻 Agent 没了：没有到。
        server.freeze()
        sending = Task { try await conversation.send("lost") }
        try await Task.sleep(for: .milliseconds(200))
        server.crash()
        try server.start()
        await #expect(throws: AgentError.unreachable("closed before it arrived")) { try await sending.value }
        #expect(panel.texts.last == ["arrived", "echo: arrived"] && !conversation.isBusy)

        // 执行到一半 Agent 没了：剩下问题，可以重新生成。
        try await conversation.send("RUN make")
        try await panel.until("question") { !panel.state.questions.isEmpty }
        server.crash()
        try server.start()
        try await panel.idle()
        #expect(panel.statuses.last == .interrupted && panel.texts.last?[0] == "RUN make")
        try await panel.ask("SEEN zebra", retry: true)
        #expect(panel.texts.suffix(2) == [["arrived", "echo: arrived"], ["SEEN zebra", "no"]])
    }

    @Test("改设置：Agent 重新开始之后已经是新的；执行中时拒绝")
    func changingSettings() async throws {
        let server = try AgentServer()
        let panel = Panel(server)
        try await panel.ask("first")
        #expect(panel.state.settings?.permissions == "approve-reads")
        try await panel.state.change(.init(defaultBackend: "two", permissions: "deny-all"))
        #expect(panel.state.isConnected && panel.state.settings?.permissions == "deny-all" && panel.state.settings?.defaultBackend == "two")
        // 对话接得下去。
        try await panel.ask("second")
        #expect(panel.texts == [["first", "echo: first"], ["second", "echo: second"]])

        try await panel.conversation.send("SLEEP")
        do {
            try await panel.state.change(.init(permissions: "approve-reads"))
            Issue.record("the settings changed under a running task")
        } catch AgentError.refused(let problem) {
            #expect(problem.code == "busy")
        }
        try await panel.state.refreshSettings()
        #expect(panel.state.settings?.permissions == "deny-all")
    }

    @Test("连不上：等一会儿，说清原因")
    func offline() async throws {
        let server = try AgentServer()
        let panel = Panel(server, patience: .milliseconds(400))
        try await panel.until("connected") { panel.state.isConnected }
        server.stop()
        try await panel.until("disconnected") { !panel.state.isConnected }
        await #expect(throws: AgentError.self) { try await panel.conversation.send("hello") }
        #expect(!panel.conversation.isBusy && panel.conversation.exchanges.isEmpty && panel.state.settings != nil)
        await #expect(throws: AgentError.notConnected) {
            try await panel.state.send(.cancel(session: "x"))
        }
    }

    @Test("别的客户端在同一段对话里执行、重新生成")
    func others() async throws {
        let server = try AgentServer()
        let mine = Panel(server), other = Panel(server)
        try await mine.ask("first")
        try await other.until("connected") { other.state.isConnected }
        try await other.conversation.open(try #require(mine.conversation.session))
        try await other.ask("second")
        try await mine.until("second") { mine.texts == [["first", "echo: first"], ["second", "echo: second"]] }
        try await other.ask("third", retry: true)
        try await mine.until("third") { mine.texts == [["first", "echo: first"], ["third", "echo: third"]] }

        try await other.conversation.send("SLEEP")
        try await mine.until("running") { mine.statuses.last == .running }
        // 正忙：这一条没有执行，那一轮还在。
        #expect(mine.conversation.isBusy)
        _ = try await mine.conversation.cancel()
        try await other.idle()
        #expect(other.statuses.last == .interrupted)
    }
}
