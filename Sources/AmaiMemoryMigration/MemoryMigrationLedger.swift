import AmaiStore
import Foundation
import GRDB

/// 迁移台账：导入与导出需要、而主数据库目前没有地方放的三样东西。
///
/// 1. **对应关系**（`import_record`）：Markdown 里的每个条目、每段用户内容、每个旧片段对应数据库里的哪一行。
///    重复导入靠它不产生重复行；输入变了靠它找到该删的行。
/// 2. **文件版式**（`import_file.layout`）：一个文件由哪些段依次组成——系统骨架（标题与空行，原样保存）、
///    哪条笔记在哪个位置、小节的顺序与元数据（Work 项目的稳定 ID 与别名）。导出靠它把笔记写回原来的位置。
///    `note` 表只有"所在范围"与"范围内的先后"，表达不了"在系统区块之前还是之后""在时间线区块里的哪一条后面"。
/// 3. **上一次导出的内容哈希**（`export_file`）：导出前用它判断目标文件有没有被外部改过。
///
/// **存放位置**：主数据库（`init(database:)`）。版式与对应关系不可重建，按 AGENTS.md 必须放在主数据库里。
/// 独立文件（`init(url:)`、`inMemory()`）只用于测试与一次性的校验。
/// 写入一行与记下对应关系仍不在同一个事务里（行由存储层的公开接口写入）：导入在每次写入前
/// 先按内容认领数据库里已有的行（见 `MemoryImporter`），中断后续跑不会产生重复。
///
/// 台账里没有用户写下的内容：只有标识、哈希、系统骨架的字节（标题与空行）和小节名。
public final class MemoryMigrationLedger: Sendable {
    private let queue: any DatabaseWriter

    /// 三张表的定义。主数据库在 `v2-derived` 里建好它们；独立的台账文件（测试与一次性校验）用同一份定义。
    public static var schemaSQL: String { AmaiDatabase.memoryMigrationSchemaSQL }

    public enum LedgerError: Error, Equatable {
        /// 台账文件打不开或不是这个版本认识的。原文件保留，不删除重建：没有它，导出就不知道笔记原来的位置。
        case unusable(String)
    }

    /// 打开（或新建）台账文件。
    public init(url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            queue = try DatabaseQueue(path: url.path)
            try Self.migrator.migrate(queue)
        } catch {
            throw LedgerError.unusable(String(describing: type(of: error)))
        }
    }

    private init(queue: DatabaseQueue) throws {
        self.queue = queue
        try Self.migrator.migrate(queue)
    }

    /// 使用主数据库里的三张表（由主数据库的迁移建好）。
    public init(database: AmaiDatabase) {
        queue = database.databaseWriter
    }

    /// 内存里的台账，供测试与一次性的校验使用。
    public static func inMemory() throws -> MemoryMigrationLedger {
        try MemoryMigrationLedger(queue: try DatabaseQueue())
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-memory-migration") { db in
            try db.execute(sql: schemaSQL)
        }
        return migrator
    }

    // MARK: - 导入过的文件

    struct FileRow: Sendable {
        var path: String
        var fingerprint: String
        var sourceSHA256: String?
        var complete: Bool
        var layout: MigrationFileLayout
        var issues: [StoredIssue]
    }

    /// 存在台账里的问题：种类、文件与行号。
    struct StoredIssue: Codable, Sendable, Equatable {
        var kind: String
        var file: String
        var line: Int?
    }

    enum RecordKind: String, Sendable {
        case memory, history, note, activity
    }

    struct Record: Sendable, Equatable {
        var path: String
        var key: String
        var kind: RecordKind
        var targetID: String
        var adopted = false
        var detail: String?
    }

    private static func fileRow(_ row: Row) -> FileRow {
        let decoder = JSONDecoder()
        return FileRow(
            path: row["path"], fingerprint: row["fingerprint"], sourceSHA256: row["source_sha256"], complete: row["complete"],
            layout: (try? decoder.decode(MigrationFileLayout.self, from: row["layout"] as Data)) ?? MigrationFileLayout(),
            issues: (row["issues"] as Data?).flatMap { try? decoder.decode([StoredIssue].self, from: $0) } ?? []
        )
    }

    func file(_ path: String) throws -> FileRow? {
        try queue.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM import_file WHERE path = ?", arguments: [path]).map(Self.fileRow)
        }
    }

    func files() throws -> [FileRow] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM import_file ORDER BY path").map(Self.fileRow)
        }
    }

    /// 开始导入一个文件：记下新的输入哈希与版式，标为未完成。已有的对应关系保留，由导入逐条处理。
    func beginFile(path: String, fingerprint: String, sourceSHA256: String?, layout: MigrationFileLayout, now: Date = Date()) throws {
        let encoded = try JSONEncoder().encode(layout)
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO import_file (path, fingerprint, source_sha256, complete, layout, issues, imported_at)
                    VALUES (?, ?, ?, 0, ?, NULL, ?)
                    ON CONFLICT(path) DO UPDATE SET
                        fingerprint = excluded.fingerprint, source_sha256 = excluded.source_sha256, complete = 0,
                        layout = excluded.layout, issues = NULL, imported_at = excluded.imported_at
                    """,
                arguments: [path, fingerprint, sourceSHA256, encoded, now.timeIntervalSince1970]
            )
        }
    }

    func completeFile(path: String, issues: [StoredIssue]) throws {
        let encoded = try JSONEncoder().encode(issues)
        try queue.write { db in
            try db.execute(sql: "UPDATE import_file SET complete = 1, issues = ? WHERE path = ?", arguments: [encoded, path])
        }
    }

    /// 去掉一个文件的记录，连同它的对应关系。
    func removeFile(path: String) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM import_file WHERE path = ?", arguments: [path])
        }
    }

    // MARK: - 对应关系

    private static func record(_ row: Row) -> Record? {
        guard let kind = RecordKind(rawValue: row["kind"]) else { return nil }
        return Record(
            path: row["path"], key: row["key"], kind: kind, targetID: row["target_id"], adopted: row["adopted"], detail: row["detail"]
        )
    }

    func records(path: String) throws -> [Record] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM import_record WHERE path = ? ORDER BY key", arguments: [path]).compactMap(Self.record)
        }
    }

    /// 某一行是由哪些文件里的条目导入的（正常只有一个）。
    func records(kind: RecordKind, targetID: String) throws -> [Record] {
        try queue.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM import_record WHERE kind = ? AND target_id = ? ORDER BY path, key",
                arguments: [kind.rawValue, targetID]
            ).compactMap(Self.record)
        }
    }

    /// 全部旧片段的 provider（活动记录表里没有这个字段），按活动的标识。
    func activityDetails() throws -> [String: String] {
        try queue.read { db in
            var details: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT target_id, detail FROM import_record WHERE kind = 'activity' AND detail IS NOT NULL") {
                details[row["target_id"]] = row["detail"]
            }
            return details
        }
    }

    func put(_ record: Record) throws {
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO import_record (path, key, kind, target_id, adopted, detail) VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(path, key) DO UPDATE SET
                        kind = excluded.kind, target_id = excluded.target_id, adopted = excluded.adopted, detail = excluded.detail
                    """,
                arguments: [record.path, record.key, record.kind.rawValue, record.targetID, record.adopted, record.detail]
            )
        }
    }

    func removeRecord(path: String, key: String) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM import_record WHERE path = ? AND key = ?", arguments: [path, key])
        }
    }

    // MARK: - 导出的哈希

    func exportHash(root: String, path: String) throws -> String? {
        try queue.read { db in
            try String.fetchOne(db, sql: "SELECT sha256 FROM export_file WHERE root = ? AND path = ?", arguments: [root, path])
        }
    }

    func exportedPaths(root: String) throws -> [String] {
        try queue.read { db in
            try String.fetchAll(db, sql: "SELECT path FROM export_file WHERE root = ? ORDER BY path", arguments: [root])
        }
    }

    func setExportHash(root: String, path: String, sha256: String, now: Date = Date()) throws {
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO export_file (root, path, sha256, exported_at) VALUES (?, ?, ?, ?)
                    ON CONFLICT(root, path) DO UPDATE SET sha256 = excluded.sha256, exported_at = excluded.exported_at
                    """,
                arguments: [root, path, sha256, now.timeIntervalSince1970]
            )
        }
    }
}

// MARK: - 文件版式

/// 一个文件由哪些段依次组成。导出按它逐段写出：骨架原样写回，笔记从数据库取正文，系统区块按数据库的内容重新渲染。
struct MigrationFileLayout: Codable, Sendable, Equatable {
    enum Part: Codable, Sendable, Equatable {
        /// 系统骨架的字节：系统生成的标题、区块所在小节的标题与空行。
        case scaffold(Data)
        /// 一段用户内容，对应一条笔记（`import_record.key`）。
        case note(key: String)
        /// 没能存进数据库的一段（不是合法 UTF-8）。导出时这里是空的，往返校验会报告。
        case missing
        case memory(MemoryBlock)
        /// 日终摘要：正文是一条笔记；区块为空时没有笔记。
        case digest(noteKey: String?, endsWithNewline: Bool)
        case timeline(TimelineBlock)
    }

    /// 系统区块里的用户内容放在哪一行之后。
    enum Anchor: Codable, Sendable, Equatable {
        /// 区块开头。
        case start
        /// 某个小节标题之后（小节的原名）。
        case section(String)
        /// 某个小节的最后一条之后（小节的原名；nil 是不属于任何小节的那些条目）。原文里没有条目的小节标题放在这里：
        /// 它如果跟在某一条后面，之后排进这个小节的新条目就会被它"收"到自己名下。
        case sectionEnd(String?)
        /// 某条记忆之后（`import_record.key`）。
        case item(String)
        /// 某个活动之后（活动的标识）。
        case activity(String)
    }

    struct Foreign: Codable, Sendable, Equatable {
        var noteKey: String
        var anchor: Anchor
    }

    struct Section: Codable, Sendable, Equatable {
        var name: String
        /// 小节标题后的元数据（Work 项目的 `project` / `aka`）。`memory` 表里没有地方放。
        var meta: [String: String]
    }

    struct MemoryBlock: Codable, Sendable, Equatable {
        /// 有效记忆的小节，按在文件里出现的先后。
        var sections: [Section] = []
        var foreign: [Foreign] = []
        var endsWithNewline = true
    }

    struct TimelineBlock: Codable, Sendable, Equatable {
        var foreign: [Foreign] = []
        var endsWithNewline = true
    }

    var parts: [Part] = []
}
