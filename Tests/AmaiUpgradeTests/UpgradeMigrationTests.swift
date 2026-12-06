import AmaiCore
import AmaiMemory
import AmaiMemoryAgent
import AmaiMemoryMigration
import AmaiStore
import Foundation
import Testing
@testable import AmaiUpgrade

// 升级迁移的测试。全部是临时目录里的合成数据。
//
// 每个套件都是 `.serialized`：一个用例要建几个数据库、跑一到三次完整的迁移，几十个用例同时跑会把
// 协作线程池占满，拖慢别的套件里按墙上时间断言的测试。

/// 迁移的数量（与路径、时间无关的部分）：用来比较"被打断后重来"与"一次跑完"的结果。
private struct Counts: Equatable, Sendable {
    var memories: Int
    var history: Int
    var notes: Int
    var activities: Int
    var allowedDifferences: Int
    var exportConflicts: Int

    init(_ summary: UpgradeMigration.Summary) {
        memories = summary.memories
        history = summary.history
        notes = summary.notes
        activities = summary.activities
        allowedDifferences = summary.allowedDifferences
        exportConflicts = summary.exportConflicts
    }
}

/// 简体中文示例一次跑完的结果。每种现场只算一次：几十个用例都要拿它作对照。
private func referenceCounts(shadow: Bool = false) async throws -> Counts {
    try await ReferenceRuns.shared.counts(shadow: shadow)
}

private actor ReferenceRuns {
    static let shared = ReferenceRuns()
    private var runs: [Bool: Task<Counts, any Error>] = [:]

    func counts(shadow: Bool) async throws -> Counts {
        if let running = runs[shadow] { return try await running.value }
        let task = Task {
            let fixture = try UpgradeFixture()
            try fixture.installSample()
            if shadow { _ = try await fixture.installShadowDatabase() }
            return Counts(try await fixture.migration().run())
        }
        runs[shadow] = task
        return try await task.value
    }
}

private func isCurrent(_ state: InstallationState) -> Bool {
    if case .current = state { true } else { false }
}

private func needsMigration(_ state: InstallationState) -> Bool {
    if case .needsMigration = state { true } else { false }
}

// MARK: - 正常路径

@Suite("Upgrade migration: the happy path", .serialized)
struct UpgradeMigrationHappyPathTests {
    @Test("synthetic v0.2.1 data in each language migrates, exports and leaves a complete backup", arguments: [
        ("", MemoryLanguage.zhHans), ("-en", .en), ("-ja", .ja),
    ])
    func samples(suffix: String, language: MemoryLanguage) async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample(suffix)
        let before = try fixture.sources()
        #expect(fixture.state == .needsMigration(LegacyData(memoryFiles: 7, extractedDays: 1)))

        let steps = Recorder<UpgradeMigration.Step>()
        let summary = try await fixture.migration(language: language).run { steps.append($0) }
        #expect(steps.values == UpgradeMigration.Step.allCases)
        #expect(summary.memories == 16 && summary.history == 3 && summary.notes == 9 && summary.activities == 10)
        #expect(summary.exportConflicts == 0 && !summary.exportPending && summary.unmanagedFiles == 0)
        #expect(summary.retiredShadowMemories == 0 && summary.removedShadowActivities == 0)

        // 启动状态与日志。
        #expect(fixture.state == .current(since: UpgradeFixture.now))
        let last = try #require(UpgradeMigration.lastRun(paths: fixture.paths))
        #expect(last.state == .completed && last.step == .exporting && last.summary == summary)
        UpgradeFixture.expectContentFree(last.diagnostics)
        #expect(await fixture.recover(language: language) == .none)

        // 备份目录：配置的副本与哈希清单；迁移之前没有数据库，所以没有快照；演练库已经删掉。
        #expect(fixture.backups.count == 1)
        let backup = try #require(fixture.backups.first)
        #expect(backup.lastPathComponent == summary.backupDirectory.lastPathComponent)
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.path).sorted() == [
            "config.json", "manifest.json", "shadow-activities-removed.json",
        ])
        #expect(try Data(contentsOf: backup.appendingPathComponent("config.json")) == before.config)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(UpgradeManifest.self, from: Data(contentsOf: backup.appendingPathComponent("manifest.json")))
        #expect(manifest.memory == before.memory && manifest.extracted == before.extracted)

        // 记忆目录的归档与迁移之前逐文件相同；`extracted/` 与配置没有动。
        #expect(fixture.memoryArchives.count == 1)
        #expect(try UpgradeFiles.hashes(in: summary.memoryArchive, includingIgnored: true) == before.memory)
        let after = try fixture.sources()
        #expect(after.extracted == before.extracted && after.config == before.config)

        // 导出：七个文件都换成了数据库的版本（条目带上了稳定标识），手写内容原样在。
        #expect(Set(after.memory.keys) == Set(before.memory.keys))
        #expect(after.memory.allSatisfy { before.memory[$0.key] != $0.value })
        let work = try fixture.readMemory("work.md")
        #expect(work.contains("id:m-"))
        if suffix.isEmpty { #expect(work.contains("这里是我自己写的项目笔记，**Amai 不会改动**。\n\n- 每周五整理一次进度\n")) }

        // 数据库里的数量与游标：示例的最后一条活动在 24 小时以内，游标对齐到它的结束时间。
        let database = try AmaiDatabase(directory: fixture.paths.store)
        let stats = try await database.derivedStatistics()
        #expect(stats.memories == 19 && stats.notes == 9 && stats.activities == 10)
        #expect(stats.activeMemoriesByCategory.values.reduce(0, +) == 16)
        let end = UpgradeFixture.date("2026-11-07 17:35")
        let day = UpgradeFixture.date("2026-11-07 00:00")
        #expect(try await database.cursor(MemoryGenerationScheduler.incrementalCursor) == end)
        #expect(try await database.cursor(MemoryGenerationScheduler.dayCloseCursor) == day)
        #expect(try await database.cursor(MemoryGenerationScheduler.fallbackIncrementalCursor) == end)
        #expect(try await database.cursor(MemoryGenerationScheduler.fallbackDayCloseCursor) == day)
        try database.close()
    }

    @Test("without extracted/, the timeline is rebuilt from the daily files")
    func withoutExtracted() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample(extracted: false, config: false)
        let id = UUID()
        try fixture.writeMemory("daily/2026-11-05.md", """
            # 2026-11-05

            ## 时间线

            <!-- amai:timeline:begin · x -->
            - 09:00–10:30 只在 Markdown 里留着的活动 <!-- seg:\(id.uuidString) conf:0.75 src:mlx:test -->
              片段数据已经不在了。
            <!-- amai:timeline:end -->

            """)
        let before = try fixture.sources()
        let summary = try await fixture.migration().run()
        #expect(summary.memories == 16 && summary.activities >= 1)
        #expect(isCurrent(fixture.state))
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.extracted.path))
        #expect(!FileManager.default.fileExists(atPath: summary.backupDirectory.appendingPathComponent("config.json").path))
        #expect(try UpgradeFiles.hashes(in: summary.memoryArchive, includingIgnored: true) == before.memory)
        let database = try AmaiDatabase(directory: fixture.paths.store)
        let rebuilt = try #require(try await database.activity(id: id.uuidString, as: .owner))
        #expect(rebuilt.start == UpgradeFixture.date("2026-11-05 09:00") && rebuilt.end == UpgradeFixture.date("2026-11-05 10:30"))
        try database.close()
    }

    @Test("an empty daily file does not block the migration and is left where it is")
    func emptyDailyFile() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        // 零字节的 daily（例如被别的程序清空）与只有空白的 daily：没有内容可丢，不应让整次迁移停下。
        try fixture.writeMemory("daily/2026-11-01.md", Data())
        try fixture.writeMemory("daily/2026-11-02.md", "\n  \n")
        let summary = try await fixture.migration().run()
        #expect(summary.memories == 16 && summary.exportConflicts == 0)
        #expect(isCurrent(fixture.state))
        #expect(try fixture.readMemory("daily/2026-11-01.md").isEmpty)
        #expect(try fixture.readMemory("daily/2026-11-02.md") == "\n  \n")
    }

    @Test("an empty or missing memory directory with only extracted/ still migrates", arguments: [true, false])
    func extractedOnly(memoryDirectoryExists: Bool) async throws {
        let fixture = try UpgradeFixture()
        let fm = FileManager.default
        try fm.copyItem(at: UpgradeFixture.samples.appendingPathComponent("timeline-preview"), to: fixture.paths.extracted)
        if memoryDirectoryExists { try fm.createDirectory(at: fixture.paths.memory, withIntermediateDirectories: true) }
        #expect(fixture.state == .needsMigration(LegacyData(memoryFiles: 0, extractedDays: 1)))
        let extracted = try fixture.sources().extracted

        let summary = try await fixture.migration().run()
        #expect(summary.memories == 0 && summary.notes == 0 && summary.activities == 10 && !summary.exportPending)
        #expect(isCurrent(fixture.state))
        #expect(try fixture.sources().extracted == extracted)
        // 旧时间线导出成了当天的 daily 文件。
        #expect(try fixture.readMemory("daily/2026-11-07.md").contains("amai:timeline:begin"))
    }

    @Test("hand-written content outside and inside the system blocks survives byte for byte")
    func handwrittenContent() async throws {
        let fixture = try UpgradeFixture()
        let before = "# 我的档案\r\n\r\n独一无二的记号：区块之前的手写段落，行尾有空格   \r\n\r\ncafe\u{0301} ｆｕｌｌ　ｗｉｄｔｈ 👩‍👩‍👧‍👦\n"
        let block = "\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · 由 Amai 根据每日记录自动维护 -->\n### 偏好\n"
            + "- 喜欢用键盘快捷键 <!-- src:2026-10-19 -->\n  - 我自己加的子条目\n- 去掉了注释的条目\n\n区块里的一段手写说明。\n"
            + "<!-- amai:memory:end -->\n"
        let after = "\n## 我自己的备忘\n\n- 一\n  - 二\n\n\n末尾没有换行"
        try fixture.writeMemory("general.md", before + block + after)
        let diary = "今天身体不太舒服，下午去了医院。\r\n\r\n- 花了 3200 日元\n"
        try fixture.writeMemory("daily/2026-10-20.md", "# 2026-10-20\n\n" + diary)
        try fixture.writeMemory("goals.md", "只有手写内容、没有任何系统区块的文件。\n")

        let summary = try await fixture.migration().run()
        #expect(summary.memories >= 1 && summary.notes >= 4 && summary.exportConflicts == 0)
        let general = try fixture.readMemory("general.md")
        #expect(general.hasPrefix(before) && general.hasSuffix(after))
        // 区块里：手写的子条目与说明原样在；系统条目（包括用户去掉了注释的那条）带上了稳定标识，文字不变。
        #expect(general.contains("  - 我自己加的子条目\n") && general.contains("区块里的一段手写说明。\n"))
        #expect(general.contains("- 喜欢用键盘快捷键 <!-- src:2026-10-19 id:m-") && general.contains("- 去掉了注释的条目 <!-- id:m-"))
        #expect(try fixture.readMemory("daily/2026-10-20.md").contains(diary))
        #expect(try fixture.readMemory("goals.md") == "只有手写内容、没有任何系统区块的文件。\n")
        // 数据库里也逐字节存着。
        let database = try AmaiDatabase(directory: fixture.paths.store)
        #expect(try await database.notes(scope: .day("2026-10-20"), as: .owner).contains { $0.body.contains(diary) })
        #expect(try await database.notes(scope: .category("general"), as: .owner).contains { $0.body.contains("独一无二的记号") })
        try database.close()
    }

    @Test("a memory directory still in the oldest layout is brought to schema v1 first, then migrated")
    func legacyLayout() async throws {
        let fixture = try UpgradeFixture()
        try fixture.writeMemory("summary.md", "# 用户档案\n\n## Amai 整理的长期记忆\n\n<!-- amai:memory:begin · 旧说明 -->\n### 基本背景\n- 某大学研究生 <!-- src:2026-10-19 -->\n<!-- amai:memory:end -->\n")
        try fixture.writeMemory("work/projects/amai.md", "# Amai 项目进展\n\n## 记录\n\n<!-- amai:memory:begin · x -->\n- 搭建评测框架 <!-- src:2026-10-21 -->\n<!-- amai:memory:end -->\n")
        try fixture.writeMemory("goals/plans.md", "# 计划\n\n## 本周\n- 我自己写的：周五前交初稿\n\n## 记录\n\n<!-- amai:memory:begin · x -->\n- 准备组会报告 <!-- src:2026-10-22 -->\n<!-- amai:memory:end -->\n")
        let summary = try await fixture.migration().run()
        #expect(summary.memories == 3 && summary.unmanagedFiles == 0 && summary.exportConflicts == 0)
        #expect(isCurrent(fixture.state))
        // 旧文件在 schema v1 迁移自己的归档里；内容进了新的分区文件与数据库。
        #expect(FileManager.default.fileExists(atPath: fixture.paths.memory.appendingPathComponent(".archive/schema-v1").path))
        #expect(try fixture.readMemory("general.md").contains("- 某大学研究生 <!-- src:2026-10-19 id:m-"))
        #expect(try fixture.readMemory("work.md").contains("搭建评测框架"))
        #expect(try fixture.readMemory("goals.md").contains("- 我自己写的：周五前交初稿"))
        #expect(UpgradeMigration.lastRun(paths: fixture.paths)?.diagnostics.contains("legacyLayoutFilesMigrated=3") == true)
    }

    @Test("an old-layout file that cannot be brought to schema v1 stops the migration before anything is created")
    func legacyLayoutFailure() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        // 只有开始标记、没有结束标记的旧文件：schema v1 迁移拒绝处理它。
        try fixture.writeMemory("summary.md", "# 用户档案\n\n<!-- amai:memory:begin · 旧说明 -->\n- 某大学研究生 <!-- src:2026-10-19 -->\n")
        let sources = try fixture.sources()
        let failure = try await fixture.failure(of: fixture.migration())
        #expect(failure.reason == .underlying("AmaiMemory.SchemaMigration.MigrationError"))
        #expect(failure.step == .preflight && failure.restored && failure.backupDirectory == nil)
        #expect(try fixture.sources() == sources && !fixture.databaseExists && fixture.backups.isEmpty)
        UpgradeFixture.expectContentFree(failure.diagnostics)
    }

    @Test("a memory directory that is itself a symbolic link is detected and migrated in place")
    func symlinkedMemoryDirectory() async throws {
        let fixture = try UpgradeFixture()
        let fm = FileManager.default
        let real = fixture.paths.support.appendingPathComponent("synced/real-memory", isDirectory: true)
        try fm.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: UpgradeFixture.samples.appendingPathComponent("memory-preview"), to: real)
        try fm.createSymbolicLink(at: fixture.paths.memory, withDestinationURL: real)
        #expect(fixture.state == .needsMigration(LegacyData(memoryFiles: 7, extractedDays: 0)))

        let summary = try await fixture.migration().run()
        #expect(summary.memories == 16 && summary.exportConflicts == 0)
        #expect(isCurrent(fixture.state))
        // 链接还是链接；归档与导出都落在它指向的目录里。
        #expect(try fm.destinationOfSymbolicLink(atPath: fixture.paths.memory.path) == real.path)
        #expect(String(decoding: try Data(contentsOf: real.appendingPathComponent("work.md")), as: UTF8.self).contains("id:m-"))
        #expect(try fm.contentsOfDirectory(atPath: real.appendingPathComponent(".archive").path).contains { $0.hasPrefix("pre-sqlite-") })
    }

    @Test("a symbolic link inside the memory directory is not silently skipped: it is listed with the unmanaged files")
    func symlinkInsideMemoryDirectory() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let fm = FileManager.default
        let elsewhere = fixture.paths.support.appendingPathComponent("elsewhere-work.md")
        let link = fixture.paths.memory.appendingPathComponent("work.md")
        try fm.moveItem(at: link, to: elsewhere)
        try fm.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        let target = try Data(contentsOf: elsewhere)

        let failure = try await fixture.failure(of: fixture.migration())
        #expect(failure.reason == .unmanagedFiles(["work.md"]) && failure.restored)
        // 用户知道之后继续：链接与它指向的文件都不动，其余的照常迁移。
        let summary = try await UpgradeMigration(paths: fixture.paths, options: fixture.options(allowsUnmanagedFiles: true)).run()
        #expect(summary.unmanagedFiles == 1 && summary.memories == 10)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == elsewhere.path)
        #expect(try Data(contentsOf: elsewhere) == target)
    }

    @Test("a few hundred memories and activities migrate within a loose time bound")
    func largeSet() async throws {
        let fixture = try UpgradeFixture()
        let categories = ["general", "work", "goals", "health", "finance", "social"]
        for category in categories {
            var text = "# \(category)\n\n手写的开头 \(category)。\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n"
            for section in 0..<6 {
                text += "### 小节 \(section)\n"
                for item in 0..<10 { text += "- \(category) 的第 \(section)-\(item) 条合成记忆 <!-- src:2026-10-\(10 + item) -->\n" }
            }
            text += "<!-- amai:memory:end -->\n\n手写的结尾。\n"
            try fixture.writeMemory("\(category).md", text)
        }
        for index in 0..<40 {
            let day = String(format: "2026-%02d-%02d", 9 + index / 20, 1 + index % 20)
            try fixture.writeMemory("daily/\(day).md", "# \(day)\n\n第 \(index) 天的手写日记。\n")
            try fixture.writeSegments(day: day, (0..<8).map { slot in
                UpgradeFixture.segment(
                    day: day, String(format: "%02d:00", 9 + slot), String(format: "%02d:45", 9 + slot), title: "第 \(index) 天的第 \(slot) 段活动"
                )
            })
        }
        let started = Date()
        let summary = try await fixture.migration().run()
        let elapsed = Date().timeIntervalSince(started)
        #expect(summary.memories == 360 && summary.activities == 320 && summary.notes >= 40 + categories.count)
        #expect(summary.exportConflicts == 0 && !summary.exportPending)
        #expect(elapsed < 120, "took \(elapsed) s")
        #expect(isCurrent(fixture.state))
    }

    @Test("a database left by a shadow run keeps the user's and the agent's new content; duplicates are retired")
    func existingShadowDatabase() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let shadow = try await fixture.installShadowDatabase()
        let databaseBefore = try #require(try fixture.databaseFingerprint())
        #expect(needsMigration(fixture.state))

        let summary = try await fixture.migration().run()
        #expect(summary.memories == 16 && summary.activities == 10)
        #expect(summary.retiredShadowMemories == 1 && summary.removedShadowActivities == 1)
        #expect(isCurrent(fixture.state))

        // 备份：迁移之前的整个数据库（快照的内容与迁移前逐表相同）、影子数据的 JSON、被移除的影子活动。
        let backup = summary.backupDirectory
        #expect(try SQLiteInspector.fingerprint(backup.appendingPathComponent("amai-before-upgrade.sqlite")) == databaseBefore)
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.appendingPathComponent("shadow-export").path).count == 1)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let removed = try decoder.decode(
            ShadowReconciliation.Archive.self, from: Data(contentsOf: backup.appendingPathComponent("shadow-activities-removed.json"))
        )
        #expect(removed.activities.map(\.id) == [shadow.overlappedActivity])

        let database = try AmaiDatabase(directory: fixture.paths.store)
        #expect(try await database.memory(id: shadow.duplicateMemory, as: .owner)?.status == .retired)
        #expect(try await database.memory(id: shadow.confirmedMemory, as: .owner)?.status == .active)
        #expect(try await database.memory(id: shadow.newMemory, as: .owner)?.status == .active)
        #expect(try await database.memory(id: shadow.userMemory, as: .owner)?.status == .active)
        #expect(try await database.activity(id: shadow.overlappedActivity, as: .owner) == nil)
        #expect(try await database.activity(id: shadow.uncoveredActivity, as: .owner) != nil)
        #expect(try await database.statistics().observations == 1)
        // 已经设过的游标不动；没设过的对齐到旧时间线的末尾。
        #expect(try await database.cursor(MemoryGenerationScheduler.incrementalCursor) == shadow.incrementalCursor)
        #expect(try await database.cursor(MemoryGenerationScheduler.fallbackIncrementalCursor) == UpgradeFixture.date("2026-11-07 17:35"))
        try database.close()
        // 用户自己的记忆也在导出里。
        #expect(try fixture.readMemory("general.md").contains("我自己在界面上写下的一条记忆"))
    }

    @Test("running again after a successful migration changes nothing")
    func alreadyMigrated() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        _ = try await fixture.migration().run()
        let sources = try fixture.sources()
        let database = try fixture.databaseFingerprint()
        let journal = try Data(contentsOf: UpgradeJournal.url(in: fixture.paths.support))
        let archives = fixture.memoryArchives

        let failure = try await fixture.failure(of: fixture.migration())
        #expect(failure.reason == .alreadyMigrated && failure.step == .preflight && failure.restored && failure.backupDirectory == nil)
        #expect(try fixture.sources() == sources)
        #expect(try fixture.databaseFingerprint() == database)
        #expect(try Data(contentsOf: UpgradeJournal.url(in: fixture.paths.support)) == journal)
        #expect(fixture.backups.count == 1 && fixture.memoryArchives == archives)
    }

    @Test("files in the memory directory that are not Amai's block the migration until the user allows them, and are never touched")
    func unmanagedFiles() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        try fixture.writeMemory("ideas.md", "不归迁移管的文件：独一无二的记号\n")
        try fixture.writeMemory("attachments/scan.bin", Data([0x00, 0xFF, 0x10, 0x80]))
        let before = try fixture.sources()

        let failure = try await fixture.failure(of: fixture.migration())
        #expect(failure.reason == .unmanagedFiles(["attachments/scan.bin", "ideas.md"]) && failure.step == .rehearsal && failure.restored)
        #expect(failure.diagnostics.contains("unmanaged: ideas.md"))
        UpgradeFixture.expectContentFree(failure.diagnostics)
        #expect(try fixture.sources() == before && !fixture.databaseExists)

        let summary = try await UpgradeMigration(paths: fixture.paths, options: fixture.options(allowsUnmanagedFiles: true)).run()
        #expect(summary.unmanagedFiles == 2 && summary.memories == 16)
        let after = try fixture.sources()
        #expect(after.memory["ideas.md"] == before.memory["ideas.md"])
        #expect(after.memory["attachments/scan.bin"] == before.memory["attachments/scan.bin"])
    }
}

// MARK: - 失败与撤销

@Suite("Upgrade migration: failures are rolled back", .serialized)
struct UpgradeMigrationRollbackTests {
    /// 提交点之前的每一个注入位置，以及失败时所在的步骤。
    static let faultPoints: [(UpgradeMigration.HookPoint, UpgradeMigration.Step)] = [
        (.before(.preflight), .preflight), (.after(.preflight), .preflight),
        (.before(.backup), .backup), (.after(.backup), .backup),
        (.before(.rehearsal), .rehearsal), (.after(.rehearsal), .rehearsal),
        (.before(.importing), .importing), (.importWrite(1), .importing), (.importWrite(23), .importing), (.after(.importing), .importing),
        (.before(.verifying), .verifying), (.after(.verifying), .verifying),
        (.before(.reconciling), .reconciling), (.after(.reconciling), .reconciling),
        (.before(.committing), .committing),
    ]

    @Test("a failure at any step before the commit restores everything, and a second run then succeeds", arguments: faultPoints, [false, true])
    func faultAtEveryStep(point: (UpgradeMigration.HookPoint, UpgradeMigration.Step), existingDatabase: Bool) async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        if existingDatabase { _ = try await fixture.installShadowDatabase() }
        let sources = try fixture.sources()
        let database = try fixture.databaseFingerprint()

        let failure = try await fixture.failure(of: fixture.migration(hook: failing(at: point.0)))
        #expect(failure.step == point.1)
        #expect(failure.reason == .underlying("AmaiUpgradeTests.InjectedFault"))
        #expect(failure.restored)
        UpgradeFixture.expectContentFree(failure.diagnostics)

        // 记忆目录（`.archive/` 之外）、`extracted/`、配置逐字节不变；数据库回到原样。
        #expect(try fixture.sources() == sources)
        #expect(try fixture.databaseFingerprint() == database)
        if !existingDatabase { #expect(!FileManager.default.fileExists(atPath: fixture.paths.store.path)) }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: fixture.paths.support.path).allSatisfy {
            !$0.contains("verify-store") && !$0.contains("upgrade-restore")
        })
        #expect(needsMigration(fixture.state))
        let last = try #require(UpgradeMigration.lastRun(paths: fixture.paths))
        #expect(last.state == .rolledBack && last.step == point.1 && last.summary == nil)
        #expect(await fixture.recover() == .none)

        // 再来一次：与一次跑完的结果相同。
        let summary = try await fixture.migration().run()
        #expect(Counts(summary) == (try await referenceCounts(shadow: existingDatabase)))
        #expect(isCurrent(fixture.state))
        // 上一次失败留下的归档与现在的文件相同：复用，不再复制一份。
        #expect(fixture.memoryArchives.count == 1)
    }

    @Test("content the importer cannot store blocks the switch; the diagnostics name the place, not the text")
    func verificationBlocked() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        var data = Data("# 工作\n\n独一无二的记号：合法的一段\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n- 条目 <!-- src:2026-10-19 -->\n<!-- amai:memory:end -->\n\n坏字节：".utf8)
        data.append(contentsOf: [0xFF, 0xFE, 0x0A])
        try fixture.writeMemory("work.md", data)
        let sources = try fixture.sources()

        let failure = try await fixture.failure(of: fixture.migration())
        guard case .verificationBlocked(let count) = failure.reason else {
            Issue.record("unexpected reason \(failure.reason)")
            return
        }
        #expect(count >= 1 && failure.step == .rehearsal && failure.restored)
        #expect(failure.diagnostics.contains("work.md:11") && failure.diagnostics.contains("invalidUTF8"))
        #expect(failure.diagnostics.contains("blocked: "))
        UpgradeFixture.expectContentFree(failure.diagnostics)
        #expect(!failure.diagnostics.contains("坏字节") && !failure.diagnostics.contains("合法的一段"))
        // 没有切换：数据库没有建，源文件没有动，演练库已经删掉；备份留着。
        #expect(try fixture.sources() == sources && !fixture.databaseExists && needsMigration(fixture.state))
        let backup = try #require(failure.backupDirectory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.path).sorted() == ["config.json", "manifest.json"])
        let journal = String(decoding: try Data(contentsOf: UpgradeJournal.url(in: fixture.paths.support)), as: UTF8.self)
        UpgradeFixture.expectContentFree(journal)
    }

    @Test("not enough disk space stops before anything is created")
    func insufficientDiskSpace() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let sources = try fixture.sources()
        var options = fixture.options()
        options.diskProbe = { _ in DiskProbe(volume: "test", available: 50 << 20) }
        let failure = try await fixture.failure(of: UpgradeMigration(paths: fixture.paths, options: options))
        guard case .insufficientDiskSpace(let needed, let available) = failure.reason else {
            Issue.record("unexpected reason \(failure.reason)")
            return
        }
        let memoryBytes = UpgradeFiles.size(of: fixture.paths.memory)
        #expect(available == 50 << 20 && needed == DiskRequirement.margin + 3 * memoryBytes)
        #expect(failure.step == .preflight && failure.restored && failure.backupDirectory == nil)
        #expect(failure.diagnostics.contains("needed=\(needed) available=\(available)"))
        #expect(try fixture.sources() == sources && !fixture.databaseExists)
        #expect(fixture.backups.isEmpty && fixture.memoryArchives.isEmpty)
    }

    @Test("disk requirements are split by volume")
    func diskRequirementByVolume() throws {
        let fixture = try UpgradeFixture()
        let paths = fixture.paths
        let memory: Int64 = 10 << 20
        let database: Int64 = 100 << 20
        // 同一个卷：记忆 × 3 + 数据库 × 2 + 余量。
        let same = DiskRequirement.check(paths: paths, memoryBytes: memory, databaseBytes: database) { _ in
            DiskProbe(volume: "a", available: 3 * memory + 2 * database + DiskRequirement.margin)
        }
        #expect(same.shortfall == nil)
        let short = DiskRequirement.check(paths: paths, memoryBytes: memory, databaseBytes: database) { _ in
            DiskProbe(volume: "a", available: 3 * memory + 2 * database + DiskRequirement.margin - 1)
        }
        #expect(short.shortfall == DiskRequirement.Shortfall(
            needed: 3 * memory + 2 * database + DiskRequirement.margin, available: 3 * memory + 2 * database + DiskRequirement.margin - 1
        ))
        // 记忆目录在另一个卷上：那个卷只需要放下归档。
        let split = DiskRequirement.check(paths: paths, memoryBytes: memory, databaseBytes: database) { url in
            url == paths.memory
                ? DiskProbe(volume: "memory", available: memory + DiskRequirement.margin)
                : DiskProbe(volume: "data", available: 2 * memory + 2 * database + DiskRequirement.margin)
        }
        #expect(split.shortfall == nil)
        // 读不到剩余空间：不拦。
        #expect(DiskRequirement.check(paths: paths, memoryBytes: memory, databaseBytes: database) { _ in nil }.shortfall == nil)
        #expect(DiskProbe.system(paths.memory.appendingPathComponent("does/not/exist")) != nil)
    }

    @Test("a source file changed while the migration runs stops it; the user's change is kept", arguments: [
        UpgradeMigration.HookPoint.before(.importing), .after(.importing), .before(.verifying),
    ])
    func sourceChanged(point: UpgradeMigration.HookPoint) async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let goals = fixture.paths.memory.appendingPathComponent("goals.md")
        let edited = try Data(contentsOf: goals) + Data("\n迁移期间我又写了一行：独一无二的记号\n".utf8)
        let failure = try await fixture.failure(of: fixture.migration(hook: { reached in
            if reached == point { try edited.write(to: goals) }
        }))
        #expect(failure.reason == .sourceChanged && failure.restored)
        #expect(failure.diagnostics.contains("changed: memory/goals.md"))
        UpgradeFixture.expectContentFree(failure.diagnostics)
        #expect(try Data(contentsOf: goals) == edited)
        #expect(!fixture.databaseExists && needsMigration(fixture.state))
        // 改完之后再迁移：新写的那一行也进了数据库，并回到导出的文件里。
        _ = try await fixture.migration().run()
        #expect(try fixture.readMemory("goals.md").contains("迁移期间我又写了一行"))
        let database = try AmaiDatabase(directory: fixture.paths.store)
        #expect(try await database.notes(scope: .category("goals"), as: .owner).contains { $0.body.contains("迁移期间我又写了一行") })
        try database.close()
    }

    @Test("a change under extracted/ is noticed too")
    func extractedChanged() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let segments = fixture.paths.extracted.appendingPathComponent("2026-11-07/segments.json")
        let failure = try await fixture.failure(of: fixture.migration(hook: { reached in
            if reached == .after(.importing) { try Data("[]".utf8).write(to: segments) }
        }))
        #expect(failure.reason == .sourceChanged && failure.step == .verifying && failure.restored)
        #expect(failure.diagnostics.contains("changed: extracted/2026-11-07/segments.json"))
        #expect(!fixture.databaseExists)
    }

    @Test("a main database that cannot be opened is left exactly as it is")
    func unusableDatabase() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let garbage = Data("this is not a sqlite database, long enough to fail the header check ........".utf8)
        try FileManager.default.createDirectory(at: fixture.paths.store, withIntermediateDirectories: true)
        try garbage.write(to: fixture.paths.databaseFile)
        let sources = try fixture.sources()
        let failure = try await fixture.failure(of: fixture.migration())
        #expect(failure.reason == .databaseUnusable && failure.step == .preflight && failure.restored)
        #expect(try Data(contentsOf: fixture.paths.databaseFile) == garbage)
        #expect(try fixture.sources() == sources)
        #expect(UpgradeMigration.lastRun(paths: fixture.paths) == nil && fixture.backups.isEmpty)
    }

    @Test("cancelling the migration rolls it back")
    func cancellation() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let sources = try fixture.sources()
        let migration = fixture.migration(hook: { reached in
            if reached == .importWrite(10) { withUnsafeCurrentTask { $0?.cancel() } }
        })
        // 放在单独的任务里：被取消的是那个任务，不是测试自己。
        let failure = try await Task { try await fixture.failure(of: migration) }.value
        #expect(failure.reason == .underlying("Swift.CancellationError") && failure.step == .importing && failure.restored)
        #expect(try fixture.sources() == sources && !fixture.databaseExists && needsMigration(fixture.state))
        #expect(Counts(try await fixture.migration().run()) == (try await referenceCounts()))
    }

    @Test("an archive left by a failed attempt is reused only while the files are still the same")
    func archiveReuse() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        _ = try await fixture.failure(of: fixture.migration(hook: failing(at: .before(.importing))))
        _ = try await fixture.failure(of: fixture.migration(hook: failing(at: .before(.importing))))
        #expect(fixture.memoryArchives.count == 1 && fixture.backups.count == 2)
        #expect(UpgradeMigration.lastRun(paths: fixture.paths)?.diagnostics.contains("archiveReused=true") == true)
        // 文件变了：新的归档，旧的留着。
        try fixture.writeMemory("goals.md", try fixture.readMemory("goals.md") + "\n又写了一行\n")
        let before = try fixture.sources()
        let summary = try await fixture.migration().run()
        #expect(fixture.memoryArchives.count == 2)
        #expect(try UpgradeFiles.hashes(in: summary.memoryArchive, includingIgnored: true) == before.memory)
    }
}

// MARK: - 进程被杀掉

@Suite("Upgrade migration: recovery after the process is killed", .serialized)
struct UpgradeMigrationRecoveryTests {
    enum Expected: Sendable {
        /// 提交点之前：撤销。
        case rolledBack
        /// 已经提交、导出没有做完：补完。
        case completedExport
        /// 已经全部完成。
        case nothing
    }

    static let crashPoints: [(UpgradeMigration.HookPoint, Expected)] = [
        (.before(.preflight), .rolledBack), (.after(.preflight), .rolledBack),
        (.before(.backup), .rolledBack), (.after(.backup), .rolledBack),
        (.before(.rehearsal), .rolledBack), (.after(.rehearsal), .rolledBack),
        (.before(.importing), .rolledBack), (.importWrite(7), .rolledBack), (.after(.importing), .rolledBack),
        (.before(.verifying), .rolledBack), (.after(.verifying), .rolledBack),
        (.before(.reconciling), .rolledBack), (.after(.reconciling), .rolledBack),
        (.before(.committing), .rolledBack),
        (.markerWritten, .completedExport), (.after(.committing), .completedExport), (.before(.exporting), .completedExport),
        (.after(.exporting), .nothing),
    ]

    @Test("killed at any point: the next launch either undoes the migration or finishes it", arguments: crashPoints, [false, true])
    func crashAtEveryStep(point: (UpgradeMigration.HookPoint, Expected), existingDatabase: Bool) async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        if existingDatabase { _ = try await fixture.installShadowDatabase() }
        let sources = try fixture.sources()
        let database = try fixture.databaseFingerprint()
        let reference = try await referenceCounts(shadow: existingDatabase)

        let failure = try await fixture.failure(of: fixture.migration(hook: crashing(at: point.0)))
        #expect(!failure.restored)

        // 下次启动：先恢复，再判定状态。
        let recovery = await fixture.recover()
        switch point.1 {
        case .rolledBack:
            #expect(recovery == .rolledBack)
            #expect(needsMigration(fixture.state))
            #expect(try fixture.sources() == sources)
            #expect(try fixture.databaseFingerprint() == database)
            if !existingDatabase { #expect(!FileManager.default.fileExists(atPath: fixture.paths.store.path)) }
            #expect(UpgradeMigration.lastRun(paths: fixture.paths)?.state == .rolledBack)
            #expect(await fixture.recover() == .none)
            #expect(Counts(try await fixture.migration().run()) == reference)
            #expect(isCurrent(fixture.state))
        case .completedExport:
            guard case .completedExport(let summary) = recovery else {
                Issue.record("unexpected recovery \(recovery)")
                return
            }
            #expect(Counts(summary) == reference && !summary.exportPending)
            #expect(isCurrent(fixture.state))
            #expect(await fixture.recover() == .none)
        case .nothing:
            #expect(recovery == .none)
            #expect(isCurrent(fixture.state))
        }
        if point.1 != .rolledBack {
            let last = try #require(UpgradeMigration.lastRun(paths: fixture.paths))
            #expect(last.state == .completed && last.summary?.exportPending == false)
            // 导出做完了：文件是数据库的版本。
            #expect(try fixture.readMemory("work.md").contains("id:m-"))
            #expect(try fixture.sources().extracted == sources.extracted)
        }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: fixture.paths.support.path).allSatisfy {
            !$0.contains("verify-store") && !$0.contains("upgrade-restore")
        })
    }

    @Test("killed in the middle of the rollback: the next launch finishes it", arguments: [
        UpgradeRollback.Stage.started, .snapshotVerified, .walRemoved, .replaced,
    ], [false, true])
    func crashDuringRollback(stage: UpgradeRollback.Stage, existingDatabase: Bool) async throws {
        // 没有旧库时撤销只是删文件，中间没有这几个位置。
        if !existingDatabase, stage != .started { return }
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        if existingDatabase { _ = try await fixture.installShadowDatabase() }
        let sources = try fixture.sources()
        let database = try fixture.databaseFingerprint()

        let failure = try await fixture.failure(of: fixture.migration(hook: { reached in
            if reached == .before(.verifying) { throw InjectedFault() }
            if reached == .rollback(stage) { throw UpgradeMigration.SimulatedCrash() }
        }))
        #expect(failure.step == .verifying && !failure.restored)
        #expect(UpgradeMigration.lastRun(paths: fixture.paths)?.state == .interrupted)

        #expect(await fixture.recover() == .rolledBack)
        #expect(try fixture.sources() == sources)
        #expect(try fixture.databaseFingerprint() == database)
        #expect(needsMigration(fixture.state))
        #expect(Counts(try await fixture.migration().run()) == (try await referenceCounts(shadow: existingDatabase)))
    }

    @Test("a rollback that cannot be completed says so, is retried on the next launch, and blocks a new attempt until it succeeds")
    func rollbackFailureIsReported() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        _ = try await fixture.installShadowDatabase()
        let database = try fixture.databaseFingerprint()
        let aside = fixture.paths.support.appendingPathComponent("snapshot-moved-away.sqlite")
        // 导入之后快照不见了（模拟备份目录被外部清理）：没有东西可以换回去。
        let failure = try await fixture.failure(of: fixture.migration(hook: { reached in
            guard reached == .before(.verifying), let backup = fixture.backups.first else { return }
            try FileManager.default.moveItem(at: backup.appendingPathComponent(UpgradeRollback.snapshotFileName), to: aside)
            throw InjectedFault()
        }))
        #expect(failure.step == .verifying && !failure.restored)
        #expect(failure.diagnostics.contains("rollback: failed error=AmaiUpgrade.UpgradeRollback.RollbackError"))
        #expect(UpgradeMigration.lastRun(paths: fixture.paths)?.state == .interrupted)

        // 下次启动再试，仍然不行：如实报告；也不允许在一个状态不明的库上重新开始。
        guard case .failed(let diagnostics) = await fixture.recover() else {
            Issue.record("the failed rollback must be reported")
            return
        }
        UpgradeFixture.expectContentFree(diagnostics)
        let again = try await fixture.failure(of: fixture.migration())
        #expect(again.reason == .interruptedMigrationUnresolved && !again.restored)
        #expect(needsMigration(fixture.state))

        // 快照回来之后，恢复成功，数据库回到迁移之前的样子。
        let backup = try #require(fixture.backups.first)
        try FileManager.default.moveItem(at: aside, to: backup.appendingPathComponent(UpgradeRollback.snapshotFileName))
        #expect(await fixture.recover() == .rolledBack)
        #expect(try fixture.databaseFingerprint() == database)
        #expect(Counts(try await fixture.migration().run()) == (try await referenceCounts(shadow: true)))
    }

    @Test("run() settles an interrupted attempt itself when the app did not")
    func runAfterCrashWithoutRecovery() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        _ = try await fixture.failure(of: fixture.migration(hook: crashing(at: .after(.importing))))
        #expect(fixture.databaseExists)
        #expect(Counts(try await fixture.migration().run()) == (try await referenceCounts()))
        // 已经提交、导出没做完时再调用：先补完导出，然后如实报告"已经迁移过"。
        let other = try UpgradeFixture()
        try other.installSample()
        _ = try await other.failure(of: other.migration(hook: crashing(at: .markerWritten)))
        #expect(try await other.failure(of: other.migration()).reason == .alreadyMigrated)
        #expect(UpgradeMigration.lastRun(paths: other.paths)?.state == .completed)
        #expect(try other.readMemory("work.md").contains("id:m-"))
    }

    @Test("a failed export after the commit is not rolled back; it is finished on the next launch")
    func exportFailureAfterCommit() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let before = try fixture.sources()
        let summary = try await fixture.migration(hook: failing(at: .before(.exporting))).run()
        #expect(summary.exportPending && summary.memories == 16)
        #expect(isCurrent(fixture.state))
        #expect(try fixture.sources() == before)
        let pending = try #require(UpgradeMigration.lastRun(paths: fixture.paths))
        #expect(pending.state == .exportPending && pending.diagnostics.contains("export: pending error=AmaiUpgradeTests.InjectedFault"))

        guard case .completedExport(let finished) = await fixture.recover() else {
            Issue.record("export was not completed")
            return
        }
        #expect(!finished.exportPending && finished.exportConflicts == 0 && Counts(finished) == Counts(summary))
        #expect(UpgradeMigration.lastRun(paths: fixture.paths)?.state == .completed)
        #expect(try fixture.readMemory("work.md").contains("id:m-"))
        #expect(await fixture.recover() == .none)
    }

    @Test("a file edited between verification and export is not overwritten: it is counted as a conflict")
    func exportConflict() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        let health = fixture.paths.memory.appendingPathComponent("health.md")
        let edited = try Data(contentsOf: health) + Data("\n校验之后我又写了一行\n".utf8)
        let summary = try await fixture.migration(hook: { reached in
            if reached == .before(.committing) { try edited.write(to: health) }
        }).run()
        #expect(summary.exportConflicts == 1 && !summary.exportPending)
        #expect(try Data(contentsOf: health) == edited)
        #expect(FileManager.default.fileExists(atPath: fixture.paths.memory.appendingPathComponent(".conflicts/health.md").path))
        #expect(isCurrent(fixture.state))
    }

    @Test("a stale export-pending journal is not acted on once the marker is gone")
    func staleJournalAfterMarkerCleared() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        _ = try await fixture.migration(hook: failing(at: .before(.exporting))).run()
        // 用开发者工具回滚：标记清掉，Markdown 重新是真相。
        let database = try AmaiDatabase(directory: fixture.paths.store)
        try await database.clearMemoryTruthDatabase()
        try database.close()
        let before = try fixture.sources()
        #expect(await fixture.recover() == .none)
        #expect(try fixture.sources() == before)
        #expect(UpgradeMigration.lastRun(paths: fixture.paths)?.state == .rolledBack)
    }

    @Test("an unreadable journal is set aside, reported, and does not block a later migration")
    func unreadableJournal() async throws {
        let fixture = try UpgradeFixture()
        try fixture.installSample()
        try Data("{ not json".utf8).write(to: UpgradeJournal.url(in: fixture.paths.support))
        guard case .failed(let diagnostics) = await fixture.recover() else {
            Issue.record("an unreadable journal must be reported")
            return
        }
        #expect(diagnostics.contains("journal unreadable"))
        #expect(!FileManager.default.fileExists(atPath: UpgradeJournal.url(in: fixture.paths.support).path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.paths.support.path).contains { $0.hasPrefix("upgrade-journal.unreadable-") })
        #expect(await fixture.recover() == .none)
        #expect(Counts(try await fixture.migration().run()) == (try await referenceCounts()))
    }

    @Test("with no journal there is nothing to recover")
    func nothingToRecover() async throws {
        let fixture = try UpgradeFixture()
        #expect(await fixture.recover() == .none)
        #expect(UpgradeMigration.lastRun(paths: fixture.paths) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.paths.support.path).isEmpty)
    }
}

// MARK: - 游标对齐

@Suite("Upgrade migration: memory-generation cursors", .serialized)
struct UpgradeCursorAlignmentTests {
    static let now = UpgradeFixture.date("2026-11-08 09:00")
    static let names = [
        MemoryGenerationScheduler.incrementalCursor, MemoryGenerationScheduler.dayCloseCursor,
        MemoryGenerationScheduler.fallbackIncrementalCursor, MemoryGenerationScheduler.fallbackDayCloseCursor,
    ]

    private func database(activities: [(String, String, WriteAuthor)]) async throws -> AmaiDatabase {
        let database = try AmaiDatabase.inMemory()
        for (start, end, author) in activities {
            let privacy: DerivedPrivacy = if case .agent = author { .inherited(floor: PrivacyFloor(level: .personal)) } else { .inherited(floor: .none) }
            _ = try await database.upsertActivity(
                ActivityWrite(
                    day: String(start.prefix(10)), start: UpgradeFixture.date(start), end: UpgradeFixture.date(end), title: "合成的活动",
                    summary: "", category: "work", privacy: privacy
                ),
                by: author
            )
        }
        return database
    }

    private func align(_ database: AmaiDatabase) async throws -> Int {
        try await UpgradeMigration.alignGenerationCursors(
            database: database, now: Self.now, initialBackfill: 24 * 3600, timeZone: UpgradeFixture.timeZone
        )
    }

    private func cursors(_ database: AmaiDatabase) async throws -> [Date?] {
        var result: [Date?] = []
        for name in Self.names { result.append(try await database.cursor(name)) }
        return result
    }

    static let legacy = WriteAuthor.system("legacy:extraction")

    @Test("the latest legacy activity is older than the backfill window: start from now − 24 h, like a first run")
    func olderThanBackfill() async throws {
        let database = try await database(activities: [("2026-11-05 09:00", "2026-11-05 18:00", Self.legacy)])
        #expect(try await align(database) == 4)
        let start = UpgradeFixture.date("2026-11-07 09:00")
        let day = UpgradeFixture.date("2026-11-07 00:00")
        #expect(try await cursors(database) == [start, day, start, day])
    }

    @Test("the latest legacy activity is inside the backfill window: start where the legacy timeline ends")
    func withinBackfill() async throws {
        let database = try await database(activities: [
            ("2026-11-07 09:00", "2026-11-07 12:00", Self.legacy), ("2026-11-08 00:10", "2026-11-08 01:30", Self.legacy),
            // Agent 的活动不算旧时间线。
            ("2026-11-08 05:00", "2026-11-08 06:00", .agent(run: "r1")),
        ])
        #expect(try await align(database) == 4)
        let end = UpgradeFixture.date("2026-11-08 01:30")
        let day = UpgradeFixture.date("2026-11-08 00:00")
        #expect(try await cursors(database) == [end, day, end, day])
    }

    @Test("no imported activities: the cursors stay unset for the scheduler's own first run")
    func noActivities() async throws {
        let database = try await database(activities: [("2026-11-08 05:00", "2026-11-08 06:00", .agent(run: "r1"))])
        #expect(try await align(database) == 0)
        #expect(try await cursors(database) == [nil, nil, nil, nil])
    }

    @Test("cursors that are already set are not overwritten")
    func existingCursorsKept() async throws {
        let database = try await database(activities: [("2026-11-08 00:10", "2026-11-08 01:30", Self.legacy)])
        let earlier = UpgradeFixture.date("2026-11-01 08:00")
        try await database.setCursor(MemoryGenerationScheduler.incrementalCursor, to: earlier)
        try await database.setCursor(MemoryGenerationScheduler.fallbackDayCloseCursor, to: earlier)
        #expect(try await align(database) == 2)
        let end = UpgradeFixture.date("2026-11-08 01:30")
        let day = UpgradeFixture.date("2026-11-08 00:00")
        #expect(try await cursors(database) == [earlier, day, end, earlier])
        #expect(try await align(database) == 0)
    }

    @Test("a legacy activity ending in the future never moves the cursor past now")
    func neverLaterThanNow() async throws {
        let database = try await database(activities: [("2026-11-08 08:00", "2026-11-08 11:00", Self.legacy)])
        #expect(try await align(database) == 4)
        #expect(try await cursors(database) == [Self.now, UpgradeFixture.date("2026-11-08 00:00"), Self.now, UpgradeFixture.date("2026-11-08 00:00")])
    }
}

/// 收集回调里的值。
final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    func append(_ value: Value) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
