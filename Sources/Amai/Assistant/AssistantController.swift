import AmaiAssistant
import AmaiCloud
import AmaiHostReadPath
import AmaiPerception
import AppKit
import Foundation
import Observation
// 只按需导入：AmaiCore 的 `Observation` 类型会与 @Observable 宏依赖的 Observation 模块同名冲突。
import enum AmaiCore.AmaiLog
import struct AmaiCore.FocusSnapshot

/// 内置助手在 App 里的装配点：持有聊天面板与全局快捷键。会话、检索、模型调用与对话记录都在 Hub 的 `AssistantService`
///（`HostAssistantSession`）；这台设备只读屏幕（经过外发闸门再交出）、显示回答。
@MainActor
@Observable
final class AssistantController {
    struct Environment {
        var live: LiveContextReader?
        var openSource: @MainActor (MemorySource) -> Void
        var openSettings: @MainActor () -> Void
        /// 经 Hub 的助手会话。
        var host: HostAssistantSession
        /// Hub 上助手的设置与状态（`AppModel` 里 Hub 设置的镜像）：面板显示的模型名、"会不会发出这台 Mac"、能不能用都按它。
        /// 连不上 Hub 时为 nil。
        var hostAssistant: @MainActor () -> HostAssistantSettings? = { nil }
    }

    private(set) var configuration: AssistantConfiguration
    /// 没能注册的快捷键（被其他应用占用）。
    private(set) var hotKeyProblems: [String] = []

    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private let hotKeys = HotKeyManager()
    @ObservationIgnored private(set) lazy var chat = ChatViewModel(assistant: self)
    @ObservationIgnored private var chatWindow: ChatWindowController?
    @ObservationIgnored private let log = AmaiLog.logger("assistant")

    init(configuration: AssistantConfiguration, environment: Environment) {
        self.configuration = configuration
        self.environment = environment
    }

    var live: LiveContextReader? { environment.live }
    var host: HostAssistantSession { environment.host }
    var isReady: Bool { hostSetup.ready }
    var modelLabel: String { hostChoice?.label ?? "" }
    var sendsDataOffDevice: Bool { hostChoice?.isCloud ?? false }
    /// 助手不可用时给用户的说明（没选模型时为 nil）。按 Hub 给出的状态。
    var setupMessage: String? { hostSetup.message }

    /// Hub 设置里的助手模型。
    private var hostChoice: AssistantModelChoice? {
        guard let host = environment.hostAssistant(), let model = host.model else { return nil }
        return AssistantModelChoice(source: model)
    }

    static let cloudNotAcknowledgedMessage = String(localized: "所选模型在云端运行。请先在设置的「助手」中确认发送范围。")

    /// 能不能用、不能用时的说明：没选模型 → 不可用、没有说明；云端没有确认；构造不出模型（`CloudError` 的说法）。
    /// Hub 没有给出状态（旧版本或连不上）时只按设置判断，其余交给 Hub。
    private var hostSetup: (ready: Bool, message: String?) {
        guard let host = environment.hostAssistant(), let choice = hostChoice else { return (false, nil) }
        switch host.readiness {
        case .ready:
            return (true, nil)
        case .noModel:
            return (false, nil)
        case .cloudNotAcknowledged:
            return (false, Self.cloudNotAcknowledgedMessage)
        case .unavailable(let kind, var detail):
            if kind == "tool_not_found", detail.isEmpty { detail = String(localized: "未在常见位置找到 claude，请在设置中指定路径") }
            return (false, HostReadPath.cloudError(kind: kind, detail: detail, provider: choice.source.provider).description)
        case .unknown:
            if choice.isCloud, !host.cloudAcknowledged { return (false, Self.cloudNotAcknowledgedMessage) }
            return (true, nil)
        }
    }

    // MARK: - Configuration

    /// 配置变化后调用（已由调用方保存）。
    func apply(_ configuration: AssistantConfiguration) {
        let hotKeysChanged = configuration.chatHotKey != self.configuration.chatHotKey
        self.configuration = configuration
        chat.sessionDidChange()
        if hotKeysChanged { registerHotKeys() }
    }

    // MARK: - Prepare

    /// 面板唤出（或用户换了窗口、上一轮结束）时调用：让 Hub 提前读屏幕上下文并预填充。返回读到的上下文摘要。
    func prepareSession(focus: FocusSnapshot? = nil, conversation: UUID = UUID()) async -> TurnContextSummary? {
        do {
            return try await environment.host.prepare(session: conversation, focus: focus)
        } catch {
            log.notice("host prepare failed: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }

    // MARK: - Hot keys

    func registerHotKeys() {
        var problems: [String] = []
        if !hotKeys.register(id: 1, keyCode: configuration.chatHotKey.keyCode, modifiers: configuration.chatHotKey.modifiers, handler: { [weak self] in self?.toggleChat() }) {
            problems.append(configuration.chatHotKey.title)
        }
        hotKeyProblems = problems
    }

    func unregisterHotKeys() {
        hotKeys.unregisterAll()
    }

    // MARK: - Chat panel

    /// 聊天快捷键。打开面板之前先读一次焦点：只有辅助功能看不到、经菜单复制读到的选区（微信等）
    /// 才交给聊天框保留（面板打开后的定期刷新只用辅助功能，会读不到它）。
    func toggleChat() {
        let controller = chatController()
        guard !controller.isVisible else {
            controller.toggle()
            return
        }
        Task {
            await chat.startNewSessionIfIdle()
            if let live = environment.live {
                let focus = await live.focusForChatOpening()
                if focus.selectionIsCopied, !(focus.selectedText ?? "").isEmpty {
                    chat.handOver(focus: focus)
                } else {
                    chat.discardHandOver()
                }
            }
            controller.toggle()
        }
    }

    func showChat() {
        let controller = chatController()
        if !controller.isVisible { controller.show() }
    }

    private func chatController() -> ChatWindowController {
        if let chatWindow { return chatWindow }
        let controller = ChatWindowController(
            viewModel: chat,
            onOpenSource: { [environment] source in environment.openSource(source) },
            onOpenSettings: { [environment] in environment.openSettings() }
        )
        chatWindow = controller
        return controller
    }

    func openSettings() {
        environment.openSettings()
    }
}
