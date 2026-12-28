import AmaiCore
import AmaiHubClient
import Foundation
import Network

/// 到 Agent 的一条 WebSocket（系统的 `NWProtocolWebSocket`）。对方的 ping 由系统回应。
final class AgentSocket: @unchecked Sendable {
    private let queue = DispatchQueue(label: "amai.agent.socket")
    private let connection: NWConnection
    private let pinned: PinnedTLS?

    init(endpoint: AgentEndpoint, path: String) throws {
        guard let url = endpoint.webSocketURL(path) else { throw AgentError.invalidAddress }
        let options = NWProtocolWebSocket.Options(.version13)
        options.autoReplyPing = true
        options.maximumMessageSize = 64 << 20
        options.setAdditionalHeaders([("Authorization", "Bearer \(try endpoint.token())")])
        pinned = endpoint.pinned()
        let parameters = pinned?.parameters(queue: queue) ?? .tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        connection = NWConnection(to: .url(url), using: parameters)
    }

    deinit { connection.cancel() }

    func open(timeout: TimeInterval = 10) async throws {
        try await Deadline.run(seconds: timeout, timeoutError: { AgentError.unreachable("timed out") }) { [self] in
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                    let once = ResumeOnce()
                    connection.stateUpdateHandler = { [pinned] state in
                        switch state {
                        case .ready: if once.claim() { done.resume() }
                        case .failed(let error), .waiting(let error):
                            guard once.claim() else { return }
                            done.resume(throwing: pinned?.sawAnotherCertificate == true ? AgentError.identityMismatch : AgentError.unreachable("\(error)"))
                        case .cancelled: if once.claim() { done.resume(throwing: CancellationError()) }
                        default: break
                        }
                    }
                    connection.start(queue: queue)
                }
            } onCancel: {
                connection.cancel()
            }
        }
        connection.stateUpdateHandler = nil
    }

    func close() { connection.cancel() }

    func send(_ value: some Encodable) async throws {
        try await send(AgentJSON.encode(value), as: NWProtocolWebSocket.Metadata(opcode: .text))
    }

    /// 对方在 `timeout` 之内回应了 ping。
    func ping(timeout: TimeInterval) async throws {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
        try await Deadline.run(seconds: timeout, timeoutError: { AgentError.unreachable("no answer") }) { [self] in
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                    let once = ResumeOnce()
                    metadata.setPongHandler(queue) { error in
                        guard once.claim() else { return }
                        if let error { done.resume(throwing: AgentError.unreachable("\(error)")) } else { done.resume() }
                    }
                    let context = NWConnection.ContentContext(identifier: "ping", metadata: [metadata])
                    connection.send(content: Data(), contentContext: context, isComplete: true, completion: .contentProcessed { error in
                        if let error, once.claim() { done.resume(throwing: AgentError.unreachable("\(error)")) }
                    })
                }
            } onCancel: {
                connection.cancel() // 没有回应的连接不再可用；等待随之结束
            }
        }
    }

    private func send(_ data: Data, as metadata: NWProtocolWebSocket.Metadata) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                let context = NWConnection.ContentContext(identifier: "message", metadata: [metadata])
                connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                    if let error { done.resume(throwing: AgentError.unreachable("\(error)")) } else { done.resume() }
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// 下一条消息；对方关闭了连接时为 nil。
    func receive<Message: Decodable>(_: Message.Type) async throws -> Message? {
        while true {
            let (data, metadata) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<(Data?, NWProtocolWebSocket.Metadata?), any Error>) in
                    connection.receiveMessage { data, context, _, error in
                        if let error { return done.resume(throwing: AgentError.unreachable("\(error)")) }
                        let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                        done.resume(returning: (data, metadata))
                    }
                }
            } onCancel: {
                connection.cancel()
            }
            switch metadata?.opcode {
            case .text, .binary: return try AgentJSON.decode(Message.self, data ?? Data())
            case .ping, .pong, .cont: continue
            default: return nil
            }
        }
    }
}
