import enum AmaiCore.MemoryLanguage
import enum AmaiPerception.ScreenRecordingPermission
import ApplicationServices
import Observation
import SwiftUI

/// 首次启动引导：语言 → 会记录什么、数据去向 → 权限 → 记忆模型 → Amai Agent（可选）→ 开始记录。
///
/// - 引导完成前不采集任何内容；最后一页点"开始记录"才开始。
/// - 在第一页选择界面语言后立即生效，引导与其他窗口一起换成新语言。
/// - 权限页有两项：屏幕录制（必需）与辅助功能（可选，没有它也能记录）。新授予的屏幕录制权限要重启 Amai 才生效，
///   需要时在完成时自动重启。
/// - 记忆模型页的三种来源平等列出，不预选；用户可以选一个并应用，也可以"稍后设置"——那样只保存屏幕记录、不生成记忆。
@MainActor
@Observable
final class OnboardingState {
    enum Step: Int, CaseIterable {
        case welcome, privacy, permission, memoryModel, assistant, done
    }

    /// 记忆模型这一步用户做了什么。不替用户默认：选定并应用，或明确选择稍后设置，才能进入下一步。
    enum ModelDecision {
        case undecided, applied, later
    }

    var step: Step = .welcome
    var screenRecordingGranted = ScreenRecordingPermission.isGranted()
    var accessibilityGranted = AXIsProcessTrusted()
    var memoryModel: ModelDecision = .undecided

    /// 要走的几步。连着另一台 Mac 上的 Hub 时没有记忆模型这一步：它的设置在那台 Mac 上，已经有了。
    @ObservationIgnored var steps = Step.allCases

    var canAdvance: Bool { step != .memoryModel || memoryModel != .undecided }

    func next() { move(1) }

    func back() { move(-1) }

    private func move(_ offset: Int) {
        guard let index = steps.firstIndex(of: step), steps.indices.contains(index + offset) else { return }
        step = steps[index + offset]
    }
}

struct OnboardingView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow

    private var state: OnboardingState { model.onboarding }

    var body: some View {
        VStack(spacing: 0) {
            progress
                .padding(.top, 14)
                .padding(.horizontal, 28)

            Group {
                switch state.step {
                case .welcome: WelcomePage(model: model)
                case .privacy: PrivacyPage(model: model)
                case .permission: PermissionPage(model: model)
                case .memoryModel: MemoryModelPage(model: model)
                case .assistant: AssistantPage(model: model)
                case .done: DonePage(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 32)
            .padding(.top, 20)

            footer
                .padding(.horizontal, 28)
                .padding(.bottom, 20)
        }
        .frame(width: 600, height: 560)
        // 菜单栏应用默认不在前台，引导窗口打开时要主动激活。
        .onAppear { NSApp.activate(ignoringOtherApps: true) }
        .task {
            // 用户常在系统设置里授权后切回来，状态应当自己更新（不触发系统弹窗）。
            while !Task.isCancelled {
                state.screenRecordingGranted = ScreenRecordingPermission.isGranted()
                state.accessibilityGranted = AXIsProcessTrusted()
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(state.steps, id: \.rawValue) { s in
                Capsule()
                    .fill(s.rawValue <= state.step.rawValue ? Color.accentColor : Color.secondary.opacity(0.25))
                    .frame(height: 3)
            }
        }
    }

    private var footer: some View {
        HStack {
            if state.step != .welcome {
                Button("上一步") { state.back() }
            }
            Spacer()
            if state.step == .done {
                Button(model.onboardingNeedsRelaunch ? "开始记录并重新启动" : "开始记录") {
                    model.finishOnboarding()
                    dismissWindow(id: "onboarding")
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                if state.step == .memoryModel, state.memoryModel != .applied {
                    // 不想现在决定：只保存屏幕记录，不生成记忆，之后在设置里选。
                    Button("稍后设置") {
                        Task {
                            _ = await model.applyMemoryGeneration(enabled: false)
                            state.memoryModel = .later
                            state.next()
                        }
                    }
                }
                // 记忆模型页里回车留给「保存并应用」。
                Button("下一步") { state.next() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(state.step == .memoryModel ? nil : .defaultAction)
                    .disabled(!state.canAdvance)
            }
        }
    }
}

// MARK: - Pages

/// 每页统一的标题与说明（引导与升级窗口共用）。
struct PageHeader: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.title2.weight(.semibold))
            Text(subtitle)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 6)
    }
}

private struct WelcomePage: View {
    let model: AppModel
    @State private var memoryLanguageMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PageHeader(
                title: "欢迎使用 Amai",
                subtitle: "Amai 在后台记下你在电脑上做的事，整理成可以随时查看的活动记录和长期记忆。"
            )

            Form {
                Section {
                    Picker("界面语言", selection: Binding(
                        get: { model.interfaceLanguage },
                        set: { model.interfaceLanguage = $0 }
                    )) {
                        ForEach(AppModel.InterfaceLanguage.allCases, id: \.self) { language in
                            if language == .system {
                                Text("跟随系统").tag(language)
                            } else {
                                Text(verbatim: language.title).tag(language)
                            }
                        }
                    }
                    // 预览版与正式版共用偏好域，预览中不改界面语言。
                    .disabled(model.isMemoryPreview)
                    if model.remoteHub == nil {
                        Picker("记忆语言", selection: Binding(
                            get: { model.memoryLanguage },
                            set: { memoryLanguageMessage = model.setMemoryLanguage($0) }
                        )) {
                            ForEach(MemoryLanguage.allCases, id: \.self) { Text(verbatim: $0.nativeName).tag($0) }
                        }
                        if let memoryLanguageMessage {
                            Text(memoryLanguageMessage).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    if model.remoteHub == nil {
                        Text("记忆语言是 Amai 写入记忆时使用的语言，之后可以在设置中修改。")
                    }
                }
                Section {
                    if let hub = model.remoteHub {
                        LabeledContent("已连接到", value: hub.name)
                    } else {
                        LabeledContent("已经在另一台 Mac 上使用 Amai？") {
                            Button("连接…") { model.devices.beginJoining() }.disabled(model.isMemoryPreview)
                        }
                    }
                } footer: {
                    Text(model.remoteHub == nil
                         ? "连接之后，两台 Mac 共用同一份记忆。也可以之后在设置的「设备」里连接。"
                         : "这台 Mac 的屏幕记录会存到那台 Mac，记忆也在那里。")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
        }
        .sheet(isPresented: Binding(get: { model.devices.joining != nil }, set: { if !$0 { model.devices.cancelJoining() } })) {
            JoinHubView(model: model.devices)
        }
    }
}

/// 图标、标题、说明的一行（引导与升级窗口的说明页共用）。
struct InfoRow: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    init(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct PrivacyPage: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "Amai 会记录什么", subtitle: model.remoteHub == nil
                ? "记录的内容保存在这台 Mac 上。你可以随时暂停记录，也可以查看和删除已经记录的内容。"
                : "记录的内容保存在你连接的那台 Mac 上。你可以随时暂停记录，也可以查看和删除已经记录的内容。")
            VStack(alignment: .leading, spacing: 14) {
                InfoRow("rectangle.on.rectangle", "屏幕", "每 \(Int(model.perceptionConfiguration.screen.interval)) 秒看一次屏幕上的窗口，记下应用名、窗口标题和窗口里的文字，并保存一张涂掉敏感内容的画面。文字默认一直保留，画面默认保留 30 天。没有涂掉的原始画面只在临时缓冲里保留最多 \(Int(model.perceptionConfiguration.spool.maxAge / 3600)) 小时，用来补做文字识别。")
                InfoRow("lock", "不会记录", "输入密码时、密码管理器等被排除的应用、浏览器的无痕窗口，以及暂停期间。识别出的密码、密钥等凭据在保存前被涂掉。")
                InfoRow("brain", "记忆", "Amai 用你在后面选的模型，把屏幕记录整理成活动记录和长期记忆。你可以在主窗口查看、修改、删除，也会导出一份 Markdown。")
                InfoRow("icloud", "数据去向", model.remoteHub.map { "屏幕记录涂掉敏感内容之后，经加密的连接直接存到「\($0.name)」，不经过其他服务器；连不上的时候先存在这台 Mac 上。生成记忆用的模型由那台 Mac 上的设置决定。" } ?? "屏幕记录与记忆都保存在本机。只有当你选择云端模型时，生成记忆所需的屏幕文字才会发送给你选的服务；密码、密钥和密码管理器里的内容不会发送。选择在这台 Mac 上运行的模型服务时，没有内容离开这台 Mac。")
            }
            Spacer()
        }
    }
}

private struct PermissionPage: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "授权", subtitle: "Amai 需要屏幕录制权限才能看到屏幕上的内容。两项权限都可以随时在系统设置中撤销。")
            PermissionForm(
                model: model, screenGranted: model.onboarding.screenRecordingGranted,
                accessibilityGranted: model.onboarding.accessibilityGranted
            )
            Spacer()
        }
    }
}

/// 两项权限的状态与授权入口：屏幕录制（必需）、辅助功能（可选）。引导与升级窗口共用；授权状态由调用方轮询后传入。
struct PermissionForm: View {
    let model: AppModel
    let screenGranted: Bool
    let accessibilityGranted: Bool

    var body: some View {
        Form {
            Section {
                row(
                    "屏幕录制", granted: screenGranted, required: true,
                    request: { model.requestScreenRecording() }, settings: { model.openSystemSettings() }
                )
            } header: {
                Text("必需")
            } footer: {
                Text(screenGranted
                     ? "已经可以记录。"
                     : "点「授权」后，在系统设置的「屏幕与系统音频录制」里打开 Amai 的开关，再回到这里。系统可能提示需要重新打开 Amai，可以选择「稍后」，完成设置时 Amai 会自动重新启动。")
            }
            Section {
                row(
                    "辅助功能", granted: accessibilityGranted, required: false,
                    request: { model.requestAccessibility() }, settings: { model.openAccessibilitySettings() }
                )
            } header: {
                Text("可选")
            } footer: {
                Text("有了它，Amai 可以直接读取窗口里的文字（例如网页的标题、地址和正文），记录更完整；助手也用它读取你选中的文字。没有它，Amai 只靠识别屏幕画面上的文字，照常可以记录。")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    private func row(
        _ title: LocalizedStringKey, granted: Bool, required: Bool,
        request: @escaping () -> Void, settings: @escaping () -> Void
    ) -> some View {
        LabeledContent {
            HStack(spacing: 10) {
                if granted {
                    Text("已授权").foregroundStyle(.secondary)
                } else {
                    if required {
                        Button("授权", action: request).buttonStyle(.borderedProminent)
                    } else {
                        Button("授权", action: request)
                    }
                    Button("系统设置…", action: settings)
                }
            }
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: granted ? "checkmark.circle.fill" : (required ? "exclamationmark.circle.fill" : "circle.dashed"))
                    .foregroundStyle(granted ? Color.green : (required ? Color.orange : Color.secondary))
            }
        }
    }
}

/// 与设置中的「记忆模型」是同一个组件。不预选来源；选定后点「保存并应用」，或在窗口底部选「稍后设置」。
private struct MemoryModelPage: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PageHeader(title: "选择记忆模型", subtitle: "记忆模型把屏幕记录整理成活动记录和长期记忆。选一个来源，按提示完成设置后点「保存并应用」。现在不想决定可以点「稍后设置」，Amai 会先只保存屏幕记录。")
            Form {
                MemoryModelSections(
                    model: model, requiresChoice: model.onboarding.memoryModel != .applied, enablesGeneration: true
                ) {
                    model.onboarding.memoryModel = .applied
                }
            }
            .formStyle(.grouped)
        }
    }
}

/// Amai Agent（可选）：不启用、装在这台 Mac 上，或连接另一台机器上的；连上之后选执行层、登录，并决定它能读哪些个人记忆。
/// 与设置的「助手」页是同一组组件。直接下一步就是不启用，之后随时可以在设置里启用。
private struct AssistantPage: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PageHeader(title: "Amai Agent（可选）", subtitle: "Amai Agent 是你的个人助手：能看到你正在看的内容、使用你的记忆，并替你完成任务。现在不想启用可以直接下一步，之后在设置的「助手」里随时启用。")
            Form {
                if let assistant = model.assistant {
                    AgentConnectionSection(agent: assistant.agent, access: assistant.access)
                    if assistant.agent.isEnabled, let settings = assistant.agent.settings {
                        AgentBackendSection(agent: assistant.agent, settings: settings)
                        AgentMemorySection(access: assistant.access, agent: assistant.agent, hub: model.remoteHub?.name)
                    }
                } else if model.isMemoryPreview {
                    AgentConnectionSection(agent: .preview)
                } else {
                    Section { Text("现在无法设置，可以稍后在设置的「助手」里启用。").foregroundStyle(.secondary) }
                }
            }
            .formStyle(.grouped)
        }
    }
}

private struct DonePage: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "准备好了", subtitle: "Amai 住在菜单栏里，开始记录后会在后台安静运行。")
            VStack(alignment: .leading, spacing: 14) {
                InfoRow("menubar.rectangle", "菜单栏", "点 Amai 图标可以暂停或继续记录、打开 Amai、进入设置。")
                InfoRow("rectangle.stack", "屏幕记录", "打开 Amai 的「屏幕记录」页，可以按时间和应用查看、搜索、删除记录下来的内容。")
                if let hub = model.remoteHub {
                    InfoRow("brain", "活动与记忆", "由「\(hub.name)」上的 Amai 整理，在两台 Mac 上都可以查看。")
                } else if model.onboarding.memoryModel == .later {
                    InfoRow("brain", "活动与记忆", "还没有选择记忆模型，Amai 会先只保存屏幕记录。在设置的「模型」里选好之后，才会生成活动记录与长期记忆。")
                } else {
                    InfoRow("brain", "活动与记忆", "开始记录后，Amai 大约每 20 分钟把新的屏幕记录整理成活动记录，每天结束后整理成长期记忆，分在综合、工作、社交、健康、财务、目标几类里。")
                }
                if let assistant = model.assistant, assistant.agent.isEnabled {
                    InfoRow("sparkles", "助手", "按 \(assistant.hotKey.title) 打开对话；先选中文字再打开，可以翻译、润色或解释。它也能替你执行任务，需要批准的操作会在对话里问你。")
                }
            }
            if !model.onboarding.screenRecordingGranted {
                Label("还没有屏幕录制权限。可以先完成设置；授权之前 Amai 不会记录，菜单里会提示你去授权。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            if model.onboardingNeedsRelaunch {
                Label("为了让刚才的设置生效，Amai 会重新启动一次。", systemImage: "arrow.clockwise")
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            Spacer()
        }
    }
}
