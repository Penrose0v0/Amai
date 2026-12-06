import SwiftUI

/// 模型页的「记忆生成」：是否用记忆模型把屏幕记录整理成活动记录与长期记忆，以及它现在的状态。
///
/// 引擎是下面「记忆模型」选的来源。选的是云端模型时，开启前要确认发送范围：记忆生成会检索、读取主数据库里的
/// 屏幕记录，L4（凭据、密码管理器）以外的屏幕文字都可能发给它。确认只对这一个模型有效：换了模型要重新确认，
/// 存储层的授权记录随之更换。通常确认在保存模型时一并完成（`MemoryModelSections`）；这里的按钮是给
/// 还没确认就已经在用云端来源的安装（例如从旧版升级后跳过了确认）留的入口。
struct MemoryGenerationSection: View {
    let model: AppModel

    @State private var enabled = false
    @State private var message: String?
    @State private var busy = false
    @State private var confirmCloud = false

    var body: some View {
        Section {
            Toggle("生成活动记录与记忆", isOn: Binding(get: { enabled }, set: { change($0) }))
                .disabled(busy)
            if let state = model.memoryGenerationState {
                LabeledContent("状态", value: Self.label(state))
                if state.enabled, let until = state.processedUntil {
                    LabeledContent("已整理到", value: until.formatted(date: .abbreviated, time: .shortened))
                }
            }
            if let engine = model.memoryGenerationCloudEngine,
               model.memoryGenerationConfiguration.confirmedCloudEngine != engine.principal {
                Text("当前的记忆模型（\(engine.service)）还没有确认发送范围：确认之前不会把屏幕文字发给它，只按屏幕记录写不经模型的占位时间线。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("确认发送范围…") { confirmCloud = true }.disabled(busy)
            }
            if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
        } header: {
            Text("记忆生成")
        } footer: {
            Text("开启后，Amai 大约每 20 分钟用下面的记忆模型把新的屏幕记录整理成活动记录，每天结束后整理成长期记忆。关闭后只保存屏幕记录，不调用任何模型。")
        }
        .onAppear(perform: load)
        .alert("把屏幕文字发给 \(model.memoryGenerationCloudEngine?.service ?? "")？", isPresented: $confirmCloud) {
            Button("取消", role: .cancel) {}
            Button("确认") { confirm() }
        } message: {
            Text(MemoryModelSections.privacyNote(model.consolidationModel))
        }
    }

    static func label(_ state: MemoryGenerationState) -> String {
        guard state.enabled else { return String(localized: "未开启") }
        return switch state.engine {
        case .ready: String(localized: "运行中")
        case .localModelMissing: String(localized: "本地模型还没有下载")
        case .cloudNotConfirmed: String(localized: "等待确认发送范围")
        case .unavailable: String(localized: "记忆模型不可用")
        }
    }

    private func load() {
        enabled = model.memoryGenerationConfiguration.enabled
        message = model.memoryGenerationError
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
