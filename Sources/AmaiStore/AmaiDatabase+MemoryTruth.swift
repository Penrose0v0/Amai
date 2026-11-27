import Foundation
import GRDB

/// 记忆的"真相"在哪里（ADR-0014、refactor-plan §9 第 5 步）：切换之前是 Markdown，切换之后是这个数据库。
///
/// 标记存在数据库自己里（`cursor` 表的一行，位置是切换的时刻），而不是配置文件：数据库被换掉、恢复备份时，
/// 标记跟着数据走，不会出现"配置说数据库是真相、而这个数据库里没有导入过记忆"的情况。
extension AmaiDatabase {
    public static let memoryTruthCursor = "memory.truth.database"

    /// 切换的时刻；nil 表示还没有切换（Markdown 是真相）。同步读取：App 启动时据此决定启动哪条整理管线。
    public func memoryTruthSwitchedAt() throws -> Date? {
        try writer.read { db in
            try Double.fetchOne(db, sql: "SELECT position FROM cursor WHERE name = ?", arguments: [Self.memoryTruthCursor])
                .map(Date.init(timeIntervalSince1970:))
        }
    }

    /// 记下"数据库成为真相"。只由切换流程调用（`amai-store memory-switch execute`），用户确认之后。
    public func markMemoryTruthDatabase(at date: Date = Date()) async throws {
        try await setCursor(Self.memoryTruthCursor, to: date)
    }

    /// 回滚：Markdown 重新成为真相。返回之前是否处于切换后的状态。
    @discardableResult
    public func clearMemoryTruthDatabase() async throws -> Bool {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM cursor WHERE name = ?", arguments: [Self.memoryTruthCursor])
            return db.changesCount > 0
        }
    }

    /// 把整个数据库复制成一个独立的文件（SQLite `VACUUM INTO`：一致的快照，应用运行时也可以做）。切换前的备份用。
    public func backup(to file: URL) async throws {
        guard !FileManager.default.fileExists(atPath: file.path) else { throw StoreError.invalidWrite("backup target exists") }
        try await writer.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM INTO ?", arguments: [file.path])
        }
    }
}
