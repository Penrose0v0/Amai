import AmaiCore
import Foundation

/// 概览的长度预算。渲染后的文本（`PerceptionOverview.rendered()`）不超过它。
///
/// 两种单位：字符数（Unicode 标量数），或估算的 token 数。token 数是不依赖任何分词器的粗略估算
///（见 `estimatedTokens(in:)`），只用来让输出的长度大致可控，不等于某个具体模型的计数。
public struct OverviewBudget: Sendable, Equatable {
    public enum Unit: Sendable, Equatable {
        case characters
        case estimatedTokens
    }

    public let limit: Int
    public let unit: Unit

    /// 低于下限的预算按下限处理：再小就放不下概览的开头几行与一个段。
    public static let minimumCharacters = 800
    public static let minimumTokens = 400

    public static func characters(_ limit: Int) -> OverviewBudget {
        OverviewBudget(limit: max(limit, minimumCharacters), unit: .characters)
    }

    public static func tokens(_ limit: Int) -> OverviewBudget {
        OverviewBudget(limit: max(limit, minimumTokens), unit: .estimatedTokens)
    }

    /// 一段文本按这个预算的单位计是多少。
    public func cost(of text: String) -> Int {
        switch unit {
        case .characters: text.unicodeScalars.count
        case .estimatedTokens: Self.estimatedTokens(in: text)
        }
    }

    /// 粗略估算：中日韩文字与全角符号每个算 1 个 token，ASCII 字母与空格每 4 个算 1 个，
    /// 其余（数字、标点、其他字母）每 2 个算 1 个。标识与时间这类数字串因此比正文"贵"，与常见分词器的表现方向一致。
    public static func estimatedTokens(in text: String) -> Int {
        (text.unicodeScalars.reduce(0) { $0 + quarterTokens($1) } + 3) / 4
    }

    // 内部一律用"细单位"记账，保证拼接后的开销等于各部分之和（估算 token 时细单位是四分之一个 token）。

    var unitLimit: Int { unit == .characters ? limit : limit * 4 }

    func units(_ scalar: Unicode.Scalar) -> Int {
        unit == .characters ? 1 : Self.quarterTokens(scalar)
    }

    func units(of text: String) -> Int {
        unit == .characters ? text.unicodeScalars.count : text.unicodeScalars.reduce(0) { $0 + Self.quarterTokens($1) }
    }

    private static func quarterTokens(_ scalar: Unicode.Scalar) -> Int {
        let value = scalar.value
        if value >= 0x2E80 { return 4 }
        if value == 0x20 || (value >= 0x41 && value <= 0x5A) || (value >= 0x61 && value <= 0x7A) { return 1 }
        return 2
    }
}

/// 感知概览：一段时间里屏幕上发生了什么。**不调用任何模型**，同样的数据与参数永远得到同样的结果。
///
/// 时间轴被切成"段"。切分的依据是内容的变化，窗口标题只是信号之一：标题不变而内容换了会切开，
/// 标题来回变而每次只停留几秒会并成一段。段的粒度随预算变化：预算小就合并得粗，但不丢掉时间。
/// 每个活动段带若干行**此前在这个时间范围内没有出现过的**文字，以及可以用来继续检索的标识。
///
/// 所有字段都已按访问主体过滤：这个结构只由该主体看得到的东西算出来，切分方式也是。
/// 对用户本人之外的主体，没有任何可见内容的采集（包括被隐私策略跳过的）当作不存在，
/// 它们占的时间落在 `Segment.Kind.gap` 里，与真正没有采集的时间不可区分（见 `isFiltered`）。
public struct PerceptionOverview: Sendable, Equatable {
    public struct Segment: Sendable, Equatable, Identifiable {
        public enum Kind: String, Sendable, Equatable {
            /// 有采到内容的采集，且用户有输入。
            case activity
            /// 有采集，但用户没有输入（`idle_seconds` 超过阈值）。画面可能仍在变化（看视频、阅读）。
            case idle
            /// 被隐私策略跳过：只有原因，没有任何内容与应用信息。
            case skipped
            /// 没有采集数据；`isFiltered` 时也可能是有数据但该主体无权看到。
            case gap
        }

        /// 段号，从 1 起，在一份概览内唯一。
        public let id: Int
        /// 按段里有什么来定：有采到内容的采集就是 `activity` 或 `idle`（取两者中时间长的），
        /// 只有被跳过的采集是 `skipped`，什么采集都没有是 `gap`。
        /// 短暂的空闲、跳过与空档会并入相邻的段（预算很小时较长的也会），各自的秒数仍然如实给出。
        public let kind: Kind
        public let start: Date
        public let end: Date
        public let captureCount: Int
        /// 这一段里出现的窗口，按时长从多到少，至多给出前几个；总数见 `contextCount`。
        public let contexts: [ContextShare]
        public let contextCount: Int
        /// 段内窗口切换的次数。
        public let switchCount: Int
        public let activeSeconds: TimeInterval
        public let idleSeconds: TimeInterval
        public let skippedSeconds: TimeInterval
        public let gapSeconds: TimeInterval
        /// 段内出现过的跳过原因，按时长从多到少。
        public let skipReasons: [String]
        /// 这一段里新出现的内容块数（按文字计，同一行文字只算第一次出现；只算有焦点的面）。
        public let newBlockCount: Int
        /// 新出现内容的摘录，按出现的先后。
        public let excerpts: [Excerpt]
        /// 可以用 `observation(id:as:)` 读取的感知数据：按它们覆盖这一段新增内容的多少选出。
        public let observationIds: [String]
        /// 段里有不止一个窗口：段头只写窗口数，窗口、时长、标识与摘录按窗口分组写在 `windows` 里。
        public var groupedByWindow = false
        /// `groupedByWindow` 时的分组，按窗口在段里的时长排：时长最长的几个窗口（`contexts`）总是列出，其余的窗口有标识或摘录时列出。
        /// `excerpts` 与 `observationIds` 是各组的全部。不分组的段这里为空：段头已经说明了是哪个窗口。
        public var windows: [WindowExcerpts] = []
        /// 窗口级采集里没有焦点、但这一段里出现了新文字的可见窗口（例如副屏上来了新消息的聊天窗口）。
        /// 主时间线（切分、窗口列表、新增数、摘录）只看有焦点的面；这些窗口只在这里出现。整屏采集没有这一项。
        public var backgroundWindows: [BackgroundWindow] = []

        public var duration: TimeInterval { end.timeIntervalSince(start) }

        /// 段内全部摘录（含后台窗口的那一行），按渲染的先后。
        public var allExcerpts: [Excerpt] { excerpts + backgroundWindows.compactMap(\.excerpt) }
    }

    public struct ContextShare: Sendable, Equatable {
        public let appName: String?
        public let bundleId: String?
        public let windowTitle: String?
        public let seconds: TimeInterval
        public let captureCount: Int
    }

    /// 段里一个窗口的摘录与可以读取的感知数据。
    public struct WindowExcerpts: Sendable, Equatable {
        public let appName: String?
        public let bundleId: String?
        public let windowTitle: String?
        /// 这个窗口在段里的时长。
        public let seconds: TimeInterval
        public let observationIds: [String]
        /// 按出现的先后。
        public let excerpts: [Excerpt]
    }

    public struct BackgroundWindow: Sendable, Equatable {
        public let appName: String?
        public let bundleId: String?
        public let windowTitle: String?
        /// 这个窗口在段内得分最高的那一行所在的感知数据。
        public let observationId: String
        /// 这个窗口在段内新出现的行数（主感知数据里已经出现过的不算）。
        public let newBlockCount: Int
        /// 那一行；取不回文字时为 nil。
        public let excerpt: Excerpt?
    }

    public struct Excerpt: Sendable, Equatable {
        /// 稳定的内容块标识（来源关联可以引用它）。
        public let blockId: Int64
        /// 这行文字第一次出现时所在的感知数据。
        public let observationId: String
        public let time: Date
        /// 过长时截断，以 "…" 结尾；换行与控制字符换成空格。
        public let text: String
        /// 这一行在那条感知数据里落在输入框中：尚未发送 / 提交的草稿，不是已发出的消息（写出来带 `〔输入框〕`）。
        public var isDraft = false
    }

    public struct AppShare: Sendable, Equatable {
        public let appName: String?
        public let bundleId: String?
        /// 有输入的活动时长（不含空闲）。
        public let seconds: TimeInterval
        public let captureCount: Int
    }

    public struct Statistics: Sendable, Equatable {
        public var captureCount = 0
        public var activeSeconds: TimeInterval = 0
        public var idleSeconds: TimeInterval = 0
        public var skippedSeconds: TimeInterval = 0
        public var gapSeconds: TimeInterval = 0
        /// 活动时长最多的几个应用；总数见 `appCount`。
        public var apps: [AppShare] = []
        public var appCount = 0
        /// 合并之前切出的段数（按窗口与内容的变化、空闲、跳过、空档切分）。
        public var contentSegmentCount = 0
        public var newBlockCount = 0
        public var excerptCount = 0
    }

    public let from: Date
    public let to: Date
    public let budget: OverviewBudget
    /// 访问主体不是用户本人：结果按权限过滤过，`gap` 可能包含该主体无权看到的时段。
    public let isFiltered: Bool
    public let segments: [Segment]
    public let statistics: Statistics
    /// 渲染时感知数据标识的写法：完整标识 → 短标识（`AmaiDatabase.shortObservationIds`）。没有的写完整标识。
    public var observationLabels: [String: String] = [:]

    public func observationLabel(_ id: String) -> String { observationLabels[id] ?? id }

    /// 给模型看的紧凑文本。格式稳定：开头四行是范围与统计，之后每段一行段头（`#段号 时间 时长 窗口｜采集｜新增`），
    /// 活动段下面缩进给出 `观测 o:<感知数据短标识>` 与若干行 `时:分 b:<内容块 id> 文字`；段里有几个窗口时，
    /// 先写 `窗口 应用「标题」 观测 o:…` 再写这个窗口的摘录。
    /// 标识的写法（`o:…`、`b:…`）就是引用证据时要写的样子，与其他读取工具的结果一致：模型照抄即可。
    /// 长度不超过 `budget`，与时区无关（时间的写法定宽）。
    public func rendered(timeZone: TimeZone = .current) -> String {
        let style = OverviewText.Style(from: from, to: to, timeZone: timeZone)
        var lines = [OverviewText.preamble(self, style: style)]
        for segment in segments {
            lines.append(OverviewText.header(segment, isFiltered: isFiltered, style: style))
            if !segment.groupedByWindow {
                if !segment.observationIds.isEmpty {
                    lines.append(OverviewText.observationLine(segment.observationIds.map(observationLabel)))
                }
                for excerpt in segment.excerpts {
                    lines.append(OverviewText.excerptPrefix(time: excerpt.time, blockId: excerpt.blockId, style: style) + OverviewText.draftMark(excerpt.isDraft) + excerpt.text + "\n")
                }
            }
            for window in segment.windows {
                lines.append(OverviewText.windowLine(window, labels: window.observationIds.map(observationLabel)))
                for excerpt in window.excerpts {
                    lines.append(OverviewText.excerptPrefix(time: excerpt.time, blockId: excerpt.blockId, style: style) + OverviewText.draftMark(excerpt.isDraft) + excerpt.text + "\n")
                }
            }
            for window in segment.backgroundWindows {
                lines.append(OverviewText.backgroundLine(window, label: observationLabel(window.observationId)))
                if let excerpt = window.excerpt {
                    lines.append(OverviewText.excerptPrefix(time: excerpt.time, blockId: excerpt.blockId, style: style) + OverviewText.draftMark(excerpt.isDraft) + excerpt.text + "\n")
                }
            }
        }
        return lines.joined()
    }
}

/// 概览的文本写法。构建概览时用同一组函数计算每一行的开销，所以渲染结果一定在预算之内。
enum OverviewText {
    struct Style {
        /// 范围超过一天时，时间带上日期。只取决于范围的长度，所以每一行的宽度与时区无关。
        let withDate: Bool
        let timeZone: TimeZone

        init(from: Date, to: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) {
            withDate = to.timeIntervalSince(from) > 86_400
            self.timeZone = timeZone
        }
    }

    static let maxNameScalars = 24
    static let maxTitleScalars = 40
    static let maxReasonScalars = 24

    static func preamble(_ overview: PerceptionOverview, style: Style) -> String {
        let s = overview.statistics
        var text = "感知概览 \(dateTime(overview.from, style)) – \(dateTime(overview.to, style))（\(offsetLabel(style.timeZone, at: overview.from))）"
        text += overview.isFiltered ? "｜已按访问权限过滤\n" : "\n"
        text += "采集 \(s.captureCount) 次｜活动 \(duration(s.activeSeconds))｜空闲 \(duration(s.idleSeconds))"
        if !overview.isFiltered || s.skippedSeconds > 0 {
            text += "｜隐私跳过 \(duration(s.skippedSeconds))"
        }
        text += "｜\(gapLabel(overview.isFiltered)) \(duration(s.gapSeconds))\n"
        if !s.apps.isEmpty {
            let shown = s.apps.map { "\(appLabel($0.appName, $0.bundleId)) \(duration($0.seconds))" }
            let rest = s.appCount > s.apps.count ? "；另 \(s.appCount - s.apps.count) 个" : ""
            text += "应用（活动时长）：" + shown.joined(separator: "；") + rest + "\n"
        }
        text += "切分 \(s.contentSegmentCount) 段，合并为 \(overview.segments.count) 段｜新增内容块 \(s.newBlockCount)，摘录 \(s.excerptCount)\n"
        return text
    }

    static func header(_ segment: PerceptionOverview.Segment, isFiltered: Bool, style: Style) -> String {
        var text = "#\(segment.id) \(time(segment.start, style))–\(time(segment.end, style)) \(duration(segment.duration)) "
        switch segment.kind {
        case .gap:
            return text + gapLabel(isFiltered) + "\n"
        case .skipped:
            text += "隐私跳过"
            if !segment.skipReasons.isEmpty {
                text += "（" + segment.skipReasons.map { clipped($0, maxReasonScalars) }.joined(separator: "、") + "）"
            }
        case .idle:
            text += "空闲｜" + contexts(segment)
        case .activity:
            text += contexts(segment)
        }
        if segment.switchCount > 0 { text += "｜切换 \(segment.switchCount) 次" }
        text += "｜采集 \(segment.captureCount)"
        if segment.kind != .skipped { text += "｜新增 \(segment.newBlockCount)" }
        // 并入这一段的其他时间：不让一个被合并的短空闲或跳过从时间上消失。
        var others: [String] = []
        if segment.kind != .idle, segment.idleSeconds > 0 { others.append("空闲 \(duration(segment.idleSeconds))") }
        if segment.kind != .skipped, segment.skippedSeconds > 0 || !segment.skipReasons.isEmpty {
            others.append("隐私跳过 \(duration(segment.skippedSeconds))")
        }
        if segment.gapSeconds > 0 { others.append("\(gapLabel(isFiltered)) \(duration(segment.gapSeconds))") }
        if segment.kind != .activity, segment.activeSeconds > 0 { others.append("活动 \(duration(segment.activeSeconds))") }
        if !others.isEmpty { text += "｜含" + others.joined(separator: "、") }
        return text + "\n"
    }

    private static func contexts(_ segment: PerceptionOverview.Segment) -> String {
        // 分组的段：窗口与时长写在下面各自的一行里。
        if segment.groupedByWindow { return "\(segment.contextCount) 个窗口" }
        guard let first = segment.contexts.first else { return "无窗口信息" }
        if segment.contextCount == 1 { return contextLabel(first) }
        var parts = segment.contexts.map { "\(contextLabel($0)) \(duration($0.seconds))" }
        if segment.contextCount > segment.contexts.count {
            parts.append("另 \(segment.contextCount - segment.contexts.count) 个窗口")
        }
        return parts.joined(separator: "；")
    }

    private static func contextLabel(_ context: PerceptionOverview.ContextShare) -> String {
        let app = appLabel(context.appName, context.bundleId)
        guard let title = context.windowTitle, !title.isEmpty else { return app }
        return "\(app)「\(clipped(title, maxTitleScalars))」"
    }

    /// 应用不可见与应用信息缺失写成同一个样子：两者对访问主体不应可区分。
    private static func appLabel(_ name: String?, _ bundleId: String?) -> String {
        guard let label = [name, bundleId].compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return "未知应用" }
        return clipped(label, maxNameScalars)
    }

    /// `  后台 微信「张伟」 观测 o:<短标识>｜新增 3`：没有焦点的可见窗口，下一行是它的一行摘录。
    static func backgroundLine(_ window: PerceptionOverview.BackgroundWindow, label: String) -> String {
        let context = PerceptionOverview.ContextShare(
            appName: window.appName, bundleId: window.bundleId, windowTitle: window.windowTitle, seconds: 0, captureCount: 0
        )
        return "  后台 \(contextLabel(context)) 观测 \(observationRef(label))｜新增 \(window.newBlockCount)\n"
    }

    /// `  窗口 微信「张伟」 1m 观测 o:<短标识> …`：段里有几个窗口时，一个窗口（及其时长）的一行，下面是它的摘录。没有标识时不写"观测"。
    static func windowLine(_ window: PerceptionOverview.WindowExcerpts, labels: [String]) -> String {
        let context = PerceptionOverview.ContextShare(
            appName: window.appName, bundleId: window.bundleId, windowTitle: window.windowTitle, seconds: window.seconds, captureCount: 0
        )
        let refs = labels.isEmpty ? "" : " 观测 " + labels.map(observationRef).joined(separator: " ")
        return "  窗口 \(contextLabel(context)) \(duration(window.seconds))\(refs)\n"
    }

    /// 输入框里的行（草稿）在文字前带的标记；与 `get_observation` 的写法一致。
    static let draftMarkText = "〔输入框〕"

    static func draftMark(_ isDraft: Bool) -> String { isDraft ? draftMarkText : "" }

    /// 感知数据与内容块在概览里的写法：与证据引用的写法相同（`o:<标识>`、`b:<数字>`）。
    /// 以前概览写成"观测 <标识>"与 `b12`，而引用要写成 `o:…`、`b:12`；小模型会把概览里的样子原样抄进证据（2026-12-07，E17）。
    /// 感知数据写短标识（`label`），读取时与完整标识等价。
    static func observationRef(_ label: String) -> String { "o:\(label)" }
    static func blockRef(_ id: Int64) -> String { "b:\(id)" }

    static func observationLine(_ labels: [String]) -> String {
        "  观测 " + labels.map(observationRef).joined(separator: " ") + "\n"
    }

    static func excerptPrefix(time date: Date, blockId: Int64, style: Style) -> String {
        "  \(time(date, style)) \(blockRef(blockId)) "
    }

    private static func gapLabel(_ isFiltered: Bool) -> String {
        isFiltered ? "无可见数据" : "无采集"
    }

    /// 截断到 `limit` 个标量（含结尾的 "…"），换行与控制字符换成空格：一个内容块或标题在输出里永远只占一行的一部分。
    static func clipped(_ text: String, _ limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var count = 0
        var truncated = false
        for scalar in text.unicodeScalars {
            if count == limit - 1, text.unicodeScalars.count > limit {
                truncated = true
                break
            }
            scalars.append(isLineBreaking(scalar) ? " " : scalar)
            count += 1
        }
        return String(scalars) + (truncated ? "…" : "")
    }

    static func isLineBreaking(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F || scalar.value == 0x85 || scalar.value == 0x2028 || scalar.value == 0x2029
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        let minutes = (total + 30) / 60
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h\(twoDigits(minutes % 60))m"
    }

    // 时间一律定宽：`HH:mm`，范围超过一天时 `MM-dd HH:mm`。

    static func time(_ date: Date, _ style: Style) -> String {
        let c = civil(date, style.timeZone)
        let clock = "\(twoDigits(c.hour)):\(twoDigits(c.minute))"
        return style.withDate ? "\(twoDigits(c.month))-\(twoDigits(c.day)) \(clock)" : clock
    }

    private static func dateTime(_ date: Date, _ style: Style) -> String {
        let c = civil(date, style.timeZone)
        return "\(c.year)-\(twoDigits(c.month))-\(twoDigits(c.day)) \(twoDigits(c.hour)):\(twoDigits(c.minute))"
    }

    private static func offsetLabel(_ timeZone: TimeZone, at date: Date) -> String {
        let offset = timeZone.secondsFromGMT(for: date)
        let minutes = abs(offset) / 60
        return "UTC\(offset < 0 ? "-" : "+")\(twoDigits(minutes / 60)):\(twoDigits(minutes % 60))"
    }

    private static func twoDigits(_ value: Int) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }

    /// 公历的年月日时分。自己算而不用 `DateFormatter`：每行都要用到，而且结果不能受区域设置影响。
    private static func civil(_ date: Date, _ timeZone: TimeZone) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int) {
        let seconds = Int(date.timeIntervalSince1970.rounded(.down)) + timeZone.secondsFromGMT(for: date)
        let days = Int((Double(seconds) / 86_400).rounded(.down))
        let secondOfDay = seconds - days * 86_400
        // 从 1970-01-01 起的天数换算成年月日（以 3 月为一年之始，闰日落在年末）。
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return (year, month, day, secondOfDay / 3600, secondOfDay % 3600 / 60)
    }
}
