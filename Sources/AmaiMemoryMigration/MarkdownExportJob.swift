import AmaiCore
import AmaiStore
import Foundation
import os

/// 定期把主数据库导出到记忆目录（Markdown 是导出，ADR-0014）：每 10 分钟一次；没有变化的文件不重写，被外部修改过的文件不覆盖、
/// 记为冲突。导出失败只记日志，数据库里的内容不受影响，下一次再导。原来写在 `AppModel` 里（host-client-architecture P9）；
/// 间隔、日志与错误处理原样搬过来。
public enum MarkdownExportJob {
    public static let interval: Duration = .seconds(600)

    public typealias Sleep = @Sendable (Duration) async -> Void
    public static let taskSleep: Sleep = { try? await Task.sleep(for: $0) }

    /// - Parameters:
    ///   - prepare: 第一轮之前做的事（让中断的升级收尾：迁移在写下标记之后、第一次导出完成之前被中断的话，
    ///     那次导出要按迁移的规则补做，否则普通导出会把它们全记成冲突）。
    ///   - language: 记忆语言，每轮现取：在设置里改了之后，下一次导出就用新的语言。
    public static func start(
        database: AmaiDatabase, root: URL, language: @escaping @Sendable () async -> MemoryLanguage,
        prepare: @escaping @Sendable () async -> Void, sleep: @escaping Sleep = taskSleep
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            await prepare()
            let ledger = MemoryMigrationLedger(database: database)
            while !Task.isCancelled {
                await runOnce(database: database, root: root, language: await language(), ledger: ledger)
                await sleep(interval)
            }
        }
    }

    /// 一轮导出。
    public static func runOnce(database: AmaiDatabase, root: URL, language: MemoryLanguage, ledger: MemoryMigrationLedger) async {
        let log = AmaiLog.logger("memory.export")
        do {
            let report = try await MemoryExporter(database: database, root: root, language: language, ledger: ledger).run()
            if !report.written.isEmpty || !report.conflicts.isEmpty {
                log.info("memory export: wrote \(report.written.count) files, \(report.conflicts.count) conflicts")
            }
        } catch {
            log.error("memory export failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }
}
