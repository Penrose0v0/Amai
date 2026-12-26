import AmaiHubReadPath
import AmaiModels
import AmaiPerception
import AppKit
import Foundation
import Observation

/// 助手在 App 里的装配点：聊天面板与全局快捷键。对话由 Amai Agent 执行（ADR-0030）；
/// 这台 Mac 读屏幕（经过外发闸门再交出）、显示回答，并把需要批准的操作拿给用户决定。
@MainActor
@Observable
final class AssistantController {
    struct Environment {
        var live: LiveContextReader?
        var agent: AgentModel
        var access: AgentAccessModel
        var control: DeviceControlModel
        /// 旧的内置助手留下的对话。
        var archive: HubAssistantSession
        /// 这台 Mac 在 Amai 里的名称。
        var deviceName: @MainActor () -> String?
        /// 用户输入的内容要不要也经过本地检测（设置里的「检查我输入的内容」）。
        var screensInput: @MainActor () -> Bool
        var openSource: (MemorySource) -> Void
        var openSettings: () -> Void
    }

    private(set) var hotKey: HotKeyBinding
    /// 没能注册的快捷键（被其他应用占用）。
    private(set) var hotKeyProblems: [String] = []

    let chat: ChatViewModel
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private let hotKeys = HotKeyManager()
    @ObservationIgnored private lazy var panel = ChatWindowController(
        viewModel: chat, onOpenSource: environment.openSource, onOpenSettings: environment.openSettings
    )

    init(hotKey: HotKeyBinding, environment: Environment) {
        self.hotKey = hotKey
        self.environment = environment
        chat = ChatViewModel(env: environment)
        watchApprovals()
    }

    var agent: AgentModel { environment.agent }
    var access: AgentAccessModel { environment.access }
    var control: DeviceControlModel { environment.control }

    // MARK: - 与 Agent、Hub 的连接

    func start() {
        agent.start()
        control.start()
    }

    /// Hub 刚就绪：等着批准的操作、这台 Mac 的操控与授权都从它来。
    func hubReady() async {
        control.retryNow()
        await access.load()
    }

    /// 刚从睡眠中醒来。
    func reconnect() {
        agent.state.retryNow()
        control.retryNow()
    }

    func stop() async {
        agent.stop()
        await control.stop()
    }

    // MARK: - Hot keys

    func use(_ hotKey: HotKeyBinding) {
        guard hotKey != self.hotKey else { return }
        self.hotKey = hotKey
        registerHotKeys()
    }

    func registerHotKeys() {
        let isRegistered = hotKeys.register(id: 1, keyCode: hotKey.keyCode, modifiers: hotKey.modifiers) { [weak self] in self?.toggleChat() }
        hotKeyProblems = isRegistered ? [] : [hotKey.title]
    }

    func unregisterHotKeys() {
        hotKeys.unregisterAll()
    }

    // MARK: - Chat panel

    /// 聊天快捷键。先读用户正在看的内容再打开面板：面板一出现，键盘就归它了。
    func toggleChat() {
        guard !panel.isVisible else { return panel.toggle() }
        Task {
            chat.startNewSessionIfIdle()
            if let live = environment.live { chat.handOver(await live.focusForChatOpening()) }
            panel.show()
        }
    }

    func showChat() { panel.show() }

    /// Agent 要在用户的应用里输入，面板交出键盘：不是用户点了别处，不收起。
    func willYieldKeyboard() { panel.willYieldKeyboard() }

    /// 有操作在等用户决定时，面板自己出现（不拿走键盘）；都决定了、用户又没有碰过它，再收起。
    private func watchApprovals() {
        let ids = withObservationTracking { Set(chat.approvals.map(\.id)) } onChange: { [weak self] in
            Task { @MainActor in self?.watchApprovals() }
        }
        guard ids != askedAbout else { return }
        if !ids.subtracting(askedAbout).isEmpty { panel.showForApproval() }
        if ids.isEmpty { panel.approvalsAreSettled() }
        askedAbout = ids
    }

    /// 已经为它们显示过面板的：用户自己关掉之后不再弹出来。
    @ObservationIgnored private var askedAbout: Set<String> = []
}
