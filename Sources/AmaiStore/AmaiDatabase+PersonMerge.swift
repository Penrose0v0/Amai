import AmaiCore
import Foundation
import GRDB

/// 人物档案的合并（ADR-0016）。
///
/// - **只有用户能合并**。Agent 只能提出建议（`proposePersonMerge`），由用户在界面上确认或否决。
/// - **合并可以撤销**：被并入的档案连同它名下的关联与来源原样留着，只是状态变成 `merged`；
///   撤销把状态改回来，两份档案各自回到合并前的样子。合并之后新建立的关联留在保留的那份上。
/// - **否决与撤销会被记住**：之后不能再对这两份档案提出合并建议。
extension AmaiDatabase {
    /// 撤销时要还原的东西。
    struct PersonMergeSnapshot: Codable {
        /// 合并之前就已经并入"被并入的那份"的旧档案：合并时改为直接指向保留的那份，撤销时指回去。
        var reparented: [String] = []
    }

    // MARK: - 建议

    /// 提出把 `merging` 并入 `keeping`。不改动任何档案。同一对档案已有待确认的建议时返回它。
    ///
    /// 用户否决过这一对、或撤销过这一对的合并时拒绝（`StoreError.userProtected`）：用户已经判断他们是不同的人。
    public func proposePersonMerge(
        keeping: String, merging: String, reason: String?, by author: WriteAuthor, now: Date = Date()
    ) async throws -> PersonMergeRecord {
        try Self.validateMemoryAuthor(author)
        let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.rejectNUL(reason, field: "reason")
        return try await writer.write { db in
            let kept: String = try Self.writablePerson(keeping, in: db)["id"]
            let merged: String = try Self.writablePerson(merging, in: db)["id"]
            guard kept != merged else { throw StoreError.invalidWrite("a person cannot be merged into itself") }
            let pair: StatementArguments = [kept, merged, merged, kept]
            let between = "((kept_id = ? AND merged_id = ?) OR (kept_id = ? AND merged_id = ?))"
            if try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM person_merge WHERE \(between) AND status IN ('rejected', 'undone'))", arguments: pair
            ) == true {
                throw StoreError.userProtected(
                    id: kept, reason: "the user decided that persons \(kept) and \(merged) are different people; do not propose merging them again"
                )
            }
            if let existing = try Row.fetchOne(
                db, sql: "SELECT * FROM person_merge WHERE \(between) AND status = 'proposed' ORDER BY id LIMIT 1", arguments: pair
            ) {
                return Self.mergeRecord(existing)
            }
            try db.execute(
                sql: """
                    INSERT INTO person_merge (kept_id, merged_id, status, proposed_by, reason, created_at)
                    VALUES (?, ?, 'proposed', ?, ?, ?)
                    """,
                arguments: [kept, merged, author.storageValue, (reason?.isEmpty ?? true) ? nil : reason, now.timeIntervalSince1970]
            )
            return try Self.requiredMerge(db.lastInsertedRowID, in: db)
        }
    }

    /// 用户否决一条待确认的建议：这两份档案是不同的人。
    public func rejectPersonMerge(id: Int64, now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE person_merge SET status = 'rejected', resolved_at = ? WHERE id = ? AND status = 'proposed'",
                arguments: [now.timeIntervalSince1970, id]
            )
            guard db.changesCount > 0 else { throw StoreError.notFound(kind: "person_merge", id: String(id)) }
        }
    }

    // MARK: - 合并与撤销

    /// 把 `merging` 并入 `keeping`。只有用户能做（界面上确认一条建议，或自己选两份档案合并）。
    ///
    /// 保留的那份名称不变；被并入的那份的名称、别名成为它的别名，它没有的属性补上，关联的记忆与来源并在一起显示。
    /// 被并入的那份等级更高时，保留的那份抬到同样的等级。`proposal` 是被确认的那条建议；不给时新记一条。
    @discardableResult
    public func mergePeople(
        keeping: String, merging: String, by author: WriteAuthor, proposal: Int64? = nil, now: Date = Date()
    ) async throws -> PersonMergeRecord {
        guard author.isUser else {
            throw StoreError.invalidWrite("only the user can merge people; propose the merge instead")
        }
        let timestamp = now.timeIntervalSince1970
        return try await writer.write { db in
            let keptRow = try Self.writablePerson(keeping, in: db)
            let mergedRow = try Self.writablePerson(merging, in: db)
            let kept: String = keptRow["id"]
            let merged: String = mergedRow["id"]
            guard kept != merged else { throw StoreError.invalidWrite("a person cannot be merged into itself") }
            var snapshot = PersonMergeSnapshot()
            snapshot.reparented = try String.fetchAll(db, sql: "SELECT id FROM person WHERE merged_into = ? ORDER BY seq", arguments: [merged])
            // 先让旧档案直接指向最终保留的那份，再改被并入的这一份：读取时只需要一层。
            try db.execute(sql: "UPDATE person SET merged_into = ? WHERE merged_into = ?", arguments: [kept, merged])
            try db.execute(
                sql: "UPDATE person SET status = 'merged', merged_into = ?, updated_at = ? WHERE id = ?", arguments: [kept, timestamp, merged]
            )
            try db.execute(sql: "UPDATE person SET updated_at = ? WHERE id = ?", arguments: [timestamp, kept])
            if LevelMix.rank(mergedRow["privacy_level"] as Int?) > LevelMix.rank(keptRow["privacy_level"] as Int?) {
                try db.execute(
                    sql: "UPDATE person SET privacy_level = ?, privacy_basis = COALESCE(privacy_basis, ?) WHERE id = ?",
                    arguments: [mergedRow["privacy_level"] as Int?, mergedRow["privacy_basis"] as String?, kept]
                )
            }
            try Self.reindexPerson(id: kept, in: db)
            let encoded = try Self.encodeJSON(snapshot)
            let recordId: Int64
            if let proposal,
               try Bool.fetchOne(
                   db, sql: "SELECT EXISTS(SELECT 1 FROM person_merge WHERE id = ? AND status = 'proposed')", arguments: [proposal]
               ) == true {
                try db.execute(
                    sql: "UPDATE person_merge SET kept_id = ?, merged_id = ?, status = 'merged', snapshot = ?, resolved_at = ? WHERE id = ?",
                    arguments: [kept, merged, encoded, timestamp, proposal]
                )
                recordId = proposal
            } else {
                try db.execute(
                    sql: """
                        INSERT INTO person_merge (kept_id, merged_id, status, proposed_by, snapshot, created_at, resolved_at)
                        VALUES (?, ?, 'merged', 'user', ?, ?, ?)
                        """,
                    arguments: [kept, merged, encoded, timestamp, timestamp]
                )
                recordId = db.lastInsertedRowID
            }
            // 这一对之间其余待确认的建议已经没有意义。
            try db.execute(
                sql: """
                    DELETE FROM person_merge WHERE status = 'proposed' AND id != ?
                      AND ((kept_id = ? AND merged_id = ?) OR (kept_id = ? AND merged_id = ?))
                    """,
                arguments: [recordId, kept, merged, merged, kept]
            )
            return try Self.requiredMerge(recordId, in: db)
        }
    }

    /// 撤销一次合并：被并入的那份恢复成独立的档案，连同它原有的名称、别名、属性、关联与来源。
    /// 合并之后新建立的关联与对保留那份的修改留在保留的那份上。只有用户能做。
    public func undoPersonMerge(id: Int64, now: Date = Date()) async throws {
        let timestamp = now.timeIntervalSince1970
        try await writer.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM person_merge WHERE id = ?", arguments: [id]),
                  (row["status"] as String) == PersonMergeStatus.merged.rawValue
            else { throw StoreError.notFound(kind: "person_merge", id: String(id)) }
            let merged: String = row["merged_id"]
            guard let person = try Row.fetchOne(db, sql: "SELECT merged_into FROM person WHERE id = ?", arguments: [merged]),
                  let destination = person["merged_into"] as String?
            else { throw StoreError.invalidWrite("person \(merged) is no longer merged") }
            let snapshot = Self.decodeJSON(PersonMergeSnapshot.self, from: row["snapshot"], default: PersonMergeSnapshot())
            try db.execute(
                sql: "UPDATE person SET status = 'active', merged_into = NULL, updated_at = ? WHERE id = ?", arguments: [timestamp, merged]
            )
            // 合并之前就属于它的旧档案跟着回去（仍然处于被并入状态的那些）。
            for old in snapshot.reparented {
                try db.execute(
                    sql: "UPDATE person SET merged_into = ? WHERE id = ? AND status = 'merged' AND merged_into = ?",
                    arguments: [merged, old, destination]
                )
            }
            try db.execute(sql: "UPDATE person SET updated_at = ? WHERE id = ?", arguments: [timestamp, destination])
            try db.execute(sql: "UPDATE person_merge SET status = 'undone', resolved_at = ? WHERE id = ?", arguments: [timestamp, id])
            try Self.reindexPerson(id: destination, in: db)
            try Self.reindexPerson(id: merged, in: db)
        }
    }

    // MARK: - 读取

    /// 合并建议与合并记录，新的在前。里面有 Agent 写的理由，只有用户本人可读。
    /// - Parameter person: 只看涉及这份档案的；nil 表示全部。
    public func personMerges(
        statuses: Set<PersonMergeStatus> = [.proposed], involving person: String? = nil, as principal: AccessPrincipal
    ) async throws -> [PersonMergeRecord] {
        try Self.requireOwner(principal, scope: "person_merge")
        guard !statuses.isEmpty else { return [] }
        return try await writer.read { db in
            var conditions = ["status IN (\(Self.placeholders(statuses.count)))"]
            var arguments = StatementArguments(statuses.map(\.rawValue).sorted())
            if let person {
                let id = Self.canonicalActivityId(person) ?? person
                conditions.append("(kept_id = ? OR merged_id = ?)")
                arguments += [id, id]
            }
            return try Row.fetchAll(
                db, sql: "SELECT * FROM person_merge WHERE \(conditions.joined(separator: " AND ")) ORDER BY id DESC", arguments: arguments
            ).map(Self.mergeRecord)
        }
    }

    /// 此前并入这份档案的旧档案，各自合并之前**自己的**名称、别名与属性（`person(id:)` 会把旧标识换成保留的那份，读不到这些）。
    /// 按并入的先后。界面在"合并记录"里用它说出被并入的是谁。只有用户本人可读；档案不存在时为空。
    public func profilesMerged(into id: String, as principal: AccessPrincipal) async throws -> [PersonRecord] {
        try Self.requireOwner(principal, scope: "person_merge")
        return try await writer.read { db in
            guard let kept = try Self.personRow(resolving: id, in: db) else { return [] }
            return try Self.familyRows(of: kept["id"], in: db).dropFirst().map { row in
                let name: String = row["display_name"]
                return PersonRecord(
                    id: row["id"], displayName: name,
                    aliases: PersonName.cleanAliases(Self.decodeJSON([String].self, from: row["aliases"], default: []), displayName: name),
                    attributes: Self.decodeJSON([String: String].self, from: row["attributes"], default: [:]),
                    status: PersonStatus(rawValue: row["status"]) ?? .merged, mergedInto: row["merged_into"], mergedIds: [],
                    origin: row["origin"], userEditedAt: (row["user_edited_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
                    privacyLevel: (row["privacy_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)),
                    privacyBasis: (row["privacy_basis"] as String?).flatMap(PrivacyBasis.init(storageValue:)),
                    createdAt: Date(timeIntervalSince1970: row["created_at"]), updatedAt: Date(timeIntervalSince1970: row["updated_at"])
                )
            }
        }
    }

    /// 这两份档案之间是否有过被用户否决的建议或被撤销的合并（用户认为是不同的人）。不含内容，写入方可以查。
    public func peopleMarkedDistinct(_ a: String, _ b: String) async throws -> Bool {
        let first = Self.canonicalActivityId(a) ?? a
        let second = Self.canonicalActivityId(b) ?? b
        return try await writer.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS(SELECT 1 FROM person_merge WHERE status IN ('rejected', 'undone')
                      AND ((kept_id = ? AND merged_id = ?) OR (kept_id = ? AND merged_id = ?)))
                    """,
                arguments: [first, second, second, first]
            ) ?? false
        }
    }

    // MARK: - 内部

    private static func requiredMerge(_ id: Int64, in db: Database) throws -> PersonMergeRecord {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM person_merge WHERE id = ?", arguments: [id]) else {
            throw StoreError.notFound(kind: "person_merge", id: String(id))
        }
        return mergeRecord(row)
    }

    private static func mergeRecord(_ row: Row) -> PersonMergeRecord {
        PersonMergeRecord(
            id: row["id"], keptId: row["kept_id"], mergedId: row["merged_id"],
            status: PersonMergeStatus(rawValue: row["status"]) ?? .proposed, proposedBy: row["proposed_by"], reason: row["reason"],
            createdAt: Date(timeIntervalSince1970: row["created_at"]),
            resolvedAt: (row["resolved_at"] as Double?).map(Date.init(timeIntervalSince1970:))
        )
    }
}
