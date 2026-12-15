import Foundation
import Network
import os

public enum WireConnectionError: Error, Equatable {
    /// 连不上（地址不存在、被拒绝、没有权限）。
    case unreachable(String)
    case closed
    case failed(String)
}

/// `NWConnection` 的 async 封装，服务端与客户端共用。Unix socket 与 TCP 走同一套代码。
///
/// 取消：等待中的任务被取消时直接关掉连接——对客户端这就是"断开即取消生成"，对服务端是放弃这个请求。
public final class WireConnection: Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue

    public init(_ connection: NWConnection) {
        self.connection = connection
        self.queue = DispatchQueue(label: "amai.inference.connection")
    }

    public convenience init(unixSocketPath path: String) {
        self.init(NWConnection(to: .unix(path: path), using: .tcp))
    }

    public convenience init(host: String, port: UInt16) {
        self.init(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp))
    }

    /// 等到连接可用。
    public func start() async throws {
        let connection = connection
        let resumed = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.stateUpdateHandler = { state in
                    let outcome: Result<Void, Error>?
                    switch state {
                    case .ready: outcome = .success(())
                    // 路径不存在或没人监听时 Network.framework 停在 waiting 而不是 failed：不等它重试。
                    case .waiting(let error): outcome = .failure(WireConnectionError.unreachable(error.localizedDescription))
                    case .failed(let error): outcome = .failure(WireConnectionError.unreachable(error.localizedDescription))
                    case .cancelled: outcome = .failure(WireConnectionError.closed)
                    default: outcome = nil
                    }
                    guard let outcome else { return }
                    let first = resumed.withLock { done -> Bool in
                        defer { done = true }
                        return !done
                    }
                    guard first else { return }
                    if case .failure = outcome { connection.cancel() }
                    continuation.resume(with: outcome)
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }

    public func send(_ data: Data) async throws {
        let connection = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: WireConnectionError.failed(error.localizedDescription))
                    } else {
                        continuation.resume()
                    }
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// 读一段数据；对端关闭时返回 nil。
    public func receive(maximumLength: Int = 256 * 1024) async throws -> Data? {
        let connection = connection
        return try await withTaskCancellationHandler {
            try await Self.receiveOnce(connection, maximumLength: maximumLength)
        } onCancel: {
            connection.cancel()
        }
    }

    /// 等到对端关闭、连接出错或本端 `cancel()` 才返回；期间收到的数据丢弃。取消等待它的任务**不**会关闭连接
    /// （服务端在流式输出时用它监视客户端是否断开，正常结束时还要把最后的数据发完），要让它返回就调用 `cancel()`。
    public func waitUntilPeerCloses() async {
        let connection = connection
        while !Task.isCancelled {
            guard let data = try? await Self.receiveOnce(connection, maximumLength: 4096), !data.isEmpty else { return }
        }
    }

    private static func receiveOnce(_ connection: NWConnection, maximumLength: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: WireConnectionError.failed(error.localizedDescription))
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    public func cancel() {
        // 没有 start 过的连接也可以直接取消。
        connection.cancel()
    }
}
