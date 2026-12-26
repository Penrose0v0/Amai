import AmaiCore
import AmaiMemoryUI
import AmaiPerception
import AmaiUpgrade
import AppKit
import SwiftUI

/// 设置窗口的标签页。菜单中的"查看运行状态…"会直接打开运行状态页。
enum SettingsTab: String, CaseIterable {
    case general, perception, model, assistant, privacy, devices, status, advanced
    static let storageKey = "settings.tab"
}

/// 原生"设置"窗口（⌘,）：通用、感知、模型、助手、隐私、设备、运行状态、高级。
/// 每页使用 grouped Form：Section 有标题，设置行统一为左侧名称、右侧值或操作。
struct SettingsView: View {
    let model: AppModel
    @AppStorage(SettingsTab.storageKey) private var tab = SettingsTab.general.rawValue

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettingsView(model: model)
                .tabItem { Label("通用", systemImage: "gearshape") }
                .tag(SettingsTab.general.rawValue)
            PerceptionSettingsView(model: model)
                .tabItem { Label("感知", systemImage: "eye") }
                .tag(SettingsTab.perception.rawValue)
            ModelSettingsTab(model: model)
                .remoteHubNotice(model.remoteHub)
                .tabItem { Label("模型", systemImage: "cpu") }
                .tag(SettingsTab.model.rawValue)
            AssistantSettingsView(model: model)
                .remoteHubNotice(model.remoteHub)
                .tabItem { Label("助手", systemImage: "sparkles") }
                .tag(SettingsTab.assistant.rawValue)
            PrivacySettingsView(model: model.privacySettings)
                .remoteHubNotice(model.remoteHub)
                .tabItem { Label("隐私", systemImage: "hand.raised") }
                .tag(SettingsTab.privacy.rawValue)
            DevicesSettingsView(model: model.devices, retryConnection: { model.retryConnection() })
                .tabItem { Label("设备", systemImage: "macbook.and.iphone") }
                .tag(SettingsTab.devices.rawValue)
            RuntimeStatusView(model: model)
                .tabItem { Label("运行状态", systemImage: "gauge.with.dots.needle.33percent") }
                .tag(SettingsTab.status.rawValue)
            AdvancedSettingsView(model: model)
                .tabItem { Label("高级", systemImage: "wrench.and.screwdriver") }
                .tag(SettingsTab.advanced.rawValue)
        }
        .frame(width: 620, height: 560)
        .onAppear {
            // 旧版本保存过已不存在的标签（例如 localModel），回到通用。
            if SettingsTab(rawValue: tab) == nil { tab = SettingsTab.general.rawValue }
        }
    }
}

// MARK: - 通用

private struct GeneralSettingsView: View {
    let model: AppModel
    @State private var languageMessage: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("状态") {
                    HStack(spacing: 10) {
                        Text(recordingState).foregroundStyle(.secondary)
                        recordingButton
                    }
                }
            } header: {
                Text("记录")
            } footer: {
                Text("暂停期间不记录屏幕；已经记录的内容照常整理成记忆。")
            }

            // 预览版与正式版是同一个包标识符：在预览里登记会改到正式安装的登录项。
            OpenAtLoginSection(model: model.openAtLogin, isDisabled: model.isMemoryPreview)

            Section {
                Picker("界面语言", selection: Binding(
                    get: { model.interfaceLanguage },
                    set: { model.interfaceLanguage = $0 }
                )) {
                    ForEach(AppModel.InterfaceLanguage.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
                }
                // 预览版与正式版共用偏好域，预览中不改界面语言。
                .disabled(model.isMemoryPreview)
                Picker("记忆语言", selection: Binding(
                    get: { model.memoryLanguage },
                    set: { languageMessage = model.setMemoryLanguage($0) }
                )) {
                    ForEach(MemoryLanguage.allCases, id: \.self) { Text(verbatim: $0.nativeName).tag($0) }
                }
                if let languageMessage {
                    Text(languageMessage).foregroundStyle(.secondary)
                }
            } header: {
                Text("语言")
            } footer: {
                Text("记忆语言用于之后新写入或修改的活动记录与记忆，已保存的内容保持原样。")
            }

            if let hub = model.remoteHub {
                Section {
                    LabeledContent("位置", value: String(localized: "在「\(hub.name)」上"))
                } header: {
                    Text("Markdown 导出")
                } footer: {
                    Text("记忆保存在「\(hub.name)」的数据库里，在主窗口查看、修改与删除。定时的 Markdown 导出也在那台 Mac 上。")
                }
            } else {
                Section {
                    LabeledContent("位置") {
                        HStack(spacing: 10) {
                            Text(model.memoryRoot.path(percentEncoded: false))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(model.memoryRoot.path(percentEncoded: false))
                            Button("在访达中显示") { model.openMemoryFolder() }
                        }
                    }
                    LabeledContent("上次导出", value: model.lastMemoryUpdate?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "尚无"))
                } header: {
                    Text("Markdown 导出")
                } footer: {
                    Text("记忆保存在这台 Mac 的数据库里，在主窗口查看、修改与删除。这个文件夹是它的 Markdown 导出，每 10 分钟更新一次；直接改这里的文件不会改变记忆。")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var recordingState: String {
        switch model.status?.state {
        case .running: String(localized: "正在记录")
        case .paused, .stopped: String(localized: "已暂停")
        case .permissionMissing: String(localized: "缺少屏幕录制权限")
        case .error: String(localized: "截图出错，正在重试")
        case nil: String(localized: "正在启动")
        }
    }

    @ViewBuilder
    private var recordingButton: some View {
        switch model.status?.state {
        case .paused: Button("继续") { model.resume() }
        case .stopped: Button("继续") { model.start() }.disabled(model.needsLegacyMigration)
        case nil: Button("暂停") {}.disabled(true)
        default: Button("暂停") { model.pause() }
        }
    }
}

// MARK: - 感知

/// 屏幕采集、权限与排除规则。采集参数与排除名单目前在配置文件中修改，这里只读展示，避免放置没有作用的控件。
private struct PerceptionSettingsView: View {
    let model: AppModel

    private var config: PerceptionConfiguration { model.perceptionConfiguration }

    var body: some View {
        Form {
            Section("屏幕采集") {
                LabeledContent("采集间隔", value: String(localized: "每 \(Int(config.screen.interval)) 秒"))
                    .help("电池供电或低电量时会自动拉长间隔。")
                LabeledContent("显示器", value: model.status.map { $0.screen.displays > 0 ? String(localized: "全部 \($0.screen.displays) 块") : String(localized: "全部") } ?? String(localized: "全部"))
                LabeledContent("原始缓冲", value: String(localized: "最多 \(Int(config.spool.maxAge / 3600)) 小时 · \(ByteCountFormatter.string(fromByteCount: config.spool.maxBytes, countStyle: .file))"))
                    .help("未脱敏的原始画面只在这个临时缓冲里短暂保留，用来在省电或忙碌时事后补做文字识别；超过时间或容量上限自动删除。屏幕记录、活动记录与记忆不受影响，它们的保留期限在「隐私」里设置。")
            }

            Section("权限") {
                LabeledContent("屏幕录制") {
                    HStack(spacing: 10) {
                        Text(granted ? "已授权" : "未授权").foregroundStyle(granted ? Color.secondary : Color.orange)
                        if !granted {
                            Button("申请权限") { model.requestScreenRecording() }
                        }
                        Button("系统设置…") { model.openSystemSettings() }
                    }
                }
                LabeledContent("辅助功能") {
                    HStack(spacing: 10) {
                        Text(accessibilityGranted ? "已授权" : "未授权（可选）").foregroundStyle(.secondary)
                        if !accessibilityGranted {
                            Button("申请权限") { model.requestAccessibility() }
                        }
                        Button("系统设置…") { model.openAccessibilitySettings() }
                    }
                }
                .help("有了它，Amai 可以直接读取窗口里的文字，记录更完整；助手也用它读取你选中的文字。没有它，只靠识别屏幕画面上的文字。")
            }

            Section {
                LabeledContent("密码输入", value: String(localized: "自动跳过"))
                    .help("检测到安全输入（例如密码框）时不记录。")
                ForEach(excludedApps, id: \.self) { name in
                    LabeledContent(name, value: String(localized: "不记录"))
                }
            } header: {
                Text("不记录的内容")
            } footer: {
                HStack {
                    Text("排除的应用在配置文件中编辑，重新启动后生效。")
                    Spacer()
                    Button("显示配置文件") { model.revealConfig() }
                        .buttonStyle(.link)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var granted: Bool { model.status?.screenRecordingGranted ?? false }
    /// 每次重绘时现查（`model.status` 每两秒刷新一次，足够跟上用户在系统设置里的改动）。
    private var accessibilityGranted: Bool {
        _ = model.status
        return AXIsProcessTrusted()
    }

    /// 排除名单中的应用：能找到的显示应用名，否则显示 bundle id。
    private var excludedApps: [String] {
        let byId = config.exclusions.bundleIds.map { id in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
        }
        return (byId + config.exclusions.appNames).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

// MARK: - 模型

/// 记忆生成的开关与状态、记忆模型（API Key 与外部模型服务、ChatGPT 订阅、Claude Code）。
private struct ModelSettingsTab: View {
    let model: AppModel

    var body: some View {
        Form {
            MemoryGenerationSection(model: model)
            MemoryModelSections(model: model)
        }
        .formStyle(.grouped)
    }
}

// MARK: - 高级

/// 文件、升级前留下的数据与诊断。
private struct AdvancedSettingsView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var remnants: [UpgradeRemnants.Item] = []
    @State private var confirmRemoval = false
    @State private var removing = false
    @State private var removalMessage: String?

    var body: some View {
        Form {
            Section("文件") {
                if model.remoteHub == nil {
                    LabeledContent("Markdown 导出") { Button("在访达中显示") { model.openMemoryFolder() } }
                }
                LabeledContent("数据文件夹") { Button("在访达中显示") { model.revealDataFolder() } }
                    .help(model.remoteHub == nil
                          ? "主数据库、屏幕记录的图像、原始缓冲与升级前的备份都在这里。"
                          : "原始缓冲、还没上传的记录，以及这台 Mac 以前自己的数据都在这里。")
                LabeledContent("配置文件") { Button("在访达中显示") { model.revealConfig() } }
            }

            // 只在确实留有旧数据时出现（全新安装没有这一段）。
            if !remnants.isEmpty || removalMessage != nil {
                Section {
                    LabeledContent("旧版数据与备份") {
                        HStack(spacing: 10) {
                            Text(remnants.isEmpty
                                 ? String(localized: "没有")
                                 : ByteCountFormatter.string(fromByteCount: remnants.reduce(0) { $0 + $1.bytes }, countStyle: .file))
                                .foregroundStyle(.secondary)
                            if !remnants.isEmpty {
                                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(remnants.map(\.url)) }
                                Button("删除…", role: .destructive) { confirmRemoval = true }.disabled(removing)
                            }
                        }
                    }
                    if let removalMessage {
                        Text(removalMessage).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("升级前的数据")
                } footer: {
                    Text("从旧版本升级时保留下来的记忆、活动记录与备份的副本。在主窗口里删除记录不会改动这些副本。确认新版本使用正常之后可以在这里删除；删除后无法再用它们回到旧版本的数据。")
                }
            }

            Section("诊断") {
                LabeledContent("重新启动 Amai") { Button("重新启动") { model.relaunch() } }
                    .help("修改配置文件后使用。")
                LabeledContent("首次使用引导") {
                    Button("重新显示") {
                        model.reopenOnboarding()
                        openWindow(id: "onboarding")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { remnants = await model.upgradeRemnants() }
        .confirmationDialog("删除升级前的旧版数据与备份？", isPresented: $confirmRemoval) {
            Button("删除", role: .destructive) {
                removing = true
                Task {
                    let failed = await model.removeUpgradeRemnants(remnants)
                    remnants = await model.upgradeRemnants()
                    removalMessage = failed.isEmpty
                        ? String(localized: "已删除。")
                        : String(localized: "有 \(failed.count) 项没能删除，可以在访达中手动处理。")
                    removing = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("现在的记忆、活动记录与屏幕记录不受影响。这一步无法撤销。")
        }
    }
}
