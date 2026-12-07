import AmaiCore
import Foundation
import GRDB

extension AmaiDatabase {
    // MARK: - 写入

    /// 给一条活动或记忆补充来源关联。任何写入者都可以（包括给受用户修改保护的记忆补充来源的 Agent）。
    /// 不校验写入者能否读到终点：引用一个它读不到的证据只会让这条派生数据的等级升高（例如变成 L4），不会泄露内容。
    ///
    /// 写入时校验方向与终点：方向不允许时抛 `StoreError.invalidWrite`，终点不存在时抛 `StoreError.linkTargetMissing`
    /// 并指出是哪一个——Agent 因此无法引用已被删除的内容。一批关联在一个事务里，有一条不合法就都不写。
    /// 同一对起点与终点只有一行：重复写入不产生新行，`coverage` 可以升为 `key`，反过来不会降。
    /// 返回新增或升级的关联数；起点的等级是继承的时，随之重新计算并继续传播。
    @discardableResult
    public func addLinks(
        from source: DerivedRef, _ links: [LinkWrite], by author: WriteAuthor, now: Date = Date()
    ) async throws -> Int {
        try Self.validate(author)
        guard !links.isEmpty else { return 0 }
        return try await writer.write { db in
            let source = try Self.writableSource(source, in: db)
            let changed = try Self.insertLinks(links, from: source, by: author, now: now, in: db)
            if changed > 0 { try Self.refreshPrivacy(of: source, in: db) }
            return changed
        }
    }

    /// 关联的起点必须存在；被合并掉的记忆不能再作为起点（说明里给出去向）。
    private static func writableSource(_ source: DerivedRef, in db: Database) throws -> DerivedRef {
        switch source {
        case .activity(let raw):
            guard let id = canonicalActivityId(raw),
                  try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM activity WHERE id = ?)", arguments: [id]) == true
            else { throw StoreError.notFound(kind: "activity", id: raw) }
            return .activity(id)
        case .memory(let id):
            _ = try writableMemory(id, in: db)
            return source
        }
    }

    /// 写入一批关联。调用方保证起点存在。返回新增、升级或恢复有效的关联数。
    @discardableResult
    static func insertLinks(
        _ links: [LinkWrite], from source: DerivedRef, by author: WriteAuthor, now: Date, in db: Database
    ) throws -> Int {
        var changed = 0
        for link in links {
            let target = try existingTarget(link.target, from: source, in: db)
            let key: StatementArguments = [source.kind, source.id, target.kind, target.storageId]
            let match = "from_kind = ? AND from_id = ? AND to_kind = ? AND to_id = ?"
            if let row = try Row.fetchOne(db, sql: "SELECT role, state FROM link WHERE \(match)", arguments: key) {
                let upgrade = link.role == .key && (row["role"] as String) != LinkRole.key.rawValue
                // 终点存在而关联标着失效：只会出现在一条活动被删除后又以同一个标识写回来时。
                let revive = (row["state"] as String) != LinkState.valid.rawValue
                guard upgrade || revive else { continue }
                try db.execute(
                    sql: "UPDATE link SET state = 'valid', role = CASE WHEN ? THEN 'key' ELSE role END WHERE \(match)",
                    arguments: [upgrade] + key
                )
            } else {
                try db.execute(
                    sql: """
                        INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at)
                        VALUES (?, ?, ?, ?, ?, 'valid', ?, ?)
                        """,
                    arguments: key + [link.role.rawValue, author.storageValue, now.timeIntervalSince1970]
                )
            }
            changed += 1
        }
        return changed
    }

    /// 校验方向与终点是否存在；返回规范化后的终点。
    private static func existingTarget(_ target: EvidenceTarget, from source: DerivedRef, in db: Database) throws -> EvidenceTarget {
        func exists(_ sql: String, _ argument: any DatabaseValueConvertible) throws -> Bool {
            try Bool.fetchOne(db, sql: "SELECT EXISTS(\(sql))", arguments: [argument]) ?? false
        }
        switch target {
        case .activity(let raw):
            if case .activity = source {
                throw StoreError.invalidWrite(
                    "an activity cannot cite another activity; allowed links are memory → activity, memory → observation / block, activity → observation / block"
                )
            }
            guard let id = canonicalActivityId(raw), try exists("SELECT 1 FROM activity WHERE id = ?", id) else {
                throw StoreError.linkTargetMissing(kind: target.kind, id: raw)
            }
            return .activity(id)
        case .observation(let id):
            guard try exists("SELECT 1 FROM observation WHERE id = ?", id) else {
                throw StoreError.linkTargetMissing(kind: target.kind, id: id)
            }
        case .block(let id):
            guard try exists("SELECT 1 FROM block WHERE id = ?", id) else {
                throw StoreError.linkTargetMissing(kind: target.kind, id: String(id))
            }
        }
        return target
    }

    // MARK: - 查询

    /// 一条记忆或活动的证据。
    ///
    /// 按访问主体过滤：这个主体看不到的活动、感知数据、内容块不返回（感知数据的判定与 `observation(id:as:)` 相同：
    /// 至少有一个可见的内容块或字段）。对 Amai 自己的引擎（本机或云端）来说，看不到的只有 L4；
    /// 对下游 Agent 来说，还包括没有授权的范围、超过上限的、未分类的。
    ///
    /// 终点已被删除或过期的关联、以及没有返回的条数（`hiddenCount`）只给用户本人与 Amai 自己的引擎，不给下游 Agent。
    /// 两者都只是标识、状态与数量，不含内容：引擎需要知道一条记忆的证据是否还在、是否有它读不到的部分；
    /// 下游 Agent 不需要知道还有多少它看不到的东西，失效关联的终点也已经无从核对等级。
    ///
    /// 起点不存在、或这个主体看不到它时返回 nil；没有授权（下游 Agent 在起点所在的范围、云端引擎的引擎授权）时
    /// 抛 `StoreError.accessDenied`。传入被合并掉的记忆时，返回保留的那条的证据。
    public func evidence(of source: DerivedRef, as principal: AccessPrincipal) async throws -> EvidenceList? {
        try await writer.read { db in
            guard let source = try Self.visibleSource(source, as: principal, in: db) else { return nil }
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT to_kind, to_id, role, state, created_by, created_at FROM link
                    WHERE from_kind = ? AND from_id = ?
                    ORDER BY role = 'key' DESC, created_at, to_kind, to_id
                    """,
                arguments: [source.kind, source.id]
            )
            let visible = try Self.visibleTargets(of: source, as: principal, in: db)
            var links: [EvidenceLink] = []
            for row in rows {
                guard let target = EvidenceTarget(kind: row["to_kind"], storageId: row["to_id"]),
                      let role = LinkRole(rawValue: row["role"]), let state = LinkState(rawValue: row["state"])
                else { continue }
                // 失效的关联没有可以核对等级的终点，不交给下游 Agent。
                let allowed = state == .valid ? (visible?.contains(target) ?? true) : !principal.isDownstream
                guard allowed else { continue }
                links.append(EvidenceLink(
                    target: target, role: role, state: state, createdBy: row["created_by"],
                    createdAt: Date(timeIntervalSince1970: row["created_at"])
                ))
            }
            return EvidenceList(links: links, hiddenCount: principal.isDownstream ? nil : rows.count - links.count)
        }
    }

    /// 反向查询：某条感知数据、内容块或活动被哪些活动与记忆引用。
    ///
    /// 只返回这个主体看得到的活动与记忆：引擎看得到 L4 之外的全部；下游 Agent 的活动按活动记录的授权、
    /// 记忆按各自分区的授权，且只有已分类的。查询一条感知数据时，指向它的某个内容块的关联也算。
    /// 失效的关联不返回给下游 Agent。
    /// 下游 Agent 在活动记录与所有记忆分区都没有授权、或云端引擎没有引擎授权时，抛 `StoreError.accessDenied`。
    public func references(to target: EvidenceTarget, as principal: AccessPrincipal) async throws -> [DerivedReference] {
        try await writer.read { db in
            var target = target
            if case .activity(let raw) = target { target = .activity(Self.canonicalActivityId(raw) ?? raw) }
            // 活动只会被记忆引用。
            var activityVisibility: Visibility?
            if case .activity = target {} else {
                activityVisibility = try Self.visibilityIfGranted(for: principal, scope: .activity, in: db)
            }
            let noActivityAccess = activityVisibility == nil
            let memoryVisibility = try Self.memoryVisibilities(
                for: principal, categories: Self.memoryCategories, orThrow: false, in: db
            )
            if noActivityAccess, memoryVisibility.isEmpty {
                // 一个能看的范围都没有：明确拒绝，而不是返回空结果。再判定一次，让错误里的范围与这类主体缺的授权一致
                //（下游 Agent 缺的是这个范围的授权，云端引擎缺的是引擎授权）。
                let scope: AccessScope
                if case .activity = target { scope = .memory(Self.memoryCategories[0]) } else { scope = .activity }
                _ = try Self.visibility(for: principal, scope: scope, in: db)
                throw StoreError.accessDenied(principal: principal.identifier, scope: scope.storageValue)
            }
            var condition = "(l.to_kind = ? AND l.to_id = ?)"
            var arguments: StatementArguments = [target.kind, target.storageId]
            if case .observation(let id) = target {
                condition += """
                     OR (l.to_kind = 'block' AND l.to_id IN (
                        SELECT CAST(cb.block_id AS TEXT) FROM observation o
                        JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
                        WHERE o.id = ?))
                    """
                arguments += [id]
            }
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT l.from_kind, l.from_id, l.to_kind, l.to_id, l.role, l.state, a.privacy_level AS level, NULL AS category
                    FROM link l JOIN activity a ON a.id = l.from_id WHERE l.from_kind = 'activity' AND (\(condition))
                    UNION ALL
                    SELECT l.from_kind, l.from_id, l.to_kind, l.to_id, l.role, l.state, m.privacy_level, m.category
                    FROM link l JOIN memory m ON m.id = l.from_id WHERE l.from_kind = 'memory' AND (\(condition))
                    ORDER BY 1, 2, 3, 4
                    """,
                arguments: arguments + arguments
            )
            return rows.compactMap { row -> DerivedReference? in
                guard let found = EvidenceTarget(kind: row["to_kind"], storageId: row["to_id"]),
                      let role = LinkRole(rawValue: row["role"]), let state = LinkState(rawValue: row["state"])
                else { return nil }
                if state != .valid, principal.isDownstream { return nil }
                let id: String = row["from_id"]
                let level: Int? = row["level"]
                if let category = row["category"] as String? {
                    guard memoryVisibility[category]?.allows(level) == true else { return nil }
                    return DerivedReference(source: .memory(id), target: found, role: role, state: state)
                }
                guard activityVisibility?.allows(level) == true else { return nil }
                return DerivedReference(source: .activity(id), target: found, role: role, state: state)
            }
        }
    }

    // MARK: - 可见范围

    /// 长期记忆的分区。
    public static let memoryCategories = ["general", "work", "goals", "social", "health", "finance"]

    /// 跨范围的查询用：没有授权（下游 Agent 在这个范围、云端引擎的引擎授权）时返回 nil——这个范围里什么都看不到——而不是抛错。
    static func visibilityIfGranted(for principal: AccessPrincipal, scope: AccessScope, in db: Database) throws -> Visibility? {
        do {
            return try visibility(for: principal, scope: scope, in: db)
        } catch StoreError.accessDenied {
            return nil
        }
    }

    /// 一个主体在若干记忆分区里各能看到什么。下游 Agent 没有授权的分区不在结果里；
    /// 一个都没有、且 `orThrow` 为真时抛 `StoreError.accessDenied`（下游 Agent 报第一个分区，云端引擎报引擎授权）。
    static func memoryVisibilities(
        for principal: AccessPrincipal, categories: [String], orThrow: Bool = true, in db: Database
    ) throws -> [String: Visibility] {
        var result: [String: Visibility] = [:]
        for category in categories {
            result[category] = try visibilityIfGranted(for: principal, scope: .memory(category), in: db)
        }
        if result.isEmpty, orThrow, let first = categories.first {
            // 再判定一次：抛出的就是这类主体在访问规则里应得的那个拒绝。
            _ = try visibility(for: principal, scope: .memory(first), in: db)
            throw StoreError.accessDenied(principal: principal.identifier, scope: AccessScope.memory(first).storageValue)
        }
        return result
    }

    /// 起点对这个主体是否可见；可见时返回规范化后的起点（被合并掉的记忆换成保留的那条）。
    private static func visibleSource(_ source: DerivedRef, as principal: AccessPrincipal, in db: Database) throws -> DerivedRef? {
        switch source {
        case .activity(let raw):
            let visibility = try visibility(for: principal, scope: .activity, in: db)
            guard let id = canonicalActivityId(raw),
                  let row = try Row.fetchOne(db, sql: "SELECT privacy_level FROM activity WHERE id = ?", arguments: [id]),
                  visibility.allows(row["privacy_level"])
            else { return nil }
            return .activity(id)
        case .memory(let id):
            guard let row = try memoryRow(resolving: id, in: db) else { return nil }
            let visibility = try visibility(for: principal, scope: .memory(row["category"]), in: db)
            guard visibility.allows(row["privacy_level"]) else { return nil }
            return .memory(row["id"])
        }
    }

    /// 一个起点的有效关联里，这个主体看得到的终点。用户本人返回 nil（全部可见）。
    private static func visibleTargets(of source: DerivedRef, as principal: AccessPrincipal, in db: Database) throws -> Set<EvidenceTarget>? {
        guard principal != .owner else { return nil }
        var visible = Set<EvidenceTarget>()
        let from: StatementArguments = [source.kind, source.id]
        if let visibility = try visibilityIfGranted(for: principal, scope: .activity, in: db) {
            let level = visibility.condition("a.privacy_level")
            let ids = try String.fetchAll(
                db,
                sql: """
                    SELECT l.to_id FROM link l JOIN activity a ON a.id = l.to_id
                    WHERE l.from_kind = ? AND l.from_id = ? AND l.to_kind = 'activity' AND l.state = 'valid' AND \(level.sql)
                    """,
                arguments: from + level.arguments
            )
            visible.formUnion(ids.map(EvidenceTarget.activity))
        }
        if let visibility = try visibilityIfGranted(for: principal, scope: .observation, in: db) {
            let block = visibility.condition("b.privacy_level")
            let app = visibility.condition("x.app_level")
            let title = visibility.condition("x.title_level")
            let blockIds = try Int64.fetchAll(
                db,
                sql: """
                    SELECT b.id FROM link l JOIN block b ON b.id = CAST(l.to_id AS INTEGER)
                    WHERE l.from_kind = ? AND l.from_id = ? AND l.to_kind = 'block' AND l.state = 'valid' AND \(block.sql)
                    """,
                arguments: from + block.arguments
            )
            visible.formUnion(blockIds.map(EvidenceTarget.block))
            // 与感知数据的读取同一条规则：至少有一个可见的内容块，或"用了哪个应用"可见，或标题可见。
            let observationIds = try String.fetchAll(
                db,
                sql: """
                    SELECT o.id FROM link l JOIN observation o ON o.id = l.to_id JOIN context x ON x.id = o.context_id
                    WHERE l.from_kind = ? AND l.from_id = ? AND l.to_kind = 'observation' AND l.state = 'valid'
                      AND (EXISTS (SELECT 1 FROM content_block cb JOIN block b ON b.id = cb.block_id
                                   WHERE cb.content_id IN (o.text_content_id, o.ax_content_id) AND \(block.sql))
                           OR \(app.sql) OR (x.window_title IS NOT NULL AND \(title.sql)))
                    """,
                arguments: from + block.arguments + app.arguments + title.arguments
            )
            visible.formUnion(observationIds.map(EvidenceTarget.observation))
        }
        return visible
    }

    // MARK: - 校验

    /// 写入者的标识要能与内置的三种区分开，也不能为空。
    static func validate(_ author: WriteAuthor) throws {
        switch author {
        case .user, .importer:
            return
        case .agent(let run):
            if run.isEmpty { throw StoreError.invalidWrite("agent run id is empty") }
        case .system(let name):
            if name.isEmpty || name == "user" || name == "import" || name.hasPrefix("agent:") {
                throw StoreError.invalidWrite("system author name is empty or collides with a built-in author")
            }
        }
    }

    /// yyyy-MM-dd。只检查形状，不检查日历上是否存在。
    static func isDay(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 10 else { return false }
        return scalars.enumerated().allSatisfy { index, scalar in
            index == 4 || index == 7 ? scalar == "-" : ("0"..."9").contains(scalar)
        }
    }

    /// SQLite 的文本绑定在第一个 NUL 处截断：含 NUL 的文字写进去会悄悄丢掉后半段，所以直接拒绝。
    static func rejectNUL(_ text: String?, field: String) throws {
        if let text, text.unicodeScalars.contains("\0") {
            throw StoreError.invalidWrite("\(field) contains a NUL character")
        }
    }

    static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        // 键排序：同样的内容总是同样的文本，可以直接比较。
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func decodeJSON<T: Decodable>(_ type: T.Type, from text: String?, default fallback: T) -> T {
        guard let text, let value = try? JSONDecoder().decode(type, from: Data(text.utf8)) else { return fallback }
        return value
    }

    /// 稳定标识：前缀加 8 位十六进制。与已有的行相撞时重新生成。
    static func newIdentifier(prefix: String, table: String, in db: Database) throws -> String {
        while true {
            let id = prefix + String(format: "%08x", UInt32.random(in: .min ... .max))
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE id = ?)", arguments: [id]) == false {
                return id
            }
        }
    }
}
