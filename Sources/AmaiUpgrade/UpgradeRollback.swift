import AmaiCore
import AmaiStore
import Foundation

/// 撤销一次没有到提交点的迁移：把主数据库恢复成迁移之前的样子。
///
/// 迁移对记忆目录只新增 `.archive/` 下的归档，对 `extracted/` 与 `config.json` 只读，所以要恢复的只有主数据库：
/// - 迁移之前**有**数据库：用备份目录里的快照（`VACUUM INTO`）换回去。导入开始之前的步骤没有改过它，那时什么都不用做。
/// - 迁移之前**没有**数据库：删掉迁移建的库文件；目录也是迁移建的、里面没有别的东西时，连目录一起删。
///
/// 每一步都可以重复执行：撤销做到一半进程被杀掉，下次启动从头再做一遍，结果相同。
/// 调用之前，调用方必须已经关掉自己手里指向正式数据库的全部连接。
enum UpgradeRollback {
    /// 撤销过程里的几个位置，测试在这些位置上模拟进程被杀掉。
    enum Stage: String, Sendable, Equatable {
        case started
        /// 快照的副本已经核对过，还没有动正式的库文件。
        case snapshotVerified
        /// 正式库的 WAL 与共享内存文件已经删掉，库文件还没有换。
        case walRemoved
        /// 库文件已经换成快照。
        case replaced
    }

    enum RollbackError: Error {
        /// 需要快照，但备份目录里没有。
        case snapshotMissing
        /// 要恢复（或要删除）的库里有"数据库是真相"的标记：那是已经提交的迁移，不能当作未提交的撤销掉。
        case markerPresent
        case integrityCheckFailed
        case replaceFailed(Int32)
    }

    static let stagingDirectory = "upgrade-restore"
    static let verifyStoreDirectory = "verify-store"
    static let snapshotFileName = "amai-before-upgrade.sqlite"

    /// - Returns: 更新后的日志，与数据库是否回到了迁移之前的状态。
    /// - Throws: 只有测试注入的"模拟进程被杀掉"会从这里抛出；其余的失败都记在日志里，以返回值表示。
    static func perform(
        paths: UpgradePaths, journal: UpgradeJournal, now: @Sendable () -> Date, hook: UpgradeMigration.Hook?
    ) async throws -> (journal: UpgradeJournal, restored: Bool) {
        var journal = journal
        let log = AmaiLog.logger("upgrade")
        journal.phase = .rollingBack
        // 结果是在提交之前预先写进日志的，没有提交就不作数。
        journal.summary = nil
        // 写不进去也继续撤销：日志停在 running，下次启动同样会走到撤销。
        try? journal.save(support: paths.support, now: now())
        try hook?(.rollback(.started))
        let fm = FileManager.default
        let backup = journal.backupURL(support: paths.support)
        // 演练用的临时数据库里有记忆内容的副本，无论如何都清掉。
        if let backup { try? fm.removeItem(at: backup.appendingPathComponent(verifyStoreDirectory, isDirectory: true)) }

        var restored = true
        do {
            if journal.databaseExisted {
                if journal.databaseMayBeModified {
                    guard let backup else { throw RollbackError.snapshotMissing }
                    try await restoreSnapshot(backup.appendingPathComponent(snapshotFileName), paths: paths, hook: hook)
                    journal.diagnostics.append("rollback: database restored from snapshot")
                } else {
                    // 还没有开始往正式库里写：它就是迁移之前的样子。这次的快照与它内容相同，留着只占空间。
                    if let backup { try? fm.removeItem(at: backup.appendingPathComponent(snapshotFileName)) }
                    journal.snapshotTaken = false
                    journal.diagnostics.append("rollback: database untouched")
                }
            } else {
                try await removeCreatedDatabase(paths: paths, storeDirectoryExisted: journal.storeDirectoryExisted)
                journal.diagnostics.append("rollback: created database removed")
            }
        } catch let crash as UpgradeMigration.SimulatedCrash {
            throw crash
        } catch {
            restored = false
            // 换库中途失败（比如磁盘满了，快照的副本没复制完）：暂存目录里可能留着半份数据库，清掉；下次从头再来。
            try? fm.removeItem(at: paths.store.appendingPathComponent(stagingDirectory, isDirectory: true))
            journal.diagnostics.append("rollback: failed error=\(UpgradeDiagnostics.typeName(error))")
            log.error("upgrade rollback failed: \(UpgradeDiagnostics.typeName(error), privacy: .public)")
        }
        if restored {
            journal.phase = .rolledBack
            log.notice("upgrade rolled back at step \(journal.step.rawValue, privacy: .public)")
        }
        // 没有恢复成功时停在 rollingBack：下次启动再试。
        try? journal.save(support: paths.support, now: now())
        return (journal, restored)
    }

    /// 用快照换回正式的库文件。
    ///
    /// 顺序是有讲究的：先核对快照能打开、通过完整性检查、没有标记；再删正式库的 WAL，
    /// 最后才用改名（同一个卷上是原子的）把快照的副本换上去。WAL 必须先删——库文件换掉之后旧的 WAL 还在的话，
    /// SQLite 下次打开会把属于旧库的 WAL 回放到新文件上。任何一步之后被杀掉，重做一遍都得到同样的结果。
    private static func restoreSnapshot(_ snapshot: URL, paths: UpgradePaths, hook: UpgradeMigration.Hook?) async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: snapshot.path) else { throw RollbackError.snapshotMissing }
        // 暂存在数据库自己的目录里：与正式的库文件一定在同一个卷上，改名才是原子的。
        let staging = paths.store.appendingPathComponent(stagingDirectory, isDirectory: true)
        try? fm.removeItem(at: staging)
        // 核对用一份单独的副本，核对完就扔：打开过的库旁边会留下它自己的 WAL（连接池让 WAL 在关闭后保留），
        // 换上去的那一份必须是没有被任何连接碰过的快照原样，不带着一个要靠 WAL 才完整的状态。
        let check = staging.appendingPathComponent("check", isDirectory: true)
        try fm.createDirectory(at: check, withIntermediateDirectories: true)
        try fm.copyItem(at: snapshot, to: check.appendingPathComponent(AmaiDatabase.databaseFileName))
        try await verifyRestorable(directory: check)
        try fm.removeItem(at: check)
        let staged = staging.appendingPathComponent(AmaiDatabase.databaseFileName)
        try fm.copyItem(at: snapshot, to: staged)
        guard let original = UpgradeFiles.sha256(of: snapshot), UpgradeFiles.sha256(of: staged) == original else {
            throw RollbackError.snapshotMissing
        }
        try hook?(.rollback(.snapshotVerified))

        for extra in UpgradeFiles.databaseFiles(paths.databaseFile).dropFirst() where fm.fileExists(atPath: extra.path) {
            try fm.removeItem(at: extra)
        }
        try hook?(.rollback(.walRemoved))
        guard rename(staged.path, paths.databaseFile.path) == 0 else { throw RollbackError.replaceFailed(errno) }
        try? fm.removeItem(at: staging)
        try hook?(.rollback(.replaced))
        // 换上去之后再核对一次：这才是用户接下来要用的那个文件。
        try await verifyRestorable(directory: paths.store)
    }

    /// 这个目录里的库能打开、没有标记、通过 `quick_check`。核对完关掉连接。
    private static func verifyRestorable(directory: URL) async throws {
        let database = try AmaiDatabase(directory: directory)
        do {
            guard try database.memoryTruthSwitchedAt() == nil else { throw RollbackError.markerPresent }
            guard try await database.integrityProblems().isEmpty else { throw RollbackError.integrityCheckFailed }
        } catch {
            try? database.close()
            throw error
        }
        try database.close()
    }

    /// 迁移之前没有数据库：删掉迁移建的库文件。
    private static func removeCreatedDatabase(paths: UpgradePaths, storeDirectoryExisted: Bool) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.databaseFile.path), let database = try? AmaiDatabase(directory: paths.store) {
            // 防御：有标记的库是已经提交的迁移，绝不删除。打不开的（建到一半的）库照常删——它是迁移自己建的。
            let marker = try? database.memoryTruthSwitchedAt()
            try? database.close()
            if marker != nil { throw RollbackError.markerPresent }
        }
        for file in UpgradeFiles.databaseFiles(paths.databaseFile) where fm.fileExists(atPath: file.path) {
            try fm.removeItem(at: file)
        }
        if !storeDirectoryExisted, UpgradeFiles.isEffectivelyEmpty(paths.store) {
            try? fm.removeItem(at: paths.store)
        }
    }
}

/// 诊断信息：逐行的"键=值"。只放步骤名、数量、错误类型、文件名与行号，**不放任何记忆内容**——
/// 界面会让用户整段复制出去。
struct UpgradeDiagnostics: Sendable, Equatable {
    /// 同一类条目最多列多少行，免得一份异常的记忆目录产生几千行。
    static let listLimit = 100

    var lines: [String] = []

    mutating func note(_ line: String) {
        lines.append(line)
    }

    /// 列出一组位置（种类 + 文件 + 行号），超过上限的只记数量。
    mutating func list(_ label: String, _ items: [String]) {
        for item in items.prefix(Self.listLimit) { lines.append("\(label): \(item)") }
        if items.count > Self.listLimit { lines.append("\(label): +\(items.count - Self.listLimit) more") }
    }

    var text: String { lines.joined(separator: "\n") }

    /// 错误的类型名（带模块与外层类型）。不用 `String(describing: error)`：有的错误的描述里带着路径或文字。
    static func typeName(_ error: any Error) -> String {
        let name = String(reflecting: type(of: error))
        let nsError = error as NSError
        // Foundation 的错误只有一个笼统的类型名，补上域与代码（都不含内容）。
        if name.hasPrefix("Foundation.") || name.hasPrefix("__C.") || name == "NSError" {
            return "\(name)(\(nsError.domain):\(nsError.code))"
        }
        return name
    }

    static func position(file: String, line: Int?) -> String {
        line.map { "\(file):\($0)" } ?? file
    }
}
