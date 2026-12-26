import AmaiCore
import Carbon.HIToolbox
import Foundation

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

/// `config.json` 的 `assistant` 段：这台设备上的快捷键。用哪个 Agent 在 App 的偏好里（`AgentModel`），它能读什么在 Hub 的授权表里。
/// 以前的内置助手的设置（模型、访问授权）也写在这一段里，读取时忽略。
struct AssistantConfiguration: Codable, Equatable {
    var chatHotKey = HotKeyBinding.chatDefault

    static let `default` = AssistantConfiguration()
}

extension AssistantConfiguration {
    /// 缺字段补默认值。
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let hotKey = try? c.decodeIfPresent(HotKeyBinding.self, forKey: .chatHotKey) { chatHotKey = hotKey }
    }
}
