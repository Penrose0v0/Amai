import AmaiAgentClient
import AmaiHubClient
import AmaiHubReadPath
import AmaiModels
// 只按需导入：AmaiCore 的 `Observation` 类型会与 @Observable 宏依赖的 Observation 模块同名冲突。
import struct AmaiCore.EgressGate
import struct AmaiCore.FocusSnapshot
import enum AmaiCore.LiveContextError
import Foundation
import Observation

/// 聊天面板里的一条消息。
struct ChatItem: Identifiable, Equatable {
    enum Role {
        case user
        case assistant
    }

    struct ID: Hashable {
        var exchange: UUID
        var role: Role
    }

    let id: ID
    var content: String
    var sources: [MemorySource] = []
    /// 用过的工具，和没有得到允许的操作。只有在这里看着执行的一轮才有。
    var tools: [AgentTool] = []
    var denied: [String] = []
    /// 正在做什么（"正在思考…"）。
    var activity: String?
    /// 没有正常完成时的说明。
    var note: String?
    var isRunning = false

    var role: Role { id.role }
}

/// 历史里的一段对话。
enum ChatSession: Identifiable, Equatable {
    case agent(AgentSession)
    /// 0.5.0 及之前的内置助手留下的，在 Hub 上：只能看和删除。
    case archive(SessionSummary)

    enum ID: Hashable {
        case agent(String)
        case archive(UUID)
    }

    var id: ID {
        switch self {
        case .agent(let session): .agent(session.id)
        case .archive(let session): .archive(session.id)
        }
    }

    var title: String {
        switch self {
        case .agent(let session): session.title
        case .archive(let session): session.title
        }
    }

    var updatedAt: Date {
        switch self {
        case .agent(let session): session.updatedAt
        case .archive(let session): session.updatedAt
        }
    }
}

/// 聊天面板的状态：显示哪一段对话、输入、随问题带上什么，以及等待批准的操作。
/// 对话由 Amai Agent 执行并保存（`AgentConversation`，ADR-0030），这里没有自己的 Agent Loop，也不另存一份。
@MainActor
@Observable
final class ChatViewModel {
    var input = ""
    var errorBanner: String?
    /// "带上屏幕"：开启时每条消息都带上当前窗口的截图（发出前做 L4 检测与凭据遮挡）。
    /// 是持久的开关：默认关闭；发送消息、新建对话、关闭面板、重启 App 都保持用户最后一次的选择。
    /// 用户开启它即是对截图的授权，不需要另外打开全局的图像授权（2026-11-27 确认）。
    var attachScreen: Bool = UserDefaults.standard.bool(forKey: ChatViewModel.attachScreenKey) {
        didSet { UserDefaults.standard.set(attachScreen, forKey: ChatViewModel.attachScreenKey) }
    }
    private static let attachScreenKey = "Amai.ChatWindow.AttachScreen"
    /// 为 true 时面板失去焦点不自动关闭。跨启动保存。
    var isPinned: Bool = UserDefaults.standard.bool(forKey: ChatViewModel.pinnedKey) {
        didSet { UserDefaults.standard.set(isPinned, forKey: ChatViewModel.pinnedKey) }
    }
    private static let pinnedKey = "Amai.ChatWindow.Pinned"

    /// 用户正在看的应用、窗口与选区，用于顶部的"正在看…"提示。
    private(set) var focus: FocusSnapshot?
    /// 屏幕被隐私规则拦下，没有读。
    private(set) var isScreenBlocked = false

    private struct Archived {
        var session: SessionSummary
        var messages: [ChatItem] = []
    }

    /// 正在看旧助手留下的对话。
    private var archived: Archived?
    private let env: AssistantController.Environment
    /// 打开面板时交接过来的焦点（经复制读到的选区）：下一条消息用它而不是重新读取。
    @ObservationIgnored private var handedOverFocus: FocusSnapshot?
    /// 最近一问和当时带上的内容。重新生成时沿用：否则经复制读到的选区会丢，屏幕也可能已经换了。
    @ObservationIgnored private var lastTurn: (question: String, attachment: AgentConversation.Attachment)?

    init(env: AssistantController.Environment) { self.env = env }

    var agent: AgentModel { env.agent }
    private var conversation: AgentConversation { env.agent.conversation }

    // MARK: - 能不能用

    enum Setup: Equatable {
        case notSetUp
        case disabled
        /// 执行层还没有安装或登录。
        case backend(String)
    }

    /// 还不能提问的原因；nil 表示可以。暂时连不上不算：对话照样能看，恢复之后接着用。
    var setup: Setup? {
        switch agent.status {
        case .notSetUp: return .notSetUp
        case .disabled: return .disabled
        case .connecting, .connected, .offline, .needsPairing: break
        }
        if let settings = agent.settings, !settings.isUsable(settings.defaultBackend) { return .backend(settings.defaultBackend) }
        return nil
    }

    /// 由谁回答、在哪里，例如 `Claude Code · MacBook Air`。
    var agentLabel: String {
        let backend = conversation.session?.backend ?? agent.settings?.defaultBackend
        return [backend.map(AgentModel.name(ofBackend:)), agent.place].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: - 消息

    var isArchive: Bool { archived != nil }
    var isStreaming: Bool { archived == nil && conversation.isBusy }
    var isLoading: Bool { archived == nil && conversation.isLoading }

    var messages: [ChatItem] {
        if let archived { return archived.messages }
        let isWaiting = !approvals.isEmpty
        return conversation.exchanges.flatMap { Self.items($0, isWaiting: isWaiting) }
    }

    private static func items(_ exchange: AgentConversation.Exchange, isWaiting: Bool) -> [ChatItem] {
        // 发出之前被拦下的行（「检查我输入的内容」）在 Agent 那里是给模型看的英文说明。
        let asked = exchange.question.replacing(EgressGate.withheldLine, with: String(localized: "（这里含有密码一类的字样，没有发出）"))
        let question = ChatItem(id: .init(exchange: exchange.id, role: .user), content: asked)
        var answer = ChatItem(id: .init(exchange: exchange.id, role: .assistant), content: exchange.answer)
        answer.sources = exchange.sources.compactMap(source)
        answer.tools = exchange.tools
        answer.denied = exchange.denied
        switch exchange.status {
        case .sending:
            answer.isRunning = true
            answer.activity = String(localized: "正在发送…")
        case .running:
            answer.isRunning = true
            if isWaiting {
                answer.activity = String(localized: "等待你的批准")
            } else if exchange.answer.isEmpty, exchange.tools.allSatisfy({ $0.status == .completed || $0.status == .failed }) {
                answer.activity = String(localized: "正在思考…")
            }
        case .complete:
            if exchange.answer.isEmpty { answer.note = String(localized: "（没有给出回答）") }
        case .interrupted:
            answer.note = String(localized: "已停止。")
        case .failed:
            answer.note = exchange.problem.map(AgentModel.describe) ?? String(localized: "没有得到回答。")
        }
        return [question, answer]
    }

    /// Agent 查过的个人记忆，换成主窗口能打开的样子。
    private static func source(_ source: AgentMemorySource) -> MemorySource? {
        guard let category = MemoryCategory(rawValue: source.category) else { return nil }
        let file = category == .daily ? "daily/\(source.date ?? "").md" : "\(category.rawValue).md"
        return MemorySource(category: category, file: file, section: source.section, date: source.date)
    }

    // MARK: - 用户正在看的内容

    /// 面板出现时调用：确认 Agent 还连着，并在用户打字的时候先读好屏幕（发送时屏幕没有变就直接用）。
    func panelDidOpen() {
        agent.state.retryNow()
        warmUp()
    }

    private func warmUp() {
        guard setup == nil, !isStreaming, let live = env.live else { return }
        Task {
            if handedOverFocus == nil { focus = await live.focus() }
            do {
                _ = try await live.screenText(.focusedWindow, maxAge: 2)
                isScreenBlocked = false
            } catch LiveContextError.blocked {
                isScreenBlocked = true
            } catch {}
        }
    }

    /// 面板开着时定期调用：用户切换了应用、窗口或选区才重新准备（读焦点很便宜，OCR 不便宜）。
    func refreshContextIfChanged() {
        guard setup == nil, !isStreaming, handedOverFocus == nil, let live = env.live else { return }
        Task {
            let snapshot = await live.focus(), previous = focus
            guard !isStreaming, handedOverFocus == nil else { return }
            focus = snapshot
            if snapshot.appName != previous?.appName || snapshot.windowTitle != previous?.windowTitle
                || (snapshot.selectedText ?? "") != (previous?.selectedText ?? "") { warmUp() }
        }
    }

    /// 面板打开之前读到的焦点。只有辅助功能看不到、经复制得到的选区要留到提问时用：之后再也读不到它。
    func handOver(_ snapshot: FocusSnapshot) {
        focus = snapshot
        handedOverFocus = snapshot.selectionIsCopied && !(snapshot.selectedText ?? "").isEmpty ? snapshot : nil
    }

    private func attachment(focus: FocusSnapshot?) async -> AgentConversation.Attachment {
        guard let live = env.live else { return .init() }
        let context = await TurnContext.read(live, focus: focus, device: env.deviceName(), screenshot: attachScreen)
        isScreenBlocked = context.isBlocked
        return context.attachment
    }

    // MARK: - 提问

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStreaming, !isArchive, setup == nil else { return }
        let question = env.screensInput() ? EgressGate.standard.screenedData(text) : text
        // 一句都不剩时发出去也得不到回答：留在输入框里，让用户改。
        guard question != EgressGate.withheldLine else {
            errorBanner = String(localized: "这句话含有密码、验证码一类的字样，没有发出。请换个说法，或在设置里关闭「检查我输入的内容」。")
            return
        }
        input = ""
        ask(question, typed: text)
    }

    /// 最后一问可以重新生成：换掉它的回答。
    var canRegenerate: Bool { !isStreaming && !isArchive && setup == nil && !conversation.exchanges.isEmpty }

    func regenerate() {
        guard canRegenerate, let last = conversation.exchanges.last else { return }
        ask(last.question, typed: nil)
    }

    /// - Parameter typed: 用户输入的原文，没有送到时还给他；nil 表示重新生成最后一问。
    private func ask(_ question: String, typed: String?) {
        errorBanner = nil
        let given = handedOverFocus
        handedOverFocus = nil
        let earlier = typed == nil && lastTurn?.question == question ? lastTurn?.attachment : nil
        Task {
            do {
                try await conversation.send(question, retry: typed == nil) {
                    let attachment = if let earlier { earlier } else { await self.attachment(focus: given) }
                    self.lastTurn = (question, attachment)
                    return attachment
                }
            } catch {
                if let typed { input = input.isEmpty ? typed : typed + "\n" + input }
                if !(error is CancellationError) { errorBanner = AgentModel.describe(error) }
            }
        }
    }

    /// 停止正在执行的一轮；还没有送到的问题回到输入框。
    func stop() {
        Task {
            do { try await conversation.cancel() } catch { errorBanner = AgentModel.describe(error) }
        }
    }

    // MARK: - 等待批准的操作

    var approvals: [PendingApproval] {
        let state = agent.state
        return state.questions.map { question in
            let isCurrent = !isArchive && question.session == conversation.session?.id
            return PendingApproval(
                question, machine: agent.settings?.machine ?? agent.place, other: isCurrent ? nil : state.turns[question.session]?.prompt
            )
        } + env.control.approvals.map { PendingApproval($0) }
    }

    func decide(_ approval: PendingApproval, _ choice: PendingApproval.Choice) {
        Task {
            do {
                switch approval.source {
                case .agent(let question):
                    try await agent.state.answer(question, choice == .deny ? .deny : choice == .once ? .once : .session)
                case .device(let device):
                    try await env.control.decide(device, choice == .deny ? .deny : choice == .once ? .allowOnce : .allowForAWhile)
                }
            } catch {
                errorBanner = String(localized: "没能把你的决定送到。没有收到决定的操作不会执行。")
            }
        }
    }

    var leases: [HubDeviceLease] { env.control.leases }
    func stop(_ lease: HubDeviceLease) { Task { await env.control.stop(lease) } }

    // MARK: - 对话

    var currentSessionId: ChatSession.ID? {
        if let archived { return .archive(archived.session.id) }
        return conversation.session.map { .agent($0.id) }
    }

    /// 正在执行的一轮不受影响：它属于 Agent，之后在历史里能看到结果。
    func newSession() {
        show(nil)
        conversation.startNew()
        warmUp()
    }

    private func show(_ archived: Archived?) {
        self.archived = archived
        errorBanner = nil
        handedOverFocus = nil
        lastTurn = nil
    }

    func open(_ session: ChatSession) {
        guard session.id != currentSessionId else { return }
        switch session {
        case .agent(let session):
            show(nil)
            Task {
                do { try await conversation.open(session) } catch { errorBanner = AgentModel.describe(error) }
            }
        case .archive(let session):
            show(Archived(session: session))
            Task {
                let saved = (try? await env.archive.messages(in: session.id)) ?? []
                if archived?.session.id == session.id { archived?.messages = saved.map(Self.item) }
            }
        }
    }

    private static func item(_ message: DisplayMessage) -> ChatItem {
        var item = ChatItem(id: .init(exchange: message.id, role: message.role == .user ? .user : .assistant), content: message.text)
        item.sources = message.sources
        return item
    }

    /// Agent 的对话与旧助手留下的合在一起，最近的在前。连不上的一边只是缺这一边。
    func recentSessions() async -> [ChatSession] {
        let archive = env.archive
        async let old = archive.recentSessions(limit: 50)
        let sessions = (try? await agent.state.client?.sessions(limit: 100)) ?? []
        // 定时任务的不是对话；没有标题的还没有问过。
        let own = sessions.filter { $0.origin != "job" && !$0.title.isEmpty }.prefix(50).map(ChatSession.agent)
        return (own + ((try? await old) ?? []).map(ChatSession.archive)).sorted { $0.updatedAt > $1.updatedAt }
    }

    func isRunning(_ session: ChatSession) -> Bool {
        if case .agent(let session) = session { agent.state.turns[session.id] != nil } else { false }
    }

    func delete(_ session: ChatSession) async {
        do {
            switch session {
            case .agent(let session):
                guard let client = agent.state.client else { throw AgentError.notConnected }
                try await client.deleteSession(session.id)
            case .archive(let session): try await env.archive.deleteSession(session.id)
            }
            if session.id == currentSessionId { newSession() }
        } catch {
            errorBanner = AgentModel.describe(error)
        }
    }

    /// 从这里（和其他用接口的客户端）开始的对话，以及旧助手留下的。在 Agent 那台机器的终端里开始的不动。
    /// 返回没能删掉的数目：正在执行的，或中途断开了。
    func deleteAllSessions() async throws -> Int {
        try await env.archive.deleteSession(nil)
        var left = 0
        if let client = agent.state.client {
            for session in try await client.sessions(limit: 1000) where session.origin == "api" {
                do { try await client.deleteSession(session.id) } catch { left += 1 }
            }
        }
        newSession()
        return left
    }

    // MARK: - 面板关上之后

    /// 面板关上超过这么久，再打开时换成新对话：隔了很久再问，多半是新的话题。
    /// 旧对话仍在历史记录里，可以随时切回去。
    static let idleNewSessionInterval: TimeInterval = 3 * 60
    @ObservationIgnored private var closed: (at: Date, isRunning: Bool)?

    func panelDidClose() { closed = (Date(), isStreaming) }

    /// 打开面板之前调用（要早于 `handOver`，否则交接的选区会被一起清掉）。
    /// 关上时还在执行的不换：用户多半是回来看结果的。
    func startNewSessionIfIdle(now: Date = Date()) {
        guard let closed else { return }
        self.closed = nil
        if now.timeIntervalSince(closed.at) >= Self.idleNewSessionInterval, !closed.isRunning, !isStreaming, !messages.isEmpty {
            show(nil)
            conversation.startNew()
        }
    }
}
