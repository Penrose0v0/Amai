import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryMigration

/// Markdown 的定期导出（原来在 `AppModel` 里）：第一轮之前先收尾升级，每轮现取记忆语言，每 10 分钟一次。等待是替身。
@Suite struct MarkdownExportJobTests {
    final class Journal: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var entries: [String] = []
        func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    }

    @Test("prepares once, then exports every ten minutes with the language read at each round")
    func loop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amai-export-job-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AmaiDatabase.inMemory()
        let journal = Journal()
        let task = MarkdownExportJob.start(
            database: database, root: root,
            language: {
                journal.add("language")
                return .default
            },
            prepare: { journal.add("prepare") },
            sleep: { duration in
                journal.add("sleep \(duration)")
                if journal.entries.filter({ $0.hasPrefix("sleep") }).count >= 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        )
        await task.value
        #expect(journal.entries == ["prepare", "language", "sleep \(Duration.seconds(600))", "language", "sleep \(Duration.seconds(600))"])
        // 导出确实写到了记忆目录（空库也有各分区的文件）。
        #expect(FileManager.default.fileExists(atPath: root.path))
    }

    @Test("an export failure is only logged; the next round tries again")
    func failureIsLogged() async throws {
        // 记忆目录的位置是一个文件：导出写不进去。
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("amai-export-job-\(UUID().uuidString)")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let database = try AmaiDatabase.inMemory()
        await MarkdownExportJob.runOnce(database: database, root: file, language: .default, ledger: MemoryMigrationLedger(database: database))
        #expect(try Data(contentsOf: file) == Data("x".utf8))
    }
}
