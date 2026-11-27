import AmaiCore
import CoreGraphics
import Foundation
import GRDB

// 图像的生命周期（方案 §4.7）：到期、随感知数据删除、清扫与自检、规则升级后的回扫补遮挡。
//
// 删除的顺序：**事务里**删行（触发器把文件路径记进 `blob_trash`）→ 事务提交 → 删文件 → 从清单里划掉。
// 任何一步之后崩溃，剩下的要么是清单里的一行（下次清扫接着删），要么是一个没有记录的文件（清扫当作无主文件删）；
// 不会出现"记录没了、文件还在、也没有任何地方记着它"的状态。

extension AmaiDatabase {
    // MARK: - 待删清单

    /// 把待删清单里的文件删掉。在删除了图像行的事务**提交之后**调用；`erase` / `purgeObservations` / `purgeImages` 等都会调。
    /// 返回没能删掉的文件数（它们留在清单里，下一次再试）。内存数据库没有文件，返回 0。
    @discardableResult
    func removeTrashedImageFiles() async throws -> Int {
        guard let blobs else { return 0 }
        let pending = try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, path FROM blob_trash ORDER BY id").map { ($0["id"] as Int64, $0["path"] as String) }
        }
        guard !pending.isEmpty else { return 0 }
        var done: [Int64] = []
        var failed = 0
        for (id, path) in pending {
            switch blobs.remove(path) {
            case .removed, .absent:
                done.append(id)
            case .rejected:
                // 清单里的路径不是这里会写出来的样子：不拿它去删任何东西，把这一行划掉。
                log.error("discarded a malformed entry in the image trash list")
                done.append(id)
            case .failed(let code):
                log.error("could not remove a trashed image file: errno \(code)")
                failed += 1
            }
        }
        let removed = done
        try await writer.write { db in
            for id in removed { try db.execute(sql: "DELETE FROM blob_trash WHERE id = ?", arguments: [id]) }
        }
        return failed
    }

    private static func blobTotals(in db: Database) throws -> (count: Int, bytes: Int64) {
        let row = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, COALESCE(SUM(bytes), 0) AS bytes FROM blob")
        return (row?["n"] ?? 0, row?["bytes"] ?? 0)
    }

    // MARK: - 保留期限

    /// 图像的保留期限到期：早于 `cutoff` 的感知数据的图像置为已过期；不再被任何感知数据引用的图像删除（行与文件）。
    /// **只动图像**：感知数据的行、文字、内容块、来源关联都不变。不留墓碑。
    ///
    /// 去重后多条感知数据共用一张图：只要还有期限内的感知数据引用它，这张图就保留。
    @discardableResult
    public func purgeImages(olderThan cutoff: Date) async throws -> ImagePurgeOutcome {
        var outcome = try await writer.write { db in
            var outcome = ImagePurgeOutcome()
            let before = try Self.blobTotals(in: db)
            // 触发器在最后一个引用消失时删掉图像的行。
            // 指定走"有图像的感知数据"这个部分索引：要看的行数以图像的保留期限为界。
            // 不指定时查询计划按时间索引扫描早于 cutoff 的全部感知数据——文本永久保留，那是整个历史。
            try db.execute(
                sql: """
                    UPDATE observation INDEXED BY observation_image SET image_state = 'expired', image_blob_id = NULL
                    WHERE image_blob_id IS NOT NULL AND wall_time < ?
                    """,
                arguments: [cutoff.timeIntervalSince1970]
            )
            outcome.observations = db.changesCount
            let after = try Self.blobTotals(in: db)
            outcome.images = before.count - after.count
            outcome.bytes = before.bytes - after.bytes
            return outcome
        }
        outcome.filesNotRemoved = try await removeTrashedImageFiles()
        return outcome
    }

    // MARK: - 统计

    /// 图像的数量与字节数。只有数量。
    static func fillImageStatistics(_ stats: inout StoreStatistics, in db: Database) throws {
        // 正式打开的数据库一定迁移到了最新版本；只有迁移测试构造的旧版本数据库没有这张表，此时图像的统计留 0。
        guard try db.tableExists("blob") else { return }
        let totals = try blobTotals(in: db)
        stats.images = totals.count
        stats.imageBytes = totals.bytes
        for row in try Row.fetchAll(db, sql: "SELECT image_state AS state, COUNT(*) AS n FROM observation WHERE image_state != 'none' GROUP BY 1") {
            switch row["state"] as String {
            case "stored": stats.observationsWithImage = row["n"]
            case "withheld": stats.withheldImages = row["n"]
            case "expired": stats.expiredImages = row["n"]
            default: break
            }
        }
    }

    // MARK: - 清扫与自检

    /// 让图像目录与数据库重新一致。应用启动时调用一次，之后可以低频定期调用；耗时随图像数量增长，应在后台执行。
    ///
    /// - 待删清单里的文件：删除。
    /// - 没有任何记录引用的图像文件（写文件之后、提交之前崩溃留下的）与写到一半的临时文件：删除。
    ///   修改时间距 `now` 不到 `minimumAge` 的不动——它可能正在被写入，记录还没提交。
    /// - 记录还在、文件不存在的图像：引用它的感知数据置为已过期，记录删除。
    /// - 空的旧日期目录：移除。
    ///
    /// **只处理图像目录里符合自己命名格式的文件**（`<日期>/b-<32 位十六进制>.<扩展名>` 及其 `.tmp`）；
    /// 目录里的任何其他东西都不碰，只计入 `unrecognizedEntries`。不递归，不跟随符号链接。
    @discardableResult
    public func sweepBlobs(now: Date = Date(), minimumAge: TimeInterval = 900) async throws -> BlobSweepReport {
        var report = BlobSweepReport()
        guard let blobs else { return report }

        let trashed = try await writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM blob_trash") ?? 0 }
        report.failedRemovals = try await removeTrashedImageFiles()
        report.trashedFiles = trashed - report.failedRemovals

        // 先列文件、后读记录：列目录时已经在的文件，它的记录若已提交就一定读得到。
        let listing = blobs.scan()
        report.unrecognizedEntries = listing.unrecognized
        func isRecent(_ entry: BlobDirectory.Entry) -> Bool { now.timeIntervalSince(entry.modified) < minimumAge }
        for entry in listing.temporaries {
            if isRecent(entry) {
                report.recentFilesSkipped += 1
                continue
            }
            switch blobs.removeTemporary(entry) {
            case .removed: report.staleTemporaryFiles += 1
            case .absent, .rejected: break
            case .failed: report.failedRemovals += 1
            }
        }
        let rows = try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, path FROM blob").map { ($0["id"] as Int64, $0["path"] as String) }
        }
        let recorded = Set(rows.map(\.1))
        for entry in listing.files where !recorded.contains(entry.path) {
            if isRecent(entry) {
                report.recentFilesSkipped += 1
                continue
            }
            switch blobs.remove(entry.path) {
            case .removed: report.orphanFiles += 1
            case .absent, .rejected: break
            case .failed: report.failedRemovals += 1
            }
        }

        // 文件不在的记录。列目录之后才写入的图像不在 `listed` 里，所以逐个再确认一次文件确实不存在。
        let listed = Set(listing.files.map(\.path))
        let missing = rows.filter { !listed.contains($0.1) && !blobs.exists($0.1) }
        if !missing.isEmpty {
            let repaired = try await writer.write { db -> (blobs: Int, observations: Int) in
                var repaired = (blobs: 0, observations: 0)
                for (id, path) in missing {
                    // 事务里再核对：这一行还在、路径没换（没有被替换成新文件）、文件仍然不在。
                    guard try String.fetchOne(db, sql: "SELECT path FROM blob WHERE id = ?", arguments: [id]) == path,
                          !blobs.exists(path) else { continue }
                    try db.execute(
                        sql: "UPDATE observation SET image_state = 'expired', image_blob_id = NULL WHERE image_blob_id = ?", arguments: [id]
                    )
                    repaired.observations += db.changesCount
                    // 引用清空时触发器已经删了这一行；没有任何引用的记录在这里删。
                    try db.execute(sql: "DELETE FROM blob WHERE id = ?", arguments: [id])
                    // 文件本来就不在，不必进待删清单。
                    try db.execute(sql: "DELETE FROM blob_trash WHERE path = ?", arguments: [path])
                    repaired.blobs += 1
                }
                return repaired
            }
            report.missingFiles = repaired.blobs
            report.expiredObservations = repaired.observations
            if repaired.blobs > 0 { log.error("image sweep: \(repaired.blobs) stored images had no file and were marked expired") }
        }

        for day in listing.days where !isRecent(day) {
            blobs.removeDayIfEmpty(day.path)
        }
        return report
    }

    // MARK: - 规则升级后的回扫

    /// 由旧版本的规则脱敏的图像：`redaction_version` 低于 `version` 的，按 id 递增分页。
    ///
    /// 这几个回扫接口不经过访问主体，所以不是公开的读取接口：只供同一个包里的脱敏流程（Bridge）使用。
    package func imagesNeedingRedaction(below version: Int, after id: Int64 = 0, limit: Int = 100) async throws -> [StoredImageInfo] {
        try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM blob WHERE redaction_version < ? AND id > ? ORDER BY id LIMIT ?", arguments: [version, id, limit]
            ).map { row in
                StoredImageInfo(
                    id: row["id"], width: row["width"], height: row["height"], bytes: row["bytes"], format: row["format"],
                    // 表上的 CHECK 只允许这两个取值。
                    redactionState: RedactedImage.State(rawValue: row["redaction_state"]) ?? .masked,
                    redactionVersion: row["redaction_version"], firstSeen: Date(timeIntervalSince1970: row["first_seen"])
                )
            }
        }
    }

    /// 回扫用：取出一张已存的图像（落盘的样子，即已按旧规则脱敏过的）。图像不存在、文件缺失或解码失败时为 nil。
    package func storedImage(blobId: Int64) async throws -> CGImage? {
        guard let blobs else { return nil }
        let file = try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT path, format FROM blob WHERE id = ?", arguments: [blobId])
                .map { (path: $0["path"] as String, format: $0["format"] as String) }
        }
        guard let file, let format = ImageCodec.Format(rawValue: file.format), let data = blobs.read(file.path) else { return nil }
        return ImageCodec.decode(data, expecting: format)
    }

    /// 回扫检查过一张已存的图像、按新规则没有要补遮的：只把它的脱敏版本记成 `version`，文件不动。
    ///
    /// 不要为这种情况调 `replaceImage`：取出来的图像是有损解码的结果，再存一次会多损失一代画质。
    /// 与 `RedactedImage.alreadyRedacted` 一样，这是调用方作出的声明。返回是否更新了（图像不存在、版本已经不低于它时为 false）。
    @discardableResult
    package func confirmImageRedaction(blobId: Int64, version: Int) async throws -> Bool {
        try await writer.write { db in
            try db.execute(sql: "UPDATE blob SET redaction_version = ? WHERE id = ? AND redaction_version < ?", arguments: [version, blobId, version])
            return db.changesCount > 0
        }
    }

    /// 回扫补遮挡：把一张已存的图像换成按新规则脱敏之后的版本。引用它的感知数据不变。
    /// `image` 是在已存图像（`storedImage(blobId:)`）上补遮之后的结果：遮挡处数累加，状态一旦是"已涂黑"就保持。
    ///
    /// 新文件写到新的路径（临时文件 → 同步 → 改名），一个事务里把记录指过去并更新哈希、尺寸与脱敏版本，
    /// 提交之后删除旧文件。任何时刻崩溃，记录指向的都是一个完整的文件。
    /// 新图像与已存的逐像素相同时（新规则没有多遮什么）只更新版本，不写文件。
    @discardableResult
    package func replaceImage(
        blobId: Int64, with image: RedactedImage, quality: Double = ImageCodec.defaultHEICQuality
    ) async throws -> ImageReplaceOutcome {
        guard let blobs else { return .noBlobStore }
        guard let hash = ImageCodec.pixelHash(image.image) else { throw ImageStoreError.hashingFailed }
        enum Step { case done(ImageReplaceOutcome), write(day: String) }
        let first: Step = try await writer.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT hash, path, redaction_version FROM blob WHERE id = ?", arguments: [blobId]) else {
                return .done(.imageMissing)
            }
            guard image.redactionVersion >= (row["redaction_version"] as Int) else { return .done(.staleVersion) }
            if (row["hash"] as Data) == hash {
                try db.execute(sql: "UPDATE blob SET redaction_version = ? WHERE id = ?", arguments: [image.redactionVersion, blobId])
                return .done(.versionUpdated)
            }
            // 新文件放在旧文件所在的日期目录。
            return .write(day: BlobDirectory.day(of: row["path"]) ?? BlobDirectory.dayName(for: Date()))
        }
        guard case .write(let day) = first else {
            if case .done(let outcome) = first { return outcome }
            return .imageMissing
        }
        guard let data = ImageCodec.heic(image.image, quality: quality) else { throw ImageStoreError.encodingFailed }
        let path = BlobDirectory.newRelativePath(day: day, format: .heic)
        try blobs.write(data, to: path)
        let outcome: ImageReplaceOutcome
        do {
            outcome = try await writer.write { db in
                guard let current = try Int.fetchOne(db, sql: "SELECT redaction_version FROM blob WHERE id = ?", arguments: [blobId]) else {
                    return .imageMissing
                }
                guard image.redactionVersion >= current else { return .staleVersion }
                // 旧路径由触发器记进待删清单。
                try db.execute(
                    sql: """
                        UPDATE blob SET hash = ?, path = ?, bytes = ?, width = ?, height = ?, format = ?,
                            redaction_state = CASE WHEN redaction_state = 'masked' THEN 'masked' ELSE ? END,
                            redaction_version = ?, redaction_regions = redaction_regions + ?
                        WHERE id = ?
                        """,
                    arguments: [
                        hash, path, data.count, image.image.width, image.image.height, ImageCodec.Format.heic.rawValue,
                        image.state.rawValue, image.redactionVersion, image.maskedRegions, blobId,
                    ]
                )
                return .replaced(bytes: data.count)
            }
        } catch {
            blobs.remove(path)
            throw error
        }
        guard case .replaced = outcome else {
            // 编码期间这张图像被删除了：新文件没有被任何记录引用。
            blobs.remove(path)
            return outcome
        }
        // 旧文件里有新规则认为不该保留的内容：删不掉要让调用方知道。
        if try await removeTrashedImageFiles() > 0 { throw StoreError.residueNotCleared }
        return outcome
    }

    /// 回扫判定一张已存的图像不能保留（按新规则有该遮却定位不了的内容）：删除它，引用它的感知数据记为未保存与原因。
    /// 返回受影响的感知数据数；图像已不存在时为 0。
    @discardableResult
    package func dropImage(blobId: Int64, reason: ImageWithheldReason) async throws -> Int {
        let affected = try await writer.write { db in
            try db.execute(
                sql: "UPDATE observation SET image_state = 'withheld', image_withheld_reason = ?, image_blob_id = NULL WHERE image_blob_id = ?",
                arguments: [reason.rawValue, blobId]
            )
            let affected = db.changesCount
            // 引用清空时触发器已经删了这一行；没有任何引用的记录在这里删。
            try db.execute(sql: "DELETE FROM blob WHERE id = ?", arguments: [blobId])
            return affected
        }
        if try await removeTrashedImageFiles() > 0 { throw StoreError.residueNotCleared }
        return affected
    }
}
