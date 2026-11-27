import AmaiCore
import AmaiStore
import SwiftUI

/// 活动页：按日期列出主数据库里的活动（时间、标题、摘要、分类、置信度、等级），当天的日终摘要与用户笔记分开显示。
/// 可以编辑活动的标题、摘要与时间、删除活动、调整等级、查看证据；新建、编辑、删除笔记。
///
/// 切换之前（`ActivityPageModel.isReadOnly`）只能预览：顶部有说明，编辑类按钮不可用。
public struct ActivityPageView: View {
    @Bindable var model: ActivityPageModel

    public init(model: ActivityPageModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            if model.isReadOnly {
                MemoryPreviewBanner()
                Divider()
            }
            ActivityDayBar(model: model)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 640, minHeight: 420)
        .task { await model.refreshIfNeeded() }
        .sheet(isPresented: Binding(get: { model.activityEditor != nil }, set: { if !$0 { model.cancelActivityEditor() } })) {
            ActivityEditorView(model: model)
        }
        .sheet(isPresented: Binding(get: { model.noteEditor != nil }, set: { if !$0 { model.cancelNoteEditor() } })) {
            NoteEditorView(model: model)
        }
        .confirmationDialog(
            "确认删除？",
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
            MemoryFailureView(title: String(localized: "无法读取活动记录"), error: error) { Task { await model.load() } }
        } else if model.phase == .loaded {
            HSplitView {
                ActivityDayList(model: model)
                    .frame(minWidth: 280, idealWidth: 340, maxWidth: 480)
                ActivityDetailPane(model: model)
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ProgressView("正在读取活动记录…")
        }
    }
}

// MARK: - 日期

struct ActivityDayBar: View {
    @Bindable var model: ActivityPageModel
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 6) {
            Button { Task { await model.shiftDay(by: -1) } } label: { Image(systemName: "chevron.left") }
                .help("前一天")
            DatePicker("", selection: Binding(get: { model.day }, set: { date in Task { await model.setDay(date) } }), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.compact)
            Button { Task { await model.shiftDay(by: 1) } } label: { Image(systemName: "chevron.right") }
                .help("后一天")
                .disabled(model.isToday)
            Text(model.day.formatted(Date.FormatStyle(date: .complete, time: .omitted, locale: locale)))
                .font(.callout)
                .foregroundStyle(.secondary)
            if model.phase == .loading { ProgressView().controlSize(.small) }
            Spacer()
            Button {
                model.beginNewNote()
            } label: {
                Label("新建笔记", systemImage: "square.and.pencil")
            }
            .disabled(model.isReadOnly)
            .help(model.isReadOnly ? MemoryLabels.previewDetail : String(localized: "为这一天写一条笔记"))
            MemoryExportMenu(model: model.export)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - 列表

struct ActivityDayList: View {
    @Bindable var model: ActivityPageModel
    @Environment(\.locale) private var locale

    var body: some View {
        List(selection: Binding(get: { model.selection }, set: { item in Task { await model.select(item) } })) {
            if !model.digests.isEmpty {
                Section("日终摘要") {
                    ForEach(model.digests) { note in
                        NoteRow(note: note).tag(DayItem.note(note.id))
                    }
                }
            }
            Section("活动（\(model.activities.count)）") {
                if model.activities.isEmpty {
                    Text("这一天没有活动记录。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.activities) { record in
                    ActivityRow(record: record, locale: locale).tag(DayItem.activity(record.id))
                }
            }
            Section("笔记（\(model.userNotes.count)）") {
                if model.userNotes.isEmpty {
                    Text("这一天还没有笔记。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.userNotes) { note in
                    NoteRow(note: note).tag(DayItem.note(note.id))
                }
            }
        }
        .listStyle(.inset)
    }
}

struct ActivityRow: View {
    let record: ActivityRecord
    let locale: Locale

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(Self.timeText(record, locale: locale))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(MemoryLabels.activityCategoryName(record.category))
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                PrivacyLevelBadge(level: record.privacyLevel)
                if record.userEditedAt != nil || record.origin == WriteAuthor.user.storageValue {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help(String(localized: "受你的保护"))
                }
            }
            Text(record.title.isEmpty ? String(localized: "（没有标题）") : record.title)
                .font(.callout.weight(.medium))
                .lineLimit(2)
            if !record.summary.isEmpty {
                Text(record.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    static func timeText(_ record: ActivityRecord, locale: Locale, timeZone: TimeZone = .current) -> String {
        var style = Date.IntervalFormatStyle(date: .omitted, time: .shortened, locale: locale)
        style.timeZone = timeZone
        guard record.end > record.start else {
            var single = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
            single.timeZone = timeZone
            return single.format(record.start)
        }
        return style.format(record.start..<record.end)
    }
}

struct NoteRow: View {
    let note: NoteRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(note.body.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.callout)
                .lineLimit(3)
            PrivacyLevelBadge(level: note.privacyLevel)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 详情

struct ActivityDetailPane: View {
    @Bindable var model: ActivityPageModel

    var body: some View {
        if let record = model.selectedActivity {
            ActivityDetailView(model: model, record: record)
        } else if let note = model.selectedNote {
            NoteDetailView(model: model, note: note)
        } else {
            VStack(spacing: 12) {
                MemoryActionMessage(error: model.actionError, notice: model.notice)
                ContentUnavailableView {
                    Label("选择一条活动或笔记", systemImage: "clock")
                } description: {
                    Text("在左侧选择一条，查看详情、隐私等级与证据。")
                }
            }
            .padding(20)
        }
    }
}

struct ActivityDetailView: View {
    @Bindable var model: ActivityPageModel
    let record: ActivityRecord
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(record.title.isEmpty ? String(localized: "（没有标题）") : record.title)
                    .font(.title3)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    Button("编辑") { model.beginEditActivity() }
                        .disabled(!editable)
                    Button("删除…", role: .destructive) { model.requestDeleteSelection() }
                        .disabled(!editable)
                    if model.isWorking { ProgressView().controlSize(.small) }
                }
                MemoryActionMessage(error: model.actionError, notice: model.notice)
                VStack(alignment: .leading, spacing: 8) {
                    MemoryFactRow(label: String(localized: "时间")) {
                        Text(ActivityRow.timeText(record, locale: locale)).monospacedDigit()
                    }
                    MemoryFactRow(label: String(localized: "摘要")) {
                        Text(record.summary.isEmpty ? String(localized: "没有摘要") : record.summary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    MemoryFactRow(label: String(localized: "分类")) { Text(MemoryLabels.activityCategoryName(record.category)) }
                    if !record.apps.isEmpty {
                        MemoryFactRow(label: String(localized: "应用")) { Text(record.apps.joined(separator: "、")) }
                    }
                    MemoryFactRow(label: String(localized: "置信度")) {
                        Text(record.confidence.map { $0.formatted(.percent.precision(.fractionLength(0)).locale(locale)) }
                             ?? String(localized: "没有记录"))
                    }
                    MemoryFactRow(label: String(localized: "由来")) { Text(MemoryLabels.origin(record.origin)) }
                    DerivedPrivacyRow(level: record.privacyLevel, basis: record.privacyBasis, editable: editable) { level in
                        Task { await model.setActivityLevel(level) }
                    }
                }
                if record.userEditedAt != nil || record.origin == WriteAuthor.user.storageValue {
                    Label("受你的保护：之后的整理只能延长它的时间、补充来源，不会改写或删除它。", systemImage: "lock.fill")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                EvidenceSection(phase: model.evidence, canOpen: model.canOpenEvidence) { model.open($0) }
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct NoteDetailView: View {
    @Bindable var model: ActivityPageModel
    let note: NoteRecord
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking && !note.isDayDigest }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(note.isDayDigest ? String(localized: "日终摘要") : String(localized: "笔记"))
                    .font(.title3)
                if note.isDayDigest {
                    Text("日终摘要由系统生成，不在这里编辑。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        Button("编辑") { model.beginEditNote() }
                            .disabled(!editable)
                        Button("删除…", role: .destructive) { model.requestDeleteSelection() }
                            .disabled(!editable)
                    }
                }
                MemoryActionMessage(error: model.actionError, notice: model.notice)
                Text(note.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                MemoryFactRow(label: String(localized: "由来")) {
                    Text(note.isDayDigest ? String(localized: "系统生成") : MemoryLabels.origin(note.origin))
                }
                MemoryFactRow(label: String(localized: "更新于")) {
                    Text(note.updatedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)))
                }
                DerivedPrivacyRow(level: note.privacyLevel, basis: note.privacyBasis, editable: editable) { level in
                    Task { await model.setNoteLevel(level) }
                }
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - 编辑

struct ActivityEditorView: View {
    @Bindable var model: ActivityPageModel

    var body: some View {
        if let editor = model.activityEditor {
            VStack(alignment: .leading, spacing: 12) {
                Text("编辑活动").font(.headline)
                Form {
                    TextField("标题", text: binding(\.title, default: ""))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("摘要")
                        TextEditor(text: binding(\.summary, default: "")).frame(minHeight: 70)
                    }
                    DatePicker("开始", selection: binding(\.start, default: Date()))
                    DatePicker("结束", selection: binding(\.end, default: Date()))
                }
                .formStyle(.grouped)
                Text("保存之后，这条活动受你的保护：之后的整理不会改写或删除它。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error = editor.error {
                    Label(error.message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("取消", role: .cancel) { model.cancelActivityEditor() }
                        .keyboardShortcut(.cancelAction)
                    Button("保存") { Task { await model.saveActivityEditor() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(editor.isSaving)
                }
            }
            .padding(20)
            .frame(width: 480)
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<ActivityEditor, Value>, default fallback: Value) -> Binding<Value> {
        Binding(get: { model.activityEditor?[keyPath: keyPath] ?? fallback }, set: { model.activityEditor?[keyPath: keyPath] = $0 })
    }
}

struct NoteEditorView: View {
    @Bindable var model: ActivityPageModel

    var body: some View {
        if let editor = model.noteEditor {
            VStack(alignment: .leading, spacing: 12) {
                Text(editor.mode == .create ? String(localized: "新建笔记") : String(localized: "编辑笔记"))
                    .font(.headline)
                TextEditor(text: Binding(get: { model.noteEditor?.body ?? "" }, set: { model.noteEditor?.body = $0 }))
                    .font(.body)
                    .frame(minHeight: 140)
                    .border(.quaternary)
                if editor.mode == .create {
                    Picker("隐私等级", selection: Binding(get: { model.noteEditor?.level ?? .personal }, set: { model.noteEditor?.level = $0 })) {
                        ForEach(PrivacyLabels.assignable, id: \.self) { Text(PrivacyLabels.name($0)).tag($0) }
                    }
                    .fixedSize()
                    Text(PrivacyLabels.audience(editor.level))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("笔记按你写下的原样保存，只有你能修改。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error = editor.error {
                    Label(error.message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("取消", role: .cancel) { model.cancelNoteEditor() }
                        .keyboardShortcut(.cancelAction)
                    Button("保存") { Task { await model.saveNoteEditor() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(editor.isSaving)
                }
            }
            .padding(20)
            .frame(width: 480)
        }
    }
}
