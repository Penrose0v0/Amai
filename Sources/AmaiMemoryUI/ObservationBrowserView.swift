import AmaiCore
import AmaiStore
import SwiftUI

/// 感知数据窗口：检索主数据库里保存的屏幕文字，查看一条感知数据的全部内容块，调整隐私等级，删除一段时间的数据。
///
/// - 上方是检索条件（关键词、时间范围、应用）；左侧是结果，按时间从新到旧、滚动到底时读取下一页；
///   右侧是选中那一条的详情（`ObservationDetailPane`）。
/// - 所有状态与操作都在 `ObservationBrowserModel` 里，这里只负责呈现。
/// - 出错（例如数据库不可用）与"没有数据"是两种不同的画面。
public struct ObservationBrowserView: View {
    @Bindable var model: ObservationBrowserModel

    public init(model: ObservationBrowserModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            ObservationFilterBar(model: model)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 640, minHeight: 420)
        .task { await model.refreshIfNeeded() }
        .sheet(isPresented: Binding(get: { model.erase != nil }, set: { if !$0 { model.endErase() } })) {
            ObservationEraseSheet(model: model)
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .failed(let error) = model.phase {
            ObservationFailureView(error: error) { Task { await model.search() } }
        } else if !model.hits.isEmpty {
            HSplitView {
                ObservationResultList(model: model)
                    .frame(minWidth: 280, idealWidth: 340, maxWidth: 480)
                ObservationDetailPane(model: model)
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if model.phase == .loaded {
            ObservationEmptyView(model: model)
        } else {
            ProgressView("正在读取感知数据…")
        }
    }
}

// MARK: - 检索条件

struct ObservationFilterBar: View {
    @Bindable var model: ObservationBrowserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索屏幕文字", text: $model.keywords)
                        .textFieldStyle(.plain)
                        .frame(minWidth: 120)
                        .onSubmit(search)
                    if !model.keywords.isEmpty {
                        Button {
                            model.keywords = ""
                            search()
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

                Picker("时间范围", selection: $model.timeRange) {
                    ForEach(ObservationTimeRange.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()

                appFilter

                Button(action: search) {
                    Label("重新检索", systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .help("重新检索")

                if model.phase == .loading {
                    ProgressView().controlSize(.small)
                }

                Button("删除时间段…") { Task { await model.beginErase() } }
                    .help("删除一段时间内保存的全部感知数据")
            }
            if model.timeRange == .custom {
                HStack(spacing: 12) {
                    DatePicker("从", selection: $model.customStart)
                    DatePicker("到", selection: $model.customEnd)
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onChange(of: model.timeRange) { search() }
        .onChange(of: model.customStart) { if model.timeRange == .custom { search() } }
        .onChange(of: model.customEnd) { if model.timeRange == .custom { search() } }
    }

    /// 应用筛选：按应用名的一部分匹配。菜单里只有本次结果中出现过的应用，不是全部应用的清单。
    private var appFilter: some View {
        HStack(spacing: 2) {
            TextField("应用", text: $model.appFilter)
                .textFieldStyle(.roundedBorder)
                .frame(width: 130)
                .onSubmit(search)
                .help("按应用名称筛选，输入名称的一部分即可")
            Menu {
                Button("全部应用") {
                    model.appFilter = ""
                    search()
                }
                if !model.knownApps.isEmpty { Divider() }
                ForEach(model.knownApps, id: \.self) { name in
                    Button(name) {
                        model.appFilter = name
                        search()
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("从已显示的结果里出现过的应用中选择")
        }
    }

    private func search() {
        Task { await model.search() }
    }
}

// MARK: - 结果列表

struct ObservationResultList: View {
    @Bindable var model: ObservationBrowserModel
    @Environment(\.locale) private var locale

    var body: some View {
        List(selection: Binding(get: { model.selection }, set: { id in Task { await model.select(id) } })) {
            ForEach(model.hits) { hit in
                ObservationHitRow(hit: hit, keywords: model.submitted?.keywords ?? "", locale: locale)
                    .tag(hit.id)
            }
            footer
        }
        .listStyle(.inset)
    }

    /// 列表末尾：滚动到这里时读取下一页；读取失败时保留已有结果并单独提示。
    @ViewBuilder
    private var footer: some View {
        if model.isLoadingMore {
            HStack {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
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
                .foregroundStyle(.secondary)
        }
    }
}

/// 一条结果：时间（同一内容多次出现时显示起止与次数）、应用、窗口标题、命中处的摘录。
struct ObservationHitRow: View {
    let hit: ObservationHit
    let keywords: String
    let locale: Locale

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(Self.timeText(hit, locale: locale))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if hit.count > 1 {
                    Text("\(hit.count) 次")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                        .help("同样的内容在这段时间里出现的次数")
                }
            }
            HStack(spacing: 6) {
                Text(Self.appName(hit.appName, bundleId: hit.bundleId))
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
            if hit.excerpt.isEmpty {
                Text("没有屏幕文字")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            } else {
                Text(Self.highlighted(Self.displayExcerpt(hit.excerpt), keywords: keywords))
                    .font(.callout)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 3)
    }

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

// MARK: - 空状态与出错

/// 检索成功但没有结果。有筛选条件时提示放宽条件；没有时说明这段时间确实没有数据。
struct ObservationEmptyView: View {
    @Bindable var model: ObservationBrowserModel

    var body: some View {
        if model.submitted?.hasFilters == true {
            ContentUnavailableView {
                Label("没有找到符合条件的感知数据", systemImage: "magnifyingglass")
            } description: {
                Text("可以换一个关键词或应用，或者扩大时间范围。")
            } actions: {
                if model.timeRange == .today || model.timeRange == .yesterday {
                    // 检索条件栏监听时间范围的变化，改了就会重新检索。
                    Button("在最近 7 天里查找") { model.timeRange = .last7Days }
                }
            }
        } else {
            ContentUnavailableView {
                Label("这段时间没有感知数据", systemImage: "text.viewfinder")
            } description: {
                Text("Amai 保存屏幕上的文字之后，会按时间显示在这里。")
            }
        }
    }
}

/// 读取失败。与空状态分开：数据库不可用时不能让用户以为数据没了。
struct ObservationFailureView: View {
    let error: ObservationUIError
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            if error == .storeDisabled {
                Label("感知数据的保存已关闭", systemImage: "pause.circle")
            } else {
                Label("无法读取感知数据", systemImage: "exclamationmark.triangle")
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
