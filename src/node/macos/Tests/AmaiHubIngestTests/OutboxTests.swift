import AmaiCore
import AmaiProtocol
import AmaiSealing
import Foundation
import Testing
@testable import AmaiHubIngest

/// 发件箱本身（不需要 Hub）：序号、持久化、上限与缺口、删除、事后识别的等待、只存已封装的内容、文件权限。
@Suite("Outbox")
struct OutboxTests {
    static func sealed(_ batch: CaptureBatch, images: Bool = false) -> SealedBatch {
        images ? Sealer().sealWithImages(batch).batch : Sealer().seal(batch).batch
    }

    @Test("records get increasing sequence numbers that survive reopening, and the stream id stays")
    func sequenceAndReopen() throws {
        let dir = temporaryDirectory("outbox-seq")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try Outbox(directory: dir)
        #expect(try first.append(Self.sealed(Synth.simple(1, at: 0))) == .appended(seq: 1))
        #expect(try first.append(Self.sealed(Synth.simple(2, at: 10))) == .appended(seq: 2))
        let stream = first.streamId
        let reopened = try Outbox(directory: dir)
        #expect(reopened.streamId == stream)
        #expect(try reopened.append(Self.sealed(Synth.simple(3, at: 20))) == .appended(seq: 3))
        let records = try reopened.next(now: Date(), limit: 10, maxBytes: 1 << 20)
        #expect(records.map(\.seq) == [1, 2, 3])
        try reopened.conclude(seq: 2, token: records[1].token)
        try reopened.concludeThrough(1)
        #expect(try reopened.next(now: Date(), limit: 10, maxBytes: 1 << 20).map(\.seq) == [3])
    }

    @Test("the outbox holds only sealed content: credentials are redacted and files are private")
    func onlySealedContent() throws {
        let dir = temporaryDirectory("outbox-sealed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        let secret = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"
        let batch = Synth.batch(1, at: 0, [
            Synth.windowSurface(
                Synth.uid(11), title: "zsh — \(secret)", text: .fresh(Synth.text(["export ANTHROPIC_API_KEY=\(secret)", "ok"])),
                image: CapturedImage(jpeg: Synth.picture(width: 400, height: 300, seed: 1), displayPixelHeight: 800)
            ),
        ])
        try outbox.append(Self.sealed(batch, images: true))
        // 扫一遍发件箱目录下的全部文件：没有未脱敏的凭据。
        let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        var scanned = 0
        for file in files where !file.hasDirectoryPath {
            guard let data = try? Data(contentsOf: file) else { continue }
            scanned += 1
            #expect(data.range(of: Data(secret.utf8)) == nil, "\(file.lastPathComponent) contains the credential")
        }
        #expect(scanned >= 2)
        let mode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)
        let blobs = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("blobs").path)
        #expect(blobs.count == 1)
        let blobMode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("blobs/\(blobs[0])").path)[.posixPermissions] as? NSNumber
        #expect(blobMode?.intValue == 0o600)
    }

    @Test("over the record limit the oldest records become a gap notice that occupies their sequence numbers")
    func capacityGap() throws {
        let dir = temporaryDirectory("outbox-cap")
        defer { try? FileManager.default.removeItem(at: dir) }
        var limits = Outbox.Limits()
        limits.maxRecords = 10
        limits.maxAge = nil
        let outbox = try Outbox(directory: dir, limits: limits)
        for n in 1...11 { try outbox.append(Self.sealed(Synth.simple(n, at: Double(n)))) }
        let counts = try outbox.counts()
        #expect(counts.gapsDeclared == 1)
        #expect(counts.droppedBatches == 2)
        let records = try outbox.next(now: Date(), limit: 100, maxBytes: 1 << 30)
        let gap = try #require(records.first)
        #expect(gap.kind == .gap)
        #expect(gap.seq == 1 && gap.lastSeq == 2)
        let notice = try Amai_V1_GapNotice(serializedBytes: gap.body)
        #expect(notice.seqFrom == 1 && notice.seqTo == 2 && notice.reason == "capacity" && notice.droppedBatches == 2)
        #expect(notice.startTime.date == Synth.at(1) && notice.endTime.date == Synth.at(2))
        #expect(records.dropFirst().map(\.seq) == Array(3...11))
        // 水位越过 1 但没越过 2：缺口还在（整段都不大于水位才删）。
        try outbox.concludeThrough(1)
        #expect(try outbox.next(now: Date(), limit: 1, maxBytes: 1 << 30).first?.kind == .gap)
        try outbox.concludeThrough(2)
        #expect(try outbox.next(now: Date(), limit: 1, maxBytes: 1 << 30).first?.seq == 3)
    }

    @Test("over the byte limit images are dropped first, with their own gap notice")
    func imagesFirst() throws {
        let dir = temporaryDirectory("outbox-bytes")
        defer { try? FileManager.default.removeItem(at: dir) }
        // 先量一批（文字加一张图）有多大，上限设成大约三批半。
        let probe = try Outbox(directory: dir.appendingPathComponent("probe"))
        try probe.append(Self.sealed(Synth.simple(99, at: 0, image: 99), images: true))
        let one = try probe.counts().bytes
        var limits = Outbox.Limits()
        limits.maxAge = nil
        limits.maxBytes = one * 7 / 2
        let outbox = try Outbox(directory: dir.appendingPathComponent("box"), limits: limits)
        for n in 1...6 {
            try outbox.append(Self.sealed(Synth.simple(n, at: Double(n), image: n), images: true))
        }
        let counts = try outbox.counts()
        #expect(counts.droppedImages > 0)
        #expect(counts.droppedBatches == 0)
        #expect(counts.bytes <= limits.maxBytes)
        let records = try outbox.next(now: Date(), limit: 100, maxBytes: 1 << 30)
        #expect(records.filter { $0.kind == .batch }.count == 6)
        let gaps = records.filter { $0.kind == .gap }
        #expect(gaps.count >= 1)
        for gap in gaps {
            let notice = try Amai_V1_GapNotice(serializedBytes: gap.body)
            #expect(notice.droppedBatches == 0 && notice.droppedImages > 0 && notice.seqFrom == gap.seq && notice.seqTo == gap.seq)
        }
        // 去掉图像的批次里不再引用图像，图像文件也删了。
        let stripped = try #require(records.first { $0.kind == .batch && $0.blobs.isEmpty })
        let message = try Amai_V1_SealedBatch(serializedBytes: stripped.body)
        #expect(message.surfaces.allSatisfy { !$0.hasImage })
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("box/blobs").path)
        #expect(files.count == counts.blobs)
    }

    @Test("erasing a time range replaces its records with erased gaps and keeps later appends in the range out")
    func eraseRange() throws {
        let dir = temporaryDirectory("outbox-erase")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        for n in 1...6 { try outbox.append(Self.sealed(Synth.simple(n, at: Double(n) * 60))) }
        let id = try outbox.erase(from: Synth.at(120), to: Synth.at(240))
        let records = try outbox.next(now: Date(), limit: 100, maxBytes: 1 << 30)
        #expect(records.map(\.kind) == [.batch, .gap, .batch, .batch])
        let gap = records[1]
        #expect(gap.seq == 2 && gap.lastSeq == 4)
        #expect(try Amai_V1_GapNotice(serializedBytes: gap.body).reason == "erased")
        #expect(try outbox.append(Self.sealed(Synth.simple(7, at: 180))) == .erased)
        #expect(try outbox.pendingHubErases().map(\.id) == [id])
        try outbox.markHubErased(id)
        #expect(try outbox.pendingHubErases().isEmpty)
    }

    @Test("a write interrupted before its commit leaves no record and no file; later writes continue")
    func interruptedWrite() throws {
        let dir = temporaryDirectory("outbox-crash")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ok = try Outbox(directory: dir)
        try ok.append(Self.sealed(Synth.simple(1, at: 1)))
        struct Boom: Error {}
        let failing = try Outbox(directory: dir, limits: Outbox.Limits(), now: { Date() }, beforeCommit: { throw Boom() })
        #expect(throws: Boom.self) { try failing.append(Self.sealed(Synth.simple(2, at: 2, image: 2), images: true)) }
        let reopened = try Outbox(directory: dir)
        #expect(try reopened.next(now: Date(), limit: 10, maxBytes: 1 << 30).map(\.seq) == [1])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("blobs").path).isEmpty)
        #expect(try reopened.append(Self.sealed(Synth.simple(3, at: 3))) == .appended(seq: 2))
    }

    @Test("an image that one record's conclusion releases while another record appends the same image stays on disk")
    func releaseDuringAppendOfTheSameImage() throws {
        let dir = temporaryDirectory("outbox-same-image")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = Self.sealed(Synth.simple(1, at: 1, image: 7), images: true)
        let second = Self.sealed(Synth.simple(2, at: 2, image: 7), images: true)
        func imageHash(_ batch: SealedBatch) -> String? {
            batch.surfaces.compactMap { surface -> String? in
                if case .encoded(let image) = surface.image { return image.sha256 }
                return nil
            }.first
        }
        let sha = try #require(imageHash(first))
        #expect(imageHash(second) == sha)
        final class Shared: @unchecked Sendable {
            var outbox: Outbox?
            var armed = false
            let concluded = DispatchSemaphore(value: 0)
        }
        let shared = Shared()
        // 第二次追加写好图像文件、还没写记录时，另一个线程给第一条记录下结论（释放同一张图）。修复之前结论在这时完成，
        // 事后删掉了第二条记录要用的文件；现在它要等追加结束，这里等待超时后继续。
        let outbox = try Outbox(directory: dir, limits: Outbox.Limits(), now: { Date() }, beforeCommit: nil, afterImageFiles: {
            guard shared.armed else { return }
            shared.armed = false
            DispatchQueue.global().async {
                let token = try? shared.outbox?.next(now: Date(), limit: 1, maxBytes: 1 << 30).first?.token
                try? shared.outbox?.conclude(seq: 1, token: token ?? 0)
                shared.concluded.signal()
            }
            _ = shared.concluded.wait(timeout: .now() + 0.5)
        })
        shared.outbox = outbox
        #expect(try outbox.append(first) == .appended(seq: 1))
        shared.armed = true
        #expect(try outbox.append(second) == .appended(seq: 2))
        _ = shared.concluded.wait(timeout: .now() + 5)
        let records = try outbox.next(now: Date(), limit: 10, maxBytes: 1 << 30)
        #expect(records.map(\.seq) == [2])
        #expect(records.first?.blobs.map(\.sha256) == [sha])
        #expect(outbox.blobData(sha) != nil)
    }

    @Test("deferred surfaces wait on the device; completions are written once and only while pending")
    func deferredQueue() throws {
        let dir = temporaryDirectory("outbox-deferred")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = try Outbox(directory: dir)
        let reader = CGRect(x: 700, y: 100, width: 500, height: 400)
        let a = DeferredRecognition.locate(reason: "deferred", rawRef: "seg.mp4#4", coverage: reader, visibleRegion: [reader], display: Synth.display)!
        try outbox.append(Self.sealed(Synth.batch(1, at: 10, [
            Synth.windowSurface(Synth.uid(11), frame: reader, title: "Reading", text: .deferred(a)),
        ])))
        try outbox.append(Self.sealed(Synth.batch(2, at: 20, [
            Synth.windowSurface(Synth.uid(21), frame: reader, title: "Reading", text: .deferred(DeferredRecognition(
                reason: "deferred", rawRef: "seg.mp4#5", region: a.region, coverage: a.coverage, sameAs: Synth.uid(11)
            ))),
        ])))
        let tasks = try outbox.pendingRecognitions(now: Date(), limit: 10)
        #expect(tasks.count == 1)
        #expect(tasks[0].targets.map(\.observationId) == [Synth.uid(11).uuidString, Synth.uid(21).uuidString])
        #expect(tasks[0].frame == reader)
        let completions = Sealer().sealRecognition(Synth.text(["hello"]), for: tasks[0].targets.map { ($0.observationId, $0.context) })
        let written = try outbox.complete(completions)
        #expect(written.allSatisfy { $0.wallTime != nil })
        #expect(try outbox.complete(completions).allSatisfy { $0.wallTime == nil })
        #expect(try outbox.counts().recognitions == 2)
        #expect(try outbox.pendingRecognitions(now: Date(), limit: 10).isEmpty)
    }

    @Test("an unreadable outbox is set aside, removed after 30 days or by any erase, and replaced by a new stream")
    func unreadableOutbox() throws {
        let root = temporaryDirectory("outbox-aside")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("outbox")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("this is not a database".utf8).write(to: dir.appendingPathComponent("outbox.sqlite"))
        // 一份 40 天前留下的。
        let old = root.appendingPathComponent("outbox.unreadable-\(Int(Date().addingTimeInterval(-40 * 86400).timeIntervalSince1970))")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let outbox = try Outbox(directory: dir)
        let aside = try #require(outbox.recoveredFrom)
        #expect(FileManager.default.fileExists(atPath: aside.appendingPathComponent("outbox.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(try outbox.append(Self.sealed(Synth.simple(1, at: 1))) == .appended(seq: 1))
        // 任何一次时间段删除都整个删掉旁置的发件箱（不论范围）。
        try outbox.erase(from: Synth.at(1000), to: Synth.at(2000))
        #expect(!FileManager.default.fileExists(atPath: aside.path))
    }
}
