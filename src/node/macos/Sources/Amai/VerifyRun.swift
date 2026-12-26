import AmaiHubClient
import AmaiHubSupervisor
import AppKit
import Foundation

/// 发布前在隔离环境里验证安装与升级时用（`scripts/verify-instance.sh`，docs/release.md）。
///
/// **只在变体包里生效**（包标识符形如 `com.amai.app.verify`）：正式的包忽略这些参数。变体包有自己的偏好设置、
/// TCC 授权与钥匙串前缀，数据目录在替身主目录里，所以这里做的事碰不到正式安装的任何数据。
///
/// - `--verify-report <目录>`：启动几秒后把这次启动的状态写成 `report.txt`（只有状态与数量，没有任何内容），
///   并截下本应用自己打开的窗口，然后退出。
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

    /// 变体包重新启动自己时要带上的 `open` 参数。`open` 不传环境：不带上替身主目录的话，隔离实例重新启动之后就会用真实的主目录，
    /// 也就是正式安装的数据。正式的包永远是空的。
    static var relaunchOptions: String {
        isolation.map { "--env '\($0.replacingOccurrences(of: "'", with: "'\\''"))'" }.joined(separator: " ")
    }

    /// 变体包让别的程序（Amai Agent）启动自己的 `amai-mcp` 时，放在命令前面：同样要带上替身主目录。正式的包永远是空的。
    static var helperPrefix: [String] { isolation.isEmpty ? [] : ["/usr/bin/env"] + isolation }

    private static var isolation: [String] {
        guard isVariantBundle else { return [] }
        return ["CFFIXED_USER_HOME", "AMAI_SUPPORT_DIR"].compactMap { name in
            ProcessInfo.processInfo.environment[name].map { "\(name)=\($0)" }
        }
    }

    /// 登录时由 macOS 打开的隔离实例没有任何环境变量：不处理的话它会用真实的主目录，也就是正式安装的数据。
    /// 验证用的包（`com.amai.app.verify…`）因此把替身主目录另记在自己的偏好 `verifyHome` 里：启动时没有带上它，就让系统带上它
    /// 重新打开一个、自己退出；偏好里也没有时不继续启动。必须在读写任何数据之前调用。
    /// 不能用 `execv` 换掉自己：进程号不变而系统记的进程版本变了，菜单栏服务会拒绝它（没有图标）。
    nonisolated static func useVerificationHome() {
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.amai.app.verify") == true,
              ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil
        else { return }
        guard let home = UserDefaults.standard.string(forKey: "verifyHome"), FileManager.default.fileExists(atPath: home) else {
            FileHandle.standardError.write(Data("verification build without its own home: not starting\n".utf8))
            exit(78)
        }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-n", "--env", "CFFIXED_USER_HOME=\(home)", Bundle.main.bundlePath, "--args"] + CommandLine.arguments.dropFirst()
        try? open.run()
        open.waitUntilExit()
        exit(open.terminationStatus)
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
        Task { await run(model: model, output: output) }
    }

    private static func run(model: AppModel, output: URL) async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var lines: [String] = []
        func write() { try? lines.joined(separator: "\n").write(to: output.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8) }

        try? await Task.sleep(for: .seconds(4))
        lines.append("bundle=\(Bundle.main.bundleIdentifier ?? "-") version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-")")
        lines.append("startupError=\(model.startupError == nil ? "none" : "present")")
        lines.append("hub=\(describe(model.hubProcessPhase)) legacyData=\(model.needsLegacyMigration)")
        if model.remoteHub != nil { lines.append("remoteHub=\(describe(model.devices.connection))") }
        lines.append("showsOnboarding=\(model.showsOnboarding) mainWindowReady=\(model.mainWindow != nil)")
        lines.append("capture=\(model.status.map { String(describing: $0.state) } ?? "not started") screenRecordingGranted=\(model.status?.screenRecordingGranted ?? false)")
        if let generation = model.memoryGenerationState {
            lines.append("generation enabled=\(generation.enabled) engine=\(generation.engine)")
        } else {
            lines.append("generation=unknown (hub not reached)")
        }
        lines.append("memoryModel=\(model.consolidationModel?.mode.rawValue ?? "none")")
        lines.append("issues=\(model.issues.map(\.id).joined(separator: ","))")
        if let statistics = model.observationStatistics {
            lines.append("observations=\(statistics.observations)")
        }
        lines.append("windows=\(shoot(into: output, prefix: "launch").joined(separator: ","))")
        write()
        model.quit()
    }

    static func describe(_ phase: HubConnectionPhase) -> String {
        switch phase {
        case .connecting: "connecting"
        case .connected: "connected"
        case .unreachable: "unreachable"
        case .needsPairing: "needsPairing"
        case .identityChanged: "identityChanged"
        case .incompatible: "incompatible"
        }
    }

    /// Hub 进程的状态，只有种类（失败的细节可能带路径）。
    static func describe(_ phase: HubSupervisor.Phase) -> String {
        switch phase {
        case .idle: "idle"
        case .starting: "starting"
        case .adopting: "adopting"
        case .upgradingDatabase: "upgradingDatabase"
        case .running: "running"
        case .restarting: "restarting"
        case .stopped: "stopped"
        case .failed(.missingExecutable): "failed(missingExecutable)"
        case .failed(.adoption): "failed(adoption)"
        case .failed(.databaseInUse): "failed(databaseInUse)"
        case .failed(.legacyData): "failed(legacyData)"
        case .failed(.incompatible): "failed(incompatible)"
        case .failed(.databaseUpgrade): "failed(databaseUpgrade)"
        case .failed(.diskSpace): "failed(diskSpace)"
        case .failed(.rejected(let status)): "failed(rejected \(status))"
        }
    }

    /// 截下本应用自己的可见窗口（引导、主窗口）。返回截到的窗口标识。
    private static func shoot(into output: URL, prefix: String) -> [String] {
        var names: [String] = []
        for window in NSApp.windows where window.isVisible {
            guard let id = window.identifier?.rawValue,
                  let name = ["onboarding", "main"].first(where: { id.contains($0) })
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
