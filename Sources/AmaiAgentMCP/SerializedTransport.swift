import Foundation
import Logging
import MCP

/// 让发送一条一条完整地写出的 MCP 传输层包装。
///
/// MCP SDK 的 `StdioTransport.send` 在写不下（非阻塞描述符返回 EAGAIN）时会 `Task.sleep` 再写剩下的部分；
/// 它是 actor，挂起期间另一条 `send` 可以进来，把自己的字节写进上一条消息的中间。客户端并发发来两个请求、
/// 其中一个结果大于管道 / 套接字的缓冲区时，两条回复交错成两行不合法的 JSON，客户端丢掉它们之后一直等下去
/// ——2026-11-28 记忆生成卡到墙钟上限，就是 Claude Code 并行调用概览与查活动时的这种情况（refactor-plan §13）。
///
/// 这里在外面再排一次队：前一条 `send` 完全返回之前，下一条不进入底层传输。
public actor SerializedTransport<Base: Transport>: Transport {
    private let base: Base
    public let logger: Logger
    private var sending = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(_ base: Base, logger: Logger = Logger(label: "amai.mcp.transport")) {
        self.base = base
        self.logger = logger
    }

    public func connect() async throws {
        try await base.connect()
    }

    public func disconnect() async {
        await base.disconnect()
    }

    public func send(_ data: Data) async throws {
        await acquire()
        defer { release() }
        try await base.send(data)
    }

    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        // `receive()` 在底层传输上是 actor 隔离的同步方法；这里经一层异步转发。
        let base = base
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await message in await base.receive() { continuation.yield(message) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func acquire() async {
        if !sending {
            sending = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            sending = false
        } else {
            // 直接交给下一个等待者，`sending` 保持为真。
            waiters.removeFirst().resume()
        }
    }
}
