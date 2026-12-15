import AmaiCore
import CoreGraphics
import Foundation
import GRDB

// 图像的持久化（重构阶段 P3，方案 §4.3 / §4.10，D2：单张 HEIC + 同屏去重）。
//
// 两条不变量：
// 1. **落盘的图像都已经过永久脱敏。** 写入接口只接受 `RedactedImage`；未脱敏的像素、它的哈希都不进这个模块的任何持久状态。
// 2. **没有任何感知数据引用的图像不保留。** 由迁移里的触发器保证（见 `createImageSchema`）：无论感知数据因为什么被删除
//    （用户删除、文本到期、今后新增的任何路径），最后一个引用消失时图像的行随之删除，文件路径记进待删清单；
//    事务提交之后再删文件。崩溃留下的清单由 `sweepBlobs()` 续做。
//
// 落盘的文件从不被原地修改：按权限的遮挡在读取时生成（`observationImage`），规则升级后的补遮挡写一个新文件再换过去。

extension AmaiDatabase {
    // MARK: - Schema

    /// 迁移 `v3-images` 的内容。只新增：`blob`、`blob_trash` 两张表，`observation` 的两列，以及维持上面第 2 条不变量的触发器。
    static func createImageSchema(in db: Database) throws {
        try db.execute(sql: """
            -- 一张已经永久脱敏的图像。id 不复用（AUTOINCREMENT）。
            -- hash 是脱敏之后的像素的 SHA-256（见 ImageCodec.pixelHash），只用于同屏去重；未脱敏内容的哈希不保存。
            -- path 相对图像目录（<store>/blobs），形如 2026-10-19/b-<32 位十六进制>.heic；文件名随机，不含哈希。
            CREATE TABLE blob (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                hash BLOB NOT NULL,
                path TEXT NOT NULL UNIQUE,
                bytes INTEGER NOT NULL,
                width INTEGER NOT NULL,
                height INTEGER NOT NULL,
                format TEXT NOT NULL,
                redaction_state TEXT NOT NULL CHECK (redaction_state IN ('none_needed', 'masked')),
                redaction_version INTEGER NOT NULL,
                redaction_regions INTEGER NOT NULL DEFAULT 0,
                first_seen REAL NOT NULL
            );
            -- 规则升级后的回扫按版本找旧图像。
            CREATE INDEX blob_redaction_version ON blob(redaction_version, id);

            -- 待删清单：行已经删除（或路径已经换掉）、文件还没删的图像。删文件不能放在事务里做
            --（事务回滚时文件回不来），所以先在事务里记下，提交之后再删；中途崩溃时清单还在。只有路径，没有内容。
            CREATE TABLE blob_trash (
                id INTEGER PRIMARY KEY,
                path TEXT NOT NULL
            );

            -- image_state = 'stored' 时指向图像；其余状态为 NULL。
            ALTER TABLE observation ADD COLUMN image_blob_id INTEGER REFERENCES blob(id);
            -- image_state = 'withheld' 的原因（ImageWithheldReason 的取值），不含内容。
            ALTER TABLE observation ADD COLUMN image_withheld_reason TEXT;
            -- 某张图像被谁引用（下面的触发器、清扫）。
            CREATE INDEX observation_image ON observation(image_blob_id) WHERE image_blob_id IS NOT NULL;
            -- 同屏去重：某个面上一张已存的图像。
            CREATE INDEX observation_surface_image ON observation(scope, display_id, window_id, wall_time)
                WHERE image_blob_id IS NOT NULL;

            -- 最后一个引用消失时删除图像的行。感知数据随 capture 级联删除时同样触发。
            CREATE TRIGGER observation_image_released_on_delete AFTER DELETE ON observation
            WHEN OLD.image_blob_id IS NOT NULL BEGIN
                DELETE FROM blob WHERE id = OLD.image_blob_id
                    AND NOT EXISTS (SELECT 1 FROM observation WHERE image_blob_id = OLD.image_blob_id);
            END;
            CREATE TRIGGER observation_image_released_on_update AFTER UPDATE OF image_blob_id ON observation
            WHEN OLD.image_blob_id IS NOT NULL AND OLD.image_blob_id IS NOT NEW.image_blob_id BEGIN
                DELETE FROM blob WHERE id = OLD.image_blob_id
                    AND NOT EXISTS (SELECT 1 FROM observation WHERE image_blob_id = OLD.image_blob_id);
            END;
            -- 行被删除、或文件被换成新的：旧文件进待删清单。
            CREATE TRIGGER blob_file_trashed_on_delete AFTER DELETE ON blob BEGIN
                INSERT INTO blob_trash (path) VALUES (OLD.path);
            END;
            CREATE TRIGGER blob_file_trashed_on_replace AFTER UPDATE OF path ON blob
            WHEN OLD.path != NEW.path BEGIN
                INSERT INTO blob_trash (path) VALUES (OLD.path);
            END;
            """)
    }

    /// 图像目录。内存数据库没有（返回 nil）：它没有可以放文件的地方，图像接口一律返回 `noBlobStore` / 空结果，
    /// 而不是把文件写到某个临时目录里再没人清理。需要图像的测试用 `AmaiDatabase(directory:)` 开在临时目录上。
    var blobs: BlobDirectory? {
        directory.map(BlobDirectory.init(storeDirectory:))
    }

    // MARK: - 写入

    /// 给一条已经写入的感知数据附上它的图像。
    ///
    /// **调用前提**（这是采集路径，不经过访问主体）：
    /// - `image` 必须来自落盘前的永久脱敏（`AmaiBridge.PermanentRedaction.prepareForStorage`）。类型不让任意的 `CGImage` 进来，
    ///   但 `RedactedImage.alreadyRedacted` 的调用者对"已脱敏"这句话负责。脱敏失败时调 `markImageWithheld`，不要调这里。
    /// - 对应的感知数据已经由 `write(_:)` 写入；这里不创建它。
    /// - 图像与这条感知数据的内容块来自同一幅画面：按权限的遮挡在读取时用它们的坐标。
    ///
    /// 同屏去重：与同一个面（scope + display_id + window_id）上一张已存的图像逐像素相同时复用它，不写文件。
    /// 落盘：临时文件 → 同步 → 改名 → 一个事务里插入图像的行并更新感知数据。时间落在已删除时间段内的不写。
    /// 编码与哈希在调用方的任务里同步完成（一张全屏图几十到上百毫秒），不占数据库的写锁。
    ///
    /// - Throws: `ImageStoreError`（编码或文件失败——此时没有任何东西被保存）与数据库错误。
    @discardableResult
    public func attachImage(
        _ image: RedactedImage, to observationId: String, quality: Double = ImageCodec.defaultHEICQuality
    ) async throws -> ImageAttachOutcome {
        guard let blobs else { return .noBlobStore }
        // 哈希对脱敏之后的像素计算。
        guard let hash = ImageCodec.pixelHash(image.image) else { throw ImageStoreError.hashingFailed }
        let meta = ImageMeta(
            hash: hash, width: image.image.width, height: image.image.height, state: image.state,
            redactionVersion: image.redactionVersion, maskedRegions: image.maskedRegions
        )
        // 先看不写文件能不能了结：去重命中、墓碑、感知数据不存在都在这一步返回，省掉一次编码。
        return try await commitImage(meta, observationId: observationId, blobs: blobs) {
            guard let data = ImageCodec.heic(image.image, quality: quality) else { throw ImageStoreError.encodingFailed }
            return data
        }
    }

    /// 给一条已经写入的感知数据附上一张已封装（已永久脱敏、已编码）的图像。调用前提与同屏去重、落盘的步骤同上一个方法；
    /// 区别只是编码已经在采集设备上做过（`ImageSealing`），这里原样写下这些字节。存储只收 HEIC。
    @discardableResult
    public func attachImage(_ image: EncodedImage, to observationId: String) async throws -> ImageAttachOutcome {
        guard let blobs else { return .noBlobStore }
        guard image.format == .heic else { throw ImageStoreError.encodingFailed }
        let meta = ImageMeta(
            hash: image.pixelDigest, width: image.width, height: image.height, state: image.redactionState,
            redactionVersion: image.redactionVersion, maskedRegions: image.redactionRegions
        )
        return try await commitImage(meta, observationId: observationId, blobs: blobs) { image.data }
    }

    /// 一张已脱敏图像入库所需的元数据（不含像素）。
    private struct ImageMeta {
        /// 脱敏之后的像素的哈希（同屏去重）。
        let hash: Data
        let width: Int
        let height: Int
        let state: RedactedImage.State
        let redactionVersion: Int
        let maskedRegions: Int
    }

    /// 两次提交：先不带文件（去重命中、墓碑、感知数据不存在都在这一步了结），需要文件时再取得字节、写文件、带着文件提交。
    private func commitImage(
        _ meta: ImageMeta, observationId: String, blobs: BlobDirectory, data: () throws -> Data
    ) async throws -> ImageAttachOutcome {
        let first = try await writer.write { db in
            try Self.commitImage(meta, observationId: observationId, file: nil, in: db)
        }
        guard case .needsFile(let wallTime) = first else { return first.outcome }
        let data = try data()
        let path = BlobDirectory.newRelativePath(day: BlobDirectory.dayName(for: Date(timeIntervalSince1970: wallTime)), format: .heic)
        try blobs.write(data, to: path)
        let second: ImageCommit
        do {
            second = try await writer.write { db in
                try Self.commitImage(meta, observationId: observationId, file: NewBlobFile(path: path, bytes: data.count, format: .heic), in: db)
            }
        } catch {
            blobs.remove(path)
            throw error
        }
        // 编码期间情况变了（被删除、进了墓碑、别的写入先存了同一张图）：刚写的文件没有被任何行引用，删掉。
        if case .done(_, usedFile: false) = second { blobs.remove(path) }
        return second.outcome
    }

    private struct NewBlobFile {
        let path: String
        let bytes: Int
        let format: ImageCodec.Format
    }

    private enum ImageCommit {
        case done(ImageAttachOutcome, usedFile: Bool)
        /// 需要先把文件写出来再提交。带着感知数据的时间（决定文件放进哪个日期目录）。
        case needsFile(wallTime: Double)

        var outcome: ImageAttachOutcome {
            switch self {
            case .done(let outcome, _): outcome
            // 第二次提交带着文件，不会再回到这个状态。
            case .needsFile: .observationMissing
            }
        }
    }

    /// 在写事务里决定这张图怎样入库。两次调用（先不带文件，再带文件）走同一段判断：第二次时情况可能已经变了。
    private static func commitImage(
        _ image: ImageMeta, observationId: String, file: NewBlobFile?, in db: Database
    ) throws -> ImageCommit {
        let hash = image.hash
        guard let row = try Row.fetchOne(
            db, sql: "SELECT wall_time, scope, display_id, window_id, image_state FROM observation WHERE id = ?", arguments: [observationId]
        ) else { return .done(.observationMissing, usedFile: false) }
        let time: Double = row["wall_time"]
        if try Bool.fetchOne(
            db, sql: "SELECT EXISTS(SELECT 1 FROM tombstone WHERE start_time <= ? AND end_time >= ?)", arguments: [time, time]
        ) == true {
            return .done(.tombstoned, usedFile: false)
        }
        let state: String = row["image_state"]
        guard state == "none" else { return .done(.alreadyResolved(state: state), usedFile: false) }

        // 同屏去重：这个面上、这条感知数据之前最近的一张已存图像。
        if let previous = try Row.fetchOne(
            db,
            sql: """
                SELECT b.id, b.hash, b.redaction_version FROM observation p JOIN blob b ON b.id = p.image_blob_id
                WHERE p.image_blob_id IS NOT NULL AND p.scope = ? AND p.display_id IS ? AND p.window_id IS ?
                  AND p.wall_time <= ? AND p.id != ?
                ORDER BY p.wall_time DESC LIMIT 1
                """,
            arguments: [row["scope"] as String, row["display_id"] as Int64?, row["window_id"] as Int64?, time, observationId]
        ), (previous["hash"] as Data) == hash {
            let blobId: Int64 = previous["id"]
            // 像素相同，说明按新版本的规则脱敏得到的也是这张图：已存的那张可以直接算作新版本。
            if image.redactionVersion > (previous["redaction_version"] as Int) {
                try db.execute(sql: "UPDATE blob SET redaction_version = ? WHERE id = ?", arguments: [image.redactionVersion, blobId])
            }
            try db.execute(
                sql: "UPDATE observation SET image_state = 'stored', image_blob_id = ?, image_withheld_reason = NULL WHERE id = ?",
                arguments: [blobId, observationId]
            )
            return .done(.reused(blobId: blobId), usedFile: false)
        }
        guard let file else { return .needsFile(wallTime: time) }
        try db.execute(
            sql: """
                INSERT INTO blob (hash, path, bytes, width, height, format, redaction_state, redaction_version, redaction_regions, first_seen)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                hash, file.path, file.bytes, image.width, image.height, file.format.rawValue,
                image.state.rawValue, image.redactionVersion, image.maskedRegions, time,
            ]
        )
        let blobId = db.lastInsertedRowID
        try db.execute(
            sql: "UPDATE observation SET image_state = 'stored', image_blob_id = ?, image_withheld_reason = NULL WHERE id = ?",
            arguments: [blobId, observationId]
        )
        return .done(.stored(blobId: blobId, bytes: file.bytes), usedFile: true)
    }

    /// 永久脱敏没能完成（或编码失败）：记下这条感知数据的图像没有保存，以及原因。原因是枚举值，不含内容。
    /// 只在图像还没有结论时生效；返回是否记下了。
    @discardableResult
    public func markImageWithheld(observationId: String, reason: ImageWithheldReason) async throws -> Bool {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE observation SET image_state = 'withheld', image_withheld_reason = ? WHERE id = ? AND image_state = 'none'",
                arguments: [reason.rawValue, observationId]
            )
            return db.changesCount > 0
        }
    }

    // MARK: - 读取

    /// 读取一条感知数据的图像，按访问主体的权限遮挡（方案 §4.10）。落盘的文件不被修改。
    ///
    /// 判断的顺序：
    /// 1. 主体在感知数据范围的可见性。下游 Agent 没有授权、云端引擎没有被选为引擎时抛 `StoreError.accessDenied`。
    /// 2. 图像的独立授权（默认关闭）。没有时返回 `.denied(.imagesNotAuthorized)`——不管这条感知数据存不存在。
    /// 3. 这条感知数据不存在，或主体看不到其中任何内容（与 `observation(id:as:)` 同一个条件）：返回 nil，两者不可区分。
    /// 4. 权限遮挡：图像整体的等级取所在上下文的应用等级与窗口标题等级中较高的一个（任一未分类即未分类，L4 压过未分类；没有标题时只看应用）；
    ///    内容块按各自的等级与坐标处理。主体看不到的块涂黑；涂不了（没有坐标、坐标不完整、文字被截断）或整体等级不允许时拒绝整张。
    ///    用户本人之外的主体取不到没有文字识别结果的图像：不知道上面有什么。
    /// 5. 图像是否还在：没有、未保存、已过期、文件缺失。
    ///
    /// 先判权限、后报有无：被拒绝的主体不会知道这张图在不在。
    /// - Parameter maxHeight: 给出时按这个高度等比缩小（在遮挡之后）。
    public func observationImage(id: String, as principal: AccessPrincipal, maxHeight: Int? = nil) async throws -> ObservationImage? {
        enum Plan {
            case result(ObservationImage?)
            case load(path: String, format: String, boxes: [OCRBox], disclosure: Disclosure)
        }
        let plan: Plan = try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: .observation, in: db)
            guard try Self.imagesAllowed(for: principal, in: db) else { return .result(.denied(.imagesNotAuthorized)) }
            guard let id = try Self.resolveObservationId(id, in: db) else { return .result(nil) }
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT o.image_state, o.ocr_state, o.text_content_id, o.ax_content_id,
                           x.window_title, x.app_level, x.title_level,
                           t.layout_complete, t.truncated, b.path, b.format
                    FROM observation o
                    JOIN context x ON x.id = o.context_id
                    LEFT JOIN content t ON t.id = o.text_content_id
                    LEFT JOIN blob b ON b.id = o.image_blob_id
                    WHERE o.id = ?
                    """,
                arguments: [id]
            ) else { return .result(nil) }
            let blocks = try (row["text_content_id"] as Int64?).map { try Self.blocks(of: $0, in: db) } ?? []
            // 辅助功能的内容块：坐标相对窗口的完整范围，而图像只覆盖窗口在截图上可见的部分，两者对不上。
            // 所以它们在图上不能定位——主体看不到的辅助功能内容块按"没有坐标"处理，`PermissionMask` 因此拒绝整张图。
            let axBlocks = try (row["ax_content_id"] as Int64?).map { try Self.blocks(of: $0, in: db) } ?? []
            let hasTitle = (row["window_title"] as String?) != nil
            let appLevel: Int? = row["app_level"], titleLevel: Int? = row["title_level"]
            // 与 `observation(id:as:)` 相同的"有没有任何可见内容"。
            guard (blocks + axBlocks).contains(where: { visibility.allows($0.privacyLevel?.rawValue) })
                || visibility.allows(appLevel) || (hasTitle && visibility.allows(titleLevel))
            else { return .result(nil) }

            var boxes: [OCRBox] = []
            if visibility != .everything {
                // 文字识别没有做成（失败、被跳过）：图上的内容没有经过任何检查。
                guard ["fresh", "reused", "empty"].contains(row["ocr_state"] as String) else { return .result(.denied(.textUnavailable)) }
                let decision = PermissionMask.decide(
                    blocks: blocks.map { PermissionMask.Block(box: $0.box, level: $0.privacyLevel) }
                        + axBlocks.map { PermissionMask.Block(box: nil, level: $0.privacyLevel) },
                    baseLevel: Self.imageBaseLevel(appLevel: appLevel, titleLevel: titleLevel, hasTitle: hasTitle),
                    // 被截断的文字：图上有一部分文字不在内容块里。
                    layoutComplete: (row["layout_complete"] as Bool? ?? true) && !(row["truncated"] as Bool? ?? false),
                    allows: { visibility.allows($0?.rawValue) }
                )
                switch decision {
                case .full: break
                case .masked(let hidden): boxes = hidden
                case .denied(.imageLevel): return .result(.denied(.imageLevel))
                case .denied(.unlocatedContent): return .result(.denied(.unlocatedContent))
                case .denied(.incompleteLayout): return .result(.denied(.incompleteLayout))
                }
            }

            switch row["image_state"] as String {
            case "stored":
                guard let path = row["path"] as String?, let format = row["format"] as String? else {
                    return .result(.unavailable(.fileMissing))
                }
                // 走到这里，图像整体对主体是可见的：应用与标题的等级、没被涂黑的内容块的等级都算披露。
                var disclosure = Disclosure.nothing
                disclosure.include(appLevel.flatMap(PrivacyLevel.init(rawValue:)))
                if hasTitle { disclosure.include(titleLevel.flatMap(PrivacyLevel.init(rawValue:))) }
                for block in blocks where visibility.allows(block.privacyLevel?.rawValue) { disclosure.include(block.privacyLevel) }
                return .load(path: path, format: format, boxes: boxes, disclosure: disclosure)
            case "withheld":
                // 没保存的原因是"这屏上有处理不了的凭据"：与脱敏处数一样，只告诉用户本人。
                return .result(.unavailable(principal == .owner ? .withheld : .none))
            case "expired":
                return .result(.unavailable(.expired))
            default:
                return .result(.unavailable(.none))
            }
        }
        guard case .load(let path, let format, let boxes, let disclosure) = plan else {
            if case .result(let result) = plan { return result }
            return nil
        }
        guard let blobs, let data = blobs.read(path) else { return .unavailable(.fileMissing) }
        guard let stored = ImageCodec.Format(rawValue: format), var image = ImageCodec.decode(data, expecting: stored) else {
            return .unavailable(.unreadable)
        }
        if !boxes.isEmpty {
            // 遮挡失败时不退回原图。
            guard let masked = ImageMasking.mask(image, boxes: boxes) else { return .denied(.maskingFailed) }
            image = masked
        }
        if let maxHeight {
            guard let scaled = ImageCodec.downscaled(image, maxHeight: maxHeight) else { throw ImageStoreError.scalingFailed }
            image = scaled
        }
        return .image(image, masked: boxes.count, disclosure: disclosure)
    }

    /// 图像整体的等级（内容块之外的像素）：应用等级与窗口标题等级中较高的一个；没有标题时只看应用。
    ///
    /// 任一未分类则未分类（nil）——**除非另一个是 L4**：未分类对引擎是放行的，L4 不是，
    /// 所以 L4 必须压过未分类，否则"应用未分类、标题是 L4"的画面会以图像的形式交给引擎。
    /// 这样对每一种主体都有：整体可见 ⇔ 应用与标题各自都可见。
    /// 数据库里出现认不得的等级值时按 L4 处理，而不是当成未分类。
    static func imageBaseLevel(appLevel: Int?, titleLevel: Int?, hasTitle: Bool) -> PrivacyLevel? {
        let levels = [appLevel] + (hasTitle ? [titleLevel] : [])
        let known = levels.compactMap { $0 }.map { PrivacyLevel(rawValue: $0) ?? .cloudProhibited }
        if known.contains(.cloudProhibited) { return .cloudProhibited }
        guard known.count == levels.count else { return nil }
        return known.max()
    }
}

// MARK: - 按时间段列出图像

extension AmaiDatabase {
    /// 这段时间里保存了图像的感知数据，按时间排序，均匀抽取至多 `limit` 条。
    /// 有焦点窗口的画面时只取它们（那是用户在看的东西），没有时才取其他窗口与整屏。
    /// 只列出主体至少能看到应用或标题的；能不能真的取到图像（涂黑、拒绝）仍由 `observationImage(id:as:)` 决定。
    public func observationFrames(from: Date, to: Date, limit: Int, as principal: AccessPrincipal) async throws -> [ObservationFrame] {
        guard limit > 0, to >= from else { return [] }
        let frames: [ObservationFrame] = try await writer.read { db in
            let visibility = try Self.visibility(for: principal, scope: .observation, in: db)
            // 没有图像授权的主体连"哪些时刻有图"也不告诉。
            guard try Self.imagesAllowed(for: principal, in: db) else { return [] }
            let app = visibility.condition("x.app_level")
            let title = visibility.condition("x.title_level")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT o.id, o.wall_time, o.is_focused,
                           CASE WHEN \(app.sql) THEN x.app_name END AS app_name,
                           CASE WHEN \(title.sql) THEN x.window_title END AS window_title
                    FROM observation o
                    JOIN context x ON x.id = o.context_id
                    WHERE o.image_blob_id IS NOT NULL AND o.wall_time >= ? AND o.wall_time <= ?
                      AND (\(app.sql) OR (x.window_title IS NOT NULL AND \(title.sql)))
                    ORDER BY o.wall_time
                    """,
                arguments: app.arguments + title.arguments + [from.timeIntervalSince1970, to.timeIntervalSince1970]
                    + app.arguments + title.arguments
            )
            return rows.map {
                ObservationFrame(
                    id: $0["id"], time: Date(timeIntervalSince1970: $0["wall_time"]),
                    appName: $0["app_name"], windowTitle: $0["window_title"], isFocused: $0["is_focused"]
                )
            }
        }
        let focused = frames.filter(\.isFocused)
        return Self.evenlySampled(focused.isEmpty ? frames : focused, limit: limit)
    }

    static func evenlySampled<T>(_ items: [T], limit: Int) -> [T] {
        guard items.count > limit else { return items }
        if limit == 1 { return [items[items.count / 2]] }
        let step = Double(items.count - 1) / Double(limit - 1)
        return (0..<limit).map { items[Int((Double($0) * step).rounded())] }
    }
}
