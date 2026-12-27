import enum AmaiCore.Deadline
import Foundation
import Observation

/// 界面看到的 Agent：连着没有、它的设置、正在执行的各轮。由常驻连接上的事件累加得到。
@MainActor
@Observable
public final class AgentState {
    /// 一次等着回答的询问，来自任何会话。
    public struct Question: Identifiable, Sendable, Equatable {
        public var session: String
        public var approval: AgentApproval
        public var id: String { approval.id }
    }

    /// nil：没有启用。
    public private(set) var client: AgentClient?
    public private(set) var status = AgentLink.Status.stopped
    /// 最近一次连上时的设置；断开之后保留，界面仍然知道在等哪台机器。
    public private(set) var settings: AgentSettings?
    /// 正在执行的各轮，按会话。
    public private(set) var turns: [String: AgentTurn] = [:]

    @ObservationIgnored weak var conversation: AgentConversation?
    @ObservationIgnored private(set) var link: AgentLink?
    /// 连上过几次；每次连上、每开始或结束一轮，`changes` 加一。
    @ObservationIgnored private(set) var connections = 0
    @ObservationIgnored private(set) var changes = 0
    @ObservationIgnored private var reading: Task<Void, Never>?
    private let timing: AgentLink.Timing

    public init(timing: AgentLink.Timing = .init()) { self.timing = timing }

    public var isConnected: Bool { if case .connected = status { true } else { false } }

    public var questions: [Question] {
        turns.flatMap { session, turn in turn.approvals.map { Question(session: session, approval: $0) } }
            .sorted { $0.approval.expires < $1.approval.expires }
    }

    /// 改用另一个 Agent；nil 是停用。
    public func use(_ endpoint: AgentEndpoint?) {
        guard endpoint != client?.endpoint else { return }
        reading?.cancel()
        if let link { Task { await link.stop() } }
        link = nil
        client = endpoint.map(AgentClient.init)
        settings = nil
        turns = [:]
        status = .stopped
        conversation?.startNew()
        guard let client else { return }
        let link = AgentLink(client: client, timing: timing)
        self.link = link
        status = .connecting(failure: nil)
        reading = Task { [weak self] in
            for await event in link.events {
                guard let self, !Task.isCancelled else { return }
                self.handle(event)
            }
        }
        Task { await link.start() }
    }

    /// 没有连上就现在重试，连着就现在确认对方还在（面板打开、从睡眠中醒来时）。
    public func retryNow() {
        if let link { Task { await link.retryNow() } }
    }

    public func answer(_ question: Question, _ answer: AgentAnswer) async throws {
        try await send(.answer(approval: question.id, answer))
        // 决定会作为事件回来；先拿掉，免得按第二次。
        turns[question.session]?.approvals.removeAll { $0.id == question.id }
    }

    /// 改 Agent 的设置，等它以新设置重新开始、重新连上。有任务在执行时它拒绝（`busy`）。
    public func change(_ change: AgentSettingsChange) async throws {
        guard let client else { throw AgentError.notConnected }
        let before = connections
        try await client.change(change)
        let deadline = ContinuousClock.now + .seconds(20)
        while connections == before || !isConnected {
            guard ContinuousClock.now < deadline else { throw AgentError.unreachable("it did not come back") }
            try await Deadline.sleep(for: .milliseconds(50))
        }
    }

    /// 重新读取设置：在 Agent 那台机器上装好了执行层、登录了之后。
    public func refreshSettings() async throws {
        guard let client else { throw AgentError.notConnected }
        let fresh = try await client.settings()
        if self.client?.endpoint == client.endpoint { settings = fresh }
    }

    func send(_ request: AgentRequest) async throws {
        guard let link else { throw AgentError.notConnected }
        try await link.send(request)
    }

    /// 等到连上：刚从睡眠中醒来、刚改过设置时马上就好。等不到时抛出连不上的原因。
    func connected(within patience: Duration) async throws {
        guard !isConnected else { return }
        retryNow()
        let deadline = ContinuousClock.now + patience
        while !isConnected {
            guard client != nil else { throw AgentError.notConnected }
            let isLate = ContinuousClock.now >= deadline
            if case .connecting(let failure?) = status {
                // 这两种等也没有用，要重新配对。
                if isLate || failure == .unauthorized || failure == .identityMismatch { throw failure }
            }
            if isLate { throw AgentError.unreachable("timed out") }
            try await Deadline.sleep(for: .milliseconds(50))
        }
    }

    private func handle(_ event: AgentLink.Event) {
        switch event {
        case .status(let status):
            self.status = status
            if case .connected(let settings) = status {
                self.settings = settings
            } else {
                // 断开之后在这里答不了。还等着的，重新连上时会再说一遍。
                for id in turns.keys { turns[id]?.approvals = [] }
            }
        case .hello(let hello):
            connections += 1
            changes += 1
            turns = hello.running.mapValues(AgentTurn.init)
            conversation?.refresh()
        case .event(let event):
            switch event.kind {
            case .rejected(let problem):
                conversation?.rejected(event.session, problem)
                return
            case .started:
                changes += 1
                turns[event.session] = AgentTurn()
            case .done: changes += 1
            default: break
            }
            guard var turn = turns[event.session] else { return }
            turn.apply(event.kind)
            turns[event.session] = turn.isRunning ? turn : nil
            conversation?.update(event.session, turn)
        }
    }
}
