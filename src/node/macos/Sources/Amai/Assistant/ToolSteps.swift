import AmaiAgentClient
import SwiftUI

/// 一轮里用过的工具：执行时逐条显示，结束后收成一行，点开再看。
struct ToolSteps: View {
    let tools: [AgentTool]
    /// 没有得到允许的操作。
    let denied: [String]
    let isRunning: Bool
    @State private var isExpanded = false

    /// 执行时最多显示最近这么多条：面板不大，回答要留得住位置。
    private static let limit = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if isRunning {
                if tools.count > Self.limit {
                    Text("之前还有 \(tools.count - Self.limit) 步").foregroundStyle(.tertiary)
                }
                ForEach(tools.suffix(Self.limit)) { row($0) }
            } else if !tools.isEmpty {
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        Text("用了 \(tools.count) 次工具")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if isExpanded { ForEach(tools) { row($0) } }
            }
            ForEach(Array(denied.enumerated()), id: \.offset) { _, title in
                step("nosign", String(localized: "没有得到允许：\(title)"), color: .orange)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.12), value: isExpanded)
    }

    private func row(_ tool: AgentTool) -> some View {
        HStack(spacing: 6) {
            Group {
                switch tool.status {
                case .pending, .running: ProgressView().controlSize(.mini)
                case .completed: Image(systemName: "checkmark").foregroundStyle(.green)
                case .failed: Image(systemName: "xmark").foregroundStyle(.orange)
                }
            }
            .font(.system(size: 9, weight: .semibold))
            .frame(width: 12)
            let text = Self.describe(tool)
            Text(verbatim: text).lineLimit(1).truncationMode(.middle).help(text)
        }
    }

    private func step(_ symbol: String, _ text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(color).frame(width: 12)
            Text(verbatim: text).lineLimit(2).help(text)
        }
    }

    // MARK: 名称

    /// 给用户看的说法。两套记忆与设备操控的工具有自己的说法，其余用后端给的标题。
    static func describe(_ tool: AgentTool) -> String {
        // 没有写明设备时（只有一台可用时模型常常不写），说法里也不提设备。
        let device = tool.input["device"].flatMap { $0.isEmpty ? nil : $0 }
        func with(_ text: String, _ key: String) -> String {
            guard let value = tool.input[key], !value.isEmpty else { return text }
            return String(localized: "\(text)：\(value)")
        }
        return switch tool.name {
        case "mcp__amai__search_memory": with(String(localized: "检索个人记忆"), "query")
        case "mcp__amai__get_memory": with(String(localized: "读取个人记忆"), "category")
        case "mcp__amai__get_timeline": with(String(localized: "查看活动记录"), "date")
        case "mcp__amai__search_observations": with(String(localized: "检索屏幕历史"), "query")
        case "mcp__amai__get_observation": String(localized: "读取一条屏幕历史")
        case "mcp__amai__get_evidence": String(localized: "查看记忆的依据")
        case "mcp__amai__list_devices": String(localized: "查看可以操作的设备")
        case "mcp__amai__get_current_context":
            device.map { String(localized: "读取「\($0)」当前的窗口") } ?? String(localized: "读取当前的窗口")
        case "mcp__amai__get_current_screen":
            device.map { String(localized: "查看「\($0)」的屏幕") } ?? String(localized: "查看屏幕")
        case "mcp__amai__open_on_device":
            on(device, String(localized: "打开 \(["path", "url", "application"].compactMap { tool.input[$0] }.first { !$0.isEmpty } ?? "")"))
        case "mcp__amai__run_command": on(device, String(localized: "运行 \(tool.input["command"] ?? "")"))
        case "mcp__amai__control_screen": on(device, control(tool.input["action"] ?? ""))
        case "mcp__amai-agent__memory_search": with(String(localized: "检索 Agent 的记忆"), "query")
        case "mcp__amai-agent__memory_write": with(String(localized: "记住"), "text")
        case "mcp__amai-agent__memory_update": with(String(localized: "更新 Agent 的记忆"), "text")
        case "mcp__amai-agent__memory_delete": String(localized: "删除一条 Agent 的记忆")
        case "mcp__amai-agent__session_history": String(localized: "查看以前的对话")
        default: tool.title.isEmpty ? tool.name : tool.title
        }
    }

    private static func on(_ device: String?, _ operation: String) -> String {
        device.map { String(localized: "在「\($0)」上\(operation)") } ?? operation
    }

    private static func control(_ action: String) -> String {
        switch action {
        case "click": String(localized: "点击")
        case "double_click": String(localized: "双击")
        case "right_click": String(localized: "右键点击")
        case "scroll": String(localized: "滚动")
        case "type": String(localized: "输入文字")
        case "key": String(localized: "按键")
        default: action
        }
    }
}
