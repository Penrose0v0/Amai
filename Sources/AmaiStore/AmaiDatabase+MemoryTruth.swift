import Foundation
import GRDB

/// 记忆的"真相"在哪里（ADR-0014、refactor-plan §9 第 5 步）：切换之前是 Markdown，切换之后是这个数据库。
/// v0.3.0 起全新安装建库时就写下标记；旧版用户经应用内迁移（`AmaiUpgrade`）写下。
///
/// 标记存在数据库自己里（`cursor` 表的一行，位置是切换的时刻），而不是配置文件：数据库被换掉、恢复备份时，
/// 标记跟着数据走，不会出现"配置说数据库是真相、而这个数据库里没有导入过记忆"的情况。
extension AmaiDatabase {
    public static let memoryTruthCursor = "memory.truth.database"

    /// 切换的时刻；nil 表示还没有切换。同步读取：App 启动时据此判定安装状态（`InstallationState`）。
    public func memoryTruthSwitchedAt() throws -> Date? {
        try writer.read { db in
            try Double.fetchOne(db, sql: "SELECT position FROM cursor WHERE name = ?", arguments: [Self.memoryTruthCursor])
                .map(Date.init(timeIntervalSince1970:))
        }
    }

    /// 记下"数据库成为真相"。由迁移流程在校验通过之后调用（应用内升级、`amai-store memory-switch execute`）。
    public func markMemoryTruthDatabase(at date: Date = Date()) async throws {
        try await setCursor(Self.memoryTruthCursor, to: date)
    }

    /// 全新安装：建库之后、启动任何会写记忆目录的流程之前，同步写下标记。已经有标记时不改动它的时刻。
    ///
    /// 必须先于第一次 Markdown 导出：否则导出写下文件后、标记写入前崩溃，下次启动会把这些导出当成待迁移的旧记忆。
    public func markMemoryTruthDatabaseIfUnset(at date: Date = Date()) throws {
        try writer.write { db in
            try db.execute(
                sql: "INSERT INTO cursor (name, position, updated_at) VALUES (?, ?, ?) ON CONFLICT(name) DO NOTHING",
                arguments: [Self.memoryTruthCursor, date.timeIntervalSince1970, date.timeIntervalSince1970]
            )
        }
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

    /// 关闭全部连接。升级迁移在回滚时要替换数据库文件：替换之前不能还有连接开着，
    /// 否则旧连接会继续往已经被换掉的文件（和它的 WAL）里读写。关闭之后这个对象不能再用。
    package func close() throws {
        try writer.close()
    }
}
