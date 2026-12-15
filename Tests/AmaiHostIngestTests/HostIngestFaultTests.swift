import AmaiCore
import AmaiHostClient
import AmaiHostReadPath
import AmaiProtocol
import AmaiSealing
import AmaiStore
import Foundation
import Testing
@testable import AmaiHostIngest

// 故障与恢复（docs/host-client-architecture.md §8.3 阶段 5）：起真实的 Go Host 子进程（正式构建，记忆生成关闭，不调用任何模型），
// Client 一侧是正式的封装、发件箱与上传器。每个测试的结论都从 Host 读：感知数据经 ObservationService / PrivacyService，
// 发件流的确认状态经 IngestService.GetStreamState，缺口经 StatusService 的设备同步状态。PATH 里没有 go 时整组跳过。

@Suite("Host ingest: faults and recovery", .serialized, .enabled(if: GoHost.available, "needs go to build amai-host"))
struct HostIngestFaultTests {
    static func uploaderOptions(records: Int = 4) -> OutboxUploader.Options {
        var options = OutboxUploader.Options()
        options.maxRecordsPerRequest = records
        options.minBackoff = 0.05
        options.maxBackoff = 0.2
        return options
    }

    /// 一轮一轮地跑，直到发件箱空了（Host 死了就重启）。
    static func drain(_ uploader: OutboxUploader, _ outbox: Outbox, host: TestHost, timeout: TimeInterval = 120) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try outbox.counts().records > 0 || (try outbox.pendingHostErases().isEmpty == false) {
            guard Date() < deadline else { throw TestHostError("outbox did not drain: \(try outbox.counts())") }
            if !host.isRunning { try await host.start() }
            if case .waiting(let until) = await uploader.runOnce(), until.timeIntervalSinceNow > 0 {
                try await Task.sleep(nanoseconds: UInt64(min(0.3, until.timeIntervalSinceNow) * 1e9))
            }
        }
    }

    /// Host 上这台设备（本地令牌：`local`）的同步状态。
    static func device(_ host: TestHost) async throws -> Amai_V1_DeviceSyncStatus? {
        try await host.readPath().status().devices.first { $0.deviceID == "local" }
    }

    @Test("the host is killed in the middle of submissions; after restarting, the backlog arrives with nothing duplicated or missing")
    func hostKilledMidSubmit() async throws {
        let host = try await TestHost.launch()
        defer { host.cleanup() }
        let dir = temporaryDirectory("killed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        let transport = ScriptedTransport(base: HostIngestTransport(client: host.client()))
        let uploader = OutboxUploader(outbox: outbox, transport: transport, options: Self.uploaderOptions())
        let ingest = OutboxBatchIngest(outbox: outbox)
        var surfaces: [String] = []
        for n in 1...24 {
            let batch = Synth.simple(n, at: Double(n) * 30, image: n % 3 == 0 ? n : nil)
            surfaces += batch.surfaces.map(\.id.uuidString)
            try await ingest.receive(batch)
        }
        await ingest.waitUntilIdle()
        // 第 2 次 Submit：Host 保存了，响应丢了（Client 重发，Host 应回"重复"）。
        await transport.loseResponse(onSubmit: 2)
        // 第 4 次 Submit：发出之后几毫秒杀掉 Host（在它处理这一批的途中）。
        await transport.before(submit: 4) {
            Task.detached {
                try? await Task.sleep(nanoseconds: 3_000_000)
                host.kill()
            }
        }
        try await Self.drain(uploader, outbox, host: host)

        let stats = try await host.readPath().statistics()
        #expect(stats.captures == 24)
        #expect(stats.observations == surfaces.count)
        let readPath = host.readPath()
        for id in surfaces {
            #expect(try await readPath.observation(id: id) != nil, "missing \(id)")
        }
        let state = try await host.streamState(outbox.streamId)
        #expect(state.contiguousAck == (try outbox.lastAssignedSeq()))
        #expect(state.receivedAboveAck.isEmpty)
        let statistics = await uploader.statistics
        #expect(statistics.duplicates >= 1)
        #expect(statistics.failures >= 1)
        #expect(await transport.submits >= 7)
        // 带图的批次图像都附上了。
        for n in stride(from: 3, through: 24, by: 3) {
            let image = try await readPath.image(observationId: Synth.uid(n * 100 + 1).uuidString, maxHeight: 200)
            if case .image = image {} else { Issue.record("batch \(n) has no image on the host: \(String(describing: image))") }
        }
    }

    @Test("a full outbox declares gaps instead of dropping silently; the host's watermark still reaches the end")
    func fullOutboxDeclaresGaps() async throws {
        let host = try await TestHost.launch()
        defer { host.cleanup() }
        let dir = temporaryDirectory("full")
        defer { try? FileManager.default.removeItem(at: dir) }
        var limits = Outbox.Limits()
        limits.maxRecords = 10
        limits.maxAge = nil
        let outbox = try Outbox(directory: dir, limits: limits)
        // Host 不可达期间积压：25 批，只能留 10 条。
        let ingest = OutboxBatchIngest(outbox: outbox)
        for n in 1...25 { try await ingest.receive(Synth.simple(n, at: Double(n) * 30)) }
        let counts = try outbox.counts()
        #expect(counts.gapsDeclared >= 1)
        #expect(counts.droppedBatches > 0)
        #expect(counts.records <= 10)

        let uploader = OutboxUploader(outbox: outbox, transport: HostIngestTransport(client: host.client()), options: Self.uploaderOptions(records: 3))
        try await Self.drain(uploader, outbox, host: host)
        let stats = try await host.readPath().statistics()
        #expect(stats.captures == 25 - counts.droppedBatches)
        // 留下的是最新的；最旧的那些落在缺口里。
        let readPath = host.readPath()
        #expect(try await readPath.observation(id: Synth.uid(2501).uuidString) != nil)
        #expect(try await readPath.observation(id: Synth.uid(101).uuidString) == nil)
        let state = try await host.streamState(outbox.streamId)
        #expect(state.contiguousAck == (try outbox.lastAssignedSeq()))
        #expect(try await Self.device(host)?.gaps == Int32(counts.gapsDeclared))
    }

    @Test("a client crash in the middle of an outbox write keeps every committed batch and does not damage later ones")
    func clientCrashMidWrite() async throws {
        let host = try await TestHost.launch()
        defer { host.cleanup() }
        let dir = temporaryDirectory("crash")
        let crashed = temporaryDirectory("crash-image")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: crashed)
        }
        let live = try Outbox(directory: dir.appendingPathComponent("outbox"))
        for n in 1...5 { try live.append(Sealer().sealWithImages(Synth.simple(n, at: Double(n) * 30, image: n)).batch) }
        // 第六批写到一半（图像文件已落盘、记录还没提交）时整个目录被原样拷走：这就是进程在这一刻被杀、断电之后磁盘上的样子。
        // 再往拷出来的 WAL 末尾追加半页垃圾，模拟最后一次写只写了一半。
        let snapshot = crashed.appendingPathComponent("outbox")
        struct Crash: Error {}
        let writer = try Outbox(directory: dir.appendingPathComponent("outbox"), limits: Outbox.Limits(), now: { Date() }, beforeCommit: {
            try FileManager.default.copyItem(at: dir.appendingPathComponent("outbox"), to: snapshot)
            throw Crash()
        })
        #expect(throws: Crash.self) { try writer.append(Sealer().sealWithImages(Synth.simple(6, at: 180, image: 6)).batch) }
        let wal = snapshot.appendingPathComponent("outbox.sqlite-wal")
        if let handle = try? FileHandle(forWritingTo: wal) {
            handle.seekToEndOfFile()
            handle.write(Data((0..<2048).map { UInt8(truncatingIfNeeded: $0 &* 31) }))
            try handle.close()
        }

        // 重启：从崩溃时的磁盘内容打开。
        let restarted = try Outbox(directory: snapshot)
        #expect(restarted.recoveredFrom == nil)
        #expect(restarted.streamId == live.streamId)
        #expect(try restarted.counts().batches == 5)
        #expect(try restarted.counts().blobs == 5)
        #expect(try FileManager.default.contentsOfDirectory(atPath: snapshot.appendingPathComponent("blobs").path).count == 5)
        // 之后的写入照常（半写的那条从来没有发出去过，它的序号可以再用）。
        try restarted.append(Sealer().sealWithImages(Synth.simple(7, at: 210, image: 7)).batch)
        try restarted.append(Sealer().seal(Synth.simple(8, at: 240)).batch)

        let uploader = OutboxUploader(outbox: restarted, transport: HostIngestTransport(client: host.client()), options: Self.uploaderOptions())
        try await Self.drain(uploader, restarted, host: host)
        let readPath = host.readPath()
        #expect(try await readPath.statistics().captures == 7)
        for n in [1, 2, 3, 4, 5, 7, 8] {
            #expect(try await readPath.observation(id: Synth.uid(n * 100 + 1).uuidString) != nil, "batch \(n) missing")
        }
        #expect(try await readPath.observation(id: Synth.uid(601).uuidString) == nil)
        let state = try await host.streamState(restarted.streamId)
        #expect(state.contiguousAck == 7)
        #expect(state.receivedAboveAck.isEmpty)
    }

    @Test("erasing a time range while uploading: nothing in the range is sent afterwards, and the host keeps nothing in it")
    func eraseRacesUpload() async throws {
        let host = try await TestHost.launch()
        defer { host.cleanup() }
        let dir = temporaryDirectory("race")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        let transport = ScriptedTransport(base: HostIngestTransport(client: host.client()))
        await transport.setDelay(0.03)
        let uploader = OutboxUploader(outbox: outbox, transport: transport, options: Self.uploaderOptions(records: 2))
        let ingest = OutboxBatchIngest(outbox: outbox)
        for n in 1...20 { try await ingest.receive(Synth.simple(n, at: Double(n) * 60, image: n % 4 == 0 ? n : nil)) }
        await ingest.waitUntilIdle()

        await uploader.start()
        // 等前几批送到，再删除第 5–12 批所在的时间段（有的已经送到 Host，有的还在发件箱里，一批正在路上）。
        #expect(try await eventually { await uploader.statistics.stored >= 4 })
        let start = Synth.at(5 * 60 - 1), end = Synth.at(12 * 60 + 1)
        let readPath = host.readPath()
        _ = try await uploader.erase(from: start, to: end) {
            await transport.setErasing(true)
            return try await readPath.eraseRange(from: start, to: end)
        }
        await transport.setErasing(false)
        // 删除之后才到的、落在这段时间里的批次：发件箱挡住。
        try await ingest.receive(Synth.simple(31, at: 8 * 60 + 5))
        #expect(try await eventually { try outbox.counts().records == 0 })
        await uploader.stop()

        let submitted = await transport.submittedBatches
        let inRange = Set((5...12).map { Synth.uid($0).uuidString } + [Synth.uid(31).uuidString])
        // 删除开始之后，这段时间里的批次一条也没有再发出去。
        let afterErase = submitted.drop { !$0.duringErase }
        #expect(afterErase.allSatisfy { !inRange.contains($0.id) }, "\(afterErase.filter { inRange.contains($0.id) })")
        #expect(!submitted.contains { $0.id == Synth.uid(31).uuidString })
        let stats = try await readPath.statistics()
        #expect(stats.captures == 12)
        for n in 1...20 {
            let present = try await readPath.observation(id: Synth.uid(n * 100 + 1).uuidString) != nil
            #expect(present == !(5...12).contains(n), "batch \(n): present = \(present)")
        }
        let state = try await host.streamState(outbox.streamId)
        #expect(state.contiguousAck == (try outbox.lastAssignedSeq()))
        // Host 的墓碑回到这台设备并被确认。
        #expect(try await eventually { try await Self.device(host)?.behindTombstones == false })
    }

    @Test("an erase while the host is down is kept and carried out before anything else is sent")
    func eraseWhileHostDown() async throws {
        let host = try await TestHost.launch()
        defer { host.cleanup() }
        let dir = temporaryDirectory("erase-down")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        let uploader = OutboxUploader(outbox: outbox, transport: HostIngestTransport(client: host.client(timeout: 3)), options: Self.uploaderOptions())
        for n in 1...6 { try outbox.append(Sealer().seal(Synth.simple(n, at: Double(n) * 60)).batch) }
        try await Self.drain(uploader, outbox, host: host)
        for n in 7...10 { try outbox.append(Sealer().seal(Synth.simple(n, at: Double(n) * 60)).batch) }
        host.kill()
        let start = Synth.at(3 * 60 - 1), end = Synth.at(8 * 60 + 1)
        let readPath = host.readPath()
        await #expect(throws: (any Error).self) {
            try await uploader.erase(from: start, to: end) { try await readPath.eraseRange(from: start, to: end) }
        }
        #expect(try outbox.pendingHostErases().count == 1)
        try await host.start()
        try await Self.drain(uploader, outbox, host: host)
        let after = host.readPath()
        for n in 1...10 {
            let present = try await after.observation(id: Synth.uid(n * 100 + 1).uuidString) != nil
            #expect(present == !(3...8).contains(n), "batch \(n): present = \(present)")
        }
        #expect(try outbox.pendingHostErases().isEmpty)
    }

    @Test("L4 content is sealed on the device, uploaded, and rechecked by the host to the same levels as in-process")
    func l4SealedAndRechecked() async throws {
        let host = try await TestHost.launch()
        defer { host.cleanup() }
        let dir = temporaryDirectory("l4")
        defer { try? FileManager.default.removeItem(at: dir) }
        let reference = try AmaiDatabase(directory: dir.appendingPathComponent("reference"))
        let outbox = try Outbox(directory: dir.appendingPathComponent("outbox"))
        let uploader = OutboxUploader(outbox: outbox, transport: HostIngestTransport(client: host.client()), options: Self.uploaderOptions())

        // 1. 密码管理器（按应用判 L4）、凭据关键词（按文字判 L4）、普通内容。
        let password = Synth.batch(1, at: 10, [
            Synth.windowSurface(Synth.uid(11), title: "Vault", text: .fresh(Synth.text(["Bank login", "Recovery codes"])), app: "1Password", bundle: "com.1password.1password"),
        ])
        let keyword = Synth.batch(2, at: 20, [
            Synth.windowSurface(Synth.uid(21), title: "Notes", text: .fresh(Synth.text(["router password hunter2", "shopping list"]))),
        ])
        // 2. 被篡改的封装：凭据行的 L4 判定被清掉（模拟有缺陷或落后的 Client）。Host 复检后仍是 L4。
        var tampered = Sealer().seal(Synth.batch(3, at: 30, [
            Synth.windowSurface(Synth.uid(31), title: "Notes", text: .fresh(Synth.text(["my password is hunter2", "nothing here"]))),
        ])).batch
        for s in tampered.surfaces.indices {
            for b in tampered.surfaces[s].text.blocks.indices { tampered.surfaces[s].text.blocks[b].l4 = false }
        }
        // 3. 没有声明做过 L4 判定：全部按 L4 保存。
        let unchecked = Sealer(detector: nil).seal(Synth.batch(4, at: 40, [
            Synth.windowSurface(Synth.uid(41), title: "Plain", text: .fresh(Synth.text(["ordinary text"]))),
        ])).batch
        let batches = [Sealer().seal(password).batch, Sealer().seal(keyword).batch, tampered, unchecked]
        for batch in batches {
            try outbox.append(batch)
            _ = try await reference.write(batch, origin: "batch")
        }
        // 4. 规则版本比 Host 新：稍后重试，留在发件箱里，不挡后面的记录。脱敏版本缺失：永久拒绝，进死信区。
        var newer = Sealer().seal(Synth.simple(5, at: 50)).batch
        newer.l4RulesVersion = "rules-99"
        try outbox.append(newer)
        var stale = Sealer().seal(Synth.simple(6, at: 60)).batch
        stale.redactionVersion = 0
        try outbox.append(stale)
        try outbox.append(Sealer().seal(Synth.simple(7, at: 70)).batch)
        _ = await uploader.drain()

        let readPath = host.readPath()
        // 正常封装的三种：Host 复检之后与进程内的存储完全相同。
        for (id, title) in [(11, "password manager"), (21, "keyword"), (41, "unchecked")] {
            let surface = Synth.uid(id).uuidString
            let remote = try #require(try await readPath.observation(id: surface), "\(title) missing on the host")
            let local = try #require(try await reference.observation(id: surface, as: .owner))
            #expect(remote.blocks.map(\.privacyLevel) == local.blocks.map(\.privacyLevel), "\(title)")
            #expect(remote.blocks.map(\.text) == local.blocks.map(\.text), "\(title)")
            #expect(remote.titlePrivacyLevel == local.titlePrivacyLevel, "\(title)")
            #expect(remote.appPrivacyLevel == local.appPrivacyLevel, "\(title)")
        }
        // 被篡改的那批：Host 用自己的规则复检，凭据行仍按 L4 保存（ADR-0020 第 4 条）。进程内的存储信任同一进程里的封装、不复检，
        // 所以这里两边不同——这是复检要守住的那一种情况。
        let tamperedRemote = try #require(try await readPath.observation(id: Synth.uid(31).uuidString))
        #expect(tamperedRemote.blocks.first { $0.text.contains("password") }?.privacyLevel == .cloudProhibited)
        #expect(tamperedRemote.blocks.first { $0.text.contains("nothing") }?.privacyLevel == nil)
        let tamperedLocal = try #require(try await reference.observation(id: Synth.uid(31).uuidString, as: .owner))
        #expect(tamperedLocal.blocks.allSatisfy { $0.privacyLevel == nil })
        let uncheckedRemote = try #require(try await readPath.observation(id: Synth.uid(41).uuidString))
        #expect(uncheckedRemote.blocks.allSatisfy { $0.privacyLevel == .cloudProhibited })
        let passwordRemote = try #require(try await readPath.observation(id: Synth.uid(11).uuidString))
        #expect(passwordRemote.blocks.allSatisfy { $0.privacyLevel == .cloudProhibited })

        // 规则版本较新的那批还在发件箱里（等 Host 升级）；脱敏版本缺失的进了死信区；后面的照常送到。
        let counts = try outbox.counts()
        #expect(counts.batches == 1)
        #expect(counts.deadLetters == 1)
        #expect(try await readPath.observation(id: Synth.uid(501).uuidString) == nil)
        #expect(try await readPath.observation(id: Synth.uid(601).uuidString) == nil)
        #expect(try await readPath.observation(id: Synth.uid(701).uuidString) != nil)
        let pending = try #require(try outbox.next(now: .distantFuture, limit: 10, maxBytes: 1 << 30).first)
        #expect(pending.seq == 5)
        #expect(pending.attempts == 1)
        let state = try await host.streamState(outbox.streamId)
        #expect(state.contiguousAck == 4)
        #expect(state.receivedAboveAck == [6, 7])
    }

    @Test("an image the host already has (HEAD) is not uploaded again")
    func imageAlreadyOnHost() async throws {
        let host = try await TestHost.launch()
        defer { host.cleanup() }
        let dir = temporaryDirectory("dedup")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        let transport = ScriptedTransport(base: HostIngestTransport(client: host.client()))
        let uploader = OutboxUploader(outbox: outbox, transport: transport, options: Self.uploaderOptions())
        try outbox.append(Sealer().sealWithImages(Synth.simple(1, at: 10, image: 5)).batch)
        // 第一次 PUT 成功了，但 Client 没收到结果（这一轮失败）。下一轮先 HEAD：Host 已经有了，不再上传。
        await transport.failAfterUpload(1)
        let first = await uploader.runOnce()
        if case .failed = first {} else { Issue.record("expected the first round to fail, got \(first)") }
        _ = await uploader.drain()
        #expect(try outbox.counts().records == 0)
        #expect(await transport.puts == 1)
        #expect(await transport.headHits == 1)
        let image = try await host.readPath().image(observationId: Synth.uid(101).uuidString, maxHeight: 200)
        if case .image = image {} else { Issue.record("no image on the host: \(String(describing: image))") }
    }

    @Test("one image file shared by two surfaces of a batch is uploaded once and ends up on both")
    func sharedImageInOneBatch() async throws {
        let host = try await TestHost.launch()
        defer { host.cleanup() }
        let dir = temporaryDirectory("shared")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        let transport = ScriptedTransport(base: HostIngestTransport(client: host.client()))
        let uploader = OutboxUploader(outbox: outbox, transport: transport, options: Self.uploaderOptions())
        let picture = Synth.picture(width: 400, height: 300, seed: 5)
        let batch = Synth.batch(1, at: 10, [
            Synth.windowSurface(Synth.uid(11), window: 3, title: "A", text: .fresh(Synth.text(["same picture"])), image: CapturedImage(jpeg: picture, displayPixelHeight: 800)),
            Synth.windowSurface(Synth.uid(12), window: 4, title: "B", text: .fresh(Synth.text(["same picture"])), image: CapturedImage(jpeg: picture, displayPixelHeight: 800), zOrder: 1),
        ])
        let sealed = Sealer().sealWithImages(batch).batch
        #expect(Set(sealed.imageBlobs.keys).count == 1)
        try outbox.append(sealed)
        _ = await uploader.drain()
        #expect(try outbox.counts().records == 0)
        // 发件箱里只有一份文件，只传一次：Host 把暂存留到这一批最后一个引用才用掉，一轮就全部附上。
        #expect(try outbox.counts().blobs == 0)
        #expect(await transport.puts == 1)
        #expect(await uploader.statistics.retryLater == 0)
        let readPath = host.readPath()
        for id in [11, 12] {
            let image = try await readPath.image(observationId: Synth.uid(id).uuidString, maxHeight: 200)
            if case .image = image {} else { Issue.record("surface \(id) has no image: \(String(describing: image))") }
        }
    }
}
