import AmaiCore
import Foundation
import os

enum BoundedOutcome<Value: Sendable>: Sendable {
    case value(Value)
    case threw(any Error)
    case timedOut
    case cancelled
}

/// 给一次异步调用加上时限与取消，并且**不等它配合**。
///
/// 超时、当前任务被取消或有人调用 `cancel()` 时，`outcome()` 立刻返回，同时取消被包住的调用；
/// 如果那个调用不响应取消，它会在后台继续跑到自己结束，结果被丢弃。
/// 结构化并发（任务组）做不到这一点：任务组要等所有子任务结束才返回，一个卡死的工具会拖住整次运行。
final class BoundedCall<Value: Sendable>: Sendable {
    private struct State: Sendable {
        var outcome: BoundedOutcome<Value>?
        var continuation: CheckedContinuation<BoundedOutcome<Value>, Never>?
        /// 被包住的调用自己的结局（返回值或错误），不管它是不是第一个到达的。
        var settled: BoundedOutcome<Value>?
        var settledWaiters: [CheckedContinuation<BoundedOutcome<Value>?, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let timeout: Duration
    private let operation: @Sendable () async throws -> Value

    init(timeout: Duration, operation: @escaping @Sendable () async throws -> Value) {
        self.timeout = timeout
        self.operation = operation
    }

    /// 从外部取消。可以在 `outcome()` 之前、之中或之后调用。
    func cancel() {
        resolve(.cancelled)
    }

    /// 运行并等待结局。只应调用一次。
    func outcome() async -> BoundedOutcome<Value> {
        let operation = self.operation
        let timeout = self.timeout
        let work = Task {
            let result: BoundedOutcome<Value>
            do {
                result = .value(try await operation())
            } catch {
                result = .threw(error)
            }
            self.resolve(result)
            self.settle(result)
        }
        let timer = Task {
            try? await Deadline.sleep(for: timeout)
            if !Task.isCancelled { self.resolve(.timedOut) }
        }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> BoundedOutcome<Value>? in
                    if let outcome = state.outcome { return outcome }
                    state.continuation = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            self.resolve(.cancelled)
        }
        // 无论谁先到，都不再需要另外两方。对已经结束的任务取消是空操作。
        work.cancel()
        timer.cancel()
        return outcome
    }

    /// 超时或取消之后，再等被包住的调用自己结束，最多等 `limit`。返回它的真实结局；到时仍没结束时返回 nil。
    ///
    /// 写入类工具用它：超时被报告之后写入可能仍会提交，宿主等它一小会儿，按真实结果记录，而不是记成"超时"。
    func settled(within limit: Duration) async -> BoundedOutcome<Value>? {
        let timer = Task {
            try? await Deadline.sleep(for: limit)
            if !Task.isCancelled { self.expireSettledWaiters() }
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> BoundedOutcome<Value>?? in
                if let settled = state.settled { return .some(settled) }
                state.settledWaiters.append(continuation)
                return .none
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    private func settle(_ outcome: BoundedOutcome<Value>) {
        let waiters = state.withLock { state -> [CheckedContinuation<BoundedOutcome<Value>?, Never>] in
            state.settled = outcome
            defer { state.settledWaiters = [] }
            return state.settledWaiters
        }
        for waiter in waiters { waiter.resume(returning: outcome) }
    }

    private func expireSettledWaiters() {
        let waiters = state.withLock { state -> [CheckedContinuation<BoundedOutcome<Value>?, Never>] in
            defer { state.settledWaiters = [] }
            return state.settledWaiters
        }
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    /// 第一个到达的结局生效，其余的被丢弃。
    private func resolve(_ outcome: BoundedOutcome<Value>) {
        let continuation = state.withLock { state -> CheckedContinuation<BoundedOutcome<Value>, Never>? in
            guard state.outcome == nil else { return nil }
            state.outcome = outcome
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: outcome)
    }
}
