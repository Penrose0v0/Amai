import AmaiCore
import AmaiStore
import Foundation

/// 无模型的兜底时间线（方案 §8 P6）：没有可用的记忆生成引擎时，按感知概览（E7 的算法 D，不调用任何模型）
/// 把一段时间写成占位的活动记录，让时间线不至于空白。
///
/// - 活动段 → 一条活动：标题是这一段最主要的窗口（应用 — 标题），摘要列出主要窗口与时长。来源 `fallback:overview`。
/// - 空闲段 → "离开或空闲"（`rule:idle`）；被跳过的段（`rule:privacy`）按原因写"已暂停记录""输入密码时未记录"等，不含任何内容。
/// - 没有数据的空档不写。
/// - 空闲与跳过的段让给正式活动：与正式活动重叠的部分切掉，只写剩下的（不到一分钟的不写）。
/// - 紧接在上一段同类占位之后的，与它合并成一条：增量运行每 20 分钟一段，暂停几个小时不应在时间线上留下一串碎块。
///
/// 占位活动只是"有总比没有好"：
/// - 记忆生成 Agent 写活动时不把它们算作重叠（`checkActivityOverlap`），也不能把它们当作证据引用；
/// - 一次完成的 Agent 运行之后，运行范围内的占位活动被清掉（`MemoryGenerationTask`）；
/// - 用户改过的占位活动属于用户，不再被当作占位。
///
/// 读取用 Amai 自己的本机主体：L4 的窗口标题与内容不进标题与摘要。等级从关键证据（这一段的感知数据）继承。
public struct FallbackTimeline: Sendable {
    public static let overviewOrigin = "fallback:overview"
    public static let idleOrigin = "rule:idle"
    public static let privacyOrigin = "rule:privacy"
    static let placeholderOrigins: Set<String> = [overviewOrigin, idleOrigin, privacyOrigin]

    /// 占位活动：由兜底时间线写下、用户没有改过的。
    public static func isPlaceholder(_ activity: ActivityRecord) -> Bool {
        placeholderOrigins.contains(activity.origin) && activity.userEditedAt == nil
    }

    public struct Report: Sendable, Equatable {
        public var created = 0
        public var unchanged = 0
        /// 输入变了（例如晚到的数据让分段变化）之后不再对应任何一段、被删掉的旧占位。
        public var removed = 0
        /// 与已有的正式活动（Agent 或用户写的）大段重叠、所以没写的段。
        public var covered = 0
        public var tombstoned = 0

        public init() {}
    }

    let database: AmaiDatabase
    let language: MemoryLanguage
    let timeZone: TimeZone
    let principal: AccessPrincipal

    public init(database: AmaiDatabase, language: MemoryLanguage, timeZone: TimeZone = .current) {
        self.database = database
        self.language = language
        self.timeZone = timeZone
        principal = .onDevice("fallback-timeline")
    }

    /// 只写空闲与隐私暂停的段。记忆生成 Agent 每次正常完成后调用：Agent 只描述用户在做的事，
    /// 离开、空闲与被隐私设置跳过的时段由规则写下，时间线上不留空白（不调用模型、不含任何内容）。
    public static let ruleOrigins: Set<String> = [idleOrigin, privacyOrigin]

    /// 两条空闲或跳过的占位之间隔多久以内算接着的（运行窗口的边界、暂停期间占位采集的间隔）。
    static let continuationTolerance: TimeInterval = 5 * 60
    /// 切掉与正式活动重叠的部分之后，剩下多短就不写了。
    static let minimumRuleDuration: TimeInterval = 60

    /// 为 [from, to] 写占位活动。可以重复调用：已有的相同占位保留，不再对应任何一段的旧占位删除。
    /// - Parameter origins: 只处理这些来源的占位（nil：全部）。
    public func fill(from requestedFrom: Date, to: Date, origins: Set<String>? = nil) async throws -> Report {
        var report = Report()
        // 紧接在 from 之前、同一天的空闲或跳过占位：把范围往前扩到它的开头。重新分段时两段并成一条，旧的那条作为不再对应的占位删掉。
        let from = try await continuationStart(requestedFrom, origins: origins)
        let overview = try await database.perceptionOverview(from: from, to: to, budget: .characters(200_000), as: principal)
        var query = ActivityQuery()
        query.from = from
        query.to = to
        query.limit = 2000
        let existing = try await database.searchActivities(query, as: .owner)
        let formal = existing.filter { !Self.isPlaceholder($0) }
        var placeholders = existing.filter { activity in Self.isPlaceholder(activity) && (origins?.contains(activity.origin) ?? true) }

        for segment in overview.segments {
            guard let origin = Self.origin(of: segment), origins?.contains(origin) ?? true else { continue }
            let pieces: [(start: Date, end: Date)]
            if Self.ruleOrigins.contains(origin) {
                // 空闲与跳过让给正式活动：只写没被覆盖的部分。
                pieces = Self.uncovered(segment.start, segment.end, by: formal.map { ($0.start, $0.end) })
                    .filter { $0.end.timeIntervalSince($0.start) >= Self.minimumRuleDuration }
            } else if formal.contains(where: { Self.overlapFraction(segment.start, segment.end, $0.start, $0.end) >= 0.5 }) {
                pieces = []
            } else {
                pieces = [(segment.start, segment.end)]
            }
            if pieces.isEmpty {
                report.covered += 1
                continue
            }
            let (title, summary) = describe(segment)
            for piece in pieces {
                // 标题也要相同：说法改了（例如暂停不再叫"隐私设置暂停了记录"）的旧占位按不再对应处理，换成新的。
                if let index = placeholders.firstIndex(where: {
                    $0.origin == origin && $0.start == piece.start && $0.end == piece.end && $0.title == title
                }) {
                    placeholders.remove(at: index)
                    report.unchanged += 1
                    continue
                }
                let outcome = try await database.upsertActivity(
                    ActivityWrite(
                        day: MemoryWriter.day(of: piece.start, in: timeZone), start: piece.start, end: piece.end,
                        title: title, summary: summary, category: segment.kind == .activity ? ActivityCategory.other.rawValue : ActivityCategory.idle.rawValue,
                        apps: segment.contexts.compactMap(\.bundleId), confidence: nil, status: .closed,
                        privacy: .inherited(floor: .none)
                    ),
                    links: segment.kind == .activity ? segment.observationIds.map { LinkWrite(.observation($0)) } : [],
                    by: .system(origin)
                )
                if outcome == .tombstoned { report.tombstoned += 1 } else { report.created += 1 }
            }
        }
        // 剩下的旧占位不再对应任何一段（分段随晚到的数据变了）：只删完全落在这次范围内的。
        for stale in placeholders where stale.start >= from && stale.end <= to {
            if try await database.deleteActivity(id: stale.id, by: .system(stale.origin)) { report.removed += 1 }
        }
        return report
    }

    /// 紧接在 `from` 之前结束的空闲或跳过占位（同一天、在容差内）的开头；没有就是 `from`。
    func continuationStart(_ from: Date, origins: Set<String>?) async throws -> Date {
        let handled = Self.ruleOrigins.intersection(origins ?? Self.ruleOrigins)
        guard !handled.isEmpty else { return from }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayStart = calendar.startOfDay(for: from)
        var query = ActivityQuery()
        query.from = max(dayStart, from.addingTimeInterval(-Self.continuationTolerance))
        query.to = from
        query.limit = 50
        let previous = try await database.searchActivities(query, as: .owner).filter { activity in
            Self.isPlaceholder(activity) && handled.contains(activity.origin)
                && activity.start >= dayStart && activity.start < from
                && activity.end <= from && from.timeIntervalSince(activity.end) <= Self.continuationTolerance
        }
        return previous.map(\.start).min() ?? from
    }

    /// [start, end] 去掉 `covers` 覆盖的部分之后剩下的区间，按时间先后。
    static func uncovered(_ start: Date, _ end: Date, by covers: [(Date, Date)]) -> [(start: Date, end: Date)] {
        var pieces: [(start: Date, end: Date)] = [(start, end)]
        for (coverStart, coverEnd) in covers where coverEnd > start && coverStart < end {
            pieces = pieces.flatMap { piece -> [(start: Date, end: Date)] in
                guard coverEnd > piece.start, coverStart < piece.end else { return [piece] }
                var rest: [(start: Date, end: Date)] = []
                if coverStart > piece.start { rest.append((piece.start, coverStart)) }
                if coverEnd < piece.end { rest.append((coverEnd, piece.end)) }
                return rest
            }
        }
        return pieces
    }

    static func origin(of segment: PerceptionOverview.Segment) -> String? {
        switch segment.kind {
        case .activity: overviewOrigin
        case .idle: idleOrigin
        case .skipped: privacyOrigin
        case .gap: nil
        }
    }

    static func overlapFraction(_ start: Date, _ end: Date, _ otherStart: Date, _ otherEnd: Date) -> Double {
        let overlap = min(end, otherEnd).timeIntervalSince(max(start, otherStart))
        let length = max(1, end.timeIntervalSince(start))
        return max(0, overlap) / length
    }

    func describe(_ segment: PerceptionOverview.Segment) -> (title: String, summary: String) {
        switch segment.kind {
        case .idle:
            return (language.pick("离开或空闲", "Away or idle", "離席・アイドル"), "")
        case .skipped:
            // 原因取这一段里时间最长的那个（`SkipReason` 的原始值）。用户自己暂停的不能说成"隐私设置"。
            let title = switch segment.skipReasons.first {
            case "userPaused": language.pick("已暂停记录", "Recording paused", "記録を一時停止")
            case "secureInput": language.pick("输入密码时未记录", "Not recorded during password entry", "パスワード入力中は記録なし")
            case "excludedApp": language.pick("使用排除的应用，未记录", "Excluded app, not recorded", "除外アプリのため記録なし")
            default: language.pick("隐私设置跳过了记录", "Skipped by privacy settings", "プライバシー設定により記録をスキップ")
            }
            return (title, "")
        default:
            break
        }
        let unknown = language.pick("未知应用", "Unknown app", "不明なアプリ")
        func name(_ share: PerceptionOverview.ContextShare) -> String {
            let app = share.appName ?? unknown
            guard let title = share.windowTitle, !title.isEmpty else { return app }
            return "\(app) — \(title)"
        }
        let title = segment.contexts.first.map(name) ?? unknown
        let windows = segment.contexts.prefix(4).map { share in
            "\(name(share))（\(Self.minutes(share.seconds, language))）"
        }.joined(separator: language.pick("、", ", ", "、"))
        let summary = language.pick(
            "根据屏幕记录自动整理，未经模型理解。主要窗口：\(windows)。",
            "Assembled from screen records without a model. Main windows: \(windows).",
            "画面の記録から自動で整理（モデル未使用）。主なウィンドウ：\(windows)。"
        )
        return (String(title.prefix(80)), String(summary.prefix(600)))
    }

    static func minutes(_ seconds: TimeInterval, _ language: MemoryLanguage) -> String {
        let value = max(1, Int((seconds / 60).rounded()))
        return language.pick("\(value) 分钟", "\(value) min", "\(value) 分")
    }
}
