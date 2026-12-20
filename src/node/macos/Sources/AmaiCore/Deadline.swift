import Dispatch
import Foundation

/// 时限与可取消的等待：取消时立即释放计时器的实现。
///
/// 为什么不用 `Task.sleep` 与操作赛跑：Darwin 上 Swift 并发的 `Task.sleep` 为每次等待登记一个 dispatch 计时器，
/// 等待被取消时任务会提前恢复，但那个计时器以及它持有的任务存储要到原定的时限才释放（Swift 6.4 实测：
/// 4 万次"操作先完成、取消 sleep"之后多出约 4 万个 `dispatch_source_t` 与 `Task stack`，phys_footprint +27 MB，
/// 时限 24 小时就留 24 小时；见 docs/audits/2026-12-16-memory-footprint.md §2.2、§9）。调用频繁、时限长的地方
/// （Host 协议客户端每次调用一个时限）因此会积累内存。这里的计时器是 `DispatchSourceTimer`，`cancel()` 之后立即释放。
public enum Deadline {
    /// 在 `seconds` 内完成 `operation`；到时取消它，等它返回之后抛出 `timeoutError()`。
    /// 调用方的 Task 被取消时一并取消 `operation`（它抛出什么就原样抛出）。`operation` 在时限之前完成时返回它的结果，
    /// 计时器随即释放。
    ///
    /// 与任务组写法的语义相同：超时与取消都要等 `operation` 真正返回（它必须响应取消）。
    public static func run<T: Sendable>(
        seconds: TimeInterval, timeoutError: @escaping @Sendable () -> any Error, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let fired = FiredFlag()
        let work = Task { try await operation() }
        let timer = OneShotTimer(after: seconds) {
            fired.set()
            work.cancel()
        }
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
        } catch {
            if fired.isSet { throw timeoutError() }
            throw error
        }
    }

    /// 等 `duration`。被取消时立即抛出 `CancellationError`，计时器同时释放。用来替换任务组里与操作赛跑的 `Task.sleep`。
    public static func sleep(for duration: Duration) async throws {
        let components = duration.components
        try await sleep(seconds: Double(components.seconds) + Double(components.attoseconds) / 1e18)
    }

    /// 同上，单位是秒。
    public static func sleep(seconds: TimeInterval) async throws {
        let state = SleepState()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.start(continuation, seconds: seconds)
            }
        } onCancel: {
            state.cancel()
        }
    }
}

/// 一次性的计时器：到时在全局队列上调用 `handler` 一次；`cancel()` 之后不再调用，计时器与 `handler` 立即释放。
public final class OneShotTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var source: (any DispatchSourceTimer)?

    public init(after seconds: TimeInterval, queue: DispatchQueue = .global(), _ handler: @escaping @Sendable () -> Void) {
        let source = DispatchSource.makeTimerSource(queue: queue)
        self.source = source
        source.schedule(deadline: .now() + max(0, seconds), leeway: Self.leeway(seconds))
        source.setEventHandler { [weak self] in
            // 先撤销再调用：一次性，事件处理闭包随之释放。与 `cancel()` 争的是同一个 `source`：
            // 谁先取走谁算数，另一方是空操作（`cancel()` 先取走时 `handler` 不会被调用）。
            guard let self, let taken = self.take() else { return }
            taken.cancel()
            handler()
        }
        source.resume()
    }

    /// 取消。可以重复调用；到时之后调用是空操作。
    public func cancel() {
        take()?.cancel()
    }

    private func take() -> (any DispatchSourceTimer)? {
        lock.withLock {
            defer { source = nil }
            return source
        }
    }

    deinit { source?.cancel() }

    /// 与 `Task.sleep` 一样容许系统合并唤醒：时限的 1%，最多 1 秒。
    private static func leeway(_ seconds: TimeInterval) -> DispatchTimeInterval {
        .milliseconds(Int(min(1000, max(1, seconds * 10))))
    }
}

private final class FiredFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private final class SleepState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    private var timer: OneShotTimer?
    private var cancelled = false

    func start(_ continuation: CheckedContinuation<Void, any Error>, seconds: TimeInterval) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        // 计时器持有本对象直到到时或被取消；两条路径都会把它放掉。
        timer = OneShotTimer(after: seconds) { self.finish(nil) }
        lock.unlock()
    }

    func cancel() {
        lock.withLock { cancelled = true }
        finish(CancellationError())
    }

    private func finish(_ error: (any Error)?) {
        let (continuation, timer) = lock.withLock { () -> (CheckedContinuation<Void, any Error>?, OneShotTimer?) in
            defer {
                self.continuation = nil
                self.timer = nil
            }
            return (self.continuation, self.timer)
        }
        timer?.cancel()
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}
