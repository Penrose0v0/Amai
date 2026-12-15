import AmaiCore
import Foundation
import GRDB

/// 一次删除或过期里，哪些派生数据失去了来源（方案 §4.7）。
///
/// 感知数据、内容块或活动被删除之前，先经过这里：指向它们的有效关联改成失效状态，
/// 并把失去的关键证据的等级并进起点的下限——派生数据的等级保持失效前的值，不因来源消失而降低。
/// 没有等级的证据本来就不参与派生数据的等级，失去它不改变任何东西。
struct SourceLoss {
    /// 用户主动删除是 `sourceDeleted`，保留期限到期是 `sourceExpired`。
    let state: LinkState
    /// 有关联被改了状态的活动与记忆。
    private(set) var affected = Set<DerivedRef>()
    /// 被改了状态的关联数。
    private(set) var links = 0
    /// 有来源证据被改了状态的人物档案。
    private(set) var affectedPeople = Set<String>()

    init(state: LinkState) {
        self.state = state
    }

    /// 必须在删除这批终点**之前**调用（之后就算不出它们的等级了）。`condition` 是对 `link` 的列写的条件。
    mutating func invalidateLinks(
        toKind kind: String, where condition: String, arguments: StatementArguments, in db: Database
    ) throws {
        // 人物档案的来源证据（`person_source` 的列名与 `link` 相同，条件原样可用）。
        // 失去的来源的等级并进档案的下限：档案的等级保持失效前的值，不因来源消失而降低。
        let lostSources = try Row.fetchAll(
            db, sql: "SELECT person_id, to_id FROM person_source WHERE to_kind = ? AND state = 'valid' AND \(condition)",
            arguments: [kind] + arguments
        )
        let people = Set(lostSources.map { $0["person_id"] as String })
        if !people.isEmpty {
            for source in lostSources {
                if let lost = try AmaiDatabase.targetMix(kind: kind, id: source["to_id"], in: db) {
                    try AmaiDatabase.foldIntoPersonFloor(lost, personId: source["person_id"], in: db)
                }
            }
            affectedPeople.formUnion(people)
            try db.execute(
                sql: "UPDATE person_source SET state = ? WHERE to_kind = ? AND state = 'valid' AND \(condition)",
                arguments: [state.rawValue, kind] + arguments
            )
        }
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT from_kind, from_id, to_id, role FROM link WHERE to_kind = ? AND state = 'valid' AND \(condition)",
            arguments: [kind] + arguments
        )
        guard !rows.isEmpty else { return }
        var levels: [String: LevelMix] = [:]
        for row in rows {
            let id: String = row["from_id"]
            let source: DerivedRef = (row["from_kind"] as String) == "activity" ? .activity(id) : .memory(id)
            affected.insert(source)
            guard (row["role"] as String) == LinkRole.key.rawValue else { continue }
            let targetId: String = row["to_id"]
            let lost: LevelMix
            if let known = levels[targetId] {
                lost = known
            } else {
                // 找不到终点（不应出现）时没有可并入的等级。
                lost = try AmaiDatabase.targetMix(kind: kind, id: targetId, in: db) ?? LevelMix()
                levels[targetId] = lost
            }
            try AmaiDatabase.foldIntoFloor(lost, of: source, in: db)
        }
        try db.execute(
            sql: "UPDATE link SET state = ? WHERE to_kind = ? AND state = 'valid' AND \(condition)",
            arguments: [state.rawValue, kind] + arguments
        )
        links += db.changesCount
    }
}

extension AmaiDatabase {
    // MARK: - 删除派生数据的行

    /// 删除一条活动：指向它的关联（来自记忆）改成失效状态并记入 `loss`，它发出的关联、全文索引与行一并删除。
    static func deleteActivityRow(id: String, loss: inout SourceLoss, in db: Database) throws {
        try loss.invalidateLinks(toKind: "activity", where: "to_id = ?", arguments: [id], in: db)
        try db.execute(sql: "DELETE FROM link WHERE from_kind = 'activity' AND from_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM activity_fts WHERE rowid = (SELECT seq FROM activity WHERE id = ?)", arguments: [id])
        try db.execute(sql: "DELETE FROM activity WHERE id = ?", arguments: [id])
    }

    /// 删除一条记忆，连同此前合并进它的行（它们保存的是并入它之前的文字）、各自的历史版本、全文索引与发出的关联。
    /// 返回以这些记忆为依据的人物档案（它们因此失去了一个来源）。
    @discardableResult
    static func deleteMemoryRows(id: String, in db: Database) throws -> Set<String> {
        let family = try Row.fetchAll(
            db,
            sql: """
                WITH RECURSIVE family(id) AS (
                    SELECT ? UNION SELECT m.id FROM memory m JOIN family f ON m.merged_into = f.id
                )
                SELECT m.id, m.seq FROM memory m JOIN family f ON f.id = m.id
                """,
            arguments: [id]
        )
        guard !family.isEmpty else { return [] }
        for row in family {
            try db.execute(sql: "DELETE FROM link WHERE from_kind = 'memory' AND from_id = ?", arguments: [row["id"] as String])
            try db.execute(sql: "DELETE FROM memory_fts WHERE rowid = ?", arguments: [row["seq"] as Int64])
        }
        // 一条语句删掉整组：merged_into 的外键在语句结束时检查。历史版本随行级联删除。
        let ids = family.map { $0["id"] as String }
        // 以这些记忆为依据的人物档案：等级并进下限、来源标成已删除（与人物的关联随行级联删除）。
        let people = try invalidatePersonMemorySources(memoryIds: ids, in: db)
        try db.execute(
            sql: "DELETE FROM memory WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ", ")))", arguments: StatementArguments(ids)
        )
        return people
    }

    // MARK: - 用户主动删除之后的清理

    /// 清理依赖被删信息的派生内容：一条活动或记忆至少有一条关键证据、且全部关键证据都已被用户删除（`source_deleted`）时，
    /// 把它也删除。删除活动会让引用它的记忆再失去一条证据，所以迭代到不再有变化。
    ///
    /// 只检查这次删除波及到的派生数据：此前因为别的原因（例如单独删除了一条活动）已经没有有效证据的记忆，不在这里被顺带删除。
    /// 还有任何一条没被用户删除的关键证据的保留；没有任何关键证据的（用户手写的、只有来源日期的旧数据）不动。
    /// 被删除与被保留的条目记入 `preview`。
    static func removeUnsupportedDerivedData(after loss: inout SourceLoss, into preview: inout ErasePreview, in db: Database) throws {
        var deleted = Set<DerivedRef>()
        // 以被删掉的记忆为依据的人物档案：与失去证据的档案一起检查。
        var peopleLosingMemories = Set<String>()
        var changed = true
        while changed {
            changed = false
            // 活动在前：它被删除之后，引用它的记忆才会进入待检查的范围。
            for source in Self.ordered(loss.affected.subtracting(deleted)) {
                let keys = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT COUNT(*) AS total, COALESCE(SUM(state = 'source_deleted'), 0) AS gone
                        FROM link WHERE from_kind = ? AND from_id = ? AND role = 'key'
                        """,
                    arguments: [source.kind, source.id]
                )
                guard let keys, (keys["total"] as Int) > 0, (keys["total"] as Int) == (keys["gone"] as Int) else { continue }
                switch source {
                case .activity(let id):
                    if let item = try Self.previewItem(source, in: db) { preview.deletedActivities.append(item) }
                    try deleteActivityRow(id: id, loss: &loss, in: db)
                case .memory(let id):
                    if let item = try Self.previewItem(source, in: db) { preview.deletedMemories.append(item) }
                    peopleLosingMemories.formUnion(try deleteMemoryRows(id: id, in: db))
                }
                deleted.insert(source)
                changed = true
            }
        }
        for source in Self.ordered(loss.affected.subtracting(deleted)) {
            guard let item = try Self.previewItem(source, in: db) else { continue }
            switch source {
            case .activity: preview.retainedActivities.append(item)
            case .memory: preview.retainedMemories.append(item)
            }
        }
        // 记忆删完之后再看人物：只来自被删内容、名下也不再有记忆的档案一并删除。
        preview.deletedPeople = try removeUnsupportedPeople(loss.affectedPeople.union(peopleLosingMemories), in: db)
    }

    /// 过期不删除派生数据：受影响的都保留，只统计数量。
    static func derivedErasure(afterExpiry loss: SourceLoss) -> DerivedErasure {
        var result = DerivedErasure()
        result.links = loss.links
        for source in loss.affected {
            switch source {
            case .activity: result.retainedActivities += 1
            case .memory: result.retainedMemories += 1
            }
        }
        return result
    }

    static func derivedErasure(_ preview: ErasePreview, links: Int) -> DerivedErasure {
        var result = DerivedErasure()
        result.links = links
        result.deletedActivities = preview.deletedActivities.count
        result.deletedMemories = preview.deletedMemories.count
        result.retainedActivities = preview.retainedActivities.count
        result.retainedMemories = preview.retainedMemories.count
        result.deletedPeople = preview.deletedPeople.count
        return result
    }

    private static func ordered(_ sources: Set<DerivedRef>) -> [DerivedRef] {
        sources.sorted { a, b in
            if a.kind != b.kind { return a.kind == "activity" }
            return a.id < b.id
        }
    }

    static func previewItem(_ source: DerivedRef, in db: Database) throws -> ErasePreview.Item? {
        let column = source.kind == "activity" ? "title" : "text"
        return try String.fetchOne(db, sql: "SELECT \(column) FROM \(source.kind) WHERE id = ?", arguments: [source.id])
            .map { ErasePreview.Item(id: source.id, text: $0) }
    }

    // MARK: - 删除后的清理

    /// 压实两个派生数据的全文索引：删除只是在旧段上打标记，被删的检索词要压实之后才从文件里消失。
    static func optimizeDerivedIndexes(in db: Database) throws {
        try db.execute(sql: "INSERT INTO activity_fts (activity_fts) VALUES ('optimize')")
        try db.execute(sql: "INSERT INTO memory_fts (memory_fts) VALUES ('optimize')")
        try db.execute(sql: "INSERT INTO person_fts (person_fts) VALUES ('optimize')")
    }

    /// 用户删除活动、记忆或笔记之后：压实全文索引并截断 WAL，让被删的内容不再留在文件里（做法同 `scrubDeletedContent`）。
    func scrubDerivedContent() async throws {
        try await writer.write { db in
            try Self.optimizeDerivedIndexes(in: db)
        }
        // 截断 WAL 不能在事务里做。
        try await writer.writeWithoutTransaction { db in
            _ = try? db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    /// 主数据库里现有的全部记忆与活动的标识（不论状态，不含内容）。派生的检索索引据此找出已被删除的记录。
    /// 只有用户本人的清理流程使用。
    public func derivedRecordIds(as principal: AccessPrincipal) async throws -> (memories: Set<String>, activities: Set<String>) {
        try Self.requireOwner(principal, scope: "derived_record_ids")
        return try await writer.read { db in
            (
                Set(try String.fetchAll(db, sql: "SELECT id FROM memory")),
                Set(try String.fetchAll(db, sql: "SELECT id FROM activity"))
            )
        }
    }

    // MARK: - 统计

    /// 派生数据的数量统计。只有数量，不含任何内容。
    public func derivedStatistics() async throws -> DerivedStatistics {
        try await writer.read { db in
            var stats = DerivedStatistics()
            func count(_ sql: String) throws -> Int { try Int.fetchOne(db, sql: sql) ?? 0 }
            stats.activities = try count("SELECT COUNT(*) FROM activity")
            stats.memories = try count("SELECT COUNT(*) FROM memory")
            stats.notes = try count("SELECT COUNT(*) FROM note")
            for row in try Row.fetchAll(db, sql: "SELECT category, COUNT(*) AS n FROM memory WHERE status = 'active' GROUP BY category") {
                stats.activeMemoriesByCategory[row["category"]] = row["n"]
            }
            for row in try Row.fetchAll(db, sql: "SELECT state, COUNT(*) AS n FROM link GROUP BY state") {
                let n: Int = row["n"]
                stats.links += n
                switch LinkState(rawValue: row["state"]) {
                case .valid: stats.validLinks = n
                case .sourceDeleted: stats.sourceDeletedLinks = n
                case .sourceExpired: stats.sourceExpiredLinks = n
                case nil: break
                }
            }
            stats.unclassifiedActivities = try count("SELECT COUNT(*) FROM activity WHERE privacy_level IS NULL")
            stats.unclassifiedMemories = try count("SELECT COUNT(*) FROM memory WHERE status = 'active' AND privacy_level IS NULL")
            stats.people = try count("SELECT COUNT(*) FROM person WHERE status = 'active'")
            stats.personLinks = try count("SELECT COUNT(*) FROM person_memory WHERE state = 'linked'")
            return stats
        }
    }
}
