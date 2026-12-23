import AmaiCore
import AmaiModels
import SwiftUI
import UniformTypeIdentifiers

// 记忆页与活动页共用的小组件：操作结果的提示、证据列表、导出。

/// 操作失败的说明或成功后的提示。
struct MemoryActionMessage: View {
    let error: MemoryUIError?
    let notice: String?

    var body: some View {
        if let error {
            Label(error.message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else if let notice {
            Label(notice, systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 读取失败的整页说明。与空状态分开：数据库不可用时不能让用户以为数据没了。
struct MemoryFailureView: View {
    let title: String
    let error: MemoryUIError
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: error == .storeDisabled ? "pause.circle" : "exclamationmark.triangle")
        } description: {
            Text(error.message)
        } actions: {
            if error != .storeDisabled { Button("重试", action: retry) }
        }
    }
}

/// 一行"标签：内容"。
struct MemoryFactRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 88, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }
}

/// 等级：标签（可调整时是菜单）、由来，以及一句"这个等级会开放给谁"。
/// 怎么调、调了之后会怎样，写在悬停提示里：每次打开详情都读一遍那段话没有必要。
struct DerivedPrivacyRow: View {
    let level: PrivacyLevel?
    let basis: PrivacyBasis?
    let editable: Bool
    let onSelect: (PrivacyLevel) -> Void

    var body: some View {
        MemoryFactRow(label: String(localized: "隐私等级")) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    if editable {
                        PrivacyLevelMenu(level: level, disabled: false, onSelect: onSelect)
                            .help("你可以调高或调低。你设定的等级不会再随来源变化；L4 表示绝不发给云端模型，只有你能设定。")
                    } else {
                        PrivacyLevelBadge(level: level)
                    }
                    if let text = MemoryLabels.privacyBasis(basis, level: level) {
                        Text(text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help(PrivacyLabels.classifyingModel(basis) ?? text)
                    }
                }
                Text(PrivacyLabels.audience(level))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 一条活动涉及的类别：活动记录对 Agent 开放时，还要它涉及的每个类别都开放（ADR-0024）。
/// 由模型在 Agent 第一次读到之前判断，也可以手动设定；设定不需要模型。
struct ActivityTopicsRow: View {
    let topics: ActivityTopics?
    let editable: Bool
    /// 新的类别；nil 表示回到自动判断。
    let onChange: ([String]?) -> Void

    var body: some View {
        MemoryFactRow(label: String(localized: "涉及类别")) {
            VStack(alignment: .leading, spacing: 4) {
                if editable {
                    Menu {
                        ForEach(MemoryCategory.topicNames, id: \.self) { name in
                            Toggle(MemoryLabels.categoryName(name), isOn: Binding(
                                get: { chosen.contains(name) }, set: { onChange(Self.toggled(name, on: $0, in: chosen)) }
                            ))
                        }
                        Divider()
                        Button("不涉及个人信息") { onChange([]) }
                        Button("恢复自动判断") { onChange(nil) }
                            .disabled(topics?.byUser != true)
                    } label: {
                        Text(Self.summary(topics))
                    }
                    .fixedSize()
                    .help("外部 Agent 和助手要读到这条活动，这里的每个类别都得对它开放。你设定之后，它不再自动变化。")
                } else {
                    Text(Self.summary(topics))
                }
                Text(Self.note(topics))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var chosen: [String] { topics?.categories ?? [] }

    /// 勾选或取消一个类别之后的列表，按固定的顺序。
    static func toggled(_ name: String, on: Bool, in chosen: [String]) -> [String] {
        MemoryCategory.topicNames.filter { $0 == name ? on : chosen.contains($0) }
    }

    static func summary(_ topics: ActivityTopics?) -> String {
        guard let topics else { return String(localized: "尚未判断") }
        if topics.categories.isEmpty { return String(localized: "不涉及个人信息") }
        return topics.categories.map(MemoryLabels.categoryName).formatted(.list(type: .and))
    }

    static func note(_ topics: ActivityTopics?) -> String {
        guard let topics else {
            return String(localized: "只有开放了全部类别的 Agent 能读到。其他 Agent 第一次读到之前，由记忆模型判断。")
        }
        return topics.byUser ? String(localized: "由你设定") : String(localized: "由模型判断")
    }
}

/// 证据：活动与感知数据。失效的关联标明"来源已删除 / 已过期"；有效的可以跳过去。
struct EvidenceSection: View {
    let phase: EvidencePhase
    let canOpen: Bool
    /// 人物页自己有一节的标题，不需要这里再写一遍"证据"。
    var showsTitle = true
    let open: (EvidenceItem) -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsTitle { InspectorHeading(String(localized: "证据")) }
            switch phase {
            case .none:
                EmptyView()
            case .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                Text("证据没有读出来：\(error.message)")
                    .font(.callout)
                    .foregroundStyle(.orange)
            case .loaded(let items, let hidden):
                if items.isEmpty {
                    Text("没有记录来源关联。从旧的 Markdown 记忆导入的条目只有来源日期。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(items) { item in
                    row(item)
                }
                if hidden > 0 {
                    Text("另有 \(hidden) 条证据没有显示。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ item: EvidenceItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(MemoryLabels.targetKind(item.link.target))
                        .font(.caption.weight(.medium))
                    Text(MemoryLabels.linkRole(item.link.role))
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                    if let state = MemoryLabels.linkState(item.link.state) {
                        Text(state)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }
                description(item)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if canOpen, item.destination != nil {
                Button("查看") { open(item) }
                    .buttonStyle(.link)
                    .help("跳到这条证据")
            }
        }
    }

    @ViewBuilder
    private func description(_ item: EvidenceItem) -> some View {
        switch item.description {
        case .activity(let record)?:
            Text(record.title.isEmpty ? String(localized: "（没有标题）") : record.title)
                .font(.callout)
            Text(ActivityText.timeRange(record, locale: locale))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        case .observation(let observation)?:
            Text(Self.observationTitle(observation.appName, observation.windowTitle))
                .font(.callout)
            Text(observation.wallTime.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if !observation.excerpt.isEmpty {
                Text(observation.excerpt)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        case .block(let block)?:
            Text(block.text)
                .font(.callout)
                .lineLimit(3)
            if let time = block.wallTime {
                Text(verbatim: "\(Self.observationTitle(block.appName, block.windowTitle)) · \(time.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("这段文字已经不在任何一条屏幕记录里。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case nil:
            if item.link.state == .valid {
                Text("找不到这条证据，它可能刚被删除。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(item.link.state == .sourceDeleted
                     ? String(localized: "它依据的内容已被你删除，这里只留下了关联的记录。")
                     : String(localized: "它依据的内容已超过保留期限，这里只留下了关联的记录。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func observationTitle(_ app: String?, _ title: String?) -> String {
        let name = (app?.isEmpty == false ? app : nil) ?? String(localized: "未知应用")
        if let title, !title.isEmpty { return "\(name) — \(title)" }
        return name
    }
}

// MARK: - 导出

enum MemoryExportFormat: Sendable {
    case markdown, json
}

/// "更多"菜单里的两个导出项。选了之后由 `memoryExport(_:request:)` 接手：选目录、导出、显示结果。
struct MemoryExportButtons: View {
    let request: (MemoryExportFormat) -> Void

    var body: some View {
        Button("导出为 Markdown…") { request(.markdown) }
        Button("导出为 JSON…") { request(.json) }
    }
}

/// 导出的流程：选目录，再导出 Markdown 或 JSON；结果在弹出的面板里显示。导出只写本地文件，不会发送到任何地方。
private struct MemoryExportPresenter: ViewModifier {
    @Bindable var model: MemoryExportModel
    @Binding var request: MemoryExportFormat?
    @State private var format: MemoryExportFormat?
    @State private var choosing = false

    func body(content: Content) -> some View {
        content
            .onChange(of: request) {
                guard let requested = request else { return }
                request = nil
                guard !model.isExporting else { return }
                format = requested
                choosing = true
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
                guard case .success(let url) = result, let format else { return }
                Task {
                    switch format {
                    case .markdown: await model.exportMarkdown(to: url)
                    case .json: await model.exportJSON(to: url)
                    }
                }
            }
            .sheet(isPresented: Binding(get: { model.phase != .idle }, set: { if !$0 { model.reset() } })) {
                MemoryExportResultView(model: model)
            }
    }
}

extension View {
    func memoryExport(_ model: MemoryExportModel, request: Binding<MemoryExportFormat?>) -> some View {
        modifier(MemoryExportPresenter(model: model, request: request))
    }
}

/// 导出的结果：写了哪些文件、哪些没有覆盖（冲突）以及原因。
struct MemoryExportResultView: View {
    @Bindable var model: MemoryExportModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.phase {
            case .idle:
                EmptyView()
            case .exporting:
                ProgressView("正在导出…")
            case .failed(let error):
                Text("导出没有完成").font(.headline)
                Text(error.message).fixedSize(horizontal: false, vertical: true)
            case .json(let report):
                Text("已导出为 JSON").font(.headline)
                Text("\(report.memories) 条记忆、\(report.activities) 条活动、\(report.notes) 条笔记")
                Text(report.file.path)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Text("文件里有每一条的隐私等级与来源标识，不含屏幕记录的原文。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .markdown(let report, let directory):
                markdown(report, directory: directory)
            }
            if model.isPreview, model.phase != .idle {
                Text("导出的是导入后的预览；切换之前，你的记忆仍以 Markdown 记忆目录为准。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("完成") { model.reset() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isExporting)
            }
        }
        .padding(20)
        .frame(width: 520, alignment: .leading)
    }

    @ViewBuilder
    private func markdown(_ report: ExportReport, directory: URL) -> some View {
        Text("已导出为 Markdown").font(.headline)
        Text("\(report.memories) 条记忆、\(report.activities) 条活动、\(report.notes) 条笔记")
        Text(directory.path)
            .font(.caption.monospaced())
            .textSelection(.enabled)
        Text("新写入或更新 \(report.written.count) 个文件，\(report.unchanged.count) 个文件内容没有变化。")
            .font(.callout)
        if !report.replaced.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("已替换 \(report.replaced.count) 个文件，原来的版本另存在：").font(.callout)
                ForEach(report.replaced, id: \.path) { replacement in
                    Text(verbatim: "\(replacement.path) → \(replacement.userCopy.lastPathComponent)")
                        .font(.caption.monospaced())
                }
            }
        }
        if !report.conflicts.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("有 \(report.conflicts.count) 个文件没有覆盖：").font(.callout.weight(.medium))
                ForEach(report.conflicts, id: \.path) { conflict in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(conflict.path).font(.caption.monospaced())
                        Text(Self.reason(conflict.reason))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("这次要写的内容放在导出文件夹的 .conflicts 里，可以先比较两个版本。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if report.conflicts.contains(where: { $0.reason != .unreadable }) {
                    Button("替换这些文件（先另存原来的版本）") { Task { await model.replaceConflicts() } }
                }
            }
        }
        if !report.suppressedBlocks.isEmpty {
            Text("有 \(report.suppressedBlocks.count) 个文件只写了你的手写内容：其中的区块标记或代码块没有合上，加上 Amai 整理的部分会改变整个文件的读法。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func reason(_ reason: ExportReport.Conflict.Reason) -> String {
        switch reason {
        case .modifiedExternally: String(localized: "上次导出之后，这个文件在别处被修改过。")
        case .notCreatedByExport: String(localized: "那里已经有一个不是由导出生成的同名文件。")
        case .unreadable: String(localized: "那里的文件读不出来。")
        }
    }
}
