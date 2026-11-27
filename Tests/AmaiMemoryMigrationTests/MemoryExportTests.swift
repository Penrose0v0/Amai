import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemory
@testable import AmaiMemoryMigration

@Suite("Memory export")
struct MemoryExportTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("amai-export-\(UUID().uuidString)", isDirectory: true)
    }

    private func personal() -> DerivedPrivacy {
        .fixed(PrivacyVerdict(level: .personal, basis: .user))
    }

    @Test("exported files are read back by the existing parsing code, with stable ids on every entry")
    func readableByExistingCode() async throws {
        let fixture = try MigrationFixture()
        try fixture.copySample("memory-preview")
        try fixture.copySampleSegments("timeline-preview")
        _ = try await fixture.importer.run()
        let target = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: target) }
        let report = try await fixture.exporter(to: target).run()
        #expect(report.conflicts.isEmpty && report.written.count == 7)

        // 分区文件：现有的只读接口读到同样的条目，注释里多了稳定标识。
        let library = MemoryLibrary(root: target, index: nil, timeZone: MigrationFixture.timeZone)
        let original = MemoryLibrary(root: fixture.root, index: nil, timeZone: MigrationFixture.timeZone)
        for category in MemoryCategory.documents {
            let exported = try #require(library.document(category))
            let source = try #require(original.document(category))
            #expect(exported.systemItems.map(\.text) == source.systemItems.map(\.text))
            #expect(exported.systemItems.map(\.sources) == source.systemItems.map(\.sources))
            #expect(exported.systemItems.map(\.section) == source.systemItems.map(\.section))
            #expect(exported.userMarkdown == source.userMarkdown)
            let active = try await fixture.memories(category.rawValue, statuses: [.active, .retired])
            #expect(Set(exported.systemItems.compactMap { $0.attributes["id"] }) == Set(active.map(\.id)))
            var withoutIDs = exported.systemItems
            for index in withoutIDs.indices { withoutIDs[index].attributes["id"] = nil }
            #expect(withoutIDs == source.systemItems)
        }
        // Work 项目的稳定 ID 与别名还在小节标题上。
        let work = String(decoding: try Data(contentsOf: target.appendingPathComponent("work.md")), as: UTF8.self)
        let sections = MemoryItems.sections(try #require(Consolidator.memoryBlock.content(in: work)))
        #expect(sections.map(\.name) == ["Lumen", "Lumen Lab 官网", "Orbit", "变更记录"])
        #expect(sections[2].meta == ["project": "p-333333", "aka": "Atlas"])

        // daily：现有的时间线解析读得出每个活动，seg:<UUID> 沿用片段的标识。
        let daily = String(decoding: try Data(contentsOf: target.appendingPathComponent("daily/2026-11-07.md")), as: UTF8.self)
        let entries = MemoryAPI.parseTimeline(try #require(TimelineBlock.block.content(in: daily)))
        #expect(entries.filter { $0.confidence != nil }.count == 18)
        #expect(daily.contains("- 09:00–10:30 实现 Lumen 的离线同步队列 <!-- seg:687A25A4-4ED0-546E-9486-9B0ECAD6FE8C conf:0.88 src:sample -->"))
        #expect(Consolidator.digestBlock.content(in: daily)?.hasPrefix("活跃 7 小时 25 分") == true)

        // 导出目录与原目录逐条核对：没有差异。
        #expect(MemoryMigrationVerifier.compare(original: fixture.root, exported: target, timeZone: MigrationFixture.timeZone).canSwitch)

        // 再导出一次：什么都不用写。
        let again = try await fixture.exporter(to: target).run()
        #expect(again.written.isEmpty && again.unchanged.count == 7 && again.conflicts.isEmpty)
    }

    @Test("only active memories are exported; retired and merged ones are not")
    func onlyActive() async throws {
        let fixture = try MigrationFixture()
        let database = fixture.database
        let keep = try await database.createMemory(MemoryWrite(category: "work", section: "A", text: "保留", sourceDays: ["2026-11-01"], privacy: personal()), by: .user)
        let retired = try await database.createMemory(MemoryWrite(category: "work", section: "A", text: "撤下", privacy: personal()), by: .user)
        let merged = try await database.createMemory(MemoryWrite(category: "work", section: "A", text: "合并掉", privacy: personal()), by: .user)
        try await database.retireMemory(id: retired.id, by: .user)
        try await database.mergeMemories(keeping: keep.id, merging: [merged.id], by: .user)
        let files = try await fixture.rendered()
        #expect(String(decoding: try #require(files["work.md"]), as: UTF8.self) == """
            # 工作

            ## Amai 整理的记忆

            <!-- amai:memory:begin · \(Consolidator.memoryBlock(.zhHans).note) -->
            ### A
            - 保留 <!-- src:2026-11-01 id:\(keep.id) -->
            <!-- amai:memory:end -->

            """)
    }

    @Test("content created after the switch is laid out like a file the existing writer would create")
    func withoutImport() async throws {
        let fixture = try MigrationFixture()
        let database = fixture.database
        let memory = try await database.createMemory(
            MemoryWrite(category: "social", text: "和导师约了周五见面", sourceDays: ["2026-11-06"], privacy: personal()), by: .user
        )
        _ = try await database.createNote(scope: .category("social"), body: "我自己写的\n第二行", by: .user)
        let day = "2026-11-06"
        let start = try #require(MigrationSchema.date(day: day, time: "09:00", timeZone: MigrationFixture.timeZone))
        let activity = try await database.upsertActivity(
            ActivityWrite(day: day, start: start, end: start.addingTimeInterval(1800), title: "写周报", summary: "整理本周进展。", category: "work", confidence: 0.9, privacy: personal()),
            by: .user
        )
        _ = try await database.upsertActivity(
            ActivityWrite(day: day, start: start.addingTimeInterval(1800), end: start.addingTimeInterval(3600), title: "离开", summary: "", category: "idle", privacy: .inherited(floor: .none)),
            by: .system("rule:idle")
        )
        _ = try await database.createNote(scope: .day(day), body: "今天的摘要。\n", by: .importedDigest)
        _ = try await database.createNote(scope: .day(day), body: "今天的随笔", by: .user)

        let files = try await fixture.rendered(language: .en)
        #expect(Set(files.keys) == ["social.md", "daily/2026-11-06.md"])
        #expect(String(decoding: try #require(files["social.md"]), as: UTF8.self) == """
            # Social

            ## Curated by Amai

            <!-- amai:memory:begin · \(Consolidator.memoryBlock(.en).note) -->
            - 和导师约了周五见面 <!-- src:2026-11-06 id:\(memory.id) -->
            <!-- amai:memory:end -->

            我自己写的
            第二行
            """)
        let id = try #require(activity.id)
        #expect(String(decoding: try #require(files["daily/2026-11-06.md"]), as: UTF8.self) == """
            # 2026-11-06

            ## Summary

            <!-- amai:digest:begin · \(Consolidator.digestBlock(.en).note) -->
            今天的摘要。
            <!-- amai:digest:end -->

            ## Timeline

            <!-- amai:timeline:begin · \(TimelineBlock.block(.en).note) -->
            - 09:00–09:30 写周报 <!-- seg:\(id) conf:0.90 src:user -->
              整理本周进展。
            <!-- amai:timeline:end -->

            今天的随笔
            """)
    }

    @Test("a file changed outside Amai is not overwritten; the new content waits in .conflicts until the user agrees")
    func externalModification() async throws {
        let fixture = try MigrationFixture()
        try fixture.copySample("memory-preview")
        _ = try await fixture.importer.run()
        let target = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: target) }
        _ = try await fixture.exporter(to: target).run()

        // 用户在编辑器里改了导出的文件；数据库里也有了新的记忆。
        let goals = target.appendingPathComponent("goals.md")
        let edited = try Data(contentsOf: goals) + Data("\n我在导出的文件里加的一行\n".utf8)
        try edited.write(to: goals)
        _ = try await fixture.database.createMemory(MemoryWrite(category: "goals", section: "计划", text: "新的计划", privacy: personal()), by: .user)
        _ = try await fixture.database.createMemory(MemoryWrite(category: "work", section: "Lumen", text: "新的进展", privacy: personal()), by: .user)

        let report = try await fixture.exporter(to: target).run()
        #expect(report.written == ["work.md"])
        let pending = target.appendingPathComponent(".conflicts/goals.md")
        #expect(report.conflicts == [ExportReport.Conflict(path: "goals.md", reason: .modifiedExternally, pending: pending)])
        #expect(try Data(contentsOf: goals) == edited)
        let waiting = String(decoding: try Data(contentsOf: pending), as: UTF8.self)
        #expect(waiting.contains("- 新的计划") && !waiting.contains("我在导出的文件里加的一行"))
        // 没有处理之前，每次导出都照样报告，仍然不覆盖。
        #expect(try await fixture.exporter(to: target).run().conflicts.map(\.path) == ["goals.md"])
        #expect(try Data(contentsOf: goals) == edited)

        // 用户同意替换：先把他的版本另存，再写入。
        let resolved = try await fixture.exporter(to: target).run(replacing: ["goals.md"], now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(resolved.conflicts.isEmpty && resolved.written == ["goals.md"])
        let copy = try #require(resolved.replaced.first?.userCopy)
        #expect(copy.path.hasSuffix(".conflicts/goals.user-20270115-080000.md"))
        #expect(try Data(contentsOf: copy) == edited)
        #expect(String(decoding: try Data(contentsOf: goals), as: UTF8.self) == waiting)
        #expect(!FileManager.default.fileExists(atPath: pending.path))
        #expect(try await fixture.exporter(to: target).run().unchanged.count == 7)
    }

    @Test("the first export into a directory that already has files leaves them alone")
    func existingFiles() async throws {
        let fixture = try MigrationFixture()
        try fixture.copySample("memory-preview")
        _ = try await fixture.importer.run()
        let before = fixture.snapshot()

        // 向记忆目录本身导出：那里的文件都不是导出生成的。
        let report = try await fixture.exporter(to: fixture.root).run()
        #expect(report.written.isEmpty)
        #expect(report.conflicts.map(\.reason).allSatisfy { $0 == .notCreatedByExport })
        // 数据库里的内容与原文件不同的才算冲突；这份示例里每个文件导出后都多了条目标识，所以七个都是。
        #expect(report.conflicts.map(\.path) == [
            "daily/2026-11-06.md", "daily/2026-11-07.md", "finance.md", "general.md", "goals.md", "health.md", "work.md",
        ])
        var after = fixture.snapshot()
        #expect(after.keys.filter { $0.hasPrefix(".conflicts/") }.count == 7)
        after = after.filter { !$0.key.hasPrefix(".conflicts/") }
        #expect(after == before)
        // 待处理的内容在隐藏目录里：不会被当成记忆再导入。
        #expect(try await fixture.importer.run().filesUnchanged == 7)

        // 切换时：与导入时读到的文件逐字节相同的，全部内容已经在数据库里，可以直接替换。
        try fixture.write("ideas.md", "不归迁移管的文件\n")
        try fixture.write("health.md", String(decoding: try fixture.read("health.md"), as: UTF8.self) + "\n导入之后我又加了一行\n")
        let switched = try await fixture.exporter(to: fixture.root).run(replacingImportedSources: true)
        #expect(switched.written.count == 6 && switched.conflicts.map(\.path) == ["health.md"])
        #expect(String(decoding: try fixture.read("health.md"), as: UTF8.self).hasSuffix("\n导入之后我又加了一行\n"))
        #expect(String(decoding: try fixture.read("ideas.md"), as: UTF8.self) == "不归迁移管的文件\n")
        #expect(String(decoding: try fixture.read("work.md"), as: UTF8.self).contains(" id:m-"))
    }

    @Test("a file that already has exactly the exported bytes is adopted without a conflict")
    func identicalFile() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("general.md", "# 我的档案\n\n只有手写内容，没有系统区块。")
        _ = try await fixture.importer.run()
        let report = try await fixture.exporter(to: fixture.root).run()
        #expect(report.unchanged == ["general.md"] && report.conflicts.isEmpty && report.written.isEmpty)
    }

    @Test("the exporter reads as the owner: restricted content is exported too")
    func ownerSeesEverything() async throws {
        let fixture = try MigrationFixture()
        let secret = try await fixture.database.createMemory(
            MemoryWrite(category: "health", section: "医学诊断", text: "只有本人可读", privacy: .fixed(PrivacyVerdict(level: .restricted, basis: .user))), by: .user
        )
        let files = try await fixture.rendered()
        #expect(String(decoding: try #require(files["health.md"]), as: UTF8.self).contains("- 只有本人可读 <!-- id:\(secret.id) -->"))
    }
}
