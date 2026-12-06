import AmaiCore
import AmaiMemory
import AmaiMemoryAgent
import AmaiMemoryMigration
import AmaiStore
import Foundation
import os

/// 从 v0.2.1（Markdown 记忆）升级到 v0.3.0（主数据库）的应用内迁移。启动状态是 `InstallationState.needsMigration` 时由应用调用。
///
/// 步骤（refactor-plan §9、§9.1 阶段 D；与 `amai-store memory-switch execute` 是同一套）：
///
/// 1. `preflight`：没有切换过、记忆目录可读、磁盘空间够、旧布局的记忆目录先迁到 Memory Schema v1；
/// 2. `backup`：`<数据目录>/upgrade-backup-<时间>/`——配置文件的副本、主数据库的快照（迁移之前就有库时）、
///    记忆目录与 `extracted/` 的逐文件哈希清单；记忆目录另外原样归档到 `<记忆目录>/.archive/pre-sqlite-<时间>/`；
/// 3. `rehearsal`：在一个全新的临时数据库里导入并做往返校验，有任何丢失或改变就停在这里；
/// 4. `importing`：同一个导入器导入正式数据库，数量必须与演练一致；
/// 5. `verifying`：数据库完整性检查；源文件与备份时的清单逐文件一致；行数与导入结果对得上；
/// 6. `reconciling`：合并影子数据（全新的库上是空操作），对齐记忆生成的游标；
/// 7. `committing`：在数据库里记下"数据库是记忆的真相"。**这是提交点**；
/// 8. `exporting`：向记忆目录导出一次 Markdown。
///
/// **提交点之前**的任何失败都会撤销：主数据库回到迁移之前的状态（原来没有就删掉，原来有就换回快照），
/// 记忆目录除了多出 `.archive/` 下的归档之外逐字节不变，`extracted/` 与配置文件没有动过。
/// **提交点之后**不撤销：数据库已经是真相，导出没做完就记为待完成，下次启动由 `recoverInterrupted` 补上。
///
/// 进程在任何一步被杀掉都能恢复：每一步开始之前先写迁移日志（`upgrade-journal.json`），
/// 应用每次启动、在判定 `InstallationState` **之前**调用 `recoverInterrupted`。
///
/// 调用 `run` 之前，调用方不能还开着主数据库（`InstallationState.detect` 返回的那个要先放掉）：回滚要替换数据库文件。
public struct UpgradeMigration: Sendable {
    public enum Step: String, Codable, Sendable, CaseIterable {
        case preflight, backup, rehearsal, importing, verifying, reconciling, committing, exporting
    }

    public struct Options: Sendable {
        /// 导出的 Markdown 用哪种语言写系统生成的标题。
        public var language: MemoryLanguage
        public var now: @Sendable () -> Date
        /// 记忆生成第一次运行时回头处理多久的感知数据。与 `MemoryGenerationScheduler.Options.initialBackfill` 取同一个值。
        public var initialBackfill: TimeInterval
        /// daily 里的"HH:mm"按哪个时区理解；也是游标对齐时"一天从哪里开始"的时区。
        public var timeZone: TimeZone
        /// 记忆目录里有不归迁移管的文件（不是分区文件也不是 daily 的文件，以及符号链接——导入不跟着链接走）时是否继续。
        /// 这些文件不会被导入，也不会被改动或删除，迁移之后原样留在记忆目录里；默认不继续，由界面向用户说明之后再打开。
        public var allowsUnmanagedFiles: Bool
        /// 测试用：在各个位置上注入失败，或模拟进程被杀掉。
        var hook: Hook?
        /// 测试用：替换磁盘剩余空间的读取。
        var diskProbe: @Sendable (URL) -> DiskProbe? = DiskProbe.system

        public init(
            language: MemoryLanguage = .default, now: @escaping @Sendable () -> Date = { Date() },
            initialBackfill: TimeInterval = 24 * 3600, timeZone: TimeZone = .current, allowsUnmanagedFiles: Bool = false
        ) {
            self.language = language
            self.now = now
            self.initialBackfill = initialBackfill
            self.timeZone = timeZone
            self.allowsUnmanagedFiles = allowsUnmanagedFiles
        }
    }

    /// 一次迁移的结果。只有数量、位置与时间。
    public struct Summary: Codable, Sendable, Equatable {
        /// 导入的有效长期记忆。
        public var memories: Int
        /// "变更记录"里的旧条目（存为撤下的记忆）。
        public var history: Int
        /// 笔记：系统区块之外的用户内容、日终摘要等。
        public var notes: Int
        public var activities: Int
        /// `<数据目录>/upgrade-backup-<时间>/`。
        public var backupDirectory: URL
        /// `<记忆目录>/.archive/pre-sqlite-<时间>/`：迁移之前的记忆目录，原样。
        public var memoryArchive: URL
        /// 导出时没有覆盖的文件数（迁移期间被改过的文件；数据库的版本另存在 `.conflicts/`）。
        public var exportConflicts: Int
        /// 数据库已经是真相，但向记忆目录的导出还没有完成（下次启动由 `recoverInterrupted` 补上）。
        public var exportPending: Bool
        /// 往返校验里允许的差异（标识写入、版式规范化等）的数量。
        public var allowedDifferences: Int
        /// 记忆目录里不归迁移管、原样留下的文件数。
        public var unmanagedFiles: Int
        /// 影子数据的合并：与旧记忆重复而撤下的记忆数、被旧时间线覆盖而归档后移除的活动数。全新的库上都是 0。
        public var retiredShadowMemories: Int
        public var removedShadowActivities: Int
        public var completedAt: Date
        public var duration: TimeInterval
    }

    public struct Failure: Error, Sendable, Equatable {
        public enum Reason: Sendable, Equatable {
            case insufficientDiskSpace(needed: Int64, available: Int64)
            /// 记忆目录或 `extracted/` 里有读不出来的文件，或记忆目录不是目录。
            case sourceUnreadable
            /// 往返校验发现导入会丢失或改变内容。数量是差异的条数；位置（种类、文件、行号）在诊断信息里。
            case verificationBlocked(count: Int)
            /// 记忆目录里有不归迁移管的文件（相对路径）：不是分区文件也不是 daily 的文件，以及符号链接。
            /// 用户确认之后以 `Options.allowsUnmanagedFiles` 重试。
            case unmanagedFiles([String])
            /// 正式数据库的导入结果与演练不一致。
            case importMismatch
            case integrityCheckFailed
            /// 迁移期间记忆目录或 `extracted/` 里的文件被改过。
            case sourceChanged
            /// 主数据库打不开。
            case databaseUnusable
            /// 已经迁移过。什么都没有动。
            case alreadyMigrated
            /// 上一次被打断的迁移没能收尾（撤销或补完失败），不在它上面再开始一次。
            case interruptedMigrationUnresolved
            /// 其他错误。只有错误的类型名。
            case underlying(String)
        }

        /// 失败时所在的步骤。
        public let step: Step
        public let reason: Reason
        /// 状态是否已经回到迁移之前（可以放心重试，或继续用旧数据）。为 false 时下次启动 `recoverInterrupted` 会再试。
        public let restored: Bool
        /// 可以让用户复制出去的诊断信息：步骤、数量、错误类型、文件名与行号。不含记忆内容。
        public let diagnostics: String
        /// 这次迁移的备份目录（还没有建就失败时为 nil）。
        public let backupDirectory: URL?
    }

    /// `recoverInterrupted` 的结果。
    public enum Recovery: Sendable, Equatable {
        /// 没有被打断的迁移。
        case none
        /// 上一次迁移在提交点之前被打断，已经撤销：状态回到迁移之前。
        case rolledBack
        /// 上一次迁移已经提交、导出没有做完，这次补完了。
        case completedExport(Summary)
        /// 撤销或补完失败。诊断信息不含记忆内容。下次启动会再试。
        case failed(diagnostics: String)
    }

    /// 迁移日志里留给界面读的部分（"已于某时迁移"、上次失败的诊断信息）。
    public struct LastRun: Sendable, Equatable {
        public enum State: String, Sendable {
            /// 进行中或被打断，还没有收尾。
            case interrupted
            case rolledBack
            case exportPending
            case completed
        }

        public var state: State
        /// 最后到达的步骤。
        public var step: Step
        public var updatedAt: Date
        /// 过了提交点才有。
        public var summary: Summary?
        public var diagnostics: String
    }

    public let paths: UpgradePaths
    public let options: Options

    public init(paths: UpgradePaths, options: Options = Options()) {
        self.paths = paths
        self.options = options
    }

    /// 执行迁移。`progress` 在每一步开始时调用一次，**不在主线程上**。
    ///
    /// 返回时数据库已经是真相（`InstallationState.detect` 会给出 `.current`）；`Summary.exportPending` 为 true 表示
    /// 向记忆目录的导出没有完成，不影响使用。抛出 `Failure` 时没有切换，`Failure.restored` 说明状态是否已经恢复。
    public func run(progress: @escaping @Sendable (Step) -> Void = { _ in }) async throws(Failure) -> Summary {
        let attempt = Attempt(paths: paths, options: options, progress: progress)
        do {
            return try await attempt.perform()
        } catch {
            throw await attempt.fail(error)
        }
    }

    /// 每次启动、在 `InstallationState.detect` **之前**调用：撤销或补完上一次被打断的迁移。不抛错。
    ///
    /// - 没有迁移日志，或上一次迁移已经完成 / 已经撤销：`.none`；
    /// - 提交点之前被打断：撤销（与 `run` 失败时相同），`.rolledBack`；
    /// - 已经提交、导出没做完：补上导出，`.completedExport`。
    public static func recoverInterrupted(paths: UpgradePaths, language: MemoryLanguage) async -> Recovery {
        await recoverInterrupted(paths: paths, language: language, now: { Date() }, hook: nil)
    }

    /// 上一次迁移的记录；从来没有迁移过（或日志读不出来）时为 nil。
    public static func lastRun(paths: UpgradePaths) -> LastRun? {
        guard let journal = try? UpgradeJournal.load(support: paths.support) else { return nil }
        let state: LastRun.State = switch journal.phase {
        case .running, .rollingBack: .interrupted
        case .rolledBack: .rolledBack
        case .committed: .exportPending
        case .completed: .completed
        }
        return LastRun(
            state: state, step: journal.step, updatedAt: journal.updatedAt, summary: journal.summary,
            diagnostics: journal.diagnostics.joined(separator: "\n")
        )
    }

    // MARK: - 测试用的注入点

    enum HookPoint: Sendable, Equatable {
        /// 这一步的日志已经写好，还没有开始做。
        case before(Step)
        case after(Step)
        /// 正式数据库导入期间的第几次写入之前（`MemoryImporter.beforeWrite`）。
        case importWrite(Int)
        /// 标记已经写进数据库，日志还没有更新。
        case markerWritten
        case rollback(UpgradeRollback.Stage)
    }

    typealias Hook = @Sendable (HookPoint) throws -> Void

    /// 测试用：从注入点抛出它，模拟进程在这里被杀掉——不撤销、不更新日志，只关掉数据库连接（进程死了连接自然就没了）。
    struct SimulatedCrash: Error {}

    /// 旧时间线导入成活动时用的来源（`MemoryImporter`）。
    static let legacyActivityOrigin = WriteAuthor.system("legacy:extraction").storageValue

    // MARK: - 游标对齐

    /// 让记忆生成的第一次运行不去重新描述旧时间线已经覆盖的时段。
    ///
    /// 调度器第一次运行时从"现在 − 回填范围"开始（`MemoryGenerationScheduler.plan`）。升级的用户在最近这段时间里
    /// 已经有旧管线写下的时间线，从那里再描述一遍会得到两份重叠的活动。所以把增量游标放在
    /// `max(最后一条旧活动的结束时间, 现在 − 回填范围)`（不晚于现在），日终游标放在那一刻所在那天的开始——
    /// 与调度器自己的第一次运行是同一种算法，只是起点换了。
    ///
    /// 已经设过的游标不动（影子运行过的库）；没有导入任何旧活动时也不动，留给调度器按默认处理。
    /// - Returns: 这次设了几个游标。
    @discardableResult
    static func alignGenerationCursors(
        database: AmaiDatabase, now: Date, initialBackfill: TimeInterval, timeZone: TimeZone
    ) async throws -> Int {
        var query = ActivityQuery()
        query.limit = Int(Int32.max)
        let latest = try await database.searchActivities(query, as: .owner)
            .filter { $0.origin == legacyActivityOrigin }.map(\.end).max()
        guard let latest else { return 0 }
        let position = min(now, max(latest, now.addingTimeInterval(-initialBackfill)))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = calendar.startOfDay(for: position)
        var changed = 0
        let pairs = [
            (MemoryGenerationScheduler.incrementalCursor, MemoryGenerationScheduler.dayCloseCursor),
            (MemoryGenerationScheduler.fallbackIncrementalCursor, MemoryGenerationScheduler.fallbackDayCloseCursor),
        ]
        for (incremental, dayClose) in pairs {
            if try await database.cursor(incremental) == nil {
                try await database.setCursor(incremental, to: position, now: now)
                changed += 1
            }
            if try await database.cursor(dayClose) == nil {
                try await database.setCursor(dayClose, to: day, now: now)
                changed += 1
            }
        }
        return changed
    }

    // MARK: - 恢复

    static func recoverInterrupted(
        paths: UpgradePaths, language: MemoryLanguage, now: @escaping @Sendable () -> Date, hook: Hook?
    ) async -> Recovery {
        let log = AmaiLog.logger("upgrade")
        let journal: UpgradeJournal
        do {
            guard let loaded = try UpgradeJournal.load(support: paths.support) else { return .none }
            journal = loaded
        } catch {
            // 读不懂的日志不能当作"没有迁移过"，也没法据此撤销：挪到一边留作诊断。导入是幂等的，之后重新迁移是安全的。
            let aside = setAsideUnreadableJournal(paths: paths, now: now())
            log.error("upgrade journal unreadable")
            return .failed(diagnostics: "recover: journal unreadable; moved to \(aside ?? "-")")
        }
        switch journal.phase {
        case .completed, .rolledBack:
            return .none
        case .committed:
            return await finishExport(journal, paths: paths, language: language, now: now)
        case .running, .rollingBack:
            // 日志写在数据库的标记之前：停在"提交"这一步时，要去数据库里看标记才知道有没有提交。
            if journal.phase == .running, journal.mayBeCommitted, markerIsSet(paths: paths) {
                return await finishExport(journal, paths: paths, language: language, now: now)
            }
            do {
                let result = try await UpgradeRollback.perform(paths: paths, journal: journal, now: now, hook: hook)
                return result.restored ? .rolledBack : .failed(diagnostics: result.journal.diagnostics.joined(separator: "\n"))
            } catch {
                return .failed(diagnostics: "recover: rollback interrupted")
            }
        }
    }

    private static func markerIsSet(paths: UpgradePaths) -> Bool {
        guard FileManager.default.fileExists(atPath: paths.databaseFile.path),
              let database = try? AmaiDatabase(directory: paths.store)
        else { return false }
        defer { try? database.close() }
        return (try? database.memoryTruthSwitchedAt()) != nil
    }

    /// 已经提交的迁移：补上向记忆目录的导出。导出是幂等的（已经写过的文件按哈希跳过）。
    private static func finishExport(
        _ journal: UpgradeJournal, paths: UpgradePaths, language: MemoryLanguage, now: @Sendable () -> Date
    ) async -> Recovery {
        var journal = journal
        let log = AmaiLog.logger("upgrade")
        let fm = FileManager.default
        if let backup = journal.backupURL(support: paths.support) {
            try? fm.removeItem(at: backup.appendingPathComponent(UpgradeRollback.verifyStoreDirectory, isDirectory: true))
        }
        func failed(_ line: String) -> Recovery {
            journal.diagnostics.append(line)
            try? journal.save(support: paths.support, now: now())
            return .failed(diagnostics: journal.diagnostics.joined(separator: "\n"))
        }
        guard fm.fileExists(atPath: paths.databaseFile.path), let database = try? AmaiDatabase(directory: paths.store) else {
            return failed("recover: database unusable")
        }
        defer { try? database.close() }
        do {
            guard try database.memoryTruthSwitchedAt() != nil else {
                // 标记被清掉了（用开发者工具回滚过，或换回了旧的库）：Markdown 重新是真相。
                // 这份日志已经过时——再按"替换导入时读到的源文件"导出会覆盖用户之后的修改。
                journal.phase = .rolledBack
                journal.diagnostics.append("recover: marker absent; journal is stale")
                try? journal.save(support: paths.support, now: now())
                return .none
            }
            journal.phase = .committed
            journal.step = .exporting
            let timeZone = TimeZone(identifier: journal.timeZone) ?? .current
            let export = try await MemoryExporter(
                database: database, root: paths.memory, language: language, ledger: MemoryMigrationLedger(database: database),
                timeZone: timeZone
            ).run(replacingImportedSources: true, now: now())
            var summary = journal.summary ?? Summary(
                memories: 0, history: 0, notes: 0, activities: 0,
                backupDirectory: journal.backupURL(support: paths.support) ?? paths.support,
                memoryArchive: paths.memory.appendingPathComponent(MemoryDirectory.archiveDirectory, isDirectory: true)
                    .appendingPathComponent(journal.memoryArchive ?? "", isDirectory: true),
                exportConflicts: 0, exportPending: true, allowedDifferences: 0, unmanagedFiles: 0,
                retiredShadowMemories: 0, removedShadowActivities: 0, completedAt: now(), duration: 0
            )
            summary.exportConflicts = export.conflicts.count
            summary.exportPending = false
            summary.completedAt = now()
            journal.summary = summary
            journal.phase = .completed
            journal.diagnostics.append(
                "recover: export written=\(export.written.count) unchanged=\(export.unchanged.count) conflicts=\(export.conflicts.count)"
            )
            try journal.save(support: paths.support, now: now())
            log.notice("upgrade export completed after restart: \(export.written.count) written, \(export.conflicts.count) conflicts")
            return .completedExport(summary)
        } catch {
            log.error("upgrade export failed after restart: \(UpgradeDiagnostics.typeName(error), privacy: .public)")
            return failed("recover: export failed error=\(UpgradeDiagnostics.typeName(error))")
        }
    }

    /// 返回挪到的文件名；挪不动返回 nil。
    @discardableResult
    static func setAsideUnreadableJournal(paths: UpgradePaths, now: Date) -> String? {
        let name = "upgrade-journal.unreadable-\(UpgradeFiles.stamp(now, timeZone: .current))-\(UUID().uuidString.prefix(8)).json"
        do {
            try FileManager.default.moveItem(at: UpgradeJournal.url(in: paths.support), to: paths.support.appendingPathComponent(name))
            return name
        } catch {
            return nil
        }
    }
}

extension UpgradeMigration.Failure.Reason {
    /// 写进日志与诊断信息的名称。不含内容（不归迁移管的文件只记数量，文件名另列）。
    var label: String {
        switch self {
        case .insufficientDiskSpace(let needed, let available): "insufficientDiskSpace(needed=\(needed),available=\(available))"
        case .sourceUnreadable: "sourceUnreadable"
        case .verificationBlocked(let count): "verificationBlocked(\(count))"
        case .unmanagedFiles(let files): "unmanagedFiles(\(files.count))"
        case .importMismatch: "importMismatch"
        case .integrityCheckFailed: "integrityCheckFailed"
        case .sourceChanged: "sourceChanged"
        case .databaseUnusable: "databaseUnusable"
        case .alreadyMigrated: "alreadyMigrated"
        case .interruptedMigrationUnresolved: "interruptedMigrationUnresolved"
        case .underlying(let type): "underlying(\(type))"
        }
    }
}

// MARK: - 一次迁移

/// 一次 `run` 的状态：日志、诊断信息、手里开着的数据库连接。
private actor Attempt {
    /// 迁移自己判断出的失败原因。
    struct Abort: Error {
        let reason: UpgradeMigration.Failure.Reason

        init(_ reason: UpgradeMigration.Failure.Reason) {
            self.reason = reason
        }
    }

    typealias Step = UpgradeMigration.Step
    typealias Summary = UpgradeMigration.Summary

    private let paths: UpgradePaths
    private let options: UpgradeMigration.Options
    private let progress: @Sendable (Step) -> Void
    private let log = AmaiLog.logger("upgrade")

    private var step = Step.preflight
    /// 日志开始写之前（数据库打不开、已经迁移过）为 nil：那时什么都没有动过，也不需要撤销。
    private var journal: UpgradeJournal?
    private var diagnostics = UpgradeDiagnostics()
    private var database: AmaiDatabase?
    private var verifyStore: AmaiDatabase?

    init(paths: UpgradePaths, options: UpgradeMigration.Options, progress: @escaping @Sendable (Step) -> Void) {
        self.paths = paths
        self.options = options
        self.progress = progress
    }

    // MARK: 日志与步骤

    private func save() throws {
        guard var current = journal else { return }
        current.diagnostics = diagnostics.lines
        try current.save(support: paths.support, now: options.now())
        journal = current
    }

    /// 开始一步：**先**把步骤写进日志，再做事。这样被杀掉之后，日志里的步骤不会落后于实际做到的地方。
    private func begin(_ next: Step) throws {
        step = next
        journal?.step = next
        try save()
        if next != .preflight { progress(next) }
        log.notice("upgrade step \(next.rawValue, privacy: .public)")
        try options.hook?(.before(next))
        try Task.checkCancellation()
    }

    private func finish(_ current: Step) throws {
        try options.hook?(.after(current))
    }

    private func closeHandles() {
        for handle in [database, verifyStore].compactMap({ $0 }) {
            do {
                try handle.close()
            } catch {
                diagnostics.note("close: error=\(UpgradeDiagnostics.typeName(error))")
            }
        }
        database = nil
        verifyStore = nil
    }

    private func removeVerifyStore(in backup: URL) {
        if let store = verifyStore {
            try? store.close()
            verifyStore = nil
        }
        try? FileManager.default.removeItem(at: backup.appendingPathComponent(UpgradeRollback.verifyStoreDirectory, isDirectory: true))
    }

    // MARK: 步骤

    func perform() async throws -> Summary {
        let fm = FileManager.default
        let started = options.now()
        progress(.preflight)
        try await settleEarlierAttempt()

        // —— 1. preflight ——
        // 这两项检查在写日志之前：数据库打不开或已经迁移过时，什么都不动（上一次成功的日志也不覆盖）。
        let databaseExisted = fm.fileExists(atPath: paths.databaseFile.path)
        let storeExisted = fm.fileExists(atPath: paths.store.path)
        if databaseExisted {
            do {
                let opened = try AmaiDatabase(directory: paths.store)
                database = opened
                if try opened.memoryTruthSwitchedAt() != nil { throw Abort(.alreadyMigrated) }
            } catch let abort as Abort {
                throw abort
            } catch {
                throw Abort(.databaseUnusable)
            }
        }
        journal = UpgradeJournal(
            phase: .running, step: .preflight, startedAt: started, updatedAt: started,
            databaseExisted: databaseExisted, storeDirectoryExisted: storeExisted, timeZone: options.timeZone.identifier
        )
        diagnostics.note(
            "upgrade: journal=\(UpgradeJournal.currentVersion) language=\(options.language.rawValue) databaseExisted=\(databaseExisted)"
        )
        try begin(.preflight)

        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: paths.memory.path, isDirectory: &isDirectory) {
            // 只有 `extracted/` 的安装：导入与之后的导出都需要记忆目录在。新建一个空目录不改动任何已有的东西。
            do {
                try fm.createDirectory(at: paths.memory, withIntermediateDirectories: true)
            } catch {
                throw Abort(.sourceUnreadable)
            }
        } else if !isDirectory.boolValue {
            throw Abort(.sourceUnreadable)
        }
        guard (try? fm.contentsOfDirectory(atPath: paths.memory.path)) != nil else { throw Abort(.sourceUnreadable) }

        let memoryBytes = UpgradeFiles.size(of: paths.memory, skippingTopLevel: [MemoryDirectory.archiveDirectory])
        let databaseBytes = UpgradeFiles.databaseFiles(paths.databaseFile).map(UpgradeFiles.fileSize).reduce(0, +)
        let disk = DiskRequirement.check(paths: paths, memoryBytes: memoryBytes, databaseBytes: databaseBytes, probe: options.diskProbe)
        disk.lines.forEach { diagnostics.note($0) }
        if let shortfall = disk.shortfall {
            throw Abort(.insufficientDiskSpace(needed: shortfall.needed, available: shortfall.available))
        }

        // 旧布局（summary.md、work/ 等）先迁到 Memory Schema v1。发布过的每个版本每次启动都执行它：幂等，自带归档。
        // 放在备份之前：这里失败时还什么都没有建。
        let schema = try SchemaMigration(root: paths.memory).migrate(now: options.now())
        diagnostics.note("preflight: legacyLayoutFilesMigrated=\(schema.migrated.count)")
        try finish(.preflight)

        // —— 2. backup ——
        try begin(.backup)
        let backup = try makeBackupDirectory(at: started)
        journal?.backupDirectory = backup.lastPathComponent
        try save()
        if fm.fileExists(atPath: paths.config.path) {
            try fm.copyItem(at: paths.config, to: backup.appendingPathComponent("config.json"))
        }
        if let database {
            try await database.backup(to: backup.appendingPathComponent(UpgradeRollback.snapshotFileName))
            journal?.snapshotTaken = true
            try save()
        }
        let manifest = try currentManifest()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest).write(to: backup.appendingPathComponent(UpgradeManifest.fileName), options: .atomic)
        let archive = try archiveMemory()
        journal?.memoryArchive = archive.url.lastPathComponent
        diagnostics.note(
            "backup: memoryFiles=\(manifest.memory.count) extractedFiles=\(manifest.extracted.count) archiveReused=\(archive.reused) snapshot=\(database != nil)"
        )
        try save()
        if let database {
            // 迁移之前库里已经有记忆或活动（影子运行过）：整份导出成 JSON 留在备份里，与开发者工具的切换相同。
            let existing = try await database.derivedStatistics()
            if existing.memories + existing.activities > 0 {
                let json = try await MemoryJSONExporter(database: database).write(
                    to: backup.appendingPathComponent("shadow-export", isDirectory: true), now: options.now(), timeZone: options.timeZone
                )
                diagnostics.note("backup: shadowExport memories=\(json.memories) activities=\(json.activities) notes=\(json.notes)")
            }
        }
        try finish(.backup)

        // —— 3. rehearsal ——
        // 往返校验在一个全新的数据库里做：正式数据库里可能已经有影子期间写下的条目，导出会比原文多出它们，那不是导入的问题。
        try begin(.rehearsal)
        let verifyDirectory = backup.appendingPathComponent(UpgradeRollback.verifyStoreDirectory, isDirectory: true)
        try? fm.removeItem(at: verifyDirectory)
        let rehearsalStore = try AmaiDatabase(directory: verifyDirectory)
        verifyStore = rehearsalStore
        let rehearsalLedger = MemoryMigrationLedger(database: rehearsalStore)
        let rehearsal = try await MemoryImporter(
            root: paths.memory, extracted: paths.extracted, database: rehearsalStore, ledger: rehearsalLedger, timeZone: options.timeZone
        ).run()
        let verification = try await MemoryMigrationVerifier(
            root: paths.memory, database: rehearsalStore, ledger: rehearsalLedger, language: options.language, timeZone: options.timeZone
        ).run()
        // 演练库里是记忆内容的副本：用完立刻删，不等迁移结束。
        removeVerifyStore(in: backup)
        note("rehearsal", rehearsal)
        diagnostics.note(
            "rehearsal: blocking=\(verification.differences.count) allowed=\(verification.allowed.count) filesCompared=\(verification.filesCompared)"
        )
        // 不归迁移管的：导入器报告的（不是分区文件也不是 daily），加上它根本看不见的（记忆目录里的符号链接）。
        let unmanaged = (rehearsal.notImported.filter { $0.kind == .unsupportedFile }.map(\.file)
            + UpgradeFiles.linkedEntries(in: paths.memory)).sorted()
        let lost = rehearsal.notImported.filter { $0.kind != .unsupportedFile }
        if !verification.canSwitch || !lost.isEmpty {
            diagnostics.list("blocked", verification.differences.map {
                "\($0.kind.rawValue) \(UpgradeDiagnostics.position(file: $0.file, line: $0.line))"
            })
            diagnostics.list("notImported", lost.map { "\($0.kind.rawValue) \(UpgradeDiagnostics.position(file: $0.file, line: $0.line))" })
            throw Abort(.verificationBlocked(count: verification.differences.isEmpty ? lost.count : verification.differences.count))
        }
        if !unmanaged.isEmpty {
            diagnostics.list("unmanaged", unmanaged)
            if !options.allowsUnmanagedFiles { throw Abort(.unmanagedFiles(unmanaged)) }
        }
        try finish(.rehearsal)

        // —— 4. importing ——
        // 从这一步起正式数据库会被改动（原来没有的话在这里建）。步骤已经先写进日志：之后被杀掉，恢复时知道要换回快照或删库。
        try begin(.importing)
        let live: AmaiDatabase
        if let database {
            live = database
        } else {
            do {
                live = try AmaiDatabase(directory: paths.store)
            } catch {
                throw Abort(.databaseUnusable)
            }
            database = live
        }
        let ledger = MemoryMigrationLedger(database: live)
        var importer = MemoryImporter(
            root: paths.memory, extracted: paths.extracted, database: live, ledger: ledger, timeZone: options.timeZone
        )
        if let hook = options.hook {
            importer.beforeWrite = { count in try hook(.importWrite(count)) }
        }
        let imported = try await importer.run()
        note("import", imported)
        let stray = imported.notImported.filter { $0.kind != .unsupportedFile }
        let sameAsRehearsal = imported.memories.total == rehearsal.memories.total && imported.history.total == rehearsal.history.total
            && imported.notes.total == rehearsal.notes.total && imported.activities.total == rehearsal.activities.total
        if !stray.isEmpty || !sameAsRehearsal {
            diagnostics.list("notImported", stray.map { "\($0.kind.rawValue) \(UpgradeDiagnostics.position(file: $0.file, line: $0.line))" })
            // 两次导入读的是同一份输入。结果不同，先看是不是输入在这期间被改了——那样的话原因更明确。
            try requireSourcesUnchanged(since: manifest)
            throw Abort(.importMismatch)
        }
        try finish(.importing)

        // —— 5. verifying ——
        try begin(.verifying)
        let problems = try await live.integrityProblems()
        if !problems.isEmpty {
            diagnostics.note("verify: integrityProblems=\(problems.count)")
            throw Abort(.integrityCheckFailed)
        }
        try requireSourcesUnchanged(since: manifest)
        let rows = try await live.derivedStatistics()
        let expected = (memories: imported.memories.total + imported.history.total, notes: imported.notes.total, activities: imported.activities.total)
        diagnostics.note("verify: rows memories=\(rows.memories) notes=\(rows.notes) activities=\(rows.activities)")
        // 全新的库里只有这次导入的行，数量应当正好相等；原来就有库的话里面还有别的行，只能要求不少于导入的。
        let consistent = databaseExisted
            ? rows.memories >= expected.memories && rows.notes >= expected.notes && rows.activities >= expected.activities
            : rows.memories == expected.memories && rows.notes == expected.notes && rows.activities == expected.activities
        if !consistent { throw Abort(.importMismatch) }
        try finish(.verifying)

        // —— 6. reconciling ——
        try begin(.reconciling)
        let plan = try await ShadowReconciliation.plan(database: live)
        let outcome = try await ShadowReconciliation.apply(
            plan, database: live, archive: backup.appendingPathComponent("shadow-activities-removed.json"), now: options.now()
        )
        diagnostics.note(
            "reconcile: memoriesKept=\(plan.keptMemories.count) memoriesRetired=\(outcome.retiredMemories) activitiesKept=\(plan.keptActivities.count) "
                + "activitiesReferenced=\(plan.referencedActivities.count) activitiesRemoved=\(outcome.deletedActivities) "
                + "userProtected=\(plan.userProtected) skipped=\(outcome.skipped)"
        )
        let cursors = try await UpgradeMigration.alignGenerationCursors(
            database: live, now: options.now(), initialBackfill: options.initialBackfill, timeZone: options.timeZone
        )
        diagnostics.note("reconcile: cursorsSet=\(cursors)")
        try finish(.reconciling)

        // —— 7. committing ——
        // 结果先写进日志：标记写下之后、日志更新之前被杀掉的话，恢复时靠数据库里的标记认出已经提交，再用这份结果补完导出。
        var summary = Summary(
            memories: imported.memories.total, history: imported.history.total, notes: imported.notes.total,
            activities: imported.activities.total, backupDirectory: backup, memoryArchive: archive.url, exportConflicts: 0,
            exportPending: true, allowedDifferences: verification.allowed.count, unmanagedFiles: unmanaged.count,
            retiredShadowMemories: outcome.retiredMemories, removedShadowActivities: outcome.deletedActivities,
            completedAt: started, duration: 0
        )
        journal?.summary = summary
        try begin(.committing)
        try await live.markMemoryTruthDatabase(at: options.now())

        // —— 提交点之后：数据库已经是真相，下面任何失败都不撤销，只把导出记为待完成 ——
        do {
            try options.hook?(.markerWritten)
            journal?.phase = .committed
            try save()
            try finish(.committing)

            // —— 8. exporting ——
            try begin(.exporting)
            let export = try await MemoryExporter(
                database: live, root: paths.memory, language: options.language, ledger: ledger, timeZone: options.timeZone
            ).run(replacingImportedSources: true, now: options.now())
            summary.exportConflicts = export.conflicts.count
            summary.exportPending = false
            diagnostics.note(
                "export: written=\(export.written.count) unchanged=\(export.unchanged.count) conflicts=\(export.conflicts.count) "
                    + "suppressedBlocks=\(export.suppressedBlocks.count)"
            )
        } catch let crash as UpgradeMigration.SimulatedCrash {
            throw crash
        } catch {
            diagnostics.note("export: pending error=\(UpgradeDiagnostics.typeName(error))")
            log.error("upgrade export failed after commit: \(UpgradeDiagnostics.typeName(error), privacy: .public)")
        }
        summary.completedAt = options.now()
        summary.duration = summary.completedAt.timeIntervalSince(started)
        journal?.summary = summary
        journal?.phase = summary.exportPending ? .committed : .completed
        // 写不进去也不算失败：日志停在 committed，下次启动补一次导出（幂等），再记为完成。
        try? save()
        log.notice(
            "upgrade finished: memories \(summary.memories), history \(summary.history), notes \(summary.notes), activities \(summary.activities), export conflicts \(summary.exportConflicts), export pending \(summary.exportPending)"
        )
        do {
            try finish(.exporting)
        } catch let crash as UpgradeMigration.SimulatedCrash {
            throw crash
        } catch {}
        closeHandles()
        return summary
    }

    /// 上一次迁移没有收尾（应用没有先调用 `recoverInterrupted`，或那次恢复失败了）：先收尾，收不了就不开始。
    private func settleEarlierAttempt() async throws {
        let earlier: UpgradeJournal?
        do {
            earlier = try UpgradeJournal.load(support: paths.support)
        } catch {
            let aside = UpgradeMigration.setAsideUnreadableJournal(paths: paths, now: options.now())
            diagnostics.note("preflight: unreadable journal moved to \(aside ?? "-")")
            return
        }
        guard let earlier, earlier.phase != .completed, earlier.phase != .rolledBack else { return }
        let recovery = await UpgradeMigration.recoverInterrupted(
            paths: paths, language: options.language, now: options.now, hook: options.hook
        )
        if case .failed(let text) = recovery {
            diagnostics.note("preflight: earlier attempt unresolved")
            text.split(separator: "\n").forEach { diagnostics.note("earlier: \($0)") }
            throw Abort(.interruptedMigrationUnresolved)
        }
    }

    /// `<数据目录>/upgrade-backup-<时间>/`。同一秒里重试（或测试里时间固定）时在后面加序号，不复用上一次的目录。
    private func makeBackupDirectory(at date: Date) throws -> URL {
        let fm = FileManager.default
        let stem = "upgrade-backup-" + UpgradeFiles.stamp(date, timeZone: options.timeZone)
        var name = stem
        var attempt = 2
        while fm.fileExists(atPath: paths.support.appendingPathComponent(name).path) {
            name = "\(stem)-\(attempt)"
            attempt += 1
        }
        let url = paths.support.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func currentManifest() throws -> UpgradeManifest {
        do {
            return UpgradeManifest(
                createdAt: options.now(),
                memory: try UpgradeFiles.hashes(in: paths.memory, skippingTopLevel: [MemoryDirectory.archiveDirectory]),
                extracted: try UpgradeFiles.hashes(in: paths.extracted)
            )
        } catch UpgradeFiles.FileError.unreadable(let path) {
            diagnostics.note("unreadable: \(path)")
            throw Abort(.sourceUnreadable)
        }
    }

    private func requireSourcesUnchanged(since manifest: UpgradeManifest) throws {
        let changed = try currentManifest().changes(comparedTo: manifest)
        guard !changed.isEmpty else { return }
        diagnostics.note("verify: sourceFilesChanged=\(changed.count)")
        diagnostics.list("changed", changed)
        throw Abort(.sourceChanged)
    }

    /// 归档记忆目录。上一次失败的迁移留下的归档如果与现在的文件逐个相同（清单一致、归档自身也完好），直接复用，不再复制一份。
    private func archiveMemory() throws -> (url: URL, reused: Bool) {
        let fm = FileManager.default
        let skipped: Set<String> = [MemoryDirectory.archiveDirectory]
        let current: [String: String]
        do {
            current = try UpgradeFiles.hashes(in: paths.memory, skippingTopLevel: skipped, includingIgnored: true)
        } catch {
            throw Abort(.sourceUnreadable)
        }
        let container = paths.memory.appendingPathComponent(MemoryDirectory.archiveDirectory, isDirectory: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let names = ((try? fm.contentsOfDirectory(atPath: container.path)) ?? [])
            .filter { $0.hasPrefix(MemoryMigrationArchive.prefix) && !$0.hasSuffix(".json") }.sorted(by: >)
        for name in names {
            let candidate = container.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Data(contentsOf: MemoryMigrationArchive.manifestURL(for: candidate)),
                  let manifest = try? decoder.decode(MemoryMigrationArchive.Manifest.self, from: data), manifest.files == current,
                  (try? UpgradeFiles.hashes(in: candidate, includingIgnored: true)) == current
            else { continue }
            return (candidate, true)
        }
        // 归档按秒命名、不覆盖同名的：同一秒里已经有一份内容不同的归档时往后挪一秒。
        var date = options.now()
        for _ in 0..<120 {
            do {
                return (try MemoryMigrationArchive.archive(root: paths.memory, now: date), false)
            } catch MemoryMigrationArchive.ArchiveError.archiveExists {
                date = date.addingTimeInterval(1)
            }
        }
        throw MemoryMigrationArchive.ArchiveError.archiveExists(MemoryMigrationArchive.prefix)
    }

    private func note(_ label: String, _ report: ImportReport) {
        diagnostics.note(
            "\(label): memories=\(report.memories.total) history=\(report.history.total) notes=\(report.notes.total) "
                + "activities=\(report.activities.total) files=\(report.filesImported + report.filesUnchanged) "
                + "notImported=\(report.notImported.count) preservedAsNotes=\(report.preservedAsNotes.count)"
        )
        let kinds = Dictionary(grouping: report.issues, by: \.kind.rawValue).map { "\($0.key)=\($0.value.count)" }.sorted()
        if !kinds.isEmpty { diagnostics.note("\(label): issues \(kinds.joined(separator: " "))") }
    }

    // MARK: 失败

    func fail(_ error: any Error) async -> UpgradeMigration.Failure {
        closeHandles()
        let backup = journal?.backupURL(support: paths.support)
        if error is UpgradeMigration.SimulatedCrash {
            return UpgradeMigration.Failure(
                step: step, reason: .underlying("SimulatedCrash"), restored: false, diagnostics: diagnostics.text, backupDirectory: backup
            )
        }
        let reason: UpgradeMigration.Failure.Reason
        switch error {
        case let abort as Abort: reason = abort.reason
        case MemoryImporter.ImportError.rootMissing: reason = .sourceUnreadable
        default: reason = .underlying(UpgradeDiagnostics.typeName(error))
        }
        diagnostics.note("failed: step=\(step.rawValue) reason=\(reason.label)")
        log.error("upgrade failed at \(self.step.rawValue, privacy: .public): \(reason.label, privacy: .public)")

        guard var current = journal, current.phase == .running else {
            // 日志还没有开始写（数据库打不开、已经迁移过、上一次的没能收尾）：这一次什么都没有动。
            return UpgradeMigration.Failure(
                step: step, reason: reason, restored: reason != .interruptedMigrationUnresolved, diagnostics: diagnostics.text,
                backupDirectory: backup
            )
        }
        current.failure = UpgradeJournal.FailureRecord(step: step, reason: reason.label)
        current.diagnostics = diagnostics.lines
        // 撤销不随调用方的取消而中断：迁移被取消正是需要把状态恢复好的时候。
        let (paths, options) = (paths, options)
        let pending = current
        let result = await Task.detached {
            try? await UpgradeRollback.perform(paths: paths, journal: pending, now: options.now, hook: options.hook)
        }.value
        guard let result else {
            // 只有测试注入的"撤销途中被杀掉"会到这里。
            return UpgradeMigration.Failure(step: step, reason: reason, restored: false, diagnostics: diagnostics.text, backupDirectory: backup)
        }
        journal = result.journal
        return UpgradeMigration.Failure(
            step: step, reason: reason, restored: result.restored, diagnostics: result.journal.diagnostics.joined(separator: "\n"),
            backupDirectory: backup
        )
    }
}
