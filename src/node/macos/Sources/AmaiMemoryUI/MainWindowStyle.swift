import AmaiCore
import AmaiModels
import AppKit
import SwiftUI

// 主窗口三个页面共用的排版与小组件。
//
// 视觉上的约定（改一处时请保持一致）：
// - 内容优先：阅读栏居中、宽度有上限；
// - 三个页面是同一种两层结构：浅灰的底（`Surface.canvas`，一直铺到工具栏下面）上放白色的卡片（`Card`），
//   一张卡片是一组内容（一个小节、一个项目、一个人、一天的活动、一张截图）。卡片不嵌套、不加阴影；
//   卡片里的条目靠留白分开，不在每一行之间画分隔线；
// - 三个页面的内容同宽（`PageLayout.boardWidth`）、同样的边距；页面顶部的一条（分类、日期、时间范围）都用 `PageBar`；
// - 强调色只用系统强调色，不按分类、不按人着色；选中与悬停用同一种很浅的底色；
// - 明暗两种外观都只用语义颜色（primary / secondary / tertiary）与这里定义的两种底色。

enum PageLayout {
    /// 阅读栏的最大宽度：一行中文约 45 个字，英文约 90 个字符。
    static let readingWidth: CGFloat = 760
    /// 记忆页的最大宽度：比阅读栏宽一些，宽度够时卡片可以排成两栏。
    static let boardWidth: CGFloat = 900
    /// 卡片排成两栏所需的最小内容宽度。
    static let twoColumnWidth: CGFloat = 640
    /// 两张卡片之间、两栏之间的间距。
    static let cardSpacing: CGFloat = 14
    static let horizontalPadding: CGFloat = 32
    /// 内容区很窄时（最小窗口并开着详情）用的边距。
    static let narrowPadding: CGFloat = 18
    /// 内容区窄于这个宽度时换成窄边距。
    static let narrowWidth: CGFloat = 520

    static func padding(forWidth width: CGFloat) -> CGFloat {
        width < narrowWidth ? narrowPadding : horizontalPadding
    }
    /// 可选中的一行在文字之外留出的内边距：选中底色比文字宽一圈，文字仍与标题左对齐。
    static let rowInset: CGFloat = 12
    static let inspectorMin: CGFloat = 340
    static let inspectorIdeal: CGFloat = 400
    static let inspectorMax: CGFloat = 560
}

/// 页面的滚动区域：内容居中，三个页面同宽。
struct PageScroll<Content: View>: View {
    var maxWidth: CGFloat = PageLayout.boardWidth
    /// 整块内容（含上下留白）的标识：用 `ScrollViewReader` 滚回最顶端时以它为目标。
    var topAnchor: String?
    @ViewBuilder let content: Content
    @State private var width: CGFloat = 1000

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: maxWidth, alignment: .leading)
                .padding(.horizontal, PageLayout.padding(forWidth: width))
                .padding(.top, 16)
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity)
                .id(topAnchor ?? "page-content")
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

/// 页面顶部的一条（记忆的分类、活动的日期、屏幕记录的时间范围）：与下面的内容同宽、同样的边距。
struct PageBar<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var width: CGFloat = 1000

    var body: some View {
        content
            .frame(maxWidth: PageLayout.boardWidth, alignment: .leading)
            .padding(.horizontal, PageLayout.padding(forWidth: width))
            .padding(.top, 12)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

extension View {
    /// 页面的底：三个页面都用它，并一直铺到工具栏下面，窗口从上到下是同一种底色。
    func pageCanvas() -> some View {
        background { Surface.canvas.ignoresSafeArea() }
    }
}

// MARK: - 底色与卡片

/// 记忆页的两种底色。只有这两种是自己定义的颜色，其余都用语义颜色。
enum Surface {
    /// 页面的底：很浅的灰（深色外观下是接近窗口背景的深灰）。
    static let canvas = dynamic(light: NSColor(white: 0.955, alpha: 1), dark: NSColor(white: 0.115, alpha: 1))
    /// 卡片的底：白（深色外观下比页面亮一档）。
    static let card = dynamic(light: .white, dark: NSColor(white: 0.17, alpha: 1))
    /// 卡片的描边：一条很细的线，让卡片在两种外观下都有清楚的边界。
    static let cardBorder = Color.primary.opacity(0.07)
    /// 卡片里再分出来的一小块（数字、人物名片上的头像）的底。
    static let well = Color.primary.opacity(0.045)

    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

/// 一张卡片：一组内容的容器。里面的可选中条目自带内边距，所以卡片自己的内边距很小（`padding`）；
/// 放纯文字时用 `Card(padding: 16)`。
struct Card<Content: View>: View {
    var padding: CGFloat = 6
    @ViewBuilder let content: Content

    static var radius: CGFloat { 14 }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Surface.card, in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                    .strokeBorder(Surface.cardBorder, lineWidth: 1)
            }
    }
}

/// 卡片顶部的标题：可选的图标、标题、一句很轻的说明（条数、日期），右侧是可选的操作。
/// 与卡片里的条目左对齐（都缩进 `CardLayout.inset`）。
struct CardHeader<Trailing: View>: View {
    let title: String
    var symbol: String?
    var detail: String?
    /// 项目、人物这样的"实体"用大一号的标题。
    var prominent = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    // 图标的高矮不一：固定成同一个高度，并排的两张卡片标题才对得齐。
                    .frame(width: 16, height: 12)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(prominent ? .title3.weight(.semibold) : .headline)
                .lineLimit(2)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, CardLayout.inset)
        .padding(.top, 9)
        .padding(.bottom, 5)
    }
}

extension CardHeader where Trailing == EmptyView {
    init(_ title: String, symbol: String? = nil, detail: String? = nil, prominent: Bool = false) {
        self.init(title: title, symbol: symbol, detail: detail, prominent: prominent) { EmptyView() }
    }
}

enum CardLayout {
    /// 卡片里的文字离卡片内缘的距离（卡片自己的内边距之外）。
    static let inset: CGFloat = 10
    static let rowVertical: CGFloat = 7
    static let rowRadius: CGFloat = 8
}

/// 卡片底部"显示全部 N 条 / 收起"这样的一行，以及页面上"已撤下 N 条"这样的展开行。
struct DisclosureLine: View {
    let title: String
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                Text(title)
                    .font(.subheadline.weight(.medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, CardLayout.inset)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(expanded ? .isSelected : [])
    }
}

/// 条目开头的标签（〔决策〕〔待解决〕）与状态这样的小标记：中性的胶囊，不着色。
struct TagChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .fixedSize()
    }
}

/// 把几组内容排成两栏（宽度够时）或一栏。两栏时按顺序把每一组放进当时较矮的那一栏：
/// 大体保持原来的先后，两栏的高度也不会差太多。高度是估的（`weight`），不需要先排一遍版。
struct CardColumns<Item: Identifiable, Content: View>: View {
    let items: [Item]
    let twoColumns: Bool
    let weight: (Item) -> Double
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        if twoColumns, items.count > 1 {
            let columns = Self.split(items, weight: weight)
            HStack(alignment: .top, spacing: PageLayout.cardSpacing) {
                column(columns.0)
                column(columns.1)
            }
        } else {
            column(items)
        }
    }

    private func column(_ items: [Item]) -> some View {
        VStack(alignment: .leading, spacing: PageLayout.cardSpacing) {
            ForEach(items) { content($0) }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    static func split(_ items: [Item], weight: (Item) -> Double) -> ([Item], [Item]) {
        var left: [Item] = [], right: [Item] = []
        var leftHeight = 0.0, rightHeight = 0.0
        for item in items {
            if leftHeight <= rightHeight {
                left.append(item)
                leftHeight += weight(item)
            } else {
                right.append(item)
                rightHeight += weight(item)
            }
        }
        return (left, right)
    }
}

/// 一组内容的标题：标题在左，可选的操作在右。
struct GroupHeader<Trailing: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.title3.weight(.semibold))
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, PageLayout.rowInset)
    }
}

extension GroupHeader where Trailing == EmptyView {
    init(_ title: String, detail: String? = nil) {
        self.init(title: title, detail: detail) { EmptyView() }
    }
}

/// 小一号的分组标题（小节名、时间分组）。
struct MinorHeader: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, PageLayout.rowInset)
    }
}

/// 可以点开详情的一行：悬停与选中用同一种浅底色，不加边框。
struct SelectableRow<Content: View>: View {
    let isSelected: Bool
    /// 卡片里的条目用紧凑的内边距（`CardLayout`）。
    var compact = false
    /// 内容比较多的条目（一条活动、一条检索结果）上下多留一些。
    var verticalPadding: CGFloat?
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var hovering = false

    var body: some View {
        let radius = compact ? CardLayout.rowRadius : 10
        Button(action: action) {
            content
                .padding(.horizontal, compact ? CardLayout.inset : PageLayout.rowInset)
                .padding(.vertical, verticalPadding ?? (compact ? CardLayout.rowVertical : 10))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var fill: Color {
        if isSelected { return Color.accentColor.opacity(0.14) }
        return hovering ? Color.primary.opacity(0.05) : .clear
    }
}

/// 一排文字标签（记忆的分类、屏幕记录的时间范围）。比分段控件轻：窗口顶部已经有一个分段控件，这里不再叠一个。
///
/// 放不下时不滚动、不截断：先换成紧凑的间距，还放不下（最小窗口开着详情、文字较长的语言）就换成一个菜单，
/// 菜单的标题是当前选中的那一项。这样每一项在任何宽度下都看得到、点得到。
struct TabStrip<Value: Hashable>: View {
    let items: [(value: Value, title: String)]
    let selection: Value
    /// 放在浅灰的底上时，选中的那一项是一枚白色的胶囊，和卡片是同一层。
    var raised = false
    let select: (Value) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            strip(compact: false)
            strip(compact: true)
            menu
        }
    }

    private func strip(compact: Bool) -> some View {
        HStack(spacing: compact ? 0 : (raised ? 4 : 2)) {
            ForEach(items, id: \.value) { item in
                TabStripItem(title: item.title, isSelected: item.value == selection, raised: raised, compact: compact) { select(item.value) }
            }
        }
        .padding(.vertical, 1)
        .fixedSize()
    }

    private var menu: some View {
        Menu {
            ForEach(items, id: \.value) { item in
                Button {
                    select(item.value)
                } label: {
                    if item.value == selection { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
                }
            }
        } label: {
            Text(items.first { $0.value == selection }?.title ?? "")
                .fontWeight(.semibold)
        }
        .fixedSize()
        .accessibilityLabel(Text(items.first { $0.value == selection }?.title ?? ""))
    }
}

private struct TabStripItem: View {
    let title: String
    let isSelected: Bool
    let raised: Bool
    let compact: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font((raised && !compact ? Font.body : Font.callout).weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .padding(.horizontal, compact ? 9 : (raised ? 14 : 12))
                .padding(.vertical, raised ? 6 : 5)
                .background(fill, in: Capsule())
                .overlay {
                    if raised, isSelected { Capsule().strokeBorder(Surface.cardBorder, lineWidth: 1) }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var fill: Color {
        if isSelected { return raised ? Surface.card : Color.primary.opacity(0.09) }
        return hovering ? Color.primary.opacity(raised ? 0.05 : 0.04) : .clear
    }
}

/// 页面里一句不需要用户处理的说明（例如"这之后的屏幕记录还没有整理成活动"）。
struct QuietNotice: View {
    let symbol: String
    let text: String

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, PageLayout.rowInset)
    }
}

/// Inspector 的骨架：顶部一行标题与关闭按钮，下面是滚动的内容。关闭后页面恢复完整宽度。
struct InspectorScaffold<Content: View>: View {
    let title: String
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("关闭详情")
                .accessibilityLabel(Text("关闭详情"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                content
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// 按"有没有选中的条目"打开或收起右侧的 Inspector。
///
/// `inspector(isPresented:)` 的绑定是双向的，而且系统写回的时机不直观（在隔离预览与单独的探针里实测，macOS 27）：
/// - 每次打开或收起的动画结束时，系统都会把"现在的状态"写回绑定一次；
/// - 收起的动画进行中把绑定设成"打开"会被丢掉，动画结束时写回的仍是"已收起"；
/// - 用户自己把这一栏拖回去，写回的也是"已收起"。
/// 所以单看一次"已收起"的写回，分不出它是"我们自己那次收起的完成信号"还是"用户收起的"。把选择直接包成绑定，
/// 会在"取消选择后马上又选中一条"时被迟到的完成信号清掉新的选择。
///
/// 这里不靠时间窗口，而是记住"我们发起了一次收起、还没等到它的完成信号"（`awaitingClose`）：
/// - 等着完成信号时收到"已收起"：这是我们自己那次收起结束了。如果这期间又有了选择，现在再打开——
///   先把显示状态对齐成"已收起"，下一轮再设成"打开"，系统才会当成一次新的变化；
/// - 没在等却收到"已收起"：是用户自己收起的，取消选择，页面恢复完整宽度；
/// - 收到"已打开"而选择已经没了（打开的动画进行中就取消了选择）：再收起。
private struct SelectionInspector<Panel: View>: ViewModifier {
    /// 现在有没有选中的条目。写回发生在视图更新之外，所以每次都重新读，不用上一次更新时的值。
    let hasSelection: () -> Bool
    let deselect: () -> Void
    @ViewBuilder let panel: () -> Panel
    @State private var shown = false
    @State private var awaitingClose = false

    func body(content: Content) -> some View {
        content
            .inspector(isPresented: Binding(get: { shown }, set: { settle($0) })) {
                panel()
                    .inspectorColumnWidth(min: PageLayout.inspectorMin, ideal: PageLayout.inspectorIdeal, max: PageLayout.inspectorMax)
            }
            .onChange(of: hasSelection(), initial: true) { _, selected in
                if selected {
                    // 收起的动画正在进行时，这一次会被系统丢掉：等它的完成信号（`settle(false)`）再打开。
                    shown = true
                } else if shown {
                    awaitingClose = true
                    shown = false
                }
            }
    }

    /// 系统写回：一次打开或收起结束了，或者用户自己收起了这一栏。
    private func settle(_ presented: Bool) {
        let ours = awaitingClose
        awaitingClose = false
        shown = presented
        let selected = hasSelection()
        if presented, !selected {
            Task { @MainActor in
                guard shown, !hasSelection() else { return }
                awaitingClose = true
                shown = false
            }
        } else if !presented, selected {
            if ours {
                Task { @MainActor in
                    if hasSelection() { shown = true }
                }
            } else {
                deselect()
            }
        }
    }
}

extension View {
    func selectionInspector(
        isPresented: @escaping @autoclosure () -> Bool, deselect: @escaping () -> Void, @ViewBuilder panel: @escaping () -> some View
    ) -> some View {
        modifier(SelectionInspector(hasSelection: isPresented, deselect: deselect, panel: panel))
    }
}

// MARK: - 方向键

/// 列表里的移动方向。
enum ListMove {
    case previous, next
    /// 网格里的上一行、下一行；列表里与前后相同。
    case up, down
}

/// 让自绘的列表能用方向键移动选择。
///
/// 内容区是可以获得键盘焦点的（不画焦点环）；点了一行（选择变了）或页面刚出现时把焦点放到内容区上，
/// 之后的方向键交给 `move`。焦点在搜索框或别的输入控件里时，方向键仍归它们：这里只在内容区有焦点时处理。
/// `move` 返回 false 表示没有可以移动的地方，这次按键照常往上传。
private struct ArrowKeyNavigation<Token: Equatable>: ViewModifier {
    /// 选择变化时改变的值：用来在点了一行之后把焦点交给内容区。
    let selection: Token
    let move: (ListMove) -> Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                // 带修饰键的方向键另有用途（⌘← / ⌘→ 是活动页的翻天）。
                guard press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
                let direction: ListMove
                switch press.key {
                case .upArrow: direction = .up
                case .downArrow: direction = .down
                case .leftArrow: direction = .previous
                default: direction = .next
                }
                return move(direction) ? .handled : .ignored
            }
            .onChange(of: selection) { focused = true }
            .onAppear { focused = true }
    }
}

extension View {
    func arrowKeyNavigation<Token: Equatable>(selection: Token, move: @escaping (ListMove) -> Bool) -> some View {
        modifier(ArrowKeyNavigation(selection: selection, move: move))
    }
}

/// 一行在页面上的先后：每一条可选中的行把自己的标识报上来，页面按视图的先后（也就是阅读的先后）收集。
/// 方向键据此找"上一条 / 下一条"，自然跟着分组、折叠与分栏走，不需要另算一遍顺序。
struct RowOrderKey: PreferenceKey {
    static let defaultValue: [String] = []

    static func reduce(value: inout [String], nextValue: () -> [String]) {
        value.append(contentsOf: nextValue())
    }
}

enum ListNavigation {
    /// 从 `current` 出发移动 `step` 条之后落在哪一条。没有选择时，往后是第一条；到头了不绕回去。没有可去的地方时为 nil。
    static func target<ID: Equatable>(in order: [ID], from current: ID?, step: Int) -> ID? {
        guard !order.isEmpty, step != 0 else { return nil }
        guard let current, let index = order.firstIndex(of: current) else { return step > 0 ? order.first : nil }
        let next = min(max(index + step, 0), order.count - 1)
        return next == index ? nil : order[next]
    }
}

/// Inspector 里的一节：小标题（可选的操作在右）加内容。
struct InspectorSection<Trailing: View, Content: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                InspectorHeading(title)
                Spacer(minLength: 8)
                trailing
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension InspectorSection where Trailing == EmptyView {
    init(title: String, @ViewBuilder content: () -> Content) {
        self.init(title: title, trailing: { EmptyView() }, content: content)
    }
}

/// Inspector 里一节的小标题：比正文轻，靠留白而不是分隔线把各节分开。
struct InspectorHeading: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

// MARK: - 应用

/// 应用的名称与图标。活动里记的是 bundle id，界面上显示这台 Mac 上那个应用的名称与图标；
/// 找不到（没有安装）时用 bundle id 的最后一段。只查本机已安装的应用，不联网。
@MainActor
enum AppIdentity {
    private static var names: [String: String] = [:]
    private static var icons: [String: NSImage] = [:]
    private static var missing: Set<String> = []

    static func name(_ identifier: String) -> String {
        if let cached = names[identifier] { return cached }
        var name: String
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            name = FileManager.default.displayName(atPath: url.path)
            if name.hasSuffix(".app") { name.removeLast(4) }
        } else if identifier.contains("."), !identifier.contains(" ") {
            name = Self.fallbackName(bundleId: identifier)
        } else {
            // 旧数据里这一项记的就是应用名。
            name = identifier
        }
        names[identifier] = name
        return name
    }

    /// 这台 Mac 上没有装的应用：从 bundle id 里取一个像名字的部分。最后一段常常只是 "Desktop""mac" 这样的平台名
    /// （`com.figma.Desktop`），这时用前一段。
    nonisolated static func fallbackName(bundleId: String) -> String {
        let generic: Set<String> = ["desktop", "mac", "macos", "osx", "app", "client", "ios", "helper"]
        let parts = bundleId.split(separator: ".").map(String.init)
        guard var name = parts.last else { return bundleId }
        if generic.contains(name.lowercased()), parts.count >= 2 { name = parts[parts.count - 2] }
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    static func icon(_ bundleId: String?) -> NSImage? {
        guard let bundleId, !bundleId.isEmpty, !missing.contains(bundleId) else { return nil }
        if let cached = icons[bundleId] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else {
            missing.insert(bundleId)
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons[bundleId] = icon
        return icon
    }
}

/// 应用图标；找不到时什么都不占位。
struct AppIcon: View {
    let bundleId: String?
    var size: CGFloat = 16

    var body: some View {
        if let icon = AppIdentity.icon(bundleId) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

/// 一条活动涉及的应用：前几个的图标，加上名称。
struct AppList: View {
    let identifiers: [String]
    var limit = 3

    var body: some View {
        let shown = Array(identifiers.prefix(limit))
        HStack(spacing: 5) {
            HStack(spacing: 2) {
                ForEach(shown, id: \.self) { AppIcon(bundleId: $0, size: 14) }
            }
            Text(Self.text(identifiers, limit: limit))
                .lineLimit(1)
        }
    }

    static func text(_ identifiers: [String], limit: Int) -> String {
        let names = identifiers.prefix(limit).map { AppIdentity.name($0) }
        let joined = names.joined(separator: " · ")
        return identifiers.count > limit ? joined + " +\(identifiers.count - limit)" : joined
    }
}

// MARK: - 截图

typealias ScreenshotLoader = @Sendable (_ observationId: String, _ maxHeight: Int) async throws -> ObservationImage?

/// 一张截图读出来的结果。没有图像时说明原因：没有保存、没能脱敏所以没有保存、已过期、文件损坏、读取失败是不同的情况。
enum ScreenshotState {
    case loading
    case image(NSImage)
    case unavailable(ScreenshotIssue)
}

enum ScreenshotIssue: Equatable {
    /// 这一条没有保存截图。
    case notSaved
    /// 截图没能完成脱敏，所以没有保存。
    case withheld
    /// 超过保留期限，已删除。
    case expired
    /// 文件损坏。
    case unreadable
    /// 读取失败或无权读取。
    case inaccessible

    /// 详情里的完整说明。
    var message: String {
        switch self {
        case .notSaved: String(localized: "这一条没有保存截图。")
        case .withheld: String(localized: "这张截图没能完成脱敏，所以没有保存。")
        case .expired: String(localized: "截图已超过保留期限，已删除。")
        case .unreadable: String(localized: "截图文件损坏，无法显示。")
        case .inaccessible: String(localized: "无法显示截图。")
        }
    }

    /// 缩略图上的短标签。
    var label: String {
        switch self {
        case .notSaved: String(localized: "未保存截图")
        case .withheld: String(localized: "截图未保存")
        case .expired: String(localized: "截图已过期")
        case .unreadable: String(localized: "截图已损坏")
        case .inaccessible: String(localized: "无法显示截图")
        }
    }

    var symbol: String {
        switch self {
        case .notSaved: "text.alignleft"
        case .withheld: "eye.slash"
        case .expired: "clock.arrow.circlepath"
        case .unreadable, .inaccessible: "exclamationmark.triangle"
        }
    }
}

/// 已解码的截图的小缓存（按屏幕记录与高度）：滚动列表时不必反复解码。只缓存成功读出的图像；
/// 删除数据之后整体清空，不让已删除的画面留在内存里。
@MainActor
final class ScreenshotCache {
    static let shared = ScreenshotCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 240
    }

    func image(_ id: String, maxHeight: Int) -> NSImage? {
        cache.object(forKey: "\(id)#\(maxHeight)" as NSString)
    }

    func store(_ image: NSImage, id: String, maxHeight: Int) {
        cache.setObject(image, forKey: "\(id)#\(maxHeight)" as NSString)
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    func load(_ id: String, maxHeight: Int, with loader: ScreenshotLoader) async -> ScreenshotState {
        if let cached = image(id, maxHeight: maxHeight) { return .image(cached) }
        do {
            switch try await loader(id, maxHeight) {
            case .image(let image, _, _):
                let result = NSImage(cgImage: image, size: .zero)
                store(result, id: id, maxHeight: maxHeight)
                return .image(result)
            case .unavailable(.withheld): return .unavailable(.withheld)
            case .unavailable(.expired), .unavailable(.fileMissing): return .unavailable(.expired)
            case .unavailable(.unreadable): return .unavailable(.unreadable)
            case .unavailable(.none), nil: return .unavailable(.notSaved)
            case .denied: return .unavailable(.inaccessible)
            }
        } catch {
            return .unavailable(.inaccessible)
        }
    }
}

/// 点开放大的截图。
struct EnlargedScreenshot: View {
    let image: NSImage
    let close: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
            Button("关闭", action: close)
                .keyboardShortcut(.cancelAction)
        }
        .padding()
        .frame(minWidth: 800, minHeight: 520)
    }
}

// MARK: - 说明条

/// 切换之前页面顶部的说明：这里是导入后的预览，Markdown 仍是真相。
struct MemoryPreviewBanner: View {
    var body: some View {
        VStack(spacing: 0) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(MemoryLabels.previewNotice).font(.callout.weight(.medium))
                    Text(MemoryLabels.previewDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "eye")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.10))
            Divider()
        }
    }
}

// MARK: - 日期

enum DayText {
    /// "今天""昨天"，其余为 nil。
    static func relativeName(_ day: Date, now: Date, calendar: Calendar) -> String? {
        if calendar.isDate(day, inSameDayAs: now) { return String(localized: "今天") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return String(localized: "昨天")
        }
        return nil
    }

    /// "12月5日"；不是今年时带年份。
    static func monthDay(_ day: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).month().day()
        if !calendar.isDate(day, equalTo: now, toGranularity: .year) { style = style.year() }
        return day.formatted(style)
    }

    static func weekday(_ day: Date, calendar: Calendar, locale: Locale) -> String {
        day.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))
    }

    static func time(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
        style.timeZone = calendar.timeZone
        return style.format(date)
    }

    /// 时长："52 分钟""1 小时 20 分"。不足一分钟按一分钟。
    static func duration(from start: Date, to end: Date) -> String {
        duration(end.timeIntervalSince(start))
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes >= 60 {
            return minutes % 60 == 0
                ? String(localized: "\(minutes / 60) 小时")
                : String(localized: "\(minutes / 60) 小时 \(minutes % 60) 分")
        }
        return String(localized: "\(minutes) 分钟")
    }
}
