import AmaiCore
import AmaiMemory
import AmaiMemoryAgent
import CryptoKit
import AmaiMemoryMigration
import AmaiStore
import AmaiUpgrade
import Foundation

/// `amai-store memory-switch plan|execute|rollback`：记忆从 Markdown 切换到主数据库（refactor-plan §9.1 阶段 D）。
///
/// - `plan`：把记忆目录、`extracted/` 与主数据库（`VACUUM INTO` 的一致快照，应用运行时也可以做）复制到 `--work`，
///   在副本上执行与 `execute` 完全相同的步骤，再在副本上演练一次回滚。**不改动任何真实数据**；只输出数量与种类。
/// - `execute`：在真实目录上执行。要求 Amai 已退出，并且带 `--confirm`（用户确认之后）。步骤与应用内的升级迁移
///   是同一套（`AmaiUpgrade.UpgradeMigration`）：
///   1. 检查（没有切换过、磁盘空间）；
///   2. 备份到 `<数据目录>/upgrade-backup-<时间>/`（主数据库 `VACUUM INTO` 的快照、源文件哈希清单、
///      影子期间 Agent 写下的数据的 JSON 导出），记忆目录归档到 `<记忆目录>/.archive/pre-sqlite-<时间>/`；
///   3. 往返校验（在全新的临时数据库里导入、导出、逐条比对）：有阻止切换的差异就停在这里，正式数据库不动；
///   4. 导入正式数据库，数量与演练一致；
///   5. 完整性检查，源文件没有在这期间被改过；
///   6. 合并影子数据（`ShadowReconciliation`：重复的影子记忆撤下、旧时间线覆盖的影子活动删除、用户的内容不动）；
///   7. 在数据库里记下"数据库是真相"；
///   8. 导出一次 Markdown（被外部修改过的文件不覆盖，记为冲突）。
///   第 7 步之前任何一步失败，主数据库恢复成执行之前的样子。
///   之后启动 Amai：不再启动旧整理与旧同步，记忆生成的结果定期导出到记忆目录。
/// - `rollback`：要求 Amai 已退出。先强制导出最后一次 Markdown 与 JSON（失败或有内容写不进去就不回滚），
///   再清掉"数据库是真相"的标记（旧整理在下次启动时恢复，读的是这次导出的 Markdown）；`--restore-archive <归档>` 时
///   另外把记忆目录恢复成切换前的归档（当前的记忆目录先整个改名保留，不删除）。
/// - `restore-shadow --file <归档>`：把切换时移除的影子活动原样恢复。
enum MemorySwitchCommand {
    struct Paths {
        var memory: URL
        var extracted: URL?
        var store: URL
    }

    static func appIsRunning() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "Amai"]
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return true
        }
    }

    static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    // MARK: - plan

    static func plan(_ paths: Paths, work: URL) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: work.path), !(try fm.contentsOfDirectory(atPath: work.path)).isEmpty {
            fail("--work 必须是不存在或空的目录：\(work.path)")
        }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let copy = Paths(
            memory: work.appendingPathComponent("memory", isDirectory: true),
            extracted: paths.extracted.map { _ in work.appendingPathComponent("extracted", isDirectory: true) },
            store: work.appendingPathComponent("store", isDirectory: true)
        )
        try fm.copyItem(at: paths.memory, to: copy.memory)
        if let source = paths.extracted, let target = copy.extracted { try fm.copyItem(at: source, to: target) }
        try fm.createDirectory(at: copy.store, withIntermediateDirectories: true)
        let live = try AmaiDatabase.openExistingForWriting(directory: paths.store)
        try await live.backup(to: copy.store.appendingPathComponent(AmaiDatabase.databaseFileName))
        print("副本：\(work.path)（含真实记忆，用完请删除）")

        let originalHash = try directoryDigest(paths.memory)
        guard try await execute(copy, support: work) else { return }

        print("")
        print("回滚演练（副本上）：")
        // 切换后模拟一条新记忆（只在副本里），确认回滚前的强制导出把它写进了 Markdown。
        let database = try AmaiDatabase(directory: copy.store)
        let marker = "回滚演练用的记忆 \(UUID().uuidString.prefix(8))"
        _ = try await database.createMemory(MemoryWrite(category: "general", section: nil, text: marker, privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))), by: .user)
        try await rollback(store: copy.store, memory: copy.memory, restoreArchive: nil, acceptConflicts: false)
        let exported = (try? String(contentsOf: copy.memory.appendingPathComponent("general.md"), encoding: .utf8))?.contains(marker) ?? false
        print("  切换后新增的记忆在回滚前的导出里：\(exported ? "是" : "**否**")；标记已清除：\(try database.memoryTruthSwitchedAt() == nil ? "是" : "**否**")")
        let archives = (try? fm.contentsOfDirectory(at: copy.memory.appendingPathComponent(MemoryDirectory.archiveDirectory), includingPropertiesForKeys: nil)) ?? []
        if let archive = archives.first(where: { $0.hasDirectoryPath && $0.lastPathComponent.hasPrefix("pre-sqlite-") }) {
            let restored = work.appendingPathComponent("memory-restored", isDirectory: true)
            let report = try MemoryMigrationArchive.restore(archive: archive, to: restored)
            let same = try directoryDigest(restored) == originalHash
            print("  从归档恢复：\(report.files) 个文件，与切换前的记忆目录\(same ? "逐文件一致" : "**不一致**")")
        }
        print("真实数据没有改动（记忆目录哈希\(try directoryDigest(paths.memory) == originalHash ? "前后一致" : "**变了：应用在运行中写入了**")）。")
    }

    // MARK: - execute

    /// 返回是否切换成功。
    ///
    /// 步骤由 `UpgradeMigration` 执行——与应用内的升级迁移是同一套代码，所以这里也有它的保护：
    /// 提交之前任何一步失败，主数据库都会恢复成执行之前的样子；备份与迁移日志写在 `support` 下
    /// （`upgrade-backup-<时间>/`、`upgrade-journal.json`）。这里只负责打印，不打印任何记忆内容。
    @discardableResult
    static func execute(_ paths: Paths, support: URL) async throws -> Bool {
        let upgrade = UpgradePaths(
            support: support, memory: paths.memory,
            // 没有给 --extracted：指向一个不存在的目录，导入按"没有旧片段"处理（daily 时间线里的条目按 Markdown 重建）。
            extracted: paths.extracted ?? support.appendingPathComponent("extracted-not-given-\(UUID().uuidString)", isDirectory: true),
            store: paths.store, config: support.appendingPathComponent("config.json")
        )
        let summary: UpgradeMigration.Summary
        do {
            summary = try await UpgradeMigration(paths: upgrade).run { step in print("· \(step.rawValue)") }
        } catch {
            let failure: UpgradeMigration.Failure = error
            if failure.reason == .alreadyMigrated {
                print("已经切换过，不再执行。")
                return false
            }
            print("**没有切换**：停在 \(failure.step.rawValue)（\(failure.reason)）。Markdown 仍是真相；"
                + "主数据库\(failure.restored ? "已恢复成执行之前的样子" : "**没能恢复**，下次启动 Amai 时会再试")。")
            if let backup = failure.backupDirectory { print("备份：\(backup.path)") }
            if case .unmanagedFiles = failure.reason {
                print("记忆目录里有不归迁移管的文件（见下）。把它们移出记忆目录之后重试。")
            }
            print(failure.diagnostics)
            return false
        }
        print("备份：\(summary.backupDirectory.path)（主数据库的快照、配置、源文件哈希清单、影子数据的 JSON 导出与移除的影子活动）")
        print("记忆目录归档：\(summary.memoryArchive.path)")
        print("导入：记忆 \(summary.memories)，变更记录 \(summary.history)，笔记 \(summary.notes)，活动 \(summary.activities)；"
            + "往返校验允许的差异 \(summary.allowedDifferences)")
        print("影子数据：与旧记忆重复而撤下 \(summary.retiredShadowMemories)（status = retired，可恢复）；"
            + "旧时间线已覆盖而归档后移除的活动 \(summary.removedShadowActivities)（可用 memory-switch restore-shadow 原样恢复）")
        print("数据库成为记忆的真相。")
        if summary.exportPending {
            print("导出 Markdown **没有完成**：下次启动 Amai 时补上。")
        } else {
            print("导出 Markdown：冲突 \(summary.exportConflicts)（与导入时逐字节相同的文件直接替换；导入之后被改过的不覆盖）")
        }
        if let detail = UpgradeMigration.lastRun(paths: upgrade)?.diagnostics { print(detail) }
        return true
    }

    // MARK: - rollback

    /// 回滚。先强制做最后一次导出：切换后新产生的记忆写进 Markdown（旧整理恢复后读的就是它），
    /// 并把整个数据库导出成 JSON；导出失败、或有内容没能写进记忆目录（冲突、没能加上系统区块）时**不回滚**，
    /// 除非带 `--accept-conflicts`（那些内容另存在 `.conflicts/` 与 JSON 里）。
    static func rollback(store: URL, memory: URL, restoreArchive: URL?, acceptConflicts: Bool) async throws {
        let database = try AmaiDatabase(directory: store)
        guard try database.memoryTruthSwitchedAt() != nil else {
            print("没有切换的标记，Markdown 本来就是真相。")
            return
        }
        let support = store.deletingLastPathComponent()
        let archiveRoot = support.appendingPathComponent("rollback-archive-\(stamp())", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
        let json = try await MemoryJSONExporter(database: database).write(to: archiveRoot)
        print("1. 数据库的记忆与活动导出为 JSON：\(archiveRoot.path)（\(json.memories) 条记忆、\(json.activities) 条活动）")
        let export = try await MemoryExporter(
            database: database, root: memory, language: .default, ledger: MemoryMigrationLedger(database: database)
        ).run()
        print("2. 最后一次导出 Markdown：写入 \(export.written.count) 个文件，没变 \(export.unchanged.count)，冲突 \(export.conflicts.count)，没能加上系统区块 \(export.suppressedBlocks.count)")
        let unsaved = export.conflicts.filter { $0.pending == nil }
        if !export.conflicts.isEmpty || !export.suppressedBlocks.isEmpty {
            for conflict in export.conflicts { print("   冲突：\(conflict.path)（数据库的版本在 \(conflict.pending?.path ?? "没能另存")）") }
            for path in export.suppressedBlocks { print("   只写了手写内容：\(path)") }
            guard acceptConflicts, unsaved.isEmpty else {
                print("**没有回滚**：上面的文件里有数据库的内容没能写进记忆目录。处理之后重试，或确认后加 --accept-conflicts。")
                return
            }
        }
        try await database.clearMemoryTruthDatabase()
        print("3. 已清除标记：Markdown 重新成为真相，下次启动 Amai 时旧整理恢复。")
        guard let restoreArchive else { return }
        let fm = FileManager.default
        let kept = memory.deletingLastPathComponent().appendingPathComponent(memory.lastPathComponent + ".after-switch-" + stamp())
        try fm.moveItem(at: memory, to: kept)
        let report = try MemoryMigrationArchive.restore(archive: restoreArchive, to: memory)
        print("4. 记忆目录已恢复为切换前的归档（\(report.files) 个文件，哈希核对通过）；切换后的目录（含最后一次导出）保留在 \(kept.path)。")
    }

    // MARK: -

    /// 目录里全部文件（不含 `.archive/`）的相对路径与 SHA-256，用来比较前后是否一致。不打印任何内容。
    static func directoryDigest(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        let base = root.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [:] }
        for case let url as URL in enumerator {
            let path = String(url.standardizedFileURL.path.dropFirst(base.count + 1))
            if path.hasPrefix(MemoryDirectory.archiveDirectory) { enumerator.skipDescendants(); continue }
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            result[path] = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }
        return result
    }
}
