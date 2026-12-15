import AmaiCloud
import SwiftUI

/// 「记忆模型」（ADR-0004 / ADR-0005）：本地模型、API Key、ChatGPT 订阅、Claude 订阅四种来源，平等列出。
/// 设置的模型页、首次使用引导与升级窗口共用。
///
/// 只显示当前选中来源的配置。保存云端来源时，如果还没有对这个模型确认过发送范围，先说明会发送哪些数据、发往哪里；
/// 确认与保存是同一步（ADR-0015：云端模型只有确认之后才有读取主数据库的授权）。
struct MemoryModelSections: View {
    let model: AppModel
    /// 不预选来源（首次使用引导）：用户选定并成功应用后才回调 `onApplied`。
    var requiresChoice = false
    /// 应用时同时开启记忆生成（引导与升级流程：选好模型就是要用它生成记忆）。设置页里开关单独控制。
    var enablesGeneration = false
    /// 来源选「本地模型」时是否在这里列出本地模型。设置的模型页另有常驻的本地模型列表（助手也用它下载模型），传 false。
    var showsLocalModels = true
    var onApplied: () -> Void = {}

    @State private var draft = ConsolidationModelConfiguration.default
    @State private var chosen = false
    @State private var message: String?
    @State private var busy = false
    @State private var confirmCloud = false

    // API Key
    @State private var keyInput = ""
    @State private var storedKeys: [CloudProvider: String] = [:]

    // ChatGPT
    @State private var chatGPTModels: [ChatGPTModel] = []
    @State private var signingIn = false
    @State private var showWelcome = false

    // Claude Code
    @State private var claudeStatus: Result<ClaudeCodeStatus, CloudError>?
    @State private var customClaudeModel = false

    var body: some View {
        Group {
            Section {
                Picker("来源", selection: modeSelection) {
                    if requiresChoice && !chosen {
                        Text("请选择").tag(ConsolidationModelConfiguration.Mode?.none)
                    }
                    ForEach(ConsolidationModelConfiguration.Mode.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }
            } header: {
                Text("记忆模型")
            } footer: {
                Text("Amai 用这个模型把屏幕记录整理成活动记录与长期记忆，并给内容划分隐私等级。屏幕记录本身不经过模型，没有选模型时也照常保存。")
            }

            if !requiresChoice || chosen {
                modeSections
            }
        }
        .onAppear(perform: load)
        .onChange(of: draft.mode) { onModeChange() }
        .alert("把屏幕文字发给 \(draft.serviceName)？", isPresented: $confirmCloud) {
            Button("取消", role: .cancel) {}
            Button("确认并应用") { Task { await apply(confirming: await model.cloudEngine(for: draft)?.principal) } }
        } message: {
            Text(Self.privacyNote(draft))
        }
        // 官方 UI 规范：首次以套餐用量登录后显示一次，可关闭。
        .alert("You're using your ChatGPT plan", isPresented: $showWelcome) {
            Button("Got it") { Task { await model.markChatGPTWelcomed() } }
            Button("Manage usage") {
                model.openChatGPTUsage()
                Task { await model.markChatGPTWelcomed() }
            }
        } message: {
            Text("Amai 生成记忆的请求会使用你的 ChatGPT 套餐额度。可以在 ChatGPT 设置中查看和管理用量。这与 Amai 自身的任何收费无关。")
        }
    }

    private var modeSelection: Binding<ConsolidationModelConfiguration.Mode?> {
        Binding(
            get: { requiresChoice && !chosen ? nil : draft.mode },
            set: { mode in
                guard let mode else { return }
                chosen = true
                draft.mode = mode
            }
        )
    }

    @ViewBuilder
    private var modeSections: some View {
        Group {
            switch draft.mode {
            case .local:
                if showsLocalModels { LocalModelSection(model: model) }
            case .apiKey: apiKeySections
            case .chatgptPlan: chatGPTSections
            case .claudeCode: claudeSections
            }

            Section {
                // 引导中用户应用之前不显示：已有配置或默认值看起来会像是替用户选好了。
                if !requiresChoice {
                    LabeledContent("当前生效", value: model.consolidationModelLabel)
                }
                if let message {
                    Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                }
                HStack {
                    Spacer()
                    if draft.mode.isCloud {
                        Button("测试连接") { test() }.disabled(busy || signingIn)
                    }
                    Button("保存并应用") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || signingIn)
                }
            } footer: {
                if draft.mode.isCloud {
                    Text("生成记忆时，屏幕上的文字、窗口标题与应用名，以及已有的活动记录与记忆，会发送给 \(draft.serviceName)。密码、密钥与密码管理器里的内容不会发送。")
                        .help(Self.privacyNote(draft))
                } else {
                    Text(showsLocalModels
                         ? "使用上面选定的本地模型。所有内容都在这台 Mac 上处理，不会发送到任何服务。"
                         : "使用下面「本地模型」里选定的模型。所有内容都在这台 Mac 上处理，不会发送到任何服务。")
                }
            }
        }
    }

    // MARK: - API Key

    @ViewBuilder
    private var apiKeySections: some View {
        Section("API") {
            Picker("提供商", selection: $draft.provider) {
                ForEach(CloudProvider.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .onChange(of: draft.provider) { keyInput = "" }
            switch draft.provider {
            case .anthropic:
                TextField("模型", text: $draft.anthropicModel, prompt: Text(AnthropicClient.defaultModel))
                Picker("推理强度", selection: $draft.anthropicEffort) {
                    ForEach(AnthropicClient.efforts, id: \.self) { Text($0).tag($0) }
                }
            case .openai:
                TextField("模型", text: $draft.openaiModel, prompt: Text("必填，你账户可用的模型 ID"))
                Picker("推理强度", selection: $draft.openaiReasoningEffort) {
                    ForEach(OpenAIClient.reasoningEfforts, id: \.self) { Text($0.isEmpty ? String(localized: "不发送") : $0).tag($0) }
                }
                TextField("API 地址", text: $draft.openaiBaseURL)
            }
        }
        Section {
            if let stored = storedKeys[draft.provider] {
                LabeledContent("已保存") {
                    HStack(spacing: 10) {
                        // 已经是掩码（`AppModel.storedAPIKeys`）：明文不进界面的状态。
                        Text(verbatim: stored).foregroundStyle(.secondary)
                        Button("删除", role: .destructive) { deleteKey() }
                    }
                }
            }
            LabeledContent(storedKeys[draft.provider] == nil ? "API Key" : "替换") {
                HStack(spacing: 10) {
                    SecureField("", text: $keyInput, prompt: Text("粘贴 API Key"))
                        .labelsHidden()
                    Button("保存") { saveKey() }
                        .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            Text("API Key")
        } footer: {
            if model.hostReadPath != nil {
                Text("保存在 Amai Host 的凭据存储中，不留在这台 Mac 上。")
            } else {
                Text("保存在 macOS 钥匙串中。")
            }
        }
    }

    // MARK: - ChatGPT subscription

    @ViewBuilder
    private var chatGPTSections: some View {
        Section {
            let status = model.chatGPTStatus
            if let status, status.signedIn {
                LabeledContent("账号", value: status.email ?? "ChatGPT 账号")
                LabeledContent("套餐用量") {
                    Text(status.planUsageGranted ? "Using ChatGPT plan" : "未授予，请退出后重新登录并允许")
                        .foregroundStyle(status.planUsageGranted ? Color.secondary : Color.orange)
                }
                HStack {
                    Spacer()
                    Button("Manage usage") { model.openChatGPTUsage() }
                    Button("退出登录") { signOutChatGPT() }.disabled(busy)
                }
            } else {
                LabeledContent("账号") {
                    Button(signingIn ? "等待浏览器授权…" : "Continue with ChatGPT") { signInChatGPT() }
                        .disabled(signingIn)
                }
            }
        } header: {
            Text("ChatGPT 账号")
        } footer: {
            if model.chatGPTStatus?.signedIn != true {
                Text("在浏览器中登录 OpenAI 并授权。Amai 看不到你的密码和对话。")
            }
        }
        if model.chatGPTStatus?.signedIn == true {
            Section {
                LabeledContent("模型") {
                    HStack(spacing: 10) {
                        if chatGPTModels.isEmpty {
                            TextField("", text: $draft.chatgptModel, prompt: Text("点击刷新获取可用模型"))
                                .labelsHidden()
                        } else {
                            Picker("", selection: $draft.chatgptModel) {
                                ForEach(chatGPTModels) { Text($0.displayName).tag($0.slug) }
                                if !draft.chatgptModel.isEmpty, !chatGPTModels.contains(where: { $0.slug == draft.chatgptModel }) {
                                    Text(draft.chatgptModel).tag(draft.chatgptModel)
                                }
                            }
                            .labelsHidden()
                        }
                        Button("刷新") { loadChatGPTModels() }.disabled(busy)
                    }
                }
                Picker("推理强度", selection: $draft.chatgptReasoningEffort) {
                    ForEach(OpenAIClient.reasoningEfforts, id: \.self) { Text($0.isEmpty ? String(localized: "不发送") : $0).tag($0) }
                }
            } footer: {
                Text("隐私分类、活动记录与长期记忆都使用这里选择的模型。")
            }
        }
    }

    // MARK: - Claude subscription

    @ViewBuilder
    private var claudeSections: some View {
        Section {
            LabeledContent("状态") {
                HStack(spacing: 10) {
                    claudeStatusText
                    Button("重新检测") { loadClaudeStatus() }
                }
            }
            // 下一步该做什么直接写出来，不藏在悬停提示里。
            if let guidance = claudeGuidance {
                Text(guidance).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if case .success(let status) = claudeStatus {
                LabeledContent("程序", value: "\(status.executable.lastPathComponent) \(status.version)")
                    .help(status.executable.path)
            }
            TextField("程序路径", text: $draft.claudeCodePath, prompt: Text("留空自动查找"))
        } header: {
            Text("本机 Claude Code")
        } footer: {
            Text("仅限个人使用：在本机调用你已登录的 Claude Code，只允许它使用 Amai 提供的记忆工具。")
                .help("Amai 启动 claude -p：关闭它自带的全部工具，只接入 Amai 自己的记忆工具；不加载你的全局配置与插件，也不读取或保存你的登录凭据。Anthropic 未对第三方应用以这种方式调用 Claude Code 作出明确许可，向他人分发包含此功能的版本前需要取得 Anthropic 的书面确认。")
        }
        Section {
            if customClaudeModel {
                TextField("模型 ID", text: $draft.claudeCodeModel, prompt: Text("例如 claude-opus-5-5"))
            } else {
                Picker("模型", selection: $draft.claudeCodeModel) {
                    ForEach(ClaudeCodeClient.modelAliases, id: \.self) { Text($0).tag($0) }
                    if !ClaudeCodeClient.modelAliases.contains(draft.claudeCodeModel) {
                        Text(draft.claudeCodeModel).tag(draft.claudeCodeModel)
                    }
                }
            }
            Toggle("使用完整模型 ID", isOn: $customClaudeModel)
        } footer: {
            Text("隐私分类、活动记录与长期记忆都使用这里选择的模型。")
        }
    }

    /// Claude Code 还不能用时，用户接下来要做的事。可以用时为 nil。
    private var claudeGuidance: String? {
        switch claudeStatus {
        case .none:
            return nil
        case .failure:
            return String(localized: "没有找到 Claude Code。请先安装 Claude Code 并用 Claude 订阅登录，然后点「重新检测」；装在不常见的位置时，在下面填写 claude 程序的路径。")
        case .success(let status):
            if status.usesSubscription { return nil }
            if status.loggedIn {
                return String(localized: "Claude Code 当前的登录方式是 \(status.authMethod ?? String(localized: "未知"))，调用不会使用订阅额度。要使用订阅，请在终端运行 claude 并执行 /login。")
            }
            return String(localized: "Claude Code 还没有登录。请在终端运行 claude，执行 /login 并完成登录，然后点「重新检测」。")
        }
    }

    @ViewBuilder
    private var claudeStatusText: some View {
        switch claudeStatus {
        case .none:
            Text("正在检测…").foregroundStyle(.secondary)
        case .failure(let error):
            Text("未找到").foregroundStyle(.orange)
                .help(error.description)
        case .success(let status):
            if status.usesSubscription {
                Text(String(localized: "已用 Claude 订阅登录") + (status.subscriptionType.map { "（\($0)）" } ?? "")).foregroundStyle(.secondary)
            } else if status.loggedIn {
                Text("未使用订阅登录").foregroundStyle(.orange)
            } else {
                Text("尚未登录").foregroundStyle(.orange)
            }
        }
    }

    // MARK: - Privacy

    /// 选择云端模型时会发送什么。保存前的确认、页脚的悬停说明、升级窗口共用这一段。
    static func privacyNote(_ config: ConsolidationModelConfiguration) -> String {
        String(localized: """
        生成记忆时，Amai 会让 \(config.serviceName) 的模型检索并读取这台 Mac 上保存的屏幕记录：屏幕上的文字、窗口标题与应用名，以及已有的活动记录与记忆，都可能发送给它。
        不会发送：密码、密钥、令牌等凭据，以及密码管理器里的内容。截图只有在「隐私」里允许把图像发给云端模型时才会发送。
        数据按该服务的数据政策处理。云端调用失败时不会改用其他模型，稍后自动重试。随时可以在设置里改回本地模型或关闭记忆生成。
        """)
    }

    // MARK: - Actions

    /// 隔离预览里检查各个来源的页面用：`-preview-model-source local|apiKey|chatgptPlan|claudeCode` 直接选中一个来源，
    /// `-preview-claude ok|loggedOut|missing` 给出 Claude Code 的检测结果（预览不启动任何外部程序、不读钥匙串）。
    /// 用 `-键 值` 的写法（进程的参数域）：不带连字符的裸参数会被 AppKit 当成要打开的文件，窗口就不出现了。
    private static func previewArgument(_ name: String) -> String? {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[name] as? String
    }

    private func load() {
        draft = model.consolidationModel
        if model.isMemoryPreview, let mode = Self.previewArgument("preview-model-source").flatMap(ConsolidationModelConfiguration.Mode.init(rawValue:)) {
            chosen = true
            draft.mode = mode
        }
        customClaudeModel = !ClaudeCodeClient.modelAliases.contains(draft.claudeCodeModel)
        refreshStoredKeys()
        onModeChange()
    }

    private func onModeChange() {
        message = nil
        switch draft.mode {
        case .chatgptPlan:
            Task {
                await model.refreshChatGPTStatus()
                if model.chatGPTStatus?.signedIn == true && chatGPTModels.isEmpty { loadChatGPTModels() }
            }
        case .claudeCode:
            loadClaudeStatus()
        default:
            break
        }
    }

    /// 已保存的 Key 的掩码（预览模式不读钥匙串；开关 hostReadPath 打开时读 Host 的凭据存储）。
    private func refreshStoredKeys() {
        Task { storedKeys = await model.storedAPIKeys() }
    }

    private func saveKey() {
        let key = keyInput
        let provider = draft.provider
        Task {
            do {
                try await model.saveAPIKey(key, for: provider)
                keyInput = ""
                storedKeys = await model.storedAPIKeys()
                message = model.hostReadPath != nil
                    ? String(localized: "\(provider.displayName) API Key 已保存到 Amai Host")
                    : String(localized: "\(provider.displayName) API Key 已保存到钥匙串")
                // 本机：重新同步引擎授权。经 Host 时 Host 换了凭据会自己重建模型。
                if model.hostReadPath == nil, model.consolidationModel.mode == .apiKey {
                    _ = await model.applyConsolidationModel(model.consolidationModel)
                }
            } catch {
                message = String(localized: "保存 Key 失败：\(String(describing: error))")
            }
        }
    }

    private func deleteKey() {
        let provider = draft.provider
        Task {
            await model.deleteAPIKey(for: provider)
            storedKeys = await model.storedAPIKeys()
            message = String(localized: "已删除 \(provider.displayName) API Key")
            if model.hostReadPath == nil, model.consolidationModel.mode == .apiKey {
                _ = await model.applyConsolidationModel(model.consolidationModel)
            }
        }
    }

    private func signInChatGPT() {
        signingIn = true
        message = String(localized: "已在浏览器中打开 OpenAI 授权页面，请完成登录并允许 Amai 使用你的 ChatGPT 套餐。")
        Task {
            let error = await model.signInChatGPT()
            signingIn = false
            if let error {
                message = String(localized: "登录失败：\(String(describing: error))")
                return
            }
            await model.refreshChatGPTStatus()
            message = String(localized: "已登录 ChatGPT")
            showWelcome = model.chatGPTStatus?.needsWelcome == true
            loadChatGPTModels()
        }
    }

    private func signOutChatGPT() {
        busy = true
        Task {
            message = await model.signOutChatGPT() ?? String(localized: "已退出 ChatGPT 登录并撤销授权")
            chatGPTModels = []
            busy = false
        }
    }

    private func loadChatGPTModels() {
        busy = true
        Task {
            switch await model.chatGPTModels() {
            case .success(let models):
                chatGPTModels = models
                if draft.chatgptModel.isEmpty, let first = models.first {
                    let recommended = models.first { $0.slug == ConsolidationModelConfiguration.recommendedChatGPTModel }
                    draft.chatgptModel = (recommended ?? first).slug
                }
                if models.isEmpty { message = String(localized: "没有可用的模型") }
            case .failure(let error):
                message = String(localized: "获取模型列表失败：\(error.description)")
            }
            busy = false
        }
    }

    private func loadClaudeStatus() {
        claudeStatus = nil
        if model.isMemoryPreview {
            let executable = URL(fileURLWithPath: "/usr/local/bin/claude")
            switch Self.previewArgument("preview-claude") {
            case "missing": claudeStatus = .failure(.toolNotFound("claude"))
            case "loggedOut": claudeStatus = .success(ClaudeCodeStatus(executable: executable, version: "0.0.0", loggedIn: false, authMethod: nil, subscriptionType: nil))
            default: claudeStatus = .success(ClaudeCodeStatus(executable: executable, version: "0.0.0", loggedIn: true, authMethod: "claude.ai", subscriptionType: "pro"))
            }
            return
        }
        let path = draft.claudeCodePath
        Task { claudeStatus = await model.claudeCodeStatus(configuredPath: path) }
    }

    private func test() {
        busy = true
        message = String(localized: "正在测试…")
        let config = draft
        let key = keyInput
        Task {
            message = await model.testConnection(config, apiKey: key)
            busy = false
        }
    }

    private func save() {
        // 云端模型：还没有对这一个模型确认过发送范围时先确认（换了模型要重新确认）。
        let config = draft
        Task {
            if let engine = await model.cloudEngine(for: config),
               model.memoryGenerationConfiguration.confirmedCloudEngine != engine.principal {
                confirmCloud = true
            } else {
                await apply(confirming: nil)
            }
        }
    }

    private func apply(confirming principal: String?) async {
        busy = true
        let error = await model.applyConsolidationModel(
            draft, generation: enablesGeneration ? true : nil, confirmCloudEngine: principal
        )
        if let error {
            message = error
        } else {
            onApplied()
            message = String(localized: "已应用：\(model.consolidationModelLabel)")
            switch draft.mode {
            case .apiKey where storedKeys[draft.provider] == nil:
                message! += String(localized: "。注意：尚未保存 \(draft.provider.displayName) API Key，暂时无法生成记忆。")
            case .chatgptPlan where model.chatGPTStatus?.signedIn != true:
                message! += String(localized: "。注意：尚未登录 ChatGPT，暂时无法生成记忆。")
            case .chatgptPlan where draft.chatgptModel.isEmpty:
                message! += String(localized: "。注意：尚未选择模型。")
            default:
                break
            }
        }
        busy = false
    }
}
