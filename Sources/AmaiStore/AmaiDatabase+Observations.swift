import AmaiCore
import CryptoKit
import Foundation
import GRDB

extension AmaiDatabase {
    // MARK: - 写入

    /// 写入一次感知。整个批次在一个事务里：要么全部写入，要么都不写。
    /// 按批次标识幂等；落在已删除时间段内的批次被丢弃。
    ///
    /// 采集路径一律经 `write(_: SealedBatch, origin:)`（已封装的批次）进来；这个入口只留给同一个包里直接构造写入结构的
    /// 合成数据（预览、评测、测试），所以是 `package`。
    package func write(_ capture: CaptureWrite) async throws -> WriteOutcome {
        // 哈希与检索词都在事务外算好，写锁只用来写。
        let prepared = capture.observations.map(PreparedObservation.init)
        return try await writer.write { db in
            let time = capture.wallTime.timeIntervalSince1970
            if try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM tombstone WHERE start_time <= ? AND end_time >= ?)", arguments: [time, time]
            ) == true {
                return .tombstoned
            }
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM capture WHERE id = ?)", arguments: [capture.id]) == true {
                return .duplicate
            }
            try db.execute(
                sql: """
                    INSERT INTO capture (id, wall_time, mono_time, trigger_kind, trigger_detail, idle_seconds, key_idle_seconds, skip_reason, origin)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    capture.id, time, Int64(bitPattern: capture.monoTime), capture.triggerKind, capture.triggerDetail,
                    capture.idleSeconds, capture.keyIdleSeconds, capture.skipReason, capture.origin,
                ]
            )
            var newBlocks = 0
            for item in prepared {
                let contextId = try Self.contextId(for: item, in: db)
                let contentId = try Self.contentId(
                    kind: "ocr", blocks: item.blocks, hash: item.contentHash, contextId: contextId,
                    truncated: item.observation.truncated, redactionCount: item.observation.redactionCount,
                    time: time, newBlocks: &newBlocks, in: db
                )
                let axContentId = try Self.contentId(
                    kind: "ax", blocks: item.axBlocks, hash: item.axContentHash, contextId: contextId,
                    truncated: item.observation.axTruncated, redactionCount: item.observation.axRedactionCount,
                    time: time, newBlocks: &newBlocks, in: db
                )
                let o = item.observation
                try db.execute(
                    sql: """
                        INSERT INTO observation (
                            id, capture_id, wall_time, scope, context_id, display_id, window_id,
                            is_focused, text_content_id, ocr_state, raw_ref, redaction_version,
                            x, y, w, h, z_order, layer, visible_fraction, ax_content_id, ax_state, ax_focus_role, ax_focus_ordinal
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        o.id, capture.id, time, o.scope, contextId, o.displayId.map { Int64($0) }, o.windowId.map { Int64($0) },
                        o.isFocused, contentId, Self.storedOCRState(o), o.rawRef, o.redactionVersion,
                        o.frame.map { Double($0.minX) }, o.frame.map { Double($0.minY) },
                        o.frame.map { Double($0.width) }, o.frame.map { Double($0.height) },
                        o.zOrder, o.layer, o.visibleFraction, axContentId, o.axState,
                        o.axFocus?.role, axContentId == nil ? nil : o.axFocus?.blockOrdinal,
                    ]
                )
                if o.ocrState == Self.deferredState, let deferred = o.deferred {
                    try Self.insertDeferred(deferred, observationId: o.id, wallTime: time, in: db)
                }
            }
            return .written(observations: prepared.count, newBlocks: newBlocks)
        }
    }

    /// 取得（或新建）一次提取的结果（`kind`：`ocr` 或 `ax`）。没有内容块时返回 nil。
    /// 逐块去重：画面只变了几行时，其余的行复用已有的块，连同它们的等级。
    static func contentId(
        kind: String, blocks: [PreparedObservation.Block], hash: Data, contextId: Int64,
        truncated: Bool, redactionCount: Int, time: Double, newBlocks: inout Int, in db: Database
    ) throws -> Int64? {
        guard !blocks.isEmpty else { return nil }
        if let existing = try Int64.fetchOne(
            db, sql: "SELECT id FROM content WHERE context_id = ? AND kind = ? AND hash = ?", arguments: [contextId, kind, hash]
        ) {
            return existing
        }
        var blockIds: [Int64] = []
        for block in blocks {
            if let existing = try Int64.fetchOne(
                db, sql: "SELECT id FROM block WHERE context_id = ? AND hash = ?", arguments: [contextId, block.hash]
            ) {
                blockIds.append(existing)
                continue
            }
            let b = block.write
            // 没有声明经过本地 L4 检测的块按 L4 保存：没检查过的内容不给任何模型（见 `BlockWrite.cloudCheck`）。
            let privacy = b.cloudCheck == nil ? Self.uncheckedVerdict : b.privacy
            try db.execute(
                sql: """
                    INSERT INTO block (context_id, kind, hash, text, x, y, w, h, confidence, privacy_level, privacy_basis, cloud_check, role)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    contextId, b.kind, block.hash, b.text,
                    b.box.map { Self.stored($0.x) }, b.box.map { Self.stored($0.y) },
                    b.box.map { Self.stored($0.width) }, b.box.map { Self.stored($0.height) },
                    b.confidence.map { Int(($0 * 100).rounded()) }, privacy?.level?.rawValue, privacy?.basis.storageValue,
                    b.cloudCheck ?? Self.uncheckedMarker, b.role,
                ]
            )
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO block_fts (rowid, terms) VALUES (?, ?)", arguments: [id, block.terms])
            blockIds.append(id)
            newBlocks += 1
        }
        try db.execute(
            sql: """
                INSERT INTO content (context_id, kind, hash, block_count, bytes, layout_complete, truncated, redaction_count, first_seen)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                contextId, kind, hash, blockIds.count, blocks.reduce(0) { $0 + $1.write.text.utf8.count },
                blocks.allSatisfy { $0.write.box != nil }, truncated, redactionCount, time,
            ]
        )
        let id = db.lastInsertedRowID
        for (ordinal, blockId) in blockIds.enumerated() {
            try db.execute(
                sql: "INSERT INTO content_block (content_id, ordinal, block_id) VALUES (?, ?, ?)",
                arguments: [id, ordinal, blockId]
            )
        }
        return id
    }

    /// 取得（或新建）这组窗口元数据。已存在时保留它原有的等级：那可能是用户设定的。
    private static func contextId(for item: PreparedObservation, in db: Database) throws -> Int64 {
        if let existing = try Int64.fetchOne(db, sql: "SELECT id FROM context WHERE hash = ?", arguments: [item.contextHash]) {
            return existing
        }
        let c = item.observation.context
        // 标题是内容：没有声明经过本地 L4 检测时按 L4 保存。"用了哪个应用"不属于 L4 检测的对象。
        let title = c.windowTitle == nil ? nil : (c.cloudCheck == nil ? Self.uncheckedVerdict : c.titlePrivacy)
        try db.execute(
            sql: """
                INSERT INTO context (hash, app_name, bundle_id, window_title, app_level, app_basis, title_level, title_basis, cloud_check)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                item.contextHash, c.appName, c.bundleId, c.windowTitle,
                c.appPrivacy?.level?.rawValue, c.appPrivacy?.basis.storageValue,
                title?.level?.rawValue, title?.basis.storageValue, c.cloudCheck ?? Self.uncheckedMarker,
            ]
        )
        return db.lastInsertedRowID
    }

    /// `cloud_check` 里表示"没有做过本地 L4 检测"的取值。
    static let uncheckedMarker = "unchecked"
    /// 没检测过的内容保存成的等级：L4，由来标成本地检测（之后的重新检查可以把它放开）。
    static let uncheckedVerdict = PrivacyVerdict(level: .cloudProhibited, basis: .cloudCheck(version: uncheckedMarker))

    struct PreparedObservation: Sendable {
        struct Block: Sendable {
            let write: BlockWrite
            let hash: Data
            let terms: String
        }

        let observation: ObservationWrite
        let contextHash: Data
        let blocks: [Block]
        let contentHash: Data
        let axBlocks: [Block]
        let axContentHash: Data

        init(_ observation: ObservationWrite) {
            self.observation = observation
            let c = observation.context
            contextHash = AmaiDatabase.contentHash([c.bundleId ?? "", c.appName ?? "", c.windowTitle ?? ""].joined(separator: "\u{1F}"))
            blocks = Self.prepare(observation.blocks)
            contentHash = AmaiDatabase.contentHash(blocks.map { $0.hash.base64EncodedString() }.joined(separator: ","))
            axBlocks = Self.prepare(observation.axBlocks)
            axContentHash = AmaiDatabase.contentHash(axBlocks.map { $0.hash.base64EncodedString() }.joined(separator: ","))
        }

        static func prepare(_ blocks: [BlockWrite]?) -> [Block] {
            (blocks ?? []).filter { !$0.text.isEmpty }.map { block in
                // 位置进入哈希：同一行文字换了位置是另一个块，保存的坐标因此对引用它的每一条感知数据都成立
                //（按权限遮挡图像时依赖这一点）。量化到千分之一，容忍识别器的亚像素抖动。
                let box = block.box.map { b in
                    [b.x, b.y, b.width, b.height].map { String(Int(($0 * 1000).rounded())) }.joined(separator: ",")
                } ?? "-"
                // 角色同样进入哈希（没有角色时与之前的写法相同）：块上保存的角色因此对引用它的每条感知数据都成立。
                var parts = [block.kind, block.text, box]
                if let role = block.role { parts.append(role) }
                return Block(
                    write: block,
                    hash: AmaiDatabase.contentHash(parts.joined(separator: "\u{1F}"), bytes: 12),
                    terms: SearchTerms.indexTerms(block.text).joined(separator: " ")
                )
            }
        }
    }

    /// 内容寻址用的哈希：SHA-256 的前若干字节。输入必须是脱敏后的内容。
    /// 内容块用 12 字节（唯一性只在一个上下文之内，96 位足够），其余用 16 字节。
    static func contentHash(_ text: String, bytes: Int = 16) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)).prefix(bytes))
    }

    /// 坐标的存储单位：万分之一。
    static let coordinateScale = 10_000.0

    static func stored(_ value: Double) -> Int {
        Int((value * coordinateScale).rounded())
    }

    // MARK: - 检索

    /// 同一份内容的两次出现相隔多久以内算"连续"（秒）。采集的定时兜底最长是 60 秒乘以省电系数 3，留出余量。
    static let mergeGap: TimeInterval = 300

    /// 按时间、应用、窗口标题、关键词、触发原因的任意组合检索。结果按末次出现时间从新到旧。
    ///
    /// 逐块过滤：只有访问主体有权看到的内容块参与匹配与摘录；看不到的应用与标题既不返回，也不参与匹配；
    /// 一条感知数据里没有任何可见内容时整条不返回。外部主体没有授权时抛 `StoreError.accessDenied`，而不是返回空结果。
    public func searchObservations(_ query: ObservationQuery, as principal: AccessPrincipal) async throws -> [ObservationHit] {
        guard query.limit > 0 else { return [] }
        let phrases: [[String]]
        if let keywords = query.keywords?.trimmingCharacters(in: .whitespacesAndNewlines), !keywords.isEmpty {
            phrases = SearchTerms.queryPhrases(keywords)
            // 关键词全是停用词或符号：没有可检索的词，返回空，而不是退化成不带关键词的查询。
            if phrases.isEmpty { return [] }
        } else {
            phrases = []
        }
        let needles = phrases.map { $0.count == 1 ? $0[0] : Self.joinedPhrase($0) }
        return try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: .observation, in: db)
            let block = visibility.condition("b.privacy_level")
            let app = visibility.condition("x.app_level")
            let title = visibility.condition("x.title_level")
            var conditions: [String] = []
            // SELECT 里的占位符在 WHERE 之前出现，实参也按这个顺序排：先 select，后 where。
            var selectArguments = StatementArguments()
            var arguments = StatementArguments()
            // 分组用的"内容"：这个主体看不到其中任何一块时按没有内容处理。
            // 否则内容全隐藏、只有应用可见的数据会按每份不同的隐藏内容各成一条，外部主体能从条数与时间看出隐藏内容的变化。
            // 有文字识别的内容时以它为准（画面相同就是同一份）；只有辅助功能的内容时用后者（取负，不与前者的 id 相撞）。
            var groupContent = "COALESCE(o.text_content_id, -o.ax_content_id)"
            if visibility != .everything {
                func visibleContent(_ column: String) -> String {
                    """
                    EXISTS (SELECT 1 FROM content_block cb JOIN block b ON b.id = cb.block_id
                            WHERE cb.content_id = o.\(column) AND \(block.sql))
                    """
                }
                let visibleText = visibleContent("text_content_id"), visibleAX = visibleContent("ax_content_id")
                groupContent = "CASE WHEN \(visibleText) THEN o.text_content_id WHEN \(visibleAX) THEN -o.ax_content_id END"
                selectArguments += block.arguments + block.arguments
                // 至少有一样东西可见：某个内容块，或"用了哪个应用"，或标题。
                conditions.append("(\(visibleText) OR \(visibleAX) OR \(app.sql) OR (x.window_title IS NOT NULL AND \(title.sql)))")
                arguments += block.arguments + block.arguments + app.arguments + title.arguments
            }
            if let from = query.from {
                conditions.append("o.wall_time >= ?")
                arguments += [from.timeIntervalSince1970]
            }
            if let to = query.to {
                conditions.append("o.wall_time <= ?")
                arguments += [to.timeIntervalSince1970]
            }
            if !query.bundleIds.isEmpty {
                conditions.append("x.bundle_id IN (\(query.bundleIds.map { _ in "?" }.joined(separator: ", "))) AND \(app.sql)")
                arguments += StatementArguments(query.bundleIds) + app.arguments
            }
            if let name = query.appName, !name.isEmpty {
                conditions.append("x.app_name LIKE ? ESCAPE '\\' AND \(app.sql)")
                arguments += [Self.likePattern(name)] + app.arguments
            }
            if let text = query.windowTitle, !text.isEmpty {
                conditions.append("x.window_title LIKE ? ESCAPE '\\' AND \(title.sql)")
                arguments += [Self.likePattern(text)] + title.arguments
            }
            if let trigger = query.triggerKind, !trigger.isEmpty {
                conditions.append("o.capture_id IN (SELECT id FROM capture WHERE trigger_kind = ?)")
                arguments += [trigger]
            }
            if !phrases.isEmpty {
                // 每个短语都要命中这条感知数据里某个**可见的**块（并集时任意一个短语命中即可）。
                // 文字识别与辅助功能两份内容都算：一个短语在哪一份里命中都可以。
                let matching = """
                    (SELECT cb.content_id FROM content_block cb JOIN block b ON b.id = cb.block_id
                     WHERE b.id IN (SELECT rowid FROM block_fts WHERE block_fts MATCH ?) AND \(block.sql))
                    """
                let perPhrase = phrases.map { _ in "(o.text_content_id IN \(matching) OR o.ax_content_id IN \(matching))" }
                conditions.append("(" + perPhrase.joined(separator: query.match == .all ? " AND " : " OR ") + ")")
                for phrase in phrases {
                    let expression: StatementArguments = [Self.matchExpression([phrase], match: .all)]
                    arguments += expression + block.arguments + expression + block.arguments
                }
            }
            arguments += [query.limit, max(0, query.offset)]
            // 同一份内容在同一个上下文里**连续**出现时合并成一条（画面不变时每次感知都有一行）。
            // 相隔超过 `mergeGap` 的两次出现是两条：上午和下午各看了一眼同一个页面，不能合成"从上午到下午"。
            let key = "group_content, context_id, scope"
            let rows = try Row.fetchAll(
                db,
                sql: """
                    WITH filtered AS (
                        SELECT o.id, o.scope, o.context_id, o.wall_time, o.text_content_id, o.ax_content_id, \(groupContent) AS group_content,
                               x.app_name, x.bundle_id, x.window_title, x.app_level, x.title_level
                        FROM observation o JOIN context x ON x.id = o.context_id
                        \(conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND "))
                    ), marked AS (
                        SELECT *, CASE WHEN wall_time - LAG(wall_time) OVER (PARTITION BY \(key) ORDER BY wall_time, id) > \(Int(Self.mergeGap))
                                       THEN 1 ELSE 0 END AS starts_run
                        FROM filtered
                    ), runs AS (
                        SELECT *, SUM(starts_run) OVER (PARTITION BY \(key) ORDER BY wall_time, id ROWS UNBOUNDED PRECEDING) AS run
                        FROM marked
                    ), grouped AS (
                        SELECT *, MIN(wall_time) OVER g AS first_seen, MAX(wall_time) OVER g AS last_seen, COUNT(*) OVER g AS n,
                               ROW_NUMBER() OVER (PARTITION BY \(key), run ORDER BY wall_time DESC, id) AS position
                        FROM runs
                        WINDOW g AS (PARTITION BY \(key), run)
                    )
                    SELECT * FROM grouped WHERE position = 1
                    ORDER BY last_seen DESC, id
                    LIMIT ? OFFSET ?
                    """,
                arguments: selectArguments + arguments
            )
            return try rows.map { row in
                var excerpt = ""
                var visibleBytes = 0
                var hidden = false
                var disclosure = Disclosure.nothing
                var visibleText: [String] = []
                if let contentId = row["text_content_id"] as Int64? {
                    let blocks = try Self.blocks(of: contentId, in: db)
                    let visible = blocks.filter { visibility.allows($0.privacyLevel?.rawValue) }
                    hidden = visible.count < blocks.count
                    visibleBytes = visible.reduce(0) { $0 + $1.text.utf8.count }
                    visibleText = visible.map(\.text)
                    // 摘录取自这些可见的块；按全部可见的块计，宁可偏高。
                    for block in visible { disclosure.include(block.privacyLevel) }
                }
                var visibleAX: [String] = []
                if let contentId = row["ax_content_id"] as Int64? {
                    let blocks = try Self.blocks(of: contentId, in: db)
                    let visible = blocks.filter { visibility.allows($0.privacyLevel?.rawValue) }
                    hidden = hidden || visible.count < blocks.count
                    visibleBytes += visible.reduce(0) { $0 + $1.text.utf8.count }
                    visibleAX = visible.map(\.text)
                    for block in visible { disclosure.include(block.privacyLevel) }
                }
                // 摘录优先取文字识别的内容（用户看到的画面）；关键词只在辅助功能的内容里命中、或没有识别内容时才取后者。
                let matchesText = needles.isEmpty || visibleText.contains { line in
                    needles.contains { line.range(of: $0, options: [.caseInsensitive, .widthInsensitive]) != nil }
                }
                excerpt = Self.excerpt(visibleText.isEmpty || !matchesText && !visibleAX.isEmpty ? visibleAX : visibleText, needles: needles)
                let appVisible = visibility.allows(row["app_level"])
                let titleVisible = visibility.allows(row["title_level"])
                let titleText: String? = row["window_title"]
                if appVisible, (row["app_name"] as String?) != nil || (row["bundle_id"] as String?) != nil {
                    disclosure.include((row["app_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)))
                }
                if titleVisible, titleText != nil {
                    disclosure.include((row["title_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)))
                }
                return ObservationHit(
                    id: row["id"],
                    firstSeen: Date(timeIntervalSince1970: row["first_seen"]),
                    lastSeen: Date(timeIntervalSince1970: row["last_seen"]),
                    count: row["n"],
                    scope: row["scope"],
                    appName: appVisible ? row["app_name"] : nil,
                    bundleId: appVisible ? row["bundle_id"] : nil,
                    windowTitle: titleVisible ? titleText : nil,
                    excerpt: excerpt,
                    visibleBytes: visibleBytes,
                    isPartial: hidden || !appVisible || (titleText != nil && !titleVisible),
                    disclosure: disclosure
                )
            }
        }
    }

    /// 读取一条感知数据。只返回访问主体有权看到的内容块与字段；
    /// 不存在、或没有任何可见内容时返回 nil（两种情况对调用方不可区分）。
    public func observation(id: String, as principal: AccessPrincipal) async throws -> ObservationDetail? {
        try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: .observation, in: db)
            // 短标识（唯一前缀，见 `shortObservationIds`）与完整标识等价。
            guard let id = try Self.resolveObservationId(id, in: db) else { return nil }
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT o.*, c.trigger_kind, c.idle_seconds, c.key_idle_seconds,
                           x.app_name, x.bundle_id, x.window_title, x.app_level, x.title_level,
                           t.redaction_count, t.truncated, a.truncated AS ax_truncated
                    FROM observation o
                    JOIN capture c ON c.id = o.capture_id
                    JOIN context x ON x.id = o.context_id
                    LEFT JOIN content t ON t.id = o.text_content_id
                    LEFT JOIN content a ON a.id = o.ax_content_id
                    WHERE o.id = ?
                    """,
                arguments: [id]
            ) else { return nil }
            let all = try (row["text_content_id"] as Int64?).map { try Self.blocks(of: $0, in: db) } ?? []
            let visible = all.filter { visibility.allows($0.privacyLevel?.rawValue) }
            let allAX = try (row["ax_content_id"] as Int64?).map { try Self.blocks(of: $0, in: db) } ?? []
            let visibleAX = allAX.filter { visibility.allows($0.privacyLevel?.rawValue) }
            let appVisible = visibility.allows(row["app_level"])
            let titleText: String? = row["window_title"]
            let titleVisible = titleText != nil && visibility.allows(row["title_level"])
            guard !visible.isEmpty || !visibleAX.isEmpty || appVisible || titleVisible else { return nil }
            var disclosure = Disclosure.nothing
            for block in visible + visibleAX { disclosure.include(block.privacyLevel) }
            var frame: CGRect?
            if let x = row["x"] as Double?, let y = row["y"] as Double?, let w = row["w"] as Double?, let h = row["h"] as Double? {
                frame = CGRect(x: x, y: y, width: w, height: h)
            }
            if appVisible, (row["app_name"] as String?) != nil || (row["bundle_id"] as String?) != nil {
                disclosure.include((row["app_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)))
            }
            if titleVisible { disclosure.include((row["title_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:))) }
            return ObservationDetail(
                id: row["id"],
                captureId: row["capture_id"],
                wallTime: Date(timeIntervalSince1970: row["wall_time"]),
                triggerKind: row["trigger_kind"],
                idleSeconds: row["idle_seconds"],
                keyIdleSeconds: row["key_idle_seconds"],
                axFocus: Self.focus(role: row["ax_focus_role"], ordinal: row["ax_focus_ordinal"], blocks: allAX, visibility: visibility),
                scope: row["scope"],
                displayId: (row["display_id"] as Int64?).map { UInt32(truncatingIfNeeded: $0) },
                windowId: (row["window_id"] as Int64?).map { UInt32(truncatingIfNeeded: $0) },
                appName: appVisible ? row["app_name"] : nil,
                bundleId: appVisible ? row["bundle_id"] : nil,
                windowTitle: titleVisible ? titleText : nil,
                appPrivacyLevel: appVisible ? (row["app_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)) : nil,
                titlePrivacyLevel: titleVisible ? (row["title_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)) : nil,
                isFocused: row["is_focused"],
                ocrState: row["ocr_state"],
                blocks: visible,
                axState: row["ax_state"],
                axBlocks: visibleAX,
                axTruncated: row["ax_truncated"] ?? false,
                frame: frame,
                zOrder: row["z_order"],
                layer: row["layer"],
                visibleFraction: row["visible_fraction"],
                isPartial: visible.count < all.count || visibleAX.count < allAX.count || !appVisible || (titleText != nil && !titleVisible),
                // 脱敏了几处是整份内容的统计：只给用户本人。别的主体可能看不到其中任何一块，不该知道这屏上有几处凭据。
                redactionCount: principal == .owner ? (row["redaction_count"] ?? 0) : 0,
                truncated: row["truncated"] ?? false,
                rawRef: principal == .owner ? row["raw_ref"] : nil,
                redactionVersion: row["redaction_version"],
                disclosure: disclosure
            )
        }
    }

    /// 焦点元素：角色本身不含内容，随整条感知数据给出；它的内容块只在访问主体可见时给出标识。
    static func focus(role: String?, ordinal: Int?, blocks: [ObservationBlock], visibility: Visibility) -> ObservationFocus? {
        guard let role else { return nil }
        guard let ordinal else { return ObservationFocus(role: role, blockId: nil, isEmpty: true) }
        guard blocks.indices.contains(ordinal), visibility.allows(blocks[ordinal].privacyLevel?.rawValue) else {
            return ObservationFocus(role: role, blockId: nil, isEmpty: false)
        }
        return ObservationFocus(role: role, blockId: blocks[ordinal].id, isEmpty: false)
    }

    /// 一份内容的全部内容块，按阅读顺序。调用方负责按访问主体过滤。
    static func blocks(of contentId: Int64, in db: Database) throws -> [ObservationBlock] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT b.* FROM content_block cb JOIN block b ON b.id = cb.block_id
                WHERE cb.content_id = ? ORDER BY cb.ordinal
                """,
            arguments: [contentId]
        ).map { row in
            var box: OCRBox?
            if let x = row["x"] as Int?, let y = row["y"] as Int?, let w = row["w"] as Int?, let h = row["h"] as Int? {
                box = OCRBox(
                    x: Double(x) / coordinateScale, y: Double(y) / coordinateScale,
                    width: Double(w) / coordinateScale, height: Double(h) / coordinateScale
                )
            }
            return ObservationBlock(
                id: row["id"], kind: row["kind"], text: row["text"], box: box,
                confidence: (row["confidence"] as Int?).map { Float($0) / 100 },
                privacyLevel: (row["privacy_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)),
                privacyBasis: (row["privacy_basis"] as String?).flatMap(PrivacyBasis.init(storageValue:)),
                role: row["role"]
            )
        }
    }

    // MARK: - 查询构造

    /// 关键词对应的全文检索表达式；没有可检索的词时为 nil。供检索对照实验（`amai-store fts-eval`）使用同一套查询构造。
    public static func fullTextExpression(for keywords: String, match: ObservationQuery.Match = .all) -> String? {
        let phrases = SearchTerms.queryPhrases(keywords)
        return phrases.isEmpty ? nil : matchExpression(phrases, match: match)
    }

    /// FTS5 的 MATCH 表达式：每个短语用引号括起来（短语内的词必须相邻），短语之间 AND 或 OR。
    /// 单个汉字的查询用前缀匹配：索引里汉字是两字一组的，单字只能命中以它开头的那一组。
    static func matchExpression(_ phrases: [[String]], match: ObservationQuery.Match) -> String {
        phrases.map { phrase -> String in
            let quoted = "\"" + phrase.map { $0.replacingOccurrences(of: "\"", with: "\"\"") }.joined(separator: " ") + "\""
            if phrase.count == 1, phrase[0].count == 1, phrase[0].unicodeScalars.allSatisfy({ $0.value >= 0x2E80 }) {
                return quoted + "*"
            }
            return quoted
        }.joined(separator: match == .all ? " AND " : " OR ")
    }

    /// 相邻的 bigram 还原成原来的那段字（"酒店" "店预" "预订" → "酒店预订"），用来在原文里定位摘录。
    static func joinedPhrase(_ phrase: [String]) -> String {
        guard var result = phrase.first else { return "" }
        for term in phrase.dropFirst() {
            result += term.dropFirst(max(0, term.count - 1))
        }
        return result
    }

    static func likePattern(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return "%\(escaped)%"
    }

    /// 由**可见的**内容块拼出摘录：命中的那一块居中，前后各带相邻的块，总长有上限。没有命中位置时取开头。
    static func excerpt(_ lines: [String], needles: [String], limit: Int = 200) -> String {
        guard !lines.isEmpty else { return "" }
        var center = 0
        search: for needle in needles {
            for (index, line) in lines.enumerated() where line.range(of: needle, options: [.caseInsensitive, .widthInsensitive]) != nil {
                center = index
                break search
            }
        }
        var lower = center, upper = center
        var length = lines[center].count
        while length < limit, lower > 0 || upper < lines.count - 1 {
            if upper < lines.count - 1 {
                upper += 1
                length += lines[upper].count + 3
            }
            if length < limit, lower > 0, !needles.isEmpty {
                lower -= 1
                length += lines[lower].count + 3
            }
            if needles.isEmpty, upper == lines.count - 1 { break }
        }
        var result = lines[lower...upper].joined(separator: " ⏎ ")
        if result.count > limit {
            // 命中的块本身很长：以命中位置为中心截取。
            if let needle = needles.first(where: { result.range(of: $0, options: [.caseInsensitive, .widthInsensitive]) != nil }),
               let range = result.range(of: needle, options: [.caseInsensitive, .widthInsensitive]) {
                let start = result.index(range.lowerBound, offsetBy: -limit / 2, limitedBy: result.startIndex) ?? result.startIndex
                let end = result.index(start, offsetBy: limit, limitedBy: result.endIndex) ?? result.endIndex
                result = (start > result.startIndex ? "…" : "") + String(result[start..<end]) + (end < result.endIndex ? "…" : "")
            } else {
                result = String(result.prefix(limit)) + "…"
            }
        } else {
            if lower > 0 { result = "…" + result }
            if upper < lines.count - 1 { result += "…" }
        }
        return result
    }
}
