import SwiftUI

/// 模型页的「记忆生成（实验）」：新的记忆生成 Agent 的开关（重构 P5 影子模式，默认关闭）。
///
/// 引擎沿用上面「记忆整理」选的模型。选的是云端模型时，开启前要确认发送范围：这个 Agent 会检索、读取主数据库里的
/// 感知数据，L4（凭据、密码管理器）以外的屏幕文字都可能发给它——比记忆整理（只发记忆相关的文本）多得多。
/// 确认只对这一个模型有效：换了模型要重新确认，存储层的授权记录随之更换。
struct MemoryGenerationSection: View {
    let model: AppModel

    @State private var enabled = false
    @State private var message: String?
    @State private var busy = false
    @State private var confirmCloud = false
    @State private var lastRun: String?

    var body: some View {
        Section {
            Toggle("开启新的记忆生成（影子模式）", isOn: Binding(get: { enabled }, set: { change($0) }))
                .disabled(busy)
            if let engine = model.memoryGenerationCloudEngine {
                LabeledContent("引擎", value: engine.service)
                if model.memoryGenerationConfiguration.confirmedCloudEngine == engine.principal {
                    Text("已确认发送范围。").foregroundStyle(.secondary)
                } else {
                    Text("这个云端模型还没有确认发送范围：确认之前不会把屏幕文字发给它，只按屏幕记录写无模型的占位时间线。")
                        .foregroundStyle(.secondary)
                    Button("确认发送范围…") { confirmCloud = true }.disabled(busy)
                }
            } else {
                LabeledContent("引擎", value: model.consolidationModelLabel)
            }
            if let lastRun { LabeledContent("最近一次", value: lastRun) }
            if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
        } header: {
            Text("记忆生成（实验）")
        } footer: {
            Text("由 Agent 读取主数据库里的感知数据，写下活动记录与长期记忆。切换之前现有的 Markdown 记忆仍是准的，这里的结果只保存在主数据库里用来对照，不会改动记忆文件。引擎沿用「记忆整理」选的模型；选择云端引擎后，L4（密码、密钥、密码管理器）以外的屏幕文字可能发给它。没有可用的模型时，只按屏幕记录写无模型的占位时间线。")
        }
        .onAppear(perform: load)
        .alert("把屏幕文字发给云端引擎？", isPresented: $confirmCloud) {
            Button("取消", role: .cancel) {}
            Button("确认") { confirm() }
        } message: {
            Text("记忆生成会检索并读取感知数据：除 L4（密码、密钥、密码管理器的内容）之外，屏幕上的文字、窗口标题与应用名都可能发送给 \(model.memoryGenerationCloudEngine?.service ?? "")。截图只有在「隐私」里允许把图像发给云端引擎时才会发送。随时可以在这里关闭，或改回本机模型。")
        }
    }

    private func load() {
        enabled = model.memoryGenerationConfiguration.enabled
        message = model.memoryGenerationError
        Task {
            guard let status = await model.memoryGenerationStatus(), let at = status.lastRunAt else { return }
            lastRun = String(localized: "\(at.formatted(date: .abbreviated, time: .shortened))，Agent \(status.agentRuns) 次、占位时间线 \(status.fallbackRuns) 次，连续失败 \(status.consecutiveFailures) 次")
        }
    }

    private func change(_ value: Bool) {
        enabled = value
        busy = true
        Task {
            message = await model.applyMemoryGeneration(enabled: value)
            enabled = model.memoryGenerationConfiguration.enabled
            busy = false
        }
    }

    private func confirm() {
        guard let engine = model.memoryGenerationCloudEngine else { return }
        busy = true
        Task {
            message = await model.applyMemoryGeneration(enabled: enabled, confirmCloudEngine: engine.principal)
                ?? String(localized: "已确认：\(engine.service)")
            busy = false
        }
    }
}
