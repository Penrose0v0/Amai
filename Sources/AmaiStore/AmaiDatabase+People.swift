import AmaiCore
import CryptoKit
import Foundation
import GRDB

/// 人物档案、人物与记忆的关联、档案的来源证据（ADR-0016）。
///
/// 几条贯穿始终的规则：
/// - **不按名字去重**：`createPerson` 总是新建一份档案。同名可以是不同的人；是不是同一个人由写入方判断，
///   合并要用户确认（`AmaiDatabase+PersonMerge.swift`）。
/// - **访问**：人物档案归在社交分区的授权下（`AccessScope.memory("social")`），自己有隐私等级；
///   关联的记忆仍按各自分区的授权与等级过滤——能读到档案不等于能读到它关联的每一条记忆。
/// - **用户修改保护**：用户创建或修改过的档案，非用户不能改写或删除；用户解除的关联，非用户不能重新建立；
///   用户建立的关联，非用户不能解除。
/// - **合并不搬数据**：被并入的档案（`status = merged`）连同它名下的关联与来源原样留着，读取时并在保留的那份上。
///   撤销合并只需要把状态改回来。
extension AmaiDatabase {
    static let peopleSchemaSQL = """
        -- 人物档案。id 是 UUID，创建后不变；seq 只给全文索引当 rowid 用。
        -- 被并入另一份档案的行留着（status = merged），merged_into 指向保留的那份。
        CREATE TABLE person (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            display_name TEXT NOT NULL,
            aliases TEXT NOT NULL DEFAULT '[]',
            attributes TEXT NOT NULL DEFAULT '{}',
            status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'merged')),
            merged_into TEXT REFERENCES person(id),
            origin TEXT NOT NULL,
            user_edited_at REAL,
            privacy_level INTEGER,
            privacy_basis TEXT,
            privacy_floor INTEGER,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            CHECK ((status = 'merged') = (merged_into IS NOT NULL))
        );
        CREATE INDEX person_merged ON person(merged_into) WHERE merged_into IS NOT NULL;

        -- 每次修改之前的档案。随档案删除。
        CREATE TABLE person_revision (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            person_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
            display_name TEXT NOT NULL,
            aliases TEXT NOT NULL,
            attributes TEXT NOT NULL,
            changed_by TEXT NOT NULL,
            changed_at REAL NOT NULL
        );
        CREATE INDEX person_revision_person ON person_revision(person_id, id);

        -- 人物与记忆的多对多关联。随人物或记忆删除。
        -- state = rejected：用户解除了这条关联，行留着，非用户不能再把这条记忆关联到这个人。
        CREATE TABLE person_memory (
            person_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
            memory_id TEXT NOT NULL REFERENCES memory(id) ON DELETE CASCADE,
            state TEXT NOT NULL DEFAULT 'linked' CHECK (state IN ('linked', 'rejected')),
            created_by TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY (person_id, memory_id)
        ) WITHOUT ROWID;
        CREATE INDEX person_memory_memory ON person_memory(memory_id);

        -- 档案本身（名称、别名、属性）的来源：证据（内容块、感知数据、活动），以及作为新建依据的记忆。
        -- 列名与 link 相同：来源被删除或过期时用同一个条件改状态。档案的等级不低于有效来源此刻的等级。
        CREATE TABLE person_source (
            person_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
            to_kind TEXT NOT NULL CHECK (to_kind IN ('activity', 'observation', 'block', 'memory')),
            to_id TEXT NOT NULL,
            state TEXT NOT NULL DEFAULT 'valid' CHECK (state IN ('valid', 'source_deleted', 'source_expired')),
            created_by TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY (person_id, to_kind, to_id)
        ) WITHOUT ROWID;
        CREATE INDEX person_source_target ON person_source(to_kind, to_id);

        -- 合并建议与合并记录。snapshot：撤销时需要还原的东西（JSON）。
        CREATE TABLE person_merge (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kept_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
            merged_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
            status TEXT NOT NULL CHECK (status IN ('proposed', 'merged', 'rejected', 'undone')),
            proposed_by TEXT NOT NULL,
            reason TEXT,
            snapshot TEXT,
            created_at REAL NOT NULL,
            resolved_at REAL
        );
        CREATE INDEX person_merge_kept ON person_merge(kept_id);
        CREATE INDEX person_merge_merged ON person_merge(merged_id);

        -- 用户删除过的档案的名称（比较用的键的 SHA-256，不存名称本身）：非用户不能再用这个名称新建档案。
        CREATE TABLE person_tombstone (
            name_key TEXT PRIMARY KEY NOT NULL,
            deleted_at REAL NOT NULL
        ) WITHOUT ROWID;

        -- 全文索引：名称、别名与属性的值（做法同 memory_fts），rowid 即 person.seq。
        CREATE VIRTUAL TABLE person_fts USING fts5(
            terms, content='', contentless_delete=1, tokenize='unicode61'
        );
        """

    /// 人物档案所在的访问范围。
    static let personScope = AccessScope.memory("social")

    // MARK: - 创建

    /// 新建一份人物档案，连同它的来源证据与最初关联的记忆，在一个事务里完成。**不查重**：同名的档案可以并存。
    ///
    /// 用户删除过同名的档案时，非用户的新建被拒绝（`StoreError.userProtected`）；用户自己新建则清掉那条记录。
    public func createPerson(
        _ person: PersonWrite, sources: [EvidenceTarget] = [], memories: [String] = [], by author: WriteAuthor, now: Date = Date()
    ) async throws -> PersonRecord {
        try Self.validateMemoryAuthor(author)
        try Self.validate(person.privacy, by: author)
        let name = try Self.validatedName(person.displayName)
        let aliases = try Self.validatedAliases(person.aliases, displayName: name)
        let attributes = try Self.validatedAttributes(person.attributes)
        let timestamp = now.timeIntervalSince1970
        return try await writer.write { db in
            let keys = ([name] + aliases).map(Self.tombstoneKey)
            if author.isUser {
                for key in keys { try db.execute(sql: "DELETE FROM person_tombstone WHERE name_key = ?", arguments: [key]) }
            } else if try Self.isTombstoned(Self.tombstoneKey(name), in: db) {
                throw StoreError.userProtected(id: "", reason: "the user deleted the profile with this name; it cannot be created again")
            }
            let id = UUID().uuidString
            try db.execute(
                sql: """
                    INSERT INTO person (id, display_name, aliases, attributes, status, origin, created_at, updated_at)
                    VALUES (?, ?, ?, ?, 'active', ?, ?, ?)
                    """,
                arguments: [id, name, try Self.encodeJSON(aliases), try Self.encodeJSON(attributes), author.storageValue, timestamp, timestamp]
            )
            try Self.insertPersonSources(sources, personId: id, by: author, at: timestamp, in: db)
            for memory in memories {
                _ = try Self.linkPersonMemory(personId: id, memoryId: memory, by: author, at: timestamp, in: db)
                // 新建时给出的记忆同时是这份档案的依据：它的等级之后变高，档案跟着变高。
                try Self.insertPersonMemorySource(memory, personId: id, by: author, at: timestamp, in: db)
            }
            switch person.privacy {
            case .fixed(let verdict):
                try db.execute(
                    sql: "UPDATE person SET privacy_level = ?, privacy_basis = ? WHERE id = ?",
                    arguments: [verdict.level?.rawValue, verdict.basis.storageValue, id]
                )
            case .inherited(let floor):
                try db.execute(
                    sql: "UPDATE person SET privacy_basis = 'inherited', privacy_floor = ? WHERE id = ?",
                    arguments: [floor.level?.rawValue, id]
                )
                try Self.recalculatePersonPrivacy(id: id, in: db)
            }
            try Self.reindexPerson(id: id, in: db)
            guard let record = try Self.personRecord(resolving: id, in: db) else { throw StoreError.notFound(kind: "person", id: id) }
            return record
        }
    }

    // MARK: - 修改

    /// 修改名称、别名或属性，并可同时补充来源证据。修改前的档案写入 `person_revision`。返回内容是否有变化。
    ///
    /// 用户创建或修改过的档案，非用户不能改写（`StoreError.userProtected`）；只补充来源不受此限。
    @discardableResult
    public func updatePerson(
        id: String, _ change: PersonChange, sources: [EvidenceTarget] = [], by author: WriteAuthor, now: Date = Date()
    ) async throws -> Bool {
        try Self.validateMemoryAuthor(author)
        try Self.validate(declared: change.floor)
        let timestamp = now.timeIntervalSince1970
        return try await writer.write { db in
            let row = try Self.writablePerson(id, in: db)
            let id: String = row["id"]
            let oldName: String = row["display_name"]
            let oldAliases = Self.decodeJSON([String].self, from: row["aliases"], default: [])
            let oldAttributes = Self.decodeJSON([String: String].self, from: row["attributes"], default: [:])
            let name = try change.displayName.map(Self.validatedName) ?? oldName
            // 改了显示名称而没有给别名：旧名称留作别名，按旧名称仍然找得到这个人。
            var aliasInput = change.aliases ?? oldAliases
            if change.aliases == nil, PersonName.key(name) != PersonName.key(oldName) { aliasInput.append(oldName) }
            var attributeInput = try change.attributes.map(Self.validatedAttributes) ?? oldAttributes

            // 整份替换（界面的编辑器）给出的是合并之后看到的别名与属性。其中由并入的旧档案带来的部分留在旧档案自己的行里，
            // 不抄进这一行——否则撤销合并之后它们还留在这份档案上；被去掉的从旧档案里一并去掉。
            // 旧档案的名称始终是别名：要去掉它只能撤销合并。
            var memberUpdates: [(id: String, aliases: String, attributes: String)] = []
            let members = (change.aliases != nil || change.attributes != nil) ? Array(try Self.familyRows(of: id, in: db).dropFirst()) : []
            if !members.isEmpty {
                let keptAliasKeys = Set((change.aliases ?? []).map(PersonName.key))
                var inheritedAliasKeys = Set<String>()
                var inheritedAttributes: [String: String] = [:]
                for member in members {
                    var memberAliases = Self.decodeJSON([String].self, from: member["aliases"], default: [])
                    var memberAttributes = Self.decodeJSON([String: String].self, from: member["attributes"], default: [:])
                    inheritedAliasKeys.insert(PersonName.key(member["display_name"]))
                    if change.aliases != nil { memberAliases.removeAll { !keptAliasKeys.contains(PersonName.key($0)) } }
                    inheritedAliasKeys.formUnion(memberAliases.map(PersonName.key))
                    if change.attributes != nil {
                        for (key, value) in memberAttributes where oldAttributes[key] == nil {
                            if attributeInput[key] == nil {
                                memberAttributes[key] = nil
                            } else if inheritedAttributes[key] == nil {
                                inheritedAttributes[key] = value
                            }
                        }
                    }
                    let encoded = (try Self.encodeJSON(memberAliases), try Self.encodeJSON(memberAttributes))
                    if encoded.0 != (member["aliases"] as String) || encoded.1 != (member["attributes"] as String) {
                        memberUpdates.append((member["id"], encoded.0, encoded.1))
                    }
                }
                if change.aliases != nil { aliasInput.removeAll { inheritedAliasKeys.contains(PersonName.key($0)) } }
                for (key, value) in inheritedAttributes where attributeInput[key] == value { attributeInput[key] = nil }
            }

            let aliases = try Self.validatedAliases(aliasInput + change.addAliases, displayName: name)
            for (key, value) in change.mergeAttributes {
                attributeInput[key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = value
            }
            let attributes = try Self.validatedAttributes(attributeInput)
            let contentChanged = !Self.identical(name, oldName) || aliases != oldAliases || attributes != oldAttributes
                || !memberUpdates.isEmpty
            if contentChanged {
                if !author.isUser, let reason = Self.personProtectionReason(row) {
                    throw StoreError.userProtected(id: id, reason: "person \(id) \(reason) and cannot be rewritten")
                }
                try db.execute(
                    sql: """
                        INSERT INTO person_revision (person_id, display_name, aliases, attributes, changed_by, changed_at)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [id, oldName, row["aliases"] as String, row["attributes"] as String, author.storageValue, timestamp]
                )
                try db.execute(
                    sql: "UPDATE person SET display_name = ?, aliases = ?, attributes = ?, updated_at = ? WHERE id = ?",
                    arguments: [name, try Self.encodeJSON(aliases), try Self.encodeJSON(attributes), timestamp, id]
                )
                if author.isUser {
                    try db.execute(sql: "UPDATE person SET user_edited_at = ? WHERE id = ?", arguments: [timestamp, id])
                }
                for member in memberUpdates {
                    try db.execute(
                        sql: "UPDATE person SET aliases = ?, attributes = ? WHERE id = ?", arguments: [member.aliases, member.attributes, member.id]
                    )
                }
                try Self.reindexPerson(id: id, in: db)
            }
            let added = try Self.insertPersonSources(sources, personId: id, by: author, at: timestamp, in: db)
            if contentChanged, !author.isUser {
                try Self.raisePersonFloor(id: id, to: change.floor, in: db)
            } else if added > 0 {
                try Self.recalculatePersonPrivacy(id: id, in: db)
            }
            return contentChanged
        }
    }

    /// 给档案补充来源证据。任何写入者都可以。返回新增的条数。
    @discardableResult
    public func addPersonSources(id: String, _ sources: [EvidenceTarget], by author: WriteAuthor, now: Date = Date()) async throws -> Int {
        try Self.validate(author)
        guard !sources.isEmpty else { return 0 }
        return try await writer.write { db in
            let id: String = try Self.writablePerson(id, in: db)["id"]
            let added = try Self.insertPersonSources(sources, personId: id, by: author, at: now.timeIntervalSince1970, in: db)
            if added > 0 { try Self.recalculatePersonPrivacy(id: id, in: db) }
            return added
        }
    }

    /// 用户手动设定一份档案的等级（L0–L4）。之后不随来源变化；此前记下的下限被取代。
    public func setPersonPrivacy(id: String, level: PrivacyLevel) async throws {
        try await writer.write { db in
            let id: String = try Self.writablePerson(id, in: db)["id"]
            try db.execute(
                sql: "UPDATE person SET privacy_level = ?, privacy_basis = 'user', privacy_floor = NULL WHERE id = ?",
                arguments: [level.rawValue, id]
            )
        }
    }

    // MARK: - 删除

    /// 删除一份人物档案：档案、历史、来源、它与记忆的关联，以及此前并入它的旧档案。**关联的记忆本身不动。**
    /// 用户删除时记下它的名称（只存哈希），之后非用户不能再用这些名称新建档案。
    /// 受用户修改保护的不能由非用户删除。不存在时返回 false。
    @discardableResult
    public func deletePerson(id: String, by author: WriteAuthor, now: Date = Date()) async throws -> Bool {
        try Self.validateMemoryAuthor(author)
        let deleted = try await writer.write { db -> Bool in
            guard let row = try Self.personRow(resolving: id, in: db) else { return false }
            let id: String = row["id"]
            if !author.isUser, let reason = Self.personProtectionReason(row) {
                throw StoreError.userProtected(id: id, reason: "person \(id) \(reason) and cannot be deleted")
            }
            if author.isUser {
                let names = try Self.familyRows(of: id, in: db).flatMap { member -> [String] in
                    [member["display_name"] as String] + Self.decodeJSON([String].self, from: member["aliases"], default: [])
                }
                for key in Set(names.map(Self.tombstoneKey)) {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO person_tombstone (name_key, deleted_at) VALUES (?, ?)",
                        arguments: [key, now.timeIntervalSince1970]
                    )
                }
            }
            try Self.deletePersonRows(id: id, in: db)
            return true
        }
        if deleted { try await scrubDerivedContent() }
        return deleted
    }

    /// 删除一份档案与并入它的旧档案（一条语句：`merged_into` 的外键在语句结束时检查）。历史、关联、来源、合并记录随行级联删除。
    static func deletePersonRows(id: String, in db: Database) throws {
        let family = try familyRows(of: id, in: db)
        guard !family.isEmpty else { return }
        for row in family {
            try db.execute(sql: "DELETE FROM person_fts WHERE rowid = ?", arguments: [row["seq"] as Int64])
        }
        let ids = family.map { $0["id"] as String }
        try db.execute(
            sql: "DELETE FROM person WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ", ")))", arguments: StatementArguments(ids)
        )
    }

    // MARK: - 关联记忆

    /// 把一条记忆关联到一个人。记忆被合并掉时关联落在保留的那条上。
    ///
    /// 用户解除过这条关联时，非用户的关联被拒绝（`StoreError.userProtected`）；用户自己可以重新关联。
    @discardableResult
    public func linkPersonMemory(
        personId: String, memoryId: String, by author: WriteAuthor, now: Date = Date()
    ) async throws -> PersonLinkOutcome {
        try Self.validateMemoryAuthor(author)
        return try await writer.write { db in
            try Self.linkPersonMemory(personId: personId, memoryId: memoryId, by: author, at: now.timeIntervalSince1970, in: db)
        }
    }

    static func linkPersonMemory(
        personId: String, memoryId: String, by author: WriteAuthor, at timestamp: Double, in db: Database
    ) throws -> PersonLinkOutcome {
        let person: String = try writablePerson(personId, in: db)["id"]
        guard let memoryRow = try memoryRow(resolving: memoryId, in: db) else {
            throw StoreError.notFound(kind: "memory", id: memoryId)
        }
        let memory: String = memoryRow["id"]
        let family = try familyIds(of: person, in: db)
        let existing = try Row.fetchAll(
            db,
            sql: "SELECT person_id, state FROM person_memory WHERE memory_id = ? AND person_id IN (\(placeholders(family.count)))",
            arguments: [memory] + StatementArguments(family)
        )
        let rejected = existing.contains { ($0["state"] as String) == "rejected" }
        if rejected, !author.isUser {
            throw StoreError.userProtected(
                id: person, reason: "the user removed the association between person \(person) and memory \(memory); it cannot be linked again"
            )
        }
        if !rejected, existing.contains(where: { ($0["state"] as String) == "linked" }) { return .alreadyLinked }
        // 用户重新关联：旧档案名下"已解除"的行一并清掉，只留保留的那份名下的一行。
        try db.execute(
            sql: "DELETE FROM person_memory WHERE memory_id = ? AND person_id IN (\(placeholders(family.count)))",
            arguments: [memory] + StatementArguments(family)
        )
        try db.execute(
            sql: "INSERT INTO person_memory (person_id, memory_id, state, created_by, created_at) VALUES (?, ?, 'linked', ?, ?)",
            arguments: [person, memory, author.storageValue, timestamp]
        )
        return .linked
    }

    /// 解除一条记忆与一个人的关联。返回是否有关联被解除。
    ///
    /// 用户解除的关联会被记住（`state = rejected`），非用户不能再建立；用户建立的关联，非用户不能解除。
    @discardableResult
    public func unlinkPersonMemory(personId: String, memoryId: String, by author: WriteAuthor, now: Date = Date()) async throws -> Bool {
        try Self.validateMemoryAuthor(author)
        return try await writer.write { db in
            let person: String = try Self.writablePerson(personId, in: db)["id"]
            let memory: String = try Self.memoryRow(resolving: memoryId, in: db)?["id"] ?? memoryId
            let family = try Self.familyIds(of: person, in: db)
            let scope = "memory_id = ? AND person_id IN (\(Self.placeholders(family.count)))"
            let arguments = [memory] + StatementArguments(family)
            let linked = try Row.fetchAll(
                db, sql: "SELECT created_by FROM person_memory WHERE \(scope) AND state = 'linked'", arguments: arguments
            )
            guard !linked.isEmpty else { return false }
            if author.isUser {
                try db.execute(sql: "DELETE FROM person_memory WHERE \(scope)", arguments: arguments)
                try db.execute(
                    sql: "INSERT INTO person_memory (person_id, memory_id, state, created_by, created_at) VALUES (?, ?, 'rejected', 'user', ?)",
                    arguments: [person, memory, now.timeIntervalSince1970]
                )
            } else {
                if linked.contains(where: { ($0["created_by"] as String) == WriteAuthor.user.storageValue }) {
                    throw StoreError.userProtected(
                        id: person, reason: "the user linked memory \(memory) to person \(person); the association cannot be removed"
                    )
                }
                try db.execute(sql: "DELETE FROM person_memory WHERE \(scope) AND state = 'linked'", arguments: arguments)
            }
            return true
        }
    }

    // MARK: - 读取

    /// 读取一份档案。传入被并入的旧标识时返回保留的那份（返回的 `id` 与传入的不同，即是它的去向）。
    /// 不存在、或访问主体看不到它时返回 nil；没有社交分区的授权时抛 `StoreError.accessDenied`。
    public func person(id: String, as principal: AccessPrincipal) async throws -> PersonRecord? {
        try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: Self.personScope, in: db)
            guard let record = try Self.personRecord(resolving: id, in: db), visibility.allows(record.privacyLevel?.rawValue) else {
                return nil
            }
            return record
        }
    }

    /// 检索人物：按名称、别名与属性里的词；不带关键词时列出全部，最近有变化的在前。只返回有效的档案。
    public func searchPeople(_ query: PersonQuery, as principal: AccessPrincipal) async throws -> [PersonRecord] {
        var expression: String?
        var searchable = query.limit > 0
        if let keywords = query.keywords?.trimmingCharacters(in: .whitespacesAndNewlines), !keywords.isEmpty {
            expression = Self.fullTextExpression(for: keywords, match: query.match)
            if expression == nil { searchable = false }
        }
        return try await writer.read { [searchable, expression] db in
            let visibility = try Self.visibility(for: principal, scope: Self.personScope, in: db)
            guard searchable else { return [] }
            // 等级在读取时按来源此刻的等级算出（`effectivePersonLevel`），所以先取出全部匹配的档案，再按访问主体过滤与分页。
            let ids: [String]
            if let expression {
                ids = try String.fetchAll(
                    db,
                    sql: """
                        SELECT p.id FROM person_fts JOIN person p ON p.seq = person_fts.rowid
                        WHERE p.status = 'active' AND person_fts MATCH ? ORDER BY person_fts.rank, p.seq
                        """,
                    arguments: [expression]
                )
            } else {
                ids = try String.fetchAll(db, sql: "SELECT id FROM person WHERE status = 'active' ORDER BY updated_at DESC, seq DESC")
            }
            return try ids.compactMap { try Self.personRecord(resolving: $0, in: db) }
                .filter { visibility.allows($0.privacyLevel?.rawValue) }
                .dropFirst(max(0, query.offset)).prefix(query.limit).map { $0 }
        }
    }

    /// 与给出的名称同名（或同别名）的有效档案。只用来提示"可能是同一个人"，不代表就是同一个人。
    public func peopleNamed(_ names: [String], as principal: AccessPrincipal) async throws -> [PersonRecord] {
        let keys = Set(names.map(PersonName.key).filter { !$0.isEmpty })
        guard !keys.isEmpty else { return [] }
        return try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: Self.personScope, in: db)
            return try String.fetchAll(db, sql: "SELECT id FROM person WHERE status = 'active' ORDER BY seq")
                .compactMap { try Self.personRecord(resolving: $0, in: db) }
                .filter { record in
                    visibility.allows(record.privacyLevel?.rawValue) && record.names.contains { keys.contains(PersonName.key($0)) }
                }
        }
    }

    /// 人物列表：每份有效的档案，连同访问主体看得到的关联记忆的数量与最近变化的时间。
    /// 最近有关联记忆变化的在前；没有关联记忆的按档案自己的修改时间。
    public func peopleOverview(as principal: AccessPrincipal) async throws -> [PersonOverview] {
        try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: Self.personScope, in: db)
            let memoryVisibility = try Self.memoryVisibilities(for: principal, categories: Self.memoryCategories, orThrow: false, in: db)
            var overviews: [PersonOverview] = []
            for id in try String.fetchAll(db, sql: "SELECT id FROM person WHERE status = 'active' ORDER BY seq") {
                guard let record = try Self.personRecord(resolving: id, in: db), visibility.allows(record.privacyLevel?.rawValue) else {
                    continue
                }
                let memories = try Self.linkedMemoryRows(of: id, in: db).filter { row in
                    (row["status"] as String) == MemoryStatus.active.rawValue
                        && (memoryVisibility[row["category"] as String]?.allows(row["privacy_level"]) ?? false)
                }
                let latest = memories.map { $0["updated_at"] as Double }.max()
                overviews.append(PersonOverview(
                    person: record, memoryCount: memories.count, lastMemoryAt: latest.map(Date.init(timeIntervalSince1970:))
                ))
            }
            return overviews.sorted { a, b in
                (a.lastMemoryAt ?? a.person.updatedAt, a.person.id) > (b.lastMemoryAt ?? b.person.updatedAt, b.person.id)
            }
        }
    }

    /// 一个人关联的记忆（有效的与已撤下的），最近有变化的在前。只返回访问主体在各分区里看得到的。
    /// 档案不存在或看不到时返回 nil。
    public func memories(ofPerson id: String, as principal: AccessPrincipal) async throws -> [MemoryRecord]? {
        try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: Self.personScope, in: db)
            guard let record = try Self.personRecord(resolving: id, in: db), visibility.allows(record.privacyLevel?.rawValue) else {
                return nil
            }
            let memoryVisibility = try Self.memoryVisibilities(for: principal, categories: Self.memoryCategories, orThrow: false, in: db)
            return try Self.linkedMemoryRows(of: record.id, in: db)
                .filter { memoryVisibility[$0["category"] as String]?.allows($0["privacy_level"]) ?? false }
                .map(Self.memoryRecord)
                .sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
        }
    }

    /// 若干条记忆各自关联的人物（访问主体看得到的）。没有关联的记忆不在结果里。
    public func people(linkedTo memoryIds: [String], as principal: AccessPrincipal) async throws -> [String: [PersonRecord]] {
        guard !memoryIds.isEmpty else { return [:] }
        return try await writer.read { db in
            guard let visibility = try Self.visibilityIfGranted(for: principal, scope: Self.personScope, in: db) else { return [:] }
            let memoryVisibility = try Self.memoryVisibilities(for: principal, categories: Self.memoryCategories, orThrow: false, in: db)
            var result: [String: [PersonRecord]] = [:]
            var cache: [String: PersonRecord?] = [:]
            for memoryId in memoryIds {
                // 读不到这条记忆的主体，也不能知道它关联了谁。
                guard let memory = try Self.memoryRow(resolving: memoryId, in: db),
                      memoryVisibility[memory["category"] as String]?.allows(memory["privacy_level"]) ?? false
                else { continue }
                let owners = try Self.effectiveOwners(ofMemory: memory["id"], in: db)
                for owner in owners {
                    let record: PersonRecord?
                    if let known = cache[owner] {
                        record = known
                    } else {
                        record = try Self.personRecord(resolving: owner, in: db)
                        cache[owner] = .some(record)
                    }
                    if let record, visibility.allows(record.privacyLevel?.rawValue) { result[memoryId, default: []].append(record) }
                }
            }
            return result
        }
    }

    /// 每条有关联的记忆关联到哪些人（标识）。界面用它把"尚未关联人物"的记忆分出来。只有用户本人可读。
    public func personLinks(as principal: AccessPrincipal) async throws -> [String: [String]] {
        try Self.requireOwner(principal, scope: "person_memory")
        return try await writer.read { db in
            var result: [String: [String]] = [:]
            for memoryId in try String.fetchAll(db, sql: "SELECT DISTINCT memory_id FROM person_memory WHERE state = 'linked'") {
                let owners = try Self.effectiveOwners(ofMemory: memoryId, in: db)
                if !owners.isEmpty { result[memoryId] = owners }
            }
            return result
        }
    }

    /// 档案的来源证据（含并入它的旧档案的），新的在前。证据的标识与状态可能透露用户删过什么，只有用户本人可读。
    public func personSources(id: String, as principal: AccessPrincipal) async throws -> [EvidenceLink] {
        try Self.requireOwner(principal, scope: "person_source")
        return try await writer.read { db in
            guard let row = try Self.personRow(resolving: id, in: db) else { return [] }
            let family = try Self.familyIds(of: row["id"], in: db)
            var seen = Set<EvidenceTarget>()
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT to_kind, to_id, state, created_by, created_at FROM person_source
                    WHERE person_id IN (\(Self.placeholders(family.count))) ORDER BY created_at DESC, to_kind, to_id
                    """,
                arguments: StatementArguments(family)
            ).compactMap { source in
                guard let target = EvidenceTarget(kind: source["to_kind"], storageId: source["to_id"]), seen.insert(target).inserted else {
                    return nil
                }
                return EvidenceLink(
                    target: target, role: .key, state: LinkState(rawValue: source["state"]) ?? .valid,
                    createdBy: source["created_by"], createdAt: Date(timeIntervalSince1970: source["created_at"])
                )
            }
        }
    }

    /// 档案的历史版本，从旧到新。只有用户本人可读。
    public func personRevisions(id: String, as principal: AccessPrincipal) async throws -> [PersonRevision] {
        try Self.requireOwner(principal, scope: "person_revision")
        return try await writer.read { db in
            guard let row = try Self.personRow(resolving: id, in: db) else { return [] }
            let id: String = row["id"]
            return try Row.fetchAll(db, sql: "SELECT * FROM person_revision WHERE person_id = ? ORDER BY id", arguments: [id]).map { revision in
                PersonRevision(
                    personId: id, displayName: revision["display_name"],
                    aliases: Self.decodeJSON([String].self, from: revision["aliases"], default: []),
                    attributes: Self.decodeJSON([String: String].self, from: revision["attributes"], default: [:]),
                    changedBy: revision["changed_by"], changedAt: Date(timeIntervalSince1970: revision["changed_at"])
                )
            }
        }
    }

    // MARK: - 内部：行与档案

    static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: max(count, 1)).joined(separator: ", ")
    }

    /// 按标识取一份档案；被并入的换成保留的那份。标识按 UUID 规范化（大小写不敏感）。
    static func personRow(resolving raw: String, in db: Database) throws -> Row? {
        let id = canonicalActivityId(raw) ?? raw
        var row = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id = ?", arguments: [id])
        var hops = 0
        while let destination = row?["merged_into"] as String?, hops < 8 {
            row = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id = ?", arguments: [destination])
            hops += 1
        }
        return row
    }

    /// 要修改的档案必须存在，且没有被并入别的档案（说明里给出去向）。
    static func writablePerson(_ raw: String, in db: Database) throws -> Row {
        let id = canonicalActivityId(raw) ?? raw
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id = ?", arguments: [id]) else {
            throw StoreError.notFound(kind: "person", id: raw)
        }
        if let destination = row["merged_into"] as String? {
            throw StoreError.invalidWrite("person \(id) was merged into \(destination)")
        }
        return row
    }

    /// 一份档案与并入它的旧档案（合并时已经压平，只有一层）。保留的那份在最前。
    static func familyRows(of id: String, in db: Database) throws -> [Row] {
        try Row.fetchAll(
            db, sql: "SELECT * FROM person WHERE id = ? OR merged_into = ? ORDER BY (id = ?) DESC, seq", arguments: [id, id, id]
        )
    }

    static func familyIds(of id: String, in db: Database) throws -> [String] {
        try String.fetchAll(
            db, sql: "SELECT id FROM person WHERE id = ? OR merged_into = ? ORDER BY (id = ?) DESC, seq", arguments: [id, id, id]
        )
    }

    /// 一个人名下有效关联的记忆行（含旧档案名下的；被用户解除的不算）。
    static func linkedMemoryRows(of id: String, in db: Database) throws -> [Row] {
        let family = try familyIds(of: id, in: db)
        return try Row.fetchAll(
            db,
            sql: """
                SELECT m.* FROM memory m WHERE m.status != 'merged' AND m.id IN (
                    SELECT memory_id FROM person_memory WHERE state = 'linked' AND person_id IN (\(placeholders(family.count)))
                    EXCEPT
                    SELECT memory_id FROM person_memory WHERE state = 'rejected' AND person_id IN (\(placeholders(family.count)))
                )
                """,
            arguments: StatementArguments(family) + StatementArguments(family)
        )
    }

    /// 一条记忆关联到的人（保留的档案的标识），按关联的先后。被用户解除的不算。
    static func effectiveOwners(ofMemory memoryId: String, in db: Database) throws -> [String] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT COALESCE(p.merged_into, p.id) AS owner, pm.state FROM person_memory pm JOIN person p ON p.id = pm.person_id
                WHERE pm.memory_id = ? ORDER BY pm.created_at, pm.person_id
                """,
            arguments: [memoryId]
        )
        let rejected = Set(rows.filter { ($0["state"] as String) == "rejected" }.map { $0["owner"] as String })
        var seen = Set<String>()
        return rows.compactMap { row in
            let owner: String = row["owner"]
            return rejected.contains(owner) || !seen.insert(owner).inserted ? nil : owner
        }
    }

    /// 一份档案的完整记录：名称取保留的那份，别名与属性并上旧档案的。
    static func personRecord(resolving raw: String, in db: Database) throws -> PersonRecord? {
        guard let row = try personRow(resolving: raw, in: db) else { return nil }
        let id: String = row["id"]
        let name: String = row["display_name"]
        var aliases = decodeJSON([String].self, from: row["aliases"], default: [])
        var attributes = decodeJSON([String: String].self, from: row["attributes"], default: [:])
        var mergedIds: [String] = []
        let family = try familyRows(of: id, in: db)
        let level = try effectivePersonLevel(of: row, family: family, in: db)
        for member in family.dropFirst() {
            mergedIds.append(member["id"])
            aliases.append(member["display_name"])
            aliases += decodeJSON([String].self, from: member["aliases"], default: [])
            for (key, value) in decodeJSON([String: String].self, from: member["attributes"], default: [:]) where attributes[key] == nil {
                attributes[key] = value
            }
        }
        return PersonRecord(
            id: id, displayName: name, aliases: PersonName.cleanAliases(aliases, displayName: name), attributes: attributes,
            status: PersonStatus(rawValue: row["status"]) ?? .active, mergedInto: row["merged_into"], mergedIds: mergedIds,
            origin: row["origin"], userEditedAt: (row["user_edited_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
            privacyLevel: level.flatMap(PrivacyLevel.init(rawValue:)),
            privacyBasis: (row["privacy_basis"] as String?).flatMap(PrivacyBasis.init(storageValue:)),
            createdAt: Date(timeIntervalSince1970: row["created_at"]), updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }

    static func personProtectionReason(_ row: Row) -> String? {
        if (row["origin"] as String) == WriteAuthor.user.storageValue { return "was created by the user" }
        if (row["user_edited_at"] as Double?) != nil { return "was edited by the user" }
        return nil
    }

    /// 重建一份档案的全文索引：自己与旧档案的名称、别名、属性的值。被并入的档案不单独索引。
    static func reindexPerson(id: String, in db: Database) throws {
        let family = try familyRows(of: id, in: db)
        for row in family {
            try db.execute(sql: "DELETE FROM person_fts WHERE rowid = ?", arguments: [row["seq"] as Int64])
        }
        guard let kept = family.first, (kept["status"] as String) == PersonStatus.active.rawValue else { return }
        var texts: [String] = []
        for row in family {
            texts.append(row["display_name"])
            texts += decodeJSON([String].self, from: row["aliases"], default: [])
            texts += decodeJSON([String: String].self, from: row["attributes"], default: [:]).sorted { $0.key < $1.key }.map(\.value)
        }
        let terms = texts.flatMap(SearchTerms.indexTerms).joined(separator: " ")
        try db.execute(sql: "INSERT INTO person_fts (rowid, terms) VALUES (?, ?)", arguments: [kept["seq"] as Int64, terms])
    }

    // MARK: - 内部：校验

    static let maxPersonNameLength = 120
    static let maxPersonAliases = 20
    static let maxPersonAttributes = 20
    static let maxPersonAttributeLength = 400

    static func validatedName(_ raw: String) throws -> String {
        let name = PersonName.clean(raw)
        guard !name.isEmpty else { throw StoreError.invalidWrite("person name is empty") }
        guard name.count <= maxPersonNameLength else { throw StoreError.invalidWrite("person name is too long") }
        try rejectNUL(name, field: "display_name")
        return name
    }

    static func validatedAliases(_ raw: [String], displayName: String) throws -> [String] {
        let aliases = PersonName.cleanAliases(raw, displayName: displayName)
        guard aliases.count <= maxPersonAliases else { throw StoreError.invalidWrite("too many aliases") }
        for alias in aliases {
            guard alias.count <= maxPersonNameLength else { throw StoreError.invalidWrite("an alias is too long") }
            try rejectNUL(alias, field: "aliases")
        }
        return aliases
    }

    static func validatedAttributes(_ raw: [String: String]) throws -> [String: String] {
        var attributes: [String: String] = [:]
        for (rawKey, rawValue) in raw {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            // 空的值表示去掉这个属性。
            guard !key.isEmpty, !value.isEmpty else { continue }
            guard key.count <= 40, value.count <= maxPersonAttributeLength else {
                throw StoreError.invalidWrite("a person attribute is too long")
            }
            try rejectNUL(key, field: "attributes")
            try rejectNUL(value, field: "attributes")
            attributes[key] = value
        }
        guard attributes.count <= maxPersonAttributes else { throw StoreError.invalidWrite("too many person attributes") }
        return attributes
    }

    // MARK: - 内部：来源与等级

    @discardableResult
    static func insertPersonSources(
        _ sources: [EvidenceTarget], personId: String, by author: WriteAuthor, at timestamp: Double, in db: Database
    ) throws -> Int {
        var added = 0
        for source in sources {
            var target = source
            let exists: Bool
            switch source {
            case .activity(let raw):
                guard let id = canonicalActivityId(raw) else { throw StoreError.linkTargetMissing(kind: source.kind, id: raw) }
                target = .activity(id)
                exists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM activity WHERE id = ?)", arguments: [id]) ?? false
            case .observation(let id):
                exists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM observation WHERE id = ?)", arguments: [id]) ?? false
            case .block(let id):
                exists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM block WHERE id = ?)", arguments: [id]) ?? false
            }
            guard exists else { throw StoreError.linkTargetMissing(kind: source.kind, id: source.storageId) }
            let key: StatementArguments = [personId, target.kind, target.storageId]
            let match = "person_id = ? AND to_kind = ? AND to_id = ?"
            if let state = try String.fetchOne(db, sql: "SELECT state FROM person_source WHERE \(match)", arguments: key) {
                guard state != LinkState.valid.rawValue else { continue }
                try db.execute(sql: "UPDATE person_source SET state = 'valid' WHERE \(match)", arguments: key)
            } else {
                try db.execute(
                    sql: "INSERT INTO person_source (person_id, to_kind, to_id, state, created_by, created_at) VALUES (?, ?, ?, 'valid', ?, ?)",
                    arguments: key + [author.storageValue, timestamp]
                )
            }
            added += 1
        }
        return added
    }

    /// 作为新建依据的记忆记为档案的来源（`to_kind = memory`）。被合并掉的记忆换成保留的那条。
    static func insertPersonMemorySource(
        _ memoryId: String, personId: String, by author: WriteAuthor, at timestamp: Double, in db: Database
    ) throws {
        guard let memory = try memoryRow(resolving: memoryId, in: db) else { throw StoreError.notFound(kind: "memory", id: memoryId) }
        try db.execute(
            sql: """
                INSERT INTO person_source (person_id, to_kind, to_id, state, created_by, created_at) VALUES (?, 'memory', ?, 'valid', ?, ?)
                ON CONFLICT(person_id, to_kind, to_id) DO UPDATE SET state = 'valid'
                """,
            arguments: [personId, memory["id"] as String, author.storageValue, timestamp]
        )
    }

    /// 一份档案此刻的等级（ADR-0016 的隐私规则）。**每次读取时算**，不依赖保存的那一列：
    /// 来源之后被重新分级（内容块被模型或用户定级、被本地检测标成 L4、作为依据的记忆被调高）时，不需要任何一处记得来通知档案。
    ///
    /// - 用户设定的（或规则给定的）等级原样返回：用户的选择不被自动流程改动，也不随来源变化。
    /// - 继承的：写入方声明过的等级与已失效来源的等级（都记在下限里）、此刻有效的来源的等级、
    ///   并入它的旧档案的下限与等级，取最高。没有等级的来源不参与；什么依据都没有才是未分类。
    static func effectivePersonLevel(of row: Row, family: [Row], in db: Database) throws -> Int? {
        let inherited = PrivacyBasis.inherited.storageValue
        guard (row["privacy_basis"] as String?) == inherited else { return row["privacy_level"] }
        var mix = LevelMix(highest: row["privacy_floor"], unclassified: false)
        for member in family.dropFirst() {
            mix.add(level: member["privacy_floor"])
            // 旧档案的等级是用户或规则给定的：它的名称与别名现在显示在这份档案上，等级随之并入。
            if (member["privacy_basis"] as String?) != inherited { mix.add(level: member["privacy_level"]) }
        }
        mix.add(try personSourceMix(ids: family.map { $0["id"] as String }, in: db))
        return mix.level
    }

    /// 若干份档案（一份与并入它的旧档案）全部有效来源里已有等级的最高者。
    static func personSourceMix(ids: [String], in db: Database) throws -> LevelMix {
        var mix = LevelMix()
        guard !ids.isEmpty else { return mix }
        for source in try Row.fetchAll(
            db,
            sql: "SELECT DISTINCT to_kind, to_id FROM person_source WHERE state = 'valid' AND person_id IN (\(placeholders(ids.count)))",
            arguments: StatementArguments(ids)
        ) {
            if let target = try sourceMix(kind: source["to_kind"], id: source["to_id"], in: db) { mix.add(target) }
        }
        return mix
    }

    /// 一个来源的等级：证据同 `targetMix`；记忆取它自己的等级。
    static func sourceMix(kind: String, id: String, in db: Database) throws -> LevelMix? {
        guard kind == "memory" else { return try targetMix(kind: kind, id: id, in: db) }
        guard let row = try Row.fetchOne(db, sql: "SELECT privacy_level FROM memory WHERE id = ?", arguments: [id]) else { return nil }
        var mix = LevelMix()
        mix.add(level: row["privacy_level"])
        return mix
    }

    /// 把保存的那一列更新成此刻算出的等级。读取不依赖它；它只是给统计与排查看的。
    static func recalculatePersonPrivacy(id: String, in db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id = ?", arguments: [id]),
              (row["privacy_basis"] as String?) == PrivacyBasis.inherited.storageValue
        else { return }
        let level = try effectivePersonLevel(of: row, family: try familyRows(of: id, in: db), in: db)
        if level != (row["privacy_level"] as Int?) {
            try db.execute(sql: "UPDATE person SET privacy_level = ? WHERE id = ?", arguments: [level, id])
        }
    }

    /// 非用户改写了档案之后：这次声明的等级并入下限，等级只升不降（规则同 `applyRewritePrivacy`）。
    /// 用户设定过等级的档案，只有在新的等级更高时才被抬高并转为继承；不高于时保持用户设的。
    static func raisePersonFloor(id: String, to declared: PrivacyFloor, in db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id = ?", arguments: [id]) else { return }
        var floor = LevelMix(highest: row["privacy_floor"], unclassified: false)
        floor.add(LevelMix(declared))
        let inherited = PrivacyBasis.inherited.storageValue
        if (row["privacy_basis"] as String?) == inherited {
            try db.execute(sql: "UPDATE person SET privacy_floor = ? WHERE id = ?", arguments: [floor.level, id])
            try recalculatePersonPrivacy(id: id, in: db)
            return
        }
        var mix = floor
        mix.add(try personSourceMix(ids: try familyIds(of: id, in: db), in: db))
        let current: Int? = row["privacy_level"]
        guard !mix.isEmpty, LevelMix.rank(mix.level) > LevelMix.rank(current) else {
            try db.execute(sql: "UPDATE person SET privacy_floor = ? WHERE id = ?", arguments: [floor.level, id])
            return
        }
        if (row["privacy_basis"] as String?) != nil { floor.add(level: current) }
        try db.execute(
            sql: "UPDATE person SET privacy_floor = ?, privacy_basis = ? WHERE id = ?", arguments: [floor.level, inherited, id]
        )
        try recalculatePersonPrivacy(id: id, in: db)
    }

    /// 把失去的来源的等级并进档案的下限：来源被删除或过期之后，档案的等级保持失效前的值，不因来源消失而降低。
    static func foldIntoPersonFloor(_ lost: LevelMix, personId: String, in db: Database) throws {
        guard let level = lost.level else { return }
        try db.execute(
            sql: "UPDATE person SET privacy_floor = MAX(COALESCE(privacy_floor, -1), ?) WHERE id = ?", arguments: [level, personId]
        )
    }

    /// 一条记忆即将被删除：以它为依据的档案把它的等级并进下限，来源标成已删除。在删除记忆的行之前调用。
    /// 返回受影响的档案的标识。
    @discardableResult
    static func invalidatePersonMemorySources(memoryIds: [String], in db: Database) throws -> Set<String> {
        guard !memoryIds.isEmpty else { return [] }
        let scope = "to_kind = 'memory' AND state = 'valid' AND to_id IN (\(placeholders(memoryIds.count)))"
        var affected = Set<String>()
        for source in try Row.fetchAll(
            db, sql: "SELECT person_id, to_id FROM person_source WHERE \(scope)", arguments: StatementArguments(memoryIds)
        ) {
            affected.insert(source["person_id"])
            if let lost = try sourceMix(kind: "memory", id: source["to_id"], in: db) {
                try foldIntoPersonFloor(lost, personId: source["person_id"], in: db)
            }
        }
        try db.execute(sql: "UPDATE person_source SET state = 'source_deleted' WHERE \(scope)", arguments: StatementArguments(memoryIds))
        return affected
    }

    // MARK: - 内部：用户删除过的名称

    static func tombstoneKey(_ name: String) -> String {
        SHA256.hash(data: Data(PersonName.key(name).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func isTombstoned(_ key: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person_tombstone WHERE name_key = ?)", arguments: [key]) ?? false
    }

    // MARK: - 来源失效之后

    /// 用户删除了一段时间之后：一份档案的全部来源证据都被用户删除、名下也没有任何关联的记忆时，把档案一并删除——
    /// 它只来自被删掉的内容。用户创建或修改过的档案不动；还有别的来源或关联记忆的保留。返回被删除的档案（标识与名称）。
    static func removeUnsupportedPeople(_ candidates: Set<String>, in db: Database) throws -> [ErasePreview.Item] {
        var removed: [ErasePreview.Item] = []
        for candidate in candidates.sorted() {
            guard let row = try personRow(resolving: candidate, in: db), personProtectionReason(row) == nil else { continue }
            let id: String = row["id"]
            let family = try familyIds(of: id, in: db)
            let sources = try Row.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) AS total, COALESCE(SUM(state = 'source_deleted'), 0) AS gone FROM person_source
                    WHERE person_id IN (\(placeholders(family.count)))
                    """,
                arguments: StatementArguments(family)
            )
            guard let sources, (sources["total"] as Int) > 0, (sources["total"] as Int) == (sources["gone"] as Int),
                  try linkedMemoryRows(of: id, in: db).isEmpty
            else { continue }
            removed.append(ErasePreview.Item(id: id, text: row["display_name"]))
            try deletePersonRows(id: id, in: db)
        }
        return removed
    }
}
