import AmaiCore
import AmaiMemoryMigration
import AmaiStore
import Foundation

/// `amai-store export`：把一个主数据库的记忆、活动与笔记导出为 Markdown（或 JSON），供 Host（Go）的导出实现做逐字节对照
///（docs/host-client-architecture.md §7）。
///
/// - **只读**：先把 `--store` 目录复制到临时目录，在副本上导出（导出会在迁移台账里记下哈希），原目录不改动；
/// - `--to` 必须是不存在或空的目录；
/// - 只输出数量，不打印任何记忆内容。
enum ExportCommand {
    static func run(
        store: String?, to: String?, language: String?, json: Bool, timeZone: String?, now: String?
    ) async throws {
        let usage = "用法：amai-store export --store <目录> --to <新的空目录> [--language zh-Hans|en|ja] [--json] [--time-zone <标识>] [--now <Unix 秒>]"
        guard let store, let to else { fail(usage) }
        let manager = FileManager.default
        let source = URL(fileURLWithPath: (store as NSString).expandingTildeInPath, isDirectory: true)
        let target = URL(fileURLWithPath: (to as NSString).expandingTildeInPath, isDirectory: true)
        guard manager.fileExists(atPath: source.appendingPathComponent(AmaiDatabase.databaseFileName).path) else {
            fail("没有找到主数据库：\(source.path)")
        }
        if manager.fileExists(atPath: target.path) {
            guard try manager.contentsOfDirectory(atPath: target.path).isEmpty else { fail("--to 必须是不存在或空的目录：\(target.path)") }
        }
        var zone = TimeZone.current
        if let timeZone {
            guard let named = TimeZone(identifier: timeZone) else { fail("不认识的时区：\(timeZone)") }
            zone = named
        }
        var moment = Date()
        if let now {
            guard let seconds = Double(now) else { fail(usage) }
            moment = Date(timeIntervalSince1970: seconds)
        }
        var memoryLanguage = MemoryLanguage.default
        if let language {
            guard let known = MemoryLanguage(rawValue: language) else { fail("不认识的记忆语言：\(language)") }
            memoryLanguage = known
        }

        let scratch = manager.temporaryDirectory.appendingPathComponent("amai-store-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: scratch) }
        try manager.copyItem(at: source, to: scratch)
        let database = try AmaiDatabase(directory: scratch)
        if json {
            let report = try await MemoryJSONExporter(database: database).write(to: target, now: moment, timeZone: zone)
            print("JSON 导出：\(report.file.lastPathComponent)（记忆 \(report.memories)、活动 \(report.activities)、笔记 \(report.notes)、\(report.bytes) 字节）")
        } else {
            let ledger = MemoryMigrationLedger(database: database)
            let report = try await MemoryExporter(
                database: database, root: target, language: memoryLanguage, ledger: ledger, timeZone: zone
            ).run(now: moment)
            print("Markdown 导出：写入 \(report.written.count) 个文件，冲突 \(report.conflicts.count)，未加区块 \(report.suppressedBlocks.count)（记忆 \(report.memories)、活动 \(report.activities)、笔记 \(report.notes)）")
        }
    }
}
