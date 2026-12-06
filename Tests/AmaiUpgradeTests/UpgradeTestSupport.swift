import AmaiCore
import AmaiMemory
import AmaiMemoryAgent
import AmaiStore
import CryptoKit
import Foundation
import SQLite3
import Testing
@testable import AmaiUpgrade

/// 升级迁移测试用的现场：一个临时的"数据目录"，里面有记忆目录、`extracted/`、配置文件与（可选的）主数据库。
/// 全部是合成数据；不读取任何真实用户目录。
final class UpgradeFixture: Sendable {
    static let timeZone = TimeZone(identifier: "Asia/Tokyo")!
    /// 2026-11-08 09:00（东京）：示例时间线的最后一条活动（11-07 17:35）在这之前 24 小时以内。
    static let now = date("2026-11-08 09:00")

    static func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    static let samples = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples", isDirectory: true)

    let paths: UpgradePaths

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("amai-upgrade-\(UUID().uuidString)", isDirectory: true)
        paths = UpgradePaths(
            support: base,
            memory: base.appendingPathComponent("memory", isDirectory: true),
            extracted: base.appendingPathComponent("extracted", isDirectory: true),
            store: base.appendingPathComponent("store", isDirectory: true),
            config: base.appendingPathComponent("config.json")
        )
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: paths.support)
    }

    // MARK: 布置

    /// 把合成的 v0.2.1 示例复制进来（`samples/memory-preview<后缀>` 与 `samples/timeline-preview<后缀>`），外加一份配置文件。
    func installSample(_ suffix: String = "", extracted: Bool = true, config: Bool = true) throws {
        let fm = FileManager.default
        try fm.copyItem(at: Self.samples.appendingPathComponent("memory-preview\(suffix)"), to: paths.memory)
        if extracted {
            try fm.copyItem(at: Self.samples.appendingPathComponent("timeline-preview\(suffix)"), to: paths.extracted)
        }
        if config { try Data(#"{"memory":{"root":"~/.amai/memory"},"synthetic":true}"#.utf8).write(to: paths.config) }
    }

    func writeMemory(_ path: String, _ text: String) throws {
        try writeMemory(path, Data(text.utf8))
    }

    func writeMemory(_ path: String, _ data: Data) throws {
        let url = paths.memory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func readMemory(_ path: String) throws -> String {
        String(decoding: try Data(contentsOf: paths.memory.appendingPathComponent(path)), as: UTF8.self)
    }

    /// 按 v0.2.1 的 `ExtractionStore` 的格式写某一天的 `segments.json`。
    func writeSegments(day: String, _ segments: [ActivitySegment]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let directory = paths.extracted.appendingPathComponent(day, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(segments).write(to: directory.appendingPathComponent("segments.json"))
    }

    static func segment(_ id: UUID = UUID(), day: String, _ start: String, _ end: String, title: String, summary: String = "") -> ActivitySegment {
        ActivitySegment(
            id: id, timeRange: TimeRange(start: date("\(day) \(start)"), end: date("\(day) \(end)")), title: title, summary: summary,
            category: .work, apps: ["com.example.app"], observations: [], confidence: 0.88, provider: "mlx:test",
            updatedAt: date("\(day) \(end)")
        )
    }

    // MARK: 迁移之前就有的主数据库

    /// 影子运行留下的数据：感知数据、Agent 写的记忆与活动、用户自己的记忆，没有"数据库是真相"的标记。
    struct ShadowData: Sendable {
        /// 与示例里一条旧记忆近似相同的 Agent 记忆：切换时撤下。
        var duplicateMemory: String
        /// 同样近似相同，但用户确认过：不动。
        var confirmedMemory: String
        /// 旧管线没有记下的新事实：保留。
        var newMemory: String
        var userMemory: String
        /// 与旧时间线重叠的 Agent 活动：归档后移除。
        var overlappedActivity: String
        var uncoveredActivity: String
        /// 影子运行时调度器已经设过的游标。
        var incrementalCursor: Date
    }

    /// 配合 `installSample()`（简体中文示例）使用：重复与重叠是对着那份示例造的。
    func installShadowDatabase() async throws -> ShadowData {
        let database = try AmaiDatabase(directory: paths.store)
        let agent = WriteAuthor.agent(run: "shadow-1")
        let inherited = DerivedPrivacy.inherited(floor: PrivacyFloor(level: .personal))
        _ = try await database.write(CaptureWrite(
            id: "c-shadow", wallTime: Self.date("2026-11-07 09:10"), monoTime: 1, triggerKind: "click", origin: "test",
            observations: [ObservationWrite(
                id: "o-shadow", scope: "window", displayId: 1,
                context: ContextWrite(appName: "Xcode", bundleId: "com.apple.dt.Xcode", windowTitle: "合成的窗口标题", cloudCheck: "test"),
                isFocused: true,
                blocks: [BlockWrite(text: "合成的屏幕文字", box: OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.03), confidence: 0.9, cloudCheck: "test")],
                ocrState: "fresh", redactionVersion: 1
            )]
        ))
        func memory(_ text: String, _ category: String, by author: WriteAuthor) async throws -> String {
            let privacy: DerivedPrivacy = author == .user ? .fixed(PrivacyVerdict(level: .personal, basis: .user)) : inherited
            return try await database.createMemory(MemoryWrite(category: category, section: nil, text: text, privacy: privacy), by: author).id
        }
        let duplicate = try await memory("改版实验室官网首页并更新成员列表。", "work", by: agent)
        let confirmed = try await memory("改版实验室官网首页并更新成员列表！", "work", by: agent)
        try await database.confirmMemory(id: confirmed)
        let new = try await memory("用户开始每天晨跑三公里", "health", by: agent)
        let user = try await memory("我自己在界面上写下的一条记忆", "general", by: .user)
        func activity(_ start: String, _ end: String, title: String) async throws -> String {
            try #require(try await database.upsertActivity(
                ActivityWrite(
                    day: "2026-11-07", start: Self.date("2026-11-07 \(start)"), end: Self.date("2026-11-07 \(end)"), title: title,
                    summary: "", category: "work", privacy: inherited
                ),
                by: agent
            ).id)
        }
        let overlapped = try await activity("09:10", "10:20", title: "影子：与旧时间线重叠")
        let uncovered = try await activity("20:00", "20:30", title: "影子：旧时间线没有的时段")
        let cursor = Self.date("2026-11-07 21:00")
        try await database.setCursor(MemoryGenerationScheduler.incrementalCursor, to: cursor)
        try database.close()
        return ShadowData(
            duplicateMemory: duplicate, confirmedMemory: confirmed, newMemory: new, userMemory: user,
            overlappedActivity: overlapped, uncoveredActivity: uncovered, incrementalCursor: cursor
        )
    }

    // MARK: 迁移

    func options(
        language: MemoryLanguage = .zhHans, now: Date = UpgradeFixture.now, allowsUnmanagedFiles: Bool = false,
        hook: UpgradeMigration.Hook? = nil
    ) -> UpgradeMigration.Options {
        var options = UpgradeMigration.Options(
            language: language, now: { now }, timeZone: Self.timeZone, allowsUnmanagedFiles: allowsUnmanagedFiles
        )
        options.hook = hook
        return options
    }

    func migration(language: MemoryLanguage = .zhHans, hook: UpgradeMigration.Hook? = nil) -> UpgradeMigration {
        UpgradeMigration(paths: paths, options: options(language: language, hook: hook))
    }

    /// 执行并要求失败。
    func failure(of migration: UpgradeMigration, sourceLocation: SourceLocation = #_sourceLocation) async throws -> UpgradeMigration.Failure {
        do {
            _ = try await migration.run()
        } catch {
            return error
        }
        Issue.record("migration was expected to fail", sourceLocation: sourceLocation)
        throw Unexpected()
    }

    struct Unexpected: Error {}

    func recover(language: MemoryLanguage = .zhHans, hook: UpgradeMigration.Hook? = nil) async -> UpgradeMigration.Recovery {
        await UpgradeMigration.recoverInterrupted(paths: paths, language: language, now: { Self.now }, hook: hook)
    }

    /// 启动状态；判定时打开的数据库在返回之前就放掉了。
    var state: InstallationState { InstallationState.detect(paths).state }

    // MARK: 现场的指纹

    /// 迁移只读的三处：记忆目录（不含 `.archive/`，含其他隐藏文件）、`extracted/`、配置文件。
    struct Sources: Equatable {
        var memory: [String: String]
        var extracted: [String: String]
        var config: Data?
    }

    func sources() throws -> Sources {
        Sources(
            memory: try UpgradeFiles.hashes(in: paths.memory, skippingTopLevel: [MemoryDirectory.archiveDirectory], includingIgnored: true),
            extracted: try UpgradeFiles.hashes(in: paths.extracted, includingIgnored: true),
            config: try? Data(contentsOf: paths.config)
        )
    }

    var databaseExists: Bool { FileManager.default.fileExists(atPath: paths.databaseFile.path) }

    /// 备份目录（`upgrade-backup-*`），按名字排序。
    var backups: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: paths.support, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("upgrade-backup-") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 记忆目录的归档（`.archive/pre-sqlite-*` 目录）。
    var memoryArchives: [URL] {
        let container = paths.memory.appendingPathComponent(MemoryDirectory.archiveDirectory, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("pre-sqlite-") && $0.pathExtension != "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 主数据库每张表的行数与内容摘要（"行数:哈希"）。数据库不存在时为 nil。
    /// 直接用 SQLite 读文件，不经过 `AmaiDatabase`：核对的是磁盘上的那个文件本身。
    func databaseFingerprint() throws -> [String: String]? {
        guard databaseExists else { return nil }
        return try SQLiteInspector.fingerprint(paths.databaseFile)
    }

    func tableRows(_ table: String) throws -> Int {
        try SQLiteInspector.count(paths.databaseFile, table: table)
    }

    /// 迁移用到的所有文本里都不应出现的词：示例与测试夹具里的记忆内容。
    static let contentTokens = ["Lumen", "CloudKit", "Orbit", "同步", "房租", "独一无二的记号"]

    static func expectContentFree(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for token in contentTokens {
            #expect(!text.contains(token), "diagnostics must not contain memory content (\(token))", sourceLocation: sourceLocation)
        }
    }
}

/// 抛这个错误模拟一步里的普通失败。
struct InjectedFault: Error {}

/// 在指定的位置抛错。
func failing(at point: UpgradeMigration.HookPoint, with error: any Error = InjectedFault()) -> UpgradeMigration.Hook {
    { reached in if reached == point { throw error } }
}

/// 在指定的位置模拟进程被杀掉。
func crashing(at point: UpgradeMigration.HookPoint) -> UpgradeMigration.Hook {
    failing(at: point, with: UpgradeMigration.SimulatedCrash())
}

/// 用 SQLite 的 C 接口直接读数据库文件。只用于测试里核对"数据库回到了原来的样子"。
enum SQLiteInspector {
    struct Failed: Error {
        let code: Int32
    }

    private static func open(_ file: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failed(code: code)
        }
        return handle
    }

    private static func rows(_ db: OpaquePointer, _ sql: String, _ body: (OpaquePointer) -> Void) throws {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw Failed(code: code) }
        defer { sqlite3_finalize(statement) }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW else { throw Failed(code: step) }
            body(statement)
        }
    }

    static func count(_ file: URL, table: String) throws -> Int {
        let db = try open(file)
        defer { sqlite3_close(db) }
        var result = 0
        try rows(db, "SELECT COUNT(*) FROM \"\(table)\"") { result = Int(sqlite3_column_int64($0, 0)) }
        return result
    }

    /// 每张普通表：行数与全部行内容的哈希（与行的先后无关）。虚拟表（全文索引）本身跳过——它的内容在自己的影子表里，那些是普通表。
    static func fingerprint(_ file: URL) throws -> [String: String] {
        let db = try open(file)
        defer { sqlite3_close(db) }
        var tables: [String] = []
        try rows(db, "SELECT name FROM sqlite_master WHERE type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL TABLE%'") {
            tables.append(String(cString: sqlite3_column_text($0, 0)))
        }
        var result: [String: String] = [:]
        for table in tables {
            var digests: [String] = []
            try rows(db, "SELECT * FROM \"\(table)\"") { statement in
                var hasher = SHA256()
                for column in 0..<sqlite3_column_count(statement) {
                    let type = sqlite3_column_type(statement, column)
                    hasher.update(data: Data([UInt8(truncatingIfNeeded: type)]))
                    let length = Int(sqlite3_column_bytes(statement, column))
                    if type != SQLITE_NULL, length > 0, let bytes = sqlite3_column_blob(statement, column) {
                        hasher.update(data: Data(bytes: bytes, count: length))
                    }
                    hasher.update(data: Data([0]))
                }
                digests.append(hasher.finalize().map { String(format: "%02x", $0) }.joined())
            }
            let all = SHA256.hash(data: Data(digests.sorted().joined().utf8)).map { String(format: "%02x", $0) }.joined()
            result[table] = "\(digests.count):\(all.prefix(16))"
        }
        return result
    }
}
