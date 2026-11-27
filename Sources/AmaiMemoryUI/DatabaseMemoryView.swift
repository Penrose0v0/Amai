import AmaiCore
import AmaiStore
import SwiftUI

/// 记忆页：主数据库里的长期记忆。按分区与小节浏览有效记忆，关键词检索；详情里有文字、来源日期、结构化字段、
/// 隐私等级与由来、是否受用户保护、证据与历史版本；可以新建、编辑、确认、撤下、删除、调整等级。
///
/// 切换之前（`MemoryPageModel.isReadOnly`）只能预览：顶部有说明，编辑类按钮不可用。
/// 所有状态与操作都在 `MemoryPageModel` 里，这里只负责呈现。
public struct DatabaseMemoryView: View {
    @Bindable var model: MemoryPageModel

    public init(model: MemoryPageModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            if model.isReadOnly {
                MemoryPreviewBanner()
                Divider()
            }
            MemoryFilterBar(model: model)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 640, minHeight: 420)
        .task { await model.refreshIfNeeded() }
        .sheet(isPresented: Binding(get: { model.editor != nil }, set: { if !$0 { model.cancelEditor() } })) {
            MemoryEditorView(model: model)
        }
        .confirmationDialog(
            "删除这条记忆？",
            isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.cancelDeletion() } }),
            presenting: model.pendingDeletion
        ) { _ in
            Button("删除", role: .destructive) { Task { await model.confirmDeletion() } }
            Button("取消", role: .cancel) { model.cancelDeletion() }
        } message: { prompt in
            Text(prompt.message)
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .failed(let error) = model.phase {
            MemoryFailureView(title: String(localized: "无法读取记忆"), error: error) { Task { await model.load() } }
        } else if model.phase == .loaded || !model.memories.isEmpty {
            HSplitView {
                MemoryList(model: model)
                    .frame(minWidth: 260, idealWidth: 320, maxWidth: 460)
                MemoryDetailPane(model: model)
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ProgressView("正在读取记忆…")
        }
    }
}

// MARK: - 检索条件

struct MemoryFilterBar: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        HStack(spacing: 8) {
            Picker("分区", selection: Binding(get: { model.category ?? "" }, set: { value in
                Task { await model.show(category: value.isEmpty ? nil : value) }
            })) {
                Text("全部分区").tag("")
                Divider()
                ForEach(MemoryLabels.categories, id: \.self) { category in
                    Label(MemoryLabels.categoryName(category), systemImage: MemoryLabels.categorySymbol(category)).tag(category)
                }
            }
            .labelsHidden()
            .fixedSize()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索记忆", text: $model.keywords)
                    .textFieldStyle(.plain)
                    .frame(minWidth: 120)
                    .onSubmit { Task { await model.load() } }
                if !model.keywords.isEmpty {
                    Button {
                        model.keywords = ""
                        Task { await model.load() }
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("清除关键词")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))

            if model.phase == .loading { ProgressView().controlSize(.small) }
            Spacer()
            Button {
                model.beginCreate()
            } label: {
                Label("新建记忆", systemImage: "plus")
            }
            .disabled(model.isReadOnly)
            .help(model.isReadOnly ? MemoryLabels.previewDetail : String(localized: "写一条你自己的记忆"))
            MemoryExportMenu(model: model.export)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - 列表

struct MemoryList: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        if model.memories.isEmpty {
            ContentUnavailableView {
                Label(model.submittedKeywords.isEmpty ? String(localized: "这里还没有记忆") : String(localized: "没有找到符合条件的记忆"),
                      systemImage: "tray")
            } description: {
                Text(model.submittedKeywords.isEmpty
                     ? String(localized: "Amai 整理出的长期记忆与你自己写下的记忆会按小节显示在这里。")
                     : String(localized: "可以换一个关键词，或者切换到全部分区。"))
            }
        } else {
            List(selection: Binding(get: { model.selection }, set: { id in Task { await model.select(id) } })) {
                ForEach(model.sections) { group in
                    Section {
                        ForEach(group.memories) { record in
                            MemoryRow(record: record).tag(record.id)
                        }
                    } header: {
                        Text(Self.header(group, showsCategory: model.category == nil))
                    }
                }
                footer
            }
            .listStyle(.inset)
        }
    }

    @ViewBuilder
    private var footer: some View {
        if model.isLoadingMore {
            ProgressView().controlSize(.small)
        } else if model.hasMore {
            Button("加载更多") { Task { await model.loadMore() } }
                .buttonStyle(.link)
        } else {
            Text("共 \(model.memories.count) 条")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    static func header(_ group: MemorySectionGroup, showsCategory: Bool) -> String {
        let section = group.section ?? String(localized: "未分小节")
        return showsCategory ? "\(MemoryLabels.categoryName(group.category)) · \(section)" : section
    }
}

struct MemoryRow: View {
    let record: MemoryRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(record.text)
                .font(.callout)
                .lineLimit(3)
            HStack(spacing: 6) {
                PrivacyLevelBadge(level: record.privacyLevel)
                if record.isUserProtected {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help(String(localized: "受你的保护"))
                }
                if let day = record.sourceDays.last {
                    Text(day)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 详情

struct MemoryDetailPane: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        switch model.detail {
        case .none:
            ContentUnavailableView {
                Label("选择一条记忆", systemImage: "brain")
            } description: {
                Text("在左侧选择一条，查看它的来源、隐私等级、证据与历史版本。")
            }
        case .loading:
            ProgressView()
        case .missing:
            ContentUnavailableView {
                Label("这条记忆已不存在", systemImage: "trash")
            } description: {
                Text("它可能刚被删除。")
            }
        case .failed(let error):
            ContentUnavailableView {
                Label("无法读取这条记忆", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.message)
            }
        case .loaded(let record):
            MemoryDetailView(model: model, record: record)
        }
    }
}

struct MemoryDetailView: View {
    @Bindable var model: MemoryPageModel
    let record: MemoryRecord
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(record.text)
                    .font(.title3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                actions
                MemoryActionMessage(error: model.actionError, notice: model.notice)
                facts
                protection
                Divider()
                EvidenceSection(phase: model.evidence, canOpen: model.canOpenEvidence) { model.open($0) }
                Divider()
                history
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("编辑") { model.beginEdit() }
                .disabled(!editable || record.status != .active)
            Button("确认") { Task { await model.confirmSelected() } }
                .disabled(!editable || record.status != .active || record.confirmedAt != nil)
                .help("确认这条记忆是对的。确认过的记忆，Amai 不会自动改写、合并、撤下或删除。")
            Button("撤下") { Task { await model.retireSelected() } }
                .disabled(!editable || record.status != .active)
                .help("这条记忆不再有效：不再出现在记忆里，历史版本保留。")
            Button("删除…", role: .destructive) { Task { await model.requestDeleteSelected() } }
                .disabled(!editable)
            if model.isWorking { ProgressView().controlSize(.small) }
        }
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 8) {
            MemoryFactRow(label: String(localized: "分区")) {
                Text("\(MemoryLabels.categoryName(record.category)) · \(record.section ?? String(localized: "未分小节"))")
            }
            MemoryFactRow(label: String(localized: "状态")) {
                Text(MemoryLabels.status(record.status))
            }
            MemoryFactRow(label: String(localized: "来源日期")) {
                Text(record.sourceDays.isEmpty ? String(localized: "没有记录") : record.sourceDays.joined(separator: "、"))
                    .textSelection(.enabled)
            }
            if !record.attributes.isEmpty {
                MemoryFactRow(label: String(localized: "结构化字段")) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(record.attributes.keys.sorted(), id: \.self) { key in
                            Text("\(key)：\(record.attributes[key] ?? "")").textSelection(.enabled)
                        }
                    }
                }
            }
            MemoryFactRow(label: String(localized: "由来")) {
                Text(MemoryLabels.origin(record.origin))
            }
            MemoryFactRow(label: String(localized: "更新于")) {
                Text(record.updatedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)))
            }
            DerivedPrivacyRow(level: record.privacyLevel, basis: record.privacyBasis, editable: editable) { level in
                Task { await model.setLevel(level) }
            }
        }
    }

    @ViewBuilder
    private var protection: some View {
        let reasons = MemoryLabels.protectionReasons(record)
        if reasons.isEmpty {
            Text("这条记忆由 Amai 整理，之后的整理可以改写、合并或撤下它。你编辑或确认之后，它就受你的保护。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Label {
                Text("受你的保护（\(reasons.joined(separator: "、"))）：Amai 不会自动改写、合并、撤下或删除它。")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "lock.fill")
            }
            .font(.callout)
        }
    }

    @ViewBuilder
    private var history: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("历史版本").font(.headline)
                Spacer()
                if model.revisions == .hidden {
                    Button("查看历史版本") { Task { await model.showRevisions() } }
                        .buttonStyle(.link)
                } else {
                    Button("收起") { model.hideRevisions() }
                        .buttonStyle(.link)
                }
            }
            switch model.revisions {
            case .hidden:
                Text("每次修改都会留下修改前的版本，只有你能查看。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .loading:
                ProgressView().controlSize(.small)
            case .failed(let error):
                Text("历史版本没有读出来：\(error.message)")
                    .font(.callout)
                    .foregroundStyle(.orange)
            case .loaded(let revisions):
                if revisions.isEmpty {
                    Text("这条记忆还没有被修改过。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(revisions.enumerated().reversed()), id: \.offset) { _, revision in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(revision.text)
                                .font(.callout)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(Self.revisionCaption(revision, locale: locale))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                }
            }
        }
    }

    /// "某时由谁替换掉的"：历史版本记下的是修改之前的内容，时间与写入者是把它替换掉的那次修改。
    static func revisionCaption(_ revision: MemoryRevision, locale: Locale) -> String {
        let time = revision.changedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
        let author = MemoryLabels.origin(revision.changedBy)
        let section = revision.section ?? String(localized: "未分小节")
        return String(localized: "\(time) 被替换（\(author)）· 当时在「\(section)」· \(MemoryLabels.status(revision.status))")
    }
}

// MARK: - 编辑

/// 新建或编辑一条记忆。新建时可以选分区与等级（默认 L1）；编辑时可以改文字、小节与结构化字段。
struct MemoryEditorView: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        if let editor = model.editor {
            VStack(alignment: .leading, spacing: 12) {
                Text(editor.mode == .create ? String(localized: "新建记忆") : String(localized: "编辑记忆"))
                    .font(.headline)
                Form {
                    if editor.mode == .create {
                        Picker("分区", selection: binding(\.category, default: "general")) {
                            ForEach(MemoryLabels.categories, id: \.self) { Text(MemoryLabels.categoryName($0)).tag($0) }
                        }
                    } else {
                        LabeledContent("分区", value: MemoryLabels.categoryName(editor.category))
                    }
                    TextField("小节", text: binding(\.section, default: ""), prompt: Text("不填表示不属于任何小节"))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("文字")
                        TextEditor(text: binding(\.text, default: ""))
                            .font(.body)
                            .frame(minHeight: 80)
                    }
                    fields(editor)
                    if editor.mode == .create {
                        Picker("隐私等级", selection: binding(\.level, default: .personal)) {
                            ForEach(PrivacyLabels.assignable, id: \.self) { Text(PrivacyLabels.name($0)).tag($0) }
                        }
                        Text(PrivacyLabels.audience(editor.level))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .formStyle(.grouped)
                if editor.mode != .create {
                    Text("保存之后，这条记忆受你的保护；修改前的版本留在历史版本里。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = editor.error {
                    Label(error.message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("取消", role: .cancel) { model.cancelEditor() }
                        .keyboardShortcut(.cancelAction)
                    Button("保存") { Task { await model.saveEditor() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(editor.isSaving)
                }
            }
            .padding(20)
            .frame(width: 520)
        }
    }

    @ViewBuilder
    private func fields(_ editor: MemoryEditor) -> some View {
        Section("结构化字段") {
            ForEach(editor.fields) { field in
                HStack {
                    TextField("名称", text: fieldBinding(field.id, \.key))
                    TextField("值", text: fieldBinding(field.id, \.value))
                    Button {
                        model.removeEditorField(field.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .help("删除这个字段")
                }
            }
            Button("添加字段") { model.addEditorField() }
                .buttonStyle(.link)
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<MemoryEditor, Value>, default fallback: Value) -> Binding<Value> {
        Binding(get: { model.editor?[keyPath: keyPath] ?? fallback }, set: { model.editor?[keyPath: keyPath] = $0 })
    }

    private func fieldBinding(_ id: UUID, _ keyPath: WritableKeyPath<MemoryEditor.Field, String>) -> Binding<String> {
        Binding(
            get: { model.editor?.fields.first { $0.id == id }?[keyPath: keyPath] ?? "" },
            set: { value in
                guard let index = model.editor?.fields.firstIndex(where: { $0.id == id }) else { return }
                model.editor?.fields[index][keyPath: keyPath] = value
            }
        )
    }
}
