import AmaiCore
import AmaiStore
import SwiftUI

// 记忆页里的人物（ADR-0016）：社交分类的人物列表、人物页、记忆详情里的"相关人物"，以及编辑、合并与各种确认。
//
// 排版沿用主窗口的约定（`MainWindowStyle.swift`）：阅读栏、留白与字体层级；没有头像、没有按人着色、没有统计图表。
// 界面只呈现存储层给出的内容：谁关联了哪条记忆、哪两份档案可能是同一个人，都不在这里判断。
// 所有状态与操作都在 `MemoryPageModel`（`MemoryPageModel+People.swift`）里。

// MARK: - 社交分类：人物列表

/// 社交分类的默认内容：待确认的合并建议、人物（最近有动静的在前）、还没有关联到人物的记忆、已撤下的记忆。
struct SocialPeopleLayout: View {
    @Bindable var model: MemoryPageModel
    @Binding var showsRetired: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        if !model.notes.isEmpty { MemoryNotesBlock(notes: model.notes) }
        if !model.people.suggestions.isEmpty { MergeSuggestionList(model: model) }
        people
        unlinked
        if !model.retired.isEmpty {
            MemoryRetiredBlock(model: model, records: model.retired, expanded: $showsRetired)
        }
    }

    private var people: some View {
        VStack(alignment: .leading, spacing: 2) {
            GroupHeader(String(localized: "人物"))
                .padding(.bottom, 2)
            if model.people.overview.isEmpty {
                Text("还没有人物档案。Amai 整理记忆时会记下其中提到的人；你也可以用右上角的“+”自己新建。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, PageLayout.rowInset)
                    .padding(.top, 4)
            }
            ForEach(model.people.overview) { PersonRow(overview: $0, model: model) }
        }
    }

    /// 没有关联到任何人的社交记忆：按小节原样列出，一条都不能少。
    @ViewBuilder
    private var unlinked: some View {
        let records = model.unlinkedSocial
        if !records.isEmpty || model.people.identification != .idle {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    GroupHeader(String(localized: "尚未关联人物"))
                    if model.canIdentifyPeople {
                        IdentifyPeopleLine(model: model, count: records.count)
                    } else if !records.isEmpty {
                        Text("这些记忆还没有关联到任何人。打开一条记忆，可以在详情里为它关联人物。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, PageLayout.rowInset)
                    }
                }
                ForEach(MemoryOrganizer.sections(records, category: "social", language: MemoryOrganizer.language(for: locale))) { group in
                    VStack(alignment: .leading, spacing: 2) {
                        MinorHeader(group.title ?? String(localized: "其他"))
                        ForEach(group.memories) { MemoryEntryRow(record: $0, model: model) }
                    }
                }
            }
        }
    }
}

/// "有 N 条社交记忆还没有关联到人物 · 识别人物"，以及识别进行中与没有完成时的样子。
struct IdentifyPeopleLine: View {
    @Bindable var model: MemoryPageModel
    let count: Int

    var body: some View {
        Group {
            switch model.people.identification {
            case .idle:
                offer
            case .finished(let message):
                VStack(alignment: .leading, spacing: 4) {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if count > 0 { offer }
                }
            case .running:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在从已有的记忆里识别人物…")
                        .foregroundStyle(.secondary)
                }
            case .failed(let message):
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("识别没有完成：\(message)")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重试…") { model.requestIdentifyPeople() }
                        .buttonStyle(.link)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, PageLayout.rowInset)
    }

    private var offer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("有 \(count) 条社交记忆还没有关联到人物")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("识别人物…") { model.requestIdentifyPeople() }
                .buttonStyle(.link)
                .help("让记忆生成所用的模型从已有的记忆里识别人物")
        }
    }
}

/// 人物列表里的一行：名称与别名；关系与机构；关联了多少条记忆、最近是哪一天。点开是这个人的页面。
struct PersonRow: View {
    let overview: PersonOverview
    @Bindable var model: MemoryPageModel
    @Environment(\.locale) private var locale

    var body: some View {
        SelectableRow(isSelected: false) {
            Task { await model.showPerson(id: overview.id) }
        } content: {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    name
                    if let subtitle = PersonOrganizer.subtitle(overview.person) {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        Text(Self.caption(overview, now: model.currentTime, calendar: model.displayCalendar, locale: locale))
                            .lineLimit(1)
                        if overview.person.isUserProtected {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 9))
                                .help(String(localized: "受你的保护"))
                                .accessibilityLabel(Text("受你的保护"))
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.quaternary)
                    .accessibilityHidden(true)
            }
        }
    }

    private var name: some View {
        let aliases = overview.person.aliases
        let tail = aliases.isEmpty
            ? Text(verbatim: "")
            : Text(verbatim: "   " + PersonText.list(aliases)).font(.callout).foregroundStyle(.secondary)
        return (Text(overview.person.displayName).fontWeight(.medium) + tail)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "12 条记忆 · 最近 12月5日"；没有关联记忆时照实说。
    static func caption(_ overview: PersonOverview, now: Date, calendar: Calendar, locale: Locale) -> String {
        guard overview.memoryCount > 0, let latest = overview.lastMemoryAt else { return String(localized: "还没有关联的记忆") }
        let day = DayText.relativeName(latest, now: now, calendar: calendar) ?? DayText.monthDay(latest, now: now, calendar: calendar, locale: locale)
        // 一条的时候单独写：英文里单数与复数的写法不同。
        return overview.memoryCount == 1
            ? String(localized: "1 条记忆 · 最近 \(day)")
            : String(localized: "\(overview.memoryCount) 条记忆 · 最近 \(day)")
    }
}

/// 待确认的合并建议。Amai 只提出，合并与否由用户决定。
struct MergeSuggestionList: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(model.people.suggestions) { suggestion in
                VStack(alignment: .leading, spacing: 6) {
                    Text("「\(suggestion.kept.displayName)」和「\(suggestion.merged.displayName)」可能是同一个人")
                        .fontWeight(.medium)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = Self.detail(suggestion) {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let reason = suggestion.merge.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        Button("合并…") { model.requestMerge(suggestion) }
                        Button("不是同一个人") { Task { await model.rejectMerge(suggestion) } }
                            .help("这两份档案是不同的人。之后不会再提出这条建议。")
                    }
                    .controlSize(.small)
                    .disabled(model.isReadOnly || model.isWorking)
                    .padding(.top, 4)
                }
            }
            Divider()
                .padding(.top, 4)
        }
        .padding(.horizontal, PageLayout.rowInset)
    }

    /// 两份档案各自的关系与机构：名称相同或相近时，靠它分清说的是哪两份。两边都没有时不显示。
    static func detail(_ suggestion: PersonMergeSuggestion) -> String? {
        let people = [suggestion.kept, suggestion.merged]
        guard people.contains(where: { PersonOrganizer.subtitle($0) != nil }) else { return nil }
        return people.map(PersonText.menuTitle).joined(separator: " / ")
    }
}

/// 检索到的人物（排在检索到的记忆前面）。
struct PeopleSearchLayout: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            MinorHeader(
                model.people.matches.count == 1
                    ? String(localized: "找到 1 位人物")
                    : String(localized: "找到 \(model.people.matches.count) 位人物")
            )
                .padding(.bottom, 8)
            ForEach(model.people.matches) { PersonRow(overview: $0, model: model) }
        }
    }
}

// MARK: - 人物页

/// 一个人的页面：名称与别名、基本信息、这个人在各个分类里关联的记忆、档案的来源与修改记录、合并记录。
/// 每一节只在有内容时出现。点一条记忆，右侧照常打开记忆的详情。
struct PersonPageView: View {
    @Bindable var model: MemoryPageModel
    @State private var contentWidth: CGFloat = PageLayout.readingWidth
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    var body: some View {
        VStack(spacing: 0) {
            backBar
            if let page = model.personPage {
                PageScroll {
                    content(page)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background { escape }
    }

    /// "‹ 人物"：回到人物列表。固定在内容上方，页面滚到哪里都能回去。
    private var backBar: some View {
        Button {
            Task { await model.closePerson() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                Text("人物")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, PageLayout.rowInset)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("回到人物列表")
        .frame(maxWidth: PageLayout.readingWidth, alignment: .leading)
        .padding(.horizontal, PageLayout.horizontalPadding)
        .padding(.top, 4)
        .frame(maxWidth: .infinity)
    }

    /// Esc 回到人物列表。右侧开着详情时 Esc 归详情的关闭按钮，这里不抢。
    @ViewBuilder
    private var escape: some View {
        if model.selection == nil {
            Button("回到人物列表") { Task { await model.closePerson() } }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    private func content(_ page: PersonPage) -> some View {
        let sections = PersonOrganizer.sections(page.memories)
        let attributes = PersonOrganizer.attributeRows(page.person.attributes)
        return VStack(alignment: .leading, spacing: 30) {
            header(page.person)
            if !attributes.isEmpty { basics(attributes) }
            if !sections.relationships.isEmpty {
                memories(String(localized: "与你的关系"), sections.relationships, person: page.person)
            }
            if !sections.conversations.isEmpty {
                memories(String(localized: "重要交流"), sections.conversations, person: page.person)
            }
            if !sections.commitments.isEmpty {
                memories(String(localized: "约定"), sections.commitments, person: page.person)
            }
            if !sections.projects.isEmpty { projects(sections.projects, person: page.person) }
            if !sections.other.isEmpty {
                memories(String(localized: "其他关联记忆"), sections.other, person: page.person, caption: .location)
            }
            if sections.isEmpty {
                Text("还没有关联的记忆。打开任意一条记忆，可以在详情的“相关人物”里把它关联到这个人。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, PageLayout.rowInset)
            }
            if !sections.history.isEmpty {
                MemoryRetiredBlock(model: model, records: sections.history, person: page.person, expanded: $model.people.showsHistory)
            }
            if !page.evidence.isEmpty { evidence(page.evidence) }
            if !page.revisions.isEmpty { revisions(page.revisions) }
            if !page.merges.isEmpty { merges(page) }
        }
    }

    // MARK: 名称与操作

    private func header(_ person: PersonRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // 名称很长、或者右侧开着详情时，操作排到名称下面，不挤压名称。
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    title(person, lines: 1)
                    Spacer(minLength: 12)
                    actions(person)
                }
                VStack(alignment: .leading, spacing: 12) {
                    title(person, lines: 4)
                    actions(person)
                }
            }
            if !person.aliases.isEmpty {
                Text("又名 \(PersonText.list(person.aliases))")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            protection(person)
            if model.selection == nil, model.actionError != nil || model.notice != nil {
                MemoryActionMessage(error: model.actionError, notice: model.notice)
            }
        }
        .padding(.horizontal, PageLayout.rowInset)
    }

    private func title(_ person: PersonRecord, lines: Int) -> some View {
        Text(person.displayName)
            .font(.largeTitle.weight(.semibold))
            .lineLimit(lines)
            .multilineTextAlignment(.leading)
            .textSelection(.enabled)
            .fixedSize(horizontal: lines == 1, vertical: true)
    }

    private func actions(_ person: PersonRecord) -> some View {
        HStack(spacing: 10) {
            Button("编辑") { model.beginEditPerson() }
                .disabled(!editable)
            if model.isReadOnly {
                PrivacyLevelBadge(level: person.privacyLevel)
            } else {
                PrivacyLevelMenu(level: person.privacyLevel, disabled: !editable) { level in
                    Task { await model.setPersonLevel(level) }
                }
            }
            Menu {
                Button("合并其他人物…") { model.beginMergePicker() }
                Divider()
                Button("删除…", role: .destructive) { model.requestDeletePerson() }
            } label: {
                Text("更多")
            }
            .fixedSize()
            .disabled(!editable)
            .help("更多操作")
            if model.isWorking { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder
    private func protection(_ person: PersonRecord) -> some View {
        let reasons = PersonOrganizer.protectionReasons(person)
        if !reasons.isEmpty {
            Label {
                Text("受你的保护（\(PersonText.list(reasons))）：Amai 不会自动改写或删除这份档案。")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "lock.fill")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: 各节

    private func basics(_ rows: [PersonOrganizer.AttributeRow]) -> some View {
        let wide = contentWidth >= 520
        return VStack(alignment: .leading, spacing: 10) {
            GroupHeader(String(localized: "基本信息"))
            VStack(alignment: .leading, spacing: wide ? 8 : 12) {
                ForEach(rows) { row in
                    if wide {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(row.label)
                                .foregroundStyle(.secondary)
                                .frame(width: MemoryProfileLayout.labelWidth, alignment: .leading)
                            value(row)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.label)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            value(row)
                        }
                    }
                }
            }
            .padding(.horizontal, PageLayout.rowInset)
        }
    }

    private func value(_ row: PersonOrganizer.AttributeRow) -> some View {
        Text(row.value)
            .lineSpacing(3)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func memories(
        _ title: String, _ records: [MemoryRecord], person: PersonRecord, caption: MemoryEntryRow.Caption = .date
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            GroupHeader(title)
                .padding(.bottom, 2)
            ForEach(records) { MemoryEntryRow(record: $0, model: model, caption: caption, unlinkFrom: person) }
        }
    }

    private func projects(_ groups: [MemoryOrganizer.Group], person: PersonRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupHeader(String(localized: "相关项目"))
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 2) {
                    MinorHeader(group.title ?? String(localized: "未归入项目"))
                    ForEach(group.memories) { MemoryEntryRow(record: $0, model: model, unlinkFrom: person) }
                }
            }
        }
    }

    private func evidence(_ items: [EvidenceItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider().padding(.horizontal, PageLayout.rowInset)
            GroupHeader(String(localized: "来源证据"))
            Text("这份档案的名称与信息依据的是下面这些内容。每条记忆另有自己的证据，在记忆的详情里。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, PageLayout.rowInset)
            EvidenceSection(phase: .loaded(items, hidden: 0), canOpen: model.canOpenEvidence, showsTitle: false) { model.open($0) }
                .padding(.horizontal, PageLayout.rowInset)
        }
    }

    /// 档案的修改记录：默认收起；展开后从新到旧，每一条是那次修改之前的样子。
    private func revisions(_ revisions: [PersonRevision]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { model.people.showsRevisions.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(model.people.showsRevisions ? 90 : 0))
                    Text("档案的修改记录 · \(revisions.count) 次")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, PageLayout.rowInset)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if model.people.showsRevisions {
                ForEach(Array(revisions.enumerated().reversed()), id: \.offset) { _, revision in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(PersonText.revisionCaption(revision, locale: locale))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(revision.displayName)
                            .font(.callout.weight(.medium))
                        if !revision.aliases.isEmpty {
                            Text("又名 \(PersonText.list(revision.aliases))")
                                .font(.callout)
                        }
                        ForEach(PersonOrganizer.attributeRows(revision.attributes)) { row in
                            (Text(verbatim: "\(row.label)  ").foregroundStyle(.secondary) + Text(row.value))
                                .font(.callout)
                        }
                    }
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, PageLayout.rowInset)
                    .padding(.bottom, 6)
                }
            }
        }
    }

    private func merges(_ page: PersonPage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            GroupHeader(String(localized: "合并记录"))
            ForEach(page.merges) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name.map { String(localized: "已并入：\($0)") } ?? String(localized: "已并入另一份档案"))
                            .fixedSize(horizontal: false, vertical: true)
                        Text((entry.merge.resolvedAt ?? entry.merge.createdAt).formatted(
                            Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)
                        ))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("撤销合并…") { model.requestUndoMerge(entry) }
                        .buttonStyle(.link)
                        .disabled(!editable)
                }
                .padding(.horizontal, PageLayout.rowInset)
            }
        }
    }
}

// MARK: - 记忆详情里的相关人物

/// 这条记忆关联的人物：点名字打开这个人的页面；可以添加（已有的人或新建一个）与解除关联。
struct RelatedPeopleSection: View {
    @Bindable var model: MemoryPageModel
    let record: MemoryRecord

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    var body: some View {
        InspectorSection(title: String(localized: "相关人物")) {
            if model.people.linked.isEmpty {
                Text("这条记忆还没有关联到人物。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.people.linked) { person in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button {
                        Task { await model.showPerson(id: person.id) }
                    } label: {
                        Text(person.displayName)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.link)
                    .help("打开这个人的页面")
                    if let subtitle = PersonOrganizer.subtitle(person) {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if !model.isReadOnly {
                        Button("解除关联…") { model.requestUnlink(person: person, memory: record) }
                            .buttonStyle(.link)
                            .font(.caption)
                            .disabled(!editable)
                    }
                }
            }
            if !model.isReadOnly {
                Menu {
                    ForEach(model.linkablePeople) { overview in
                        Button(PersonText.menuTitle(overview.person)) { Task { await model.linkSelectedMemory(to: overview.id) } }
                    }
                    if !model.linkablePeople.isEmpty { Divider() }
                    Button("新建人物…") { model.beginCreatePerson(linking: record.id) }
                } label: {
                    Text("添加人物")
                }
                .fixedSize()
                .disabled(!editable)
                .padding(.top, 2)
            }
        }
    }
}

// MARK: - 编辑

/// 新建或编辑一份人物档案：名称、别名、推荐的几项信息与自己起名的项。
struct PersonEditorView: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        if let editor = model.people.editor {
            VStack(alignment: .leading, spacing: 12) {
                Text(editor.isCreating ? String(localized: "新建人物") : String(localized: "编辑人物"))
                    .font(.headline)
                Form {
                    Section {
                        TextField("名称", text: binding(\.name, default: ""))
                        if model.personEditorNameIsTaken {
                            Text("已经有一份同名的档案。同名不代表是同一个人：保存之后会是两份独立的档案。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Section("别名") {
                        ForEach(editor.aliases) { alias in
                            HStack {
                                TextField("别名", text: aliasBinding(alias.id), prompt: Text("这个人的另一种称呼"))
                                    .labelsHidden()
                                Button {
                                    model.removePersonAlias(alias.id)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.plain)
                                .help("删除这个别名")
                            }
                        }
                        Button("添加别名") { model.addPersonAlias() }
                            .buttonStyle(.link)
                    }
                    Section("基本信息") {
                        ForEach(PersonAttribute.recommended, id: \.self) { key in
                            TextField(PersonOrganizer.attributeLabel(key), text: recommendedBinding(key), axis: .vertical)
                                .lineLimit(1...4)
                        }
                    }
                    Section("其他信息") {
                        ForEach(editor.custom) { field in
                            HStack {
                                TextField("名称", text: fieldBinding(field.id, \.key))
                                    .labelsHidden()
                                TextField("值", text: fieldBinding(field.id, \.value))
                                    .labelsHidden()
                                Button {
                                    model.removePersonField(field.id)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.plain)
                                .help("删除这一项")
                            }
                        }
                        Button("添加一项") { model.addPersonField() }
                            .buttonStyle(.link)
                    }
                    if editor.isCreating {
                        Section {
                            Picker("隐私等级", selection: binding(\.level, default: .personal)) {
                                ForEach(PrivacyLabels.assignable, id: \.self) { Text(PrivacyLabels.name($0)).tag($0) }
                            }
                            Text(PrivacyLabels.audience(editor.level))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .formStyle(.grouped)
                Text(editor.isCreating
                     ? String(localized: "你建的档案受你的保护：Amai 可以为它关联记忆，但不会改写或删除它。")
                     : String(localized: "保存之后，这份档案受你的保护；修改之前的样子留在档案的修改记录里。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error = editor.error {
                    Label(error.message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("取消", role: .cancel) { model.cancelPersonEditor() }
                        .keyboardShortcut(.cancelAction)
                    Button("保存") { Task { await model.savePersonEditor() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(editor.isSaving)
                }
            }
            .padding(20)
            .frame(width: 520)
            .frame(minHeight: 460, idealHeight: 640, maxHeight: 720)
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<PersonEditor, Value>, default fallback: Value) -> Binding<Value> {
        Binding(get: { model.people.editor?[keyPath: keyPath] ?? fallback }, set: { model.people.editor?[keyPath: keyPath] = $0 })
    }

    private func aliasBinding(_ id: UUID) -> Binding<String> {
        Binding(
            get: { model.people.editor?.aliases.first { $0.id == id }?.text ?? "" },
            set: { value in
                guard let index = model.people.editor?.aliases.firstIndex(where: { $0.id == id }) else { return }
                model.people.editor?.aliases[index].text = value
            }
        )
    }

    private func recommendedBinding(_ key: String) -> Binding<String> {
        Binding(get: { model.people.editor?.recommended[key] ?? "" }, set: { model.people.editor?.recommended[key] = $0 })
    }

    private func fieldBinding(_ id: UUID, _ keyPath: WritableKeyPath<MemoryEditor.Field, String>) -> Binding<String> {
        Binding(
            get: { model.people.editor?.custom.first { $0.id == id }?[keyPath: keyPath] ?? "" },
            set: { value in
                guard let index = model.people.editor?.custom.firstIndex(where: { $0.id == id }) else { return }
                model.people.editor?.custom[index][keyPath: keyPath] = value
            }
        )
    }
}

// MARK: - 合并其他人物

/// "合并其他人物…"：先在其他人物里选一份（可以按名字筛选），再决定合并之后用哪个名称。
struct PersonMergePickerView: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        if let picker = model.people.mergePicker {
            VStack(alignment: .leading, spacing: 12) {
                Text("合并其他人物").font(.headline)
                if let target = picker.target {
                    confirm(picker, target: target)
                } else {
                    choose(picker)
                }
            }
            .padding(20)
            .frame(width: 480)
            .interactiveDismissDisabled(picker.isWorking)
        }
    }

    @ViewBuilder
    private func choose(_ picker: PersonMergePicker) -> some View {
        Text("选出和「\(picker.person.displayName)」是同一个人的另一份档案。")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        TextField("筛选", text: Binding(get: { model.people.mergePicker?.query ?? "" }, set: { model.people.mergePicker?.query = $0 }),
                  prompt: Text("按名称、别名或信息筛选"))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
        let candidates = model.mergeCandidates
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if candidates.isEmpty {
                    Text(picker.query.trimmingCharacters(in: .whitespaces).isEmpty
                         ? String(localized: "没有其他人物。")
                         : String(localized: "没有符合的人物。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, PageLayout.rowInset)
                        .padding(.vertical, 10)
                }
                ForEach(candidates) { overview in
                    SelectableRow(isSelected: false) {
                        model.chooseMergeTarget(overview.id)
                    } content: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(overview.person.displayName).fontWeight(.medium)
                            if let line = PersonText.candidateDetail(overview.person) {
                                Text(line)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            }
        }
        .frame(height: 280)
        HStack {
            Spacer()
            Button("取消", role: .cancel) { model.cancelMergePicker() }
                .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private func confirm(_ picker: PersonMergePicker, target: PersonRecord) -> some View {
        Text("把「\(picker.person.displayName)」和「\(target.displayName)」合并为一个人。")
            .fixedSize(horizontal: false, vertical: true)
        Picker("合并之后的名称", selection: Binding(
            get: { picker.keepsCurrentName }, set: { model.people.mergePicker?.keepsCurrentName = $0 }
        )) {
            Text(PersonText.menuTitle(picker.person)).tag(true)
            Text(PersonText.menuTitle(target)).tag(false)
        }
        .pickerStyle(.radioGroup)
        .disabled(picker.isWorking)
        Text(PersonPromptText.mergeExplanation)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let error = picker.error {
            Label(error.message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Button("重新选择") { model.chooseMergeTarget(nil) }
                .disabled(picker.isWorking)
            Spacer()
            if picker.isWorking { ProgressView().controlSize(.small) }
            Button("取消", role: .cancel) { model.cancelMergePicker() }
                .keyboardShortcut(.cancelAction)
                .disabled(picker.isWorking)
            Button("合并") { Task { await model.confirmMergePicker() } }
                .keyboardShortcut(.defaultAction)
                .disabled(picker.isWorking)
        }
    }
}

// MARK: - 面板与确认

/// 人物的两个面板（编辑、合并其他人物）与一个确认对话框（合并建议、撤销合并、解除关联、删除、识别人物）。
private struct PeoplePresentation: ViewModifier {
    @Bindable var model: MemoryPageModel

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { model.people.editor != nil }, set: { if !$0 { model.cancelPersonEditor() } })) {
                PersonEditorView(model: model)
            }
            .sheet(isPresented: Binding(get: { model.people.mergePicker != nil }, set: { if !$0 { model.cancelMergePicker() } })) {
                PersonMergePickerView(model: model)
            }
            .confirmationDialog(
                model.people.prompt.map(PersonPromptText.title) ?? "",
                isPresented: Binding(get: { model.people.prompt != nil }, set: { if !$0 { model.cancelPersonPrompt() } }),
                titleVisibility: .visible,
                presenting: model.people.prompt
            ) { prompt in
                switch prompt {
                case .merge(let suggestion):
                    if PersonName.key(suggestion.kept.displayName) == PersonName.key(suggestion.merged.displayName) {
                        Button("合并") { Task { await model.confirmPersonPrompt() } }
                    } else {
                        // 合并之后用哪个名称由用户决定；另一份的名称成为别名。
                        Button("合并，名称用「\(suggestion.kept.displayName)」") {
                            Task { await model.confirmPersonPrompt(keeping: suggestion.kept.id) }
                        }
                        Button("合并，名称用「\(suggestion.merged.displayName)」") {
                            Task { await model.confirmPersonPrompt(keeping: suggestion.merged.id) }
                        }
                    }
                case .undoMerge:
                    Button("撤销合并") { Task { await model.confirmPersonPrompt() } }
                case .unlink:
                    Button("解除关联") { Task { await model.confirmPersonPrompt() } }
                case .delete:
                    Button("删除", role: .destructive) { Task { await model.confirmPersonPrompt() } }
                case .identify:
                    Button("开始识别") { Task { await model.confirmPersonPrompt() } }
                }
                Button("取消", role: .cancel) { model.cancelPersonPrompt() }
            } message: { prompt in
                Text(PersonPromptText.message(prompt))
            }
    }
}

extension View {
    func peoplePresentation(_ model: MemoryPageModel) -> some View {
        modifier(PeoplePresentation(model: model))
    }
}

/// 各种确认的标题与说明。每一条都说清楚会发生什么、能不能撤销、Amai 之后会不会自己改回来。
enum PersonPromptText {
    static func title(_ prompt: PersonPrompt) -> String {
        switch prompt {
        case .merge(let suggestion):
            String(localized: "把「\(suggestion.kept.displayName)」和「\(suggestion.merged.displayName)」合并为一个人？")
        case .undoMerge(let entry, _):
            entry.name.map { String(localized: "撤销与「\($0)」的合并？") } ?? String(localized: "撤销这次合并？")
        case .unlink(let person, _):
            String(localized: "解除这条记忆与「\(person.displayName)」的关联？")
        case .delete(let person, _):
            String(localized: "删除「\(person.displayName)」的档案？")
        case .identify:
            String(localized: "从已有的记忆里识别人物？")
        }
    }

    static var mergeExplanation: String {
        String(localized: "合并之后只剩一份档案：另一份的名称与别名成为它的别名，它没有的信息会补上，两边关联的记忆与来源合在一起。合并可以撤销——在保留下来的那份档案的“合并记录”里。")
    }

    static func message(_ prompt: PersonPrompt) -> String {
        switch prompt {
        case .merge:
            return mergeExplanation
        case .undoMerge(let entry, let person):
            let name = entry.name ?? String(localized: "被并入的那份档案")
            return String(localized: "「\(name)」会恢复成一份独立的档案，连同它原来的名称、别名、信息与关联的记忆。合并之后新关联到「\(person.displayName)」的记忆留在这里。撤销之后，Amai 不会再建议合并这两份档案。")
        case .unlink(let person, _):
            return String(localized: "记忆本身会保留，只是不再出现在「\(person.displayName)」的页面上。Amai 之后不会自己再把它关联回去；你随时可以在这条记忆的详情里重新关联。")
        case .delete(_, let memoryCount):
            return memoryCount > 0
                ? String(localized: "档案连同它的修改记录与合并记录会被删除，无法恢复。关联的 \(memoryCount) 条记忆会保留，只是不再关联到这个人。Amai 之后不会自己再用这个名称建立档案。")
                : String(localized: "档案连同它的修改记录与合并记录会被删除，无法恢复。记忆不受影响。Amai 之后不会自己再用这个名称建立档案。")
        case .identify:
            return String(localized: "Amai 会让记忆生成所用的模型读一遍已有的记忆，为其中提到的人建立档案并关联。用的是你为记忆生成选定的模型——它可能是你已经授权的云端模型，这时记忆的文字会发送给它。")
        }
    }
}

/// 人物界面上几处共用的文字。
enum PersonText {
    /// "甲、乙、丙"：分隔符随界面语言。
    static func list(_ items: [String]) -> String {
        items.joined(separator: String(localized: "、"))
    }

    /// 菜单与单选里的一项：名称，加上关系与机构（同名的人靠它分清）。
    static func menuTitle(_ person: PersonRecord) -> String {
        PersonOrganizer.subtitle(person).map { String(localized: "\(person.displayName)（\($0)）") } ?? person.displayName
    }

    /// 候选人物名称下面的一行：别名，以及关系与机构。
    static func candidateDetail(_ person: PersonRecord) -> String? {
        let parts = [person.aliases.isEmpty ? nil : list(person.aliases), PersonOrganizer.subtitle(person)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 修改记录里一条的说明：那次修改是谁在什么时候做的。下面列的是修改之前的样子。
    static func revisionCaption(_ revision: PersonRevision, locale: Locale) -> String {
        let time = revision.changedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
        return revision.changedBy == WriteAuthor.user.storageValue
            ? String(localized: "\(time) 你修改之前")
            : String(localized: "\(time) Amai 修改之前")
    }
}
