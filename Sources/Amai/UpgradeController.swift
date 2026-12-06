// 只按需导入：AmaiCore 的 `Observation` 类型会与 @Observable 宏依赖的 Observation 模块同名冲突。
import enum AmaiCore.MemoryLanguage
import AmaiUpgrade
import Foundation
import Observation

/// 旧版（v0.2.1 及更早）数据的应用内迁移：升级窗口的状态。迁移本身在 `AmaiUpgrade`。
///
/// 只在启动时判定为 `.needsMigration` 时创建。此时应用没有打开主数据库，也没有启动采集与任何后台流程；
/// 迁移成功、用户走完后面的几步之后重新启动，才进入正常运行。
@MainActor
@Observable
final class UpgradeController {
    let paths: UpgradePaths
    let configURL: URL
    let legacy: LegacyData
    let language: MemoryLanguage

    init(paths: UpgradePaths, configURL: URL, legacy: LegacyData, language: MemoryLanguage) {
        self.paths = paths
        self.configURL = configURL
        self.legacy = legacy
        self.language = language
    }

    /// 正常启动时、第一次 Markdown 导出之前调用：迁移在提交之后、第一次导出完成之前被中断的话，在这里补做。
    nonisolated static func finishInterruptedUpgrade(paths: UpgradePaths, language: MemoryLanguage) async {
        // 迁移流程接入后在这里调用 `UpgradeMigration.recoverInterrupted`。
    }
}
