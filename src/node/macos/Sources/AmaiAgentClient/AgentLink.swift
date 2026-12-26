import AmaiCore
import Foundation

/// 与 Agent 的常驻连接：一个客户端一条，所有会话共用（docs/api.md「对话」）。断了就重连，发生的事按先后交出去。
///
/// 一轮属于 Agent，不属于连接：断线期间它继续执行，重新连上时 `hello` 带着到目前为止发生的事。
public actor AgentLink {
    public enum Status: Sendable, Equatable {
        case stopped
        /// 正在连接。`failure` 是上一次失败的原因；第一次连接时为 nil。
        case connecting(failure: AgentError?)
        case connected(AgentSettings)
    }

    public enum Event: Sendable, Equatable {
        case status(Status)
        /// 刚连上。之后的事件都接在它后面。
        case hello(AgentHello)
        case event(AgentEvent)
    }

    public struct Timing: Sendable {
        /// 依次等待多久再重连；最后一个一直用下去。
        public var backoff: [Duration] = [.milliseconds(300), .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)]
        /// 连着的时候隔多久确认一次对方还在，以及等多久没有回应算断开。
        public var check: Duration = .seconds(20)
        public var patience: TimeInterval = 8

        public init() {}
    }

    public nonisolated let events: AsyncStream<Event>
    public nonisolated let client: AgentClient
    private let output: AsyncStream<Event>.Continuation
    private let timing: Timing
    private let log = AmaiLog.logger("agent")

    private var loop: Task<Void, Never>?
    private var pause: Task<Void, Never>?
    private var socket: AgentSocket?

    public init(client: AgentClient, timing: Timing = Timing()) {
        self.client = client
        self.timing = timing
        (events, output) = AsyncStream.makeStream()
    }

    deinit { output.finish() }

    public func start() {
        guard loop == nil else { return }
        loop = Task { await self.run() }
    }

    /// 断开，不再重连。之后可以再次 `start`。
    public func stop() async {
        guard let loop else { return }
        loop.cancel()
        await loop.value
        self.loop = nil
    }

    /// 不等了：没有连上就现在重试，连着就现在确认对方还在（面板打开、从睡眠中醒来时）。
    public func retryNow() {
        pause?.cancel()
    }

    /// 发出一个请求。抛出 `notConnected` 时一定没有发出；抛出别的错误时不知道有没有到达，要等重新连上再看。
    public func send(_ request: AgentRequest) async throws {
        guard let socket else { throw AgentError.notConnected }
        try await socket.send(request)
    }

    private func run() async {
        var failures = 0
        output.yield(.status(.connecting(failure: nil)))
        while !Task.isCancelled {
            var failure = AgentError.unreachable("closed")
            do {
                try await connect { failures = 0 }
            } catch let error as AgentError {
                failure = error
            } catch {
                failure = .unreachable("\(type(of: error))")
            }
            socket = nil
            guard !Task.isCancelled else { break }
            log.info("agent connection ended: \(Self.reason(failure), privacy: .public)")
            output.yield(.status(.connecting(failure: failure)))
            // 重新配对之前重试多半没有用，但移除可能只是换了数据目录：放慢，不放弃。
            let hopeless = failure == .unauthorized || failure == .identityMismatch
            await wait(hopeless ? timing.backoff.last! : timing.backoff[min(failures, timing.backoff.count - 1)])
            failures += 1
        }
        output.yield(.status(.stopped))
    }

    /// 连上并一直收到断开为止。
    private func connect(connected: () -> Void) async throws {
        // 先问设置：界面要用，而且普通请求能说清连不上的原因（令牌无效、证书不对），WebSocket 的握手不能。
        let settings = try await client.settings()
        let socket = try AgentSocket(endpoint: client.endpoint, path: "/v1/stream")
        defer { socket.close() }
        try await socket.open()
        guard case .hello(let hello) = try await Deadline.run(
            seconds: timing.patience, timeoutError: { AgentError.unreachable("no greeting") },
            { try await socket.receive(AgentStreamMessage.self) }
        ) else { throw AgentError.malformed("no greeting") }
        self.socket = socket
        connected()
        log.info("agent connected")
        output.yield(.status(.connected(settings)))
        output.yield(.hello(hello))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.receive(from: socket) }
            group.addTask { try await self.watch(socket) }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func receive(from socket: AgentSocket) async throws {
        while let message = try await socket.receive(AgentStreamMessage.self) {
            if case .event(let event) = message { output.yield(.event(event)) }
        }
    }

    /// 对方不声不响地消失（拔网线、睡眠）时尽快发现。
    private func watch(_ socket: AgentSocket) async throws {
        while !Task.isCancelled {
            await wait(timing.check)
            try Task.checkCancellation()
            try await socket.ping(timeout: timing.patience)
        }
    }

    private func wait(_ duration: Duration) async {
        let pause = Task { _ = try? await Deadline.sleep(for: duration) }
        self.pause = pause
        await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
        self.pause = nil
    }

    /// 日志里的原因：只有类别。
    private static func reason(_ error: AgentError) -> String {
        switch error {
        case .unreachable: "unreachable"
        case .identityMismatch: "another certificate"
        case .unauthorized: "unauthorized"
        case .refused(let problem): "refused (\(problem.code))"
        case .malformed(let what): "malformed \(what)"
        case .notConnected, .invalidAddress, .notVerified: "\(error)"
        }
    }
}
