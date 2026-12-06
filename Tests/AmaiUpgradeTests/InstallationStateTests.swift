import AmaiStore
import Foundation
import Testing
@testable import AmaiUpgrade

/// 启动状态的判定。全部是临时目录里的合成数据。
@Suite struct InstallationStateTests {
    private func makePaths() throws -> UpgradePaths {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("amai-upgrade-\(UUID().uuidString)", isDirectory: true)
        let paths = UpgradePaths(
            support: base,
            memory: base.appendingPathComponent("memory", isDirectory: true),
            extracted: base.appendingPathComponent("extracted", isDirectory: true),
            store: base.appendingPathComponent("store", isDirectory: true),
            config: base.appendingPathComponent("config.json")
        )
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return paths
    }

    private func write(_ url: URL, _ text: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func emptyDiskIsFreshAndCreatesNothing() throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.support) }
        let detected = InstallationState.detect(paths)
        #expect(detected.state == .fresh)
        #expect(detected.database == nil)
        #expect(!FileManager.default.fileExists(atPath: paths.store.path))
    }

    @Test func legacyMarkdownNeedsMigration() throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.support) }
        try write(paths.memory.appendingPathComponent("general.md"), "# 综合\n")
        try write(paths.memory.appendingPathComponent("daily/2026-10-19.md"), "# 2026-10-19\n")
        // 归档里的文件不算旧数据。
        try write(paths.memory.appendingPathComponent(".archive/schema-v1/summary.md"), "# 旧\n")
        try write(paths.extracted.appendingPathComponent("2026-10-19/segments.json"), "[]")
        try write(paths.extracted.appendingPathComponent("2026-10-20/observations.json"), "[]")
        let detected = InstallationState.detect(paths)
        #expect(detected.state == .needsMigration(LegacyData(memoryFiles: 2, extractedDays: 1)))
        #expect(!FileManager.default.fileExists(atPath: paths.databaseFile.path))
    }

    @Test func extractedOnlyNeedsMigration() throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.support) }
        try write(paths.extracted.appendingPathComponent("2026-10-19/segments.json"), "[]")
        #expect(InstallationState.detect(paths).state == .needsMigration(LegacyData(memoryFiles: 0, extractedDays: 1)))
    }

    @Test func markerWinsOverMarkdownOnDisk() async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.support) }
        // 已切换的安装：记忆目录里的 Markdown 是导出，不再触发迁移。
        try write(paths.memory.appendingPathComponent("general.md"), "# 综合\n")
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let database = try AmaiDatabase(directory: paths.store)
            try await database.markMemoryTruthDatabase(at: at)
        }
        let detected = InstallationState.detect(paths)
        #expect(detected.state == .current(since: at))
        #expect(detected.database != nil)
    }

    @Test func databaseWithoutMarkerAndWithoutLegacyDataIsFresh() throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.support) }
        _ = try AmaiDatabase(directory: paths.store)
        let detected = InstallationState.detect(paths)
        #expect(detected.state == .fresh)
        #expect(detected.database != nil)
    }

    @Test func unreadableDatabaseIsNeverTreatedAsFreshOrMigrated() throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.support) }
        try write(paths.databaseFile, "this is not a sqlite database, long enough to fail the header check ........")
        try write(paths.memory.appendingPathComponent("general.md"), "# 综合\n")
        let detected = InstallationState.detect(paths)
        #expect(detected.state == .databaseUnusable)
        #expect(detected.database == nil)
        // 原文件原样保留。
        #expect(try String(contentsOf: paths.databaseFile, encoding: .utf8).hasPrefix("this is not"))
    }

    @Test func resolveIsExhaustive() {
        let legacy = LegacyData(memoryFiles: 3, extractedDays: 0)
        let at = Date(timeIntervalSince1970: 1)
        #expect(InstallationState.resolve(databaseExists: false, databaseOpened: false, marker: nil, legacy: LegacyData()) == .fresh)
        #expect(InstallationState.resolve(databaseExists: false, databaseOpened: false, marker: nil, legacy: legacy) == .needsMigration(legacy))
        #expect(InstallationState.resolve(databaseExists: true, databaseOpened: true, marker: nil, legacy: legacy) == .needsMigration(legacy))
        #expect(InstallationState.resolve(databaseExists: true, databaseOpened: true, marker: at, legacy: legacy) == .current(since: at))
        #expect(InstallationState.resolve(databaseExists: true, databaseOpened: false, marker: nil, legacy: LegacyData()) == .databaseUnusable)
    }
}
