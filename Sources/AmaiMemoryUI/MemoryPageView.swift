import AmaiCore
import AmaiStore
import SwiftUI

/// 记忆页：Amai 从你的活动里了解到了什么。
///
/// 内容区默认占满宽度（居中的阅读栏），顶部一排分类：全部 / 综合 / 工作 / 社交 / 目标 / 健康 / 财务。
/// 不同的分类按内容的性质排版（`MemoryOrganizer`）：
/// - 全部：最近新增、更新或撤下的记忆，按时间分段；改写过的带上改动之前的文字；
/// - 综合：个人档案，小节名在左、内容在右；
/// - 工作：按项目，最近有变化的项目在前；
/// - 目标：长期目标、计划、决策，已完成与已撤下的归在"历史"里；不显示完成百分比；
/// - 社交：按人物（`PeopleViews.swift`）——人物列表、待确认的合并建议、还没有关联到人物的记忆；点一个人打开人物页；
/// - 健康、财务：按小节，已撤下的归在"历史"里；财务条目把金额与日期单独列出。
///
/// 点一条记忆，右侧打开详情（来源、隐私等级、证据、历史版本，以及编辑、确认、撤下、删除）；关掉后恢复完整宽度。
/// 切换之前（`MemoryPageModel.isReadOnly`）只能预览：顶部有说明，编辑类操作不可用。
/// 所有状态与操作都在 `MemoryPageModel` 里，这里只负责呈现。
public struct MemoryPageView: View {
    @Bindable var model: MemoryPageModel
    @State private var exportRequest: MemoryExportFormat?
    @State private var showsRetired = false
    @State private var contentWidth: CGFloat = PageLayout.readingWidth
    @Environment(\.locale) private var locale

    public init(model: MemoryPageModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            if model.isReadOnly { MemoryPreviewBanner() }
            categoryBar
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .selectionInspector(isPresented: model.selection != nil, deselect: { Task { await model.select(nil) } }) {
            MemoryInspector(model: model)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.showsPeople {
                    // 社交分类里可以新建的有两样。
                    Menu {
                        Button("新建记忆") { model.beginCreate() }
                        Button("新建人物") { model.beginCreatePerson() }
                    } label: {
                        Label("新建", systemImage: "plus")
                    }
                    .disabled(model.isReadOnly)
                    .help(model.isReadOnly ? MemoryLabels.previewDetail : String(localized: "新建一条记忆或一份人物档案"))
                } else {
                    Button {
                        model.beginCreate()
                    } label: {
                        Label("新建记忆", systemImage: "plus")
                    }
                    .disabled(model.isReadOnly)
                    .help(model.isReadOnly ? MemoryLabels.previewDetail : String(localized: "写一条你自己的记忆"))
                }
                Menu {
                    MemoryExportButtons { exportRequest = $0 }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                .help("更多操作")
            }
        }
        .memoryExport(model.export, request: $exportRequest)
        .task { await model.refreshIfNeeded() }
        .onChange(of: model.category) { showsRetired = false }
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
        .peoplePresentation(model)
    }

    // MARK: 分类

    private var categoryBar: some View {
        let items: [(value: String?, title: String)] = [(nil, String(localized: "全部"))]
            + MemoryOrganizer.categories.map { (Optional($0), MemoryLabels.categoryName($0)) }
        return HStack(spacing: 8) {
            TabStrip(items: items, selection: model.category) { category in
                Task {
                    // 在人物页上再点一次"社交"：回到人物列表。
                    if category == model.category, model.people.selectedId != nil { await model.closePerson() }
                    await model.show(category: category)
                }
            }
            if model.phase == .loading { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth: PageLayout.readingWidth, alignment: .leading)
        .padding(.horizontal, PageLayout.horizontalPadding)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
    }

    // MARK: 内容

    @ViewBuilder
    private var content: some View {
        if case .failed(let error) = model.phase {
            MemoryFailureView(title: String(localized: "无法读取记忆"), error: error) { Task { await model.load() } }
        } else if model.phase == .loaded || !model.memories.isEmpty || model.people.selectedId != nil {
            // 人物页盖在列表上面，列表留在原处：返回时还在原来滚到的位置。
            let person = model.showsPeople ? model.people.selectedId : nil
            ZStack {
                listing
                    .opacity(person == nil ? 1 : 0)
                    .allowsHitTesting(person == nil)
                    // 看不见的时候键盘焦点与辅助功能也不该落到它上面。
                    .disabled(person != nil)
                    .accessibilityHidden(person != nil)
                if let person {
                    PersonPageView(model: model)
                        .id(person)
                }
            }
        } else {
            ProgressView()
        }
    }

    @ViewBuilder
    private var listing: some View {
        if isEmpty {
            empty
        } else {
            PageScroll {
                VStack(alignment: .leading, spacing: 28) {
                    if model.selection == nil, model.people.selectedId == nil, model.actionError != nil || model.notice != nil {
                        MemoryActionMessage(error: model.actionError, notice: model.notice)
                            .padding(.horizontal, PageLayout.rowInset)
                    }
                    page
                    footer
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
            }
        }
    }

    private var isEmpty: Bool {
        if model.showsPeople {
            if model.isSearchResult { return model.memories.isEmpty && model.people.matches.isEmpty }
            if !model.people.overview.isEmpty { return false }
        }
        return model.memories.isEmpty && model.retired.isEmpty && model.notes.isEmpty
    }

    @ViewBuilder
    private var page: some View {
        if model.isSearchResult {
            if model.showsPeople, !model.people.matches.isEmpty { PeopleSearchLayout(model: model) }
            if !model.memories.isEmpty || !model.showsPeople { MemorySearchLayout(model: model) }
        } else if model.showsPeople {
            SocialPeopleLayout(model: model, showsRetired: $showsRetired)
        } else if let category = model.category {
            if !model.notes.isEmpty { MemoryNotesBlock(notes: model.notes) }
            switch category {
            case "general": MemoryProfileLayout(model: model, groups: groups(category), wide: contentWidth >= 600)
            case "work": MemoryProjectsLayout(model: model, groups: MemoryOrganizer.projects(model.memories))
            case "goals": MemoryGoalsLayout(model: model, groups: groups(category))
            default: MemorySectionsLayout(model: model, groups: groups(category))
            }
            if category != "goals", !model.retired.isEmpty {
                MemoryRetiredBlock(model: model, records: model.retired, expanded: $showsRetired)
            }
        } else {
            MemoryRecentLayout(model: model)
        }
    }

    private func groups(_ category: String) -> [MemoryOrganizer.Group] {
        MemoryOrganizer.sections(model.memories, category: category, language: MemoryOrganizer.language(for: locale))
    }

    @ViewBuilder
    private var footer: some View {
        if model.isLoadingMore {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        } else if model.hasMore {
            Button("加载更多") { Task { await model.loadMore() } }
                .buttonStyle(.link)
                .padding(.horizontal, PageLayout.rowInset)
        }
    }

    @ViewBuilder
    private var empty: some View {
        if model.isSearchResult {
            ContentUnavailableView {
                Label(
                    model.showsPeople ? String(localized: "没有找到符合条件的人物或记忆") : String(localized: "没有找到符合条件的记忆"),
                    systemImage: "magnifyingglass"
                )
            } description: {
                Text(model.category == nil
                     ? String(localized: "可以换一个关键词。")
                     : String(localized: "可以换一个关键词，或者在全部记忆里查找。"))
            } actions: {
                if model.category != nil {
                    Button("在全部记忆里查找") { Task { await model.show(category: nil) } }
                }
            }
        } else if model.showsPeople {
            ContentUnavailableView {
                Label("还没有人物，也没有社交记忆", systemImage: "sparkles")
            } description: {
                Text("Amai 整理记忆时会记下你提到的人，并把和他们有关的记忆归在一起。你也可以自己新建。")
            } actions: {
                Button("新建人物") { model.beginCreatePerson() }
                    .disabled(model.isReadOnly)
                Button("新建记忆") { model.beginCreate() }
                    .disabled(model.isReadOnly)
            }
        } else {
            ContentUnavailableView {
                Label(
                    model.category.map { String(localized: "「\(MemoryLabels.categoryName($0))」里还没有记忆") } ?? String(localized: "还没有记忆"),
                    systemImage: "sparkles"
                )
            } description: {
                Text("Amai 会从你的活动里了解你，把值得长期记住的内容整理在这里。你也可以自己写一条。")
            } actions: {
                Button("新建记忆") { model.beginCreate() }
                    .disabled(model.isReadOnly)
            }
        }
    }
}

// MARK: - 一条记忆

/// 列表里的一条记忆：正文，下面一行很轻的说明（位置、变化、日期、受保护、较高的隐私等级），财务条目右侧是金额。
struct MemoryEntryRow: View {
    enum Caption {
        /// 分类页里：日期。
        case date
        /// 检索结果里：分类与小节。
        case location
        /// "全部"里：发生了什么、在哪个分类，以及改动之前的文字。
        case change
    }

    let record: MemoryRecord
    @Bindable var model: MemoryPageModel
    var caption = Caption.date
    /// 已撤下、已完成的条目用次要颜色。
    var dimmed = false
    /// 人物页上的条目：右键可以解除它与这个人的关联。
    var unlinkFrom: PersonRecord?
    @Environment(\.locale) private var locale

    var body: some View {
        SelectableRow(isSelected: model.selection == record.id) {
            Task { await model.select(model.selection == record.id ? nil : record.id) }
        } content: {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    text
                    if caption == .change, MemoryOrganizer.change(record) == .updated,
                       let previous = model.previousVersions[record.id], !MemoryPageModel.identical(previous.text, record.text) {
                        Text("此前：\(previous.text)")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                    }
                    meta
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let amount = MemoryOrganizer.amount(record) {
                    MemoryAmountView(amount: amount, calendar: model.displayCalendar)
                }
            }
        }
        .contextMenu {
            if let person = unlinkFrom, !model.isReadOnly {
                Button("解除关联…") { model.requestUnlink(person: person, memory: record) }
            }
        }
        .task(id: record.id) {
            if caption == .change, MemoryOrganizer.change(record) == .updated { await model.loadPreviousVersion(of: record.id) }
        }
    }

    private var text: some View {
        let parts = MemoryOrganizer.leadingTag(MemoryOrganizer.listText(record))
        let tag = parts.tag.map { Text(verbatim: "\($0)  ").font(.callout.weight(.semibold)).foregroundStyle(.secondary) } ?? Text(verbatim: "")
        return (tag + Text(parts.body))
            .foregroundStyle(dimmed || record.status != .active ? .secondary : .primary)
            .lineSpacing(3)
            .lineLimit(8)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var meta: some View {
        HStack(spacing: 6) {
            Text(Self.captionText(record, caption: caption, model: model, locale: locale))
                .lineLimit(1)
            if record.isUserProtected {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .help(String(localized: "受你的保护"))
                    .accessibilityLabel(Text("受你的保护"))
            }
        }
        .font(.caption)
        .foregroundStyle(.tertiary)
    }

    /// 说明行的文字。等级只在 L2 及以上时写出来：多数记忆是 L0 / L1，每行都标一遍只是噪音；完整的等级在详情里。
    static func captionText(_ record: MemoryRecord, caption: Caption, model: MemoryPageModel, locale: Locale) -> String {
        var parts: [String] = []
        let calendar = model.displayCalendar
        switch caption {
        case .date:
            parts.append(DayText.monthDay(MemoryOrganizer.day(of: record, calendar: calendar), now: model.currentTime, calendar: calendar, locale: locale))
        case .location:
            parts.append(location(record, locale: locale))
        case .change:
            parts.append(changeName(MemoryOrganizer.change(record)))
            parts.append(location(record, locale: locale))
            if DayText.relativeName(record.updatedAt, now: model.currentTime, calendar: calendar) == nil {
                parts.append(DayText.monthDay(record.updatedAt, now: model.currentTime, calendar: calendar, locale: locale))
            }
        }
        if let level = record.privacyLevel, level.rawValue >= 2 { parts.append(PrivacyLabels.name(level)) }
        return parts.joined(separator: " · ")
    }

    /// "工作 · Lumen"：分类与小节（推荐小节用界面语言）。
    static func location(_ record: MemoryRecord, locale: Locale) -> String {
        let category = MemoryLabels.categoryName(record.category)
        guard let section = record.section else { return category }
        let language = MemoryOrganizer.language(for: locale)
        let known = MemoryOrganizer.knownSections(record.category).first { $0.names.contains(section) }
        return "\(category) · \(known?.name(language) ?? section)"
    }

    static func changeName(_ change: MemoryOrganizer.Change) -> String {
        switch change {
        case .added: String(localized: "新增")
        case .updated: String(localized: "更新")
        case .retired: String(localized: "已撤下")
        }
    }
}

/// 财务条目右侧的金额与日期。
struct MemoryAmountView: View {
    let amount: MemoryOrganizer.Amount
    let calendar: Calendar
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(verbatim: [amount.amount, amount.currency].compactMap { $0 }.joined(separator: " "))
                .font(.callout.monospacedDigit().weight(.medium))
                .lineLimit(1)
            if let date = amount.date {
                Text(dateText(date))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .fixedSize()
    }

    private func dateText(_ key: String) -> String {
        guard let day = MemoryLabels.day(fromKey: key, calendar: calendar) else { return key }
        let text = day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
        return amount.isAsOf ? String(localized: "截至 \(text)") : text
    }
}

// MARK: - 各分类的排版

/// 全部：最近的变化，按时间分段。
struct MemoryRecentLayout: View {
    @Bindable var model: MemoryPageModel
    @Environment(\.locale) private var locale

    var body: some View {
        let groups = MemoryOrganizer.recent(model.memories, now: model.currentTime, calendar: model.displayCalendar)
        ForEach(groups) { group in
            VStack(alignment: .leading, spacing: 4) {
                GroupHeader(title(group.period))
                    .padding(.bottom, 2)
                ForEach(group.memories) { record in
                    MemoryEntryRow(record: record, model: model, caption: .change)
                }
            }
        }
    }

    private func title(_ period: MemoryOrganizer.Period) -> String {
        switch period {
        case .today: return String(localized: "今天")
        case .yesterday: return String(localized: "昨天")
        case .lastWeek: return String(localized: "过去 7 天")
        case .month(let start):
            let calendar = model.displayCalendar
            return start.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).year().month(.wide))
        }
    }
}

/// 综合：个人档案。宽度够时小节名在左、内容在右；窄时小节名在上。
struct MemoryProfileLayout: View {
    @Bindable var model: MemoryPageModel
    let groups: [MemoryOrganizer.Group]
    let wide: Bool

    static let labelWidth: CGFloat = 132

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                if index > 0 { Divider().padding(.horizontal, PageLayout.rowInset) }
                if wide {
                    HStack(alignment: .top, spacing: 4) {
                        Text(group.title ?? String(localized: "其他"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: Self.labelWidth, alignment: .leading)
                            .padding(.leading, PageLayout.rowInset)
                            .padding(.top, 11)
                        rows(group)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        MinorHeader(group.title ?? String(localized: "其他"))
                        rows(group)
                    }
                }
            }
        }
    }

    private func rows(_ group: MemoryOrganizer.Group) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(group.memories) { MemoryEntryRow(record: $0, model: model) }
        }
    }
}

/// 工作：按项目。
struct MemoryProjectsLayout: View {
    @Bindable var model: MemoryPageModel
    let groups: [MemoryOrganizer.Group]
    @Environment(\.locale) private var locale

    var body: some View {
        ForEach(groups) { group in
            VStack(alignment: .leading, spacing: 2) {
                GroupHeader(group.title ?? String(localized: "未归入项目"))
                if let latest = group.memories.first?.updatedAt {
                    Text("最近更新于 \(DayText.monthDay(latest, now: model.currentTime, calendar: model.displayCalendar, locale: locale))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, PageLayout.rowInset)
                        .padding(.bottom, 4)
                }
                ForEach(group.memories) { MemoryEntryRow(record: $0, model: model) }
            }
        }
    }
}

/// 目标：现在的目标、计划与决策在前；已完成与已撤下的归在"历史"里。不显示完成百分比——数据里没有，也不去推断。
struct MemoryGoalsLayout: View {
    @Bindable var model: MemoryPageModel
    let groups: [MemoryOrganizer.Group]

    var body: some View {
        let current = groups.filter { $0.key != "done" }
        let done = groups.first { $0.key == "done" }
        ForEach(current) { group in
            VStack(alignment: .leading, spacing: 2) {
                GroupHeader(group.title ?? String(localized: "其他"))
                    .padding(.bottom, 2)
                ForEach(group.memories) { MemoryEntryRow(record: $0, model: model) }
            }
        }
        if done != nil || !model.retired.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Divider().padding(.horizontal, PageLayout.rowInset)
                GroupHeader(String(localized: "历史"))
                if let done {
                    VStack(alignment: .leading, spacing: 2) {
                        MinorHeader(done.title ?? String(localized: "已完成"))
                        ForEach(done.memories) { MemoryEntryRow(record: $0, model: model, dimmed: true) }
                    }
                }
                if !model.retired.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        MinorHeader(String(localized: "已撤下"))
                        ForEach(model.retired) { MemoryEntryRow(record: $0, model: model, dimmed: true) }
                    }
                }
            }
        }
    }
}

/// 社交、健康、财务：按小节。
struct MemorySectionsLayout: View {
    @Bindable var model: MemoryPageModel
    let groups: [MemoryOrganizer.Group]

    var body: some View {
        ForEach(groups) { group in
            VStack(alignment: .leading, spacing: 2) {
                GroupHeader(group.title ?? String(localized: "其他"))
                    .padding(.bottom, 2)
                ForEach(group.memories) { MemoryEntryRow(record: $0, model: model) }
            }
        }
    }
}

/// 检索结果：按相关度，每条标出所在的分类与小节。
struct MemorySearchLayout: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                MinorHeader(
                    model.category.map { String(localized: "在「\(MemoryLabels.categoryName($0))」里找到 \(model.memories.count) 条") }
                        ?? String(localized: "找到 \(model.memories.count) 条记忆")
                )
                if model.category != nil {
                    Button("在全部记忆里查找") { Task { await model.show(category: nil) } }
                        .buttonStyle(.link)
                        .font(.subheadline)
                }
            }
            .padding(.bottom, 8)
            ForEach(model.memories) { MemoryEntryRow(record: $0, model: model, caption: .location) }
        }
    }
}

/// 这个分类里你自己写下的笔记（旧 Markdown 记忆里 Amai 整理的部分之外的内容）。原样显示，Amai 不会改动。
struct MemoryNotesBlock: View {
    let notes: [NoteRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MinorHeader(String(localized: "我的笔记"))
            ForEach(notes) { note in
                MarkdownView(note.body.trimmingCharacters(in: .whitespacesAndNewlines))
                    .padding(.horizontal, PageLayout.rowInset)
            }
            Divider()
                .padding(.horizontal, PageLayout.rowInset)
                .padding(.top, 12)
        }
    }
}

/// 已撤下的记忆（一个分类里的，或一个人关联的）：默认收起的一行，展开后按撤下的时间从新到旧。
struct MemoryRetiredBlock: View {
    @Bindable var model: MemoryPageModel
    let records: [MemoryRecord]
    /// 人物页上：条目标出所在的分类，右键可以解除关联。
    var person: PersonRecord?
    @Binding var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().padding(.horizontal, PageLayout.rowInset).padding(.bottom, 8)
            // 不用 DisclosureGroup：它在 macOS 上会把内容额外缩进，与上面的条目对不齐。
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text("历史 · 已撤下 \(records.count) 条")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, PageLayout.rowInset)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                ForEach(records) {
                    MemoryEntryRow(record: $0, model: model, caption: person == nil ? .date : .location, dimmed: true, unlinkFrom: person)
                }
            }
        }
    }
}

// MARK: - 详情

/// 右侧的详情：选中的那条记忆。
struct MemoryInspector: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        InspectorScaffold(title: String(localized: "记忆"), close: { Task { await model.select(nil) } }) {
            switch model.detail {
            case .none:
                EmptyView()
            case .loading:
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            case .missing:
                MemoryInspectorMessage(symbol: "trash", title: String(localized: "这条记忆已不存在"), detail: String(localized: "它可能刚被删除。"))
            case .failed(let error):
                MemoryInspectorMessage(symbol: "exclamationmark.triangle", title: String(localized: "无法读取这条记忆"), detail: error.message)
            case .loaded(let record):
                MemoryDetailView(model: model, record: record)
                    .id(record.id)
            }
        }
    }
}

struct MemoryInspectorMessage: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }
}

struct MemoryDetailView: View {
    @Bindable var model: MemoryPageModel
    let record: MemoryRecord
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(headline)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(record.text)
                    .font(.title3)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
            MemoryActionMessage(error: model.actionError, notice: model.notice)
            protection
            Divider()
            facts
            if model.peopleAvailable {
                Divider()
                RelatedPeopleSection(model: model, record: record)
            }
            Divider()
            EvidenceSection(phase: model.evidence, canOpen: model.canOpenEvidence) { model.open($0) }
            Divider()
            history
        }
    }

    /// "工作 · Lumen"，不再有效时加上状态。
    private var headline: String {
        let location = MemoryEntryRow.location(record, locale: locale)
        return record.status == .active ? location : "\(location) · \(MemoryLabels.status(record.status))"
    }

    /// 四个操作。详情栏窄、文字长（英文、日文）时排成两行，不截断按钮上的字。
    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                edit
                confirm
                retire
                delete
                if model.isWorking { ProgressView().controlSize(.small) }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    edit
                    confirm
                    if model.isWorking { ProgressView().controlSize(.small) }
                }
                HStack(spacing: 8) {
                    retire
                    delete
                }
            }
        }
    }

    private var edit: some View {
        Button("编辑") { model.beginEdit() }
            .disabled(!editable || record.status != .active)
    }

    private var confirm: some View {
        Button("确认") { Task { await model.confirmSelected() } }
            .disabled(!editable || record.status != .active || record.confirmedAt != nil)
            .help("确认这条记忆是对的。确认过的记忆，Amai 不会自动改写、合并、撤下或删除。")
    }

    private var retire: some View {
        Button("撤下") { Task { await model.retireSelected() } }
            .disabled(!editable || record.status != .active)
            .help("这条记忆不再有效：不再出现在记忆里，历史版本保留。")
    }

    private var delete: some View {
        Button("删除…", role: .destructive) { Task { await model.requestDeleteSelected() } }
            .disabled(!editable)
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 8) {
            DerivedPrivacyRow(level: record.privacyLevel, basis: record.privacyBasis, editable: editable) { level in
                Task { await model.setLevel(level) }
            }
            MemoryFactRow(label: String(localized: "来源日期")) {
                Text(record.sourceDays.isEmpty ? String(localized: "没有记录") : record.sourceDays.joined(separator: "、"))
                    .textSelection(.enabled)
            }
            if !record.attributes.isEmpty {
                MemoryFactRow(label: String(localized: "结构化字段")) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(record.attributes.keys.sorted(), id: \.self) { key in
                            // 字段名与值是数据里的原样写法，不随界面语言变化。
                            Text(verbatim: "\(key): \(record.attributes[key] ?? "")").textSelection(.enabled)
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
                                .fixedSize(horizontal: false, vertical: true)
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

/// 新建或编辑一条记忆。新建时可以选分类与等级（默认 L1）；编辑时可以改文字、小节与结构化字段。
struct MemoryEditorView: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        if let editor = model.editor {
            VStack(alignment: .leading, spacing: 12) {
                Text(editor.mode == .create ? String(localized: "新建记忆") : String(localized: "编辑记忆"))
                    .font(.headline)
                Form {
                    if editor.mode == .create {
                        Picker("分类", selection: binding(\.category, default: "general")) {
                            ForEach(MemoryOrganizer.categories, id: \.self) { Text(MemoryLabels.categoryName($0)).tag($0) }
                        }
                    } else {
                        LabeledContent("分类", value: MemoryLabels.categoryName(editor.category))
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
