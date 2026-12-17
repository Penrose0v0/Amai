import AmaiCloud
import AmaiCore
import AmaiInference
import AmaiMemory
import AmaiStore
import Carbon.HIToolbox
import Foundation

/// 一个模型的选择：本地 MLX 模型，或云端的某种来源。
/// 云端部分直接复用记忆整理的配置结构（来源、Provider、模型名），API Key 与登录状态也共用同一份钥匙串条目，
/// 不为助手另建一套账户设置。
struct AssistantModelChoice: Codable, Equatable {
    /// `mode == .local` 时使用 `localModelTag`；其余取值的含义与记忆整理相同。
    var source: ConsolidationModelConfiguration
    var localModelTag: String

    static func local(_ tag: String) -> AssistantModelChoice {
        AssistantModelChoice(source: ConsolidationModelConfiguration(), localModelTag: tag)
    }

    var isCloud: Bool { source.mode.isCloud }

    /// 设置与聊天面板中显示的名称。
    var label: String {
        if source.mode == .local {
            return LocalModelCatalog.option(for: localModelTag)?.displayName ?? localModelTag
        }
        return ConsolidationModelFactory.label(source, localIdentifier: "")
    }

    private enum CodingKeys: String, CodingKey { case source, localModelTag }

    init(source: ConsolidationModelConfiguration, localModelTag: String) {
        self.source = source
        self.localModelTag = localModelTag
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decodeIfPresent(ConsolidationModelConfiguration.self, forKey: .source) ?? .default
        localModelTag = try c.decodeIfPresent(String.self, forKey: .localModelTag) ?? LocalInferenceBackend.defaultModelTag
    }
}

/// 全局快捷键。
struct HotKeyBinding: Codable, Equatable, Hashable {
    var keyCode: UInt32
    /// Carbon 修饰键位掩码（cmdKey / shiftKey / optionKey / controlKey）。
    var modifiers: UInt32

    /// 正式安装是 ⌘⇧Space。开发变体（`AmaiInstance.dev`）缺省用 ⌃⌥Space：两个实例同时运行时不争同一个全局快捷键
    ///（后注册的那个会失败）。只影响没有写过 `chatHotKey` 的配置；开发变体的配置文件在它自己的数据根目录里。
    static let chatDefault = HotKeyBinding.chatDefault(for: AmaiInstance.current)

    static func chatDefault(for instance: AmaiInstance) -> HotKeyBinding {
        instance.isOfficial
            ? HotKeyBinding(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | shiftKey))
            : HotKeyBinding(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey))
    }

    /// 设置中可选的组合。不提供任意录制：少数几个不与系统冲突的组合足够，且不会被误设成常用按键。
    static let presets: [HotKeyBinding] = [
        HotKeyBinding(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | shiftKey)),
        HotKeyBinding(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey)),
        HotKeyBinding(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)),
        HotKeyBinding(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey)),
        HotKeyBinding(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(controlKey | optionKey)),
        HotKeyBinding(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(controlKey | optionKey)),
    ]

    var title: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        switch Int(keyCode) {
        case kVK_Space: text += "Space"
        case kVK_ANSI_A: text += "A"
        case kVK_ANSI_E: text += "E"
        case kVK_ANSI_T: text += "T"
        default: text += "#\(keyCode)"
        }
        return text
    }
}

/// `config.json` 的 `assistant` 段。
///
/// - Agent 模型没有默认值：用户在引导或设置里选定之前，助手不可用，也不会加载任何模型；
/// - `memoryAccess` 是助手的访问授权：每个范围（六个记忆主题、活动记录、屏幕历史）一个等级上限，没有上限即禁止访问。
///   本地与云端模型用同一份；启动与保存时写进主数据库的授权表，由存储层执行（`AssistantAccess`）。
///   旧版的 `memoryCategories`（按分区勾选）在读取时迁移：勾选的开放到 L1，不勾的禁止访问；
/// - `cloudAcknowledged`：用户已确认过"选用云端模型会把对话内容、屏幕上下文和检索到的记忆发给该服务"。
///   确认在选择云端模型时进行一次，之后的每次调用不再询问；发送范围变大时重新确认。
struct AssistantConfiguration: Codable, Equatable {
    var agent: AssistantModelChoice?
    var memoryAccess: AssistantAccess
    var cloudAcknowledged: Bool
    var chatHotKey: HotKeyBinding
    /// 你输入给助手的内容是否也经过本地的 L4 检测（凭据替换、"绝不发给云端"的行换成说明）。默认开启（2026-11-27 确认）。
    /// 只针对用户亲手输入的内容；屏幕上下文与检索到的记忆始终经过检测，不受这个开关影响。
    var screenUserInput: Bool

    static let `default` = AssistantConfiguration(
        agent: nil, memoryAccess: .default, cloudAcknowledged: false,
        chatHotKey: .chatDefault, screenUserInput: true
    )

    init(
        agent: AssistantModelChoice?, memoryAccess: AssistantAccess,
        cloudAcknowledged: Bool, chatHotKey: HotKeyBinding, screenUserInput: Bool = true
    ) {
        self.agent = agent
        self.memoryAccess = memoryAccess
        self.cloudAcknowledged = cloudAcknowledged
        self.chatHotKey = chatHotKey
        self.screenUserInput = screenUserInput
    }

    /// 检索时可以跳过的部分：有授权的记忆主题，加上（活动记录有授权时）每日记录。权限本身由存储层执行。
    var recallCategories: Set<MemoryCategory> {
        var categories = Set(memoryAccess.memoryCategories.compactMap(MemoryCategory.init(rawValue:)))
        if memoryAccess.grantsActivity { categories.insert(.daily) }
        return categories
    }

    /// 没有主数据库时（隔离预览）读 Markdown 记忆目录用：Markdown 没有隐私等级，只能按主题过滤。
    var markdownAccess: MemoryAccess { MemoryAccess(categories: recallCategories) }

    /// 是否有任何内容会离开本机。
    var usesCloud: Bool { agent?.isCloud == true }

    private enum CodingKeys: String, CodingKey {
        case agent, memoryAccess, memoryCategories, cloudAcknowledged, chatHotKey, screenUserInput
    }

    /// 缺字段补默认值；不认识的范围与等级忽略。
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        agent = try? c.decodeIfPresent(AssistantModelChoice.self, forKey: .agent)
        if let access = try? c.decodeIfPresent(AssistantAccess.self, forKey: .memoryAccess) {
            memoryAccess = access
        } else if let names = try? c.decodeIfPresent([String].self, forKey: .memoryCategories) {
            memoryAccess = .migrating(legacyCategories: names)
        } else {
            memoryAccess = d.memoryAccess
        }
        cloudAcknowledged = (try? c.decodeIfPresent(Bool.self, forKey: .cloudAcknowledged)) ?? false
        chatHotKey = (try? c.decodeIfPresent(HotKeyBinding.self, forKey: .chatHotKey)) ?? d.chatHotKey
        screenUserInput = (try? c.decodeIfPresent(Bool.self, forKey: .screenUserInput)) ?? d.screenUserInput
    }

    /// 只写新格式：旧的 `memoryCategories` 不再写回（App 启动时按当前格式重写配置文件，迁移的结果就此保存下来）。
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(agent, forKey: .agent)
        try c.encode(memoryAccess, forKey: .memoryAccess)
        try c.encode(cloudAcknowledged, forKey: .cloudAcknowledged)
        try c.encode(chatHotKey, forKey: .chatHotKey)
        try c.encode(screenUserInput, forKey: .screenUserInput)
    }
}

/// 把模型选择变成可用的 `ChatModel`。
enum AssistantModelFactory {
    struct Context {
        let keychain: KeychainStore
        let chatGPT: ChatGPTSession
        let claudeWorkdir: URL
    }

    static func make(_ choice: AssistantModelChoice, context: Context) -> Result<any ChatModel, CloudError> {
        if choice.source.mode == .local {
            guard LocalInferenceBackend.isInstalled(tag: choice.localModelTag) else {
                return .failure(.local(String(localized: "本地模型尚未下载：\(choice.label)")))
            }
            return .success(MLXChatModel(modelTag: choice.localModelTag))
        }
        // 云端客户端的构建与记忆模型共用一个工厂。
        let consolidation = ConsolidationModelContext(
            keychain: context.keychain, chatGPT: context.chatGPT, claudeWorkdir: context.claudeWorkdir
        )
        switch ConsolidationModelFactory.client(choice.source, context: consolidation) {
        case .success(let client):
            guard let model = client as? any ChatModel else {
                return .failure(.local(String(localized: "这个模型来源不支持对话")))
            }
            return .success(model)
        case .failure(let error):
            return .failure(error)
        }
    }
}
