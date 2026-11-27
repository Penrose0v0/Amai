import AmaiCore
import AmaiMemoryMigration
import AmaiStore
import Foundation

/// `amai-store memory-migrate-dry-run`：在一个新的、空的目录里演练记忆迁移（refactor-plan §9.1 阶段 C）。
///
/// - 只**读**记忆目录与 `extracted/`，不写、不归档、不改动它们；主数据库建在 `--out` 指定的新目录里（必须不存在或为空）。
/// - 依次：导入 → 再导入一次（核对幂等：第二次应当全部"未变"）→ 往返校验（导出在内存里渲染，与原文件逐条比对）。
/// - 输出只有数量、种类、文件与行号，**不打印任何记忆内容**。差异的原文与导出内容只在用户本人的界面里看。
/// - 演练用的数据库里有导入的记忆（真实数据），用完由用户删除 `--out` 目录。
enum MemoryMigrateCommand {
    static func run(memory: URL, extracted: URL?, out: URL, exportTo: URL? = nil) async throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: out.path) {
            let contents = try manager.contentsOfDirectory(atPath: out.path)
            guard contents.isEmpty else { fail("--out 必须是不存在或空的目录：\(out.path)") }
        }
        guard manager.fileExists(atPath: memory.path) else { fail("没有找到记忆目录：\(memory.path)") }
        let database = try AmaiDatabase(directory: out.appendingPathComponent("store", isDirectory: true))
        let ledger = MemoryMigrationLedger(database: database)
        let importer = MemoryImporter(root: memory, extracted: extracted, database: database, ledger: ledger)

        let first = try await importer.run()
        print("第一次导入（\(String(format: "%.1f", first.duration)) 秒）：文件 \(first.filesImported)，未变 \(first.filesUnchanged)")
        printTally("  有效记忆", first.memories)
        printTally("  变更记录", first.history)
        printTally("  笔记", first.notes)
        printTally("  活动", first.activities)
        printIssues("  没有导入的内容", first.notImported)
        printIssues("  按原文存为笔记（内容没有丢）", first.preservedAsNotes)

        let second = try await importer.run()
        let changed = [second.memories, second.history, second.notes, second.activities]
            .reduce(0) { $0 + $1.created + $1.updated + $1.removed }
        print("第二次导入（幂等核对）：新写入 / 更新 / 删除合计 \(changed)\(changed == 0 ? "（幂等）" : "（**不幂等**）")")

        let report = try await MemoryMigrationVerifier(root: memory, database: database, ledger: ledger).run()
        print("往返校验：文件 \(report.filesCompared)，条目 \(report.itemsCompared)，时间线 \(report.timelineEntriesCompared)，用户内容片段 \(report.userFragmentsCompared)")
        printDifferences("  阻止切换的差异", report.differences)
        printDifferences("  允许的差异", report.allowed)
        if !report.unmanagedFiles.isEmpty { print("  不归迁移管的文件：\(report.unmanagedFiles.count)（\(report.unmanagedFiles.prefix(10).joined(separator: "、"))）") }
        if !report.suppressedBlocks.isEmpty { print("  导出时没能加上系统区块的文件：\(report.suppressedBlocks.joined(separator: "、"))") }
        print(report.canSwitch && changed == 0 ? "结论：可以切换（阻止切换的差异为 0，导入幂等）。" : "结论：**不能切换**，先处理上面的差异。")
        if let exportTo {
            // 只写到用户指定的本地目录，便于用户自己比对；不打印内容。
            let export = try await MemoryExporter(database: database, root: exportTo, language: .default, ledger: ledger).run()
            print("导出到 \(exportTo.path)：写入 \(export.written.count) 个文件，冲突 \(export.conflicts.count)")
        }
        print("演练用的数据库在 \(out.path)（含导入的记忆，用完请删除）。")
    }

    static func printTally(_ name: String, _ t: ImportReport.Tally) {
        print("\(name)：共 \(t.total)（新写入 \(t.created)、更新 \(t.updated)、未变 \(t.unchanged)、删除 \(t.removed)）")
    }

    static func printIssues(_ name: String, _ issues: [MigrationIssue]) {
        guard !issues.isEmpty else { print("\(name)：无"); return }
        let grouped = Dictionary(grouping: issues, by: \.kind.rawValue)
        print("\(name)：\(issues.count)")
        for (kind, items) in grouped.sorted(by: { $0.key < $1.key }) {
            let places = items.prefix(8).map { issue in issue.line.map { "\(issue.file):\($0)" } ?? issue.file }.joined(separator: "、")
            print("    \(kind) × \(items.count)：\(places)\(items.count > 8 ? " …" : "")")
        }
    }

    static func printDifferences(_ name: String, _ differences: [MigrationDifference]) {
        guard !differences.isEmpty else { print("\(name)：无"); return }
        let grouped = Dictionary(grouping: differences, by: \.kind.rawValue)
        print("\(name)：\(differences.reduce(0) { $0 + $1.count })")
        for (kind, items) in grouped.sorted(by: { $0.key < $1.key }) {
            let places = items.prefix(8).map { d in d.line.map { "\(d.file):\($0)" } ?? d.file }.joined(separator: "、")
            print("    \(kind) × \(items.reduce(0) { $0 + $1.count })：\(places)\(items.count > 8 ? " …" : "")")
        }
    }
}
