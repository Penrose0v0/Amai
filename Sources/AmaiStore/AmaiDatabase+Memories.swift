import AmaiCore
import Foundation
import GRDB

extension AmaiDatabase {
    // MARK: - 创建

    /// 创建一条长期记忆，连同它的来源关联，在一个事务里完成。返回稳定标识。
    ///
    /// 同一分区里已经有一条文字完全相同（逐字节）的有效记忆时不新建：返回已有的标识，并把新的来源关联与来源日期并入。
    /// 其余的写入校验（必须有来源、Health / Finance 的本人原话要求、条目上限等）属于上层的 `MemoryWriter`。
    public func createMemory(
        _ memory: MemoryWrite, links: [LinkWrite] = [], by author: WriteAuthor, now: Date = Date()
    ) async throws -> MemoryCreation {
        try Self.validateMemoryAuthor(author)
        try Self.validate(memory.privacy, by: author)
        guard Self.memoryCategories.contains(memory.category) else {
            throw StoreError.invalidWrite("unknown memory category")
        }
        try Self.validateMemoryText(memory.text)
        try Self.validateSection(memory.section)
        let attributes = try Self.encodeJSON(memory.attributes)
        let terms = Self.searchTerms(memory.text, memory.section)
        let timestamp = now.timeIntervalSince1970

        return try await writer.write { db in
            if let existing = try Row.fetchOne(
                db, sql: "SELECT id, source_days FROM memory WHERE category = ? AND status = 'active' AND text = ? ORDER BY seq LIMIT 1",
                arguments: [memory.category, memory.text]
            ) {
                let id: String = existing["id"]
                let oldDays = Self.decodeJSON([String].self, from: existing["source_days"], default: [])
                let days = Self.union(oldDays, memory.sourceDays)
                if days != oldDays {
                    try db.execute(sql: "UPDATE memory SET source_days = ? WHERE id = ?", arguments: [try Self.encodeJSON(days), id])
                }
                // 文字没有变，等级只可能因为新的关键证据而升高。
                if try Self.insertLinks(links, from: .memory(id), by: author, now: now, in: db) > 0 {
                    try Self.refreshPrivacy(of: .memory(id), in: db)
                }
                return MemoryCreation(id: id, alreadyExisted: true)
            }
            let id = try Self.newIdentifier(prefix: "m-", table: "memory", in: db)
            try db.execute(
                sql: """
                    INSERT INTO memory (
                        id, category, section, text, attributes, source_days, position, status, origin, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, ?)
                    """,
                arguments: [
                    id, memory.category, memory.section, memory.text, attributes, try Self.encodeJSON(memory.sourceDays),
                    try Self.nextPosition(category: memory.category, section: memory.section, in: db),
                    author.storageValue, timestamp, timestamp,
                ]
            )
            try db.execute(sql: "INSERT INTO memory_fts (rowid, terms) VALUES (?, ?)", arguments: [db.lastInsertedRowID, terms])
            try Self.insertLinks(links, from: .memory(id), by: author, now: now, in: db)
            try Self.applyInitialPrivacy(memory.privacy, to: .memory(id), in: db)
            return MemoryCreation(id: id, alreadyExisted: false)
        }
    }

    // MARK: - 修改

    /// 修改一条记忆的文字、小节或结构化字段，并可同时补充来源关联。修改前的版本写入 `memory_revision`。
    ///
    /// **用户修改保护**：由用户创建、修改或确认过的记忆，非用户的写入不能改写——抛 `StoreError.userProtected`，
    /// 原因可以原样回给模型。只补充来源关联（不带任何内容修改）不受此限。
    /// 把文字改成与同分区另一条有效记忆完全相同时拒绝（应当合并）。返回内容是否有变化。
    @discardableResult
    public func updateMemory(
        id: String, _ change: MemoryChange, links: [LinkWrite] = [], by author: WriteAuthor, now: Date = Date()
    ) async throws -> Bool {
        try Self.validateMemoryAuthor(author)
        try Self.validate(declared: change.floor)
        if let text = change.text { try Self.validateMemoryText(text) }
        if case .moved(let section) = change.section { try Self.validateSection(section) }
        let newAttributes = try change.attributes.map(Self.encodeJSON)
        let timestamp = now.timeIntervalSince1970

        return try await writer.write { db in
            let row = try Self.writableMemory(id, in: db)
            let oldText: String = row["text"]
            let oldSection: String? = row["section"]
            let oldAttributes: String = row["attributes"]
            let category: String = row["category"]
            let text = change.text ?? oldText
            var section = oldSection
            if case .moved(let to) = change.section { section = to }
            let attributes = newAttributes ?? oldAttributes
            let textChanged = !Self.identical(text, oldText)
            let sectionChanged = !Self.identical(section, oldSection)
            let contentChanged = textChanged || sectionChanged || !Self.identical(attributes, oldAttributes)

            if contentChanged {
                if !author.isUser, let reason = Self.protectionReason(row) {
                    throw StoreError.userProtected(id: id, reason: "memory \(id) \(reason) and cannot be rewritten")
                }
                if textChanged, (row["status"] as String) == MemoryStatus.active.rawValue,
                   let duplicate = try String.fetchOne(
                       db, sql: "SELECT id FROM memory WHERE category = ? AND status = 'active' AND text = ? AND id != ? LIMIT 1",
                       arguments: [category, text, id]
                   ) {
                    throw StoreError.invalidWrite("memory \(duplicate) in the same category already has exactly this text; merge the two instead")
                }
                try Self.insertRevision(of: row, by: author, at: timestamp, in: db)
                let position: Int = sectionChanged
                    ? try Self.nextPosition(category: category, section: section, in: db) : row["position"]
                try db.execute(
                    sql: "UPDATE memory SET text = ?, section = ?, attributes = ?, position = ?, updated_at = ? WHERE id = ?",
                    arguments: [text, section, attributes, position, timestamp, id]
                )
                if author.isUser {
                    try db.execute(sql: "UPDATE memory SET user_edited_at = ? WHERE id = ?", arguments: [timestamp, id])
                }
                if textChanged || sectionChanged {
                    let seq: Int64 = row["seq"]
                    try db.execute(sql: "DELETE FROM memory_fts WHERE rowid = ?", arguments: [seq])
                    try db.execute(
                        sql: "INSERT INTO memory_fts (rowid, terms) VALUES (?, ?)", arguments: [seq, Self.searchTerms(text, section)]
                    )
                }
            }
            let added = try Self.insertLinks(links, from: .memory(id), by: author, now: now, in: db)
            if contentChanged, !author.isUser {
                _ = try Self.applyRewritePrivacy(.inherited(floor: change.floor), to: .memory(id), in: db)
            } else if added > 0 {
                try Self.refreshPrivacy(of: .memory(id), in: db)
            }
            return contentChanged
        }
    }

    /// 撤下一条记忆：`status = retired`，行与历史保留。已经撤下的返回 false。受用户修改保护的不能由非用户撤下。
    @discardableResult
    public func retireMemory(id: String, by author: WriteAuthor, now: Date = Date()) async throws -> Bool {
        try Self.validateMemoryAuthor(author)
        let timestamp = now.timeIntervalSince1970
        return try await writer.write { db in
            let row = try Self.writableMemory(id, in: db)
            guard (row["status"] as String) != MemoryStatus.retired.rawValue else { return false }
            if !author.isUser, let reason = Self.protectionReason(row) {
                throw StoreError.userProtected(id: id, reason: "memory \(id) \(reason) and cannot be retired")
            }
            try Self.insertRevision(of: row, by: author, at: timestamp, in: db)
            try db.execute(sql: "UPDATE memory SET status = 'retired', updated_at = ? WHERE id = ?", arguments: [timestamp, id])
            if author.isUser {
                try db.execute(sql: "UPDATE memory SET user_edited_at = ? WHERE id = ?", arguments: [timestamp, id])
            }
            return true
        }
    }

    /// 删除一条记忆：行、历史版本、全文索引、它发出的关联，以及此前合并进它的那些行（它们是它的旧版本）。
    /// 受用户修改保护的不能由非用户删除。不存在时返回 false。
    @discardableResult
    public func deleteMemory(id: String, by author: WriteAuthor) async throws -> Bool {
        try Self.validateMemoryAuthor(author)
        let deleted = try await writer.write { db -> Bool in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM memory WHERE id = ?", arguments: [id]) else { return false }
            if !author.isUser, let reason = Self.protectionReason(row) {
                throw StoreError.userProtected(id: id, reason: "memory \(id) \(reason) and cannot be deleted")
            }
            try Self.deleteMemoryRows(id: id, in: db)
            return true
        }
        if deleted { try await scrubDerivedContent() }
        return deleted
    }

    /// 用户确认一条记忆（`confirmed_at`）。确认过的记忆受用户修改保护。只有用户本人能确认，所以没有写入者参数。
    public func confirmMemory(id: String, now: Date = Date()) async throws {
        try await writer.write { db in
            _ = try Self.writableMemory(id, in: db)
            try db.execute(sql: "UPDATE memory SET confirmed_at = ? WHERE id = ?", arguments: [now.timeIntervalSince1970, id])
        }
    }

    /// 调整一个小节内的顺序：`orderedIds` 按新的先后排在最前，没有列出的保持原有的相对顺序排在后面。
    /// 顺序不是内容：不留历史版本，也不受用户修改保护。
    public func reorderMemories(category: String, section: String?, orderedIds: [String], by author: WriteAuthor) async throws {
        try Self.validateMemoryAuthor(author)
        guard Set(orderedIds).count == orderedIds.count else { throw StoreError.invalidWrite("duplicate memory id in the new order") }
        try await writer.write { db in
            let current = try String.fetchAll(
                db, sql: "SELECT id FROM memory WHERE category = ? AND section IS ? ORDER BY position, seq", arguments: [category, section]
            )
            if let stranger = orderedIds.first(where: { !current.contains($0) }) {
                throw StoreError.invalidWrite("memory \(stranger) is not in this section")
            }
            let listed = Set(orderedIds)
            for (position, id) in (orderedIds + current.filter { !listed.contains($0) }).enumerated() {
                try db.execute(sql: "UPDATE memory SET position = ? WHERE id = ?", arguments: [position, id])
            }
        }
    }

    // MARK: - 合并

    /// 合并记忆：保留 `keeping`，其余置为 `merged` 并指向它；它们的来源关联（去重）与来源日期并入保留的那条。
    ///
    /// 任何一方受用户修改保护时，非用户发起的合并被拒绝（`StoreError.userProtected`）；用户发起的不受限，
    /// 并且保留的那条从此算作用户修改过。合并不改保留的那条的文字：需要改写时另行调用 `updateMemory`。
    public func mergeMemories(keeping: String, merging: [String], by author: WriteAuthor, now: Date = Date()) async throws {
        try Self.validateMemoryAuthor(author)
        guard !merging.isEmpty, Set(merging).count == merging.count, !merging.contains(keeping) else {
            throw StoreError.invalidWrite("merge needs one memory to keep and a distinct, non-empty list of others")
        }
        let timestamp = now.timeIntervalSince1970
        try await writer.write { db in
            let kept = try Self.writableMemory(keeping, in: db)
            guard (kept["status"] as String) == MemoryStatus.active.rawValue else {
                throw StoreError.invalidWrite("memory \(keeping) is not active and cannot absorb other memories")
            }
            let others = try merging.map { try Self.writableMemory($0, in: db) }
            if !author.isUser {
                for row in [kept] + others {
                    if let reason = Self.protectionReason(row) {
                        let id: String = row["id"]
                        throw StoreError.userProtected(id: id, reason: "memory \(id) \(reason) and cannot be merged")
                    }
                }
            }
            var days = Self.decodeJSON([String].self, from: kept["source_days"], default: [])
            for row in others {
                let id: String = row["id"]
                try Self.insertRevision(of: row, by: author, at: timestamp, in: db)
                // 保留的那条已经有的终点：只在需要时把角色升为关键证据；没有的整行改到它名下（保留写入者与时间）。
                try db.execute(
                    sql: """
                        UPDATE link SET role = 'key'
                        WHERE from_kind = 'memory' AND from_id = :kept AND role != 'key' AND EXISTS (
                            SELECT 1 FROM link o WHERE o.from_kind = 'memory' AND o.from_id = :other
                              AND o.to_kind = link.to_kind AND o.to_id = link.to_id AND o.role = 'key')
                        """,
                    arguments: ["kept": keeping, "other": id]
                )
                try db.execute(
                    sql: """
                        UPDATE link SET from_id = :kept
                        WHERE from_kind = 'memory' AND from_id = :other AND NOT EXISTS (
                            SELECT 1 FROM link k WHERE k.from_kind = 'memory' AND k.from_id = :kept
                              AND k.to_kind = link.to_kind AND k.to_id = link.to_id)
                        """,
                    arguments: ["kept": keeping, "other": id]
                )
                try db.execute(sql: "DELETE FROM link WHERE from_kind = 'memory' AND from_id = ?", arguments: [id])
                // 与人物的关联同样并到保留的那条上；保留的那条已经有同一个人的行（包括用户解除过的）时以它为准。
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO person_memory (person_id, memory_id, state, created_by, created_at)
                        SELECT person_id, :kept, state, created_by, created_at FROM person_memory WHERE memory_id = :other
                        """,
                    arguments: ["kept": keeping, "other": id]
                )
                try db.execute(sql: "DELETE FROM person_memory WHERE memory_id = ?", arguments: [id])
                // 以被并入的那条为依据的人物档案，改为以保留的那条为依据。
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO person_source (person_id, to_kind, to_id, state, created_by, created_at)
                        SELECT person_id, 'memory', :kept, state, created_by, created_at FROM person_source
                        WHERE to_kind = 'memory' AND to_id = :other
                        """,
                    arguments: ["kept": keeping, "other": id]
                )
                try db.execute(sql: "DELETE FROM person_source WHERE to_kind = 'memory' AND to_id = ?", arguments: [id])
                try db.execute(
                    sql: "UPDATE memory SET status = 'merged', merged_into = ?, updated_at = ? WHERE id = ?",
                    arguments: [keeping, timestamp, id]
                )
                // 此前合并进它的行直接指向最终保留的那条：按旧标识查找只需要一步。
                try db.execute(sql: "UPDATE memory SET merged_into = ? WHERE merged_into = ?", arguments: [keeping, id])
                days = Self.union(days, Self.decodeJSON([String].self, from: row["source_days"], default: []))
            }
            try db.execute(
                sql: "UPDATE memory SET source_days = ?, updated_at = ? WHERE id = ?",
                arguments: [try Self.encodeJSON(days), timestamp, keeping]
            )
            if author.isUser {
                try db.execute(sql: "UPDATE memory SET user_edited_at = ? WHERE id = ?", arguments: [timestamp, keeping])
            }
            // 并入的关键证据可能让等级升高。
            try Self.refreshPrivacy(of: .memory(keeping), in: db)
        }
    }

    // MARK: - 读取

    /// 读取一条记忆。传入被合并掉的旧标识时返回保留的那条（返回的 `id` 与传入的不同，即是它的去向）。
    /// 不存在、或访问主体看不到它时返回 nil；下游 Agent 在它所在的分区没有授权、云端引擎没有引擎授权时抛 `StoreError.accessDenied`。
    public func memory(id: String, as principal: AccessPrincipal) async throws -> MemoryRecord? {
        try await writer.read { db in
            guard let row = try Self.memoryRow(resolving: id, in: db) else { return nil }
            let visibility = try Self.visibility(for: principal, scope: .memory(row["category"]), in: db)
            guard visibility.allows(row["privacy_level"]) else { return nil }
            return Self.memoryRecord(row)
        }
    }

    /// 按分区、小节、状态、关键词检索记忆；默认只返回有效（active）的。
    ///
    /// 带关键词时按相关度排序，否则按 `query.order`（默认是分区、小节与小节内的顺序）。下游 Agent 跨多个分区时只得到有授权的分区，
    /// 一个都没有授权时抛 `StoreError.accessDenied`，并且只读得到已分类、不超过上限的记忆。
    /// Amai 自己的引擎读得到 L4 之外的全部（包括未分类的）；L4 只有用户本人可见。
    public func searchMemories(_ query: MemoryQuery, as principal: AccessPrincipal) async throws -> [MemoryRecord] {
        let categories = query.categories.isEmpty ? Self.memoryCategories : query.categories
        var expression: String?
        var searchable = query.limit > 0 && !query.statuses.isEmpty
        if let keywords = query.keywords?.trimmingCharacters(in: .whitespacesAndNewlines), !keywords.isEmpty {
            expression = Self.fullTextExpression(for: keywords, match: query.match)
            // 关键词全是停用词或符号：没有可检索的词，返回空，而不是退化成不带关键词的查询。
            if expression == nil { searchable = false }
        }
        return try await writer.read { [searchable, expression] db in
            // 先判定授权：没有授权的主体得到的是明确的拒绝，即使这次查询本来就不会有结果。
            let visibilities = try Self.memoryVisibilities(for: principal, categories: categories, in: db)
            guard searchable else { return [] }
            var perCategory: [String] = []
            var arguments = StatementArguments()
            for category in categories {
                guard let visibility = visibilities[category] else { continue }
                let level = visibility.condition("m.privacy_level")
                perCategory.append("(m.category = ? AND \(level.sql))")
                arguments += [category] + level.arguments
            }
            var conditions = ["(" + perCategory.joined(separator: " OR ") + ")"]
            conditions.append("m.status IN (\(query.statuses.map { _ in "?" }.joined(separator: ", ")))")
            arguments += StatementArguments(query.statuses.map(\.rawValue).sorted())
            if let section = query.section {
                conditions.append("m.section = ?")
                arguments += [section]
            }
            let sql: String
            if let expression {
                conditions.append("memory_fts MATCH ?")
                arguments += [expression]
                sql = """
                    SELECT m.* FROM memory_fts JOIN memory m ON m.seq = memory_fts.rowid
                    WHERE \(conditions.joined(separator: " AND "))
                    ORDER BY memory_fts.rank, m.seq LIMIT ? OFFSET ?
                    """
            } else {
                let order = switch query.order {
                case .structure: "m.category, m.section IS NOT NULL, m.section, m.position, m.seq"
                case .recentlyUpdated: "m.updated_at DESC, m.seq DESC"
                }
                sql = """
                    SELECT m.* FROM memory m WHERE \(conditions.joined(separator: " AND "))
                    ORDER BY \(order) LIMIT ? OFFSET ?
                    """
            }
            arguments += [query.limit, max(0, query.offset)]
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map(Self.memoryRecord)
        }
    }

    /// 一条记忆的历史版本，从旧到新。历史里可能有用户已经改掉的内容，只有用户本人可读。
    public func memoryRevisions(id: String, as principal: AccessPrincipal) async throws -> [MemoryRevision] {
        guard principal == .owner else {
            throw StoreError.accessDenied(principal: principal.identifier, scope: "memory_revision")
        }
        return try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM memory_revision WHERE memory_id = ? ORDER BY id", arguments: [id]
            ).map { row in
                MemoryRevision(
                    memoryId: row["memory_id"], text: row["text"],
                    attributes: Self.decodeJSON([String: String].self, from: row["attributes"], default: [:]),
                    section: row["section"], status: MemoryStatus(rawValue: row["status"]) ?? .active,
                    changedBy: row["changed_by"], changedAt: Date(timeIntervalSince1970: row["changed_at"])
                )
            }
        }
    }

    // MARK: - 内部

    /// 长期记忆的来源只有用户、Agent 运行与导入。
    static func validateMemoryAuthor(_ author: WriteAuthor) throws {
        try validate(author)
        if case .system = author {
            throw StoreError.invalidWrite("memories can only be written by the user, an agent run or an import")
        }
    }

    private static func validateMemoryText(_ text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreError.invalidWrite("memory text is empty")
        }
        try rejectNUL(text, field: "text")
    }

    private static func validateSection(_ section: String?) throws {
        if section?.isEmpty == true { throw StoreError.invalidWrite("section is an empty string; pass nil for no section") }
        try rejectNUL(section, field: "section")
    }

    /// 逐字节相同。Swift 的字符串相等按 Unicode 规范等价判断，会把只差规范化形式的两段文字当成相同。
    static func identical(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case (let a?, let b?): a.utf8.elementsEqual(b.utf8)
        default: false
        }
    }

    private static func union(_ a: [String], _ b: [String]) -> [String] {
        var seen = Set(a)
        return a + b.filter { seen.insert($0).inserted }
    }

    private static func nextPosition(category: String, section: String?, in db: Database) throws -> Int {
        try Int.fetchOne(
            db, sql: "SELECT COALESCE(MAX(position), -1) + 1 FROM memory WHERE category = ? AND section IS ?",
            arguments: [category, section]
        ) ?? 0
    }

    /// 为什么这条记忆受用户修改保护；不受保护时为 nil。
    static func protectionReason(_ row: Row) -> String? {
        if (row["origin"] as String) == WriteAuthor.user.storageValue { return "was created by the user" }
        if (row["user_edited_at"] as Double?) != nil { return "was edited by the user" }
        if (row["confirmed_at"] as Double?) != nil { return "was confirmed by the user" }
        return nil
    }

    /// 要修改的记忆必须存在，且没有被合并掉（说明里给出去向，调用方可以改为操作保留的那条）。
    static func writableMemory(_ id: String, in db: Database) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM memory WHERE id = ?", arguments: [id]) else {
            throw StoreError.notFound(kind: "memory", id: id)
        }
        if let destination = row["merged_into"] as String? {
            throw StoreError.invalidWrite("memory \(id) was merged into \(destination)")
        }
        return row
    }

    /// 按标识取一条记忆；被合并掉的换成保留的那条。
    static func memoryRow(resolving id: String, in db: Database) throws -> Row? {
        var row = try Row.fetchOne(db, sql: "SELECT * FROM memory WHERE id = ?", arguments: [id])
        // 合并时已经把链压平，正常只需要一步；上限只是防止数据异常时绕圈。
        var hops = 0
        while let destination = row?["merged_into"] as String?, hops < 8 {
            row = try Row.fetchOne(db, sql: "SELECT * FROM memory WHERE id = ?", arguments: [destination])
            hops += 1
        }
        return row
    }

    private static func insertRevision(of row: Row, by author: WriteAuthor, at timestamp: Double, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO memory_revision (memory_id, text, attributes, section, status, changed_by, changed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                row["id"] as String, row["text"] as String, row["attributes"] as String, row["section"] as String?,
                row["status"] as String, author.storageValue, timestamp,
            ]
        )
    }

    static func memoryRecord(_ row: Row) -> MemoryRecord {
        MemoryRecord(
            id: row["id"],
            category: row["category"],
            section: row["section"],
            text: row["text"],
            attributes: decodeJSON([String: String].self, from: row["attributes"], default: [:]),
            sourceDays: decodeJSON([String].self, from: row["source_days"], default: []),
            position: row["position"],
            status: MemoryStatus(rawValue: row["status"]) ?? .active,
            mergedInto: row["merged_into"],
            origin: row["origin"],
            confirmedAt: (row["confirmed_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
            userEditedAt: (row["user_edited_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
            privacyLevel: (row["privacy_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)),
            privacyBasis: (row["privacy_basis"] as String?).flatMap(PrivacyBasis.init(storageValue:)),
            createdAt: Date(timeIntervalSince1970: row["created_at"]),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }
}
