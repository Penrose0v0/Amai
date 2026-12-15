import Foundation

/// 一元调用的连接池：空闲的 keep-alive 连接可以复用；同时在途的调用数有上限。
///
/// 上限低于 Host 的每设备并发上限（transport.DefaultPerDeviceConcurrency = 4）：Host 超出时立即拒绝（RESOURCE_EXHAUSTED），
/// 不排队；在这里排队比被拒绝后重试便宜。服务端流不经连接池（各自独占一条连接），但同样占 Host 的并发位置，
/// 所以一元调用的上限要给流留出余地。
actor ConnectionPool {
    let socketPath: String
    let limit: Int
    private var idle: [HTTPConnection] = []
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// 空闲连接最多留几条。
    private let maxIdle: Int

    init(socketPath: String, limit: Int, maxIdle: Int = 2) {
        self.socketPath = socketPath
        self.limit = max(1, limit)
        self.maxIdle = maxIdle
    }

    /// 占一个在途位置并取一条连接：有空闲的复用，没有就新建（调用方负责打开）。
    func acquire() async throws -> (connection: HTTPConnection, isNew: Bool) {
        while active >= limit {
            await withCheckedContinuation { waiters.append($0) }
            // 等待期间被取消：把位置让给下一个等待者，再报取消。
            if Task.isCancelled {
                wakeNext()
                throw CancellationError()
            }
        }
        active += 1
        while let connection = idle.popLast() {
            if !connection.isBroken { return (connection, false) }
        }
        return (HTTPConnection(socketPath: socketPath), true)
    }

    /// 归还位置。连接完好且 Host 没有要求关闭时放回空闲列表，否则丢弃。
    func release(_ connection: HTTPConnection?, reusable: Bool) {
        active -= 1
        if let connection {
            if reusable, !connection.isBroken, idle.count < maxIdle {
                idle.append(connection)
            } else {
                connection.cancel()
            }
        }
        wakeNext()
    }

    func closeAll() {
        for connection in idle { connection.cancel() }
        idle.removeAll()
    }

    private func wakeNext() {
        if !waiters.isEmpty { waiters.removeFirst().resume() }
    }
}
