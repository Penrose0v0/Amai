import AmaiModels
import AmaiCore
import Carbon.HIToolbox
import Foundation

/// 助手模型的选择：与记忆模型同一套来源（API Key 或 OpenAI 兼容的模型服务、ChatGPT 订阅、Claude Code），
/// 账户（API Key、ChatGPT 登录）在 Hub 上，与记忆模型共用，不为助手另建一套。
/// 旧配置里的 `localModelTag`（内置的本地模型，已经移除）读取时忽略。
struct AssistantModelChoice: Codable, Equatable {
    var source: ConsolidationModelConfiguration

    /// 内容会离开 Hub 所在的机器（使用前要确认发送范围）。
    var isCloud: Bool { source.sendsDataOffDevice }

    /// 设置与聊天面板中显示的名称。
    var label: String { ConsolidationModelFactory.label(source) }

    init(source: ConsolidationModelConfiguration) {
        self.source = source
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
///   本机与云端模型用同一份。现在的值在 Hub 的授权表里（`AppModel.assistantAccess`），由 Hub 的存储层执行；配置文件里的只是
///   Hub 上还没有设定过时的初始值（新安装的缺省、旧版的设置），之后不再更新。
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

    /// 是否有任何内容会离开 Hub 所在的机器。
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
