import AmaiUpgrade
import AppKit
import Foundation

/// 发布前在隔离环境里验证安装与升级时用（`scripts/verify-instance.sh`，docs/release.md）。
///
/// **只在变体包里生效**（包标识符形如 `com.amai.app.verify`）：正式的包忽略这些参数。变体包有自己的偏好设置、
/// TCC 授权与钥匙串前缀，数据目录在替身主目录里，所以这里做的事碰不到正式安装的任何数据。
///
/// - `--verify-report <目录>`：启动几秒后把这次启动的状态写成 `report.txt`（只有状态与数量，没有任何内容），
///   并截下本应用自己打开的窗口，然后退出。
/// - 加 `--verify-migrate`：处在"需要迁移"状态时，像用户点了「备份并迁移」一样执行迁移，把结果写进报告。
/// - 加 `--verify-finish-later`：迁移成功后像用户选了「稍后设置」一样走完升级窗口（不重新启动，直接退出）。
/// - `--verify-allow-heavy-work`：不看电源档位，允许记忆生成运行。电源档位由采集器在开始记录时才开始监测，
///   而隔离实例不能开始记录（会录到真实的屏幕）；用合成的屏幕记录验证记忆模型的各个来源时需要它。
///   带这个参数时「继续记录」不起作用：这个实例里的内容可能被发给正在验证的云端模型，绝不能混进真实的屏幕内容。
/// - `--verify-open-settings <页>`：启动后打开设置窗口的这一页（`SettingsTab` 的原始值，例如 `model`）。
///   隔离实例的菜单栏图标与正式安装的一模一样；需要人在这个实例里操作（例如登录某个来源）时，直接把窗口打开。
@MainActor
enum VerifyRun {
    nonisolated static var isVariantBundle: Bool {
        (Bundle.main.bundleIdentifier ?? "").hasPrefix("com.amai.app.")
    }

    /// 见上面 `--verify-allow-heavy-work` 的说明。正式的包永远是 false。
    nonisolated static var allowsHeavyWork: Bool {
        isVariantBundle && CommandLine.arguments.contains("--verify-allow-heavy-work")
    }

    static func runIfRequested(model: AppModel) {
        let args = CommandLine.arguments
        if isVariantBundle, let i = args.firstIndex(of: "--verify-open-settings"), i + 1 < args.count,
           let tab = SettingsTab(rawValue: args[i + 1]) {
            Task {
                // 打开设置的请求由菜单栏图标的视图监听：等它出现。
                try? await Task.sleep(for: .seconds(2))
                model.requestSettings(tab: tab)
            }
        }
        guard isVariantBundle, let i = args.firstIndex(of: "--verify-report"), i + 1 < args.count else { return }
        let output = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        Task { await run(model: model, output: output, migrate: args.contains("--verify-migrate"), finishLater: args.contains("--verify-finish-later")) }
    }

    private static func run(model: AppModel, output: URL, migrate: Bool, finishLater: Bool) async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var lines: [String] = []
        func write() { try? lines.joined(separator: "\n").write(to: output.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8) }

        try? await Task.sleep(for: .seconds(4))
        lines.append("bundle=\(Bundle.main.bundleIdentifier ?? "-") version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-")")
        lines.append("installation=\(describe(model.installation))")
        lines.append("startupError=\(model.startupError == nil ? "none" : "present")")
        lines.append("showsOnboarding=\(model.showsOnboarding) upgradeWindow=\(model.upgrade != nil) mainWindowReady=\(model.mainWindow != nil)")
        lines.append("capture=\(model.status.map { String(describing: $0.state) } ?? "not started") screenRecordingGranted=\(model.status?.screenRecordingGranted ?? false)")
        if let generation = model.memoryGenerationState {
            lines.append("generation enabled=\(generation.enabled) engine=\(generation.engine)")
        } else {
            lines.append("generation=not running (enabled in config: \(model.memoryGenerationConfiguration.enabled))")
        }
        lines.append("memoryModel=\(model.consolidationModel.mode.rawValue)")
        lines.append("issues=\(model.issues.map(\.id).joined(separator: ","))")
        if let database = model.observationStore, let statistics = try? await database.derivedStatistics() {
            lines.append("database memories=\(statistics.memories) activities=\(statistics.activities) notes=\(statistics.notes) marker=\((try? database.memoryTruthSwitchedAt()) != nil)")
        }
        lines.append("windows=\(shoot(into: output, prefix: "launch").joined(separator: ","))")
        write()

        if migrate, let upgrade = model.upgrade {
            upgrade.step = .migration
            upgrade.migrate { _ = await model.applyMemoryGeneration(enabled: false) }
            var waited = 0
            while upgrade.isMigrating || upgrade.phase == .idle, waited < 600 {
                try? await Task.sleep(for: .milliseconds(500))
                waited += 1
            }
            switch upgrade.phase {
            case .succeeded(let summary):
                lines.append("migration=succeeded memories=\(summary.memories) history=\(summary.history) activities=\(summary.activities) notes=\(summary.notes) exportConflicts=\(summary.exportConflicts) exportPending=\(summary.exportPending) unmanaged=\(summary.unmanagedFiles)")
                lines.append("generationEnabledAfterMigration=\(model.memoryGenerationConfiguration.enabled)")
            case .failed(let failure):
                lines.append("migration=failed restored=\(failure.restored) unmanagedFiles=\(failure.unmanagedFiles.count)")
                lines.append("diagnostics:\n\(failure.diagnostics)")
            default:
                lines.append("migration=timed out")
            }
            try? await Task.sleep(for: .milliseconds(800))
            lines.append("windows=\(shoot(into: output, prefix: "migrated").joined(separator: ","))")
            if finishLater, upgrade.migrated {
                _ = await model.applyMemoryGeneration(enabled: false)
                upgrade.showForPreview(step: .done, phase: upgrade.phase, memoryModel: .later)
                try? await Task.sleep(for: .milliseconds(800))
                lines.append("windows=\(shoot(into: output, prefix: "done").joined(separator: ","))")
            }
            write()
        }
        model.quit()
    }

    private static func describe(_ state: InstallationState) -> String {
        switch state {
        case .fresh: "fresh"
        case .needsMigration(let legacy): "needsMigration(memoryFiles=\(legacy.memoryFiles),extractedDays=\(legacy.extractedDays))"
        case .current: "current"
        case .databaseUnusable: "databaseUnusable"
        }
    }

    /// 截下本应用自己的可见窗口（引导、升级、主窗口）。返回截到的窗口标识。
    private static func shoot(into output: URL, prefix: String) -> [String] {
        var names: [String] = []
        for window in NSApp.windows where window.isVisible {
            guard let id = window.identifier?.rawValue,
                  let name = ["onboarding", "upgrade", "main"].first(where: { id.contains($0) })
            else { continue }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l\(window.windowNumber)", output.appendingPathComponent("\(prefix)-\(name).png").path]
            try? p.run()
            p.waitUntilExit()
            names.append(p.terminationStatus == 0 ? name : "\(name)(截图失败)")
        }
        return names
    }
}
