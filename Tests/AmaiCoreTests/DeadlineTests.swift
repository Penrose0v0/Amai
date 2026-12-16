import Foundation
import Testing
@testable import AmaiCore

@Suite("Deadline")
struct DeadlineTests {
    struct TimedOut: Error, Equatable {}
    struct Failure: Error, Equatable {}

    @Test("an operation that finishes in time returns its value")
    func value() async throws {
        let value = try await Deadline.run(seconds: 60, timeoutError: { TimedOut() }) { 42 }
        #expect(value == 42)
    }

    @Test("an operation's own error passes through")
    func passthrough() async throws {
        await #expect(throws: Failure.self) {
            try await Deadline.run(seconds: 60, timeoutError: { TimedOut() }) { () async throws -> Int in throw Failure() }
        }
    }

    @Test("an operation past the limit is cancelled and reports the timeout error")
    func timeout() async throws {
        let started = Date()
        await #expect(throws: TimedOut.self) {
            try await Deadline.run(seconds: 0.1, timeoutError: { TimedOut() }) { () async throws -> Int in
                try await Deadline.sleep(seconds: 3600)
                return 1
            }
        }
        // 远早于 1 小时；放宽到 30 秒以容忍机器繁忙时的调度延迟。
        #expect(Date().timeIntervalSince(started) < 30)
    }

    @Test("cancelling the caller cancels the operation")
    func callerCancelled() async throws {
        let task = Task {
            try await Deadline.run(seconds: 3600, timeoutError: { TimedOut() }) { () async throws -> Int in
                try await Deadline.sleep(seconds: 3600)
                return 1
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result else {
            Issue.record("expected the call to fail")
            return
        }
        #expect(error is CancellationError)
    }

    @Test("sleep returns after the duration and throws when cancelled, including before it starts")
    func sleep() async throws {
        let started = ContinuousClock.now
        try await Deadline.sleep(for: .milliseconds(50))
        #expect(ContinuousClock.now - started >= .milliseconds(45))

        let running = Task { try await Deadline.sleep(seconds: 3600) }
        try await Task.sleep(for: .milliseconds(20))
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }

        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await Deadline.sleep(seconds: 3600)
        }
        await #expect(throws: CancellationError.self) { try await early.value }
    }

    @Test("a one-shot timer fires once, and not at all after cancel")
    func oneShot() async throws {
        let fired = Counter()
        let timer = OneShotTimer(after: 0.02) { fired.add() }
        // 等它触发；机器繁忙时调度可能延迟数秒，上限放到 30 秒。
        let deadline = Date().addingTimeInterval(30)
        while fired.value == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        timer.cancel()
        #expect(fired.value == 1)

        let cancelled = Counter()
        let other = OneShotTimer(after: 0.05) { cancelled.add() }
        other.cancel()
        try await Task.sleep(for: .milliseconds(200))
        #expect(cancelled.value == 0)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
}
