import Foundation

/// 异步等待子进程退出，代替 `Process.waitUntilExit()`。
///
/// `waitUntilExit()` 在 Swift 并发的线程上转 run loop 等退出通知；几个调用同时进行时（Agent QA 的并行作答与 Judge），
/// 实测出现过子进程早已退出并被回收、通知却没有到、调用一直挂着的情况（2026-12-22，两个 Judge 调用挂了两个多小时）。
/// 这里改用 `terminationHandler`：它在 `run()` 之前设置，退出时一定会被调用，等待的一方不占线程。
final class ProcessExit: @unchecked Sendable {
    private let lock = NSLock()
    private var exited = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// 必须在 `process.run()` 之前创建（它会设置 `terminationHandler`）。
    init(_ process: Process) {
        process.terminationHandler = { [self] _ in finish() }
    }

    private func finish() {
        let pending = lock.withLock {
            exited = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock {
                if exited { return true }
                waiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }
}
