import AmaiCore
import AmaiModels
import SwiftUI

/// 活动页：你做了什么。一天一页——这一天的总结、按时间排列的活动、你写的笔记都在同一页里。
///
/// 排版与另外两页相同（`MainWindowStyle.swift`）：浅灰的底上放卡片——总结一张、这一天的活动一张、笔记一张。
/// - 顶部是日期：前一天、后一天、回到今天，点日期可以直接选一天；
/// - 活动按时间从早到晚，每条有时间、标题、摘要、用到的应用与一张这段时间的截图；离开与暂停的时段是很轻的一行；
/// - 方向键在总结、活动与笔记之间移动选择；
/// - 点一条活动、笔记或总结，右侧打开详情（截图、证据、隐私等级、编辑与删除）；关掉后页面恢复完整宽度；
/// - 这一天没有（或还没有）活动时说明原因：没有屏幕记录、已暂停记录、还没整理完、记忆生成没有开启是不同的情况；
/// - 没有日终总结时不显示总结，也不会为了填这一块去调用模型。
///
/// 所有状态与操作都在 `ActivityPageModel` 里，这里只负责呈现。
public struct ActivityDayView: View {
    @Bindable var model: ActivityPageModel
    /// "删除时间段"：交给屏幕记录页的删除流程（屏幕记录、原始录屏与只以它们为依据的活动、记忆一起删除）。
    /// 参数是建议的起止时间。为 nil 时不显示这一项。
    let eraseRange: ((_ from: Date, _ to: Date) -> Void)?
    /// 跳到屏幕记录页看一段时间。为 nil 时不显示入口。
    let openScreenHistory: ((_ from: Date, _ to: Date) -> Void)?

    @State private var exportRequest: MemoryExportFormat?
    @State private var contentWidth: CGFloat = PageLayout.readingWidth
    @State private var scrolledDay: Date?
    @State private var scrolled = false
    @Environment(\.locale) private var locale

    public init(
        model: ActivityPageModel, eraseRange: ((_ from: Date, _ to: Date) -> Void)? = nil,
        openScreenHistory: ((_ from: Date, _ to: Date) -> Void)? = nil
    ) {
        self.model = model
        self.eraseRange = eraseRange
        self.openScreenHistory = openScreenHistory
    }

    public var body: some View {
        VStack(spacing: 0) {
            if model.isReadOnly { MemoryPreviewBanner() }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .arrowKeyNavigation(selection: model.selection) { direction in
                    guard model.searchResults == nil else { return false }
                    let step = direction == .previous || direction == .up ? -1 : 1
                    guard let target = ListNavigation.target(in: Self.order(model), from: model.selection, step: step) else { return false }
                    Task { await model.select(target) }
                    return true
                }
        }
        .pageCanvas()
        .selectionInspector(isPresented: model.selection != nil, deselect: { Task { await model.select(nil) } }) {
            ActivityInspector(model: model, openScreenHistory: openScreenHistory)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.beginNewNote()
                } label: {
                    Label("新建笔记", systemImage: "square.and.pencil")
                }
                .disabled(model.isReadOnly || model.searchResults != nil)
                .help(model.isReadOnly ? MemoryLabels.previewDetail : String(localized: "为这一天写一条笔记"))
                Menu {
                    if let eraseRange {
                        Button("删除时间段…") {
                            let range = Self.suggestedEraseRange(day: model.day, now: model.currentTime, calendar: model.displayCalendar)
                            eraseRange(range.lowerBound, range.upperBound)
                        }
                        Divider()
                    }
                    MemoryExportButtons { exportRequest = $0 }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                .help("更多操作")
            }
        }
        .memoryExport(model.export, request: $exportRequest)
        .task { await model.refreshIfNeeded() }
        .task(id: model.day) {
            // 记忆生成每隔一段时间写一次活动：看今天时定期刷新。正在编辑时不打扰。
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard model.isToday, model.activityEditor == nil, model.noteEditor == nil, model.searchResults == nil else { continue }
                await model.load()
            }
        }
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

    /// 这一页上可选中的条目，按从上到下的先后：总结、活动、笔记。
    static func order(_ model: ActivityPageModel) -> [DayItem] {
        model.digests.map { .note($0.id) } + model.activities.map { .activity($0.id) } + model.userNotes.map { .note($0.id) }
    }

    /// "删除时间段"的初值：这一天最近的一小时（今天是到现在为止的一小时）。范围由用户在面板里自己调整。
    static func suggestedEraseRange(day: Date, now: Date, calendar: Calendar) -> ClosedRange<Date> {
        let end: Date
        if calendar.isDate(day, inSameDayAs: now) {
            end = now
        } else {
            end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: day)) ?? day.addingTimeInterval(86_400)
        }
        return end.addingTimeInterval(-3600)...end
    }

    @ViewBuilder
    private var content: some View {
        if let results = model.searchResults {
            ActivitySearchResults(model: model, results: results)
        } else {
            VStack(spacing: 0) {
                // 日期固定在页面顶部，不随内容滚走：往下翻看一天的活动时，仍然知道在看哪一天、也随时能翻天。
                PageBar { DayHeader(model: model) }
                    .padding(.bottom, 6)
                // 内容滚到日期下面时才出现的一条细线：没有滚动时不需要分隔。
                Divider().opacity(scrolled ? 1 : 0)
                ScrollViewReader { proxy in
                    PageScroll(topAnchor: Self.topAnchor) {
                        VStack(alignment: .leading, spacing: PageLayout.cardSpacing) {
                            day
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                    }
                    .onChange(of: model.selection) { _, selected in
                        // 方向键移到屏幕外的一条时把它滚进来。
                        guard let selected else { return }
                        withAnimation(.easeInOut(duration: 0.15)) { proxy.scrollTo(Self.rowId(selected)) }
                    }
                    .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 4 } action: { _, isScrolled in
                        scrolled = isScrolled
                    }
                    .onChange(of: model.phase) { scrollToLatest(proxy) }
                    .onChange(of: model.day) {
                        scrolledDay = nil
                        proxy.scrollTo(Self.topAnchor, anchor: .top)
                    }
                }
            }
        }
    }

    private static let topAnchor = "day-top"

    /// 一条可选中的条目在滚动区域里的标识。
    static func rowId(_ item: DayItem) -> String {
        switch item {
        case .activity(let id): id
        case .note(let id): "note:\(id)"
        }
    }

    /// 今天默认停在最新的一条活动上（只在这一天第一次读出来时滚动一次，之后不抢用户的滚动位置）。
    private func scrollToLatest(_ proxy: ScrollViewProxy) {
        guard model.phase == .loaded, model.isToday, scrolledDay != model.day, let last = model.activities.last else { return }
        scrolledDay = model.day
        proxy.scrollTo(last.id, anchor: .bottom)
    }

    @ViewBuilder
    private var day: some View {
        if case .failed(let error) = model.phase {
            MemoryFailureView(title: String(localized: "无法读取活动"), error: error) { Task { await model.load() } }
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else if model.phase == .loaded || !model.activities.isEmpty {
            if model.selection == nil, model.actionError != nil || model.notice != nil {
                MemoryActionMessage(error: model.actionError, notice: model.notice).padding(.horizontal, BoardLayout.inset)
            }
            ForEach(model.digests) { digest in
                Card {
                    DaySummaryBlock(note: digest, isSelected: model.selection == .note(digest.id)) {
                        Task { await model.select(model.selection == .note(digest.id) ? nil : .note(digest.id)) }
                    }
                }
                .id(Self.rowId(.note(digest.id)))
            }
            timeline
            DayNotesSection(model: model)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
        }
    }

    @ViewBuilder
    private var timeline: some View {
        if model.activities.isEmpty {
            DayEmptyView(model: model, openScreenHistory: openScreenHistory)
        } else {
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    DayTotalLine(statistics: model.statistics)
                    ForEach(model.activities) { record in
                        Group {
                            if record.isPlaceholder {
                                ActivityPlaceholderRow(record: record, model: model)
                            } else {
                                ActivityTimelineRow(record: record, model: model, showsThumbnail: contentWidth >= 560)
                            }
                        }
                        .id(record.id)
                    }
                }
            }
            if let status = model.dayStatus {
                QuietNotice(symbol: Self.symbol(status), text: footnote(status))
                    .padding(.horizontal, BoardLayout.inset - PageLayout.rowInset)
            }
        }
    }

    static func symbol(_ status: DayStatus) -> String {
        switch status {
        case .paused: "pause.circle"
        case .pending: "clock"
        case .generationOff: "moon.zzz"
        }
    }

    /// 已有活动时，时间线末尾的一句说明。
    private func footnote(_ status: DayStatus) -> String {
        switch status {
        case .paused:
            return String(localized: "记录已暂停。继续记录后，新的活动会出现在这里。")
        case .pending(let since):
            guard let since else { return String(localized: "这一天的屏幕记录还没有整理成活动。") }
            let time = DayText.time(since, calendar: model.displayCalendar, locale: locale)
            return String(localized: "\(time) 之后的屏幕记录还没有整理成活动，Amai 每隔一段时间整理一次。")
        case .generationOff:
            return String(localized: "之后的屏幕记录没有整理成活动：记忆生成没有开启。")
        }
    }
}

extension ActivityRecord {
    /// 离开、空闲与暂停记录的时段：由规则写下的占位，不是一件"做了的事"。
    var isPlaceholder: Bool { category == ActivityCategory.idle.rawValue || origin.hasPrefix("rule:") }

    /// 受用户修改保护：之后的整理只能延长它的时间、补充来源。
    var isUserProtected: Bool { userEditedAt != nil || origin == WriteAuthor.user.storageValue }

    var displayTitle: String { title.isEmpty ? String(localized: "（没有标题）") : title }
}

enum ActivityText {
    /// "09:12 – 10:05"；起止相同时只有一个时刻。
    static func timeRange(_ record: ActivityRecord, locale: Locale, timeZone: TimeZone = .current) -> String {
        guard record.end > record.start else {
            var single = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
            single.timeZone = timeZone
            return single.format(record.start)
        }
        var style = Date.IntervalFormatStyle(date: .omitted, time: .shortened, locale: locale)
        style.timeZone = timeZone
        return style.format(record.start..<record.end)
    }
}

// MARK: - 日期

/// 页面顶部的日期：星期与"今天 / 昨天"在上，日期在下（点开可以选一天），右侧是前后翻天与回到今天。
struct DayHeader: View {
    @Bindable var model: ActivityPageModel
    @State private var picking = false
    @Environment(\.locale) private var locale

    var body: some View {
        let calendar = model.displayCalendar
        let now = model.currentTime
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.caption(model.day, now: now, calendar: calendar, locale: locale))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Button {
                    picking = true
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(DayText.monthDay(model.day, now: now, calendar: calendar, locale: locale))
                            .font(.system(size: 28, weight: .bold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("选择日期")
                .popover(isPresented: $picking, arrowEdge: .bottom) {
                    DatePicker(
                        "", selection: Binding(get: { model.day }, set: { date in
                            picking = false
                            Task { await model.setDay(date) }
                        }),
                        in: ...now, displayedComponents: .date
                    )
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .padding(12)
                }
            }
            Spacer(minLength: 12)
            if model.phase == .loading { ProgressView().controlSize(.small) }
            HStack(spacing: 2) {
                Button { Task { await model.shiftDay(by: -1) } } label: { Image(systemName: "chevron.left") }
                    .help("前一天")
                    .accessibilityLabel(Text("前一天"))
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Button("今天") { Task { await model.goToToday() } }
                    .disabled(model.isToday)
                    .help("回到今天")
                    .keyboardShortcut("t", modifiers: .command)
                Button { Task { await model.shiftDay(by: 1) } } label: { Image(systemName: "chevron.right") }
                    .help("后一天")
                    .accessibilityLabel(Text("后一天"))
                    .disabled(model.isToday)
                    .keyboardShortcut(.rightArrow, modifiers: .command)
            }
            .buttonStyle(.borderless)
            .controlSize(.large)
        }
        .padding(.horizontal, BoardLayout.inset)
    }

    /// "今天 · 星期六"；不是今天、昨天时只有星期。
    static func caption(_ day: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let weekday = DayText.weekday(day, calendar: calendar, locale: locale)
        if let relative = DayText.relativeName(day, now: now, calendar: calendar) { return "\(relative) · \(weekday)" }
        return weekday
    }
}

// MARK: - 总结

/// 这一天的总结（日终摘要）。系统生成、只读；点开可以看它的隐私等级。
struct DaySummaryBlock: View {
    let note: NoteRecord
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        SelectableRow(isSelected: isSelected, compact: true, verticalPadding: 10, action: select) {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text("这一天的总结")
                } icon: {
                    Image(systemName: "text.alignleft")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                MarkdownView(note.body.trimmingCharacters(in: .whitespacesAndNewlines))
                    .textSelection(.disabled)
                    .lineSpacing(3)
            }
        }
    }
}

// MARK: - 时间线

/// 时间线上的一条活动：左侧时间，中间标题、摘要、应用与时长，右侧一张这段时间的截图。
struct ActivityTimelineRow: View {
    let record: ActivityRecord
    @Bindable var model: ActivityPageModel
    let showsThumbnail: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        SelectableRow(isSelected: model.selection == .activity(record.id), compact: true, verticalPadding: 10) {
            Task { await model.select(model.selection == .activity(record.id) ? nil : .activity(record.id)) }
        } content: {
            HStack(alignment: .top, spacing: 16) {
                TimelineTime(start: record.start, end: record.end, calendar: model.displayCalendar, locale: locale)
                VStack(alignment: .leading, spacing: 5) {
                    Text(record.displayTitle)
                        .font(.headline)
                        .lineLimit(2)
                    if !record.summary.isEmpty {
                        Text(record.summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .lineSpacing(2)
                    }
                    HStack(spacing: 8) {
                        if !record.apps.isEmpty { AppList(identifiers: record.apps) }
                        Text(DayText.duration(from: record.start, to: record.end))
                        ConcurrentLabel(others: model.concurrentActivities(with: record))
                        if record.isUserProtected {
                            Image(systemName: "lock.fill")
                                .help(String(localized: "受你的保护"))
                                .accessibilityLabel(Text("受你的保护"))
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if showsThumbnail, let frames = model.frameLoader, let images = model.imageLoader {
                    ActivityThumbnail(record: record, frames: frames, images: images)
                }
            }
        }
    }
}

/// 时间线开头的一行：这一天的活动一共多久。同时进行的时间只算一次，所以会比各条相加的少；有这种情况时说明。
struct DayTotalLine: View {
    let statistics: DayActivityStatistics

    var body: some View {
        if statistics.total > 0 {
            Text(Self.text(statistics))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, CardLayout.inset)
                .padding(.top, 6)
                .padding(.bottom, 4)
                .help(statistics.parallel >= 60 ? String(localized: "同时进行的几件事只算一次时间，所以合计会少于各条活动的时长之和。") : "")
        }
    }

    static func text(_ statistics: DayActivityStatistics) -> String {
        let total = DayText.duration(statistics.total)
        guard statistics.parallel >= 60 else { return String(localized: "活动合计 \(total)") }
        return String(localized: "活动合计 \(total)，其中 \(DayText.duration(statistics.parallel))同时进行多件事")
    }
}

/// 这条活动进行的同时还有别的活动。标题在悬停说明里，也在右侧的详情里列出。
struct ConcurrentLabel: View {
    let others: [ActivityRecord]

    var body: some View {
        if !others.isEmpty {
            HStack(spacing: 3) {
                Image(systemName: "square.on.square")
                Text(Self.text(others.count))
            }
            .lineLimit(1)
            .help(others.map(\.displayTitle).joined(separator: "\n"))
            .accessibilityElement(children: .combine)
        }
    }

    static func text(_ count: Int) -> String {
        count == 1 ? String(localized: "与另一件事同时进行") : String(localized: "与另外 \(count) 件事同时进行")
    }
}

/// 时间一栏：开始时间在上，结束时间在下。宽度固定，标题才能对齐；12 小时制放不下时缩小字号而不是换行。
struct TimelineTime: View {
    let start: Date
    let end: Date
    let calendar: Calendar
    let locale: Locale

    static let width: CGFloat = 62

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(DayText.time(start, calendar: calendar, locale: locale))
                .font(.callout.monospacedDigit().weight(.medium))
            if end > start {
                Text(DayText.time(end, calendar: calendar, locale: locale))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(width: Self.width, alignment: .trailing)
        .padding(.top, 1)
    }
}

/// 离开、空闲或暂停记录的时段：一行很轻的文字，说明时间线上的这段空白是什么。
struct ActivityPlaceholderRow: View {
    let record: ActivityRecord
    @Bindable var model: ActivityPageModel
    @Environment(\.locale) private var locale

    var body: some View {
        SelectableRow(isSelected: model.selection == .activity(record.id), compact: true, verticalPadding: 10) {
            Task { await model.select(model.selection == .activity(record.id) ? nil : .activity(record.id)) }
        } content: {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(DayText.time(record.start, calendar: model.displayCalendar, locale: locale))
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(width: TimelineTime.width, alignment: .trailing)
                Text(verbatim: "\(record.displayTitle) · \(DayText.duration(from: record.start, to: record.end))")
                    .font(.callout)
                    .lineLimit(1)
            }
            .foregroundStyle(.tertiary)
            .padding(.vertical, -4)
        }
    }
}

/// 一条活动的缩略图：这段时间中间的一张焦点窗口截图。这段时间没有截图时留空（位置保留，标题才能对齐）。
struct ActivityThumbnail: View {
    let record: ActivityRecord
    let frames: @Sendable (_ activity: String, _ from: Date, _ to: Date, _ limit: Int) async throws -> [ObservationFrame]
    let images: ScreenshotLoader

    static let size = CGSize(width: 128, height: 80)

    @State private var image: NSImage?
    @State private var resolved = false

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.size.width, height: Self.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
            } else if !resolved {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.05))
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityHidden(true)
        .task(id: "\(record.id)|\(record.end.timeIntervalSince1970)") {
            defer { resolved = true }
            guard let frame = try? await frames(record.id, record.start, record.end, 1).first else {
                image = nil
                return
            }
            if case .image(let loaded) = await ScreenshotCache.shared.load(frame.id, maxHeight: 200, with: images) { image = loaded }
        }
    }
}

// MARK: - 空状态

/// 这一天没有活动。原因不同，说法也不同：没有屏幕记录、已暂停记录、还没整理完、记忆生成没有开启。
struct DayEmptyView: View {
    @Bindable var model: ActivityPageModel
    let openScreenHistory: ((_ from: Date, _ to: Date) -> Void)?

    var body: some View {
        let text = Self.text(status: model.dayStatus, isToday: model.isToday)
        VStack(spacing: 8) {
            Image(systemName: text.symbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
            Text(text.title)
                .font(.title3.weight(.semibold))
            Text(text.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
            if text.offersScreenHistory, let openScreenHistory {
                Button("查看屏幕记录") {
                    let calendar = model.displayCalendar
                    let end = calendar.date(byAdding: .day, value: 1, to: model.day) ?? model.day.addingTimeInterval(86_400)
                    openScreenHistory(model.day, min(end.addingTimeInterval(-1), model.currentTime))
                }
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }

    struct Wording: Equatable {
        let symbol: String
        let title: String
        let detail: String
        let offersScreenHistory: Bool
    }

    static func text(status: DayStatus?, isToday: Bool) -> Wording {
        switch status {
        case .paused:
            Wording(
                symbol: "pause.circle", title: String(localized: "记录已暂停"),
                detail: String(localized: "今天还没有活动。在菜单栏的 Amai 菜单里继续记录后，新的活动会出现在这里。"), offersScreenHistory: false
            )
        case .pending:
            Wording(
                symbol: "clock", title: String(localized: "还没有整理完"),
                detail: String(localized: "这一天的屏幕记录还没有整理成活动。Amai 每隔一段时间整理一次，稍后再来看。"), offersScreenHistory: true
            )
        case .generationOff:
            Wording(
                symbol: "moon.zzz", title: String(localized: "屏幕记录没有整理成活动"),
                detail: String(localized: "这一天有屏幕记录，但记忆生成没有开启。在设置里开启后，Amai 会把屏幕记录整理成活动与记忆。"),
                offersScreenHistory: true
            )
        case nil:
            isToday
                ? Wording(
                    symbol: "sun.max", title: String(localized: "今天还没有活动"),
                    detail: String(localized: "Amai 会把屏幕记录整理成活动，按时间显示在这里。"), offersScreenHistory: false
                )
                : Wording(
                    symbol: "calendar", title: String(localized: "这一天没有活动"),
                    detail: String(localized: "这一天没有屏幕记录，或者记录已经超过保留期限。"), offersScreenHistory: false
                )
        }
    }
}

// MARK: - 笔记

/// 这一天你写的笔记。没有笔记时只留一行很轻的入口。
struct DayNotesSection: View {
    @Bindable var model: ActivityPageModel

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: String(localized: "笔记"), symbol: "pencil.line") {
                    Button {
                        model.beginNewNote()
                    } label: {
                        Label("新建笔记", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.isReadOnly)
                }
                if model.userNotes.isEmpty {
                    Text("这一天还没有笔记。笔记按你写下的原样保存，只有你能修改。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, CardLayout.inset)
                        .padding(.top, 2)
                        .padding(.bottom, 10)
                }
                ForEach(model.userNotes) { note in
                    SelectableRow(isSelected: model.selection == .note(note.id), compact: true, verticalPadding: 9) {
                        Task { await model.select(model.selection == .note(note.id) ? nil : .note(note.id)) }
                    } content: {
                        MarkdownView(note.body.trimmingCharacters(in: .whitespacesAndNewlines))
                            .textSelection(.disabled)
                    }
                    .id(ActivityDayView.rowId(.note(note.id)))
                }
            }
        }
    }
}

// MARK: - 检索结果

/// 关键词检索的结果：全部日期的活动，新的在前。点一条回到它所在的那一天并选中它。
struct ActivitySearchResults: View {
    @Bindable var model: ActivityPageModel
    let results: [ActivityRecord]
    @Environment(\.locale) private var locale

    var body: some View {
        if let error = model.searchError {
            MemoryFailureView(title: String(localized: "无法检索活动"), error: error) { Task { await model.search() } }
        } else if results.isEmpty {
            ContentUnavailableView.search(text: model.keywords)
        } else {
            PageScroll {
                VStack(alignment: .leading, spacing: 10) {
                    BoardHeading(title: String(localized: "找到 \(results.count) 条活动"), minor: true)
                    Card {
                      LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(results) { record in
                        SelectableRow(isSelected: false, compact: true, verticalPadding: 9) {
                            Task { await model.show(activityId: record.id, day: record.day) }
                        } content: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(caption(record))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(record.displayTitle)
                                    .font(.headline)
                                    .lineLimit(2)
                                if !record.summary.isEmpty {
                                    Text(record.summary)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        }
                      }
                    }
                }
            }
        }
    }

    private func caption(_ record: ActivityRecord) -> String {
        let calendar = model.displayCalendar
        let day = DayText.monthDay(record.start, now: model.currentTime, calendar: calendar, locale: locale)
        return "\(day) · \(ActivityText.timeRange(record, locale: locale, timeZone: calendar.timeZone))"
    }
}

// MARK: - 详情

/// 右侧的详情：选中的活动、笔记或总结。
struct ActivityInspector: View {
    @Bindable var model: ActivityPageModel
    let openScreenHistory: ((_ from: Date, _ to: Date) -> Void)?

    var body: some View {
        if let record = model.selectedActivity {
            InspectorScaffold(title: String(localized: "活动"), close: close) {
                ActivityDetailView(model: model, record: record, openScreenHistory: openScreenHistory)
                    .id(record.id)
            }
        } else if let note = model.selectedNote {
            InspectorScaffold(title: note.isDayDigest ? String(localized: "总结") : String(localized: "笔记"), close: close) {
                NoteDetailView(model: model, note: note)
                    .id(note.id)
            }
        } else {
            // 选中的那一条刚被删除或移到了别的日期：这一栏随即收起，这里只是过渡。
            Color.clear
        }
    }

    private func close() {
        Task { await model.select(nil) }
    }
}

struct ActivityDetailView: View {
    @Bindable var model: ActivityPageModel
    let record: ActivityRecord
    let openScreenHistory: ((_ from: Date, _ to: Date) -> Void)?
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
          VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(record.displayTitle)
                    .font(.title3.weight(.semibold))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "\(ActivityText.timeRange(record, locale: locale, timeZone: model.displayCalendar.timeZone)) · \(DayText.duration(from: record.start, to: record.end))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if !record.summary.isEmpty {
                Text(record.summary)
                    .textSelection(.enabled)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let others = model.concurrentActivities(with: record)
            if !others.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("同时进行")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(others) { other in
                        Button {
                            Task { await model.select(.activity(other.id)) }
                        } label: {
                            Text(verbatim: "\(other.displayTitle) · \(ActivityText.timeRange(other, locale: locale, timeZone: model.displayCalendar.timeZone))")
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .buttonStyle(.link)
                    }
                }
                .font(.callout)
            }
            if !record.apps.isEmpty {
                AppList(identifiers: record.apps, limit: 6)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button("编辑") { model.beginEditActivity() }
                    .disabled(!editable)
                Button("删除…", role: .destructive) { model.requestDeleteSelection() }
                    .disabled(!editable)
                if model.isWorking { ProgressView().controlSize(.small) }
            }
            MemoryActionMessage(error: model.actionError, notice: model.notice)
            if record.isUserProtected {
                Label {
                    Text("受你的保护：之后的整理只能延长它的时间、补充来源，不会改写或删除它。")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "lock.fill")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if !record.isPlaceholder {
                Label {
                    Text("由 Amai 根据屏幕内容整理，可能有误。你编辑之后，它就受你的保护。")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "sparkles")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
            // 与记忆的详情同样的三层：这条活动本身；它和什么有关（截图、证据）；关于这条记录。
            Divider()
            if let frames = model.frameLoader, let images = model.imageLoader {
                VStack(alignment: .leading, spacing: 10) {
                    ActivityScreenshots(record: record, frames: frames, images: images, calendar: model.displayCalendar)
                    if let openScreenHistory {
                        Button("在屏幕记录中查看这段时间") { openScreenHistory(record.start, record.end) }
                            .buttonStyle(.link)
                            .font(.callout)
                    }
                }
            }
            EvidenceSection(phase: model.evidence, canOpen: model.canOpenEvidence) { model.open($0) }
            InspectorSection(title: String(localized: "详细信息")) {
                VStack(alignment: .leading, spacing: 8) {
                    DerivedPrivacyRow(level: record.privacyLevel, basis: record.privacyBasis, editable: editable) { level in
                        Task { await model.setActivityLevel(level) }
                    }
                    ActivityTopicsRow(topics: record.topics, editable: editable && model.canSetActivityTopics) { categories in
                        Task { await model.setActivityTopics(categories) }
                    }
                    MemoryFactRow(label: String(localized: "由来")) { Text(MemoryLabels.origin(record.origin)) }
                    if let confidence = record.confidence {
                        MemoryFactRow(label: String(localized: "置信度")) {
                            Text(confidence.formatted(.percent.precision(.fractionLength(0)).locale(locale)))
                        }
                    }
                }
            }
        }
    }
}

/// 一条活动这段时间的截图（均匀抽取）。读不到图的（已过期、文件缺失）不留空位；一张都没有时说明一句。
struct ActivityScreenshots: View {
    let record: ActivityRecord
    let frames: @Sendable (_ activity: String, _ from: Date, _ to: Date, _ limit: Int) async throws -> [ObservationFrame]
    let images: ScreenshotLoader
    let calendar: Calendar

    /// 详情里最多显示几张截图。
    static let limit = 12

    private struct Shot: Identifiable {
        let frame: ObservationFrame
        let image: NSImage
        var id: String { frame.id }
    }

    @State private var shots: [Shot] = []
    @State private var loading = true
    @State private var enlarged: Shot?
    @Environment(\.locale) private var locale

    var body: some View {
        InspectorSection(title: String(localized: "截图")) {
            if shots.isEmpty {
                Text(loading ? String(localized: "正在读取…") : String(localized: "这段时间没有保存截图。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], alignment: .leading, spacing: 10) {
                    ForEach(shots) { shot in
                        VStack(alignment: .leading, spacing: 3) {
                            Image(nsImage: shot.image)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
                                .onTapGesture { enlarged = shot }
                                .help("点击放大")
                            Text(caption(shot.frame))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
        .task(id: record.id) { await load() }
        .sheet(item: $enlarged) { shot in
            EnlargedScreenshot(image: shot.image) { enlarged = nil }
        }
    }

    private func caption(_ frame: ObservationFrame) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .standard, locale: locale)
        style.timeZone = calendar.timeZone
        let time = style.format(frame.time)
        if let app = frame.appName, !app.isEmpty { return "\(time) · \(app)" }
        return time
    }

    private func load() async {
        shots = []
        loading = true
        defer { loading = false }
        guard let found = try? await frames(record.id, record.start, record.end, Self.limit) else { return }
        for frame in found {
            if Task.isCancelled { return }
            if case .image(let image) = await ScreenshotCache.shared.load(frame.id, maxHeight: 720, with: images) {
                shots.append(Shot(frame: frame, image: image))
            }
        }
    }
}

struct NoteDetailView: View {
    @Bindable var model: ActivityPageModel
    let note: NoteRecord
    @Environment(\.locale) private var locale

    private var editable: Bool { !model.isReadOnly && !model.isWorking && !note.isDayDigest }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            MarkdownView(note.body.trimmingCharacters(in: .whitespacesAndNewlines))
            if note.isDayDigest {
                Text("总结由 Amai 生成，不在这里编辑。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    Button("编辑") { model.beginEditNote() }
                        .disabled(!editable)
                    Button("删除…", role: .destructive) { model.requestDeleteSelection() }
                        .disabled(!editable)
                    if model.isWorking { ProgressView().controlSize(.small) }
                }
            }
            MemoryActionMessage(error: model.actionError, notice: model.notice)
            Divider()
            InspectorSection(title: String(localized: "详细信息")) {
                VStack(alignment: .leading, spacing: 8) {
                    DerivedPrivacyRow(level: note.privacyLevel, basis: note.privacyBasis, editable: editable) { level in
                        Task { await model.setNoteLevel(level) }
                    }
                    MemoryFactRow(label: String(localized: "由来")) {
                        Text(note.isDayDigest ? String(localized: "系统生成") : MemoryLabels.origin(note.origin))
                    }
                    MemoryFactRow(label: String(localized: "更新于")) {
                        Text(note.updatedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)))
                    }
                }
            }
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
