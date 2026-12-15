import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiBridge

/// 启动时的维护（原来在 `AppModel` 里）：三步的顺序，一步出错不影响下一步；正式的三步作用在真的主数据库上。
@Suite struct StartupMaintenanceTests {
    final class Journal: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var entries: [String] = []
        func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    }

    struct Failure: Error {}

    @Test("the three steps run in order and a failing step does not stop the next")
    func orderAndFailures() async {
        let journal = Journal()
        await StartupMaintenance.run(.init(
            integrityCheck: { journal.add("integrity"); throw Failure() },
            recheckCloudProhibition: { journal.add("recheck"); throw Failure() },
            sweepBlobs: { journal.add("sweep"); return BlobSweepReport() }
        ))
        #expect(journal.entries == ["integrity", "recheck", "sweep"])
    }

    /// 旧版规则：什么都不判为 L4。
    struct NothingProhibited: CloudProhibitionDetecting {
        let version = "rules-0"
        func isCloudProhibited(text: String, in context: PrivacyContext) -> Bool { false }
    }

    @Test("the standard steps re-run the local L4 check on content checked by older rules")
    func standardSteps() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AmaiDatabase(directory: dir)
        let old = ObservationBridge(store: store, detector: NothingProhibited(), origin: "test")
        let id = UUID()
        try await old.ingest(CaptureBatch(
            id: UUID(), wallTime: at(0), monoTime: 1, trigger: CaptureTrigger(.timer),
            surfaces: [CapturedSurface(
                id: id, scope: .window, appName: "Terminal", bundleId: "com.apple.Terminal", windowTitle: "终端",
                text: .fresh(OCRResult(lines: [OCRLine(text: "git status", confidence: 0.9), OCRLine(text: "password: hunter2", confidence: 0.9)]))
            )]
        ))
        #expect(try await store.observation(id: id.uuidString, as: .owner)?.blocks.allSatisfy { $0.privacyLevel == nil } == true)
        await StartupMaintenance.run(.standard(store: store, bridge: ObservationBridge(store: store, origin: "test")))
        let blocks = try #require(try await store.observation(id: id.uuidString, as: .owner)).blocks
        #expect(blocks.map(\.privacyLevel) == [nil, .cloudProhibited])
        // 没有 Bridge（没有检测器）时不补做，其余照常。
        await StartupMaintenance.run(.standard(store: store, bridge: nil))
    }
}
