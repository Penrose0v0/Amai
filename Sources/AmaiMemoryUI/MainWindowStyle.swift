import AmaiCore
import AmaiStore
import AppKit
import SwiftUI

// 主窗口三个页面共用的排版与小组件。
//
// 视觉上的约定（改一处时请保持一致）：
// - 内容优先：阅读栏居中、宽度有上限；用留白与字体层级分组，不用嵌套的卡片与背景块；
// - 分隔线只用在两类内容之间，不用在每一行之间；
// - 强调色只用系统强调色，不按分类着色；选中与悬停用同一种很浅的底色；
// - 明暗两种外观都只用语义颜色（primary / secondary / tertiary 与系统背景）。

enum PageLayout {
    /// 阅读栏的最大宽度：一行中文约 45 个字，英文约 90 个字符。
    static let readingWidth: CGFloat = 760
    static let horizontalPadding: CGFloat = 32
    /// 可选中的一行在文字之外留出的内边距：选中底色比文字宽一圈，文字仍与标题左对齐。
    static let rowInset: CGFloat = 12
    static let inspectorMin: CGFloat = 340
    static let inspectorIdeal: CGFloat = 400
    static let inspectorMax: CGFloat = 560
}

/// 页面的滚动区域：内容居中，宽度不超过阅读栏。
struct PageScroll<Content: View>: View {
    var maxWidth: CGFloat = PageLayout.readingWidth
    /// 整块内容（含上下留白）的标识：用 `ScrollViewReader` 滚回最顶端时以它为目标。
    var topAnchor: String?
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: maxWidth, alignment: .leading)
                .padding(.horizontal, PageLayout.horizontalPadding)
                .padding(.top, 20)
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity)
                .id(topAnchor ?? "page-content")
        }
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
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            content
                .padding(.horizontal, PageLayout.rowInset)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
struct TabStrip<Value: Hashable>: View {
    let items: [(value: Value, title: String)]
    let selection: Value
    let select: (Value) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(items, id: \.value) { item in
                    TabStripItem(title: item.title, isSelected: item.value == selection) { select(item.value) }
                }
            }
        }
    }
}

private struct TabStripItem: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    isSelected ? Color.primary.opacity(0.09) : (hovering ? Color.primary.opacity(0.04) : .clear),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
/// 显示状态单独存一份，不直接把"选中了什么"包成 `Binding` 交给 `inspector`。原因（在隔离预览里实测到的）：
/// 这一栏收起的动画结束时，系统会把"已收起"写回绑定。如果收起之后马上又选中了一条（换分类后立刻点开另一条），
/// 这次迟到的写回看起来和"用户自己把这一栏收起"一模一样，会把新的选择清掉。
/// 所以刚选中条目后的一小段时间里，把"已收起"当作迟到的写回：重新打开，而不是取消选择。
/// 其余时候的"已收起"是用户自己拖回去或收起的：取消选择，页面恢复完整宽度。
private struct SelectionInspector<Panel: View>: ViewModifier {
    let hasSelection: Bool
    let deselect: () -> Void
    @ViewBuilder let panel: () -> Panel
    @State private var shown = false
    @State private var selectedAt = Date.distantPast

    /// 选中条目之后多久以内的"已收起"算作上一次收起动画迟到的写回。比系统的收起动画略长。
    static var settleInterval: TimeInterval { 0.8 }

    func body(content: Content) -> some View {
        content
            .inspector(isPresented: $shown) {
                panel()
                    .inspectorColumnWidth(min: PageLayout.inspectorMin, ideal: PageLayout.inspectorIdeal, max: PageLayout.inspectorMax)
            }
            .onChange(of: hasSelection, initial: true) {
                if hasSelection { selectedAt = Date() }
                shown = hasSelection
            }
            .onChange(of: shown) {
                guard !shown, hasSelection else { return }
                if Date().timeIntervalSince(selectedAt) < Self.settleInterval {
                    shown = true
                } else {
                    deselect()
                }
            }
    }
}

extension View {
    func selectionInspector(isPresented: Bool, deselect: @escaping () -> Void, @ViewBuilder panel: @escaping () -> some View) -> some View {
        modifier(SelectionInspector(hasSelection: isPresented, deselect: deselect, panel: panel))
    }
}

/// Inspector 里的一节：小标题加内容。
struct InspectorSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
        let minutes = max(1, Int((end.timeIntervalSince(start) / 60).rounded()))
        if minutes >= 60 {
            return minutes % 60 == 0
                ? String(localized: "\(minutes / 60) 小时")
                : String(localized: "\(minutes / 60) 小时 \(minutes % 60) 分")
        }
        return String(localized: "\(minutes) 分钟")
    }
}
