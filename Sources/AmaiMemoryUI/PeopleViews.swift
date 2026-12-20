import AmaiCore
import AmaiModels
import SwiftUI

// 记忆页里的人物（ADR-0016）：社交分类的人物名片、人物页、记忆详情里的"相关人物"，以及编辑、合并与各种确认。
//
// 排版沿用主窗口的约定（`MainWindowStyle.swift`）：浅灰的底上放卡片。人物是这一页的主角——
// 列表是一张张名片（名称首字的圆形标记、名称、关系与机构），人物页是一份档案（名片在上，基本信息在侧，
// 和这个人有关的记忆按性质分成几张卡片）。合并建议、还没有关联到人物的记忆这类需要整理的内容排在人物后面，不抢位置。
// 圆形标记只是名称的首字，颜色是中性的：不按人着色、不放头像、不做统计图表。
// 界面只呈现存储层给出的内容：谁关联了哪条记忆、哪两份档案可能是同一个人，都不在这里判断。
// 所有状态与操作都在 `MemoryPageModel`（`MemoryPageModel+People.swift`）里。

// MARK: - 社交分类：人物

/// 社交分类的默认内容：人物名片（最近有动静的在前），然后是"待整理"——待确认的合并建议、还没有关联到人物的记忆，
/// 最后是已撤下的记忆。
struct SocialPeopleLayout: View {
    @Bindable var model: MemoryPageModel
    @Environment(\.locale) private var locale

    /// "尚未关联人物"先只显示这么多条：有人物时它是次要内容，少显示几条；没有人物时它是这一页的主要内容，多显示一些。
    static func unlinkedPreview(hasPeople: Bool) -> Int { hasPeople ? 5 : 20 }

    var body: some View {
        if !model.notes.isEmpty { MemoryNotesBlock(notes: model.notes) }
        people
        pending
        if !model.retired.isEmpty {
            MemoryRetiredBlock(model: model, records: model.retired, expanded: model.expansion("retired"))
        }
    }

    /// 人物很多时先显示这么多张名片（最近有动静的在前），其余的点"显示全部"。
    static let peoplePreview = 18

    private var people: some View {
        let all = model.people.overview
        let collapsible = all.count > Self.peoplePreview + 3
        let expanded = !collapsible || model.isExpanded("people")
        return VStack(alignment: .leading, spacing: 10) {
            BoardHeading(
                title: String(localized: "人物"),
                detail: model.people.overview.isEmpty ? nil : MemoryCountText.people(model.people.overview.count)
            )
            if model.people.overview.isEmpty {
                Card(padding: 16) {
                    Text("还没有人物档案。Amai 整理记忆时会记下其中提到的人；你也可以用右上角的“+”自己新建。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                PersonCardGrid(people: expanded ? all : Array(all.prefix(Self.peoplePreview)), model: model)
                if collapsible {
                    DisclosureLine(title: expanded ? String(localized: "收起") : MemoryCountText.showAllPeople(all.count), expanded: expanded) {
                        model.toggleExpanded("people")
                    }
                    .padding(.leading, BoardLayout.inset - CardLayout.inset)
                }
            }
        }
    }

    /// 需要用户过目的内容：合并建议与没有关联到任何人的社交记忆。后者一条都不能少——先显示前面的一部分，
    /// 其余的点"显示全部"；条数不多时直接全部列出。
    @ViewBuilder
    private var pending: some View {
        let records = model.unlinkedSocial
        let showsUnlinked = !records.isEmpty || model.people.identification != .idle
        if !model.people.suggestions.isEmpty || showsUnlinked {
            VStack(alignment: .leading, spacing: 10) {
                if !model.people.overview.isEmpty {
                    BoardHeading(title: String(localized: "待整理"), minor: true)
                }
                MergeSuggestionList(model: model)
                if showsUnlinked { unlinked(records) }
            }
            .padding(.top, model.people.overview.isEmpty ? 0 : 12)
        }
    }

    private func unlinked(_ records: [MemoryRecord]) -> some View {
        let language = MemoryOrganizer.language(for: locale)
        let ordered = MemoryOrganizer.sections(records, category: "social", language: language).flatMap(\.memories)
        let preview = Self.unlinkedPreview(hasPeople: !model.people.overview.isEmpty)
        let collapsible = ordered.count > preview + 1
        let hidesSelection = ordered.dropFirst(preview).contains { $0.id == model.selection }
        let expanded = !collapsible || model.isExpanded("unlinked") || hidesSelection
        let shown = expanded ? ordered : Array(ordered.prefix(preview))
        return Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(
                    String(localized: "尚未关联人物"), symbol: "tray",
                    detail: records.isEmpty ? nil : MemoryCountText.items(records.count)
                )
                Group {
                    if model.canIdentifyPeople {
                        IdentifyPeopleLine(model: model, count: records.count)
                    } else if !records.isEmpty {
                        Text("这些记忆还没有关联到任何人。打开一条记忆，可以在详情里为它关联人物。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, CardLayout.inset)
                    }
                }
                .padding(.bottom, 4)
                ForEach(MemoryOrganizer.sections(shown, category: "social", language: language)) { group in
                    CardSubheading(group.title ?? String(localized: "其他"))
                    ForEach(group.memories) { MemoryEntryRow(record: $0, model: model) }
                }
                if collapsible, !hidesSelection {
                    DisclosureLine(
                        title: expanded ? String(localized: "收起") : String(localized: "显示全部 \(ordered.count) 条"),
                        expanded: expanded
                    ) { model.toggleExpanded("unlinked") }
                    .padding(.top, 2)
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
        .padding(.horizontal, CardLayout.inset)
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

/// 名称首字的圆形标记：让人物一眼和普通的记忆条目区分开。中性的颜色，不按人着色。
struct Monogram: View {
    let name: String
    var size: CGFloat = 40

    var body: some View {
        Text(verbatim: PersonText.initials(name))
            .font(.system(size: size * 0.4, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(width: size, height: size)
            .background(Color.primary.opacity(0.07), in: Circle())
            .accessibilityHidden(true)
    }
}

/// 一排排人物名片：按宽度自动排成两到三列。
struct PersonCardGrid: View {
    let people: [PersonOverview]
    @Bindable var model: MemoryPageModel

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 250), spacing: PageLayout.cardSpacing, alignment: .top)],
            alignment: .leading, spacing: PageLayout.cardSpacing
        ) {
            ForEach(people) { PersonCard(overview: $0, model: model) }
        }
    }
}

/// 一张人物名片：圆形标记、名称与别名、关系与机构、关联了多少条记忆与最近是哪一天。点开是这个人的页面。
/// 名片的高度是固定的，一排名片才整齐；放不下的别名截断，完整的在人物页上。
struct PersonCard: View {
    let overview: PersonOverview
    @Bindable var model: MemoryPageModel
    @State private var hovering = false
    @Environment(\.locale) private var locale

    static let height: CGFloat = 80

    var body: some View {
        Button {
            Task { await model.showPerson(id: overview.id) }
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Monogram(name: overview.person.displayName, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    name
                    if let subtitle = PersonOrganizer.subtitle(overview.person) {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 5) {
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
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
            .background(Surface.card, in: RoundedRectangle(cornerRadius: Card<EmptyView>.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Card<EmptyView>.radius, style: .continuous)
                    .strokeBorder(hovering ? Color.primary.opacity(0.2) : Surface.cardBorder, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: Card<EmptyView>.radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var name: some View {
        let aliases = overview.person.aliases
        let tail = aliases.isEmpty
            ? Text(verbatim: "")
            : Text(verbatim: "  " + PersonText.list(aliases)).font(.callout).foregroundStyle(.secondary)
        return (Text(overview.person.displayName).font(.headline) + tail)
            .lineLimit(1)
            .truncationMode(.tail)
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

/// 待确认的合并建议：一条建议一张小卡片。Amai 只提出，合并与否由用户决定。
struct MergeSuggestionList: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        ForEach(model.people.suggestions) { suggestion in
            Card(padding: 14) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "arrow.triangle.merge")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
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
                        .padding(.top, 6)
                    }
                }
            }
        }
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
        VStack(alignment: .leading, spacing: 10) {
            BoardHeading(
                title: model.people.matches.count == 1
                    ? String(localized: "找到 1 位人物")
                    : String(localized: "找到 \(model.people.matches.count) 位人物"),
                minor: true
            )
            PersonCardGrid(people: model.people.matches, model: model)
        }
        .padding(.bottom, 8)
    }
}

// MARK: - 人物页

/// 一个人的档案：最上面是名片（圆形标记、名称、关系与机构、别名与操作）；宽度够时基本信息在左侧一栏，
/// 右边是和这个人有关的记忆——与你的关系、重要交流、约定、相关项目、其他，各一张卡片；
/// 最后是"档案记录"（档案本身的来源证据、修改记录、合并记录），默认收起。每一部分只在有内容时出现。
/// 点一条记忆，右侧照常打开记忆的详情。
struct PersonPageView: View {
    @Bindable var model: MemoryPageModel
    @State private var contentWidth: CGFloat = PageLayout.boardWidth
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    /// 基本信息排到左侧一栏所需的最小内容宽度，与那一栏的宽度。
    static let sideColumnThreshold: CGFloat = 660
    static let sideColumnWidth: CGFloat = 250

    var body: some View {
        VStack(spacing: 0) {
            backBar
            if let page = model.personPage {
                ScrollViewReader { proxy in
                    PageScroll {
                        content(page)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                    }
                    .revealsSelection(model.selection, with: proxy)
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
            .padding(.horizontal, BoardLayout.inset)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("回到人物列表")
        .frame(maxWidth: PageLayout.boardWidth, alignment: .leading)
        .padding(.horizontal, PageLayout.padding(forWidth: contentWidth + 2 * PageLayout.narrowPadding))
        .padding(.top, 6)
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
        let side = contentWidth >= Self.sideColumnThreshold && !attributes.isEmpty
        return VStack(alignment: .leading, spacing: PageLayout.cardSpacing) {
            header(page.person)
            if side {
                HStack(alignment: .top, spacing: PageLayout.cardSpacing) {
                    basics(attributes, stacked: true)
                        .frame(width: Self.sideColumnWidth)
                    VStack(alignment: .leading, spacing: PageLayout.cardSpacing) {
                        memories(sections, page: page)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                if !attributes.isEmpty { basics(attributes, stacked: contentWidth < 460) }
                memories(sections, page: page)
            }
        }
    }

    @ViewBuilder
    private func memories(_ sections: PersonOrganizer.Sections, page: PersonPage) -> some View {
        let person = page.person
        if !sections.relationships.isEmpty {
            card(String(localized: "与你的关系"), key: "relationships", sections.relationships, person: person)
        }
        if !sections.conversations.isEmpty {
            card(String(localized: "重要交流"), key: "conversations", sections.conversations, person: person)
        }
        if !sections.commitments.isEmpty {
            card(String(localized: "约定"), key: "commitments", sections.commitments, person: person)
        }
        if !sections.projects.isEmpty { projects(sections.projects, person: person) }
        if !sections.other.isEmpty {
            MemorySectionCard(
                model: model, title: String(localized: "其他关联记忆"), symbol: "square.stack",
                memories: sections.other, caption: .location, unlinkFrom: person
            )
        }
        if sections.isEmpty {
            Card(padding: 16) {
                Text("还没有关联的记忆。打开任意一条记忆，可以在详情的“相关人物”里把它关联到这个人。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if !sections.history.isEmpty {
            MemoryRetiredBlock(model: model, records: sections.history, person: person, expanded: $model.people.showsHistory)
        }
        if !page.evidence.isEmpty || !page.revisions.isEmpty || !page.merges.isEmpty { records(page) }
    }

    // MARK: 名片与操作

    private func header(_ person: PersonRecord) -> some View {
        Card(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                // 名称很长、或者右侧开着详情时，操作排到名称下面，不挤压名称。
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 16) {
                        Monogram(name: person.displayName, size: 64)
                        identity(person, lines: 1)
                        Spacer(minLength: 12)
                        actions(person)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .center, spacing: 14) {
                            Monogram(name: person.displayName, size: 52)
                            identity(person, lines: 4)
                        }
                        actions(person)
                    }
                }
                if model.selection == nil, model.actionError != nil || model.notice != nil {
                    MemoryActionMessage(error: model.actionError, notice: model.notice)
                }
            }
        }
    }

    /// 名称，下面是关系与机构、别名、受保护的标记。
    private func identity(_ person: PersonRecord, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(person.displayName)
                .font(.system(size: 26, weight: .semibold))
                .lineLimit(lines)
                .multilineTextAlignment(.leading)
                .textSelection(.enabled)
                .fixedSize(horizontal: lines == 1, vertical: true)
            if let subtitle = PersonOrganizer.subtitle(person) {
                Text(subtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(lines == 1 ? 1 : 3)
                    .fixedSize(horizontal: lines == 1, vertical: true)
            }
            if !person.aliases.isEmpty {
                Text("又名 \(PersonText.list(person.aliases))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(lines == 1 ? 1 : 3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: lines == 1, vertical: true)
            }
            protection(person)
        }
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
                Text("受你的保护（\(PersonText.list(reasons))）")
            } icon: {
                Image(systemName: "lock.fill")
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.top, 1)
            .help("Amai 不会自动改写或删除这份档案。")
        }
    }

    // MARK: 各张卡片

    /// 基本信息。在左侧一栏或很窄时，每一项的名称在上、内容在下；否则名称在左、内容在右。
    private func basics(_ rows: [PersonOrganizer.AttributeRow], stacked: Bool) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(String(localized: "基本信息"), symbol: "person.text.rectangle")
                VStack(alignment: .leading, spacing: stacked ? 11 : 8) {
                    ForEach(rows) { row in
                        if stacked {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.label)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                value(row)
                            }
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(row.label)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 96, alignment: .leading)
                                value(row)
                            }
                        }
                    }
                }
                .padding(.horizontal, CardLayout.inset)
                .padding(.top, 4)
                .padding(.bottom, 10)
            }
        }
    }

    private func value(_ row: PersonOrganizer.AttributeRow) -> some View {
        Text(row.value)
            .lineSpacing(3)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card(_ title: String, key: String, _ records: [MemoryRecord], person: PersonRecord) -> some View {
        MemorySectionCard(
            model: model, title: title, symbol: MemoryOrganizer.symbol(category: "social", key: key),
            memories: records, unlinkFrom: person
        )
    }

    private func projects(_ groups: [MemoryOrganizer.Group], person: PersonRecord) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(String(localized: "相关项目"), symbol: "briefcase")
                ForEach(groups) { group in
                    CardSubheading(group.title ?? String(localized: "未归入项目"))
                    ForEach(group.memories) { MemoryEntryRow(record: $0, model: model, unlinkFrom: person) }
                }
            }
        }
    }

    /// 档案记录：这份档案本身（不是它关联的记忆）的来源证据、修改记录与合并记录。前两项默认收起。
    private func records(_ page: PersonPage) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(String(localized: "档案记录"), symbol: "clock.arrow.circlepath")
                if !page.evidence.isEmpty { evidence(page.evidence) }
                if !page.revisions.isEmpty { revisions(page.revisions) }
                if !page.merges.isEmpty { merges(page) }
            }
            .padding(.bottom, 4)
        }
    }

    @ViewBuilder
    private func evidence(_ items: [EvidenceItem]) -> some View {
        DisclosureLine(title: String(localized: "来源证据 · \(items.count) 条"), expanded: model.people.showsEvidence) {
            model.people.showsEvidence.toggle()
        }
        if model.people.showsEvidence {
            VStack(alignment: .leading, spacing: 10) {
                Text("这份档案的名称与信息依据的是下面这些内容。每条记忆另有自己的证据，在记忆的详情里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                EvidenceSection(phase: .loaded(items, hidden: 0), canOpen: model.canOpenEvidence, showsTitle: false) { model.open($0) }
            }
            .padding(.horizontal, CardLayout.inset)
            .padding(.leading, 15)
            .padding(.bottom, 8)
        }
    }

    /// 档案的修改记录：展开后从新到旧，每一条是那次修改之前的样子。
    @ViewBuilder
    private func revisions(_ revisions: [PersonRevision]) -> some View {
        DisclosureLine(title: String(localized: "档案的修改记录 · \(revisions.count) 次"), expanded: model.people.showsRevisions) {
            model.people.showsRevisions.toggle()
        }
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
                .padding(.horizontal, CardLayout.inset)
                .padding(.leading, 15)
                .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    private func merges(_ page: PersonPage) -> some View {
        CardSubheading(String(localized: "合并记录"))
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
            .padding(.horizontal, CardLayout.inset)
            .padding(.vertical, 5)
        }
    }
}

// MARK: - 记忆详情里的相关人物

/// 这条记忆关联的人物：一人一行（圆形标记、名称、关系与机构），点开是这个人的页面；右侧可以解除关联。
/// 标题右侧的"+"添加人物（已有的人或新建一个）。
struct RelatedPeopleSection: View {
    @Bindable var model: MemoryPageModel
    let record: MemoryRecord

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    var body: some View {
        InspectorSection(title: String(localized: "相关人物")) {
            if !model.isReadOnly {
                Menu {
                    ForEach(model.linkablePeople) { overview in
                        Button(PersonText.menuTitle(overview.person)) { Task { await model.linkSelectedMemory(to: overview.id) } }
                    }
                    if !model.linkablePeople.isEmpty { Divider() }
                    Button("新建人物…") { model.beginCreatePerson(linking: record.id) }
                } label: {
                    Label("添加人物", systemImage: "plus")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(!editable)
                .help("添加人物")
            }
        } content: {
            if model.people.linked.isEmpty {
                Text("这条记忆还没有关联到人物。")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
            ForEach(model.people.linked) { person in
                HStack(alignment: .center, spacing: 9) {
                    Button {
                        Task { await model.showPerson(id: person.id) }
                    } label: {
                        HStack(alignment: .center, spacing: 9) {
                            Monogram(name: person.displayName, size: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(person.displayName)
                                    .font(.callout.weight(.medium))
                                    .multilineTextAlignment(.leading)
                                if let subtitle = PersonOrganizer.subtitle(person) {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("打开这个人的页面")
                    if !model.isReadOnly {
                        Button {
                            model.requestUnlink(person: person, memory: record)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!editable)
                        .help("解除关联…")
                        .accessibilityLabel(Text("解除关联…"))
                    }
                }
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

    /// 圆形标记里的字：拉丁字母的名称取前后两个词的首字母（"Mia Chen" → "MC"），其余的取第一个字（"佐藤 诚" → "佐"）。
    static func initials(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        guard first.isASCII, first.isLetter else { return String(first) }
        let words = trimmed.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "." }).filter { $0.first?.isLetter == true }
        let letters = words.count > 1 ? [words.first, words.last].compactMap { $0?.first } : [first]
        return String(letters).uppercased()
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
