import AmaiCore
import Foundation
import GRDB

extension AmaiDatabase {
    // MARK: - 写入

    /// 按标识新建或更新一条活动，连同它的来源关联，在一个事务里完成：关联里有一条不合法时什么都不写。
    ///
    /// - 没有给标识、或给的标识还不存在：新建。导入旧片段时传入原 UUID。
    /// - 已存在：更新时间范围、标题、摘要等，标识不变（`status = open` 的记录由后续运行这样延续）。
    /// - **用户修改保护**：活动由用户创建或修改过时，非用户的写入只能延长时间范围、补充来源关联；
    ///   标题、摘要、分类等保持用户的版本，返回 `.userEditKept` 与原因。
    /// - **墓碑**：非用户的写入，时间范围与用户删除过的时间段有重叠时不写入，返回 `.tombstoned`——
    ///   被删除的信息不能由后续任务或回填重新生成。用户自己的写入不受此限。
    /// - **等级**：见 `DerivedPrivacy`。模型声明的等级只能是 L0–L3；非用户的更新只会让等级升高；用户自己的更新不改变等级。
    public func upsertActivity(
        _ activity: ActivityWrite, links: [LinkWrite] = [], by author: WriteAuthor, now: Date = Date()
    ) async throws -> ActivityWriteOutcome {
        try Self.validate(author)
        try Self.validate(activity.privacy, by: author)
        let id: String
        if let raw = activity.id {
            guard let canonical = Self.canonicalActivityId(raw) else { throw StoreError.invalidWrite("activity id is not a UUID") }
            id = canonical
        } else {
            id = UUID().uuidString
        }
        guard Self.isDay(activity.day) else { throw StoreError.invalidWrite("activity day is not yyyy-MM-dd") }
        guard activity.end >= activity.start else { throw StoreError.invalidWrite("activity ends before it starts") }
        guard !activity.category.isEmpty else { throw StoreError.invalidWrite("activity category is empty") }
        try Self.rejectNUL(activity.title, field: "title")
        try Self.rejectNUL(activity.summary, field: "summary")
        // 检索词与 JSON 在事务外算好，写锁只用来写。
        let apps = try Self.encodeJSON(activity.apps)
        let terms = Self.searchTerms(activity.title, activity.summary)
        let ref = DerivedRef.activity(id)
        let timestamp = now.timeIntervalSince1970

        return try await writer.write { db in
            guard let existing = try Row.fetchOne(db, sql: "SELECT * FROM activity WHERE id = ?", arguments: [id]) else {
                if !author.isUser, try Self.overlapsTombstone(from: activity.start, to: activity.end, in: db) {
                    return .tombstoned
                }
                try db.execute(
                    sql: """
                        INSERT INTO activity (
                            id, day, start_time, end_time, title, summary, category, apps, confidence, origin, status,
                            created_at, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        id, activity.day, activity.start.timeIntervalSince1970, activity.end.timeIntervalSince1970,
                        activity.title, activity.summary, activity.category, apps, activity.confidence,
                        author.storageValue, activity.status.rawValue, timestamp, timestamp,
                    ]
                )
                try db.execute(sql: "INSERT INTO activity_fts (rowid, terms) VALUES (?, ?)", arguments: [db.lastInsertedRowID, terms])
                try Self.insertLinks(links, from: ref, by: author, now: now, in: db)
                try Self.applyInitialPrivacy(activity.privacy, to: ref, in: db)
                return .created(id: id)
            }

            let oldStart: Double = existing["start_time"]
            let oldEnd: Double = existing["end_time"]
            let protected = !author.isUser
                && ((existing["origin"] as String) == WriteAuthor.user.storageValue || (existing["user_edited_at"] as Double?) != nil)
            // 受保护时时间范围只能延长，不能缩短。
            let start = protected ? min(oldStart, activity.start.timeIntervalSince1970) : activity.start.timeIntervalSince1970
            let end = protected ? max(oldEnd, activity.end.timeIntervalSince1970) : activity.end.timeIntervalSince1970
            if !author.isUser, try Self.overlapsTombstone(from: start, to: end, in: db) {
                return .tombstoned
            }
            let rangeChanged = start != oldStart || end != oldEnd
            let sameText = Self.identical(existing["title"], activity.title) && Self.identical(existing["summary"], activity.summary)
                && Self.identical(existing["category"], activity.category)

            if protected {
                if rangeChanged {
                    try db.execute(sql: "UPDATE activity SET start_time = ?, end_time = ? WHERE id = ?", arguments: [start, end, id])
                }
                let added = try Self.insertLinks(links, from: ref, by: author, now: now, in: db)
                // 内容没有变，等级只可能因为新的关键证据而升高。
                if added > 0 { try Self.refreshPrivacy(of: ref, in: db) }
                if rangeChanged || added > 0 {
                    try db.execute(sql: "UPDATE activity SET updated_at = ? WHERE id = ?", arguments: [timestamp, id])
                }
                if sameText { return rangeChanged || added > 0 ? .updated(id: id) : .unchanged(id: id) }
                return .userEditKept(
                    id: id,
                    reason: "activity \(id) was edited by the user: its title, summary and category were kept; only the time range and evidence links can be extended"
                )
            }

            let sameRest = (existing["day"] as String) == activity.day && Self.identical(existing["apps"], apps)
                && (existing["confidence"] as Double?) == activity.confidence
                && (existing["status"] as String) == activity.status.rawValue
            let fieldsChanged = rangeChanged || !sameText || !sameRest
            if fieldsChanged {
                try db.execute(
                    sql: """
                        UPDATE activity SET day = ?, start_time = ?, end_time = ?, title = ?, summary = ?, category = ?,
                            apps = ?, confidence = ?, status = ? WHERE id = ?
                        """,
                    arguments: [
                        activity.day, start, end, activity.title, activity.summary, activity.category,
                        apps, activity.confidence, activity.status.rawValue, id,
                    ]
                )
            }
            if !sameText {
                let seq: Int64 = existing["seq"]
                try db.execute(sql: "DELETE FROM activity_fts WHERE rowid = ?", arguments: [seq])
                try db.execute(sql: "INSERT INTO activity_fts (rowid, terms) VALUES (?, ?)", arguments: [seq, terms])
            }
            let added = try Self.insertLinks(links, from: ref, by: author, now: now, in: db)
            var levelChanged = false
            if author.isUser {
                if fieldsChanged {
                    try db.execute(sql: "UPDATE activity SET user_edited_at = ? WHERE id = ?", arguments: [timestamp, id])
                }
                if added > 0 { try Self.refreshPrivacy(of: ref, in: db) }
            } else {
                levelChanged = try Self.applyRewritePrivacy(activity.privacy, to: ref, in: db)
                if levelChanged { try Self.propagatePrivacy(from: [.activity(id)], in: db) }
            }
            guard fieldsChanged || added > 0 || levelChanged else { return .unchanged(id: id) }
            try db.execute(sql: "UPDATE activity SET updated_at = ? WHERE id = ?", arguments: [timestamp, id])
            return .updated(id: id)
        }
    }

    /// 删除一条活动：行、全文索引与它发出的关联；指向它的关联（来自记忆）置为 `source_deleted`。
    /// 引用它的记忆保留，等级保持不变。受用户修改保护的活动不能由非用户删除。不存在时返回 false。
    @discardableResult
    public func deleteActivity(id: String, by author: WriteAuthor) async throws -> Bool {
        try Self.validate(author)
        guard let id = Self.canonicalActivityId(id) else { return false }
        let deleted = try await writer.write { db -> Bool in
            guard let row = try Row.fetchOne(db, sql: "SELECT origin, user_edited_at FROM activity WHERE id = ?", arguments: [id]) else {
                return false
            }
            if !author.isUser {
                if (row["origin"] as String) == WriteAuthor.user.storageValue {
                    throw StoreError.userProtected(id: id, reason: "activity \(id) was created by the user and cannot be deleted")
                }
                if (row["user_edited_at"] as Double?) != nil {
                    throw StoreError.userProtected(id: id, reason: "activity \(id) was edited by the user and cannot be deleted")
                }
            }
            var loss = SourceLoss(state: .sourceDeleted)
            try Self.deleteActivityRow(id: id, loss: &loss, in: db)
            return true
        }
        if deleted { try await scrubDerivedContent() }
        return deleted
    }

    // MARK: - 读取

    /// 读取一条活动。不存在、或访问主体看不到它时返回 nil（两种情况对调用方不可区分）；
    /// 下游 Agent 没有活动记录的授权、云端引擎没有引擎授权时抛 `StoreError.accessDenied`。
    public func activity(id: String, as principal: AccessPrincipal) async throws -> ActivityRecord? {
        try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: .activity, in: db)
            guard let id = Self.canonicalActivityId(id) else { return nil }
            let level = visibility.condition("privacy_level")
            return try Row.fetchOne(
                db, sql: "SELECT * FROM activity WHERE id = ? AND \(level.sql)", arguments: [id] + level.arguments
            ).map(Self.activityRecord)
        }
    }

    /// 按时间范围、日期、分类、关键词的任意组合检索活动。结果从新到旧。
    /// 只返回访问主体有权看到的活动：Amai 自己的引擎读得到 L4 之外的全部（包括未分类的）；
    /// 下游 Agent 只读得到已分类、不超过授权上限的；L4 只有用户本人可见。
    public func searchActivities(_ query: ActivityQuery, as principal: AccessPrincipal) async throws -> [ActivityRecord] {
        guard query.limit > 0 else { return [] }
        var expression: String?
        if let keywords = query.keywords?.trimmingCharacters(in: .whitespacesAndNewlines), !keywords.isEmpty {
            // 关键词全是停用词或符号：没有可检索的词，返回空，而不是退化成不带关键词的查询。
            guard let built = Self.fullTextExpression(for: keywords, match: query.match) else {
                return try await writer.read { db in
                    _ = try Self.visibility(for: principal, scope: .activity, in: db)
                    return []
                }
            }
            expression = built
        }
        return try await writer.read { [expression] db in
            let visibility = try Self.visibility(for: principal, scope: .activity, in: db)
            let level = visibility.condition("a.privacy_level")
            var conditions = [level.sql]
            var arguments = level.arguments
            if let from = query.from {
                conditions.append("a.end_time >= ?")
                arguments += [from.timeIntervalSince1970]
            }
            if let to = query.to {
                conditions.append("a.start_time <= ?")
                arguments += [to.timeIntervalSince1970]
            }
            if let day = query.day {
                conditions.append("a.day = ?")
                arguments += [day]
            }
            if !query.categories.isEmpty {
                conditions.append("a.category IN (\(query.categories.map { _ in "?" }.joined(separator: ", ")))")
                arguments += StatementArguments(query.categories)
            }
            if let expression {
                conditions.append("a.seq IN (SELECT rowid FROM activity_fts WHERE activity_fts MATCH ?)")
                arguments += [expression]
            }
            arguments += [query.limit, max(0, query.offset)]
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT a.* FROM activity a WHERE \(conditions.joined(separator: " AND "))
                    ORDER BY a.start_time DESC, a.seq DESC LIMIT ? OFFSET ?
                    """,
                arguments: arguments
            ).map(Self.activityRecord)
        }
    }

    // MARK: - 内部

    /// 活动的标识是 UUID；大小写不同的写法归到同一个标识上。不是 UUID 时返回 nil。
    static func canonicalActivityId(_ raw: String) -> String? {
        UUID(uuidString: raw)?.uuidString
    }

    /// 写进全文索引的检索词：各段文字分别分词（汉字的两字一组不会跨过段与段的边界），再接在一起。
    static func searchTerms(_ texts: String?...) -> String {
        texts.compactMap { $0 }.flatMap(SearchTerms.indexTerms).joined(separator: " ")
    }

    static func overlapsTombstone(from start: Date, to end: Date, in db: Database) throws -> Bool {
        try overlapsTombstone(from: start.timeIntervalSince1970, to: end.timeIntervalSince1970, in: db)
    }

    static func overlapsTombstone(from start: Double, to end: Double, in db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS(SELECT 1 FROM tombstone WHERE start_time <= ? AND end_time >= ?)", arguments: [end, start]
        ) ?? false
    }

    static func activityRecord(_ row: Row) -> ActivityRecord {
        ActivityRecord(
            id: row["id"],
            day: row["day"],
            start: Date(timeIntervalSince1970: row["start_time"]),
            end: Date(timeIntervalSince1970: row["end_time"]),
            title: row["title"],
            summary: row["summary"],
            category: row["category"],
            apps: decodeJSON([String].self, from: row["apps"], default: []),
            confidence: row["confidence"],
            origin: row["origin"],
            status: ActivityStatus(rawValue: row["status"]) ?? .closed,
            userEditedAt: (row["user_edited_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
            privacyLevel: (row["privacy_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)),
            privacyBasis: (row["privacy_basis"] as String?).flatMap(PrivacyBasis.init(storageValue:)),
            createdAt: Date(timeIntervalSince1970: row["created_at"]),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }
}
