// 只按需导入：AmaiCore 的 `Observation` 类型会与 @Observable 宏依赖的 Observation 模块同名冲突。
import enum AmaiCore.AmaiLog
import enum AmaiCore.MemoryLanguage
import AmaiUpgrade
import AppKit
import Foundation
import Observation

/// 旧版（v0.2.1 及更早）数据的应用内迁移：升级窗口的状态。迁移本身在 `AmaiUpgrade`（`UpgradeMigration`）。
///
/// 只在启动时判定为 `.needsMigration` 时创建。此时应用没有打开主数据库，也没有启动采集与任何后台流程；
/// 迁移成功、用户走完后面的几步之后重新启动，才进入正常运行。
///
/// 步骤：这次升级改了什么 → 备份并迁移 → 权限 → 记忆模型 → 重新启动。
/// 迁移失败时数据恢复到升级前的状态，用户可以重试、复制诊断信息（不含任何记忆内容）、查看备份，或退回旧版本。
@MainActor
@Observable
final class UpgradeController {
    enum Step: Int, CaseIterable {
        case changes, migration, permission, memoryModel, done
    }

    enum Phase: Equatable {
        case idle
        /// 正在恢复上一次被中断的迁移（上次在迁移途中退出或崩溃）。
        case recovering
        case running(UpgradeMigration.Step)
        case succeeded(UpgradeMigration.Summary)
        case failed(Failure)
    }

    /// 给用户看的失败说明。`diagnostics` 只有步骤、数量、错误类型与文件名，不含记忆内容。
    struct Failure: Equatable {
        var message: String
        /// 数据是否已经恢复到升级前的状态。
        var restored: Bool
        var diagnostics: String
        var backupDirectory: URL?
        /// 记忆文件夹里不归迁移管的文件（相对路径）。不为空时，这次失败只是在等用户确认：
        /// 这些文件不会被迁入，也不会被改动或删除。
        var unmanagedFiles: [String] = []
        /// 校验没通过时出问题的位置（"文件:行号"，没有内容）：用户可以自己打开文件检查、改好后重试。
        var locations: [String] = []
    }

    let paths: UpgradePaths
    let legacy: LegacyData
    let language: MemoryLanguage

    var step: Step = .changes
    private(set) var phase: Phase = .idle
    /// 记忆模型这一步用户做了什么（与引导里的同一步含义相同）。
    var memoryModel: OnboardingState.ModelDecision = .undecided

    private let log = AmaiLog.logger("upgrade")

    init(paths: UpgradePaths, legacy: LegacyData, language: MemoryLanguage) {
        self.paths = paths
        self.legacy = legacy
        self.language = language
    }

    var isMigrating: Bool {
        switch phase {
        case .running, .recovering: true
        default: false
        }
    }

    var migrated: Bool {
        if case .succeeded = phase { return true }
        return false
    }

    var canAdvance: Bool {
        switch step {
        case .changes: true
        case .migration: migrated
        case .permission: true
        case .memoryModel: memoryModel != .undecided
        case .done: false
        }
    }

    /// 迁移成功之后不能再回到前两步（那时主数据库已经是记忆的真相，没有可以重做的事）。
    var canGoBack: Bool {
        guard !isMigrating else { return false }
        switch step {
        case .changes: return false
        case .migration: return !migrated
        case .permission: return false
        case .memoryModel, .done: return true
        }
    }

    func next() {
        if let next = Step(rawValue: step.rawValue + 1) { step = next }
    }

    func back() {
        if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
    }

    /// 备份并迁移。成功后调用 `onSuccess`（App 在这里把记忆生成先关掉，等用户在后面的步骤里确认模型）。
    /// `allowingUnmanagedFiles`：用户已经确认记忆文件夹里那些不归迁移管的文件可以原样留下。
    func migrate(allowingUnmanagedFiles: Bool = false, onSuccess: @escaping @MainActor () async -> Void) {
        guard !isMigrating, !migrated else { return }
        phase = .recovering
        let paths = paths
        let language = language
        Task {
            // 上一次在迁移途中退出或崩溃：先把现场恢复干净（或把已经提交的迁移收尾），再开始。
            let recovery = await UpgradeMigration.recoverInterrupted(paths: paths, language: language)
            if case .failed(let diagnostics) = recovery {
                log.error("could not recover the interrupted upgrade")
                phase = .failed(Failure(
                    message: String(localized: "上一次升级中断后留下的现场没能恢复。备份都还在，请不要删除数据文件夹里的任何内容。"),
                    restored: false, diagnostics: diagnostics, backupDirectory: nil
                ))
                return
            }
            if case .completedExport(let summary) = recovery {
                // 上一次其实已经迁移成功，只差最后的导出：现在已经补上。
                phase = .succeeded(summary)
                await onSuccess()
                return
            }
            phase = .running(.preflight)
            do {
                let migration = UpgradeMigration(
                    paths: paths, options: .init(language: language, allowsUnmanagedFiles: allowingUnmanagedFiles)
                )
                let summary = try await migration.run { [weak self] step in
                    Task { @MainActor in
                        guard let self, case .running = self.phase else { return }
                        self.phase = .running(step)
                    }
                }
                log.notice("upgrade migration finished: \(summary.memories) memories, \(summary.activities) activities, \(summary.notes) notes")
                phase = .succeeded(summary)
                await onSuccess()
            } catch let failure as UpgradeMigration.Failure {
                log.error("upgrade migration failed at \(failure.step.rawValue, privacy: .public), restored: \(failure.restored)")
                var unmanaged: [String] = []
                if case .unmanagedFiles(let files) = failure.reason { unmanaged = files }
                var locations: [String] = []
                if case .verificationBlocked = failure.reason { locations = Self.blockedLocations(in: failure.diagnostics) }
                phase = .failed(Failure(
                    message: Self.describe(failure), restored: failure.restored,
                    diagnostics: failure.diagnostics, backupDirectory: failure.backupDirectory,
                    unmanagedFiles: unmanaged, locations: locations
                ))
            } catch {
                log.error("upgrade migration failed: \(String(describing: type(of: error)), privacy: .public)")
                phase = .failed(Failure(
                    message: String(localized: "迁移没有完成。"), restored: false,
                    diagnostics: String(describing: type(of: error)), backupDirectory: nil
                ))
            }
        }
    }

    /// 诊断信息里"哪个文件的哪一行没能迁入"的那几行（`blocked:` / `notImported:` 后面是"种类 文件:行号"）。
    static func blockedLocations(in diagnostics: String) -> [String] {
        var seen = Set<String>()
        return diagnostics.split(separator: "\n").compactMap { line -> String? in
            guard line.hasPrefix("blocked: ") || line.hasPrefix("notImported: "),
                  let location = line.split(separator: " ").last.map(String.init), seen.insert(location).inserted
            else { return nil }
            return location
        }
    }

    /// 给普通用户看的原因。细节在诊断信息里。
    private static func describe(_ failure: UpgradeMigration.Failure) -> String {
        switch failure.reason {
        case .insufficientDiskSpace(let needed, let available):
            let format: (Int64) -> String = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return String(localized: "磁盘空间不够：迁移需要约 \(format(needed))，现在只有 \(format(available)) 可用。腾出空间后重试。")
        case .sourceUnreadable:
            return String(localized: "记忆文件夹读不了。请检查它是否还在原来的位置、Amai 是否有权限读取，然后重试。")
        case .verificationBlocked(let count):
            return String(localized: "有 \(count) 处记忆内容没能原样迁入新的存储，为了不丢内容，迁移停了下来。可以打开下面的文件检查（例如文件不是 UTF-8 编码、被别的程序改坏了），改好后重试；不确定怎么改时，请把诊断信息发给开发者。")
        case .importMismatch, .integrityCheckFailed:
            return String(localized: "迁入的数据没有通过完整性校验，迁移停了下来。可以重试；仍然失败时请把诊断信息发给开发者。")
        case .sourceChanged:
            return String(localized: "迁移过程中记忆文件夹里的文件被改动了。请关闭正在编辑这些文件的应用，然后重试。")
        case .databaseUnusable:
            return String(localized: "新的数据库没能建立或打开。可以重试；仍然失败时请把诊断信息发给开发者。")
        case .alreadyMigrated:
            return String(localized: "数据已经迁移过了。请重新启动 Amai。")
        case .unmanagedFiles(let files):
            return String(localized: "记忆文件夹里有 \(files.count) 个不是 Amai 写的文件。它们不会被迁入新的存储，也不会被改动或删除，迁移之后原样留在记忆文件夹里。")
        case .interruptedMigrationUnresolved:
            return String(localized: "上一次升级中断后留下的现场没能恢复。备份都还在，请不要删除数据文件夹里的任何内容。")
        case .underlying:
            return String(localized: "迁移过程中出错了。可以重试；仍然失败时请把诊断信息发给开发者。")
        }
    }

    /// 隔离预览的截图流程用：直接摆出某一步、某种迁移结果。不执行任何迁移。
    func showForPreview(step: Step, phase: Phase, memoryModel: OnboardingState.ModelDecision = .undecided) {
        self.step = step
        self.phase = phase
        self.memoryModel = memoryModel
    }

    func copyDiagnostics() {
        guard case .failed(let failure) = phase else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(failure.diagnostics, forType: .string)
    }

    func revealBackup() {
        let url: URL? = switch phase {
        case .succeeded(let summary): summary.backupDirectory
        case .failed(let failure): failure.backupDirectory
        default: nil
        }
        NSWorkspace.shared.activateFileViewerSelecting([url ?? paths.support])
    }

    /// 正常启动时、第一次 Markdown 导出之前调用：迁移在提交之后、第一次导出完成之前被中断的话，在这里补做。
    nonisolated static func finishInterruptedUpgrade(paths: UpgradePaths, language: MemoryLanguage) async {
        let recovery = await UpgradeMigration.recoverInterrupted(paths: paths, language: language)
        switch recovery {
        case .none: break
        case .completedExport: AmaiLog.logger("upgrade").notice("finished the export of an interrupted upgrade")
        case .rolledBack: AmaiLog.logger("upgrade").notice("rolled back an interrupted upgrade")
        case .failed: AmaiLog.logger("upgrade").error("could not finish an interrupted upgrade")
        }
    }
}
