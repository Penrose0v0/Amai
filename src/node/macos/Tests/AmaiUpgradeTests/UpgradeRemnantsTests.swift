import Foundation
import Testing
@testable import AmaiUpgrade

/// 升级后留下的旧数据与备份：能列出来、能删掉，而且只删它自己认得的路径。全部是临时目录里的合成数据。
@Suite struct UpgradeRemnantsTests {
    private func makePaths() throws -> UpgradePaths {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("amai-remnants-\(UUID().uuidString)", isDirectory: true)
        let support = base.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return UpgradePaths(
            support: support,
            memory: base.appendingPathComponent("memory", isDirectory: true),
            extracted: support.appendingPathComponent("extracted", isDirectory: true),
            store: support.appendingPathComponent("store", isDirectory: true),
            config: support.appendingPathComponent("config.json")
        )
    }

    private func write(_ url: URL, _ text: String = "synthetic") throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func nothingToReportOnAFreshInstall() throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.support.deletingLastPathComponent()) }
        // 应用每次启动都会创建空的 extracted/：不算。
        try FileManager.default.createDirectory(at: paths.extracted, withIntermediateDirectories: true)
        try write(paths.config, "{}")
        try write(paths.store.appendingPathComponent("amai.sqlite"))
        try write(paths.memory.appendingPathComponent("general.md"))
        #expect(UpgradeRemnants.scan(paths).isEmpty)
    }

    @Test func listsAndRemovesOnlyLegacyDataAndBackups() throws {
        let paths = try makePaths()
        let base = paths.support.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: base) }
        // 要保留的：主数据库、配置、当前的 Markdown 导出、助手的索引、原始缓冲。
        let kept = [
            paths.config,
            paths.store.appendingPathComponent("amai.sqlite"),
            paths.memory.appendingPathComponent("general.md"),
            paths.memory.appendingPathComponent("daily/2026-12-01.md"),
            paths.memory.appendingPathComponent(".conflicts/general.md"),
            paths.support.appendingPathComponent("index/assistant.sqlite"),
            paths.support.appendingPathComponent("index/assistant-recall.sqlite"),
            paths.support.appendingPathComponent("raw/2026-12-01/segment.mov"),
        ]
        // 旧数据与备份。
        let remnants = [
            paths.extracted.appendingPathComponent("2026-10-19/segments.json"),
            paths.support.appendingPathComponent("extracted.bak-20261020-132252/2026-10-19/segments.json"),
            paths.support.appendingPathComponent("snapshots/2026-10-19/general.md"),
            paths.support.appendingPathComponent("upgrade-backup-20261207-101500/manifest.json"),
            paths.support.appendingPathComponent("switch-archive-20261128-143359/amai-before-switch.sqlite"),
            paths.memory.appendingPathComponent(".archive/pre-sqlite-20261207-101500/general.md"),
            paths.memory.appendingPathComponent(".archive/schema-v1/summary.md"),
            paths.support.appendingPathComponent("index/memory.sqlite"),
            paths.support.appendingPathComponent("index/consolidation.json"),
        ]
        for url in kept + remnants { try write(url) }

        let items = UpgradeRemnants.scan(paths)
        #expect(Set(items.map(\.kind)) == Set(UpgradeRemnants.Item.Kind.allCases))
        #expect(items.allSatisfy { $0.bytes > 0 })
        #expect(items.count == 9)

        #expect(UpgradeRemnants.remove(items, from: paths).isEmpty)
        for url in remnants { #expect(!FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) 应当已删除") }
        for url in kept { #expect(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) 不应被删除") }
        #expect(UpgradeRemnants.scan(paths).isEmpty)
    }

    @Test func refusesPathsItDidNotList() throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.support.deletingLastPathComponent()) }
        let database = paths.store.appendingPathComponent("amai.sqlite")
        try write(database)
        let forged = UpgradeRemnants.Item(kind: .backup, url: database, bytes: 1)
        #expect(UpgradeRemnants.remove([forged], from: paths) == [forged])
        #expect(FileManager.default.fileExists(atPath: database.path))
    }
}
