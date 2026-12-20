import AmaiCore
import AmaiModels
import SwiftUI

// 记忆页各个分类的排版。每个分类按内容的性质组织成卡片（`Card`），不是同一种列表换个标题：
// 综合是个人信息页，工作按项目，目标按"现在要做的 / 已经定下的 / 做完的"，健康按小节带日期，财务把余额与流水分开。
// 分组只用数据里已有的字段（`MemoryOrganizer`），不调用模型、不推断。社交分类按人物，在 `PeopleViews.swift`。

// MARK: - 一个小节的卡片

/// 一张卡片：标题加上一组记忆。大多数分类的小节都用它。
struct MemorySectionCard: View {
    /// 标题右侧的一个去处（综合里的"工作概况"可以去工作分类）。
    struct Link {
        let title: String
        let action: () -> Void
    }

    @Bindable var model: MemoryPageModel
    let title: String
    var symbol: String?
    var detail: String?
    let memories: [MemoryRecord]
    var caption = MemoryEntryRow.Caption.date
    var style = MemoryEntryRow.Style.regular
    var dimmed = false
    var unlinkFrom: PersonRecord?
    var link: Link?
    /// 给了键就可以折叠：条目很多的小节只先显示前面的一部分，其余的点"显示全部"。展开状态记在 `MemoryPageModel.expanded` 里。
    var collapseKey: String?

    /// 可以折叠的小节收起时显示的条数。只多出一两条时不收。
    static let previewCount = 8

    var body: some View {
        let collapsible = collapseKey != nil && memories.count > Self.previewCount + 2
        // 选中的那一条在收起的部分里时也展开：详情开着，列表里却找不到它，会让人摸不着头脑。
        let hidesSelection = collapsible && memories.dropFirst(Self.previewCount).contains { $0.id == model.selection }
        let expanded = !collapsible || hidesSelection || model.isExpanded(collapseKey ?? "")
        let shown = expanded ? memories : Array(memories.prefix(Self.previewCount))
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: title, symbol: symbol, detail: detail) {
                    if let link {
                        Button(action: link.action) {
                            HStack(spacing: 3) {
                                Text(link.title)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("打开这个分类")
                    }
                }
                ForEach(shown) { record in
                    MemoryEntryRow(record: record, model: model, caption: caption, style: style, dimmed: dimmed, unlinkFrom: unlinkFrom)
                }
                if collapsible, !hidesSelection, let collapseKey {
                    DisclosureLine(
                        title: expanded ? String(localized: "收起") : String(localized: "显示全部 \(memories.count) 条"),
                        expanded: expanded
                    ) { model.toggleExpanded(collapseKey) }
                }
            }
        }
    }
}

/// 卡片里再分出来的一小组的名称（项目名、社交的小节名）。
struct CardSubheading: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, CardLayout.inset)
            .padding(.top, 8)
            .padding(.bottom, 1)
    }
}

// MARK: - 综合

/// 综合：个人信息页。"当前状态"是这一页的开头，字大一号、占满一行；其余小节各一张卡片，宽度够时排成两栏。
/// 这里不写日期：这些是相对稳定的信息，每条都标一个日期只会像一张表。日期在详情里。
struct MemoryProfileLayout: View {
    @Bindable var model: MemoryPageModel
    let groups: [MemoryOrganizer.Group]
    let twoColumns: Bool

    var body: some View {
        let lead = groups.first { $0.key == "status" }
        let rest = groups.filter { $0.key != "status" }
        if let lead {
            MemorySectionCard(
                model: model, title: lead.title ?? "", symbol: MemoryOrganizer.symbol(category: "general", key: lead.key),
                memories: lead.memories, caption: .none, style: .lead
            )
        }
        CardColumns(items: rest, twoColumns: twoColumns, weight: { Self.weight($0) }) { group in
            MemorySectionCard(
                model: model, title: group.title ?? String(localized: "其他"),
                symbol: MemoryOrganizer.symbol(category: "general", key: group.key),
                memories: group.memories, caption: .none, link: link(group), collapseKey: "section:\(group.id)"
            )
        }
    }

    /// 分栏时估高度只算收起时看得见的那几条。
    static func weight(_ group: MemoryOrganizer.Group) -> Double {
        let collapsed = group.memories.count > MemorySectionCard.previewCount + 2
        return MemoryOrganizer.weight(collapsed ? Array(group.memories.prefix(MemorySectionCard.previewCount)) : group.memories)
    }

    /// "工作概况"这样的小节是对另一个分类的概括：给一个去那个分类的入口。
    private func link(_ group: MemoryOrganizer.Group) -> MemorySectionCard.Link? {
        guard let target = MemoryOrganizer.overviewTarget(generalSection: group.key) else { return nil }
        return MemorySectionCard.Link(title: MemoryLabels.categoryName(target)) {
            Task { await model.show(category: target) }
        }
    }
}

// MARK: - 工作

/// 工作：一个项目一张卡片，最近有变化的项目在前。条目多的项目只先显示最近的几条，其余的点开再看——
/// 一页里先看到的是"有哪些项目、各自最近怎样"，而不是所有项目的所有条目。
struct MemoryProjectsLayout: View {
    @Bindable var model: MemoryPageModel
    let groups: [MemoryOrganizer.Group]
    @Environment(\.locale) private var locale

    /// 收起时显示的条数。只多出一条时不收：为了藏一条而多一个按钮不值得。
    static let previewCount = 3

    var body: some View {
        ForEach(groups) { group in
            let key = "project:\(group.id)"
            let collapsible = group.memories.count > Self.previewCount + 1
            // 选中的那一条在收起的部分里时也展开：详情开着，列表里却找不到它，会让人摸不着头脑。
            let hidesSelection = group.memories.dropFirst(Self.previewCount).contains { $0.id == model.selection }
            let expanded = !collapsible || model.isExpanded(key) || hidesSelection
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    CardHeader(group.title ?? String(localized: "未归入项目"), detail: detail(group), prominent: true)
                    ForEach(expanded ? group.memories : Array(group.memories.prefix(Self.previewCount))) {
                        MemoryEntryRow(record: $0, model: model)
                    }
                    if collapsible, !hidesSelection {
                        DisclosureLine(
                            title: expanded ? String(localized: "收起") : String(localized: "显示全部 \(group.memories.count) 条"),
                            expanded: expanded
                        ) { model.toggleExpanded(key) }
                    }
                }
            }
        }
    }

    /// "8 条 · 最近更新于 12月5日"。
    private func detail(_ group: MemoryOrganizer.Group) -> String? {
        guard let latest = group.memories.first?.updatedAt else { return nil }
        let day = DayText.monthDay(latest, now: model.currentTime, calendar: model.displayCalendar, locale: locale)
        return "\(MemoryCountText.items(group.memories.count)) · \(String(localized: "最近更新于 \(day)"))"
    }
}

// MARK: - 目标

/// 目标：长期目标是这一页的开头；计划、决策与自定义的小节宽度够时并排；已完成的单独一张、用次要颜色；
/// 已撤下的在页面最下面收起。不显示完成百分比——数据里没有，也不去推断。
struct MemoryGoalsLayout: View {
    @Bindable var model: MemoryPageModel
    let groups: [MemoryOrganizer.Group]
    let twoColumns: Bool

    var body: some View {
        let longTerm = groups.first { $0.key == "long-term" }
        let done = groups.first { $0.key == "done" }
        let rest = groups.filter { $0.key != "long-term" && $0.key != "done" }
        if let longTerm {
            card(longTerm, style: .lead)
        }
        CardColumns(items: rest, twoColumns: twoColumns, weight: { MemoryProfileLayout.weight($0) }) { card($0) }
        if let done {
            card(done, dimmed: true)
        }
    }

    private func card(_ group: MemoryOrganizer.Group, style: MemoryEntryRow.Style = .regular, dimmed: Bool = false) -> some View {
        MemorySectionCard(
            model: model, title: group.title ?? String(localized: "其他"),
            symbol: MemoryOrganizer.symbol(category: "goals", key: group.key),
            memories: group.memories, style: style, dimmed: dimmed, collapseKey: "section:\(group.id)"
        )
    }
}

// MARK: - 健康（以及没有人物时的社交）

/// 按小节的卡片，宽度够时两栏；每条带日期（健康信息要看得出是什么时候的）。
struct MemorySectionsLayout: View {
    @Bindable var model: MemoryPageModel
    let category: String
    let groups: [MemoryOrganizer.Group]
    let twoColumns: Bool

    var body: some View {
        CardColumns(items: groups, twoColumns: twoColumns, weight: { MemoryProfileLayout.weight($0) }) { group in
            MemorySectionCard(
                model: model, title: group.title ?? String(localized: "其他"),
                symbol: MemoryOrganizer.symbol(category: category, key: group.key),
                memories: group.memories, collapseKey: "section:\(group.id)"
            )
        }
    }
}

// MARK: - 财务

/// 财务：先是"现在有多少"——各小节里有截至日金额的条目（余额、资产、持仓）各一张卡片，数字最显眼；
/// 然后按小节是一笔一笔的记录。同一个日期、同一个金额只出现一次（`MemoryOrganizer.financeDisplay`）：
/// 句子里已经写着的，把金额那一处加重；句子里没有的，才由结构化字段补在旁边。句子本身不改写。
/// 不做合计：币种与口径可能不同，加起来的数字没有依据。
struct MemoryFinanceLayout: View {
    @Bindable var model: MemoryPageModel
    let groups: [MemoryOrganizer.Group]

    private struct Balance: Identifiable {
        let record: MemoryRecord
        let group: MemoryOrganizer.Group
        var id: String { record.id }
    }

    var body: some View {
        let parts = groups.map { (group: $0, split: MemoryOrganizer.balances($0.memories)) }
        let balances = parts.flatMap { part in part.split.balances.map { Balance(record: $0, group: part.group) } }
        if !balances.isEmpty {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 230), spacing: PageLayout.cardSpacing, alignment: .top)],
                alignment: .leading, spacing: PageLayout.cardSpacing
            ) {
                ForEach(balances) { balance in
                    BalanceTile(
                        record: balance.record, model: model,
                        label: balance.group.title ?? String(localized: "其他"),
                        symbol: MemoryOrganizer.symbol(category: "finance", key: balance.group.key)
                    )
                }
            }
        }
        ForEach(parts, id: \.group.id) { part in
            if !part.split.entries.isEmpty {
                MemorySectionCard(
                    model: model, title: part.group.title ?? String(localized: "其他"),
                    symbol: MemoryOrganizer.symbol(category: "finance", key: part.group.key),
                    memories: part.split.entries, collapseKey: "section:\(part.group.id)"
                )
            }
        }
    }
}

/// 一个"现在有多少"的数字，自成一张卡片：属于哪个小节、数字、说的是什么、截至哪一天。点开是这条记忆的详情。
/// 句子里写着金额时，卡片就是这句话，金额那一处放大；句子里没有金额时，数字单独一行，下面是这句话。
struct BalanceTile: View {
    let record: MemoryRecord
    @Bindable var model: MemoryPageModel
    let label: String
    var symbol: String?
    @State private var hovering = false
    @Environment(\.locale) private var locale

    private var isSelected: Bool { model.selection == record.id }

    var body: some View {
        let finance = MemoryOrganizer.financeDisplay(record)
        let shape = RoundedRectangle(cornerRadius: Card<EmptyView>.radius, style: .continuous)
        Button {
            Task { await model.select(isSelected ? nil : record.id) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 11, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    Text(label)
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                if let finance { statement(finance) }
                Spacer(minLength: 0)
                footnote(finance)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 112, maxHeight: 112, alignment: .topLeading)
            .background(Surface.card, in: shape)
            .background(isSelected ? Color.accentColor.opacity(0.14) : .clear, in: shape)
            .overlay {
                shape.strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.55) : (hovering ? Color.primary.opacity(0.2) : Surface.cardBorder),
                    lineWidth: 1
                )
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .selectableMemory(record.id)
    }

    private static let figure = Font.system(size: 24, weight: .semibold).monospacedDigit()

    @ViewBuilder
    private func statement(_ finance: MemoryOrganizer.FinanceDisplay) -> some View {
        if let range = finance.amountRange {
            // 这句话本身就写着金额：原样显示，金额放大。
            (Text(finance.text[..<range.lowerBound]).foregroundStyle(.secondary)
                + Text(finance.text[range]).font(Self.figure).foregroundStyle(.primary)
                + Text(finance.text[range.upperBound...]).foregroundStyle(.secondary))
                .font(.callout)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(verbatim: finance.amount.amount)
                    .font(Self.figure)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if let currency = finance.amount.currency {
                    Text(verbatim: currency)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            Text(finance.text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func footnote(_ finance: MemoryOrganizer.FinanceDisplay?) -> some View {
        let caption = finance.map {
            MemoryAmountView.caption(
                $0.amount, showsDate: $0.showsDate, note: MemoryEntryRow.levelNote(record),
                now: model.currentTime, calendar: model.displayCalendar, locale: locale
            )
        } ?? ""
        return HStack(spacing: 5) {
            if record.isUserProtected {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .accessibilityLabel(Text("受你的保护"))
            }
            Text(caption).lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(.tertiary)
    }
}

// MARK: - 检索、笔记、已撤下

/// 检索结果：所有分类里找到的记忆，按分类各一张卡片（当前分类的在最前面），卡片里按相关度，每条标出所在的小节。
struct MemorySearchLayout: View {
    @Bindable var model: MemoryPageModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            BoardHeading(title: String(localized: "找到 \(model.memories.count) 条记忆"), minor: true)
            VStack(alignment: .leading, spacing: PageLayout.cardSpacing) {
                ForEach(MemoryOrganizer.searchGroups(model.memories, current: model.category)) { group in
                    MemorySectionCard(
                        model: model, title: MemoryLabels.categoryName(group.id),
                        symbol: MemoryLabels.categorySymbol(group.id),
                        detail: MemoryCountText.items(group.memories.count),
                        memories: group.memories, caption: .section
                    )
                }
            }
        }
    }
}

/// 这个分类里你自己写下的笔记（旧 Markdown 记忆里 Amai 整理的部分之外的内容）。原样显示，Amai 不会改动。
struct MemoryNotesBlock: View {
    let notes: [NoteRecord]

    var body: some View {
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text("我的笔记")
                } icon: {
                    Image(systemName: "pencil.line")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                ForEach(notes) { note in
                    MarkdownView(note.body.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }
    }
}

/// 已撤下的记忆（一个分类里的，或一个人关联的）：页面最下面默认收起的一行，展开后是一张卡片，按撤下的时间从新到旧。
struct MemoryRetiredBlock: View {
    @Bindable var model: MemoryPageModel
    let records: [MemoryRecord]
    /// 人物页上：条目标出所在的分类，右键可以解除关联。
    var person: PersonRecord?
    @Binding var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureLine(title: String(localized: "历史 · 已撤下 \(records.count) 条"), expanded: expanded) { expanded.toggle() }
                .padding(.leading, BoardLayout.inset - CardLayout.inset)
            if expanded {
                Card {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(records) {
                            MemoryEntryRow(record: $0, model: model, caption: person == nil ? .date : .location, dimmed: true, unlinkFrom: person)
                        }
                    }
                }
            }
        }
        .padding(.top, 6)
    }
}

/// "N 条记忆""N 位"：一个的时候单独写（英文里单数与复数的写法不同）。写明是"记忆"而不是只有一个数：
/// 只写"N 条"在英文里译不出一个通用的量词，会只剩一个光秃秃的数字。
enum MemoryCountText {
    static func items(_ count: Int) -> String {
        count == 1 ? String(localized: "1 条记忆") : String(localized: "\(count) 条记忆")
    }

    static func showAllPeople(_ count: Int) -> String {
        String(localized: "显示全部 \(count) 位")
    }

    static func people(_ count: Int) -> String {
        count == 1 ? String(localized: "1 位") : String(localized: "\(count) 位")
    }
}
