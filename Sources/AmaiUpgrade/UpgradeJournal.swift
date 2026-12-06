import Foundation

/// 迁移日志：`<数据目录>/upgrade-journal.json`。每一步开始之前写一次（原子替换），所以进程在任何时刻被杀掉，
/// 下次启动都能知道停在哪里、数据库在迁移之前是否存在、备份放在哪——据此撤销或补完。
///
/// 只有步骤名、数量、文件名与路径，不含任何记忆内容。
///
/// 迁移成功之后日志**保留**（`phase = completed`，带最终的 `summary`）：界面读它显示"已于某时迁移"。
/// 失败并撤销之后也保留（`phase = rolledBack`，带失败的步骤与诊断）；下一次迁移开始时被新的一份覆盖。
struct UpgradeJournal: Codable, Sendable, Equatable {
    static let fileName = "upgrade-journal.json"
    static let currentVersion = 1

    enum Phase: String, Codable, Sendable {
        /// 迁移进行中，还没有到提交点。此时被打断 = 需要撤销。
        case running
        /// 正在撤销。撤销本身被打断时，下次启动接着撤销（每一步可重复执行）。
        case rollingBack
        /// 已撤销：数据库回到迁移之前的状态。
        case rolledBack
        /// 已过提交点（数据库里已写下"数据库是真相"），向记忆目录的导出还没有完成。
        case committed
        case completed
    }

    struct FailureRecord: Codable, Sendable, Equatable {
        var step: UpgradeMigration.Step
        /// 原因的名称（`Failure.Reason` 的 case 名与数量），不含内容。
        var reason: String
    }

    var version = UpgradeJournal.currentVersion
    var id = UUID()
    var phase: Phase
    /// 最近一次开始的步骤。
    var step: UpgradeMigration.Step
    var startedAt: Date
    var updatedAt: Date
    /// 迁移开始之前主数据库文件是否存在。决定撤销时是"换回快照"还是"删掉迁移建的库"。
    var databaseExisted: Bool
    /// 迁移开始之前主数据库的目录是否存在。不存在的话，撤销时连同（空的）目录一起删掉。
    var storeDirectoryExisted: Bool
    /// 快照（`amai-before-upgrade.sqlite`）是否已经完整写好。
    var snapshotTaken = false
    /// 备份目录的名字（在数据目录下）。
    var backupDirectory: String?
    /// 记忆目录归档的名字（在 `<记忆目录>/.archive/` 下）。
    var memoryArchive: String?
    /// daily 里的"HH:mm"按哪个时区理解。补完导出时要用同一个。
    var timeZone: String
    /// 到提交点时写下（`exportPending = true`），导出完成后更新。
    var summary: UpgradeMigration.Summary?
    var failure: FailureRecord?
    /// 诊断信息（逐行）。只有步骤、数量、错误类型、文件名与行号。
    var diagnostics: [String] = []

    static func url(in support: URL) -> URL {
        support.appendingPathComponent(fileName)
    }

    enum LoadError: Error {
        /// 文件在，但读不出来或版本不认识。
        case unreadable
    }

    /// 不存在返回 nil；存在但读不懂时抛错（不能把读不懂的日志当成"没有迁移过"）。
    static func load(support: URL) throws -> UpgradeJournal? {
        let file = url(in: support)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let data = try? Data(contentsOf: file) else { throw LoadError.unreadable }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let journal = try? decoder.decode(UpgradeJournal.self, from: data), journal.version == currentVersion else {
            throw LoadError.unreadable
        }
        return journal
    }

    /// 原子写入：先写临时文件再改名，不会留下写了一半的日志。
    func save(support: URL, now: Date) throws {
        var copy = self
        copy.updatedAt = now
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try encoder.encode(copy).write(to: Self.url(in: support), options: .atomic)
    }

    func backupURL(support: URL) -> URL? {
        backupDirectory.map { support.appendingPathComponent($0, isDirectory: true) }
    }

    /// 这一步是否可能已经改动了正式数据库。导入之前的步骤只读它（和做快照）。
    var databaseMayBeModified: Bool {
        let order = UpgradeMigration.Step.allCases
        guard let reached = order.firstIndex(of: step), let importing = order.firstIndex(of: .importing) else { return true }
        return reached >= importing
    }

    /// 这一步是否可能已经过了提交点（日志写在数据库的标记之前，所以要去数据库里看标记才知道）。
    var mayBeCommitted: Bool {
        phase == .committed || step == .committing || step == .exporting
    }
}

/// 备份目录里的清单：迁移开始时记忆目录与 `extracted/` 里每个文件的 SHA-256。
/// 迁移只读这两处；切换之前重新计算一遍，与这份清单不一致就说明迁移期间有人改了源文件。
struct UpgradeManifest: Codable, Sendable, Equatable {
    var createdAt: Date
    /// 记忆目录：相对路径 → SHA-256。不含 `.archive/`。
    var memory: [String: String]
    /// `extracted/`：相对路径 → SHA-256。只记哈希，不复制。
    var extracted: [String: String]

    static let fileName = "manifest.json"

    /// 两份清单之间有差别的文件（相对路径，带 `memory/` 或 `extracted/` 前缀），按路径排序。
    func changes(comparedTo other: UpgradeManifest) -> [String] {
        func diff(_ a: [String: String], _ b: [String: String], prefix: String) -> [String] {
            Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }.map { prefix + $0 }
        }
        return (diff(memory, other.memory, prefix: "memory/") + diff(extracted, other.extracted, prefix: "extracted/")).sorted()
    }
}
