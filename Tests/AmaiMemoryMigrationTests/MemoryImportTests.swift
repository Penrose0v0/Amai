import AmaiCore
import Foundation
import GRDB
import Synchronization
import Testing
@testable import AmaiMemory
@testable import AmaiMemoryMigration
@testable import AmaiStore

@Suite("Memory import: where each kind of content goes")
struct MemoryImportDestinationTests {
    @Test("system items become memories with their section, fields and source days; kind: is ignored")
    func systemItems() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        let before = fixture.snapshot()
        let report = try await fixture.importer.run()

        let work = try await fixture.memories("work")
        #expect(work.map(\.text) == ["完成同步协议草案", "被我改过文字的条目", "去掉了注释的条目", "字段顺序不规范"])
        #expect(work.map(\.section) == ["Lumen", "Lumen", "Lumen", "Lumen Lab"])
        #expect(work[0].sourceDays == ["2026-10-19", "2026-10-20"])
        // 旧的 kind: 不进入结构化字段。
        #expect(work[1].attributes.isEmpty && work[1].sourceDays == ["2026-10-21"])
        #expect(work[2].sourceDays.isEmpty)
        #expect(work[3].attributes == ["txn": "2026-10-20"] && work[3].sourceDays == ["2026-10-20"])
        #expect(work.allSatisfy { $0.origin == "import" && $0.id.hasPrefix("m-") })

        let finance = try await fixture.memories("finance")
        #expect(finance[0].attributes == ["amount": "85000", "cur": "JPY", "txn": "2026-10-20"])
        #expect(finance[1].attributes == ["note": "a b%"])
        #expect(report.memories.created == 4 + 2 + 1)
        // 导入只读：记忆目录里的文件一个字节都没有变，也没有多出文件。
        #expect(fixture.snapshot() == before)
    }

    @Test("the change history is kept as retired memories, not as active ones")
    func history() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        let report = try await fixture.importer.run()
        let retired = try await fixture.memories("work", statuses: [.retired])
        #expect(retired.map(\.text) == ["2026-10-25 撤下：「后端原型使用 Python 编写」（已迁移到 Go）"])
        #expect(retired[0].section == "变更记录" && retired[0].sourceDays == ["2026-10-25"])
        #expect(try await fixture.memories("work").contains { $0.section == "变更记录" } == false)
        #expect(report.history.created == 1)
    }

    @Test("everything outside the system block becomes notes, byte for byte")
    func userContent() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        _ = try await fixture.importer.run()
        let bodies = try await fixture.notes(.category("work")).map { MigrationFixture.bytes($0.body) }
        // 区块之前：CRLF、行尾空格、连续空行、组合字符与全角字符原样保留。
        #expect(bodies.contains(MigrationFixture.bytes("手写的第一段，行尾有空格   \r\n\r\n\r\n\r\ncafe\u{0301} ｆｕｌｌ　ｗｉｄｔｈ 👩‍👩‍👧‍👦\n")))
        // 区块之后：嵌套列表、连续空行、末尾没有换行。
        #expect(bodies.contains(MigrationFixture.bytes("## 我自己的备忘\n\n- 一\n  - 二\n\n\n末尾没有换行")))
        // 区块里不是系统条目的内容：嵌套列表、手写段落（中间的空行在内）、重复的条目与注释里夹了文字的条目、空的小节。
        #expect(bodies.contains(MigrationFixture.bytes("  - 嵌套的子条目，是我自己加的\n  - 第二个子条目\n")))
        #expect(bodies.contains(MigrationFixture.bytes("区块里的一段手写说明。\n\n还有第二段。\n")))
        #expect(bodies.contains(MigrationFixture.bytes(
            "- 完成同步协议草案 <!-- src:2026-10-22 -->\n- 注释里夹了别的文字 <!-- src:2026-10-22 这是我的备注 -->\n"
        )))
        #expect(bodies.contains(MigrationFixture.bytes("### 空的小节\n")))
        #expect(bodies.count == 6)

        // BOM 留在笔记里；只有标题的文件，标题不是系统生成的写法时也是用户内容。
        #expect(try await fixture.notes(.category("finance")).map { MigrationFixture.bytes($0.body) } == [MigrationFixture.bytes("\u{FEFF}# 财务\n")])
        #expect(try await fixture.notes(.category("general")).map(\.body) == ["# 我的档案\n"])
        #expect(try await fixture.notes(.category("work")).allSatisfy { $0.origin == "import" && !$0.isDayDigest })
    }

    @Test("marker-like text inside a code block is not a block; the real block after it is")
    func markersInCodeBlock() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        let report = try await fixture.importer.run()
        #expect(try await fixture.memories("goals").map(\.text) == ["明年投稿"])
        let notes = try await fixture.notes(.category("goals"))
        #expect(notes.count == 1 && notes[0].body.contains("- 这不是记忆 <!-- src:2026-01-01 -->"))
        #expect(report.issues.filter { $0.kind == .markerInCodeFence && $0.file == "goals.md" }.map(\.line) == [6, 8])
    }

    @Test("a block with a begin marker and no end marker loses nothing: the whole file is kept as it is")
    func malformedBlock() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        let report = try await fixture.importer.run()
        #expect(try await fixture.memories("health").isEmpty)
        let notes = try await fixture.notes(.category("health"))
        #expect(notes.map(\.body) == [String(HardCases.health.dropFirst("# 健康\n\n".count))])
        #expect(report.issues.contains(MigrationIssue(kind: .malformedBlock, file: "health.md", line: 7)))
        #expect(try await fixture.rendered()["health.md"] == Data(HardCases.health.utf8))
    }

    @Test("empty files, title-only files and missing category files")
    func emptyAndMissing() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("work.md", "")
        try fixture.write("goals.md", "# 目标\n")
        try fixture.write("health.md", "# Health\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n<!-- amai:memory:end -->\n")
        let report = try await fixture.importer.run()
        #expect(report.memories.total == 0 && report.notes.total == 0 && report.issues.isEmpty)
        #expect(report.filesImported == 3)
        let rendered = try await fixture.rendered()
        #expect(rendered["work.md"] == Data())
        #expect(rendered["goals.md"] == Data("# 目标\n".utf8))
        #expect(rendered["finance.md"] == nil && rendered["general.md"] == nil)
        #expect(try await fixture.verifier().run().canSwitch)
    }

    @Test("content that is not valid UTF-8 is reported and not imported; the rest of the file still is")
    func invalidUTF8() async throws {
        let fixture = try MigrationFixture()
        var data = Data("# 工作\n\n合法的一段\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n- 条目 <!-- src:2026-10-19 -->\n<!-- amai:memory:end -->\n\n坏字节：".utf8)
        data.append(contentsOf: [0xFF, 0xFE, 0x0A])
        try fixture.write("work.md", data)
        let report = try await fixture.importer.run()
        #expect(report.notImported == [MigrationIssue(kind: .invalidUTF8, file: "work.md", line: 11)])
        #expect(try await fixture.memories("work").map(\.text) == ["条目"])
        #expect(try await fixture.notes(.category("work")).map(\.body) == ["合法的一段\n"])
        // 没存进去的那一段，校验必须报出来。
        let verification = try await fixture.verifier().run()
        #expect(!verification.canSwitch)
        #expect(verification.differences.map(\.kind) == [.userContentMissing])
    }

    @Test("files that belong to no category are reported and left where they are")
    func unsupportedFiles() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("ideas.md", "# 随想\n")
        try fixture.write("daily/notes.md", "不是日期\n")
        try fixture.write(".archive/schema-v1/old.md", "旧归档\n")
        let report = try await fixture.importer.run()
        #expect(report.issues == [
            MigrationIssue(kind: .unsupportedFile, file: "daily/notes.md"), MigrationIssue(kind: .unsupportedFile, file: "ideas.md"),
        ])
        #expect(try await fixture.verifier().run().unmanagedFiles == ["daily/notes.md", "ideas.md"])
    }
}

@Suite("Memory import: daily files and legacy segments")
struct MemoryImportDailyTests {
    @Test("segments become activities with their original UUIDs; digest and hand-written text become notes")
    func daily() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        let report = try await fixture.importer.run()
        let activities = try await fixture.activities(HardCases.day)
        #expect(activities.map(\.id) == [HardCases.uuidA, HardCases.uuidB, HardCases.uuidC, HardCases.uuidD])
        #expect(activities.allSatisfy { $0.origin == "legacy:extraction" && $0.status == .closed && $0.day == HardCases.day })
        #expect(activities[0].title == "编写同步协议草案" && activities[0].summary == "在编辑器里写协议文档。")
        #expect(activities[0].apps == ["com.example.app"] && activities[0].category == "work" && activities[0].confidence == 0.88)
        #expect(activities[0].start == MigrationSchema.date(day: HardCases.day, time: "09:00", timeZone: MigrationFixture.timeZone))

        // 片段里没有的条目按 Markdown 重建：只有时间、标题、摘要与置信度。
        #expect(activities[2].title == "片段数据里已经没有的条目" && activities[2].summary == "只在 Markdown 里留着。")
        #expect(activities[2].apps.isEmpty && activities[2].category == "other" && activities[2].confidence == 0.75)
        #expect(activities[2].end == MigrationSchema.date(day: HardCases.day, time: "11:05", timeZone: MigrationFixture.timeZone))
        #expect(report.issues.contains(MigrationIssue(kind: .timelineEntryReconstructed, file: "daily/2026-10-20.md", line: 20)))

        // 旧片段的 observations 在新库里没有对应的感知数据：不造来源关联。
        for activity in activities {
            #expect(try await fixture.database.evidence(of: .activity(activity.id), as: .owner)?.links.isEmpty == true)
        }

        let notes = try await fixture.notes(.day(HardCases.day))
        let digest = try #require(notes.first { $0.isDayDigest })
        #expect(digest.origin == "import:digest")
        #expect(digest.body == "活跃 2 小时 5 分（工作 2 小时 5 分），09:00–11:05。\n\n主要在写同步协议。\n\n- 完成草案\n")
        let others = notes.filter { !$0.isDayDigest }.map { MigrationFixture.bytes($0.body) }
        #expect(others.contains(MigrationFixture.bytes("## 我的笔记\n\n今天身体不太舒服，下午去了医院。\r\n\r\n- 花了 3200 日元\n")))
        // 时间线区块里不是系统条目的内容：手写的一行、标识不是 UUID 的条目。
        #expect(others.contains(MigrationFixture.bytes("这一行是我在区块里随手写的\n")))
        #expect(others.contains(MigrationFixture.bytes("- 11:10–11:20 标识不是 UUID 的条目 <!-- seg:ABC conf:0.90 src:eval -->\n")))
        #expect(notes.count == 4 && notes.allSatisfy { $0.origin.hasPrefix("import") })
    }

    @Test("imported memories keep their source days and get no evidence links")
    func noInventedLinks() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        _ = try await fixture.importer.run()
        for memory in try await fixture.memories("work") {
            #expect(try await fixture.database.evidence(of: .memory(memory.id), as: .owner)?.links.isEmpty == true)
        }
        #expect(try await fixture.database.derivedStatistics().links == 0)
    }

    @Test("without segments.json every timeline entry is rebuilt from Markdown")
    func missingSegments() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("daily/\(HardCases.day).md", HardCases.daily)
        let report = try await fixture.importer.run()
        #expect(try await fixture.activities(HardCases.day).map(\.id) == [HardCases.uuidA, HardCases.uuidB, HardCases.uuidC])
        #expect(report.issues.filter { $0.kind == .timelineEntryReconstructed }.count == 3)
        #expect(try await fixture.verifier().run().canSwitch)
    }

    @Test("a corrupt segments.json is reported; the timeline is rebuilt from Markdown")
    func corruptSegments() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("daily/\(HardCases.day).md", HardCases.daily)
        try fixture.writeSegments(day: HardCases.day, raw: Data("[{\"id\": \"broken".utf8))
        let report = try await fixture.importer.run()
        #expect(report.issues.contains(MigrationIssue(kind: .segmentsUnreadable, file: "extracted/2026-10-20/segments.json")))
        #expect(try await fixture.activities(HardCases.day).count == 3)
        #expect(try await fixture.verifier().run().canSwitch)
    }

    @Test("duplicate segment ids are imported once, keeping the most recently updated one")
    func duplicateSegments() async throws {
        let fixture = try MigrationFixture()
        let older = MigrationFixture.segment(HardCases.uuidA, day: HardCases.day, "09:00", "09:30", title: "旧的")
        let newer = MigrationFixture.segment(HardCases.uuidA, day: HardCases.day, "09:00", "10:30", title: "新的")
        try fixture.writeSegments(day: HardCases.day, [newer, older])
        // 另一天的文件里又出现了同一个标识。
        try fixture.writeSegments(day: "2026-10-21", [MigrationFixture.segment(HardCases.uuidA, day: "2026-10-21", "08:00", "08:30", title: "别的日期")])
        let report = try await fixture.importer.run()
        let all = try await MemoryMigrationFiles.activities(on: nil, database: fixture.database)
        #expect(all.map(\.title) == ["新的"] && all[0].day == HardCases.day)
        #expect(report.issues.filter { $0.kind == .duplicateSegmentID }.map(\.file) == [
            "extracted/2026-10-20/segments.json", "extracted/2026-10-21/segments.json",
        ])
        #expect(try await fixture.importer.run().activities.total == 1)
    }

    @Test("a timeline entry that differs from its segment keeps both: the activity from the segment, the Markdown line as a note")
    func divergentEntry() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("daily/\(HardCases.day).md", "# \(HardCases.day)\n\n## 时间线\n\n<!-- amai:timeline:begin · x -->\n"
            + "- 09:00–10:30 我在区块里改过的标题 <!-- seg:\(HardCases.uuidA) conf:0.88 src:mlx:test -->\n<!-- amai:timeline:end -->\n")
        try fixture.writeSegments(day: HardCases.day, [HardCases.segments[0]])
        let report = try await fixture.importer.run()
        #expect(report.issues == [MigrationIssue(kind: .timelineEntryDiffers, file: "daily/2026-10-20.md", line: 6)])
        #expect(try await fixture.activities(HardCases.day).map(\.title) == ["编写同步协议草案"])
        #expect(try await fixture.notes(.day(HardCases.day)).map(\.body) == [
            "- 09:00–10:30 我在区块里改过的标题 <!-- seg:\(HardCases.uuidA) conf:0.88 src:mlx:test -->\n",
        ])
        // 两个来源不一致是真实的差异：校验如实报告，不放行。
        let verification = try await fixture.verifier().run()
        #expect(verification.differences.contains { $0.kind == .timelineEntryTitleChanged && $0.original == "我在区块里改过的标题" })
    }

    @Test("an activity inside a time range the user erased is not written back")
    func tombstone() async throws {
        let fixture = try MigrationFixture()
        try fixture.writeSegments(day: HardCases.day, [HardCases.segments[0]])
        let start = try #require(MigrationSchema.date(day: HardCases.day, time: "09:10", timeZone: MigrationFixture.timeZone))
        try await fixture.database.writer.write { db in
            try db.execute(
                sql: "INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)",
                arguments: [start.timeIntervalSince1970, start.timeIntervalSince1970 + 60, start.timeIntervalSince1970]
            )
        }
        let report = try await fixture.importer.run()
        #expect(report.issues.map(\.kind) == [.tombstoned])
        #expect(try await fixture.activities(HardCases.day).isEmpty)
    }
}

@Suite("Memory import: idempotence, resuming and changed input")
struct MemoryImportRepeatTests {
    private func state(_ fixture: MigrationFixture) async throws -> [String] {
        var lines: [String] = []
        for category in AmaiDatabase.memoryCategories {
            for memory in try await fixture.memories(category, statuses: Set(MemoryStatus.allCases)) {
                lines.append("m|\(category)|\(memory.section ?? "-")|\(memory.position)|\(memory.status.rawValue)|\(memory.text)|\(memory.sourceDays)|\(memory.attributes.sorted { $0.key < $1.key })")
            }
            for note in try await fixture.notes(.category(category)) { lines.append("n|\(category)|\(note.origin)|\(note.body)") }
        }
        for activity in try await MemoryMigrationFiles.activities(on: nil, database: fixture.database) {
            lines.append("a|\(activity.day)|\(activity.id)|\(activity.title)|\(activity.summary)|\(activity.origin)")
        }
        for note in try await fixture.notes(.day(HardCases.day)) { lines.append("n|daily|\(note.origin)|\(note.body)") }
        return lines.sorted()
    }

    @Test("running twice changes nothing: same rows, same identifiers, same report")
    func idempotent() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        let first = try await fixture.importer.run()
        let ids = try await fixture.memories("work", statuses: Set(MemoryStatus.allCases)).map(\.id)
        let noteIDs = try await fixture.notes(.category("work")).map(\.id)
        let stats = try await fixture.database.derivedStatistics()

        let second = try await fixture.importer.run()
        #expect(try await fixture.memories("work", statuses: Set(MemoryStatus.allCases)).map(\.id) == ids)
        #expect(try await fixture.notes(.category("work")).map(\.id) == noteIDs)
        #expect(try await fixture.database.derivedStatistics() == stats)
        #expect(second.memories.created == 0 && second.notes.created == 0 && second.activities.created == 0 && second.history.created == 0)
        #expect(second.memories.total == first.memories.total && second.notes.total == first.notes.total)
        #expect(second.activities.total == first.activities.total && second.history.total == first.history.total)
        #expect(second.filesUnchanged == first.filesImported && second.filesImported == 0)
        // 位置与种类照样报告。
        #expect(second.issues == first.issues)
    }

    @Test("an import interrupted at any write can be run again and ends in the same state as an uninterrupted one")
    func resume() async throws {
        let reference = try MigrationFixture()
        try HardCases.install(in: reference)
        let writes = Mutex(0)
        var counting = reference.importer
        counting.beforeWrite = { count in writes.withLock { $0 = count } }
        _ = try await counting.run()
        let expected = try await state(reference)
        let expectedStats = try await reference.database.derivedStatistics()
        let total = writes.withLock { $0 }
        #expect(total > 20)

        struct Interrupted: Error {}
        // 在每一次写入之前各中断一次。
        for failAt in 1...total {
            let fixture = try reference.fresh()
            var importer = fixture.importer
            importer.beforeWrite = { count in if count == failAt { throw Interrupted() } }
            do {
                _ = try await importer.run()
            } catch is Interrupted {
                // 中断之后再跑一遍。
            }
            _ = try await fixture.importer.run()
            #expect(try await state(fixture) == expected, "interrupted at write \(failAt)")
            #expect(try await fixture.database.derivedStatistics() == expectedStats, "interrupted at write \(failAt)")
            #expect(try await fixture.verifier().run().canSwitch, "interrupted at write \(failAt)")
        }
    }

    @Test("losing the ledger does not duplicate anything: existing rows are recognised by their content")
    func lostLedger() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        _ = try await fixture.importer.run()
        let stats = try await fixture.database.derivedStatistics()
        let ids = try await fixture.memories("work").map(\.id)

        let again = MemoryImporter(
            root: fixture.root, extracted: fixture.extracted, database: fixture.database,
            ledger: try MemoryMigrationLedger.inMemory(), timeZone: MigrationFixture.timeZone
        )
        let report = try await again.run()
        #expect(report.memories.created == 0 && report.notes.created == 0)
        #expect(try await fixture.database.derivedStatistics() == stats)
        #expect(try await fixture.memories("work").map(\.id) == ids)
    }

    @Test("when the Markdown changes, the database follows: removed items go, new ones come, order and ids of the rest stay")
    func changedInput() async throws {
        let fixture = try MigrationFixture()
        let block = { (items: String) in "# Work\n\n我的笔记\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n### A\n\(items)<!-- amai:memory:end -->\n" }
        try fixture.write("work.md", block("- 一 <!-- src:2026-10-19 -->\n- 二 <!-- src:2026-10-19 -->\n- 三 <!-- src:2026-10-19 -->\n"))
        _ = try await fixture.importer.run()
        let before = try await fixture.memories("work")

        // 旧管线又整理了一次：第一条多了一个来源日期，第二条被撤下，新增了一条排在最前。
        try fixture.write("work.md", block("- 零 <!-- src:2026-10-21 -->\n- 一 <!-- src:2026-10-19,2026-10-21 -->\n- 三 <!-- src:2026-10-19 -->\n"))
        let report = try await fixture.importer.run()
        let after = try await fixture.memories("work")
        #expect(after.map(\.text) == ["零", "一", "三"])
        #expect(after[1].sourceDays == ["2026-10-19", "2026-10-21"])
        #expect(after[2].id == before[2].id)
        #expect(report.memories.removed == 2 && report.memories.created == 2 && report.memories.unchanged == 1)
        #expect(report.notes.unchanged == 1)
        #expect(try await fixture.memories("work", statuses: Set(MemoryStatus.allCases)).count == 3)
        #expect(try await fixture.verifier().run().canSwitch)

        // 文件被删掉：由它导入的行随之消失。
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("work.md"))
        let final = try await fixture.importer.run()
        #expect(final.memories.removed == 3 && final.notes.removed == 1)
        #expect(try await fixture.database.derivedStatistics().memories == 0)
    }

    @Test("rows the user changed in the database are neither deleted nor overwritten by a later import")
    func userEditsSurvive() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("work.md", "<!-- amai:memory:begin · x -->\n- 一 <!-- src:2026-10-19 -->\n- 二\n<!-- amai:memory:end -->\n")
        _ = try await fixture.importer.run()
        let first = try #require(try await fixture.memories("work").first)
        try await fixture.database.updateMemory(id: first.id, MemoryChange(text: "用户改过的一"), by: .user)

        try fixture.write("work.md", "<!-- amai:memory:begin · x -->\n- 二\n<!-- amai:memory:end -->\n")
        let report = try await fixture.importer.run()
        #expect(try await fixture.memories("work").map(\.text) == ["用户改过的一", "二"])
        #expect(report.issues.map(\.kind) == [.databaseRowModified])
    }

    @Test("a memory with the same text that someone else wrote is reused, and never deleted by the import")
    func foreignDuplicate() async throws {
        let fixture = try MigrationFixture()
        let mine = try await fixture.database.createMemory(
            MemoryWrite(category: "work", section: "A", text: "一", privacy: .inherited(floor: .none)), by: .user
        )
        try fixture.write("work.md", "<!-- amai:memory:begin · x -->\n### A\n- 一\n<!-- amai:memory:end -->\n")
        _ = try await fixture.importer.run()
        #expect(try await fixture.memories("work").map(\.id) == [mine.id])
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("work.md"))
        _ = try await fixture.importer.run()
        #expect(try await fixture.memories("work").map(\.id) == [mine.id])
    }
}

@Suite("Memory import: initial privacy levels")
struct MemoryImportPrivacyTests {
    @Test("imported memories, notes and activities start unclassified (classified on demand later), marked rule:migration")
    func levels() async throws {
        let fixture = try MigrationFixture()
        try fixture.copySample("memory-preview")
        try fixture.write("social.md", "# 社交\n\n手写\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n- 和导师约了周五见面 <!-- src:2026-11-06 -->\n<!-- amai:memory:end -->\n")
        try fixture.write("health.md", "我自己记的血压。\n\n" + String(decoding: try fixture.read("health.md"), as: UTF8.self))
        try fixture.write("daily/\(HardCases.day).md", HardCases.daily)
        try fixture.writeSegments(day: HardCases.day, HardCases.segments)
        _ = try await fixture.importer.run()

        let migration = PrivacyBasis.rule("migration")
        for category in AmaiDatabase.memoryCategories {
            let memories = try await fixture.memories(category, statuses: [.active, .retired])
            let notes = try await fixture.notes(.category(category))
            // 不按分区定级：健康、财务与其他分区一样，导入时都是未分类。
            #expect(memories.allSatisfy { $0.privacyLevel == nil && $0.privacyBasis == migration }, "\(category)")
            #expect(notes.allSatisfy { $0.privacyLevel == nil && $0.privacyBasis == migration }, "\(category)")
            #expect(!memories.isEmpty || !notes.isEmpty, "\(category)")
        }
        let activities = try await fixture.activities(HardCases.day)
        #expect(activities.allSatisfy { $0.privacyLevel == nil })
        let daily = try await fixture.notes(.day(HardCases.day))
        #expect(daily.allSatisfy { $0.privacyLevel == nil && $0.privacyBasis == migration })
        // 再导入一次：等级仍是未分类，不产生新行（幂等）。
        let again = try await fixture.importer.run()
        #expect(again.memories.created == 0 && again.notes.created == 0 && again.activities.created == 0)
    }

    @Test("a level is not a grant: an external principal reads nothing until it is granted, and then only up to its ceiling")
    func externalAccess() async throws {
        let fixture = try MigrationFixture()
        try fixture.copySample("memory-preview")
        try HardCases.install(in: fixture)
        _ = try await fixture.importer.run()
        let cloud = AccessPrincipal.external("cloud")
        let database = fixture.database

        var everything = MemoryQuery()
        everything.limit = 1000
        await #expect(throws: StoreError.self) { _ = try await database.searchMemories(everything, as: cloud) }
        await #expect(throws: StoreError.self) { _ = try await database.notes(scope: .category("work"), as: cloud) }
        await #expect(throws: StoreError.self) { _ = try await database.notes(scope: .day(HardCases.day), as: cloud) }
        await #expect(throws: StoreError.self) { _ = try await database.searchActivities(ActivityQuery(), as: cloud) }

        // 授权到 L1：导入的内容还没有分类，授权了也读不到（等按需分类之后才按等级交付）。
        for scope in AmaiDatabase.memoryCategories.map(AccessScope.memory) + [.activity] {
            try await database.setGrant(principal: cloud, scope: scope, maxLevel: .personal)
        }
        #expect(try await database.searchMemories(everything, as: cloud).isEmpty)
        #expect(try await database.notes(scope: .category("work"), as: cloud).isEmpty)
        #expect(try await database.searchActivities(ActivityQuery(), as: cloud).isEmpty)
        #expect(try await database.notes(scope: .day(HardCases.day), as: cloud).isEmpty)
    }
}

@Suite("Note origin for day digests (store)")
struct MemoryImportDigestOriginTests {
    @Test("a day digest is told apart from the user's own notes, and only belongs to a day")
    func digestOrigin() async throws {
        let database = try AmaiDatabase.inMemory()
        _ = try await database.createNote(scope: .day("2026-10-20"), body: "摘要", by: .importedDigest)
        _ = try await database.createNote(scope: .day("2026-10-20"), body: "手写", by: .user)
        #expect(try await database.notes(scope: .day("2026-10-20"), as: .owner).map(\.isDayDigest) == [true, false])
        await #expect(throws: StoreError.self) {
            _ = try await database.createNote(scope: .category("work"), body: "摘要", by: .importedDigest)
        }
        #expect(try await database.integrityProblems().isEmpty)
        #expect(NoteAuthor.isDigestOrigin("agent:run-1:digest") && NoteAuthor.isDigestOrigin("digest") && !NoteAuthor.isDigestOrigin("import"))
    }
}

@Suite("Migration ledger in the main database")
struct MemoryMigrationLedgerStorageTests {
    @Test("the ledger lives in the main database file and survives reopening it")
    func survivesReopening() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("work.md", "# 工作\n\n我自己写的一段笔记。\n")
        let directory = fixture.base.appendingPathComponent("store", isDirectory: true)
        let first: ImportReport
        do {
            let database = try AmaiDatabase(directory: directory)
            first = try await MemoryImporter(
                root: fixture.root, extracted: fixture.extracted, database: database, ledger: MemoryMigrationLedger(database: database),
                timeZone: MigrationFixture.timeZone
            ).run()
        }
        #expect(first.notes.created == 1)
        let reopened = try AmaiDatabase(directory: directory)
        let again = try await MemoryImporter(
            root: fixture.root, extracted: fixture.extracted, database: reopened, ledger: MemoryMigrationLedger(database: reopened),
            timeZone: MigrationFixture.timeZone
        ).run()
        #expect(again.notes.created == 0 && again.filesUnchanged == first.filesImported)
        #expect(try await reopened.integrityProblems().isEmpty)
    }
}

