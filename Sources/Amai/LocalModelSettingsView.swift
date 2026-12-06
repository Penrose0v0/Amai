import AmaiInference
import SwiftUI

/// 「本地模型」这个来源下面的模型列表：记忆模型选"本地模型"时使用。每个模型只列出事实（下载大小、内存占用、
/// 是否超过本机内存），不标"推荐"之类的倾向性标签；未安装的模型可以在这里下载。
/// 本次启动用的模型在启动时确定，改选后重启生效。
struct LocalModelSection: View {
    let model: AppModel

    @State private var installed: Set<String> = []
    @State private var message: String?

    var body: some View {
        Section {
            ForEach(LocalModelCatalog.all) { option in
                row(option)
            }
            if let message {
                Text(message).foregroundStyle(.secondary)
            }
            if model.selectedModelTag != model.modelTag {
                LabeledContent("已选择 \(name(model.selectedModelTag))，重新启动后生效") {
                    Button("立即重启") { model.relaunch() }
                }
            }
        } header: {
            Text("本地模型")
        } footer: {
            Text("本机内存约 \(LocalModelCatalog.machineMemoryGB) GB。模型只在本机运行，屏幕记录与记忆不会离开这台 Mac。")
                .help("Amai 长期在后台运行，模型占用的内存越小，对其他应用的影响越小。下载只连接 Hugging Face。")
        }
        .task(id: model.installedModelsVersion) {
            installed = Set(LocalModelCatalog.all.map(\.tag).filter { LocalInferenceBackend.isInstalled(tag: $0) })
        }
    }

    /// 一行一个模型：左侧单选与名称、资源需求；右侧安装状态或下载操作。点击已安装的行即选用。
    private func row(_ option: LocalModelOption) -> some View {
        let isInstalled = installed.contains(option.tag)
        let isSelected = model.selectedModelTag == option.tag
        return HStack(spacing: 10) {
            Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(option.displayName)
                Text(details(option))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error = model.modelDownloadErrors[option.tag] {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            Spacer()
            action(option, installed: isInstalled)
        }
        .contentShape(Rectangle())
        .onTapGesture { select(option, installed: isInstalled) }
        .help(option.tag)
    }

    /// 资源需求与标记，用一行灰色文字表示。
    private func details(_ option: LocalModelOption) -> String {
        var parts = [String(localized: "下载约 \(option.diskGB) GB"), String(localized: "占约 \(option.memoryGB) GB 内存")]
        if option.memoryGB > LocalModelCatalog.machineMemoryGB { parts[1] += String(localized: "（超过本机内存）") }
        if model.modelTag == option.tag { parts.append(String(localized: "使用中")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func action(_ option: LocalModelOption, installed: Bool) -> some View {
        if let progress = model.modelDownloads[option.tag] {
            HStack(spacing: 6) {
                if let progress {
                    ProgressView(value: progress).frame(width: 80)
                    Text("\(Int(progress * 100))%").font(.caption.monospacedDigit()).frame(width: 32, alignment: .trailing)
                } else {
                    ProgressView().controlSize(.small)
                    Text("准备中").font(.caption).foregroundStyle(.secondary)
                }
                Button("取消") { model.cancelLocalModelDownload(option.tag) }
            }
        } else if installed {
            Text("已安装").foregroundStyle(.secondary)
        } else {
            Button("下载") { model.downloadLocalModel(option.tag) }
                .disabled(model.isMemoryPreview)
        }
    }

    private func select(_ option: LocalModelOption, installed: Bool) {
        guard model.selectedModelTag != option.tag else { return }
        guard installed else {
            message = String(localized: "请先下载 \(option.displayName)。")
            return
        }
        message = model.selectLocalModel(option.tag)
    }

    private func name(_ tag: String) -> String {
        LocalModelCatalog.option(for: tag)?.displayName ?? tag
    }
}
