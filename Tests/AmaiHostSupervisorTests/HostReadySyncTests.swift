@testable import AmaiHostSupervisor
import Foundation
import Testing

// Host 就绪之后的同步（`HostReadySync`）：假的 Host（一个开关）与假的就绪信号，不启动任何进程。

/// 假的 Host：没起来时调用失败（像连不上 socket），起来之后记下收到的授权同步。
private actor FakeHost {
    struct Down: Error {}
    var up = false
    var attempts = 0
    var grantsSynced = 0

    func setUp(_ value: Bool) { up = value }

    func syncGrants() throws {
        attempts += 1
        guard up else { throw Down() }
        grantsSynced += 1
    }
}

private final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(String, Int, TimeInterval)] = []
    func add(_ step: String, _ attempt: Int, _ delay: TimeInterval) { lock.withLock { items.append((step, attempt, delay)) } }
    var all: [(String, Int, TimeInterval)] { lock.withLock { items } }
}

@Suite("Host ready sync")
struct HostReadySyncTests {
    private static func make(_ host: FakeHost, failures: Failures = Failures(), maxBackoff: TimeInterval = 0.05) -> HostReadySync {
        var options = HostReadySync.Options()
        options.initialBackoff = 0.005
        options.maxBackoff = maxBackoff
        return HostReadySync(
            steps: [.init(name: "assistant-grants") { try await host.syncGrants() }], options: options,
            report: { step, attempt, _, delay in failures.add(step, attempt, delay) }
        )
    }

    @Test("a host that becomes ready late still gets the grants: the step retries with backoff until it succeeds")
    func lateHostEventuallySynced() async throws {
        let host = FakeHost()
        let failures = Failures()
        let sync = Self.make(host, failures: failures)
        // 外部启动的 Host 没有就绪信号：启动时就开始，那时 Host 还没起来。
        await sync.hostReady()
        // 等到至少重试过两次再让 Host 起来。不用固定的等待时长：全量测试满负载时，60 毫秒里可能只轮到一次重试。
        let deadline = Date().addingTimeInterval(10)
        while failures.all.count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(await host.grantsSynced == 0)
        await host.setUp(true)
        await sync.waitUntilIdle()
        #expect(await host.grantsSynced == 1)
        #expect(await sync.completions["assistant-grants"] == 1)
        let reported = failures.all
        #expect(reported.count >= 2)
        // 退避递增，不超过上限。
        #expect(reported.first?.2 == 0.005)
        #expect(reported.allSatisfy { $0.2 <= 0.05 })
        #expect(zip(reported, reported.dropFirst()).allSatisfy { $0.2 <= $1.2 })
    }

    @Test("every time the supervisor reports the host ready (including after a crash restart) the sync is done again")
    func redoneAfterRestart() async throws {
        let host = FakeHost()
        await host.setUp(true)
        let sync = Self.make(host)
        await sync.hostReady()
        await sync.waitUntilIdle()
        // Host 崩溃、被监管器重启。
        await sync.hostGone()
        await host.setUp(false)
        await host.setUp(true)
        await sync.hostReady()
        await sync.waitUntilIdle()
        #expect(await host.grantsSynced == 2)
        #expect(await sync.completions["assistant-grants"] == 2)
    }

    @Test("while the host is gone, retries stop and a settings change does not call it; the next ready does")
    func goneStopsRetries() async throws {
        let host = FakeHost()
        let sync = Self.make(host, maxBackoff: 0.01)
        await sync.hostReady()
        try await Task.sleep(nanoseconds: 30_000_000)
        await sync.hostGone()
        let attempts = await host.attempts
        #expect(attempts >= 1)
        await sync.rerun("assistant-grants")
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await host.attempts == attempts)

        await host.setUp(true)
        await sync.hostReady()
        await sync.waitUntilIdle()
        #expect(await host.grantsSynced == 1)
        // Host 在：设置改了之后再同步一次。
        await sync.rerun("assistant-grants")
        await sync.waitUntilIdle()
        #expect(await host.grantsSynced == 2)
    }

    @Test("one step that keeps failing does not hold up the others")
    func stepsAreIndependent() async throws {
        let host = FakeHost()
        await host.setUp(true)
        var options = HostReadySync.Options()
        options.initialBackoff = 0.005
        options.maxBackoff = 0.01
        struct Broken: Error {}
        let sync = HostReadySync(steps: [
            .init(name: "broken") { throw Broken() },
            .init(name: "assistant-grants") { try await host.syncGrants() },
        ], options: options)
        await sync.hostReady()
        var waited = 0
        while waited < 200 {
            if await host.grantsSynced > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
            waited += 1
        }
        #expect(await host.grantsSynced == 1)
        await sync.stop()
        await sync.waitUntilIdle()
        #expect(await sync.completions["broken"] == nil)
    }
}
