import AmaiAgentClient
import AmaiHubClient
import AmaiMemoryUI
import AmaiModels
import SwiftUI
import enum AmaiCore.AccessScope
import enum AmaiCore.PrivacyLevel

// 设置的「助手」页与首次引导共用的几节：用哪个 Agent、它用什么执行层、能读哪些个人记忆、能操作哪些设备。

/// 用哪一个 Amai Agent，现在连着没有。
struct AgentConnectionSection: View {
    let agent: AgentModel
    var access: AgentAccessModel?
    @State private var isRemoving = false

    var body: some View {
        Section {
            if agent.connection == nil { choices } else { current }
            if let problem = agent.problem { Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        } header: {
            Text("Amai Agent")
        } footer: {
            Text("助手由 Amai Agent 驱动：它有自己的长期记忆，能使用 Amai 的个人记忆，也能执行任务。不启用时，记录屏幕与整理记忆照常工作。")
        }
        .sheet(isPresented: Binding(get: { agent.pairing != nil }, set: { if !$0 { agent.cancelPairing() } })) { AgentPairingView(agent: agent) }
        .confirmationDialog("不再使用「\(agent.place)」上的 Amai Agent？", isPresented: $isRemoving, titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                Task {
                    await access?.revokeAll()
                    await agent.forget()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("它读取个人记忆与操作设备的权限会一并收回。它的对话和记忆留在原处，以后可以再连接。")
        }
    }

    @ViewBuilder private var choices: some View {
        LabeledContent {
            if agent.isWorking {
                ProgressView().controlSize(.small)
            } else {
                Button("安装") { Task { await agent.installLocally() } }.disabled(!agent.canInstallLocally)
            }
        } label: {
            Text("装在这台 Mac 上")
            Text(agent.canInstallLocally ? "在后台运行，登录 macOS 时自动启动。" : "这个版本的 Amai 没有附带 Amai Agent。")
        }
        LabeledContent {
            Button("连接…") { agent.beginPairing() }.disabled(agent.isWorking)
        } label: {
            Text("使用另一台机器上的")
            Text("任务在那台机器上执行。它一直开着的话，合上这台 Mac 任务也不会停。")
        }
    }

    @ViewBuilder private var current: some View {
        Toggle(isOn: Binding(get: { agent.isEnabled }, set: { on in Task { await agent.setEnabled(on) } })) {
            Text("启用")
            Text(verbatim: [agent.place, agent.settings?.version].compactMap { $0 }.joined(separator: " · "))
        }
        .disabled(agent.isWorking)
        if agent.isEnabled {
            LabeledContent("状态") { status }
            switch agent.status {
            case .offline(let reason), .needsPairing(let reason):
                Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            default: EmptyView()
            }
        }
        if agent.isLocal, let settings = agent.settings {
            let isOpen = agent.changing?.remote.map { !$0.isEmpty } ?? !settings.remote.isEmpty
            Toggle(isOn: Binding(get: { isOpen }, set: { on in
                Task { await agent.change(.init(remote: on ? "0.0.0.0:\(AgentPairing.defaultPort)" : "")) }
            })) {
                Text("允许其他设备连接")
                if isOpen {
                    Text("在另一台 Mac 的 Amai 里输入：\(LocalAddresses.current().joined(separator: "、"))")
                } else {
                    Text("打开后，你的其他设备配对之后也能使用这个 Agent。")
                }
            }
            .disabled(agent.changing != nil || agent.status != .connected)
        }
        LabeledContent("不再使用这个 Agent") {
            Button("移除…", role: .destructive) { isRemoving = true }.disabled(agent.isWorking)
        }
    }

    @ViewBuilder private var status: some View {
        HStack(spacing: 10) {
            switch agent.status {
            case .connected: Label("已连接", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .connecting:
                ProgressView().controlSize(.small)
                Text("正在连接…").foregroundStyle(.secondary)
            case .offline:
                Text("连不上").foregroundStyle(.orange)
                Button("重试") { agent.state.retryNow() }
            case .needsPairing:
                Text("需要重新配对").foregroundStyle(.orange)
                Button("重新配对…") { agent.beginPairing() }
            case .notSetUp, .disabled: EmptyView()
            }
        }
    }
}

/// 与另一台机器上的 Agent 配对：输入地址 → 那台机器显示验证码 → 在这里输入。
struct AgentPairingView: View {
    @Bindable var agent: AgentModel
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("连接另一台机器上的 Amai Agent").font(.title3.weight(.semibold))
            content
            if let problem = agent.pairingProblem {
                Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { agent.cancelPairing() }.keyboardShortcut(.cancelAction)
                if agent.pairing == .code || agent.pairing == .checking {
                    Button("配对", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(agent.pairing == .checking || code.filter { $0.isLetter || $0.isNumber }.count != 8)
                } else {
                    Button("下一步") { agent.requestPairing() }
                        .buttonStyle(.borderedProminent)
                        .disabled(agent.pairing != .address || agent.pairingAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(22)
        .frame(width: 440, height: 300)
    }

    @ViewBuilder private var content: some View {
        switch agent.pairing {
        case .code, .checking:
            Text("那台机器的屏幕上显示着一个验证码，在这里输入。没有接显示器的机器，可以在它的终端里运行 `amai-agent clients pair` 查看。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("验证码", text: $code, prompt: Text(verbatim: "XXXX-XXXX"))
                .textFieldStyle(.roundedBorder)
                .font(.title2.monospaced())
                .disabled(agent.pairing == .checking)
                .onSubmit(submit)
            if agent.pairing == .checking { working("正在核对…") }
        case .address, .requesting, nil:
            Text("那台机器上的 Amai Agent 要正在运行，并且允许其他设备连接。输入它的地址。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("地址", text: $agent.pairingAddress, prompt: Text(verbatim: "192.168.1.5"))
                .textFieldStyle(.roundedBorder)
                .disabled(agent.pairing != .address)
                .onSubmit { agent.requestPairing() }
            if agent.pairing == .requesting { working("正在连接…") }
        }
    }

    private func working(_ text: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private func submit() {
        let typed = code
        Task {
            await agent.submitPairing(code: typed)
            code = ""
        }
    }
}

/// Agent 用什么思考和执行（执行层）、要不要登录、做事之前问到什么程度。都是 Agent 那台机器上的设置。
struct AgentBackendSection: View {
    let agent: AgentModel
    let settings: AgentSettings
    @State private var modelName = ""
    @State private var code = ""
    @State private var confirmsAll = false

    private var backend: String { agent.changing?.defaultBackend ?? settings.defaultBackend }
    private var state: AgentSettings.Backend? { settings.backends.first { $0.name == backend } }
    private var savedModel: String { agent.changing?.models?[backend] ?? state?.model ?? "" }
    private var permissions: String { agent.changing?.permissions ?? settings.permissions }

    var body: some View {
        Section {
            Picker("使用", selection: Binding(get: { backend }, set: { name in Task { await agent.change(.init(defaultBackend: name)) } })) {
                ForEach(settings.backends) { Text(verbatim: AgentModel.name(ofBackend: $0.name)).tag($0.name) }
            }
            LabeledContent("账户") { account }
            if let setup = agent.backendSetup { progress(setup) }
            TextField("模型", text: $modelName, prompt: Text("默认"))
                .onSubmit(saveModel)
            if modelName.trimmingCharacters(in: .whitespaces) != savedModel {
                LabeledContent("") { Button("保存模型", action: saveModel) }
            }
            Picker(selection: Binding(get: { permissions }, set: choose)) {
                Text("读取直接允许，其余先问我").tag("approve-reads")
                Text("在工作目录里修改文件也直接允许").tag("approve-reads+edit")
                Text("全部直接允许").tag("approve-all")
                Text("只对话，不做事").tag("deny-all")
                if !["approve-reads", "approve-reads+edit", "approve-all", "deny-all"].contains(permissions) {
                    Text(verbatim: permissions).tag(permissions)
                }
            } label: {
                Text("做事之前")
                Text("用于新的对话")
            }
        } header: {
            Text("执行层")
        } footer: {
            Text("Amai Agent 用这里选的工具思考和执行任务，用的是它自己的登录，不影响你平时在终端里用的。对话、屏幕上下文和读到的记忆会发送给它的模型服务。")
        }
        .disabled(agent.changing != nil || agent.status != .connected)
        .onChange(of: savedModel, initial: true) { modelName = savedModel }
        .alert("全部直接允许？", isPresented: $confirmsAll) {
            Button("取消", role: .cancel) {}
            Button("全部直接允许", role: .destructive) { Task { await agent.change(.init(permissions: "approve-all")) } }
        } message: {
            Text("Agent 在「\(settings.machine)」上运行任何命令、修改或删除任何文件之前都不再问你。操作其他设备仍然按「设备操控」里的授权。")
        }
    }

    private func choose(_ permissions: String) {
        if permissions == "approve-all" { confirmsAll = true } else { Task { await agent.change(.init(permissions: permissions)) } }
    }

    private func saveModel() {
        let name = modelName.trimmingCharacters(in: .whitespaces)
        if name != savedModel { Task { await agent.change(.init(models: [backend: name])) } }
    }

    @ViewBuilder private var account: some View {
        if agent.backendSetup != nil {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Button("取消") { agent.cancelSetup() }
            }
        } else if let state {
            HStack(spacing: 10) {
                switch (state.installed, state.login) {
                case (false, _): Text("还没有安装").foregroundStyle(.orange)
                case (_, "own"): Text("已登录").foregroundStyle(.secondary)
                case (_, "shared"): Text("使用这台机器上已有的登录").foregroundStyle(.secondary)
                case (_, "none"): Text("还没有登录").foregroundStyle(.orange)
                default: Text("用到时才知道").foregroundStyle(.secondary)
                }
                // Pi 只能在它自己的界面里登录。
                if backend != "pi" || !state.installed {
                    Button(!state.installed ? "安装并登录…" : state.login == "own" ? "重新登录…" : "登录…") { agent.setUp(backend) }
                }
            }
        }
    }

    @ViewBuilder private func progress(_ setup: AgentModel.BackendSetup) -> some View {
        if let page = setup.page {
            LabeledContent {
                Link("打开登录页面", destination: page.url)
            } label: {
                Text("在浏览器里完成登录")
                if !page.code.isEmpty { Text("在页面里输入这个码：\(page.code)").textSelection(.enabled) }
            }
            if page.asksForCode {
                LabeledContent {
                    Button("提交") {
                        let typed = code
                        code = ""
                        Task { await agent.submitSetup(code: typed) }
                    }
                    .disabled(code.isEmpty)
                } label: {
                    TextField("页面给出的码（没有就不用填）", text: $code).labelsHidden()
                }
            }
        } else {
            Text(verbatim: setup.progress.isEmpty ? String(localized: "正在准备…") : setup.progress)
                .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
        }
    }
}

/// Agent 能从 Amai 读到哪些个人记忆：每个范围一个等级上限，与其他外部 Agent 同一套授权。
struct AgentMemorySection: View {
    let access: AgentAccessModel
    let agent: AgentModel
    /// 授权保存在另一台 Mac 上时，那台 Mac 的名称。
    var hub: String?

    @State private var draft: AssistantAccess?
    @State private var showsExamples = false
    @State private var confirms = false

    private var saved: AssistantAccess { access.access ?? AssistantAccess() }
    private var isConnected: Bool { if case .connected = access.link { true } else { false } }
    private var edited: AssistantAccess { draft ?? (saved.ceilings.isEmpty && !isConnected ? access.suggestion : saved) }

    var body: some View {
        Section {
            LabeledContent("状态") { status }
            if case .failed(let reason) = access.link {
                Text(verbatim: reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ForEach(AssistantAccess.scopes, id: \.self) { scope in
                Picker(selection: Binding(
                    get: { edited.ceiling(scope) },
                    set: { level in
                        var new = edited
                        new.set(scope, level)
                        draft = new
                    }
                )) {
                    Text("禁止访问").tag(PrivacyLevel?.none)
                    ForEach(AssistantAccess.selectableLevels, id: \.self) { Text(verbatim: Self.levelName($0)).tag(PrivacyLevel?.some($0)) }
                } label: {
                    Text(verbatim: Self.scopeName(scope))
                }
            }
            DisclosureGroup("各主题的等级示例", isExpanded: $showsExamples) {
                PrivacyTopicExamplesView().padding(.vertical, 4)
            }
            LabeledContent {
                Button("保存并应用") {
                    if edited.widens(from: saved) || !isConnected { confirms = true } else { apply() }
                }
                .disabled(access.isWorking || agent.status != .connected || edited == saved && isConnected)
            } label: {
                if access.isWorking {
                    ProgressView().controlSize(.small)
                } else if let problem = access.problem {
                    Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else if edited != saved {
                    Text("有未保存的修改").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("个人记忆")
        } footer: {
            Text("每一项选一个等级上限：Agent 只读得到不超过上限的内容，选「禁止访问」就完全读不到。L3、L4 和还没有分类的内容它读不到，也不能修改你的记忆。")
            if let hub { Text("授权保存在「\(hub)」上，对连接它的所有设备生效。") }
        }
        .task(id: agent.status) { await access.load() }
        .onChange(of: access.access) { if draft == access.access { draft = nil } }
        .alert("允许 Amai Agent 读取你的个人记忆？", isPresented: $confirms) {
            Button("取消", role: .cancel) {}
            Button("允许") { apply() }
        } message: {
            Text(verbatim: consent)
        }
    }

    private func apply() {
        let new = edited
        Task {
            await access.apply(new)
            if access.access == new { draft = nil }
        }
    }

    @ViewBuilder private var status: some View {
        HStack(spacing: 10) {
            switch access.link {
            case .unknown: Text("Agent 连上之后才知道").foregroundStyle(.secondary)
            case .off(hasOwn: false): Text("还没有连接").foregroundStyle(.secondary)
            case .off(hasOwn: true): Text("它用自己的配置连接着 Amai；保存之后改用这里的授权").foregroundStyle(.secondary)
            case .connected(let tools): Label("已连接，可以使用 \(tools) 个工具", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed:
                Text("Agent 连不上 Amai").foregroundStyle(.orange)
                Button("重新连接") { Task { await access.reconnect() } }.disabled(access.isWorking)
            }
        }
    }

    /// 内容会去哪里，说清楚再让用户决定。
    private var consent: String {
        let backend = AgentModel.name(ofBackend: agent.settings?.defaultBackend ?? "")
        var text = String(localized: "需要时，Agent 会读取这些内容（括号里是等级上限）：\(Self.list(edited))。读到的内容会发送给 \(backend) 的模型服务，也可能写进 Agent 自己的对话记录。")
        let sensitive = AssistantAccess.scopes.filter { edited.ceiling($0) == .sensitive && saved.ceiling($0) != .sensitive }
        if !sensitive.isEmpty {
            let names = sensitive.map(Self.scopeName).joined(separator: "、")
            text += "\n\n" + String(localized: "「\(names)」开放到了 L2，例如医疗信息、具体的财务数字、证件号和私人事务。")
        }
        if access.opensNetwork {
            text += "\n\n" + String(localized: "这台 Mac 会开始接受来自网络的连接，Agent 才能连过来；没有令牌或没有配对的设备什么也读不到。")
        }
        return text
    }

    static func levelName(_ level: PrivacyLevel) -> String {
        switch level {
        case .shareable: String(localized: "L0 低")
        case .personal: String(localized: "L1 中")
        case .sensitive: String(localized: "L2 高")
        case .restricted: String(localized: "L3 极高")
        case .cloudProhibited: String(localized: "L4 受保护")
        }
    }

    static func scopeName(_ scope: AccessScope) -> String {
        switch scope {
        case .memory(let topic): MemoryCategory(rawValue: topic)?.localizedName ?? topic
        case .activity: String(localized: "活动记录（时间线与每日总结）")
        case .observation: String(localized: "屏幕历史（屏幕上出现过的文字）")
        case .engine: String(localized: "Amai 的记忆生成")
        }
    }

    /// 有授权的范围与上限，例如"工作（L1）、财务（L2）"。
    private static func list(_ access: AssistantAccess) -> String {
        let items = AssistantAccess.scopes.compactMap { scope in
            access.ceiling(scope).map { String(localized: "\(scopeName(scope))（\(levelName($0))）") }
        }
        return items.isEmpty ? String(localized: "（无）") : items.joined(separator: "、")
    }
}

/// 设备操控（ADR-0031）：这台 Mac 允不允许被操作，以及 Agent 在每台设备上能做什么。与个人记忆的授权互不影响。
struct DeviceControlSections: View {
    let control: DeviceControlModel
    let devices: DevicesModel

    private static let principal = AssistantAccess.principal.identifier

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { control.isAllowedHere }, set: { control.setAllowedHere($0) })) {
                Text("允许操作这台 Mac")
                Text(control.isAllowedHere ? here : "关着时，下面的授权对这台 Mac 都不起作用。")
            }
            if let problem = control.problem { Text(problem).foregroundStyle(.orange) }
        } header: {
            Text("设备操控")
        } footer: {
            Text("Agent 经 Amai 操作你的设备：查看屏幕、打开应用和文件、运行命令、点击与输入。每台设备要在它自己的设置里允许，再在下面选择能做什么。「先问我」的操作会显示在助手面板上，没有人回答就不执行。")
        }
        .task {
            while !Task.isCancelled {
                await control.load()
                await devices.loadDevices()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        ForEach(shown) { device in
            Section {
                ForEach(HubDeviceCapability.allCases, id: \.self) { capability in picker(capability, device) }
            } header: {
                Text(verbatim: device.name)
            } footer: {
                if control.control?.attached[device.id] == nil {
                    Text("现在没有连着，或者没有允许操作。")
                } else if let missing = missing(device) {
                    Text(missing)
                }
            }
        }
    }

    private var here: LocalizedStringKey {
        switch control.nodeState {
        case .attached: "已准备好。"
        case .connecting: "正在连接 Amai Hub…"
        case .stopped: "没有运行。"
        }
    }

    /// 能操作的，和授权过的。
    private var shown: [HubDevice] {
        guard let state = control.control else { return [] }
        return devices.devices.filter { device in
            state.attached[device.id] != nil || state.grants.contains { $0.principal == Self.principal && $0.deviceId == device.id }
        }
    }

    private func missing(_ device: HubDevice) -> LocalizedStringKey? {
        guard let able = control.control?.attached[device.id] else { return nil }
        if !able.contains(.view) { return "它没有屏幕录制权限，看不到屏幕。" }
        if !able.contains(.input) { return "它没有辅助功能权限，不能点击与输入。" }
        return nil
    }

    @ViewBuilder private func picker(_ capability: HubDeviceCapability, _ device: HubDevice) -> some View {
        let mode = { control.control?.mode(principal: Self.principal, device: device.id, $0) }
        Picker(Self.name(capability), selection: Binding(
            get: { mode(capability) },
            set: { new in Task { await control.set(new, capability, principal: Self.principal, device: device.id) } }
        )) {
            Text("禁止").tag(HubDeviceGrantMode?.none)
            Text("先问我").tag(HubDeviceGrantMode?.some(.ask))
            // 任意命令不能设成直接执行（ADR-0031）。
            if capability != .command { Text("直接允许").tag(HubDeviceGrantMode?.some(.allow)) }
            // 权限等级在跨平台版的设置里选（ADR-0033）；这里只如实显示。
            if mode(capability) == .agent { Text("与 Agent 所在电脑相同").tag(HubDeviceGrantMode?.some(.agent)) }
        }
        // 点击与输入要先看得到屏幕。
        .disabled(capability == .input && mode(.view) == nil)
    }

    private static func name(_ capability: HubDeviceCapability) -> LocalizedStringKey {
        switch capability {
        case .view: "查看窗口与屏幕"
        case .open: "打开应用、文件与网址"
        case .command: "运行命令"
        case .input: "点击、滚动与键盘输入"
        }
    }
}
