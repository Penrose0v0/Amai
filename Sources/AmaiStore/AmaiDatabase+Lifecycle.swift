import AmaiCore
import Foundation
import GRDB

extension AmaiDatabase {
    // MARK: - 删除与保留期限

    /// 用户主动删除：删掉时间段内的全部感知数据，并留下墓碑——进行中的写入在提交时比对，之后的回填也不会把这段时间写回来。
    /// 失去引用的内容块与全文索引一并删除；随后压实全文索引并截断 WAL，让被删内容不再留在文件里。
    ///
    /// 派生数据（方案 §4.7）：指向被删感知数据与内容块的来源关联置为 `source_deleted`；全部关键证据都被删除的活动与记忆
    /// 一并删除（连同历史版本），还有独立证据的保留。全部在同一个事务里；数量在返回值的 `derived` 里。
    @discardableResult
    public func erase(from start: Date, to end: Date, now: Date = Date()) async throws -> EraseOutcome {
        // 墓碑只覆盖过去：结束时间在未来的话，之后正常采集到的数据会被它一直丢掉，而且没有任何提示。
        let end = min(end, now)
        guard end >= start else { return EraseOutcome() }
        let outcome = try await writer.write { db in
            try db.execute(
                sql: "INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)",
                arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970, now.timeIntervalSince1970]
            )
            let erased = try Self.eraseCaptures(in: db, from: start.timeIntervalSince1970, to: end.timeIntervalSince1970)
            return EraseOutcome(report: erased.preview.report, derived: Self.derivedErasure(erased.preview, links: erased.links))
        }
        // 图像：行在上面的事务里随感知数据删除（触发器），文件在提交之后删（见 AmaiDatabase+ImageLifecycle.swift）。
        let imageResidue = try await removeTrashedImageFiles()
        // 即使这段时间的行早已被到期清理删掉，索引的旧段与 WAL 里仍可能留着它们的内容：用户主动删除时总是清一遍。
        try await scrubDeletedContent()
        // 有图像文件没能删掉：与日志里的残留一样，删除不算完成。
        if imageResidue > 0 { throw StoreError.residueNotCleared }
        if outcome.derived.deletedActivities + outcome.derived.deletedMemories > 0 {
            log.info("erase removed \(outcome.derived.deletedActivities) activities and \(outcome.derived.deletedMemories) memories left without key evidence")
        }
        return outcome
    }

    /// 删除一个时间段之前的预览：哪些活动与记忆将被一并删除，哪些将失去部分证据但保留。界面在用户确认前调用它。
    ///
    /// 与 `erase` 执行的是同一段代码，在事务里做完之后整个回滚：结果与实际删除一致，数据库不留任何改动（也不写墓碑）。
    /// 预览里有活动标题与记忆文字，只有用户本人可读。执行期间占用写锁。
    public func previewErase(from start: Date, to end: Date, as principal: AccessPrincipal) async throws -> ErasePreview {
        try Self.requireOwner(principal, scope: "erase_preview")
        return try await writer.writeWithoutTransaction { db in
            var preview = ErasePreview()
            try db.inTransaction {
                preview = try Self.eraseCaptures(in: db, from: start.timeIntervalSince1970, to: end.timeIntervalSince1970).preview
                return .rollback
            }
            return preview
        }
    }

    /// 用户主动删除对数据库的全部改动（墓碑除外）：删除感知数据，再清理依赖它们的派生内容。
    /// `links` 是状态被改为 `source_deleted` 的来源关联数。
    private static func eraseCaptures(in db: Database, from start: Double, to end: Double) throws -> (preview: ErasePreview, links: Int) {
        var loss = SourceLoss(state: .sourceDeleted)
        var preview = ErasePreview()
        preview.report = try deleteCaptures(in: db, from: start, to: end, loss: &loss)
        // 时间范围完全落在被删时间段里的活动记录一并删除，不管它有没有证据关联：用户删的是"这段时间"，
        // 而规则生成的、只有覆盖范围关联的、证据早已过期的活动都没有会失效的关键证据，按证据清理轮不到它们——
        // 标题与摘要却原样留着，同时新的活动又被墓碑挡在这段时间之外。只是部分重叠的活动不在此列，仍按证据判断。
        for id in try String.fetchAll(
            db, sql: "SELECT id FROM activity WHERE start_time >= ? AND end_time <= ? ORDER BY seq", arguments: [start, end]
        ) {
            if let item = try previewItem(.activity(id), in: db) { preview.deletedActivities.append(item) }
            try deleteActivityRow(id: id, loss: &loss, in: db)
        }
        try removeUnsupportedDerivedData(after: &loss, into: &preview, in: db)
        return (preview, loss.links)
    }

    /// 自动过期：删除早于 `cutoff` 的感知数据。不留墓碑（过期的时间段不会再有写入）。
    ///
    /// 派生数据（方案 §4.7）：指向过期感知数据与内容块的来源关联置为 `source_expired`；活动与记忆全部保留，
    /// 等级保持失效前的值（失去的证据的等级并进它们的下限）。
    @discardableResult
    public func purgeObservations(before cutoff: Date) async throws -> EraseOutcome {
        let outcome = try await writer.write { db in
            var loss = SourceLoss(state: .sourceExpired)
            let report = try Self.deleteCaptures(
                in: db, from: -.greatestFiniteMagnitude, to: cutoff.timeIntervalSince1970, endInclusive: false, loss: &loss
            )
            return EraseOutcome(report: report, derived: Self.derivedErasure(afterExpiry: loss))
        }
        // 随感知数据到期的图像：行已在事务里删除，文件在这里删；没删掉的留在待删清单里，由下一次清扫处理。
        try await removeTrashedImageFiles()
        return outcome
    }

    /// `loss` 记下哪些派生数据因此失去了来源：关联的状态在这里改，要不要删除派生数据由调用方决定。
    private static func deleteCaptures(
        in db: Database, from start: Double, to end: Double, endInclusive: Bool = true, loss: inout SourceLoss
    ) throws -> EraseReport {
        let range = "wall_time >= ? AND wall_time \(endInclusive ? "<=" : "<") ?"
        var report = EraseReport()
        report.observations = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM observation WHERE \(range)", arguments: [start, end]) ?? 0
        // 先记下这段时间引用过的内容与上下文，删除后只检查这些是否还有别处引用，不必扫全表。
        // 文字识别与辅助功能两份内容都算。
        let contentIds = try Int64.fetchAll(
            db,
            sql: """
                SELECT text_content_id FROM observation WHERE text_content_id IS NOT NULL AND \(range)
                UNION SELECT ax_content_id FROM observation WHERE ax_content_id IS NOT NULL AND \(range)
                """,
            arguments: [start, end, start, end]
        )
        let contextIds = try Int64.fetchAll(db, sql: "SELECT DISTINCT context_id FROM observation WHERE \(range)", arguments: [start, end])
        // 指向这些感知数据的来源关联先改状态：要在删除之前，失去的证据的等级才算得出来。
        try loss.invalidateLinks(
            toKind: "observation", where: "to_id IN (SELECT id FROM observation WHERE \(range))", arguments: [start, end], in: db
        )
        // observation 随 capture 级联删除。
        try db.execute(sql: "DELETE FROM capture WHERE \(range)", arguments: [start, end])
        report.captures = db.changesCount
        for contentId in contentIds
        where try Bool.fetchOne(
            db, sql: "SELECT EXISTS(SELECT 1 FROM observation WHERE text_content_id = ? OR ax_content_id = ?)",
            arguments: [contentId, contentId]
        ) == false {
            let blockIds = try Int64.fetchAll(db, sql: "SELECT DISTINCT block_id FROM content_block WHERE content_id = ?", arguments: [contentId])
            // content_block 随 content 级联删除。
            try db.execute(sql: "DELETE FROM content WHERE id = ?", arguments: [contentId])
            for blockId in blockIds
            where try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM content_block WHERE block_id = ?)", arguments: [blockId]) == false {
                try loss.invalidateLinks(toKind: "block", where: "to_id = ?", arguments: [String(blockId)], in: db)
                try db.execute(sql: "DELETE FROM block_fts WHERE rowid = ?", arguments: [blockId])
                try db.execute(sql: "DELETE FROM block WHERE id = ?", arguments: [blockId])
                report.blocks += 1
            }
        }
        // 窗口标题也是内容：没有任何引用的上下文一并删除。
        for contextId in contextIds {
            try db.execute(
                sql: """
                    DELETE FROM context WHERE id = ?
                      AND NOT EXISTS (SELECT 1 FROM observation WHERE context_id = context.id)
                      AND NOT EXISTS (SELECT 1 FROM content WHERE context_id = context.id)
                      AND NOT EXISTS (SELECT 1 FROM block WHERE context_id = context.id)
                    """,
                arguments: [contextId]
            )
        }
        return report
    }

    /// 被删除的内容在两处还可能留有痕迹：全文索引的旧段（删除只打了标记）和 WAL 文件。
    /// 用户主动删除之后把它们清掉；索引压实的耗时随索引大小增长，所以只在用户删除时做，到期清理不做。
    private func scrubDeletedContent() async throws {
        try await writer.write { db in
            try db.execute(sql: "INSERT INTO block_fts (block_fts) VALUES ('optimize')")
            try Self.optimizeDerivedIndexes(in: db)
        }
        // 截断 WAL 不能在事务里做。有别的连接正在读（界面的统计、对外 MCP 的一次检索）时它不报错，
        // 而是返回 busy = 1、什么都不截断：必须看返回值，并在读事务结束后重试。
        for attempt in 0..<10 {
            let busy = try await writer.writeWithoutTransaction { db in
                try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)").map { ($0[0] as Int?) ?? 0 } ?? 0
            }
            if busy == 0 { return }
            try await Task.sleep(for: .milliseconds(100 * (attempt + 1)))
        }
        // 没能截断：被删内容的旧页还在 -wal 文件里，直到下一次成功的检查点。不能把这当成删除完成。
        log.error("wal truncate after erase did not complete: readers kept the log busy")
        throw StoreError.residueNotCleared
    }

    /// 某个时刻是否落在已删除的时间段内。
    public func isErased(_ time: Date) async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM tombstone WHERE start_time <= ? AND end_time >= ?)",
                arguments: [time.timeIntervalSince1970, time.timeIntervalSince1970]
            ) ?? false
        }
    }

    // MARK: - 隐私等级

    /// 窗口元数据里带等级的字段。
    public enum ContextField: String, Sendable {
        case app, title
    }

    /// 设置内容块的隐私等级。`level` 为 nil 表示"判断不了"（保持不可外发）。
    /// 用户设定的等级不会被之后的自动分类覆盖：非用户的写入默认跳过用户设定过的块。
    /// 注意：内容块按上下文去重，这里改的是"这个上下文里这个位置的这段文字"的所有出现。
    @discardableResult
    /// - Parameter propagating: 是否随即重新计算派生数据的等级。成批重新分类时传 false，结束后调一次 `recalculateInheritedPrivacy()`。
    public func setBlockPrivacy(
        ids: [Int64], level: PrivacyLevel?, basis: PrivacyBasis, preservingUserChoice: Bool = true, propagating: Bool = true
    ) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let keepUser = preservingUserChoice && basis != .user
        let guardSQL = try Self.modelClassificationGuard(level: level, basis: basis, column: "privacy_level")
        return try await writer.write { db in
            var changed = 0
            var touched: [PrivacyChange] = []
            for id in ids {
                try db.execute(
                    sql: """
                        UPDATE block SET privacy_level = ?, privacy_basis = ?
                        WHERE id = ? \(keepUser ? "AND (privacy_basis IS NULL OR privacy_basis != 'user')" : "") \(guardSQL)
                        """,
                    arguments: [level?.rawValue, basis.storageValue, id]
                )
                if db.changesCount > 0 {
                    changed += db.changesCount
                    touched.append(.block(id))
                }
            }
            // 同一个事务里把变化传播给由这些内容块派生的活动与记忆：不留"证据已调高、派生数据还是旧等级"的窗口。
            if propagating { _ = try Self.propagatePrivacy(from: touched, in: db) }
            return changed
        }
    }

    /// 设置一条感知数据所在上下文的字段等级（"用了这个应用"、窗口标题）。
    @discardableResult
    public func setContextPrivacy(
        observationId: String, field: ContextField, level: PrivacyLevel?, basis: PrivacyBasis,
        preservingUserChoice: Bool = true, propagating: Bool = true
    ) async throws -> Bool {
        let keepUser = preservingUserChoice && basis != .user
        let guardSQL = try Self.modelClassificationGuard(level: level, basis: basis, column: "\(field.rawValue)_level")
        return try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE context SET \(field.rawValue)_level = ?, \(field.rawValue)_basis = ?
                    WHERE id = (SELECT context_id FROM observation WHERE id = ?)
                      \(keepUser ? "AND (\(field.rawValue)_basis IS NULL OR \(field.rawValue)_basis != 'user')" : "") \(guardSQL)
                    """,
                arguments: [level?.rawValue, basis.storageValue, observationId]
            )
            let changed = db.changesCount > 0
            if changed, propagating { _ = try Self.propagatePrivacy(from: [.observationContext(observationId: observationId)], in: db) }
            return changed
        }
    }

    /// 模型给出的等级（依据 `auto:llm:…`）只能是首次分类或升级（2026-11-27 确认）：
    /// 已经有等级、且不低于新等级的字段保持原样——这包括用户设定的、本地 L4 检测给出的，以及模型自己先前给出的更高等级。
    /// 降级只能由用户操作。模型的等级必须是 L0–L3，也不能把等级清空。返回附加在 UPDATE 后面的条件。
    static func modelClassificationGuard(level: PrivacyLevel?, basis: PrivacyBasis, column: String) throws -> String {
        guard basis.isModel else { return "" }
        guard let level, PrivacyLevel.semanticLevels.contains(level.rawValue) else {
            throw StoreError.invalidWrite("a model classification must be L0–L3")
        }
        return "AND (\(column) IS NULL OR \(column) < \(level.rawValue))"
    }

    /// 把一条感知数据的全部内容（各内容块、应用、标题）设为同一个等级。供用户整条调整时使用。
    /// 一个事务：不会留下"内容块已隐藏、应用与标题仍可见"的半成品。
    public func setObservationPrivacy(id: String, level: PrivacyLevel?, basis: PrivacyBasis, propagating: Bool = true) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE block SET privacy_level = ?, privacy_basis = ?
                    WHERE id IN (SELECT cb.block_id FROM observation o
                                 JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id) WHERE o.id = ?)
                    """,
                arguments: [level?.rawValue, basis.storageValue, id]
            )
            try db.execute(
                sql: """
                    UPDATE context SET app_level = ?, app_basis = ?,
                        title_level = CASE WHEN window_title IS NULL THEN title_level ELSE ? END,
                        title_basis = CASE WHEN window_title IS NULL THEN title_basis ELSE ? END
                    WHERE id = (SELECT context_id FROM observation WHERE id = ?)
                    """,
                arguments: [level?.rawValue, basis.storageValue, level?.rawValue, basis.storageValue, id]
            )
            if propagating { _ = try Self.propagatePrivacy(from: [.observation(id)], in: db) }
        }
    }

    /// 需要重新做本地 L4 检测的内容块：没检测过的，或由其他版本的规则检测的。按 id 递增分页。
    ///
    /// 返回的是全部等级的原文，所以不是公开的读取接口：只供同一个包里的检测流程（Bridge）使用。
    package func blocksNeedingCloudCheck(version: String, after id: Int64 = 0, limit: Int = 500) async throws -> [BlockForClassification] {
        try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT b.id, b.text, x.app_name, x.bundle_id, x.window_title,
                           EXISTS(SELECT 1 FROM content_block cb WHERE cb.block_id = b.id AND (
                                  EXISTS(SELECT 1 FROM observation o WHERE o.text_content_id = cb.content_id AND o.scope = 'window')
                                  OR EXISTS(SELECT 1 FROM observation o WHERE o.ax_content_id = cb.content_id AND o.scope = 'window')
                           )) AS in_window
                    FROM block b JOIN context x ON x.id = b.context_id
                    WHERE b.id > ? AND b.cloud_check != ?
                    ORDER BY b.id LIMIT ?
                    """,
                arguments: [id, version, limit]
            ).map { row in
                BlockForClassification(
                    id: row["id"], text: row["text"],
                    context: PrivacyContext(
                        appName: row["app_name"], bundleId: row["bundle_id"], windowTitle: row["window_title"],
                        contentBelongsToApp: row["in_window"]
                    )
                )
            }
        }
    }

    /// 写回一批内容块的本地 L4 检测结果。
    /// - 检出的：设为 L4，除非用户手动设过等级（用户的选择不被覆盖）。
    /// - 没检出的：只有当它现在的 L4 是本地检测给的（包括"没检测过"）时才放开为未分类；模型与用户给的等级不动。
    /// 返回等级发生变化的块数。等级变化在同一个事务里传播到派生数据。
    @discardableResult
    package func applyCloudCheck(flagged: [Int64], cleared: [Int64], version: String) async throws -> Int {
        guard !flagged.isEmpty || !cleared.isEmpty else { return 0 }
        let l4 = PrivacyLevel.cloudProhibited.rawValue
        let basis = PrivacyBasis.cloudCheck(version: version).storageValue
        return try await writer.write { db in
            var touched: [PrivacyChange] = []
            for id in flagged {
                try db.execute(
                    sql: """
                        UPDATE block SET privacy_level = ?, privacy_basis = ?
                        WHERE id = ? AND (privacy_basis IS NULL OR privacy_basis != 'user') AND (privacy_level IS NULL OR privacy_level != ?)
                        """,
                    arguments: [l4, basis, id, l4]
                )
                if db.changesCount > 0 { touched.append(.block(id)) }
                try db.execute(sql: "UPDATE block SET cloud_check = ? WHERE id = ?", arguments: [version, id])
            }
            for id in cleared {
                try db.execute(
                    sql: "UPDATE block SET privacy_level = NULL, privacy_basis = NULL WHERE id = ? AND privacy_level = ? AND privacy_basis LIKE 'auto:l4-%'",
                    arguments: [id, l4]
                )
                if db.changesCount > 0 { touched.append(.block(id)) }
                try db.execute(sql: "UPDATE block SET cloud_check = ? WHERE id = ?", arguments: [version, id])
            }
            _ = try Self.propagatePrivacy(from: touched, in: db)
            return touched.count
        }
    }

    /// 需要重新做本地 L4 检测的窗口标题。
    package func contextsNeedingCloudCheck(version: String, after id: Int64 = 0, limit: Int = 500) async throws -> [ContextForClassification] {
        try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT id, app_name, bundle_id, window_title FROM context WHERE id > ? AND cloud_check != ? ORDER BY id LIMIT ?",
                arguments: [id, version, limit]
            ).map { row in
                ContextForClassification(
                    id: row["id"],
                    context: PrivacyContext(appName: row["app_name"], bundleId: row["bundle_id"], windowTitle: row["window_title"])
                )
            }
        }
    }

    /// 写回一个窗口标题的本地 L4 检测结果，规则同 `applyCloudCheck`。
    package func applyContextCloudCheck(id: Int64, titleFlagged: Bool, version: String) async throws {
        let l4 = PrivacyLevel.cloudProhibited.rawValue
        try await writer.write { db in
            if titleFlagged {
                try db.execute(
                    sql: """
                        UPDATE context SET title_level = ?, title_basis = ?
                        WHERE id = ? AND window_title IS NOT NULL AND (title_basis IS NULL OR title_basis != 'user')
                        """,
                    arguments: [l4, PrivacyBasis.cloudCheck(version: version).storageValue, id]
                )
            } else {
                try db.execute(
                    sql: "UPDATE context SET title_level = NULL, title_basis = NULL WHERE id = ? AND title_level = ? AND title_basis LIKE 'auto:l4-%'",
                    arguments: [id, l4]
                )
            }
            try db.execute(sql: "UPDATE context SET cloud_check = ? WHERE id = ?", arguments: [version, id])
        }
    }

    /// 某一路供数最后写到的时间（`capture.origin`）；没有写过时为 nil。切换数据来源时用它对齐另一路的起点。
    public func latestCaptureTime(origin: String) async throws -> Date? {
        try await writer.read { db in
            try Double.fetchOne(db, sql: "SELECT MAX(wall_time) FROM capture WHERE origin = ?", arguments: [origin])
                .map(Date.init(timeIntervalSince1970:))
        }
    }

    // MARK: - 游标

    public func cursor(_ name: String) async throws -> Date? {
        try await writer.read { db in
            try Double.fetchOne(db, sql: "SELECT position FROM cursor WHERE name = ?", arguments: [name])
                .map(Date.init(timeIntervalSince1970:))
        }
    }

    public func setCursor(_ name: String, to position: Date, now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO cursor (name, position, updated_at) VALUES (?, ?, ?)
                    ON CONFLICT(name) DO UPDATE SET position = excluded.position, updated_at = excluded.updated_at
                    """,
                arguments: [name, position.timeIntervalSince1970, now.timeIntervalSince1970]
            )
        }
    }

    // MARK: - 统计

    public func statistics() async throws -> StoreStatistics {
        var stats = try await writer.read { db in
            var stats = StoreStatistics()
            func count(_ sql: String) throws -> Int { try Int.fetchOne(db, sql: sql) ?? 0 }
            stats.captures = try count("SELECT COUNT(*) FROM capture")
            stats.skippedCaptures = try count("SELECT COUNT(*) FROM capture WHERE skip_reason IS NOT NULL")
            stats.observations = try count("SELECT COUNT(*) FROM observation")
            stats.observationsWithText = try count("SELECT COUNT(*) FROM observation WHERE text_content_id IS NOT NULL")
            stats.observationsWithAX = try count("SELECT COUNT(*) FROM observation WHERE ax_content_id IS NOT NULL")
            stats.contexts = try count("SELECT COUNT(*) FROM context")
            stats.contents = try count("SELECT COUNT(*) FROM content")
            stats.axContents = try count("SELECT COUNT(*) FROM content WHERE kind = 'ax'")
            stats.blockReferences = try count("SELECT COUNT(*) FROM content_block")
            stats.axBlockReferences = try count(
                "SELECT COUNT(*) FROM content_block cb JOIN content c ON c.id = cb.content_id WHERE c.kind = 'ax'"
            )
            if let row = try Row.fetchOne(
                db, sql: "SELECT COUNT(*) AS n, COALESCE(SUM(LENGTH(CAST(text AS BLOB))), 0) AS bytes FROM block WHERE kind = 'ax_node'"
            ) {
                stats.axBlocks = row["n"]
                stats.axBlockBytes = row["bytes"]
            }
            stats.unclassifiedBlocks = try count("SELECT COUNT(*) FROM block WHERE privacy_level IS NULL")
            if let row = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, COALESCE(SUM(LENGTH(CAST(text AS BLOB))), 0) AS bytes FROM block") {
                stats.blocks = row["n"]
                stats.blockBytes = row["bytes"]
            }
            for row in try Row.fetchAll(db, sql: "SELECT privacy_level AS level, COUNT(*) AS n FROM block WHERE privacy_level IS NOT NULL GROUP BY 1") {
                let level: Int = row["level"]
                if stats.blocksByLevel.indices.contains(level) { stats.blocksByLevel[level] = row["n"] }
            }
            if let row = try Row.fetchOne(db, sql: "SELECT MIN(wall_time) AS first, MAX(wall_time) AS last FROM capture") {
                stats.earliest = (row["first"] as Double?).map(Date.init(timeIntervalSince1970:))
                stats.latest = (row["last"] as Double?).map(Date.init(timeIntervalSince1970:))
            }
            stats.deferredObservations = try count("SELECT COUNT(*) FROM deferred_ocr")
            stats.deferredRecognitions = try count("SELECT COUNT(*) FROM deferred_ocr WHERE same_as IS NULL")
            try Self.fillImageStatistics(&stats, in: db)
            // dbstat 不是所有 SQLite 构建都带；取不到就留空。
            stats.indexBytes = try? Int64.fetchOne(db, sql: "SELECT SUM(pgsize) FROM dbstat WHERE name LIKE 'block_fts%'")
            return stats
        }
        if let directory {
            let base = directory.appendingPathComponent(Self.databaseFileName).path
            stats.fileBytes = ["", "-wal"].reduce(Int64(0)) { total, suffix in
                total + ((try? FileManager.default.attributesOfItem(atPath: base + suffix)[.size] as? Int64) ?? 0)
            }
        }
        return stats
    }
}
