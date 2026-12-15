import AmaiAssistant
import AmaiBridge
import AmaiCloud
import AmaiHostReadPath
import AmaiInference
import AmaiMemory
import AmaiPerception
import AppKit
import Foundation
import Observation
// 只按需导入：AmaiCore 的 `Observation` 类型会与 @Observable 宏依赖的 Observation 模块同名冲突。
import enum AmaiCore.AmaiLog
import struct AmaiCore.ChatImage
import protocol AmaiCore.ChatModel
import struct AmaiCore.FocusSnapshot
import class AmaiStore.AmaiDatabase
import struct AmaiCore.GatedChatModel
import enum AmaiCore.MemoryLanguage
import struct AmaiCore.PrivacyContext

/// 内置助手在 App 里的装配点：按配置创建模型与对话会话，持有聊天面板与全局快捷键。
/// 不含业务逻辑：问答流水线在 AmaiAssistant，屏幕读取在 AmaiPerception，模型在 AmaiInference / AmaiCloud。
@MainActor
@Observable
final class AssistantController {
    struct Environment {
        var live: LiveContextReader?
        var memoryRoot: URL
        /// 记忆目录的索引：隔离预览与切换之前（Markdown 是真相）用。
        var memoryIndex: MemoryIndex?
        /// 主数据库：有它时助手从主数据库检索（`DatabaseMemorySource`），不再读记忆目录。
        var database: AmaiDatabase? = nil
        /// 主数据库来源的检索索引（可重建的缓存，与记忆目录的索引分开存放）。
        var recallIndex: MemoryIndex? = nil
        /// 记忆语义检索用的向量模型；没有下载时检索只用关键词。
        var embedder: MLXTextEmbedder?
        /// 助手读到未分类内容之前的按需分类（Memory 层的分类服务）；nil 时未分类的内容助手读不到。
        var classification: AssistantClassification? = nil
        var keychain: KeychainStore
        var chatGPT: ChatGPTSession
        var claudeWorkdir: URL
        /// 对话记录数据库的位置；nil 时不保存记录。
        var storeURL: URL?
        var language: @MainActor () -> MemoryLanguage
        var openSource: @MainActor (MemorySource) -> Void
        var openSettings: @MainActor () -> Void
        /// 开关 hostReadPath 打开时：助手面板经 Host 的 `AssistantService`（会话、检索、模型调用与对话记录都在 Host），
        /// 进程内的会话与本机的对话记录都不用。nil 时走进程内的实现。
        var host: HostAssistantSession? = nil
        /// 经 Host 时助手的设置与状态（`AppModel` 里 Host 设置的镜像）：Host 的助手用这里选的助手模型（与记忆模型无关），
        /// 面板显示的模型名、"会不会发出这台 Mac"、能不能用都按它。连不上 Host 时为 nil。
        var hostAssistant: @MainActor () -> HostAssistantSettings? = { nil }
    }

    private(set) var configuration: AssistantConfiguration
    private(set) var session: AssistantSession?
    private(set) var chatModel: (any ChatModel)?
    /// 进程内的助手不可用时给用户的说明（没选模型、模型没下载、未确认云端使用等）。
    private var localSetupMessage: String?
    /// 没能注册的快捷键（被其他应用占用）。
    private(set) var hotKeyProblems: [String] = []

    @ObservationIgnored let store: ChatSessionStore?
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private let hotKeys = HotKeyManager()
    @ObservationIgnored private(set) lazy var chat = ChatViewModel(assistant: self)
    @ObservationIgnored private var chatWindow: ChatWindowController?
    @ObservationIgnored private let log = AmaiLog.logger("assistant")
    @ObservationIgnored private var embedding: Task<Void, Never>?
    /// 设为常驻的本地对话模型。换模型时把旧的恢复为空闲卸载。
    @ObservationIgnored private var residentModelTag: String?
    /// 主数据库来源（有主数据库时）。
    @ObservationIgnored private var databaseSource: DatabaseMemorySource?

    init(configuration: AssistantConfiguration, environment: Environment) {
        self.configuration = configuration
        self.environment = environment
        if let url = environment.storeURL {
            do {
                store = try ChatSessionStore(path: url.path)
            } catch {
                // 存储打不开时助手照常可用，只是不保存对话记录。
                store = nil
                AmaiLog.logger("assistant").error("chat store unavailable: \(String(describing: type(of: error)), privacy: .public)")
            }
        } else {
            store = nil
        }
        rebuild()
    }

    var live: LiveContextReader? { environment.live }
    /// 经 Host 的会话（开关 hostReadPath 打开时）。
    var host: HostAssistantSession? { environment.host }
    var isReady: Bool { environment.host != nil ? hostSetup.ready : session != nil }
    var modelLabel: String { environment.host != nil ? hostChoice?.label ?? "" : configuration.agent?.label ?? "" }
    var sendsDataOffDevice: Bool { environment.host != nil ? hostChoice?.isCloud ?? false : chatModel?.sendsDataOffDevice ?? false }
    /// 助手不可用时给用户的说明（没选模型时为 nil）。经 Host 时按 Host 给出的状态，文案与进程内相同。
    var setupMessage: String? { environment.host != nil ? hostSetup.message : localSetupMessage }

    /// 经 Host 时的助手模型（Host 设置里的助手段）。
    private var hostChoice: AssistantModelChoice? {
        guard let host = environment.hostAssistant(), let model = host.model else { return nil }
        return AssistantModelChoice(source: model, localModelTag: host.localModelTag)
    }

    static let cloudNotAcknowledgedMessage = String(localized: "所选模型在云端运行。请先在设置的「助手」中确认发送范围。")

    /// 经 Host 时能不能用、不能用时的说明。与 `rebuild` 的判断一一对应：没选模型 → 不可用、没有说明；云端没有确认；
    /// 本地模型没下载；构造不出模型（`CloudError` 的说法）。Host 没有给出状态（旧版本或连不上）时只按设置判断，其余交给 Host。
    private var hostSetup: (ready: Bool, message: String?) {
        guard let host = environment.hostAssistant(), let choice = hostChoice else { return (false, nil) }
        switch host.readiness {
        case .ready:
            return (true, nil)
        case .noModel:
            return (false, nil)
        case .cloudNotAcknowledged:
            return (false, Self.cloudNotAcknowledgedMessage)
        case .localModelMissing:
            return (false, CloudError.local(String(localized: "本地模型尚未下载：\(choice.label)")).description)
        case .unavailable(let kind, var detail):
            if kind == "tool_not_found", detail.isEmpty { detail = String(localized: "未在常见位置找到 claude，请在设置中指定路径") }
            return (false, HostReadPath.cloudError(kind: kind, detail: detail, provider: choice.source.provider).description)
        case .unknown:
            if choice.isCloud, !host.cloudAcknowledged { return (false, Self.cloudNotAcknowledgedMessage) }
            return (true, nil)
        }
    }

    /// 回答与翻译所用的语言（英文名，写进提示词）。
    var languageName: String {
        switch environment.language() {
        case .zhHans: "Chinese"
        case .en: "English"
        case .ja: "Japanese"
        }
    }

    // MARK: - Configuration

    /// 配置变化后调用（已由调用方保存到 config.json）。
    func apply(_ configuration: AssistantConfiguration) {
        let hotKeysChanged = configuration.chatHotKey != self.configuration.chatHotKey
        self.configuration = configuration
        rebuild()
        chat.sessionDidChange()
        if hotKeysChanged { registerHotKeys() }
    }

    /// 本地模型下载完成等外部状态变化后重新检查可用性。
    func refresh() {
        guard session == nil else { return }
        rebuild()
    }

    private func rebuild() {
        session = nil
        chatModel = nil
        localSetupMessage = nil
        // 经 Host 时模型、检索与授权都在 Host：这里不建进程内的会话，也不常驻本地模型。
        guard environment.host == nil else { return }
        guard let choice = configuration.agent else { return }
        if configuration.usesCloud, !configuration.cloudAcknowledged {
            localSetupMessage = Self.cloudNotAcknowledgedMessage
            return
        }
        let context = AssistantModelFactory.Context(
            keychain: environment.keychain, chatGPT: environment.chatGPT, claudeWorkdir: environment.claudeWorkdir
        )
        let model: any ChatModel
        switch AssistantModelFactory.make(choice, context: context) {
        case .success(let made):
            model = made
        case .failure(let error):
            localSetupMessage = error.description
            return
        }
        // 记忆来源：有主数据库时直接从主数据库检索。助手是下游主体 `assistant`：每个范围的等级上限记在授权表里
        //（`AppModel` 在启动与保存时同步），由存储层执行；本机与云端模型同一套授权。隔离预览没有主数据库，读记忆目录。
        let memory: any AssistantMemorySource
        if let database = environment.database, let recallIndex = environment.recallIndex {
            let source = DatabaseMemorySource(
                database: database, principal: .assistant, categories: configuration.recallCategories,
                screenHistory: configuration.memoryAccess.ceiling(.observation) != nil, index: recallIndex,
                embedder: environment.embedder, classification: environment.classification
            )
            databaseSource = source
            memory = source
        } else {
            databaseSource = nil
            memory = MemoryAPI(
                root: environment.memoryRoot, index: environment.memoryIndex, access: configuration.markdownAccess,
                embedder: environment.embedder
            )
        }
        // 外发闸门（ADR-0015）：屏幕上下文、记忆与（默认）用户的输入在 ContextBuilder 里逐段处理；
        // 这里再管 system 与截图。截图先识别文字、涂黑凭据与 L4 的行，前台是密码管理器时整张不发——
        // 本机模型也一样（L4 本机模型也不能读）。截图只在用户打开"带上屏幕"时附上，这个开关就是截图的授权，
        // 不需要另外打开全局的图像授权。
        let live = environment.live
        let recognizer = VisionTextRecognizer()
        let gated = GatedChatModel(model, screensMessageText: false, imageFilter: { image in
            let focus = await live?.focus()
            let context = PrivacyContext(appName: focus?.appName, bundleId: focus?.bundleId, windowTitle: focus?.windowTitle)
            guard let jpeg = await EgressImageScreening.screen(jpeg: image.jpeg, recognizer: recognizer, context: context) else { return nil }
            return ChatImage(jpeg: jpeg, perceptualHash: jpeg == image.jpeg ? image.perceptualHash : nil)
        })
        chatModel = gated
        keepResident(choice.source.mode == .local ? choice.localModelTag : nil)
        session = AssistantSession(
            model: gated, memorySource: memory, live: environment.live,
            builder: ContextBuilder(language: languageName, screensUserInput: configuration.screenUserInput)
        )
        log.info("assistant ready: \(model.identifier, privacy: .public), off-device=\(model.sendsDataOffDevice), scopes=\(self.configuration.memoryAccess.ceilings.count)")
    }

    /// 参考 Eira：助手的本地对话模型常驻后台，启动时就在后台预加载，按下快捷键时不必等 5–15 秒的冷加载。
    /// 只有 critical 内存压力（且最近两分钟没有对话）才释放。后台抽取用的模型不受影响，仍然空闲 5 分钟卸载。
    private func keepResident(_ tag: String?) {
        let previous = residentModelTag
        guard tag != previous else { return }
        residentModelTag = tag
        let embedder = environment.embedder
        Task.detached(priority: .utility) {
            if let previous { await LocalModelRuntime.host(for: previous).setIdleUnload(after: 300) }
            await embedder?.setResident(tag != nil)
            guard let tag else { return }
            let host = LocalModelRuntime.host(for: tag)
            await host.setIdleUnload(after: nil)
            await host.warmUp()
            await embedder?.warmUp()
        }
    }

    // MARK: - Prepare

    /// 面板唤出（或用户换了窗口、上一轮结束）时调用：让会话提前读屏幕、预热模型并预填充上下文，
    /// 同时在后台给新增的记忆补算向量。返回读到的上下文摘要。
    func prepareSession(focus: FocusSnapshot? = nil, conversation: UUID = UUID()) async -> TurnContextSummary? {
        if let host = environment.host {
            do {
                return try await host.prepare(session: conversation, focus: focus)
            } catch {
                log.notice("host prepare failed: \(String(describing: type(of: error)), privacy: .public)")
                return nil
            }
        }
        guard let session else { return nil }
        embedPendingMemory()
        return await session.prepare(focus: focus)
    }

    /// 给还没有向量的记忆块补算向量。后台优先级：与对话抢闸门时让对话先走。同一时间只跑一个。
    private func embedPendingMemory() {
        guard embedding == nil, let embedder = environment.embedder,
              embedder.isAvailable, !configuration.recallCategories.isEmpty
        else { return }
        let databaseSource = databaseSource
        let index = environment.memoryIndex
        guard databaseSource != nil || index != nil else { return }
        embedding = Task(priority: .utility) { [weak self] in
            let count: Int
            if let databaseSource {
                count = (try? await databaseSource.embedPending()) ?? 0
            } else if let index {
                _ = try? await index.refresh()
                count = (try? await index.embedPending(using: embedder)) ?? 0
            } else {
                count = 0
            }
            if count > 0 { AmaiLog.logger("assistant").info("embedded \(count) memory chunks") }
            self?.embedding = nil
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
