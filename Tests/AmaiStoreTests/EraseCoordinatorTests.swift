import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 时间段删除的跨存储编排（原来在 `AppModel.eraseEverything`）：顺序、失败时的处理、记忆生成的暂停与恢复。全部是替身。
@Suite struct EraseCoordinatorTests {
    final class Journal: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var entries: [String] = []
        func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    }

    struct Failure: Error {}

    static func steps(
        _ journal: Journal, device: Bool = true, store: Bool = true, running: Bool = true,
        failDevice: Bool = false, failStore: Bool = false, failScrub: Bool = false
    ) -> EraseCoordinator.Steps {
        var report = EraseReport()
        report.captures = 3
        let result = report
        let eraseDevice: @Sendable (Date, Date) async throws -> Void = { _, _ in
            journal.add("device")
            if failDevice { throw Failure() }
        }
        let eraseStore: @Sendable (Date, Date) async throws -> EraseReport = { _, _ in
            journal.add("store")
            if failStore { throw Failure() }
            return result
        }
        return EraseCoordinator.Steps(
            eraseDevice: device ? eraseDevice : nil,
            eraseStore: store ? eraseStore : nil,
            pauseGeneration: {
                journal.add("pause")
                return running
            },
            resumeGeneration: { journal.add("resume") },
            cancelClassification: { journal.add("cancel-classification") },
            forgetPending: [{ journal.add("forget-spool") }, { journal.add("forget-images") }],
            scrubIndexes: {
                journal.add("scrub")
                if failScrub { throw Failure() }
            }
        )
    }

    static let start = Date(timeIntervalSince1970: 1_792_378_800), end = start.addingTimeInterval(3600)

    @Test("everything is erased in the order that keeps erased data from coming back")
    func order() async throws {
        let journal = Journal()
        let report = try await EraseCoordinator(steps: Self.steps(journal)).erase(from: Self.start, to: Self.end)
        #expect(report.captures == 3)
        #expect(journal.entries == ["device", "pause", "cancel-classification", "forget-spool", "forget-images", "store", "scrub", "resume"])
    }

    @Test("generation that was not running is not resumed; without a store only the device is erased")
    func generationAndMissingStore() async throws {
        let idle = Journal()
        try await EraseCoordinator(steps: Self.steps(idle, running: false)).erase(from: Self.start, to: Self.end)
        #expect(!idle.entries.contains("resume"))

        let deviceOnly = Journal()
        let report = try await EraseCoordinator(steps: Self.steps(deviceOnly, store: false)).erase(from: Self.start, to: Self.end)
        #expect(deviceOnly.entries == ["device"] && report == EraseReport())
    }

    @Test("a device failure stops before anything else; a store failure still scrubs the index and resumes, then throws")
    func failures() async throws {
        let device = Journal()
        await #expect(throws: Failure.self) { try await EraseCoordinator(steps: Self.steps(device, failDevice: true)).erase(from: Self.start, to: Self.end) }
        #expect(device.entries == ["device"])

        let store = Journal()
        await #expect(throws: Failure.self) { try await EraseCoordinator(steps: Self.steps(store, failStore: true)).erase(from: Self.start, to: Self.end) }
        #expect(store.entries.suffix(3) == ["store", "scrub", "resume"])

        let scrub = Journal()
        await #expect(throws: Failure.self) { try await EraseCoordinator(steps: Self.steps(scrub, failScrub: true)).erase(from: Self.start, to: Self.end) }
        #expect(scrub.entries.last == "resume")
    }
}
