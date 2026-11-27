import Foundation
import Testing
@testable import AmaiMemory
@testable import AmaiMemoryMigration

@Suite("Migration archive and restore")
struct MemoryMigrationArchiveTests {
    private let moment = Date(timeIntervalSince1970: 1_800_000_000)

    private func fixture() throws -> MigrationFixture {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        try fixture.write("ideas.md", "不属于任何分区的文件\n")
        try fixture.write(".hidden-note", "隐藏文件也要带上\n")
        try fixture.write(".archive/schema-v1/work/old.md", "更早的归档\n")
        try fixture.write("attachments/image.bin", Data([0x00, 0xFF, 0x10, 0x80]))
        return fixture
    }

    @Test("the archive is an exact copy inside .archive, with a hash for every file; nothing else in the directory changes")
    func archive() throws {
        let fixture = try fixture()
        let before = fixture.snapshot()
        let archive = try MemoryMigrationArchive.archive(root: fixture.root, now: moment)
        #expect(archive.path.hasSuffix("memory/.archive/pre-sqlite-20270115-080000"))

        // 原有的文件一个都没有变；新增的都在 .archive/ 下。
        let after = fixture.snapshot()
        #expect(after.filter { before[$0.key] != nil } == before)
        #expect(after.keys.filter { before[$0] == nil }.allSatisfy { $0.hasPrefix(".archive/pre-sqlite-20270115-080000") })

        // 归档里是除 .archive 之外的全部文件，逐字节相同。
        let expected = before.filter { !$0.key.hasPrefix(".archive/") }
        var copied: [String: String] = [:]
        for path in MemoryMigrationFiles.regularFiles(in: archive, includingHidden: true) {
            copied[path] = SchemaMigration.sha256(try Data(contentsOf: archive.appendingPathComponent(path)))
        }
        #expect(copied == expected && copied.count == 9)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(
            MemoryMigrationArchive.Manifest.self, from: Data(contentsOf: MemoryMigrationArchive.manifestURL(for: archive))
        )
        #expect(manifest.files == expected)
    }

    @Test("an existing archive with the same name is never overwritten")
    func noOverwrite() throws {
        let fixture = try fixture()
        let archive = try MemoryMigrationArchive.archive(root: fixture.root, now: moment)
        let before = fixture.snapshot()
        try fixture.write("work.md", "之后改过的内容\n")
        #expect(throws: MemoryMigrationArchive.ArchiveError.archiveExists("pre-sqlite-20270115-080000")) {
            _ = try MemoryMigrationArchive.archive(root: fixture.root, now: moment)
        }
        #expect(try Data(contentsOf: archive.appendingPathComponent("work.md")) == Data(HardCases.work.utf8))
        var after = fixture.snapshot()
        after["work.md"] = before["work.md"]
        #expect(after == before)
        // 换一个时间可以再归档一次，两份并存。
        let second = try MemoryMigrationArchive.archive(root: fixture.root, now: moment.addingTimeInterval(1))
        #expect(second != archive && FileManager.default.fileExists(atPath: archive.path))
        #expect(throws: MemoryMigrationArchive.ArchiveError.rootMissing) {
            _ = try MemoryMigrationArchive.archive(root: fixture.base.appendingPathComponent("nowhere"))
        }
    }

    @Test("restoring gives back every file; a non-empty target is refused and left untouched")
    func restore() throws {
        let fixture = try fixture()
        let original = fixture.snapshot().filter { !$0.key.hasPrefix(".archive/") }
        let archive = try MemoryMigrationArchive.archive(root: fixture.root, now: moment)

        let target = fixture.base.appendingPathComponent("restored", isDirectory: true)
        let report = try MemoryMigrationArchive.restore(archive: archive, to: target)
        #expect(report.files == 9 && report.checkedAgainstManifest)
        var restored: [String: String] = [:]
        for path in MemoryMigrationFiles.regularFiles(in: target, includingHidden: true) {
            restored[path] = SchemaMigration.sha256(try Data(contentsOf: target.appendingPathComponent(path)))
        }
        #expect(restored == original)
        // 恢复出来的目录旧版代码可以直接读。
        let library = MemoryLibrary(root: target, index: nil, timeZone: MigrationFixture.timeZone)
        #expect(library.document(.finance)?.systemItems.count == 2)

        // 目标非空：拒绝，里面的文件不动。
        #expect(throws: MemoryMigrationArchive.ArchiveError.targetNotEmpty) {
            _ = try MemoryMigrationArchive.restore(archive: archive, to: target)
        }
        let occupied = fixture.base.appendingPathComponent("occupied", isDirectory: true)
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        try Data("已有的文件".utf8).write(to: occupied.appendingPathComponent("work.md"))
        #expect(throws: MemoryMigrationArchive.ArchiveError.targetNotEmpty) {
            _ = try MemoryMigrationArchive.restore(archive: archive, to: occupied)
        }
        #expect(try Data(contentsOf: occupied.appendingPathComponent("work.md")) == Data("已有的文件".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: occupied.path) == ["work.md"])
        // 空目录可以。
        let empty = fixture.base.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(try MemoryMigrationArchive.restore(archive: archive, to: empty).files == 9)
        #expect(throws: MemoryMigrationArchive.ArchiveError.archiveMissing) {
            _ = try MemoryMigrationArchive.restore(archive: fixture.base.appendingPathComponent("no-archive"), to: fixture.base.appendingPathComponent("x"))
        }
    }

    @Test("an archive that was changed after it was made is detected, and nothing is left in the target")
    func tampered() throws {
        let fixture = try fixture()
        let archive = try MemoryMigrationArchive.archive(root: fixture.root, now: moment)
        try Data("被改过".utf8).write(to: archive.appendingPathComponent("finance.md"))
        let target = fixture.base.appendingPathComponent("restored", isDirectory: true)
        #expect(throws: MemoryMigrationArchive.ArchiveError.hashMismatch("finance.md")) {
            _ = try MemoryMigrationArchive.restore(archive: archive, to: target)
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        // 归档里少了文件也一样。
        try FileManager.default.removeItem(at: archive.appendingPathComponent("finance.md"))
        #expect(throws: MemoryMigrationArchive.ArchiveError.hashMismatch("finance.md")) {
            _ = try MemoryMigrationArchive.restore(archive: archive, to: target)
        }
    }

    @Test("the import ignores the archive and the round trip still passes after archiving")
    func importAfterArchive() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        _ = try MemoryMigrationArchive.archive(root: fixture.root, now: moment)
        let report = try await fixture.importer.run()
        #expect(report.issues.allSatisfy { $0.kind != .unsupportedFile })
        #expect(try await fixture.verifier().run().canSwitch)
    }
}
