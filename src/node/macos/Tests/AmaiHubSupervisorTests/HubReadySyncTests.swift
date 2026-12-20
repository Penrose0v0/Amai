@testable import AmaiHubSupervisor
import Foundation
import Testing

// Hub 就绪之后的同步（`HubReadySync`）：假的 Hub（一个开关）与假的就绪信号，不启动任何进程。

/// 假的 Hub：没起来时调用失败（像连不上 socket），起来之后记下收到的授权同步。
private actor FakeHub {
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

@Suite("Hub ready sync")
struct HubReadySyncTests {
    private static func make(_ hub: FakeHub, failures: Failures = Failures(), maxBackoff: TimeInterval = 0.05) -> HubReadySync {
        var options = HubReadySync.Options()
        options.initialBackoff = 0.005
        options.maxBackoff = maxBackoff
        return HubReadySync(
            steps: [.init(name: "assistant-grants") { try await hub.syncGrants() }], options: options,
            report: { step, attempt, _, delay in failures.add(step, attempt, delay) }
        )
    }

    @Test("a hub that becomes ready late still gets the grants: the step retries with backoff until it succeeds")
    func lateHubEventuallySynced() async throws {
        let hub = FakeHub()
        let failures = Failures()
        let sync = Self.make(hub, failures: failures)
        // 外部启动的 Hub 没有就绪信号：启动时就开始，那时 Hub 还没起来。
        await sync.hubReady()
        // 等到至少重试过两次再让 Hub 起来。不用固定的等待时长：全量测试满负载时，60 毫秒里可能只轮到一次重试。
        let deadline = Date().addingTimeInterval(10)
        while failures.all.count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(await hub.grantsSynced == 0)
        await hub.setUp(true)
        await sync.waitUntilIdle()
        #expect(await hub.grantsSynced == 1)
        #expect(await sync.completions["assistant-grants"] == 1)
        let reported = failures.all
        #expect(reported.count >= 2)
        // 退避递增，不超过上限。
        #expect(reported.first?.2 == 0.005)
        #expect(reported.allSatisfy { $0.2 <= 0.05 })
        #expect(zip(reported, reported.dropFirst()).allSatisfy { $0.2 <= $1.2 })
    }

    @Test("every time the supervisor reports the hub ready (including after a crash restart) the sync is done again")
    func redoneAfterRestart() async throws {
        let hub = FakeHub()
        await hub.setUp(true)
        let sync = Self.make(hub)
        await sync.hubReady()
        await sync.waitUntilIdle()
        // Hub 崩溃、被监管器重启。
        await sync.hubGone()
        await hub.setUp(false)
        await hub.setUp(true)
        await sync.hubReady()
        await sync.waitUntilIdle()
        #expect(await hub.grantsSynced == 2)
        #expect(await sync.completions["assistant-grants"] == 2)
    }

    @Test("while the hub is gone, retries stop and a settings change does not call it; the next ready does")
    func goneStopsRetries() async throws {
        let hub = FakeHub()
        let sync = Self.make(hub, maxBackoff: 0.01)
        await sync.hubReady()
        try await Task.sleep(nanoseconds: 30_000_000)
        await sync.hubGone()
        let attempts = await hub.attempts
        #expect(attempts >= 1)
        await sync.rerun("assistant-grants")
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await hub.attempts == attempts)

        await hub.setUp(true)
        await sync.hubReady()
        await sync.waitUntilIdle()
        #expect(await hub.grantsSynced == 1)
        // Hub 在：设置改了之后再同步一次。
        await sync.rerun("assistant-grants")
        await sync.waitUntilIdle()
        #expect(await hub.grantsSynced == 2)
    }

    @Test("one step that keeps failing does not hold up the others")
    func stepsAreIndependent() async throws {
        let hub = FakeHub()
        await hub.setUp(true)
        var options = HubReadySync.Options()
        options.initialBackoff = 0.005
        options.maxBackoff = 0.01
        struct Broken: Error {}
        let sync = HubReadySync(steps: [
            .init(name: "broken") { throw Broken() },
            .init(name: "assistant-grants") { try await hub.syncGrants() },
        ], options: options)
        await sync.hubReady()
        var waited = 0
        while waited < 200 {
            if await hub.grantsSynced > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
            waited += 1
        }
        #expect(await hub.grantsSynced == 1)
        await sync.stop()
        await sync.waitUntilIdle()
        #expect(await sync.completions["broken"] == nil)
    }
}
