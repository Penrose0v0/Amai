import AmaiCore
import AmaiSealing
import Foundation
import GRDB
import Testing
@testable import AmaiHubClient
@testable import AmaiHubIngest

/// 换下来的发件箱（ADR-0026 第 4 条）：不自动上传，用户确认后并进现在的发件箱；删除时间段对它们同样生效。
@Suite("Set-aside outboxes", .timeLimit(.minutes(1)))
struct SetAsideOutboxTests {
    private struct Crash: Error {}
    private static let hub = String(repeating: "a1", count: 32), otherHub = String(repeating: "b2", count: 32)

    /// 一台设备的数据根目录：远程 Hub `hub` 上的旧身份 `dev-old`（六个批次，偶数的带图）与现在的身份 `dev-new`。
    private static func device(
        oldHub: String = hub, beforeCommit: (@Sendable () throws -> Void)? = nil
    ) throws -> (root: URL, old: Outbox, current: Outbox, others: SetAsideOutboxes) {
        let root = temporaryDirectory("set-aside")
        let old = try Outbox(directory: SetAsideOutboxes.remoteOutbox(root: root, fingerprint: oldHub, deviceId: "dev-old"))
        try fill(old, 1...6)
        let current = try Outbox(
            directory: SetAsideOutboxes.remoteOutbox(root: root, fingerprint: hub, deviceId: "dev-new"), limits: .init(), now: { Date() },
            beforeCommit: beforeCommit
        )
        return (root, old, current, SetAsideOutboxes(root: root, current: current, fingerprint: hub))
    }

    private static func fill(_ outbox: Outbox, _ batches: ClosedRange<Int>) throws {
        for n in batches { try outbox.append(Sealer().sealWithImages(Synth.simple(n, at: Double(n) * 30, image: n % 2 == 0 ? n : nil)).batch) }
    }

    private static func batches(_ outbox: Outbox) throws -> [String] {
        try outbox.next(now: Date(), limit: 100, maxBytes: 1 << 30).compactMap(\.itemId)
    }

    @Test func recoveringMovesEverythingOnceAndRemovesTheOldOutbox() async throws {
        let (root, old, current, others) = try Self.device()
        defer { try? FileManager.default.removeItem(at: root) }
        try current.append(Sealer().seal(Synth.simple(7, at: 300)).batch)
        let waiting = await others.waiting()
        let item = try #require(waiting.first)
        #expect(waiting.count == 1 && item.records == 6 && item.start == Synth.at(30) && item.end == Synth.at(180))
        // 列出来不等于恢复：现在的发件箱没有变。
        #expect(try current.counts().batches == 1)

        // 上一次并到一半被杀：一条已经写进新的，还没从旧的里结束。
        let first = try #require(try old.nextToMove(limit: 1).first)
        try current.adopt(first, from: old)
        #expect(try await others.recover(item) == 6)
        #expect(try Self.batches(current).sorted() == (1...7).map { Synth.uid($0).uuidString }.sorted())
        #expect(try current.counts().blobs == 3)
        #expect(await others.waiting().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: item.directory.path))
    }

    @Test func aCrashWhileRecoveringLosesAndDuplicatesNothing() async throws {
        let calls = Counter()
        let (root, _, current, others) = try Self.device(beforeCommit: { if calls.next() == 3 { throw Crash() } })
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try #require(await others.waiting().first)
        await #expect(throws: Crash.self) { try await others.recover(item) }
        #expect(try current.counts().batches == 2)
        // 重启之后再恢复一次。
        let reopened = SetAsideOutboxes(root: root, current: current, fingerprint: Self.hub)
        let rest = try #require(await reopened.waiting().first)
        #expect(rest.records == 4)
        #expect(try await reopened.recover(rest) == 4)
        #expect(try Self.batches(current).count == 6 && Set(Self.batches(current)).count == 6)
    }

    @Test func recoveringWaitsInsteadOfCrowdingOutNewRecords() async throws {
        let (root, _, current, _) = try Self.device()
        defer { try? FileManager.default.removeItem(at: root) }
        var limits = Outbox.Limits()
        limits.maxRecords = 4
        let others = SetAsideOutboxes(root: root, current: current, fingerprint: Self.hub, limits: limits)
        try Self.fill(current, 11...13)
        // 换下来的那个自己也按上限裁剪；这里只关心现在的发件箱：占用过半时不并进来。
        let item = try #require(await others.waiting().first)
        let recovery = Task { try await others.recover(item, waitForSpace: 0.05) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try current.counts().batches == 3)
        for record in try current.next(now: Date(), limit: 10, maxBytes: 1 << 30) { try current.conclude(seq: record.seq, token: record.token) }
        #expect(try await recovery.value == item.records)
        #expect(try current.counts().droppedBatches == 0)
    }

    @Test func deletingATimeRangeAlsoCoversOutboxesNotInUse() async throws {
        let (root, old, current, others) = try Self.device()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try Outbox(directory: SetAsideOutboxes.localOutbox(root: root))
        try Self.fill(local, 1...6)
        try await others.erase(from: Synth.at(0), to: Synth.at(100))
        #expect(try old.counts().batches == 3)
        #expect(try local.counts().batches == 3)
        #expect(try old.pendingHubErases().isEmpty)
        try current.erase(from: Synth.at(0), to: Synth.at(130))
        // 新的发件箱里删除过、旧的里还在的（第 4 批）：恢复时不并进来。
        let item = try #require(await others.waiting().first)
        try await others.recover(item)
        #expect(try Self.batches(current).compactMap { $0 }.sorted() == [5, 6].map { Synth.uid($0).uuidString }.sorted())
    }

    /// 旧身份下没来得及在 Hub 上执行的删除：同一个 Hub 时交给现在的发件箱，另一个 Hub 时不带过去。
    @Test(arguments: [true, false])
    func pendingDeletionsFollowTheSameHub(sameHub: Bool) async throws {
        let (root, old, current, others) = try Self.device(oldHub: sameHub ? Self.hub : Self.otherHub)
        defer { try? FileManager.default.removeItem(at: root) }
        try old.erase(from: Synth.at(0), to: Synth.at(1000))
        await others.carryPendingErases()
        #expect(try current.pendingHubErases().count == (sameHub ? 1 : 0))
        // 里面已经没有记录：清单里不出现，目录清掉。
        #expect(await others.waiting().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: old.directory.path))
    }

    @Test func withoutARemoteHubNothingIsOfferedAndNothingIsRemoved() async throws {
        let (root, old, _, _) = try Self.device()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try Outbox(directory: SetAsideOutboxes.localOutbox(root: root))
        #expect(await SetAsideOutboxes(root: root, current: local, fingerprint: nil).waiting().isEmpty)
        #expect(try old.counts().batches == 6)
    }

    /// 真实的 Hub：一半送到之后设备被吊销，重新配对，确认恢复；内容不丢、不重复。
    @Test(.enabled(if: GoHub.available, "needs go to build amai-hub"), .timeLimit(.minutes(2)))
    func revokedMidUploadThenPairedAgainAndRecovered() async throws {
        let hub = try await TestHub.launch(remote: true)
        defer { hub.cleanup() }
        let root = temporaryDirectory("set-aside-hub")
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = hub.client()
        func pair() async throws -> (address: RemoteHubAddress, id: String, client: HubClient) {
            let pairing = try await RemotePairing.request(address: try #require(hub.listen), deviceName: "Air")
            let code = try await owner.approvePairing(try #require(try await owner.pairingRequests().first { $0.state == .pending }).id)
            guard case .paired(let identity) = try await pairing.complete(code: code) else { throw TestHubError("not paired") }
            return (pairing.address, identity.deviceId, HubClient(
                configuration: .init(endpoint: .remote(pairing.address), defaultTimeout: 20),
                authenticator: DeviceKeyAuthenticator(keyStore: InMemoryDeviceKeyStore(identity), enrollment: .none)
            ))
        }
        var options = OutboxUploader.Options()
        options.maxRecordsPerRequest = 3

        let before = try await pair()
        let old = try Outbox(directory: SetAsideOutboxes.remoteOutbox(root: root, fingerprint: before.address.fingerprint, deviceId: before.id))
        try Self.fill(old, 1...6)
        // Hub 保存了前三批，设备没有收到结论。
        let flaky = ScriptedTransport(base: HubIngestTransport(client: before.client))
        await flaky.loseResponse(onSubmit: 1)
        guard case .failed = await OutboxUploader(outbox: old, transport: flaky, options: options).runOnce() else {
            Issue.record("the response was not lost")
            return
        }
        #expect(try old.counts().batches == 6)
        try await owner.revokeDevice(before.id)

        let after = try await pair()
        #expect(after.id != before.id)
        let pipeline = try HubIngestPipeline(
            root: root, remote: (after.address.fingerprint, after.id), client: after.client, storesImages: { true }, purgeDevice: { _, _ in }
        )
        try Self.fill(pipeline.outbox, 7...8)
        #expect(await pipeline.uploader.drain() == .idle)
        // 没有确认之前，旧的内容不上传。
        #expect(try await hub.readPath().statistics().captures == 3 + 2)
        let item = try #require(await pipeline.setAside?.waiting().first)
        #expect(item.records == 6 && item.hub == SetAsideOutboxes.hubKey(after.address.fingerprint))
        #expect(try await pipeline.recover(item) == 6)
        #expect(await pipeline.uploader.drain() == .idle)
        #expect(try await hub.readPath().statistics().captures == 8)
        // 以旧身份送到过的三批：Hub 已经有了，不让另一台设备改写它们（记入死信区，不影响别的记录）。
        #expect(try pipeline.outbox.counts().deadLetters == 3)
        for n in [2, 4, 6, 8] {
            guard case .image = try await hub.readPath().image(observationId: Synth.uid(n * 100 + 1).uuidString, maxHeight: 200) else {
                Issue.record("the image of batch \(n) is missing")
                continue
            }
        }
        #expect(await pipeline.setAside?.waiting().isEmpty == true)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}
