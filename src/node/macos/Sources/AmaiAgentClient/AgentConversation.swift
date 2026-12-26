import Foundation
import Observation

/// 面板里的一段对话。以 Agent 保存的消息为准，加上正在执行的一轮和还没有得到确认的一条。
///
/// 换到别的对话、断线都不影响正在执行的一轮：它属于 Agent。
@MainActor
@Observable
public final class AgentConversation {
    /// 一问一答。
    public struct Exchange: Identifiable, Sendable, Equatable {
        public enum Status: Sendable, Equatable {
            /// 还没有得到 Agent 的确认。
            case sending
            case running
            case complete
            /// 中断：有多少算多少。
            case interrupted
            /// 没有得到回答。
            case failed
        }

        public let id = UUID()
        public var question: String
        public var askedAt = Date()
        public var answer = ""
        public var status: Status
        public var sources: [AgentMemorySource] = []
        /// 工具调用与没有得到允许的操作。Agent 不保存它们：只有在这里看着执行的一轮才有。
        public var tools: [AgentTool] = []
        public var denied: [String] = []
        public var problem: AgentProblem?

        mutating func take(_ turn: AgentTurn) {
            answer = turn.text
            tools = turn.tools
            denied = turn.denied
            problem = turn.problem
            if turn.isRunning {
                status = .running
            } else if let message = turn.message {
                take(message)
            } else {
                status = turn.problem?.code == "canceled" ? .interrupted : .failed
            }
        }

        mutating func take(_ message: AgentMessage) {
            if message.role == "assistant" { answer = message.text }
            sources = message.sources ?? []
            status = switch message.status {
            case "complete": .complete
            case "failed": .failed
            default: .interrupted
            }
        }
    }

    /// 随问题一起交给模型、不保存的内容。
    public struct Attachment: Sendable, Equatable {
        public var context: String
        public var images: [AgentImage]

        public init(context: String = "", images: [AgentImage] = []) {
            self.context = context
            self.images = images
        }
    }

    /// 正在发送的一条。
    private final class Sending {
        let isRetry: Bool
        var isCancelled = false
        /// 已经发出，等 Agent 确认；从第几次连接发出的。
        var sent: (connection: Int, confirm: CheckedContinuation<Void, any Error>)?

        init(isRetry: Bool) { self.isRetry = isRetry }

        func settle(_ result: Result<Void, any Error>) {
            sent?.confirm.resume(with: result)
            sent = nil
        }
    }

    /// nil：还没有问过，第一次发送时创建。
    public private(set) var session: AgentSession?
    public private(set) var isLoading = false
    private var history: [Exchange] = []
    /// 正在发送或执行的一问一答，在 `history` 之后。
    private var current: Exchange?
    /// 正在重新生成：`history` 的最后一问一答将被替换。
    private var replacesLast = false
    @ObservationIgnored private var sending: Sending?

    private let state: AgentState
    private let patience: Duration

    /// - Parameter patience: 没有连上时，发送之前最多等多久。
    public init(_ state: AgentState, patience: Duration = .seconds(8)) {
        self.state = state
        self.patience = patience
        state.conversation = self
    }

    public var exchanges: [Exchange] {
        (replacesLast ? history.dropLast() : history[...]) + (current.map { [$0] } ?? [])
    }

    /// 正在发送或执行。
    public var isBusy: Bool { current != nil }

    // MARK: 切换对话

    public func startNew() { show(nil) }

    public func open(_ session: AgentSession) async throws {
        guard let client = state.client else { throw AgentError.notConnected }
        show(session)
        isLoading = true
        defer { if self.session?.id == session.id { isLoading = false } }
        try await reload(session.id, from: client)
    }

    private func show(_ session: AgentSession?) {
        // 正在发送的一条照样送到原来的对话里。
        sending?.settle(.success(()))
        sending = nil
        self.session = session
        history = []
        current = nil
        replacesLast = false
        isLoading = false
    }

    // MARK: 发送与中断

    /// 问一个问题，等到 Agent 开始执行。抛出错误时它没有被执行，界面把文字还给用户；`CancellationError` 是用户自己撤回的。
    /// - Parameters:
    ///   - retry: 替换最后一问一答。
    ///   - attach: 读取用户正在看的内容；这时问题已经显示出来。
    public func send(_ text: String, retry: Bool = false, attach: () async -> Attachment = { Attachment() }) async throws {
        guard let client = state.client, !isBusy else { throw AgentError.notConnected }
        let mine = Sending(isRetry: retry && !history.isEmpty)
        sending = mine
        current = Exchange(question: text, status: .sending)
        replacesLast = mine.isRetry
        var target = session?.id
        do {
            let attachment = await attach()
            try await state.connected(within: patience)
            if mine.isCancelled { throw CancellationError() }
            if target == nil {
                let created = try await client.createSession()
                target = created.id
                if sending === mine { session = created }
            }
            if mine.isCancelled { throw CancellationError() }
            let request = AgentRequest.prompt(session: target!, text: text, retry: mine.isRetry, context: attachment.context, images: attachment.images)
            guard sending === mine else { return try await state.send(request) }
            try await withCheckedThrowingContinuation { confirm in
                mine.sent = (state.connections, confirm)
                Task {
                    do {
                        try await state.send(request)
                    } catch AgentError.notConnected {
                        mine.settle(.failure(AgentError.notConnected))
                    } catch {
                        // 不知道到了没有：重新连上之后看 Agent 上有没有它。
                    }
                }
            }
        } catch {
            if sending === mine { withdraw() }
            throw error
        }
    }

    /// 中断正在执行的一轮。还没有交给 Agent 的问题直接撤回，返回它的文字。
    public func cancel() async throws -> String? {
        guard let current else { return nil }
        guard let sending else {
            if let session { try await state.send(.cancel(session: session.id)) }
            return nil
        }
        sending.isCancelled = true
        // 已经发出的，等它开始再中断。连接断了就不等：它要是到了，重新连上时会显示出来。
        guard sending.sent == nil || !state.isConnected else { return nil }
        withdraw()
        sending.settle(.failure(CancellationError()))
        return current.question
    }

    /// 没有执行的问题从对话里拿掉。别的客户端正在这段对话里执行时，显示那一轮。
    private func withdraw() {
        sending = nil
        current = nil
        replacesLast = false
        if let session, let turn = state.turns[session.id] { update(session.id, turn) }
    }

    // MARK: 来自连接的消息

    func update(_ id: String, _ turn: AgentTurn) {
        guard id == session?.id else { return }
        if let sending {
            // 不是这一条：别的客户端抢先了，这一条会被拒绝。
            guard sending.sent != nil, turn.prompt == current?.question else { return }
            begin(sending)
        }
        if current == nil { current = Exchange(question: turn.prompt, status: .running) }
        current?.take(turn)
        guard !turn.isRunning, let finished = current else { return }
        history.append(finished)
        current = nil
        // 以保存下来的为准：别的客户端可能重新生成了最后一轮，断开期间也可能漏了什么。
        refresh()
    }

    /// Agent 开始执行正在发送的这一条。
    private func begin(_ mine: Sending) {
        sending = nil
        if mine.isRetry, !history.isEmpty { history.removeLast() }
        replacesLast = false
        mine.settle(.success(()))
        if mine.isCancelled, let session { Task { try? await state.send(.cancel(session: session.id)) } }
    }

    func rejected(_ id: String, _ problem: AgentProblem) {
        guard id == session?.id else { return }
        sending?.settle(.failure(AgentError.refused(problem)))
    }

    /// 重新读取：断开期间可能执行完了、被别的客户端接着用了，或者刚才那一条根本没有到。
    func refresh() {
        guard let id = session?.id, let client = state.client else { return }
        Task {
            do {
                try await reload(id, from: client)
            } catch {
                if session?.id == id { unconfirmed?.settle(.failure(error)) }
            }
        }
    }

    /// 从已经断开的连接发出、还没有得到确认的一条。
    private var unconfirmed: Sending? {
        guard let sending, let sent = sending.sent, sent.connection < state.connections else { return nil }
        return sending
    }

    private func reload(_ id: String, from client: AgentClient) async throws {
        var seen: Int, messages: [AgentMessage]
        repeat {
            seen = state.changes
            messages = try await client.messages(in: id)
            guard session?.id == id else { return }
        } while seen != state.changes

        let turn = state.turns[id]
        var saved = Self.exchanges(messages)
        // 正在执行的一问由事件给出。
        if messages.last?.status == "pending", turn != nil || (sending != nil && unconfirmed == nil) { saved.removeLast() }
        for index in saved.indices where index < history.count {
            // 没有变的沿用原来的：标识不变，工具调用的记录也还在。
            if history[index].question == saved[index].question, history[index].answer == saved[index].answer { saved[index] = history[index] }
        }
        if let unconfirmed, let question = current?.question {
            let isSaved = saved.last?.question == question && saved.map(\.id) != history.map(\.id)
            guard isSaved || turn?.prompt == question else {
                return unconfirmed.settle(.failure(AgentError.unreachable("closed before it arrived")))
            }
            begin(unconfirmed)
        }
        history = saved
        guard sending == nil else { return }
        guard let turn else { return current = nil }
        if current?.question != turn.prompt { current = Exchange(question: turn.prompt, status: .running) }
        current?.take(turn)
    }

    private static func exchanges(_ messages: [AgentMessage]) -> [Exchange] {
        var out: [Exchange] = []
        for message in messages {
            if message.role == "user" { out.append(Exchange(question: message.text, askedAt: message.createdAt, status: .interrupted)) }
            if !out.isEmpty { out[out.count - 1].take(message) }
        }
        return out
    }
}
