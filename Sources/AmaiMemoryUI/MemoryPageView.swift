import AmaiCore
import AmaiModels
import SwiftUI

/// 记忆页：Amai 从你的活动里了解到了什么。
///
/// 顶部一排分类：综合 / 工作 / 社交 / 目标 / 健康 / 财务，默认是综合。页面是浅灰的底上放白色的卡片，
/// 一张卡片是一组内容；不同的分类按内容的性质排版（`MemoryCategoryLayouts.swift`、`PeopleViews.swift`）：
/// - 综合：个人信息页——"当前状态"在最上面，其余小节各一张卡片，宽度够时排成两栏；
/// - 工作：一个项目一张卡片，最近有变化的项目在前；条目多的项目只先显示最近的几条；
/// - 社交：按人物——人物名片在前，合并建议与还没有关联到人物的记忆在后面的"待整理"里；点一个人打开人物页；
/// - 目标：长期目标在最上面，计划与决策并排，已完成的单独一张，已撤下的收起；不显示完成百分比；
/// - 健康：按小节的卡片，每条带日期；
/// - 财务：按小节；有截至日的金额（余额、资产）排成数字，其余的是一笔一笔的记录，金额在右。
///
/// 点一条记忆，右侧打开详情（`MemoryInspectorView.swift`）；关掉后恢复完整宽度。
/// 搜索总是在所有分类里找（人物也一样），结果按分类分组，当前分类的排在前面。
/// 切换之前（`MemoryPageModel.isReadOnly`）只能预览：顶部有说明，编辑类操作不可用。
/// 所有状态与操作都在 `MemoryPageModel` 里，这里只负责呈现。
public struct MemoryPageView: View {
    @Bindable var model: MemoryPageModel
    @State private var exportRequest: MemoryExportFormat?
    @State private var contentWidth: CGFloat = PageLayout.boardWidth
    /// 页面上可选中的条目，按阅读的先后（各行自己报上来）：方向键据此移动选择。
    @State private var listOrder: [String] = []
    @State private var personOrder: [String] = []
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
        .pageCanvas()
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
        let items = MemoryOrganizer.categories.map { (value: $0, title: MemoryLabels.categoryName($0)) }
        return PageBar {
            HStack(spacing: 8) {
                TabStrip(items: items, selection: model.category, raised: true) { category in
                    Task {
                        // 在人物页上再点一次"社交"：回到人物列表。
                        if category == model.category, model.people.selectedId != nil { await model.closePerson() }
                        await model.show(category: category)
                    }
                }
                if model.phase == .loading { ProgressView().controlSize(.small) }
            }
        }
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
                    // 人物页盖着的时候，方向键走的是人物页上的条目。
                    .onPreferenceChange(RowOrderKey.self) { listOrder = $0 }
                    .opacity(person == nil ? 1 : 0)
                    .allowsHitTesting(person == nil)
                    // 看不见的时候键盘焦点与辅助功能也不该落到它上面。
                    .disabled(person != nil)
                    .accessibilityHidden(person != nil)
                if let person {
                    PersonPageView(model: model)
                        .id(person)
                        .onPreferenceChange(RowOrderKey.self) { personOrder = $0 }
                }
            }
            .arrowKeyNavigation(selection: model.selection) { direction in
                let step = direction == .previous || direction == .up ? -1 : 1
                let order = person == nil ? listOrder : personOrder
                guard let target = ListNavigation.target(in: order, from: model.selection, step: step) else { return false }
                Task { await model.select(target) }
                return true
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
            ScrollViewReader { proxy in
                PageScroll {
                    VStack(alignment: .leading, spacing: PageLayout.cardSpacing) {
                        if model.selection == nil, model.people.selectedId == nil, model.actionError != nil || model.notice != nil {
                            MemoryActionMessage(error: model.actionError, notice: model.notice)
                                .padding(.horizontal, BoardLayout.inset)
                        }
                        page
                        footer
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                }
                .revealsSelection(model.selection, with: proxy)
            }
        }
    }

    private var isEmpty: Bool {
        if model.isSearchResult { return model.memories.isEmpty && model.people.matches.isEmpty }
        if model.showsPeople, !model.people.overview.isEmpty { return false }
        return model.memories.isEmpty && model.retired.isEmpty && model.notes.isEmpty
    }

    private var twoColumns: Bool { contentWidth >= PageLayout.twoColumnWidth }

    @ViewBuilder
    private var page: some View {
        if model.isSearchResult {
            if !model.people.matches.isEmpty { PeopleSearchLayout(model: model) }
            if !model.memories.isEmpty { MemorySearchLayout(model: model) }
        } else if model.showsPeople {
            SocialPeopleLayout(model: model)
        } else {
            let category = model.category
            if !model.notes.isEmpty { MemoryNotesBlock(notes: model.notes) }
            switch category {
            case "general": MemoryProfileLayout(model: model, groups: groups(category), twoColumns: twoColumns)
            case "work": MemoryProjectsLayout(model: model, groups: MemoryOrganizer.projects(model.memories))
            case "goals": MemoryGoalsLayout(model: model, groups: groups(category), twoColumns: twoColumns)
            case "finance": MemoryFinanceLayout(model: model, groups: groups(category))
            default: MemorySectionsLayout(model: model, category: category, groups: groups(category), twoColumns: twoColumns)
            }
            if !model.retired.isEmpty {
                MemoryRetiredBlock(model: model, records: model.retired, expanded: model.expansion("retired"))
            }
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
                .padding(.horizontal, BoardLayout.inset)
        }
    }

    @ViewBuilder
    private var empty: some View {
        if model.isSearchResult {
            ContentUnavailableView {
                Label(
                    model.peopleAvailable ? String(localized: "没有找到符合条件的人物或记忆") : String(localized: "没有找到符合条件的记忆"),
                    systemImage: "magnifyingglass"
                )
            } description: {
                Text("可以换一个关键词。")
            }
        } else if model.showsPeople {
            ContentUnavailableView {
                Label("还没有人物，也没有社交记忆", systemImage: "person.2")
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
                    String(localized: "「\(MemoryLabels.categoryName(model.category))」里还没有记忆"),
                    systemImage: MemoryLabels.categorySymbol(model.category)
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

extension MemoryPageModel {
    /// 一处折叠内容的展开状态，包成绑定交给视图。
    func expansion(_ key: String) -> Binding<Bool> {
        Binding(get: { self.isExpanded(key) }, set: { open in
            if open { self.expanded.insert(key) } else { self.expanded.remove(key) }
        })
    }
}

extension View {
    /// 一条可选中的记忆：报上自己在页面上的位置（方向键用），并可以被滚到看得见的地方。
    func selectableMemory(_ id: String) -> some View {
        self.id(id).preference(key: RowOrderKey.self, value: [id])
    }

    /// 选择变了（方向键移到了屏幕外的一条）就把它滚进来。已经看得见时不动。
    func revealsSelection<ID: Hashable>(_ selection: ID?, with proxy: ScrollViewProxy) -> some View {
        onChange(of: selection) { _, selected in
            guard let selected else { return }
            withAnimation(.easeInOut(duration: 0.15)) { proxy.scrollTo(selected) }
        }
    }
}

/// 记忆页上卡片之外的文字（分组标题、提示）离内容左缘的距离：与卡片的圆角错开一点，不贴着边。
enum BoardLayout {
    static let inset: CGFloat = 4
}

/// 页面上一组卡片的标题（"人物""待整理"）。
struct BoardHeading: View {
    let title: String
    var detail: String?
    /// 次要的一组（管理类的内容）用小一号、次要颜色的标题。
    var minor = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(minor ? .subheadline.weight(.semibold) : .title3.weight(.semibold))
                .foregroundStyle(minor ? .secondary : .primary)
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, BoardLayout.inset)
    }
}

// MARK: - 一条记忆

/// 卡片里的一条记忆：正文在左（开头的标签单独排成一枚小标记），右侧是很轻的说明——日期、受保护、不对外开放的隐私等级；
/// 财务条目右侧是金额。需要标出所在位置时（检索结果、人物页），位置写在正文下面。
struct MemoryEntryRow: View {
    enum Caption {
        /// 不写日期（综合里的个人信息）。
        case none
        /// 分类页里：日期。
        case date
        /// 人物页里：分类与小节。
        case location
        /// 检索结果里（已经按分类分了组）：小节。
        case section
    }

    enum Style {
        case regular
        /// 一页里最要紧的那一组（当前状态、长期目标）：字大一号。
        case lead
    }

    let record: MemoryRecord
    @Bindable var model: MemoryPageModel
    var caption = Caption.date
    var style = Style.regular
    /// 已撤下、已完成的条目用次要颜色。
    var dimmed = false
    /// 人物页上的条目：右键可以解除它与这个人的关联。
    var unlinkFrom: PersonRecord?
    @Environment(\.locale) private var locale

    var body: some View {
        SelectableRow(isSelected: model.selection == record.id, compact: true) {
            Task { await model.select(model.selection == record.id ? nil : record.id) }
        } content: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    text
                    if let place = Self.place(record, caption: caption, locale: locale) {
                        Text(place)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let finance = MemoryOrganizer.financeDisplay(record) {
                    // 带金额的财务条目：右侧只列出文字里没有说的——金额、日期各出现一次。
                    MemoryAmountView(
                        amount: finance.amount, now: model.currentTime, calendar: model.displayCalendar,
                        showsAmount: finance.showsAmount, showsDate: finance.showsDate,
                        note: Self.levelNote(record), locked: record.isUserProtected
                    )
                } else {
                    meta
                }
            }
        }
        .contextMenu {
            if let person = unlinkFrom, !model.isReadOnly {
                Button("解除关联…") { model.requestUnlink(person: person, memory: record) }
            }
        }
        .selectableMemory(record.id)
    }

    private var text: some View {
        let parts = MemoryOrganizer.leadingTag(MemoryOrganizer.listText(record))
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            if let tag = parts.tag { TagChip(text: tag) }
            Self.emphasizingAmount(parts.body, record: record)
                .font(style == .lead ? .title3 : .body)
                .foregroundStyle(dimmed || record.status != .active ? .secondary : .primary)
                .lineSpacing(style == .lead ? 4 : 3)
                .lineLimit(8)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 正文；财务条目的句子里写着金额时，把那一处加重（不改动文字），一列条目里金额仍然一眼找得到。
    static func emphasizingAmount(_ body: String, record: MemoryRecord) -> Text {
        guard let finance = MemoryOrganizer.financeDisplay(record), finance.text == body, let range = finance.amountRange else {
            return Text(body)
        }
        return Text(body[..<range.lowerBound])
            + Text(body[range]).fontWeight(.semibold).monospacedDigit()
            + Text(body[range.upperBound...])
    }

    /// 右侧的说明。
    @ViewBuilder
    private var meta: some View {
        let label = Self.metaText(record, caption: caption, model: model, locale: locale)
        if !label.isEmpty || record.isUserProtected {
            HStack(spacing: 5) {
                if record.isUserProtected {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9))
                        .help(String(localized: "受你的保护"))
                        .accessibilityLabel(Text("受你的保护"))
                }
                if !label.isEmpty {
                    Text(label).lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
            .fixedSize()
        }
    }

    /// 列表里只标出不对外开放的等级（L3 极高、L4 受保护）：健康、财务里几乎每条都是 L2，每行标一遍只是噪音。
    /// 完整的等级在详情里。
    static func levelNote(_ record: MemoryRecord) -> String? {
        guard let level = record.privacyLevel, level.rawValue >= 3 else { return nil }
        return PrivacyLabels.name(level)
    }

    static func metaText(_ record: MemoryRecord, caption: Caption, model: MemoryPageModel, locale: Locale) -> String {
        var parts: [String] = []
        if let note = levelNote(record) { parts.append(note) }
        if caption == .date {
            let calendar = model.displayCalendar
            parts.append(DayText.monthDay(MemoryOrganizer.day(of: record, calendar: calendar), now: model.currentTime, calendar: calendar, locale: locale))
        }
        return parts.joined(separator: " · ")
    }

    /// 正文下面标出的位置；不需要标时为 nil。
    static func place(_ record: MemoryRecord, caption: Caption, locale: Locale) -> String? {
        switch caption {
        case .location: location(record, locale: locale)
        case .section: sectionName(record, locale: locale)
        case .none, .date: nil
        }
    }

    /// "工作 · Lumen"：分类与小节（推荐小节用界面语言）。
    static func location(_ record: MemoryRecord, locale: Locale) -> String {
        let category = MemoryLabels.categoryName(record.category)
        guard let section = sectionName(record, locale: locale) else { return category }
        return "\(category) · \(section)"
    }

    /// 小节的名称（推荐小节用界面语言）；不属于任何小节时为 nil。
    static func sectionName(_ record: MemoryRecord, locale: Locale) -> String? {
        guard let section = record.section else { return nil }
        let language = MemoryOrganizer.language(for: locale)
        let known = MemoryOrganizer.knownSections(record.category).first { $0.names.contains(section) }
        return known?.name(language) ?? section
    }
}

/// 财务条目右侧：金额与日期里文字没有说的那一部分，以及需要标出的等级与受保护的标记。
struct MemoryAmountView: View {
    let amount: MemoryOrganizer.Amount
    let now: Date
    let calendar: Calendar
    var showsAmount = true
    var showsDate = true
    var note: String?
    var locked = false
    @Environment(\.locale) private var locale

    var body: some View {
        let caption = Self.caption(amount, showsDate: showsDate, note: note, now: now, calendar: calendar, locale: locale)
        VStack(alignment: .trailing, spacing: 2) {
            if showsAmount {
                Text(verbatim: [amount.amount, amount.currency].compactMap { $0 }.joined(separator: " "))
                    .font(.body.monospacedDigit().weight(.medium))
                    .lineLimit(1)
            }
            if !caption.isEmpty || locked {
                HStack(spacing: 5) {
                    if locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .help(String(localized: "受你的保护"))
                            .accessibilityLabel(Text("受你的保护"))
                    }
                    if !caption.isEmpty { Text(caption).lineLimit(1) }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
            }
        }
        .fixedSize()
    }

    static func caption(
        _ amount: MemoryOrganizer.Amount, showsDate: Bool = true, note: String?, now: Date, calendar: Calendar, locale: Locale
    ) -> String {
        let date = showsDate ? amount.date.map { dateText($0, isAsOf: amount.isAsOf, now: now, calendar: calendar, locale: locale) } : nil
        return [note, date].compactMap { $0 }.joined(separator: " · ")
    }

    /// "11月27日"（不是今年时带年份）；余额这样的截至日写成"截至 12月5日"。
    static func dateText(_ key: String, isAsOf: Bool, now: Date, calendar: Calendar, locale: Locale) -> String {
        guard let day = MemoryLabels.day(fromKey: key, calendar: calendar) else { return key }
        let text = DayText.monthDay(day, now: now, calendar: calendar, locale: locale)
        return isAsOf ? String(localized: "截至 \(text)") : text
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
