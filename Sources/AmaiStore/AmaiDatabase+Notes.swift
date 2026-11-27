import AmaiCore
import Foundation
import GRDB

extension AmaiDatabase {
    // 笔记是用户手写的自由内容（旧 Markdown 记忆里系统区块之外的全部内容、daily 里写在时间线之外的内容）。
    // 只有用户本人与导入可以写；正文逐字节保存，存储层不做任何规范化、裁剪或换行转换。
    // 笔记不是派生数据：没有来源关联，等级不继承、不传播。没有等级的笔记 Amai 自己的引擎读得到，下游 Agent 读不到。

    /// 新建一条笔记，排在所在范围的末尾。返回稳定标识。
    /// `privacy` 为 nil 时笔记没有等级，下游 Agent 读不到；导入时按规则给初值，用户新建时可以直接给出自己选的等级。
    /// L4（不发给云端模型）只有用户本人能给。
    public func createNote(
        scope: NoteScope, body: String, privacy: PrivacyVerdict? = nil, by author: NoteAuthor, now: Date = Date()
    ) async throws -> String {
        try Self.validate(scope)
        if NoteAuthor.isDigestOrigin(author.rawValue) {
            guard case .day = scope else { throw StoreError.invalidWrite("a day digest belongs to a day, not to a memory category") }
        }
        if privacy?.basis == .user, author != .user {
            throw StoreError.invalidWrite("only the user can set a privacy level with basis 'user'")
        }
        if privacy?.level == .cloudProhibited, author != .user, privacy?.basis.isCloudCheck != true {
            throw StoreError.invalidWrite("L4 comes only from the local cloud-prohibition check or from the user")
        }
        let timestamp = now.timeIntervalSince1970
        return try await writer.write { db in
            let id = try Self.newIdentifier(prefix: "n-", table: "note", in: db)
            let position = try Int.fetchOne(
                db, sql: "SELECT COALESCE(MAX(position), -1) + 1 FROM note WHERE scope = ?", arguments: [scope.storageValue]
            ) ?? 0
            try db.execute(
                sql: """
                    INSERT INTO note (id, scope, body, position, origin, privacy_level, privacy_basis, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    id, scope.storageValue, Data(body.utf8), position, author.rawValue,
                    privacy?.level?.rawValue, privacy?.basis.storageValue, timestamp, timestamp,
                ]
            )
            return id
        }
    }

    /// 替换一条笔记的正文。笔记不留历史版本：旧的正文被覆盖。
    public func updateNote(id: String, body: String, by author: NoteAuthor, now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE note SET body = ?, updated_at = ? WHERE id = ?",
                arguments: [Data(body.utf8), now.timeIntervalSince1970, id]
            )
            guard db.changesCount > 0 else { throw StoreError.notFound(kind: "note", id: id) }
        }
    }

    /// 删除一条笔记。不存在时返回 false。
    @discardableResult
    public func deleteNote(id: String, by author: NoteAuthor) async throws -> Bool {
        let deleted = try await writer.write { db in
            try db.execute(sql: "DELETE FROM note WHERE id = ?", arguments: [id])
            return db.changesCount > 0
        }
        if deleted { try await scrubDerivedContent() }
        return deleted
    }

    /// 一个范围里的笔记，按顺序。访问范围与所在位置相同：分区的笔记按该分区的授权，某一天的笔记按活动记录的授权。
    /// 下游 Agent 没有对应授权（或云端引擎没有引擎授权）时抛 `StoreError.accessDenied`；
    /// 没有等级的笔记对下游 Agent 不可见；L4 只有用户本人可见。
    public func notes(scope: NoteScope, as principal: AccessPrincipal) async throws -> [NoteRecord] {
        try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: scope.accessScope, in: db)
            let level = visibility.condition("privacy_level")
            return try Row.fetchAll(
                db, sql: "SELECT * FROM note WHERE scope = ? AND \(level.sql) ORDER BY position, id",
                arguments: [scope.storageValue] + level.arguments
            ).compactMap { row in
                guard let scope = NoteScope(storageValue: row["scope"]) else { return nil }
                return NoteRecord(
                    id: row["id"], scope: scope, body: String(decoding: row["body"] as Data, as: UTF8.self),
                    position: row["position"], origin: row["origin"],
                    privacyLevel: (row["privacy_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)),
                    privacyBasis: (row["privacy_basis"] as String?).flatMap(PrivacyBasis.init(storageValue:)),
                    createdAt: Date(timeIntervalSince1970: row["created_at"]),
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"])
                )
            }
        }
    }

    private static func validate(_ scope: NoteScope) throws {
        switch scope {
        case .category(let name):
            guard memoryCategories.contains(name) else { throw StoreError.invalidWrite("unknown memory category") }
        case .day(let day):
            guard isDay(day) else { throw StoreError.invalidWrite("note day is not yyyy-MM-dd") }
        }
    }
}
