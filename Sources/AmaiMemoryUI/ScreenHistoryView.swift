import AmaiCore
import AmaiModels
import SwiftUI

/// 屏幕记录页：Amai 实际看到了什么。主数据库里保存的屏幕记录——截图、应用、窗口标题与屏幕上的文字。
///
/// 排版与另外两页相同（`MainWindowStyle.swift`）：浅灰的底上放卡片，内容与另外两页同宽。
/// - 上方一行筛选：时间范围（今天 / 昨天 / 最近 7 天 / 自定义）与应用；关键词在窗口工具栏的搜索框里；
/// - 没有关键词时是按时间分组的缩略图（同一天按小时，跨天按日期），一张缩略图是一张小卡片，下面是应用、时间与窗口标题；
/// - 方向键在缩略图之间移动选择（左右是前后一张，上下是上一排、下一排）；
///   没有截图的（没保存、没能脱敏、已过期）在缩略图的位置显示文字摘录并标明原因；
/// - 有关键词时改成列表，每条带命中处的摘录；
/// - 点一条，右侧打开详情：大图、屏幕文字、隐私等级的调整与删除；识别状态、辅助功能、标识等技术细节收在详情的最下面。
///
/// 页面按"时间 → 一组记录 → 一条记录"组织，不假设记录一定来自这台 Mac 的屏幕：以后加入其他设备或其他感知方式时，
/// 多一个筛选项、多一种缩略图即可。这一版只有屏幕。
/// 所有状态与操作都在 `ObservationBrowserModel` 里，这里只负责呈现。出错（数据不可用）与"没有数据"是两种不同的画面。
public struct ScreenHistoryView: View {
    @Bindable var model: ObservationBrowserModel
    /// 窗口工具栏里没有搜索框时（单独使用这个视图），在筛选栏里放一个。
    let embedsSearchField: Bool
    /// 删除流程的面板由这个视图自己呈现。主窗口在最外层统一呈现（活动页也会发起删除），这里就不再呈现一次。
    let presentsEraseSheet: Bool
    @State private var contentWidth: CGFloat = PageLayout.boardWidth

    public init(model: ObservationBrowserModel, embedsSearchField: Bool = false, presentsEraseSheet: Bool = true) {
        self.model = model
        self.embedsSearchField = embedsSearchField
        self.presentsEraseSheet = presentsEraseSheet
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScreenHistoryFilterBar(model: model, embedsSearchField: embedsSearchField)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                .arrowKeyNavigation(selection: model.selection) { direction in
                    // 缩略图一排有几张：上下移动时跨一排。检索结果是一列。
                    let isGrid = model.submitted?.keywords.isEmpty != false
                    let row = isGrid ? ScreenRecordGrid.columns(forWidth: contentWidth) : 1
                    let step: Int
                    switch direction {
                    case .previous: step = -1
                    case .next: step = 1
                    case .up: step = -row
                    case .down: step = row
                    }
                    guard let target = ListNavigation.target(in: model.hits.map(\.id), from: model.selection, step: step) else { return false }
                    Task { await model.select(target) }
                    return true
                }
        }
        .pageCanvas()
        .selectionInspector(isPresented: model.selection != nil, deselect: { Task { await model.select(nil) } }) {
            ObservationInspector(model: model)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await model.search() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .help("重新读取这段时间的屏幕记录")
                Menu {
                    Button("删除时间段…") { Task { await model.beginErase() } }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                .help("更多操作")
            }
        }
        .task { await model.refreshIfNeeded() }
        .onChange(of: model.timeRange) { search() }
        .onChange(of: model.customStart) { if model.timeRange == .custom { search() } }
        .onChange(of: model.customEnd) { if model.timeRange == .custom { search() } }
        .sheet(isPresented: Binding(get: { presentsEraseSheet && model.erase != nil }, set: { if !$0 { model.endErase() } })) {
            ObservationEraseSheet(model: model)
        }
    }

    private func search() {
        Task { await model.search() }
    }

    @ViewBuilder
    private var content: some View {
        if case .failed(let error) = model.phase {
            ObservationFailureView(error: error) { search() }
        } else if !model.hits.isEmpty {
            if model.submitted?.keywords.isEmpty == false {
                ScreenRecordList(model: model)
            } else {
                ScreenRecordGrid(model: model)
            }
        } else if model.phase == .loaded {
            ObservationEmptyView(model: model)
        } else {
            ProgressView()
        }
    }
}

// MARK: - 筛选

struct ScreenHistoryFilterBar: View {
    @Bindable var model: ObservationBrowserModel
    let embedsSearchField: Bool

    var body: some View {
        PageBar {
          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TabStrip(items: ObservationTimeRange.allCases.map { ($0, $0.title) }, selection: model.timeRange, raised: true) { model.timeRange = $0 }
                Spacer(minLength: 8)
                if model.phase == .loading { ProgressView().controlSize(.small) }
                if embedsSearchField { searchField }
                appFilter
            }
            if model.timeRange == .custom {
                HStack(spacing: 12) {
                    DatePicker("从", selection: $model.customStart)
                    DatePicker("到", selection: $model.customEnd)
                }
                .fixedSize()
                .padding(.horizontal, BoardLayout.inset)
            }
          }
        }
    }

    /// 应用筛选：菜单里只有这次打开以来在结果中出现过的应用，不是全部应用的清单。
    private var appFilter: some View {
        Menu {
            Button {
                choose("")
            } label: {
                if model.appFilter.isEmpty { Label("全部应用", systemImage: "checkmark") } else { Text("全部应用") }
            }
            if !model.knownApps.isEmpty { Divider() }
            ForEach(model.knownApps, id: \.self) { name in
                Button {
                    choose(name)
                } label: {
                    if name == model.appFilter { Label(name, systemImage: "checkmark") } else { Text(name) }
                }
            }
        } label: {
            Text(model.appFilter.isEmpty ? String(localized: "全部应用") : model.appFilter)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("只看某一个应用的屏幕记录。菜单里是已显示的结果中出现过的应用。")
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索屏幕文字", text: $model.keywords)
                .textFieldStyle(.plain)
                .frame(width: 160)
                .onSubmit { Task { await model.search() } }
            if !model.keywords.isEmpty {
                Button {
                    model.keywords = ""
                    Task { await model.search() }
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
    }

    private func choose(_ name: String) {
        model.appFilter = name
        Task { await model.search() }
    }
}

// MARK: - 文字

/// 屏幕记录在界面上的写法：时间、应用名、摘录。
enum ScreenRecordText {
    /// 只出现一次：一个时刻；多次：首次到末次。
    static func timeText(_ hit: ObservationHit, locale: Locale, timeZone: TimeZone = .current) -> String {
        if hit.count > 1, hit.firstSeen < hit.lastSeen {
            var style = Date.IntervalFormatStyle(date: .abbreviated, time: .shortened, locale: locale)
            style.timeZone = timeZone
            return style.format(hit.firstSeen..<hit.lastSeen)
        }
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)
        style.timeZone = timeZone
        return style.format(hit.lastSeen)
    }

    /// 缩略图下面的时刻：分组标题已经给出日期（或小时所在的那一天），这里只写时间。
    static func clock(_ date: Date, locale: Locale, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
        style.timeZone = timeZone
        return style.format(date)
    }

    static func appName(_ name: String?, bundleId: String?) -> String {
        if let name, !name.isEmpty { return name }
        if let bundleId, !bundleId.isEmpty { return bundleId }
        return String(localized: "未知应用")
    }

    /// 摘录由相邻的内容块拼成，存储层用 ⏎ 分隔；界面上换成间隔号。
    static func displayExcerpt(_ excerpt: String) -> String {
        excerpt.replacingOccurrences(of: " ⏎ ", with: " · ")
    }

    /// 关键词按空白拆开，每个词在摘录里出现的位置加粗。
    static func highlighted(_ text: String, keywords: String) -> AttributedString {
        var result = AttributedString(text)
        for term in keywords.split(whereSeparator: \.isWhitespace) {
            var start = result.startIndex
            while start < result.endIndex, let range = result[start...].range(of: term, options: [.caseInsensitive, .widthInsensitive]) {
                result[range].inlinePresentationIntent = .stronglyEmphasized
                result[range].foregroundColor = .accentColor
                start = range.upperBound
            }
        }
        return result
    }
}

/// 把按时间从新到旧的结果分组：检索范围在同一天之内时按小时，跨天时按日期。保持传入的顺序。
enum ScreenRecordGrouping {
    struct Group: Identifiable, Equatable {
        /// 这一组的起点：那个小时或那一天的开始。
        let start: Date
        let hits: [ObservationHit]
        var id: Date { start }
    }

    static func groups(_ hits: [ObservationHit], byHour: Bool, calendar: Calendar) -> [Group] {
        var order: [Date] = []
        var buckets: [Date: [ObservationHit]] = [:]
        for hit in hits {
            let start = byHour
                ? (calendar.dateInterval(of: .hour, for: hit.lastSeen)?.start ?? hit.lastSeen)
                : calendar.startOfDay(for: hit.lastSeen)
            if buckets[start] == nil { order.append(start) }
            buckets[start, default: []].append(hit)
        }
        return order.map { Group(start: $0, hits: buckets[$0] ?? []) }
    }

    /// 检索的范围是不是落在同一天之内。
    static func isSingleDay(_ criteria: ObservationSearchCriteria?, calendar: Calendar) -> Bool {
        guard let criteria else { return true }
        return calendar.isDate(criteria.from, inSameDayAs: criteria.to)
    }
}

// MARK: - 缩略图

/// 没有关键词时：按时间分组的缩略图。
struct ScreenRecordGrid: View {
    @Bindable var model: ObservationBrowserModel
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar

    /// 一张缩略图卡片的最小宽度。
    static let tileMinimum: CGFloat = 196

    /// 内容区这么宽时一排放几张（与 `LazyVGrid` 的自适应列数相同的算法）：方向键上下移动时用。
    static func columns(forWidth width: CGFloat) -> Int {
        let inner = min(width - 2 * PageLayout.padding(forWidth: width), PageLayout.boardWidth)
        return max(1, Int((inner + PageLayout.cardSpacing) / (tileMinimum + PageLayout.cardSpacing)))
    }

    var body: some View {
        let byHour = ScreenRecordGrouping.isSingleDay(model.submitted, calendar: calendar)
        ScrollViewReader { proxy in
            PageScroll {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(ScreenRecordGrouping.groups(model.hits, byHour: byHour, calendar: calendar)) { group in
                        VStack(alignment: .leading, spacing: 10) {
                            BoardHeading(title: title(group.start, byHour: byHour))
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: Self.tileMinimum, maximum: 340), spacing: PageLayout.cardSpacing, alignment: .top)],
                                alignment: .leading, spacing: PageLayout.cardSpacing
                            ) {
                                ForEach(group.hits) { ScreenRecordTile(hit: $0, model: model).id($0.id) }
                            }
                        }
                    }
                    ScreenRecordFooter(model: model)
                        .padding(.horizontal, BoardLayout.inset)
                }
            }
            .revealsSelection(model.selection, with: proxy)
        }
    }

    private func title(_ start: Date, byHour: Bool) -> String {
        if byHour {
            return ScreenRecordText.clock(start, locale: locale, timeZone: calendar.timeZone)
        }
        let now = Date()
        let day = DayText.monthDay(start, now: now, calendar: calendar, locale: locale)
        let weekday = DayText.weekday(start, calendar: calendar, locale: locale)
        if let relative = DayText.relativeName(start, now: now, calendar: calendar) { return "\(relative) · \(day)" }
        return "\(day) \(weekday)"
    }
}

/// 一条屏幕记录的缩略图：截图（或文字摘录），下面是应用、时间与窗口标题。
struct ScreenRecordTile: View {
    let hit: ObservationHit
    @Bindable var model: ObservationBrowserModel
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @State private var hovering = false

    private var isSelected: Bool { model.selection == hit.id }

    var body: some View {
        Button {
            Task { await model.select(isSelected ? nil : hit.id) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ScreenRecordPreview(hit: hit, loader: model.imageLoader)
                    .overlay(alignment: .bottomTrailing) {
                        if hit.count > 1 {
                            Text("\(hit.count) 次")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.regularMaterial, in: Capsule())
                                .padding(6)
                                .help("同样的内容在这段时间里出现的次数")
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        AppIcon(bundleId: hit.bundleId, size: 14)
                        Text(ScreenRecordText.appName(hit.appName, bundleId: hit.bundleId))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(ScreenRecordText.clock(hit.lastSeen, locale: locale, timeZone: calendar.timeZone))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    Text(hit.windowTitle.flatMap { $0.isEmpty ? nil : $0 } ?? " ")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 3)
            }
            // 一张缩略图是一张小卡片，与另外两页的卡片同一种底与描边；选中时描边换成强调色。
            .padding(6)
            .background(Surface.card, in: RoundedRectangle(cornerRadius: Card<EmptyView>.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Card<EmptyView>.radius, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : (hovering ? Color.primary.opacity(0.2) : Surface.cardBorder),
                        lineWidth: isSelected ? 2 : 1
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: Card<EmptyView>.radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 缩略图的画面：有截图时是截图；没有时显示文字摘录，并在角上标明为什么没有截图。
struct ScreenRecordPreview: View {
    let hit: ObservationHit
    let loader: ScreenshotLoader?

    @State private var state = ScreenshotState.loading

    var body: some View {
        Color.clear
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .overlay { content }
            .background(Color.primary.opacity(0.045))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .task(id: hit.id) {
                guard let loader else {
                    state = .unavailable(.notSaved)
                    return
                }
                state = await ScreenshotCache.shared.load(hit.id, maxHeight: 360, with: loader)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            Color.clear
        case .image(let image):
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .accessibilityHidden(true)
        case .unavailable(let issue):
            VStack(alignment: .leading, spacing: 6) {
                if hit.excerpt.isEmpty {
                    Spacer(minLength: 0)
                } else {
                    Text(ScreenRecordText.displayExcerpt(hit.excerpt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                // 没有图像来源（主数据库不可用、测试）时不标原因：那不是这一条记录的状态。
                if loader != nil {
                    Label(issue.label, systemImage: issue.symbol)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if hit.excerpt.isEmpty { Spacer(minLength: 0) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hit.excerpt.isEmpty ? .center : .topLeading)
            .padding(10)
        }
    }
}

// MARK: - 检索结果

/// 有关键词时：一列结果，每条带命中处的摘录。
struct ScreenRecordList: View {
    @Bindable var model: ObservationBrowserModel
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar

    var body: some View {
        ScrollViewReader { proxy in
        PageScroll {
            VStack(alignment: .leading, spacing: 10) {
              Card {
              LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.hits) { hit in
                    SelectableRow(isSelected: model.selection == hit.id, compact: true, verticalPadding: 9) {
                        Task { await model.select(model.selection == hit.id ? nil : hit.id) }
                    } content: {
                        HStack(alignment: .top, spacing: 14) {
                            ScreenRecordPreview(hit: hit, loader: model.imageLoader)
                                .frame(width: 144)
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    AppIcon(bundleId: hit.bundleId, size: 14)
                                    Text(ScreenRecordText.appName(hit.appName, bundleId: hit.bundleId))
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    if let title = hit.windowTitle, !title.isEmpty {
                                        Text(title)
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                Text(ScreenRecordText.timeText(hit, locale: locale, timeZone: calendar.timeZone) + (hit.count > 1 ? " · " + String(localized: "\(hit.count) 次") : ""))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if hit.excerpt.isEmpty {
                                    Text("没有屏幕文字")
                                        .font(.callout)
                                        .foregroundStyle(.tertiary)
                                } else {
                                    Text(ScreenRecordText.highlighted(ScreenRecordText.displayExcerpt(hit.excerpt), keywords: model.submitted?.keywords ?? ""))
                                        .font(.callout)
                                        .lineLimit(3)
                                        .lineSpacing(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .id(hit.id)
                }
              }
              }
              ScreenRecordFooter(model: model)
                  .padding(.horizontal, BoardLayout.inset)
            }
        }
        .revealsSelection(model.selection, with: proxy)
        }
    }
}

/// 列表末尾：滚动到这里时读取下一页；读取失败时保留已有结果并单独提示。
struct ScreenRecordFooter: View {
    @Bindable var model: ObservationBrowserModel

    var body: some View {
        Group {
            if model.isLoadingMore {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if let error = model.loadMoreError {
                VStack(alignment: .leading, spacing: 4) {
                    Text("后面的结果没有读出来：\(error.message)")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Button("重试") { Task { await model.loadMore() } }
                }
            } else if model.hasMore {
                Button("加载更多") { Task { await model.loadMore() } }
                    .buttonStyle(.link)
                    .onAppear { Task { await model.loadMore() } }
            } else {
                Text("已显示全部 \(model.hits.count) 条结果")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 空状态与出错

/// 检索成功但没有结果。有筛选条件时提示放宽条件；没有时说明这段时间确实没有数据。
struct ObservationEmptyView: View {
    @Bindable var model: ObservationBrowserModel

    var body: some View {
        if model.submitted?.hasFilters == true {
            ContentUnavailableView {
                Label("没有找到符合条件的屏幕记录", systemImage: "magnifyingglass")
            } description: {
                Text("可以换一个关键词或应用，或者扩大时间范围。")
            } actions: {
                if model.timeRange == .today || model.timeRange == .yesterday {
                    // 页面监听时间范围的变化，改了就会重新检索。
                    Button("在最近 7 天里查找") { model.timeRange = .last7Days }
                }
            }
        } else {
            ContentUnavailableView {
                Label("这段时间没有屏幕记录", systemImage: "rectangle.dashed")
            } description: {
                Text("Amai 记录屏幕之后，截图与屏幕上的文字会按时间显示在这里。")
            }
        }
    }
}

/// 读取失败。与空状态分开：数据不可用时不能让用户以为数据没了。
struct ObservationFailureView: View {
    let error: ObservationUIError
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            if error == .storeDisabled {
                Label("屏幕记录的保存已关闭", systemImage: "pause.circle")
            } else {
                Label("无法读取屏幕记录", systemImage: "exclamationmark.triangle")
            }
        } description: {
            Text(error.message)
        } actions: {
            if error != .storeDisabled {
                Button("重试", action: retry)
            }
        }
    }
}
