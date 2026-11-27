import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemory
@testable import AmaiMemoryMigration

/// 记忆迁移测试用的现场：临时的记忆目录与旧片段目录、内存里的主数据库与迁移台账。全部是合成数据。
final class MigrationFixture: Sendable {
    static let timeZone = TimeZone(identifier: "Asia/Tokyo")!

    let base: URL
    let root: URL
    let extracted: URL
    let database: AmaiDatabase
    let ledger: MemoryMigrationLedger

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("amai-migration-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("memory", isDirectory: true)
        extracted = base.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("daily"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        database = try AmaiDatabase.inMemory()
        // 台账在主数据库里（正式用法）。
        ledger = MemoryMigrationLedger(database: database)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    /// 另一套空的数据库与台账，指向同一份输入：用来与"一次跑完"的结果对照。
    func fresh() throws -> MigrationFixture {
        let other = try MigrationFixture()
        try FileManager.default.removeItem(at: other.root)
        try FileManager.default.removeItem(at: other.extracted)
        try FileManager.default.copyItem(at: root, to: other.root)
        try FileManager.default.copyItem(at: extracted, to: other.extracted)
        return other
    }

    func write(_ path: String, _ text: String) throws {
        try write(path, Data(text.utf8))
    }

    func write(_ path: String, _ data: Data) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func read(_ path: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(path))
    }

    /// 按 `ExtractionStore` 的格式写某一天的 `segments.json`。
    func writeSegments(day: String, _ segments: [ActivitySegment]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try writeSegments(day: day, raw: try encoder.encode(segments))
    }

    func writeSegments(day: String, raw: Data) throws {
        let directory = extracted.appendingPathComponent(day, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try raw.write(to: directory.appendingPathComponent("segments.json"))
    }

    var importer: MemoryImporter {
        MemoryImporter(root: root, extracted: extracted, database: database, ledger: ledger, timeZone: Self.timeZone)
    }

    func exporter(to directory: URL, language: MemoryLanguage = .zhHans) -> MemoryExporter {
        MemoryExporter(database: database, root: directory, language: language, ledger: ledger, timeZone: Self.timeZone)
    }

    func verifier(language: MemoryLanguage = .zhHans) -> MemoryMigrationVerifier {
        MemoryMigrationVerifier(root: root, database: database, ledger: ledger, language: language, timeZone: Self.timeZone)
    }

    /// 数据库渲染出来的各个文件（不写磁盘）。
    func rendered(language: MemoryLanguage = .zhHans) async throws -> [String: Data] {
        try await exporter(to: base.appendingPathComponent("unused"), language: language).render().files
    }

    func memories(_ category: String, statuses: Set<MemoryStatus> = [.active]) async throws -> [MemoryRecord] {
        try await MemoryMigrationFiles.memories(in: category, database: database).filter { statuses.contains($0.status) }
    }

    func notes(_ scope: NoteScope) async throws -> [NoteRecord] {
        try await database.notes(scope: scope, as: .owner)
    }

    func activities(_ day: String) async throws -> [ActivityRecord] {
        try await MemoryMigrationFiles.activities(on: day, database: database).sorted { $0.start < $1.start }
    }

    /// 记忆目录里每个文件的哈希（含隐藏文件）：核对"导入没有动过任何文件"。
    func snapshot() -> [String: String] {
        var result: [String: String] = [:]
        for path in MemoryMigrationFiles.regularFiles(in: root, includingHidden: true) {
            result[path] = (try? Data(contentsOf: root.appendingPathComponent(path))).map(SchemaMigration.sha256)
        }
        return result
    }

    /// 把合成的示例目录复制进来。
    func copySample(_ name: String) throws {
        let source = Self.samples.appendingPathComponent(name)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.copyItem(at: source, to: root)
    }

    func copySampleSegments(_ name: String) throws {
        try FileManager.default.removeItem(at: extracted)
        try FileManager.default.copyItem(at: Self.samples.appendingPathComponent(name), to: extracted)
    }

    static let samples = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples", isDirectory: true)

    static func segment(
        _ id: String, day: String, _ start: String, _ end: String, title: String, summary: String = "",
        category: ActivityCategory = .work, confidence: Double = 0.88, provider: String = "mlx:test"
    ) -> ActivitySegment {
        ActivitySegment(
            id: UUID(uuidString: id)!,
            timeRange: TimeRange(
                start: MigrationSchema.date(day: day, time: start, timeZone: timeZone)!,
                end: MigrationSchema.date(day: day, time: end, timeZone: timeZone)!
            ),
            title: title, summary: summary, category: category, apps: ["com.example.app"], observations: [UUID()],
            confidence: confidence, provider: provider,
            updatedAt: MigrationSchema.date(day: day, time: end, timeZone: timeZone)!
        )
    }

    static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    /// 文件里系统区块之外的字节：开始标记所在行之前，与结束标记所在行之后。
    static func outside(_ data: Data, block: String) -> (before: Data, after: Data)? {
        let text = [UInt8](data)
        let begin = Array("<!-- amai:\(block):begin".utf8)
        let end = Array("<!-- amai:\(block):end -->".utf8)
        func find(_ needle: [UInt8], from: Int) -> Int? {
            guard text.count >= needle.count else { return nil }
            return (from...(text.count - needle.count)).first { Array(text[$0..<($0 + needle.count)]) == needle }
        }
        guard let b = find(begin, from: 0), let e = find(end, from: b) else { return nil }
        var after = e + end.count
        if after < text.count, text[after] == 0x0A { after += 1 }
        return (Data(text[..<b]), Data(text[after...]))
    }
}

/// 一组覆盖边界情况的"难例"记忆目录内容。全部是合成的。
enum HardCases {
    static let uuidA = "11111111-1111-4111-8111-111111111111"
    static let uuidB = "22222222-2222-4222-8222-222222222222"
    static let uuidC = "33333333-3333-4333-8333-333333333333"
    static let uuidD = "44444444-4444-4444-8444-444444444444"

    /// 区块前后都有用户内容；CRLF、行尾空格、连续空行、全角与组合字符；文件末尾没有换行。
    static let work = "# 工作\r\n\r\n手写的第一段，行尾有空格   \r\n\r\n\r\n\r\ncafe\u{0301} ｆｕｌｌ　ｗｉｄｔｈ 👩‍👩‍👧‍👦\n"
        + "\n## Amai 整理的记忆\n\n"
        + "<!-- amai:memory:begin · 由 Amai 根据每日记录自动维护 -->\n"
        + "### Lumen <!-- project:p-111111 aka:Atlas -->\n"
        + "- 完成同步协议草案 <!-- src:2026-10-19,2026-10-20 -->\n"
        + "  - 嵌套的子条目，是我自己加的\n"
        + "  - 第二个子条目\n"
        + "- 被我改过文字的条目 <!-- src:2026-10-21 kind:inferred -->\n"
        + "- 去掉了注释的条目\n"
        + "\n"
        + "区块里的一段手写说明。\n"
        + "\n"
        + "还有第二段。\n"
        + "### Lumen Lab\n"
        + "- 完成同步协议草案 <!-- src:2026-10-22 -->\n"
        + "- 注释里夹了别的文字 <!-- src:2026-10-22 这是我的备注 -->\n"
        + "- 字段顺序不规范   <!--  txn:2026-10-20   src:2026-10-20 -->\n"
        + "### 空的小节\n"
        + "### 变更记录\n"
        + "- 2026-10-25 撤下：「后端原型使用 Python 编写」（已迁移到 Go） <!-- src:2026-10-25 -->\n"
        + "<!-- amai:memory:end -->\n"
        + "\n## 我自己的备忘\n\n- 一\n  - 二\n\n\n末尾没有换行"

    /// 代码块里出现了类似区块标记的文字，之后才是真正的区块。
    static let goals = "# 目标\n\n下面是我记的格式示例：\n\n```markdown\n<!-- amai:memory:begin · 示例 -->\n- 这不是记忆 <!-- src:2026-01-01 -->\n<!-- amai:memory:end -->\n```\n\n## Amai 整理的记忆\n\n"
        + "<!-- amai:memory:begin · x -->\n### 计划\n- 明年投稿 <!-- src:2026-10-12 -->\n<!-- amai:memory:end -->\n"

    /// 只有开始标记、没有结束标记。
    static let health = "# 健康\n\n我自己记的：最近睡得不好。\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n### 健康关注\n- 偶尔胸闷 <!-- src:2026-11-03 -->\n\n后面被我不小心删掉了结束标记\n"

    static let finance = "\u{FEFF}# 财务\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n### 支出\n"
        + "- 11 月房租 85000 日元〔85000 JPY〕 <!-- src:2026-10-20 amount:85000 cur:JPY txn:2026-10-20 -->\n"
        + "- 备注里有空格的条目 <!-- src:2026-10-21 note:a%20b%25 -->\n<!-- amai:memory:end -->\n"

    /// 只有标题。
    static let general = "# 我的档案\n"

    static let day = "2026-10-20"

    static let daily = "# 2026-10-20\n\n## 摘要\n\n<!-- amai:digest:begin · 由 Amai 每日整理自动生成 -->\n"
        + "活跃 2 小时 5 分（工作 2 小时 5 分），09:00–11:05。\n\n主要在写同步协议。\n\n- 完成草案\n"
        + "<!-- amai:digest:end -->\n\n## 时间线\n\n"
        + "<!-- amai:timeline:begin · x -->\n"
        + "- 09:00–10:30 编写同步协议草案 <!-- seg:\(uuidA) conf:0.88 src:mlx:test -->\n"
        + "  在编辑器里写协议文档。\n"
        + "- 10:30–10:45 〔低置信〕使用浏览器 <!-- seg:\(uuidB) conf:0.30 src:fallback:metadata -->\n"
        + "这一行是我在区块里随手写的\n"
        + "- 10:45–11:05 片段数据里已经没有的条目 <!-- seg:\(uuidC) conf:0.75 src:mlx:test -->\n"
        + "  只在 Markdown 里留着。\n"
        + "- 11:10–11:20 标识不是 UUID 的条目 <!-- seg:ABC conf:0.90 src:eval -->\n"
        + "<!-- amai:timeline:end -->\n\n## 我的笔记\n\n今天身体不太舒服，下午去了医院。\r\n\r\n- 花了 3200 日元\n"

    static var segments: [ActivitySegment] {
        [
            MigrationFixture.segment(uuidA, day: day, "09:00", "10:30", title: "编写同步协议草案", summary: "在编辑器里写协议文档。"),
            MigrationFixture.segment(
                uuidB, day: day, "10:30", "10:45", title: "使用浏览器", category: .other, confidence: 0.3, provider: "fallback:metadata"
            ),
            // 空闲片段不写进 daily。
            MigrationFixture.segment(uuidD, day: day, "12:00", "13:00", title: "离开", category: .idle, confidence: 0.8, provider: "rule:idle"),
        ]
    }

    static func install(in fixture: MigrationFixture) throws {
        try fixture.write("work.md", work)
        try fixture.write("goals.md", goals)
        try fixture.write("health.md", health)
        try fixture.write("finance.md", finance)
        try fixture.write("general.md", general)
        try fixture.write("daily/\(day).md", daily)
        try fixture.writeSegments(day: day, segments)
    }
}
