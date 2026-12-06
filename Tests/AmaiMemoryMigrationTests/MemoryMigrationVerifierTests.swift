import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemory
@testable import AmaiMemoryMigration

private func replacing(_ data: Data?, _ old: String, with new: String, sourceLocation: SourceLocation = #_sourceLocation) -> Data {
    let text = String(decoding: data ?? Data(), as: UTF8.self)
    #expect(text.contains(old), "the text to change is not in the file", sourceLocation: sourceLocation)
    return Data(text.replacingOccurrences(of: old, with: new).utf8)
}

@Suite("Migration round trip: import, export, compare")
struct MemoryMigrationRoundTripTests {
    /// 真实数据演练里发现的（2026-11-27）：某一天只有 segments.json、没有 Markdown，而且唯一的片段不会写进时间线（idle）。
    /// 导入时给这一天记下的是空版式；导出不应因此写出一个空文件，往返校验也不应报"导出里多出来的文件"。
    @Test("a day with only segments.json and nothing to show produces no file")
    func segmentsOnlyDayWithNothingToShow() async throws {
        let fixture = try MigrationFixture()
        try fixture.writeSegments(day: "2026-10-19", [
            MigrationFixture.segment("7C23FBCA-9266-489A-952E-8B5BC05BDE7F", day: "2026-10-19", "23:53", "23:59", title: "离开", category: .idle, confidence: 0.6),
        ])
        try fixture.writeSegments(day: "2026-10-20", [
            MigrationFixture.segment("11111111-2222-3333-4444-555555555555", day: "2026-10-20", "10:00", "10:30", title: "写论文"),
        ])
        _ = try await fixture.importer.run()
        let report = try await fixture.verifier().run()
        #expect(report.differences.isEmpty, "\(report.differences.map(\.kind.rawValue))")
        let rendered = try await fixture.rendered()
        #expect(rendered["daily/2026-10-19.md"] == nil)
        // 有可写片段、没有 Markdown 的日子照常按新文件写出（允许的差异：时间线区块是新加的）。
        #expect(rendered["daily/2026-10-20.md"].map { !$0.isEmpty } == true)
    }

    @Test("the synthetic sample directories round-trip with no differences", arguments: [
        ("memory-preview", "timeline-preview"), ("memory-preview-en", "timeline-preview-en"), ("memory-preview-ja", "timeline-preview-ja"),
    ])
    func samples(memory: String, timeline: String) async throws {
        // 只有记忆目录。
        let plain = try MigrationFixture()
        try plain.copySample(memory)
        let imported = try await plain.importer.run()
        #expect(imported.notImported.isEmpty && imported.memories.total > 0 && imported.notes.total > 0)
        for language in MemoryLanguage.allCases {
            let report = try await plain.verifier(language: language).run()
            #expect(report.differences.isEmpty, "\(memory) exported in \(language.rawValue)")
            #expect(report.canSwitch && report.filesCompared == 7 && report.unmanagedFiles.isEmpty)
            #expect(report.itemsCompared == imported.memories.total + imported.history.total)
            #expect(report.allowed.allSatisfy { $0.kind.isAllowed })
        }

        // 连同旧片段：示例 daily 里的条目用的是缩短的标识，对不上片段；片段导入成的活动只在数据库里有。
        let full = try MigrationFixture()
        try full.copySample(memory)
        try full.copySampleSegments(timeline)
        let withSegments = try await full.importer.run()
        // 十个片段，其中一个是空闲片段：导入为活动，但不写进时间线。
        #expect(withSegments.activities.created == 10)
        let report = try await full.verifier().run()
        #expect(report.canSwitch)
        #expect(report.allowed.contains(MigrationDifference(kind: .timelineEntryOnlyInDatabase, file: "daily/2026-11-07.md", line: 16, count: 9)))
    }

    @Test("a directory of hard cases round-trips with no differences, and user content is identical byte for byte")
    func hardCases() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        let imported = try await fixture.importer.run()
        let report = try await fixture.verifier().run()
        #expect(report.differences.isEmpty)
        #expect(report.filesCompared == 6 && report.itemsCompared == 8 && report.timelineEntriesCompared == 3)
        #expect(report.userFragmentsCompared == imported.notes.total - 1)

        // 允许的差异逐项列出，没有别的。
        let work = report.allowed.filter { $0.file == "work.md" }
        #expect(work == [
            MigrationDifference(kind: .identifierWritten, file: "work.md", line: 11, count: 5),
            MigrationDifference(kind: .legacyKindDropped, file: "work.md", line: 11, count: 1),
            MigrationDifference(kind: .metadataFormatNormalized, file: "work.md", line: 11, count: 1),
            MigrationDifference(kind: .blockNoteRewritten, file: "work.md", line: 11),
            MigrationDifference(kind: .blockLayoutNormalized, file: "work.md", line: 11),
        ])
        #expect(Set(report.allowed.map(\.kind)) == [
            .identifierWritten, .legacyKindDropped, .metadataFormatNormalized, .blockLayoutNormalized, .blockNoteRewritten,
        ])

        // 区块之外的字节：与原文件完全相同（CRLF、行尾空格、连续空行、BOM、末尾没有换行）。
        let rendered = try await fixture.rendered()
        for (path, block) in [("work.md", "memory"), ("finance.md", "memory"), ("daily/2026-10-20.md", "timeline"), ("daily/2026-10-20.md", "digest")] {
            let original = try #require(MigrationFixture.outside(try fixture.read(path), block: block))
            let file = try #require(rendered[path])
            let exported = try #require(MigrationFixture.outside(file, block: block))
            if block == "memory" || block == "digest" { #expect(original.before == exported.before, "\(path) before \(block)") }
            if block == "memory" || block == "timeline" { #expect(original.after == exported.after, "\(path) after \(block)") }
        }
        // 没有系统区块的文件整个相同。
        #expect(rendered["general.md"] == Data(HardCases.general.utf8))
        #expect(rendered["health.md"] == Data(HardCases.health.utf8))
        // 日终摘要逐字节相同。
        let daily = try #require(rendered["daily/2026-10-20.md"])
        #expect(Consolidator.digestBlock.content(in: String(decoding: daily, as: UTF8.self)) == Consolidator.digestBlock.content(in: HardCases.daily))

        // 区块里的用户内容留在原来跟着的那一行之后。
        let text = String(decoding: try #require(rendered["work.md"]), as: UTF8.self)
        let ids = try await fixture.memories("work").map(\.id)
        #expect(text.contains("""
            ### Lumen <!-- aka:Atlas project:p-111111 -->
            - 完成同步协议草案 <!-- src:2026-10-19,2026-10-20 id:\(ids[0]) -->
              - 嵌套的子条目，是我自己加的
              - 第二个子条目
            - 被我改过文字的条目 <!-- src:2026-10-21 id:\(ids[1]) -->
            - 去掉了注释的条目 <!-- id:\(ids[2]) -->
            区块里的一段手写说明。

            还有第二段。

            ### Lumen Lab
            - 完成同步协议草案 <!-- src:2026-10-22 -->
            - 注释里夹了别的文字 <!-- src:2026-10-22 这是我的备注 -->
            - 字段顺序不规范 <!-- src:2026-10-20 id:\(ids[3]) txn:2026-10-20 -->
            ### 空的小节

            ### 变更记录
            """))
    }

    @Test("files written by the existing writer come back byte for byte, apart from the ids added to entries", arguments: MemoryLanguage.allCases)
    func existingWriterOutput(language: MemoryLanguage) async throws {
        let fixture = try MigrationFixture()
        let store = try MemoryStore(root: fixture.root, timeZone: MigrationFixture.timeZone, language: language)
        // 时间线与日终摘要：与同步、整理任务的写法相同。
        let day = try #require(MigrationSchema.date(day: HardCases.day, time: "00:00", timeZone: MigrationFixture.timeZone))
        try await store.writeDailyTimeline(day: day, segments: HardCases.segments)
        try await store.writeBlock(
            Consolidator.digestBlock(language), body: "一段摘要。\n\n- 要点一\n- 要点二", file: "daily/\(HardCases.day).md",
            newFileTitle: HardCases.day, heading: Consolidator.digestHeading(language), insertBeforeHeading: TimelineBlock.heading(language),
            snapshots: nil, task: "daily-digest", itemCount: 2
        )
        try fixture.writeSegments(day: HardCases.day, HardCases.segments)
        // 分区文件：推荐小节、Work 的项目元数据、财务字段、变更记录。
        func write(_ category: MemoryCategory, _ items: [MemoryItem], meta: [String: [String: String]] = [:]) async throws {
            let policy = CategoryPolicy.policy(for: category, language: language)
            try await store.writeBlock(
                Consolidator.memoryBlock(language), body: Consolidator.renderCategory(items, policy: policy, meta: meta), file: category.file!,
                newFileTitle: MemorySchema.title(for: category, language: language), heading: MemorySchema.blockHeading(language),
                snapshots: nil, task: category.rawValue, itemCount: items.count
            )
        }
        let goals = CategoryPolicy.policy(for: .goals, language: language)
        try await write(.goals, [
            MemoryItem(text: "论文改投明年的会议", sources: ["2026-10-12"], section: goals.sections?[1]),
            MemoryItem(text: "毕业后直接工作", sources: ["2026-11-12", "2026-11-13"], section: goals.sections?[3]),
            MemoryItem(text: "2026-11-01 更新：「旧」→「新」", sources: ["2026-11-01"], section: goals.historySection),
        ])
        try await write(.work, [
            MemoryItem(text: "完成抽取层 MVP", sources: ["2026-10-19"], section: "Amai"),
            MemoryItem(text: "搭建评测框架", sources: [], section: "MAWS-Eval"),
        ], meta: ["Amai": ["project": "p-1a2b3c", "aka": "旧名|Old name"], "MAWS-Eval": ["project": "p-4d5e6f"]])
        let finance = CategoryPolicy.policy(for: .finance, language: language)
        try await write(.finance, [
            MemoryItem(text: "11 月房租〔85000 JPY〕", sources: ["2026-10-20"], section: finance.sections?[1], attributes: ["amount": "85000", "cur": "JPY", "txn": "2026-10-20"]),
        ])
        // 用户在自己的编辑器里加了一段。
        try fixture.write("work.md", String(decoding: try fixture.read("work.md"), as: UTF8.self) + "\n我自己加的一段。\n")

        let imported = try await fixture.importer.run()
        // 系统写出来的文件全部读得懂：没有任何一处需要按原文另存，也没有需要按 Markdown 重建的活动。
        #expect(imported.issues.isEmpty)
        #expect(imported.memories.total == 5 && imported.history.total == 1 && imported.activities.total == 3)
        #expect(imported.notes.total == 2)

        let report = try await fixture.verifier(language: language).run()
        #expect(report.differences.isEmpty)
        #expect(Set(report.allowed.map(\.kind)) == [.identifierWritten])
        let rendered = try await fixture.rendered(language: language)
        #expect(rendered.count == 4)
        for (path, data) in rendered {
            let text = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: #" <!-- id:m-[0-9a-f]{8} -->"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #" id:m-[0-9a-f]{8}"#, with: "", options: .regularExpression)
            #expect(Data(text.utf8) == (try fixture.read(path)), "\(path)")
        }
    }

    @Test("exporting in another language only rewrites system-generated titles")
    func otherLanguage() async throws {
        let fixture = try MigrationFixture()
        try fixture.copySample("memory-preview-en")
        _ = try await fixture.importer.run()
        let report = try await fixture.verifier(language: .zhHans).run()
        #expect(report.canSwitch)
        let localized = report.allowed.filter { $0.kind == .sectionTitleLocalized }
        #expect(localized.contains(MigrationDifference(kind: .sectionTitleLocalized, file: "goals.md", section: "Plans", original: "Plans", exported: "计划")))
        #expect(localized.contains { $0.file == "work.md" && $0.original == "Change history" && $0.exported == "变更记录" })
        // 项目名不是系统生成的标题，原样保留。
        let workFile = try #require(try await fixture.rendered()["work.md"])
        let work = String(decoding: workFile, as: UTF8.self)
        #expect(work.contains("### Lumen Lab website <!-- project:p-222222 -->") && work.hasPrefix("# Work\n"))
    }

    @Test("activities that exist only in segments.json are listed, not counted as loss")
    func activitiesOnlyInDatabase() async throws {
        let fixture = try MigrationFixture()
        // 这一天有 daily 文件但没有时间线区块；另一天只有片段。
        try fixture.write("daily/\(HardCases.day).md", "# \(HardCases.day)\n\n## 我的笔记\n\n手写\n")
        try fixture.writeSegments(day: HardCases.day, HardCases.segments)
        try fixture.writeSegments(day: "2026-10-21", [MigrationFixture.segment(HardCases.uuidC, day: "2026-10-21", "08:00", "08:30", title: "晨间阅读")])
        _ = try await fixture.importer.run()
        let report = try await fixture.verifier().run()
        #expect(report.canSwitch)
        #expect(report.allowed == [
            MigrationDifference(kind: .timelineBlockAdded, file: "daily/2026-10-20.md"),
            MigrationDifference(kind: .timelineEntryOnlyInDatabase, file: "daily/2026-10-20.md", count: 2),
            MigrationDifference(kind: .timelineBlockAdded, file: "daily/2026-10-21.md"),
            MigrationDifference(kind: .timelineEntryOnlyInDatabase, file: "daily/2026-10-21.md", count: 1),
        ])
    }
}

@Suite("Migration round trip: files the export must not restructure")
struct MemoryMigrationSuppressionTests {
    @Test("a block is never appended to a file whose own text would swallow it")
    func strayMarker() async throws {
        let fixture = try MigrationFixture()
        // 时间线只剩一条开始标记；这一天的片段数据还在。
        let text = "# \(HardCases.day)\n\n<!-- amai:timeline:begin · x -->\n- 我手写的，结束标记被删掉了\n"
        try fixture.write("daily/\(HardCases.day).md", text)
        try fixture.writeSegments(day: HardCases.day, HardCases.segments)
        _ = try await fixture.importer.run()
        #expect(try await fixture.activities(HardCases.day).count == 3)

        // 在后面加一个时间线区块的话，那条孤立的开始标记会和新区块的结束标记配成一对，用户写的内容就落进了"系统区块"里。
        let report = try await fixture.verifier().run()
        #expect(report.canSwitch && report.suppressedBlocks == ["daily/2026-10-20.md"])
        #expect(try await fixture.rendered()["daily/2026-10-20.md"] == Data(text.utf8))
        let target = fixture.base.appendingPathComponent("export")
        #expect(try await fixture.exporter(to: target).run().suppressedBlocks == ["daily/2026-10-20.md"])

        // 没有合上的代码块同理。
        let fenced = try MigrationFixture()
        try fenced.write("work.md", "# 工作\n\n```\n代码块没有合上\n")
        _ = try await fenced.importer.run()
        _ = try await fenced.database.createMemory(MemoryWrite(category: "work", text: "之后写入的记忆", privacy: .inherited(floor: .none)), by: .user)
        let rendered = try await fenced.exporter(to: target).render()
        #expect(rendered.files["work.md"] == Data("# 工作\n\n```\n代码块没有合上\n".utf8) && rendered.suppressedBlocks == ["work.md"])
    }

    @Test("a timeline section added after text that had no final newline is reported as exactly that")
    func finalNewline() async throws {
        let fixture = try MigrationFixture()
        try fixture.write("daily/\(HardCases.day).md", "# \(HardCases.day)\n\n手写，文件末尾没有换行")
        try fixture.writeSegments(day: HardCases.day, [HardCases.segments[0]])
        _ = try await fixture.importer.run()
        let report = try await fixture.verifier().run()
        #expect(report.canSwitch)
        #expect(report.allowed.map(\.kind) == [.finalNewlineAdded, .timelineBlockAdded, .timelineEntryOnlyInDatabase])
        let exported = String(decoding: try #require(try await fixture.rendered()["daily/2026-10-20.md"]), as: UTF8.self)
        #expect(exported.hasPrefix("# \(HardCases.day)\n\n手写，文件末尾没有换行\n\n## 时间线\n\n<!-- amai:timeline:begin"))
    }
}

@Suite("Migration verification: every kind of loss is found")
struct MemoryMigrationLossTests {
    /// 导入难例目录，对数据库做一处改动，返回校验发现的差异。
    private func afterChange(_ change: (MigrationFixture) async throws -> Void) async throws -> [MigrationDifference] {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        _ = try await fixture.importer.run()
        try await change(fixture)
        let report = try await fixture.verifier().run()
        #expect(!report.canSwitch)
        return report.differences
    }

    @Test("a memory that is gone")
    func missingItem() async throws {
        let differences = try await afterChange { fixture in
            let second = try await fixture.memories("work")[1]
            _ = try await fixture.database.deleteMemory(id: second.id, by: .user)
        }
        #expect(differences == [
            MigrationDifference(kind: .itemMissing, file: "work.md", section: "Lumen", index: 2, line: 16, original: "被我改过文字的条目"),
        ])
    }

    @Test("one changed character in a memory")
    func changedText() async throws {
        let differences = try await afterChange { fixture in
            let first = try await fixture.memories("finance")[0]
            try await fixture.database.updateMemory(id: first.id, MemoryChange(text: "11 月房租 85001 日元〔85000 JPY〕"), by: .user)
        }
        #expect(differences == [
            MigrationDifference(
                kind: .itemTextChanged, file: "finance.md", section: "支出", index: 1, line: 7,
                original: "11 月房租 85000 日元〔85000 JPY〕", exported: "11 月房租 85001 日元〔85000 JPY〕"
            ),
        ])
    }

    @Test("a lost structured field")
    func lostField() async throws {
        let differences = try await afterChange { fixture in
            let first = try await fixture.memories("finance")[0]
            try await fixture.database.updateMemory(id: first.id, MemoryChange(attributes: ["amount": "85000", "txn": "2026-10-20"]), by: .user)
        }
        #expect(differences.map(\.kind) == [.itemFieldsChanged])
        #expect(differences[0].original == "amount:85000 cur:JPY txn:2026-10-20" && differences[0].exported == "amount:85000 txn:2026-10-20")
    }

    @Test("a memory moved to another section, and a changed order")
    func movedAndReordered() async throws {
        let moved = try await afterChange { fixture in
            let second = try await fixture.memories("work")[1]
            try await fixture.database.updateMemory(id: second.id, MemoryChange(section: .moved(to: "Lumen Lab")), by: .user)
        }
        #expect(moved.map(\.kind) == [.itemMissing, .itemExtra])
        #expect(moved.map(\.section) == ["Lumen", "Lumen Lab"])
        let reordered = try await afterChange { fixture in
            let items = try await fixture.memories("finance")
            try await fixture.database.reorderMemories(category: "finance", section: "支出", orderedIds: items.reversed().map(\.id), by: .user)
        }
        #expect(reordered.map(\.kind) == [.itemOrderChanged])
    }

    @Test("a lost entry of the change history")
    func lostHistory() async throws {
        let differences = try await afterChange { fixture in
            let record = try await fixture.memories("work", statuses: [.retired])[0]
            _ = try await fixture.database.deleteMemory(id: record.id, by: .user)
        }
        #expect(differences.map(\.kind) == [.itemMissing] && differences[0].section == "变更记录")
    }

    @Test("lost or changed user content outside the block")
    func userContent() async throws {
        let missing = try await afterChange { fixture in
            let note = try #require(try await fixture.notes(.category("work")).first { $0.body.hasPrefix("## 我自己的备忘") })
            _ = try await fixture.database.deleteNote(id: note.id, by: .user)
        }
        #expect(missing.map(\.kind) == [.userContentMissing] && missing[0].file == "work.md" && missing[0].line == 31)

        // 只少了行尾的两个空格。
        let changed = try await afterChange { fixture in
            let note = try #require(try await fixture.notes(.category("work")).first { $0.body.hasPrefix("手写的第一段") })
            try await fixture.database.updateNote(id: note.id, body: note.body.replacingOccurrences(of: "空格   \r\n", with: "空格 \r\n"), by: .user)
        }
        #expect(changed.map(\.kind) == [.userContentChanged] && changed[0].line == 3)
    }

    @Test("lost or changed user content inside a block")
    func blockContent() async throws {
        let differences = try await afterChange { fixture in
            let note = try #require(try await fixture.notes(.category("work")).first { $0.body.hasPrefix("区块里的一段") })
            try await fixture.database.updateNote(id: note.id, body: "区块里的一段手写说明。\n还有第二段。\n", by: .user)
        }
        #expect(differences.map(\.kind) == [.blockContentChanged] && differences[0].section == "Lumen")
        let nested = try await afterChange { fixture in
            let note = try #require(try await fixture.notes(.category("work")).first { $0.body.hasPrefix("  - 嵌套") })
            _ = try await fixture.database.deleteNote(id: note.id, by: .user)
        }
        // 少了第一段，后面的各段依次对不上：都报出来。
        #expect(Set(nested.map(\.kind)) == [.blockContentChanged, .blockContentMissing])
    }

    @Test("lost or changed timeline entries, digest and daily notes")
    func daily() async throws {
        let missing = try await afterChange { fixture in
            _ = try await fixture.database.deleteActivity(id: HardCases.uuidC, by: .user)
        }
        #expect(missing.map(\.kind) == [.timelineEntryMissing])
        #expect(missing[0].section == HardCases.uuidC && missing[0].line == 20)

        let retitled = try await afterChange { fixture in
            let activity = try #require(try await fixture.database.activity(id: HardCases.uuidA, as: .owner))
            _ = try await fixture.database.upsertActivity(
                ActivityWrite(
                    id: activity.id, day: activity.day, start: activity.start.addingTimeInterval(60), end: activity.end,
                    title: "改过的标题", summary: "", category: activity.category, confidence: activity.confidence,
                    privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))
                ),
                by: .user
            )
        }
        #expect(retitled.map(\.kind) == [.timelineEntryTimeChanged, .timelineEntryTitleChanged, .timelineEntrySummaryChanged])
        #expect(retitled[0].original == "09:00–10:30" && retitled[0].exported == "09:01–10:30")

        let digest = try await afterChange { fixture in
            let note = try #require(try await fixture.notes(.day(HardCases.day)).first(where: \.isDayDigest))
            try await fixture.database.updateNote(id: note.id, body: note.body.replacingOccurrences(of: "- 完成草案\n", with: ""), by: .user)
        }
        #expect(digest.map(\.kind) == [.digestChanged])

        let note = try await afterChange { fixture in
            let note = try #require(try await fixture.notes(.day(HardCases.day)).first { $0.body.hasPrefix("## 我的笔记") })
            // 只把 CRLF 换成了 LF。
            try await fixture.database.updateNote(id: note.id, body: note.body.replacingOccurrences(of: "\r\n", with: "\n"), by: .user)
        }
        #expect(note.map(\.kind) == [.userContentChanged])
    }

    /// 存储层没有接口能造出来的丢失：直接改导出的字节。
    @Test("losses made by editing the exported bytes directly")
    func editedExport() async throws {
        let fixture = try MigrationFixture()
        try HardCases.install(in: fixture)
        _ = try await fixture.importer.run()
        var original: [String: Data] = [:]
        for path in MemoryMigrationFiles.regularFiles(in: fixture.root, includingHidden: false) { original[path] = try fixture.read(path) }
        let exported = try await fixture.rendered()

        func kinds(_ path: String, _ change: (Data?) -> Data?) -> [MigrationDifference.Kind] {
            var edited = exported
            edited[path] = change(exported[path])
            return MemoryMigrationVerifier.compare(original: original, exported: edited, timeZone: MigrationFixture.timeZone).differences.map(\.kind)
        }
        #expect(kinds("work.md") { $0 }.isEmpty)
        // 少一个来源日期。
        #expect(kinds("work.md") { replacing($0, "src:2026-10-19,2026-10-20", with: "src:2026-10-19") } == [.itemSourcesChanged])
        // 少了项目的别名。
        #expect(kinds("work.md") { replacing($0, "aka:Atlas ", with: "") } == [.sectionMetadataChanged])
        // 文字只差 Unicode 规范化形式：字符串相等会认为相同，按字节不同。
        #expect("cafe\u{0301}" == "caf\u{00E9}")
        #expect(kinds("work.md") { replacing($0, "cafe\u{0301}", with: "caf\u{00E9}") } == [.userContentChanged])
        #expect(kinds("finance.md") { replacing($0, "〔85000 JPY〕 <!--", with: "〔85000 JPY〕 <!--") }.isEmpty)
        #expect(kinds("finance.md") { replacing($0, "note:a%20b%25", with: "note:a%20b") } == [.itemFieldsChanged])
        // 去掉了文件开头的 BOM。
        #expect(kinds("finance.md") { replacing($0, "\u{FEFF}# 财务", with: "# 财务") } == [.userContentMissing, .scaffoldChanged])
        // 文件末尾多了一个换行。
        #expect(kinds("work.md") { ($0 ?? Data()) + Data("\n".utf8) } == [.userContentChanged])
        // 用户内容还在，但被挪到了区块的另一边。
        let moved = kinds("goals.md") { data in
            let text = String(decoding: data ?? Data(), as: UTF8.self)
            let head = "# 目标\n\n"
            let cut = text.range(of: "\n## Amai 整理的记忆")!.lowerBound
            return Data((head + String(text[cut...]) + String(text[text.index(text.startIndex, offsetBy: head.count)..<cut])).utf8)
        }
        #expect(moved.contains(.structureChanged))
        // 区块里的手写段落之间少了一个空行。
        #expect(kinds("work.md") { replacing($0, "手写说明。\n\n还有", with: "手写说明。\n还有") } == [.blockContentChanged])
        // 时间线：摘要变了；整个文件没有了；整个区块没有了。
        #expect(kinds("daily/2026-10-20.md") { replacing($0, "  只在 Markdown 里留着。\n", with: "  只在 Markdown 里。\n") } == [.timelineEntrySummaryChanged])
        #expect(kinds("daily/2026-10-20.md") { _ in nil } == [.fileMissing])
        let withoutBlock = kinds("finance.md") { data in
            let text = String(decoding: data ?? Data(), as: UTF8.self)
            return Data(text[..<text.range(of: "<!-- amai:memory:begin")!.lowerBound].utf8)
        }
        // 区块没有了，它的小节标题也就成了普通的文字。
        #expect(withoutBlock == [.userContentChanged, .scaffoldChanged, .blockMissing])
        // 多出一条原来没有的记忆。
        #expect(kinds("finance.md") { replacing($0, "<!-- amai:memory:end -->", with: "- 多出来的 <!-- src:2026-10-20 -->\n<!-- amai:memory:end -->") } == [.itemExtra])
        // 导出里多了一个有内容的文件。
        #expect(kinds("social.md") { _ in Data("凭空多出来的\n".utf8) } == [.fileOnlyInExport])
    }
}

@Suite("Migration verification: allowed differences")
struct MemoryMigrationAllowedDifferenceTests {
    private let zone = MigrationFixture.timeZone

    private func compare(_ path: String, _ original: String, _ exported: String) -> VerificationReport {
        MemoryMigrationVerifier.compare(original: [path: Data(original.utf8)], exported: [path: Data(exported.utf8)], timeZone: zone)
    }

    @Test("each allowed difference is reported as such, and only when the content itself is identical")
    func allowed() {
        let block = { (begin: String, body: String) in "# Goals\n\n## Curated by Amai\n\n<!-- amai:memory:begin · \(begin) -->\n\(body)<!-- amai:memory:end -->\n" }

        // 标识、旧的 kind:、字段顺序、区块说明、空行与 CRLF。
        let original = block("old", "### Plans\r\n- 甲 <!-- src:2026-10-19 kind:stated -->\r\n\r\n\r\n- 乙 <!--  cur:JPY   src:2026-10-20 -->\n")
        let exported = block("new", "### Plans\n- 甲 <!-- src:2026-10-19 id:m-00000001 -->\n- 乙 <!-- src:2026-10-20 cur:JPY id:m-00000002 -->\n")
        let report = compare("goals.md", original, exported)
        #expect(report.canSwitch)
        #expect(report.allowed.map(\.kind) == [.identifierWritten, .legacyKindDropped, .metadataFormatNormalized, .blockNoteRewritten, .blockLayoutNormalized])
        #expect(report.allowed[0].count == 2)
        // 同样的写法差异，但少了一个字段：照样是丢失。
        #expect(compare("goals.md", original, exported.replacingOccurrences(of: " cur:JPY", with: "")).differences.map(\.kind) == [.itemFieldsChanged])
        // 标识不能当成结构化字段的替身：原来叫 id 之外的字段丢了要报。
        #expect(compare("goals.md", original, exported.replacingOccurrences(of: "- 甲 <!-- src:2026-10-19 id:m-00000001 -->", with: "- 甲")).differences.map(\.kind) == [.itemSourcesChanged])

        // 推荐小节与系统标题换了语言、小节换了先后。
        let english = "# Goals\n\n## Curated by Amai\n\n<!-- amai:memory:begin · x -->\n### Plans\n- 甲\n### Decisions\n- 乙\n### Change history\n- 丙\n<!-- amai:memory:end -->\n"
        let chinese = "# 目标\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n### 决策\n- 乙\n\n### 计划\n- 甲\n\n### 变更记录\n- 丙\n<!-- amai:memory:end -->\n"
        let localized = compare("goals.md", english, chinese)
        #expect(localized.canSwitch)
        #expect(localized.allowed.map(\.kind) == [
            .generatedHeadingRewritten, .sectionTitleLocalized, .sectionTitleLocalized, .sectionTitleLocalized, .sectionOrderChanged,
            .blockLayoutNormalized,
        ])
        // 用户自己起的标题不是系统生成的：变了就是变了。
        #expect(compare("goals.md", english.replacingOccurrences(of: "# Goals", with: "# My goals"), chinese).differences.map(\.kind) == [.userContentMissing, .scaffoldChanged])
        // 项目名（不是推荐小节）不享受"换语言"的宽容。
        let renamed = compare("work.md", "<!-- amai:memory:begin · x -->\n### Plans\n- 甲\n<!-- amai:memory:end -->\n", "<!-- amai:memory:begin · x -->\n### 计划\n- 甲\n<!-- amai:memory:end -->\n")
        #expect(renamed.differences.map(\.kind) == [.itemMissing, .itemExtra])
        // 骨架里空行的数量变了，不是"换了语言"。
        #expect(compare("goals.md", english, chinese.replacingOccurrences(of: "# 目标\n\n", with: "# 目标\n")).differences.map(\.kind) == [.scaffoldChanged])
    }

    @Test("timeline: language of the low-confidence tag, conf/src formatting, order and database-only entries")
    func timeline() {
        let a = HardCases.uuidA, b = HardCases.uuidB, c = HardCases.uuidC
        let file = { (body: String) in "# 2026-10-20\n\n## 时间线\n\n<!-- amai:timeline:begin · x -->\n\(body)<!-- amai:timeline:end -->\n" }
        let original = file(
            "- 10:30–10:45 〔低置信〕使用浏览器 <!-- seg:\(b) conf:0.30 src:fallback:metadata -->\n"
                + "- 09:00–10:30 写文档 <!-- seg:\(a) conf:0.88 src:mlx:test -->\n  摘要。\n"
        )
        let exported = file(
            "- 09:00–10:30 写文档 <!-- seg:\(a) conf:0.90 src:legacy:extraction -->\n  摘要。\n"
                + "- 10:30–10:45 [low confidence] 使用浏览器 <!-- seg:\(b) conf:0.30 src:fallback:metadata -->\n"
                + "- 11:00–11:30 只在数据库里的活动 <!-- seg:\(c) conf:0.80 src:mlx:test -->\n"
        )
        let report = compare("daily/2026-10-20.md", original, exported)
        #expect(report.canSwitch && report.timelineEntriesCompared == 2)
        #expect(report.allowed.map(\.kind) == [
            .timelineEntryMetadataRewritten, .timelineEntryFormatNormalized, .timelineEntryOnlyInDatabase, .timelineOrderChanged,
            .blockLayoutNormalized,
        ])
        // 时间差一分钟就是差异。
        let shifted = compare("daily/2026-10-20.md", original, exported.replacingOccurrences(of: "- 09:00–10:30 写文档", with: "- 09:00–10:31 写文档"))
        #expect(shifted.differences.map(\.kind) == [.timelineEntryTimeChanged])
    }

    @Test("the list of allowed kinds is exactly the documented one")
    func allowedKinds() {
        #expect(Set(MigrationDifference.Kind.allCases.filter(\.isAllowed)) == [
            .identifierWritten, .legacyKindDropped, .metadataFormatNormalized, .sectionTitleLocalized, .sectionOrderChanged,
            .blockNoteRewritten, .blockLayoutNormalized, .generatedHeadingRewritten, .timelineEntryOnlyInDatabase,
            .timelineBlockAdded, .timelineEntryMetadataRewritten, .timelineEntryFormatNormalized, .timelineOrderChanged,
            .finalNewlineAdded, .emptyFileNotExported,
        ])
    }

    @Test("an empty source file that the export does not write again is not a loss; a non-empty one is")
    func emptyFileNotExported() {
        func kinds(_ original: Data) -> (allowed: [MigrationDifference.Kind], blocking: [MigrationDifference.Kind]) {
            let report = MemoryMigrationVerifier.compare(
                original: ["daily/2026-10-21.md": original], exported: [:], timeZone: MigrationFixture.timeZone
            )
            return (report.allowed.map(\.kind), report.differences.map(\.kind))
        }
        #expect(kinds(Data()) == ([.emptyFileNotExported], []))
        #expect(kinds(Data(" \n\t\r\n".utf8)) == ([.emptyFileNotExported], []))
        #expect(kinds(Data("手写的一行\n".utf8)).blocking == [.fileMissing])
    }
}

@Suite("Migration round trip: generated documents")
struct MemoryMigrationGeneratedTests {
    /// 固定种子的伪随机数：每次运行生成同样的文档。
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var z = state
            z ^= z >> 33
            z = z &* 0xff51afd7ed558ccd
            z ^= z >> 33
            return z
        }
    }

    /// 默认 300 轮、固定种子；排查问题时可以用环境变量加大轮数或换种子。
    private static let rounds = ProcessInfo.processInfo.environment["AMAI_MIGRATION_ROUNDS"].flatMap(Int.init) ?? 300
    private static let seed = ProcessInfo.processInfo.environment["AMAI_MIGRATION_SEED"].flatMap(UInt64.init) ?? 20261127

    private static let userLines = [
        "手写的一行", "行尾有空格   ", "", "", "- 用户自己的列表项", "  - 嵌套", "## 我的小节", "### 我的小小节", "> 引用", "```", "~~~",
        "cafe\u{0301} ｆｕｌｌ", "<!-- 我自己的注释 -->", "<!-- amai:memory:end -->", "<!-- amai:memory:begin · 假的 -->", "\u{3000}全角空格开头", "\t制表符",
        "# Work", "## Amai 整理的记忆", "- 条目甲 <!-- src:2026-10-19 -->",
    ]
    private static let blockLines = [
        "### 项目甲 <!-- project:p-aaaaaa -->", "### 项目乙", "### 变更记录", "### 项目甲 <!-- project:p-bbbbbb -->", "### 空的",
        "- 条目甲 <!-- src:2026-10-19 -->", "- 条目乙 <!-- src:2026-10-19,2026-10-20 kind:inferred -->", "- 条目丙", "- 条目丁 <!-- cur:JPY amount:100 src:2026-10-21 -->",
        "- 条目甲 <!-- src:2026-10-22 -->", "  - 缩进的条目", "- 条目戊 <!-- src:2026-10-19 手写 -->", "- 带注释符号 <!-- 备注 -->", "- 条目己 <!-- id:m-0000beef src:2026-10-23 -->",
        "手写的段落", "", "", "   ", "- 2026-10-25 撤下：「旧条目」（原因） <!-- src:2026-10-25 -->", "```", "-  多一个空格的条目", "- 条目庚   <!-- src:2026-10-24 -->  ",
        "<!-- amai:memory:begin · 嵌套的开始标记 -->", "###没有空格", "- 条目辛 <!-- src: -->", "- 条目壬 <!-- note:a%20b -->",
    ]

    /// 独立于迁移代码的核对：原文件里的每一个非空行，要么原样出现在导出里，要么是系统写的行——
    /// 那样的话它的文字部分（注释之前）必须出现在导出的某一行里。
    private func everyLineSurvives(_ original: Data, _ exported: Data) -> [String] {
        func lines(_ data: Data) -> [String] {
            String(decoding: data, as: UTF8.self).components(separatedBy: "\n").map { line in
                var line = Substring(line)
                while let last = line.unicodeScalars.last, last == "\r" || last == " " || last == "\t" { line.unicodeScalars.removeLast() }
                return String(line)
            }
        }
        // 低置信标记随导出语言重写：比较时去掉。
        func plain(_ line: String) -> String {
            TimelineBlock.allLowConfidenceTags.reduce(line) { $0.replacingOccurrences(of: $1, with: "") }
        }
        let after = lines(exported).map(plain)
        let present = Set(after.map { Array($0.utf8) })
        var lost: [String] = []
        for line in lines(original).map(plain) where !line.isEmpty && !present.contains(Array(line.utf8)) {
            if line.hasPrefix("<!-- amai:") && (line.contains(":begin") || line.hasSuffix(":end -->")) { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let text = trimmed.range(of: " <!--").map { String(trimmed[..<$0.lowerBound]) } ?? trimmed
            let stem = text.trimmingCharacters(in: .whitespaces)
            if (stem.hasPrefix("- ") || stem.hasPrefix("### ")), after.contains(where: { $0.hasPrefix(stem) }) { continue }
            lost.append(line)
        }
        return lost
    }

    @Test("300 generated category files: nothing is lost, the round trip reports no difference, and a second import changes nothing")
    func generated() async throws {
        var generator = Generator(state: Self.seed)
        for round in 0..<Self.rounds {
            var text = ""
            func add(_ line: String) { text += line + (Int.random(in: 0..<8, using: &generator) == 0 ? "\r\n" : "\n") }
            if Bool.random(using: &generator) { add("# 工作") }
            for _ in 0..<Int.random(in: 0..<6, using: &generator) { add(Self.userLines.randomElement(using: &generator)!) }
            if Int.random(in: 0..<10, using: &generator) > 0 {
                if Bool.random(using: &generator) { add("## Amai 整理的记忆"); add("") }
                add("<!-- amai:memory:begin · x -->")
                for _ in 0..<Int.random(in: 0..<12, using: &generator) { add(Self.blockLines.randomElement(using: &generator)!) }
                if Int.random(in: 0..<12, using: &generator) > 0 { add("<!-- amai:memory:end -->") }
            }
            for _ in 0..<Int.random(in: 0..<5, using: &generator) { add(Self.userLines.randomElement(using: &generator)!) }
            if Bool.random(using: &generator), text.hasSuffix("\n") { text.removeLast() }

            let fixture = try MigrationFixture()
            try fixture.write("work.md", text)
            let first = try await fixture.importer.run()
            #expect(first.notImported.isEmpty, "round \(round)")
            let exported = try #require(try await fixture.rendered()["work.md"], "round \(round)")
            #expect(everyLineSurvives(Data(text.utf8), exported) == [], "round \(round)")
            let report = try await fixture.verifier().run()
            #expect(report.differences.isEmpty, "round \(round)")
            let statistics = try await fixture.database.derivedStatistics()
            let second = try await fixture.importer.run()
            #expect(second.filesUnchanged == 1 && second.memories.created == 0 && second.notes.created == 0, "round \(round)")
            #expect(try await fixture.database.derivedStatistics() == statistics, "round \(round)")
            // 导出的文件，现有的读取代码读得出来（不抛错、条目都有文字）。
            let items = Consolidator.memoryBlock.content(in: String(decoding: exported, as: UTF8.self)).map(MemoryItems.parse) ?? []
            #expect(items.allSatisfy { !$0.text.isEmpty }, "round \(round)")
        }
    }

    private static let dailyUserLines = [
        "今天写了点东西", "", "", "## 我的笔记", "- 列表", "行尾空格  ", "```", "<!-- amai:timeline:end -->", "<!-- amai:digest:begin · 假的 -->", "## 时间线", "## 摘要",
    ]

    @Test("300 generated daily files with segments: nothing is lost and the round trip reports no difference")
    func generatedDaily() async throws {
        var generator = Generator(state: Self.seed &+ 1)
        let day = HardCases.day
        let ids = [HardCases.uuidA, HardCases.uuidB, HardCases.uuidC, HardCases.uuidD]
        for round in 0..<Self.rounds {
            var text = ""
            func add(_ line: String) { text += line + (Int.random(in: 0..<10, using: &generator) == 0 ? "\r\n" : "\n") }
            var segments: [ActivitySegment] = []
            if Bool.random(using: &generator) { add("# \(day)"); add("") }
            for _ in 0..<Int.random(in: 0..<3, using: &generator) { add(Self.dailyUserLines.randomElement(using: &generator)!) }
            if Bool.random(using: &generator) {
                if Bool.random(using: &generator) { add("## 摘要"); add("") }
                add("<!-- amai:digest:begin · x -->")
                for _ in 0..<Int.random(in: 0..<4, using: &generator) { add(["活跃 1 小时。", "", "- 要点", "  缩进  "].randomElement(using: &generator)!) }
                add("<!-- amai:digest:end -->")
            }
            for _ in 0..<Int.random(in: 0..<3, using: &generator) { add(Self.dailyUserLines.randomElement(using: &generator)!) }
            if Int.random(in: 0..<8, using: &generator) > 0 {
                if Bool.random(using: &generator) { add("## 时间线"); add("") }
                add("<!-- amai:timeline:begin · x -->")
                var seen: Set<String> = []
                var afterEntry = false
                for _ in 0..<Int.random(in: 0..<8, using: &generator) {
                    let choice = Int.random(in: 0..<10, using: &generator)
                    defer { afterEntry = choice > 4 }
                    switch choice {
                    case 0: add("区块里手写的一行")
                    case 1: add("")
                    case 2: add("- 08:00–08:10 标识不是 UUID <!-- seg:XYZ conf:0.50 src:eval -->")
                    // 紧跟在条目后面的缩进行会被读成它的摘要，与片段不一致——那是另一个测试的内容。
                    case 3: add(afterEntry ? "没有缩进的一行" : "  没有条目的缩进行")
                    case 4: add("- 9:00–9:30 时间少一位 <!-- seg:\(ids[0]) conf:0.80 src:mlx:test -->")
                    default:
                        let id = ids.randomElement(using: &generator)!
                        let hour = Int.random(in: 9..<20, using: &generator)
                        let low = Bool.random(using: &generator)
                        let summary = Bool.random(using: &generator) ? "摘要 \(hour)。" : ""
                        let segment = MigrationFixture.segment(
                            id, day: day, String(format: "%02d:00", hour), String(format: "%02d:40", hour), title: "活动 \(hour)", summary: summary,
                            confidence: low ? 0.3 : 0.9, provider: low ? "fallback:metadata" : "mlx:test"
                        )
                        for line in TimelineBlock.line(for: segment, timeZone: MigrationFixture.timeZone, language: [.zhHans, .en, .ja].randomElement(using: &generator)!)
                            .split(separator: "\n") { add(String(line)) }
                        // 有的片段数据还在，有的已经没有了。片段对应的是这个标识第一次出现的那一条（后面重复的是用户内容）。
                        if seen.insert(id).inserted, Bool.random(using: &generator) { segments.append(segment) }
                    }
                }
                if Int.random(in: 0..<12, using: &generator) > 0 { add("<!-- amai:timeline:end -->") }
            }
            for _ in 0..<Int.random(in: 0..<4, using: &generator) { add(Self.dailyUserLines.randomElement(using: &generator)!) }
            if Bool.random(using: &generator), text.hasSuffix("\n") { text.removeLast() }

            let fixture = try MigrationFixture()
            try fixture.write("daily/\(day).md", text)
            if Bool.random(using: &generator) { try fixture.writeSegments(day: day, segments) }
            let first = try await fixture.importer.run()
            #expect(first.notImported.isEmpty, "round \(round)")
            let exported = try #require(try await fixture.rendered()["daily/\(day).md"], "round \(round)")
            #expect(everyLineSurvives(Data(text.utf8), exported) == [], "round \(round)")
            let report = try await fixture.verifier().run()
            #expect(report.differences.isEmpty, "round \(round)")
            let statistics = try await fixture.database.derivedStatistics()
            let second = try await fixture.importer.run()
            #expect(second.filesUnchanged == 1 && second.activities.created == 0 && second.notes.created == 0, "round \(round)")
            #expect(try await fixture.database.derivedStatistics() == statistics, "round \(round)")
        }
    }
}
