import AmaiCore
import AmaiProtocol
import CryptoKit
import Darwin
import Foundation
import GRDB
import SwiftProtobuf

/// 采集设备上的持久化发件箱（host-client-architecture §5.5、§6.4、§11.1；ADR-0021）。
///
/// **只放已封装的内容**（ADR-0020）：记录体是 `SealedBatch` / `RecognitionCompletion` / `GapNotice` 的 protobuf，图像是已经永久脱敏、
/// 编码好的文件。未脱敏的文字与画面从不进入这里——它们只在采集器与封装的内存里。
///
/// 布局（`directory`，默认 `~/Library/Application Support/Amai/outbox`，目录 0700、文件 0600）：
/// ```
/// outbox/
/// ├── outbox.sqlite(-wal/-shm)   记录、图像清单、事后识别的等待队列、删除过的时间段、死信（只有元数据）
/// └── blobs/<sha256>             已封装的图像文件（先写临时文件、同步、改名，再写引用它的记录）
/// ```
/// 不另做应用层加密：与原始缓冲（`raw/`，存的还是未脱敏的画面）同样依靠用户目录的权限与系统的磁盘加密（FileVault），见 §11.1 第 8 条。
///
/// 语义：
/// - 每条记录在一个事务里写入，带流内单调递增、不复用的序号（流标识存在这里；发件箱丢失或重建时换一个新的流）。
///   崩溃时没提交的那条不存在，已提交的不丢；图像文件先落盘，没被记录引用的文件在下次打开时清掉。
/// - 只依据 Hub 的结论删除记录：逐条（序号与本地版本都对上），或序号不大于连续确认水位。
/// - 有上限（条数、字节、保留期限）。超出时不静默丢弃：先去掉最旧记录的图像，再丢最旧的整条，每段被丢的序号由一条**缺口声明**占住
///   （reason：capacity / retention；图像另记一条只占自己序号的缺口）。用户删除时间段、Hub 下发墓碑时同样以缺口（erased）占住序号，
///   被删的批次因此不会再补传出去，Hub 的水位也能前进。
/// - 删除过的时间段（本机删除与 Hub 的墓碑）记在这里、不过期：之后落在其中的批次与补写不再写入。
public final class Outbox: Sendable {
    public struct Limits: Sendable, Equatable {
        /// 记录条数上限（含缺口声明）。
        public var maxRecords = 50_000
        /// 记录体与图像文件的总字节上限。
        public var maxBytes: Int64 = 2 << 30
        /// 采集时间早于这么久的批次与补写放弃上传（缺口，reason = retention）。nil 表示不按时间放弃。
        public var maxAge: TimeInterval? = 30 * 86400
        /// 超出上限时裁到上限的这个比例：不在每次追加时都产生一条缺口。
        public var trimTarget = 0.9

        public init() {}
    }

    public enum Kind: String, Sendable, Equatable {
        case batch, recognition, gap
    }

    public struct BlobInfo: Sendable, Equatable {
        public let sha256: String
        public let contentType: String
        public let bytes: Int64
        public let uploaded: Bool
    }

    /// 一条待上传的记录。`token` 是这条记录在本机的版本：同一个序号的记录被缺口替换之后 token 变化，旧的结论不会删掉新的记录。
    public struct Record: Sendable, Equatable {
        public let seq: Int64
        public let lastSeq: Int64
        public let token: Int64
        public let kind: Kind
        /// 批次标识（批次）或面的标识（补写）；缺口为 nil。
        public let itemId: String?
        public let body: Data
        public let wallTime: Date?
        public let attempts: Int
        public let blobs: [BlobInfo]
    }

    public enum AppendResult: Sendable, Equatable {
        case appended(seq: Int64)
        /// 落在删除过的时间段里：没有写入。
        case erased
    }

    public struct Counts: Sendable, Equatable {
        public var records = 0
        public var batches = 0
        public var recognitions = 0
        public var gaps = 0
        /// 记录体与图像文件的字节。
        public var bytes: Int64 = 0
        public var blobs = 0
        public var deadLetters = 0
        public var deferredTasks = 0
        public var pendingHubErases = 0
        /// 启动以来（持久化）声明过的缺口与其中丢弃的批次、图像。
        public var gapsDeclared = 0
        public var droppedBatches = 0
        public var droppedImages = 0
    }

    public struct PendingErase: Sendable, Equatable {
        public let id: Int64
        public let start: Date
        public let end: Date
    }

    public let directory: URL
    public let limits: Limits
    /// 发件流标识。发件箱重建（目录丢失或打不开）时换一个新的。
    public let streamId: String
    /// 打开时发现原来的发件箱无法读取、已改名留在旁边（`outbox.unreadable-<时间>`）。
    public let recoveredFrom: URL?

    let queue: DatabaseQueue
    let blobDirectory: URL
    /// 图像文件按内容哈希命名，相同的画面只有一份文件。"写文件 + 插入引用它的记录"与"删除记录、释放没人引用的图像 + 删文件"
    /// 各自不在一个事务里，所以要互斥：否则一条记录的结论刚释放某张图、另一条记录又追加了同一张图时，事后删文件会删掉新记录要用的那份，
    /// 上传时缺图（2026-12-24 日常实例出现过一次）。孤儿文件清扫也在其中。可重入：追加的路径里会调用清扫。
    private let blobFiles = NSRecursiveLock()
    private let now: @Sendable () -> Date
    /// 测试用的故障点：图像文件已落盘、记录还没提交时调用（抛错即模拟写到一半中断）。
    let beforeCommit: (@Sendable () throws -> Void)?
    /// 测试用：批次的图像文件已落盘、记录的事务还没开始时调用（用来让别的线程在这时释放同一张图）。
    let afterImageFiles: (@Sendable () -> Void)?

    public convenience init(directory: URL, limits: Limits = Limits(), now: @escaping @Sendable () -> Date = { Date() }) throws {
        try self.init(directory: directory, limits: limits, now: now, beforeCommit: nil)
    }

    init(
        directory: URL, limits: Limits, now: @escaping @Sendable () -> Date, beforeCommit: (@Sendable () throws -> Void)?,
        afterImageFiles: (@Sendable () -> Void)? = nil
    ) throws {
        self.directory = directory
        self.limits = limits
        self.now = now
        self.beforeCommit = beforeCommit
        self.afterImageFiles = afterImageFiles
        blobDirectory = directory.appendingPathComponent("blobs", isDirectory: true)
        var recovered: URL?
        let opened: DatabaseQueue
        do {
            opened = try Self.open(directory)
        } catch {
            // 打不开（文件损坏、迁移失败）：原样改名留在旁边，换一个新的发件箱与新的流（ADR-0021：本地缓冲丢失后开始新的流）。
            // 改名留下的是已封装的内容；不自动删除。
            let aside = directory.deletingLastPathComponent()
                .appendingPathComponent("\(directory.lastPathComponent).unreadable-\(Int(now().timeIntervalSince1970))", isDirectory: true)
            AmaiLog.logger("hub-ingest.outbox").error("outbox unreadable (\(String(describing: type(of: error)), privacy: .public)); moved aside, starting a new stream")
            try FileManager.default.moveItem(at: directory, to: aside)
            recovered = aside
            opened = try Self.open(directory)
        }
        queue = opened
        recoveredFrom = recovered
        Self.removeSetAside(next: directory, olderThan: Self.setAsideLifetime, now: now())
        streamId = try opened.write { db in
            if let existing = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'stream_id'") { return existing }
            let created = "mac-" + UUID().uuidString.lowercased()
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('stream_id', ?)", arguments: [created])
            return created
        }
        Self.restrictPermissions(directory)
        try sweepOrphanFiles()
    }

    // MARK: - 打不开而改名留下的发件箱

    /// 改名留下的发件箱最多保留这么久（之后删除）。
    public static let setAsideLifetime: TimeInterval = 30 * 86400

    /// 与 `directory` 同级、打不开时改名留下的发件箱（`<名字>.unreadable-<时间>`）。
    static func setAside(next directory: URL) -> [(url: URL, createdAt: Date)] {
        let prefix = directory.lastPathComponent + ".unreadable-"
        let parent = directory.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) }.map { name in
            let stamp = TimeInterval(name.dropFirst(prefix.count)) ?? 0
            return (parent.appendingPathComponent(name, isDirectory: true), Date(timeIntervalSince1970: stamp))
        }
    }

    /// 删除改名留下的发件箱：`olderThan` 为 nil 时全部删除（时间段删除用：里面的记录无法按时间段处理），否则只删超过期限的。
    /// 返回删除的个数。日志只有个数。
    @discardableResult
    static func removeSetAside(next directory: URL, olderThan age: TimeInterval?, now: Date) -> Int {
        var removed = 0
        for item in setAside(next: directory) where age.map({ now.timeIntervalSince(item.createdAt) > $0 }) ?? true {
            if (try? FileManager.default.removeItem(at: item.url)) != nil { removed += 1 }
        }
        if removed > 0 {
            AmaiLog.logger("hub-ingest.outbox").notice("removed \(removed) unreadable outbox(es) that had been set aside")
        }
        return removed
    }

    // MARK: - 打开

    static func open(_ directory: URL) throws -> DatabaseQueue {
        try makePrivateDirectory(directory)
        try makePrivateDirectory(directory.appendingPathComponent("blobs", isDirectory: true))
        var configuration = Configuration()
        configuration.label = "amai.outbox"
        configuration.prepareDatabase { db in
            // 每次提交都同步：已经交给发件箱的记录在断电之后也还在。
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = FULL")
        }
        let queue = try DatabaseQueue(path: directory.appendingPathComponent("outbox.sqlite").path, configuration: configuration)
        try migrator.migrate(queue)
        return queue
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);
                CREATE TABLE record (
                    seq INTEGER PRIMARY KEY,
                    last_seq INTEGER NOT NULL,
                    token INTEGER NOT NULL,
                    kind TEXT NOT NULL CHECK (kind IN ('batch', 'recognition', 'gap')),
                    item_id TEXT,
                    wall_time REAL,
                    body BLOB NOT NULL,
                    digest BLOB NOT NULL,
                    bytes INTEGER NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    next_attempt REAL NOT NULL DEFAULT 0,
                    last_reason TEXT
                );
                CREATE INDEX record_wall_time ON record(wall_time) WHERE wall_time IS NOT NULL;
                CREATE INDEX record_next_attempt ON record(next_attempt, seq);
                CREATE TABLE blob (
                    sha256 TEXT PRIMARY KEY NOT NULL,
                    content_type TEXT NOT NULL,
                    bytes INTEGER NOT NULL,
                    uploaded INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE record_blob (
                    seq INTEGER NOT NULL REFERENCES record(seq) ON DELETE CASCADE,
                    sha256 TEXT NOT NULL REFERENCES blob(sha256),
                    PRIMARY KEY (seq, sha256)
                ) WITHOUT ROWID;
                CREATE INDEX record_blob_sha ON record_blob(sha256);
                CREATE TABLE dead_letter (
                    seq INTEGER PRIMARY KEY,
                    kind TEXT NOT NULL,
                    item_id TEXT,
                    wall_time REAL,
                    reason TEXT NOT NULL,
                    at REAL NOT NULL
                );
                CREATE TABLE deferred (
                    observation_id TEXT PRIMARY KEY NOT NULL,
                    batch_id TEXT NOT NULL,
                    wall_time REAL NOT NULL,
                    same_as TEXT,
                    reason TEXT NOT NULL,
                    raw_ref TEXT NOT NULL,
                    region_x REAL NOT NULL, region_y REAL NOT NULL, region_w REAL NOT NULL, region_h REAL NOT NULL,
                    coverage_x REAL NOT NULL, coverage_y REAL NOT NULL, coverage_w REAL NOT NULL, coverage_h REAL NOT NULL,
                    frame_x REAL, frame_y REAL, frame_w REAL, frame_h REAL,
                    visible_parts TEXT,
                    scope TEXT NOT NULL,
                    app_name TEXT, bundle_id TEXT, window_title TEXT,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    retry_after REAL
                );
                CREATE INDEX deferred_queue ON deferred(wall_time) WHERE same_as IS NULL;
                CREATE INDEX deferred_batch ON deferred(batch_id);
                CREATE TABLE erased_range (
                    id INTEGER PRIMARY KEY,
                    start_time REAL NOT NULL,
                    end_time REAL NOT NULL,
                    host_tombstone INTEGER,
                    host_erased INTEGER NOT NULL,
                    created_at REAL NOT NULL
                );
                """)
        }
        // 从换下来的发件箱并进来的记录（`adopt`）：原来的流与序号。中途被杀后重来时据此不重复写入。
        migrator.registerMigration("v2-adopted") { db in
            try db.execute(sql: "CREATE TABLE adopted (stream_id TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY (stream_id, seq)) WITHOUT ROWID")
        }
        return migrator
    }

    static func makePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(url.path, 0o700)
    }

    static func restrictPermissions(_ directory: URL) {
        for name in ["outbox.sqlite", "outbox.sqlite-wal", "outbox.sqlite-shm"] {
            _ = chmod(directory.appendingPathComponent(name).path, 0o600)
        }
    }

    /// 没有被任何图像行引用的文件（写到一半中断留下的临时文件、记录提交之前崩溃留下的图像）删掉。
    func sweepOrphanFiles() throws {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        let known = Set(try queue.read { db in try String.fetchAll(db, sql: "SELECT sha256 FROM blob") })
        let names = (try? FileManager.default.contentsOfDirectory(atPath: blobDirectory.path)) ?? []
        for name in names where !known.contains(name) {
            try? FileManager.default.removeItem(at: blobDirectory.appendingPathComponent(name))
        }
    }

    // MARK: - 追加

    /// 追加一个已封装的批次（与它引用的图像、需要事后识别的面）。落在删除过的时间段里的不写。
    @discardableResult
    public func append(_ batch: SealedBatch) throws -> AppendResult {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        var batch = batch
        // 图像先落盘（校验内容哈希），再在一个事务里写引用它的记录。
        var images: [(sha: String, type: String, bytes: Int64)] = []
        for index in batch.surfaces.indices {
            guard case .encoded(let image) = batch.surfaces[index].image else { continue }
            guard let type = Self.contentType(image.format), Self.sha256(image.data) == image.sha256 else {
                // 字节与声明的哈希对不上（不该发生）：这张图不交出去，文字照常。
                AmaiLog.logger("hub-ingest.outbox").error("sealed image does not match its hash; not queued")
                batch.surfaces[index].image = nil
                continue
            }
            try writeBlobFile(image.sha256, image.data)
            images.append((image.sha256, type, Int64(image.data.count)))
        }
        afterImageFiles?()
        let body = batch.protobuf()
        let deferrals = batch.surfaces.compactMap { surface -> (SealedSurface, DeferredRecognition)? in
            surface.local.deferral.map { (surface, $0) }
        }
        let wallTime = batch.wallTime.timeIntervalSince1970
        let batchId = batch.id.uuidString
        var released: [String] = []
        let result: AppendResult = try queue.write { db in
            if try Self.isErased(wallTime, db) { return .erased }
            let seq = try Self.insertRecord(db, kind: .batch, itemId: batchId, wallTime: wallTime, body: body, blobs: images)
            for (surface, deferral) in deferrals {
                try Self.insertDeferred(db, surface: surface, deferral: deferral, batchId: batchId, wallTime: wallTime)
            }
            try beforeCommit?()
            released = try enforceLimits(db)
            return .appended(seq: seq)
        }
        removeBlobFiles(released)
        if case .erased = result {
            // 记录没有写，图像文件也就没有被引用。
            try? sweepOrphanFiles()
        }
        return result
    }

    /// 已封装的补写在一个事务里：只写还在等待中的面（取出等待记录、追加补写）。已不在等待中的计入 `gone`。
    /// 返回每条补写与它所在批次的时间（nil：已不在等待中，没有写入）。
    public func complete(_ completions: [RecognitionCompletion]) throws -> [(completion: RecognitionCompletion, wallTime: Date?)] {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        var images: [String: (type: String, bytes: Int64)] = [:]
        var prepared: [RecognitionCompletion] = []
        for var completion in completions {
            if case .encoded(let image) = completion.image {
                if let type = Self.contentType(image.format), Self.sha256(image.data) == image.sha256 {
                    try writeBlobFile(image.sha256, image.data)
                    images[completion.surfaceId] = (type, Int64(image.data.count))
                } else {
                    completion.image = nil
                }
            }
            prepared.append(completion)
        }
        var released: [String] = []
        let out: [(RecognitionCompletion, Date?)] = try queue.write { db in
            var out: [(RecognitionCompletion, Date?)] = []
            // 与主数据库的补写同一个次序（`completeDeferredRecognition`）：指向别人的先写，被指向的最后。
            // Hub 按序号处理，内容的 first_seen 因此与进程内相同。
            var followers = Set<String>()
            for completion in prepared {
                if try String.fetchOne(db, sql: "SELECT same_as FROM deferred WHERE observation_id = ?", arguments: [completion.surfaceId]) != nil {
                    followers.insert(completion.surfaceId)
                }
            }
            let ordered = prepared.filter { followers.contains($0.surfaceId) } + prepared.filter { !followers.contains($0.surfaceId) }
            for completion in ordered {
                guard let time = try Double.fetchOne(
                    db, sql: "SELECT wall_time FROM deferred WHERE observation_id = ?", arguments: [completion.surfaceId]
                ) else {
                    out.append((completion, nil))
                    continue
                }
                try db.execute(sql: "DELETE FROM deferred WHERE observation_id = ?", arguments: [completion.surfaceId])
                // 与主数据库的 ON DELETE SET NULL 相同：指向它的各条改为自己排队。
                try db.execute(sql: "UPDATE deferred SET same_as = NULL WHERE same_as = ?", arguments: [completion.surfaceId])
                if try Self.isErased(time, db) {
                    out.append((completion, nil))
                    continue
                }
                var blobs: [(String, String, Int64)] = []
                if case .encoded(let image) = completion.image, let info = images[completion.surfaceId] {
                    blobs.append((image.sha256, info.type, info.bytes))
                }
                _ = try Self.insertRecord(db, kind: .recognition, itemId: completion.surfaceId, wallTime: time, body: completion.protobuf(), blobs: blobs)
                out.append((completion, Date(timeIntervalSince1970: time)))
            }
            try beforeCommit?()
            released = try enforceLimits(db)
            return out
        }
        removeBlobFiles(released)
        try? sweepOrphanFiles()
        return out
    }

    /// 追加一条补写的画面（文字已经由 `complete` 追加过；这一条带着同样的文字与画面，Hub 对已补上的面只附图）。
    @discardableResult
    public func appendRecognitionImage(_ completion: RecognitionCompletion, wallTime: Date) throws -> AppendResult {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        var blobs: [(String, String, Int64)] = []
        var completion = completion
        if case .encoded(let image) = completion.image {
            guard let type = Self.contentType(image.format), Self.sha256(image.data) == image.sha256 else {
                completion.image = nil
                return .erased
            }
            try writeBlobFile(image.sha256, image.data)
            blobs.append((image.sha256, type, Int64(image.data.count)))
        }
        let time = wallTime.timeIntervalSince1970
        let body = completion.protobuf()
        var released: [String] = []
        let result: AppendResult = try queue.write { db in
            if try Self.isErased(time, db) { return .erased }
            let seq = try Self.insertRecord(db, kind: .recognition, itemId: completion.surfaceId, wallTime: time, body: body, blobs: blobs)
            released = try enforceLimits(db)
            return .appended(seq: seq)
        }
        removeBlobFiles(released)
        if case .erased = result { try? sweepOrphanFiles() }
        return result
    }

    @discardableResult
    static func insertRecord(
        _ db: Database, kind: Kind, itemId: String?, wallTime: Double?, body: Data, blobs: [(String, String, Int64)], seq fixed: Int64? = nil,
        lastSeq: Int64? = nil
    ) throws -> Int64 {
        let seq = try fixed ?? nextValue(db, "next_seq")
        let token = try nextValue(db, "next_token")
        try db.execute(
            sql: """
                INSERT INTO record (seq, last_seq, token, kind, item_id, wall_time, body, digest, bytes)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [seq, lastSeq ?? seq, token, kind.rawValue, itemId, wallTime, body, Data(SHA256.hash(data: body)), body.count]
        )
        for (sha, type, bytes) in blobs {
            try db.execute(
                sql: "INSERT INTO blob (sha256, content_type, bytes) VALUES (?, ?, ?) ON CONFLICT(sha256) DO NOTHING",
                arguments: [sha, type, bytes]
            )
            try db.execute(sql: "INSERT OR IGNORE INTO record_blob (seq, sha256) VALUES (?, ?)", arguments: [seq, sha])
        }
        return seq
    }

    /// 单调递增的计数器（从 1 开始），存在 meta 里，与使用它的记录同一个事务。
    static func nextValue(_ db: Database, _ key: String) throws -> Int64 {
        let current = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]).flatMap { Int64($0) } ?? 1
        try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: [key, String(current + 1)])
        return current
    }

    static func addCounter(_ db: Database, _ key: String, _ amount: Int) throws {
        guard amount != 0 else { return }
        let current = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]).flatMap { Int($0) } ?? 0
        try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: [key, String(current + amount)])
    }

    static func insertDeferred(_ db: Database, surface: SealedSurface, deferral: DeferredRecognition, batchId: String, wallTime: Double) throws {
        let parts: String? = deferral.visibleParts.isEmpty ? nil : String(
            decoding: try JSONEncoder().encode(deferral.visibleParts.map { [$0.x, $0.y, $0.width, $0.height] }), as: UTF8.self
        )
        let frame = surface.window?.frame
        let usableFrame = frame.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO deferred (
                    observation_id, batch_id, wall_time, same_as, reason, raw_ref,
                    region_x, region_y, region_w, region_h, coverage_x, coverage_y, coverage_w, coverage_h,
                    frame_x, frame_y, frame_w, frame_h, visible_parts, scope, app_name, bundle_id, window_title
                ) VALUES (?, ?, ?, (SELECT COALESCE(same_as, observation_id) FROM deferred WHERE observation_id = ?),
                          ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                surface.id.uuidString, batchId, wallTime, deferral.sameAs?.uuidString, deferral.reason, deferral.rawRef,
                deferral.region.x, deferral.region.y, deferral.region.width, deferral.region.height,
                Double(deferral.coverage.minX), Double(deferral.coverage.minY), Double(deferral.coverage.width), Double(deferral.coverage.height),
                usableFrame.map { Double($0.minX) }, usableFrame.map { Double($0.minY) },
                usableFrame.map { Double($0.width) }, usableFrame.map { Double($0.height) },
                parts, surface.scope.rawValue, surface.appName, surface.bundleId, surface.windowTitle,
            ]
        )
    }

    static func isErased(_ time: Double, _ db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS(SELECT 1 FROM erased_range WHERE start_time <= ? AND end_time >= ?)", arguments: [time, time]
        ) ?? false
    }

    // MARK: - 换下来的发件箱（重新配对之后，见 `SetAsideOutboxes`）

    /// 把 `source` 里的一条记录并进来：换成这个流的新序号，图像与还在等的事后识别一起带过来。一个事务；重复调用不重复写入。
    /// 落在这里删除过的时间段里的不写。调用方随后在 `source` 里结束这一条。
    func adopt(_ record: Record, from source: Outbox) throws {
        guard record.kind != .gap else { return }
        blobFiles.lock()
        defer { blobFiles.unlock() }
        var blobs: [(String, String, Int64)] = []
        for blob in record.blobs {
            guard let data = source.blobData(blob.sha256) else { throw CocoaError(.fileReadNoSuchFile) }
            try writeBlobFile(blob.sha256, data)
            blobs.append((blob.sha256, blob.contentType, blob.bytes))
        }
        let waiting = record.kind == .batch ? try source.deferredRows(batchId: record.itemId ?? "") : []
        let written = try queue.write { db -> Bool in
            let known = try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM adopted WHERE stream_id = ? AND seq = ?)", arguments: [source.streamId, record.seq]
            ) ?? false
            if known { return true }
            let time = record.wallTime?.timeIntervalSince1970
            if let time, try Self.isErased(time, db) { return false }
            try Self.insertRecord(db, kind: record.kind, itemId: record.itemId, wallTime: time, body: record.body, blobs: blobs)
            for row in waiting {
                let columns = Array(row.columnNames)
                try db.execute(
                    sql: "INSERT OR IGNORE INTO deferred (\(columns.joined(separator: ", "))) VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))",
                    arguments: StatementArguments(Array(row.databaseValues))
                )
            }
            try db.execute(sql: "INSERT INTO adopted (stream_id, seq) VALUES (?, ?)", arguments: [source.streamId, record.seq])
            try beforeCommit?()
            return true
        }
        if !written { try? sweepOrphanFiles() }
    }

    /// `source` 已经并完、不会再来：不必再记它的序号。
    func forgetAdopted(from streamId: String) throws {
        try queue.write { db in try db.execute(sql: "DELETE FROM adopted WHERE stream_id = ?", arguments: [streamId]) }
    }

    func deferredRows(batchId: String) throws -> [Row] {
        try queue.read { db in try Row.fetchAll(db, sql: "SELECT * FROM deferred WHERE batch_id = ? ORDER BY wall_time, observation_id", arguments: [batchId]) }
    }

    /// 还没送到的批次与补写：条数、字节与时间范围。
    func pending() throws -> (records: Int, bytes: Int64, start: Date?, end: Date?) {
        try queue.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, MIN(wall_time) AS a, MAX(wall_time) AS b FROM record WHERE kind != 'gap'")!
            return (
                row["n"], try Self.size(db).bytes, (row["a"] as Double?).map(Date.init(timeIntervalSince1970:)),
                (row["b"] as Double?).map(Date.init(timeIntervalSince1970:))
            )
        }
    }

    /// 只清这个发件箱里的一个时间段，不安排在 Hub 上的删除：这个发件箱现在不上传，Hub 上的删除由正在用的那个发件箱执行。
    func purgeWithoutHub(from start: Date, to end: Date) throws {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        let released = try queue.write { db -> [String] in
            try db.execute(
                sql: "INSERT INTO erased_range (start_time, end_time, host_erased, created_at) VALUES (?, ?, 1, ?)",
                arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970, now().timeIntervalSince1970]
            )
            return try purge(start: start, end: end, db)
        }
        removeBlobFiles(released)
        Self.removeSetAside(next: directory, olderThan: nil, now: now())
    }

    /// 按上限（主要是保留期限）裁剪一次：没有新的追加时也会过期。
    func trim() throws {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        removeBlobFiles(try queue.write { db in try enforceLimits(db) })
    }

    // MARK: - 上限

    /// 超出上限时按顺序裁剪：保留期限 → 最旧记录的图像 → 最旧的整条。每段被丢的都以缺口声明占住序号。返回不再被引用的图像文件。
    func enforceLimits(_ db: Database) throws -> [String] {
        var released: [String] = []
        let current = now()
        if let maxAge = limits.maxAge {
            let expired = try Self.records(db, sql: "kind != 'gap' AND wall_time < ?", arguments: [current.addingTimeInterval(-maxAge).timeIntervalSince1970])
            released += try drop(expired, reason: "retention", db)
        }
        var (count, bytes) = try Self.size(db)
        guard bytes > limits.maxBytes || count > limits.maxRecords else { return released }
        let targetBytes = Int64(Double(limits.maxBytes) * limits.trimTarget)
        let targetCount = Int(Double(limits.maxRecords) * limits.trimTarget)
        if bytes > limits.maxBytes {
            // 先去掉图像（从最旧的开始），文字保留。
            var stripped: [(seq: Int64, wallTime: Double?)] = []
            var droppedImages = 0
            let withImages = try Row.fetchAll(
                db, sql: "SELECT DISTINCT r.seq, r.wall_time FROM record r JOIN record_blob rb ON rb.seq = r.seq ORDER BY r.seq"
            )
            for row in withImages {
                guard bytes > targetBytes else { break }
                let seq: Int64 = row["seq"]
                let outcome = try stripImages(seq: seq, db)
                droppedImages += outcome.images
                released += outcome.released
                stripped.append((seq, row["wall_time"]))
                (count, bytes) = try Self.size(db)
            }
            if droppedImages > 0 {
                let times = stripped.compactMap(\.wallTime)
                try declareGap(db, reason: "capacity", batches: 0, images: droppedImages, start: times.min(), end: times.max())
                (count, bytes) = try Self.size(db)
            }
        }
        if bytes > limits.maxBytes || count > limits.maxRecords {
            // 还超：丢最旧的整条（缺口声明不丢），裁到上限的 `trimTarget`。
            var victims: [Record] = []
            var projectedBytes = bytes, projectedCount = count
            for record in try Self.records(db, sql: "kind != 'gap'", arguments: []) {
                guard projectedBytes > targetBytes || projectedCount > targetCount else { break }
                victims.append(record)
                projectedBytes -= Int64(record.body.count) + record.blobs.reduce(0) { $0 + $1.bytes }
                projectedCount -= 1
            }
            released += try drop(victims, reason: "capacity", db)
        }
        return released
    }

    static func size(_ db: Database) throws -> (count: Int, bytes: Int64) {
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM record") ?? 0
        let recordBytes = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(bytes), 0) FROM record") ?? 0
        let blobBytes = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(bytes), 0) FROM blob") ?? 0
        return (count, recordBytes + blobBytes)
    }

    /// 去掉一条记录里的图像引用（改写记录体），返回去掉的张数与不再被引用的文件。
    func stripImages(seq: Int64, _ db: Database) throws -> (images: Int, released: [String]) {
        guard let row = try Row.fetchOne(db, sql: "SELECT kind, body FROM record WHERE seq = ?", arguments: [seq]),
              let kind = Kind(rawValue: row["kind"]) else { return (0, []) }
        let body: Data = row["body"]
        let rewritten: Data
        var images = 0
        switch kind {
        case .batch:
            var message = try Amai_V1_SealedBatch(serializedBytes: body)
            message.surfaces = message.surfaces.map { surface in
                guard surface.hasImage, !surface.image.sha256.isEmpty else { return surface }
                var copy = surface
                copy.clearImage()
                images += 1
                return copy
            }
            rewritten = try message.serializedData()
        case .recognition:
            var message = try Amai_V1_RecognitionCompletion(serializedBytes: body)
            if message.hasImage, !message.image.sha256.isEmpty {
                message.clearImage()
                images += 1
            }
            rewritten = try message.serializedData()
        case .gap:
            return (0, [])
        }
        try db.execute(
            sql: "UPDATE record SET body = ?, digest = ?, bytes = ?, token = ? WHERE seq = ?",
            arguments: [rewritten, Data(SHA256.hash(data: rewritten)), rewritten.count, try Self.nextValue(db, "next_token"), seq]
        )
        try db.execute(sql: "DELETE FROM record_blob WHERE seq = ?", arguments: [seq])
        return (images, try releaseOrphanBlobs(db))
    }

    /// 丢掉这些记录：每段连续的序号换成一条占住它们的缺口声明。它们的事后识别等待一并去掉。返回不再被引用的图像文件。
    func drop(_ records: [Record], reason: String, _ db: Database) throws -> [String] {
        let victims = records.filter { $0.kind != .gap }.sorted { $0.seq < $1.seq }
        guard !victims.isEmpty else { return [] }
        var runs: [[Record]] = []
        for record in victims {
            if let last = runs.last?.last, record.seq == last.lastSeq + 1 {
                runs[runs.count - 1].append(record)
            } else {
                runs.append([record])
            }
        }
        for run in runs {
            var times = run.compactMap(\.wallTime).map(\.timeIntervalSince1970)
            var batches = run.filter { $0.kind == .batch }.count
            var images = run.reduce(0) { $0 + $1.blobs.count }
            var first = run.first!.seq
            // 紧接在一条同样原因的缺口之后：并进那一条（换一个本地版本），不让反复裁剪攒出一串缺口。
            if let previous = try Row.fetchOne(
                db, sql: "SELECT seq, body FROM record WHERE kind = 'gap' AND last_seq = ?", arguments: [first - 1]
            ), let notice = try? Amai_V1_GapNotice(serializedBytes: previous["body"] as Data), notice.reason == reason {
                first = previous["seq"]
                batches += Int(notice.droppedBatches)
                images += Int(notice.droppedImages)
                if notice.hasStartTime { times.append(notice.startTime.date.timeIntervalSince1970) }
                if notice.hasEndTime { times.append(notice.endTime.date.timeIntervalSince1970) }
                try db.execute(sql: "DELETE FROM record WHERE seq = ?", arguments: [first])
                // 计数器里已经算过那一条：并进来的部分不重复计。
                try Self.addCounter(db, "gaps_declared", -1)
                try Self.addCounter(db, "dropped_batches", -Int(notice.droppedBatches))
                try Self.addCounter(db, "dropped_images", -Int(notice.droppedImages))
            }
            for record in run {
                try db.execute(sql: "DELETE FROM record WHERE seq = ?", arguments: [record.seq])
                // 批次不会到 Hub 了：它的面不再等事后识别。
                if record.kind == .batch, let batchId = record.itemId {
                    try db.execute(sql: "DELETE FROM deferred WHERE batch_id = ?", arguments: [batchId])
                }
            }
            try db.execute(sql: "UPDATE deferred SET same_as = NULL WHERE same_as IS NOT NULL AND same_as NOT IN (SELECT observation_id FROM deferred)")
            try declareGap(db, reason: reason, batches: batches, images: images, start: times.min(), end: times.max(), seq: first, lastSeq: run.last!.lastSeq)
        }
        return try releaseOrphanBlobs(db)
    }

    /// 写一条缺口声明。`seq` 为 nil 时占用一个新的序号（只占它自己）。
    func declareGap(
        _ db: Database, reason: String, batches: Int, images: Int, start: Double?, end: Double?, seq: Int64? = nil, lastSeq: Int64? = nil
    ) throws {
        let first = try seq ?? Self.nextValue(db, "next_seq")
        let last = lastSeq ?? first
        var gap = Amai_V1_GapNotice()
        gap.seqFrom = first
        gap.seqTo = last
        gap.reason = reason
        gap.droppedBatches = Int32(clamping: batches)
        gap.droppedImages = Int32(clamping: images)
        if let start { gap.startTime = Google_Protobuf_Timestamp(date: Date(timeIntervalSince1970: start)) }
        if let end { gap.endTime = Google_Protobuf_Timestamp(date: Date(timeIntervalSince1970: end)) }
        try Self.insertRecord(db, kind: .gap, itemId: nil, wallTime: nil, body: try gap.serializedData(), blobs: [], seq: first, lastSeq: last)
        try Self.addCounter(db, "gaps_declared", 1)
        try Self.addCounter(db, "dropped_batches", batches)
        try Self.addCounter(db, "dropped_images", images)
        AmaiLog.logger("hub-ingest.outbox").notice("declared a gap (\(reason, privacy: .public)): \(batches) batch(es), \(images) image(s)")
    }

    /// 没有记录引用的图像行删掉，返回它们的文件名（提交之后再删文件）。
    func releaseOrphanBlobs(_ db: Database) throws -> [String] {
        let orphans = try String.fetchAll(db, sql: "SELECT sha256 FROM blob WHERE sha256 NOT IN (SELECT sha256 FROM record_blob)")
        if !orphans.isEmpty {
            try db.execute(sql: "DELETE FROM blob WHERE sha256 NOT IN (SELECT sha256 FROM record_blob)")
        }
        return orphans
    }

    static func records(_ db: Database, sql condition: String, arguments: StatementArguments, limit: Int? = nil) throws -> [Record] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT seq, last_seq, token, kind, item_id, body, wall_time, attempts FROM record WHERE \(condition) ORDER BY seq" + (limit.map { " LIMIT \($0)" } ?? ""),
            arguments: arguments
        )
        return try rows.map { row in
            let seq: Int64 = row["seq"]
            let blobs = try Row.fetchAll(
                db,
                sql: "SELECT b.sha256, b.content_type, b.bytes, b.uploaded FROM record_blob rb JOIN blob b ON b.sha256 = rb.sha256 WHERE rb.seq = ? ORDER BY b.sha256",
                arguments: [seq]
            ).map { BlobInfo(sha256: $0["sha256"], contentType: $0["content_type"], bytes: $0["bytes"], uploaded: $0["uploaded"] as Bool) }
            return Record(
                seq: seq, lastSeq: row["last_seq"], token: row["token"], kind: Kind(rawValue: row["kind"]) ?? .gap, itemId: row["item_id"], body: row["body"],
                wallTime: (row["wall_time"] as Double?).map(Date.init(timeIntervalSince1970:)), attempts: row["attempts"], blobs: blobs
            )
        }
    }

    // MARK: - 上传器的读写

    /// 现在可以发的记录（按序号），条数与字节（记录体加上还没上传的图像）有上限；至少给一条。
    public func next(now: Date, limit: Int, maxBytes: Int) throws -> [Record] {
        try queue.read { db in
            let candidates = try Self.records(db, sql: "next_attempt <= ?", arguments: [now.timeIntervalSince1970], limit: limit)
            var out: [Record] = []
            var bytes = 0
            for record in candidates {
                let size = record.body.count + record.blobs.filter { !$0.uploaded }.reduce(0) { $0 + Int($1.bytes) }
                if !out.isEmpty, bytes + size > maxBytes { break }
                out.append(record)
                bytes += size
            }
            return out
        }
    }

    /// 最早的下一次重试时刻（没有记录时为 nil）。
    public func nextAttemptTime() throws -> Date? {
        try queue.read { db in
            try Double.fetchOne(db, sql: "SELECT MIN(next_attempt) FROM record").map(Date.init(timeIntervalSince1970:))
        }
    }

    /// 图像文件的字节；文件不见了或内容与哈希对不上时为 nil。
    public func blobData(_ sha256: String) -> Data? {
        guard let data = try? Data(contentsOf: blobDirectory.appendingPathComponent(sha256)), Self.sha256(data) == sha256 else { return nil }
        return data
    }

    public func markBlobs(_ shas: [String], uploaded: Bool) throws {
        guard !shas.isEmpty else { return }
        try queue.write { db in
            for sha in shas {
                try db.execute(sql: "UPDATE blob SET uploaded = ? WHERE sha256 = ?", arguments: [uploaded, sha])
            }
        }
    }

    /// Hub 给了结论（已保存、重复、因墓碑丢弃）：删掉这条记录（版本对上才删）。
    public func conclude(seq: Int64, token: Int64) throws {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        let released = try queue.write { db -> [String] in
            try db.execute(sql: "DELETE FROM record WHERE seq = ? AND token = ?", arguments: [seq, token])
            return try releaseOrphanBlobs(db)
        }
        removeBlobFiles(released)
    }

    /// 连续确认水位：序号不大于它的记录全部已有结论。缺口声明要整段都不大于水位才删。
    public func concludeThrough(_ ack: Int64) throws {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        guard ack > 0 else { return }
        let released = try queue.write { db -> [String] in
            try db.execute(sql: "DELETE FROM record WHERE last_seq <= ?", arguments: [ack])
            return try releaseOrphanBlobs(db)
        }
        removeBlobFiles(released)
    }

    /// 永久拒绝：移入死信区（只留元数据：序号、种类、标识、时间与原因类别；记录体与图像删掉），不阻塞后续记录。
    public func deadLetter(seq: Int64, token: Int64, reason: String) throws {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        let released = try queue.write { db -> [String] in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT kind, item_id, wall_time FROM record WHERE seq = ? AND token = ?", arguments: [seq, token]
            ) else { return [] }
            try db.execute(
                sql: "INSERT OR REPLACE INTO dead_letter (seq, kind, item_id, wall_time, reason, at) VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [seq, row["kind"] as String, row["item_id"] as String?, row["wall_time"] as Double?, reason, now().timeIntervalSince1970]
            )
            try db.execute(sql: "DELETE FROM record WHERE seq = ?", arguments: [seq])
            // 死信区有上限：只留最近的 1000 条。
            try db.execute(sql: "DELETE FROM dead_letter WHERE seq NOT IN (SELECT seq FROM dead_letter ORDER BY seq DESC LIMIT 1000)")
            return try releaseOrphanBlobs(db)
        }
        removeBlobFiles(released)
    }

    /// 稍后重试：记下次数、最早的下一次时刻与原因类别。
    public func postpone(seq: Int64, token: Int64, until: Date, reason: String) throws {
        try queue.write { db in
            try db.execute(
                sql: "UPDATE record SET attempts = attempts + 1, next_attempt = ?, last_reason = ? WHERE seq = ? AND token = ?",
                arguments: [until.timeIntervalSince1970, reason, seq, token]
            )
        }
    }

    /// 一条记录里的图像发不出去（Hub 拒收、本机文件丢失）：去掉它的图像，另记一条缺口（reason = failure）。
    public func dropImages(seq: Int64, token: Int64) throws {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        let released = try queue.write { db -> [String] in
            guard let time = try Row.fetchOne(db, sql: "SELECT wall_time FROM record WHERE seq = ? AND token = ?", arguments: [seq, token]) else { return [] }
            let outcome = try stripImages(seq: seq, db)
            if outcome.images > 0 {
                let wallTime: Double? = time["wall_time"]
                try declareGap(db, reason: "failure", batches: 0, images: outcome.images, start: wallTime, end: wallTime)
            }
            return outcome.released
        }
        removeBlobFiles(released)
    }

    // MARK: - 删除与墓碑

    /// 用户删除一个时间段（本机这一侧）：发件箱里这段时间的批次与补写换成缺口（erased），等待中的事后识别去掉，
    /// 记下这段时间（之后落在其中的不再写入）与一条待在 Hub 上执行的删除。一个事务。返回那条待执行删除的编号。
    @discardableResult
    public func erase(from start: Date, to end: Date) throws -> Int64 {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        let (id, released) = try queue.write { db -> (Int64, [String]) in
            try db.execute(
                sql: "INSERT INTO erased_range (start_time, end_time, host_erased, created_at) VALUES (?, ?, 0, ?)",
                arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970, now().timeIntervalSince1970]
            )
            let id = db.lastInsertedRowID
            return (id, try purge(start: start, end: end, db))
        }
        removeBlobFiles(released)
        // 打不开而改名留下的发件箱无法按时间段清理：任何一次时间段删除都整个删掉它们。
        Self.removeSetAside(next: directory, olderThan: nil, now: now())
        return id
    }

    func purge(start: Date, end: Date, _ db: Database) throws -> [String] {
        let inRange = try Self.records(
            db, sql: "kind != 'gap' AND wall_time >= ? AND wall_time <= ?", arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970]
        )
        try db.execute(
            sql: "DELETE FROM deferred WHERE wall_time >= ? AND wall_time <= ?", arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970]
        )
        try db.execute(sql: "UPDATE deferred SET same_as = NULL WHERE same_as IS NOT NULL AND same_as NOT IN (SELECT observation_id FROM deferred)")
        return try drop(inRange, reason: "erased", db)
    }

    /// Hub 下发的墓碑：清掉发件箱里命中的记录与等待（同 `erase`，但不需要再在 Hub 上删），记下已处理到的墓碑编号。可重复执行。
    public func applyTombstone(seq: Int64, start: Date, end: Date) throws {
        blobFiles.lock()
        defer { blobFiles.unlock() }
        let released = try queue.write { db -> [String] in
            let known = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM erased_range WHERE host_tombstone = ?)", arguments: [seq]) ?? false
            if !known {
                try db.execute(
                    sql: "INSERT INTO erased_range (start_time, end_time, host_tombstone, host_erased, created_at) VALUES (?, ?, ?, 1, ?)",
                    arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970, seq, now().timeIntervalSince1970]
                )
            }
            let released = try purge(start: start, end: end, db)
            let acked = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'tombstone_ack'").flatMap { Int64($0) } ?? 0
            if seq > acked {
                try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES ('tombstone_ack', ?)", arguments: [String(seq)])
            }
            return released
        }
        removeBlobFiles(released)
        Self.removeSetAside(next: directory, olderThan: nil, now: now())
    }

    /// 这台设备已处理到的墓碑编号（随下一次 Submit 告诉 Hub）。
    public func tombstoneAck() throws -> Int64 {
        try queue.read { db in try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'tombstone_ack'").flatMap { Int64($0) } ?? 0 }
    }

    public func pendingHubErases() throws -> [PendingErase] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id, start_time, end_time FROM erased_range WHERE host_erased = 0 ORDER BY id").map {
                PendingErase(id: $0["id"], start: Date(timeIntervalSince1970: $0["start_time"]), end: Date(timeIntervalSince1970: $0["end_time"]))
            }
        }
    }

    public func markHubErased(_ id: Int64) throws {
        try queue.write { db in try db.execute(sql: "UPDATE erased_range SET host_erased = 1 WHERE id = ?", arguments: [id]) }
    }

    // MARK: - 事后识别的等待队列（设备侧）

    /// 现在可以做的事后识别任务，按时间从早到晚（同主数据库 `pendingDeferredRecognitions` 的规则）。
    public func pendingRecognitions(now: Date, limit: Int) throws -> [DeferredRecognitionTask] {
        guard limit > 0 else { return [] }
        return try queue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM deferred WHERE same_as IS NULL AND (retry_after IS NULL OR retry_after <= ?)
                    ORDER BY wall_time, observation_id LIMIT ?
                    """,
                arguments: [now.timeIntervalSince1970, limit]
            )
            return try rows.map { row in
                let id: String = row["observation_id"]
                let coverage = CGRect(x: row["coverage_x"] as Double, y: row["coverage_y"] as Double, width: row["coverage_w"] as Double, height: row["coverage_h"] as Double)
                var frame = coverage
                if let x = row["frame_x"] as Double?, let y = row["frame_y"] as Double?, let w = row["frame_w"] as Double?, let h = row["frame_h"] as Double?,
                   w > 0, h > 0 {
                    frame = CGRect(x: x, y: y, width: w, height: h)
                }
                var parts: [OCRBox] = []
                if let json = row["visible_parts"] as String?, let values = try? JSONDecoder().decode([[Double]].self, from: Data(json.utf8)) {
                    parts = values.compactMap { $0.count == 4 ? OCRBox(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
                }
                let targets = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT observation_id, wall_time, scope, app_name, bundle_id, window_title FROM deferred
                        WHERE observation_id = ? OR same_as = ?
                        ORDER BY (observation_id = ?) DESC, wall_time, observation_id
                        """,
                    arguments: [id, id, id]
                ).map { target in
                    DeferredRecognitionTask.Target(
                        observationId: target["observation_id"], wallTime: Date(timeIntervalSince1970: target["wall_time"]),
                        context: PrivacyContext(
                            appName: target["app_name"], bundleId: target["bundle_id"], windowTitle: target["window_title"],
                            contentBelongsToApp: (target["scope"] as String) == "window"
                        )
                    )
                }
                return DeferredRecognitionTask(
                    observationId: id, wallTime: Date(timeIntervalSince1970: row["wall_time"]), reason: row["reason"], rawRef: row["raw_ref"],
                    region: OCRBox(x: row["region_x"], y: row["region_y"], width: row["region_w"], height: row["region_h"]),
                    visibleParts: parts, coverage: coverage, frame: frame, attempts: row["attempts"], targets: targets
                )
            }
        }
    }

    public func postponeRecognition(observationId: String, attempts: Int, retryAfter: Date) throws {
        try queue.write { db in
            try db.execute(
                sql: "UPDATE deferred SET attempts = ?, retry_after = ? WHERE observation_id = ?",
                arguments: [attempts, retryAfter.timeIntervalSince1970, observationId]
            )
        }
    }

    // MARK: - 状态

    public func counts() throws -> Counts {
        try queue.read { db in
            var counts = Counts()
            for row in try Row.fetchAll(db, sql: "SELECT kind, COUNT(*) AS n FROM record GROUP BY kind") {
                let n: Int = row["n"]
                switch Kind(rawValue: row["kind"]) {
                case .batch: counts.batches = n
                case .recognition: counts.recognitions = n
                case .gap: counts.gaps = n
                case nil: break
                }
            }
            (counts.records, counts.bytes) = try Self.size(db)
            counts.blobs = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM blob") ?? 0
            counts.deadLetters = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dead_letter") ?? 0
            counts.deferredTasks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM deferred") ?? 0
            counts.pendingHubErases = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM erased_range WHERE host_erased = 0") ?? 0
            func meta(_ key: String) throws -> Int { try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]).flatMap { Int($0) } ?? 0 }
            counts.gapsDeclared = try meta("gaps_declared")
            counts.droppedBatches = try meta("dropped_batches")
            counts.droppedImages = try meta("dropped_images")
            return counts
        }
    }

    /// 已经分配出去的最大序号（没有时为 0）。
    public func lastAssignedSeq() throws -> Int64 {
        try queue.read { db in (try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'next_seq'").flatMap { Int64($0) } ?? 1) - 1 }
    }

    // MARK: - 文件

    static func contentType(_ format: ImageCodec.Format) -> String? {
        switch format {
        case .heic: "image/heic"
        case .jpeg: "image/jpeg"
        case .png: "image/png"
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 临时文件 → 同步 → 改名 → 同步目录。同名文件已经在（同一张图被多个面引用）时不重写。
    func writeBlobFile(_ sha: String, _ data: Data) throws {
        let target = blobDirectory.appendingPathComponent(sha)
        if let existing = try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber, existing.intValue == data.count { return }
        let temporary = blobDirectory.appendingPathComponent(".\(sha).\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var failed = false
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n <= 0 { failed = true; break }
                offset += n
            }
        }
        if !failed, fsync(fd) != 0 { failed = true }
        close(fd)
        guard !failed, rename(temporary.path, target.path) == 0 else {
            unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown)
        }
        let dir = Darwin.open(blobDirectory.path, O_RDONLY)
        if dir >= 0 {
            fsync(dir)
            close(dir)
        }
    }

    func removeBlobFiles(_ shas: [String]) {
        for sha in shas { try? FileManager.default.removeItem(at: blobDirectory.appendingPathComponent(sha)) }
    }
}
