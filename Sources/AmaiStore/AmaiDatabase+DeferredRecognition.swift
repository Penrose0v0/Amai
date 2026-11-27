import AmaiCore
import Foundation
import GRDB

// 事后识别（用户决定，2026-11-27："省电或助手占用期间不放弃已采集的感知数据，允许延迟 OCR 等可事后执行的处理"）。
//
// 窗口级采集在不能做文字识别时，感知数据照常入库（应用、标题、窗口几何、辅助功能内容都在），`ocr_state = deferred`，
// 并在 `deferred_ocr` 里记下补做所需的位置与几何。补做由 Bridge 的 `DeferredRecognizer` 进行，经与正常批次相同的
// 脱敏与 L4 检测之后，用这里的 `completeDeferredRecognition` 把文字挂到已有的感知数据上。
//
// 不变量：
// - 只有还在等待中的（`deferred_ocr` 里还有它的行）才会被填上。用户删除时间段时这一行随感知数据级联删除，
//   之后完成的识别找不到它就不写——删掉的数据不会因为补做而复活；墓碑范围内的同样不写。
// - 这里不保存任何图像与未脱敏的文字：`raw_ref` 指向旧原始缓冲里本来就保存的那一帧。

extension AmaiDatabase {
    static let deferredState = "deferred"

    /// 写入时的 `ocr_state`：声明待事后识别却没有给出补做信息的，按跳过保存——不留一条永远等不到的"待识别"。
    static func storedOCRState(_ observation: ObservationWrite) -> String {
        observation.ocrState == deferredState && observation.deferred == nil ? "skipped:deferred" : observation.ocrState
    }

    static func insertDeferred(_ deferred: DeferredOCRWrite, observationId: String, wallTime: Double, in db: Database) throws {
        let parts: String? = deferred.visibleParts.isEmpty ? nil : String(
            decoding: try JSONEncoder().encode(deferred.visibleParts.map { [$0.x, $0.y, $0.width, $0.height] }), as: UTF8.self
        )
        // 指向的那一条还在等待中才指向它（链只有一层：它自己若也指向别人，就指向那个）；否则自己排队。
        try db.execute(
            sql: """
                INSERT INTO deferred_ocr (
                    observation_id, wall_time, same_as, reason, raw_ref,
                    region_x, region_y, region_w, region_h, coverage_x, coverage_y, coverage_w, coverage_h, visible_parts
                ) VALUES (?, ?, (SELECT COALESCE(same_as, observation_id) FROM deferred_ocr WHERE observation_id = ?),
                          ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                observationId, wallTime, deferred.sameAs, deferred.reason, deferred.rawRef,
                deferred.region.x, deferred.region.y, deferred.region.width, deferred.region.height,
                Double(deferred.coverage.minX), Double(deferred.coverage.minY),
                Double(deferred.coverage.width), Double(deferred.coverage.height), parts,
            ]
        )
    }

    // MARK: - 事后识别的读写（只供同一个包里的 Bridge 使用）

    /// 现在可以做的事后识别任务，按时间从早到晚。还在重试等待期（`retry_after` 之前）的不返回。
    ///
    /// 返回的上下文里有窗口标题（已脱敏），只给本机的补做流程，所以不是公开的读取接口。
    package func pendingDeferredRecognitions(now: Date, limit: Int = 20) async throws -> [DeferredRecognitionTask] {
        guard limit > 0 else { return [] }
        return try await writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT d.*, o.x, o.y, o.w, o.h
                    FROM deferred_ocr d JOIN observation o ON o.id = d.observation_id
                    WHERE d.same_as IS NULL AND (d.retry_after IS NULL OR d.retry_after <= ?)
                    ORDER BY d.wall_time, d.observation_id
                    LIMIT ?
                    """,
                arguments: [now.timeIntervalSince1970, limit]
            )
            return try rows.map { row in
                let id: String = row["observation_id"]
                let coverage = CGRect(x: row["coverage_x"] as Double, y: row["coverage_y"] as Double,
                                      width: row["coverage_w"] as Double, height: row["coverage_h"] as Double)
                var frame = coverage
                if let x = row["x"] as Double?, let y = row["y"] as Double?, let w = row["w"] as Double?, let h = row["h"] as Double?,
                   w > 0, h > 0 {
                    frame = CGRect(x: x, y: y, width: w, height: h)
                }
                var parts: [OCRBox] = []
                if let json = row["visible_parts"] as String?,
                   let values = try? JSONDecoder().decode([[Double]].self, from: Data(json.utf8)) {
                    parts = values.compactMap { $0.count == 4 ? OCRBox(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
                }
                let targets = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT o.id, o.wall_time, o.scope, x.app_name, x.bundle_id, x.window_title
                        FROM deferred_ocr d
                        JOIN observation o ON o.id = d.observation_id
                        JOIN context x ON x.id = o.context_id
                        WHERE d.observation_id = ? OR d.same_as = ?
                        ORDER BY (d.observation_id = ?) DESC, d.wall_time, d.observation_id
                        """,
                    arguments: [id, id, id]
                ).map { target in
                    DeferredRecognitionTask.Target(
                        observationId: target["id"],
                        wallTime: Date(timeIntervalSince1970: target["wall_time"]),
                        context: PrivacyContext(
                            appName: target["app_name"], bundleId: target["bundle_id"], windowTitle: target["window_title"],
                            contentBelongsToApp: (target["scope"] as String) == "window"
                        )
                    )
                }
                return DeferredRecognitionTask(
                    observationId: id,
                    wallTime: Date(timeIntervalSince1970: row["wall_time"]),
                    reason: row["reason"],
                    rawRef: row["raw_ref"],
                    region: OCRBox(x: row["region_x"], y: row["region_y"], width: row["region_w"], height: row["region_h"]),
                    visibleParts: parts,
                    coverage: coverage,
                    frame: frame,
                    attempts: row["attempts"],
                    targets: targets
                )
            }
        }
    }

    /// 把事后识别的结果挂到已有的感知数据上，`ocr_state` 改成结果，并结束它们的等待。一个事务。
    ///
    /// 只写还在等待中的：用户已经删除的（`deferred_ocr` 里没有它的行）、落在墓碑里的、已经被填过的，一律跳过并计入 `gone`。
    /// 内容的去重与新增内容块的规则与正常写入相同（同一上下文里逐块去重，没有声明经过 L4 检测的块按 L4 保存）。
    @discardableResult
    package func completeDeferredRecognition(_ results: [DeferredTextWrite]) async throws -> DeferredCompletionOutcome {
        guard !results.isEmpty else { return DeferredCompletionOutcome() }
        let prepared = results.map { ($0, PreparedObservation.prepare($0.blocks)) }
        return try await writer.write { db in
            var outcome = DeferredCompletionOutcome()
            // 指向别人的先结束等待，被指向的最后：否则被指向的那一行先删，其余各条会被置空、改为自己排队。
            let ids = prepared.map(\.0.observationId)
            let followers = Set(try String.fetchAll(
                db,
                sql: """
                    SELECT observation_id FROM deferred_ocr
                    WHERE same_as IS NOT NULL AND observation_id IN (\(ids.map { _ in "?" }.joined(separator: ", ")))
                    """,
                arguments: StatementArguments(ids)
            ))
            let ordered = prepared.filter { followers.contains($0.0.observationId) }
                + prepared.filter { !followers.contains($0.0.observationId) }
            for (result, blocks) in ordered {
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT o.wall_time, o.context_id FROM observation o
                        JOIN deferred_ocr d ON d.observation_id = o.id
                        WHERE o.id = ? AND o.ocr_state = ?
                        """,
                    arguments: [result.observationId, Self.deferredState]
                ) else {
                    outcome.gone += 1
                    continue
                }
                let time: Double = row["wall_time"]
                if try Bool.fetchOne(
                    db, sql: "SELECT EXISTS(SELECT 1 FROM tombstone WHERE start_time <= ? AND end_time >= ?)", arguments: [time, time]
                ) == true {
                    // 正常情况下墓碑范围内的感知数据已经随删除一起没了；这里再挡一次。
                    try db.execute(sql: "DELETE FROM deferred_ocr WHERE observation_id = ?", arguments: [result.observationId])
                    outcome.gone += 1
                    continue
                }
                let contentHash = Self.contentHash(blocks.map { $0.hash.base64EncodedString() }.joined(separator: ","))
                var newBlocks = 0
                let contentId = try Self.contentId(
                    kind: "ocr", blocks: blocks, hash: contentHash, contextId: row["context_id"],
                    truncated: result.truncated, redactionCount: result.redactionCount, time: time, newBlocks: &newBlocks, in: db
                )
                try db.execute(
                    sql: "UPDATE observation SET text_content_id = ?, ocr_state = ? WHERE id = ?",
                    arguments: [contentId, result.ocrState == Self.deferredState ? "failed" : result.ocrState, result.observationId]
                )
                try db.execute(sql: "DELETE FROM deferred_ocr WHERE observation_id = ?", arguments: [result.observationId])
                outcome.completed += 1
                outcome.newBlocks += newBlocks
            }
            return outcome
        }
    }

    /// 这次没做成、之后再试：记下失败次数与最早的重试时间。已经不在等待中的不做任何事。
    package func postponeDeferredRecognition(observationId: String, attempts: Int, retryAfter: Date) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE deferred_ocr SET attempts = ?, retry_after = ? WHERE observation_id = ?",
                arguments: [attempts, retryAfter.timeIntervalSince1970, observationId]
            )
        }
    }

    /// 等待事后识别的条数：全部，以及需要真正识别的（其余指向同一张画面的更早一条）。
    public func deferredRecognitionCounts() async throws -> (observations: Int, recognitions: Int) {
        try await writer.read { db in
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM deferred_ocr") ?? 0
            let anchors = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM deferred_ocr WHERE same_as IS NULL") ?? 0
            return (total, anchors)
        }
    }
}
