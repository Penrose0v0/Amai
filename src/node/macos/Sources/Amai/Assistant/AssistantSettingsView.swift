import AmaiPerception
import SwiftUI

/// 设置的「助手」页。
struct AssistantSettingsView: View {
    let model: AppModel
    @State private var accessibilityGranted = AccessibilityReader().isTrusted
    @State private var confirmDelete = false
    @State private var message: String?
    @State private var historyMessage: String?

    var body: some View {
        Form {
            if let assistant = model.assistant {
                AgentConnectionSection(agent: assistant.agent, access: assistant.access)
                if assistant.agent.isEnabled, let settings = assistant.agent.settings {
                    AgentBackendSection(agent: assistant.agent, settings: settings)
                    AgentMemorySection(access: assistant.access, agent: assistant.agent, hub: model.remoteHub?.name)
                }
                DeviceControlSections(control: assistant.control, devices: model.devices)
                EmbeddingSettingsSection(model: model)
                shortcuts(assistant)
                privacy
                permissions
                history(assistant)
            } else {
                Text("预览模式下助手不可用。").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                accessibilityGranted = AccessibilityReader().isTrusted
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func shortcuts(_ assistant: AssistantController) -> some View {
        Section {
            Picker("打开对话", selection: Binding(get: { assistant.hotKey }, set: { message = model.setChatHotKey($0) })) {
                ForEach(HotKeyBinding.presets, id: \.self) { Text(verbatim: $0.title).tag($0) }
            }
            if !assistant.hotKeyProblems.isEmpty {
                Text("无法注册 \(assistant.hotKeyProblems.joined(separator: "、"))：可能已被其他应用占用，请换一个组合。")
                    .foregroundStyle(.orange)
            }
            if let message { Text(verbatim: message).foregroundStyle(.secondary) }
        } header: {
            Text("快捷键")
        } footer: {
            Text("在任意应用里选中文字后打开对话，可以翻译、润色、解释，或带着这段文字提问。")
        }
    }

    private var privacy: some View {
        Section {
            Toggle("检查我输入的内容", isOn: Binding(get: { model.screensAssistantInput }, set: { model.setScreensAssistantInput($0) }))
        } header: {
            Text("隐私")
        } footer: {
            Text("开启时，你输入给助手的内容也会先在本机检查：密钥、令牌一类会被替换，含有密码、验证码等字样的行不会发给模型。屏幕上的文字和检索到的记忆无论这里怎么设置都会检查。")
        }
    }

    private var permissions: some View {
        Section {
            LabeledContent("辅助功能") {
                if accessibilityGranted {
                    Text("已授权").foregroundStyle(.secondary)
                } else {
                    Button("授权…") {
                        AccessibilityReader.requestTrust()
                        AccessibilityReader.openSystemSettings()
                    }
                }
            }
        } header: {
            Text("权限")
        } footer: {
            Text("用于读取其他应用的窗口标题和选中的文字，以及在你允许操作这台 Mac 时点击与输入。不监听键盘。没有这项权限时对话仍可使用，但读不到选区。屏幕截图沿用已有的屏幕录制权限和「感知」里的排除名单。")
        }
    }

    private func history(_ assistant: AssistantController) -> some View {
        Section {
            LabeledContent {
                Button("全部删除…", role: .destructive) { confirmDelete = true }
            } label: {
                Text("对话记录")
                if let historyMessage { Text(verbatim: historyMessage) }
            }
        } footer: {
            Text("对话记录保存在 Amai Agent 所在的机器上，包含你的提问、助手的回答和引用的记忆来源，不保存截图和屏幕文字。它不是个人记忆的一部分。")
        }
        .confirmationDialog("删除全部对话记录？", isPresented: $confirmDelete) {
            Button("删除", role: .destructive) {
                Task {
                    do {
                        let left = try await assistant.chat.deleteAllSessions()
                        historyMessage = left == 0 ? String(localized: "已删除") : String(localized: "有 \(left) 段对话没有删除：正在执行，或连接断开了。")
                    } catch {
                        historyMessage = AgentModel.describe(error)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("包括以前的内置助手留下的对话。此操作无法撤销。")
        }
    }
}
