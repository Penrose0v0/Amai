// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import enum AmaiCore.PrivacyLevel
import AmaiStore
import Foundation
import Observation

// MARK: - 与 App 之间的接口

/// 感知数据窗口用到的存储操作。界面以用户本人的身份读取（`AccessPrincipal.owner`），调整的等级一律记为用户设定。
///
/// 用闭包而不是直接持有 `AmaiDatabase`：App 可以在删除前后接上自己的步骤（丢掉供数流程里沿用的识别结果、
/// 联动删除派生内容），数据库没打开时可以换成 `unavailable`，测试里可以换成会失败的实现。
public struct ObservationBrowserEnvironment: Sendable {
    public var search: @Sendable (ObservationQuery) async throws -> [ObservationHit]
    public var detail: @Sendable (_ id: String) async throws -> ObservationDetail?
    public var setBlockPrivacy: @Sendable (_ blockIds: [Int64], PrivacyLevel) async throws -> Void
    public var setContextPrivacy: @Sendable (_ observationId: String, AmaiDatabase.ContextField, PrivacyLevel) async throws -> Void
    public var setObservationPrivacy: @Sendable (_ observationId: String, PrivacyLevel) async throws -> Void
    /// 删除时间段内的全部感知数据（两端都含）。不可恢复。
    public var erase: @Sendable (_ from: Date, _ to: Date) async throws -> EraseReport
    /// 删除前预览"将受影响的派生内容"（活动记录、记忆）。联动删除由另一部分实现；为 nil 时界面不显示这一栏。
    public var derivedImpact: (@Sendable (_ from: Date, _ to: Date) async throws -> ObservationEraseImpact)?
    /// 读这条感知数据保存的截图（已脱敏）。为 nil 时界面不显示截图。
    public var image: (@Sendable (_ id: String, _ maxHeight: Int) async throws -> ObservationImage?)?
    public var now: @Sendable () -> Date

    public init(
        search: @escaping @Sendable (ObservationQuery) async throws -> [ObservationHit],
        detail: @escaping @Sendable (_ id: String) async throws -> ObservationDetail?,
        setBlockPrivacy: @escaping @Sendable (_ blockIds: [Int64], PrivacyLevel) async throws -> Void,
        setContextPrivacy: @escaping @Sendable (_ observationId: String, AmaiDatabase.ContextField, PrivacyLevel) async throws -> Void,
        setObservationPrivacy: @escaping @Sendable (_ observationId: String, PrivacyLevel) async throws -> Void,
        erase: @escaping @Sendable (_ from: Date, _ to: Date) async throws -> EraseReport,
        derivedImpact: (@Sendable (_ from: Date, _ to: Date) async throws -> ObservationEraseImpact)? = nil,
        image: (@Sendable (_ id: String, _ maxHeight: Int) async throws -> ObservationImage?)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.search = search
        self.detail = detail
        self.setBlockPrivacy = setBlockPrivacy
        self.setContextPrivacy = setContextPrivacy
        self.setObservationPrivacy = setObservationPrivacy
        self.erase = erase
        self.derivedImpact = derivedImpact
        self.image = image
        self.now = now
    }

    /// 真实实现：包一层主数据库。
    public static func database(_ database: AmaiDatabase) -> ObservationBrowserEnvironment {
        ObservationBrowserEnvironment(
            search: { try await database.searchObservations($0, as: .owner) },
            detail: { try await database.observation(id: $0, as: .owner) },
            setBlockPrivacy: { ids, level in _ = try await database.setBlockPrivacy(ids: ids, level: level, basis: .user) },
            setContextPrivacy: { id, field, level in
                _ = try await database.setContextPrivacy(observationId: id, field: field, level: level, basis: .user)
            },
            setObservationPrivacy: { id, level in try await database.setObservationPrivacy(id: id, level: level, basis: .user) },
            erase: { from, to in try await database.erase(from: from, to: to).report },
            image: { id, maxHeight in try await database.observationImage(id: id, as: .owner, maxHeight: maxHeight) }
        )
    }

    /// 主数据库没有打开时使用：每个操作都报同一个错误，界面显示"不可用"而不是"没有数据"。
    public static func unavailable(_ reason: ObservationStoreUnavailable) -> ObservationBrowserEnvironment {
        ObservationBrowserEnvironment(
            search: { _ in throw reason },
            detail: { _ in throw reason },
            setBlockPrivacy: { _, _ in throw reason },
            setContextPrivacy: { _, _, _ in throw reason },
            setObservationPrivacy: { _, _ in throw reason },
            erase: { _, _ in throw reason }
        )
    }
}

/// 删除一段感知数据会波及的派生内容，由 App 注入的预览回调给出（方案 §4.7）。
public struct ObservationEraseImpact: Sendable, Equatable {
    /// 全部证据都在被删范围内、将一并删除的活动记录与记忆（标题）。
    public var removed: [String]
    /// 还有其他证据支持、会保留的条目（标题）。
    public var retained: [String]
    /// 来源全部在被删范围内、名下也没有任何记忆、将一并删除的人物档案（名称）。用户建过或改过的档案不在其中。
    public var removedPeople: [String]

    public init(removed: [String] = [], retained: [String] = [], removedPeople: [String] = []) {
        self.removed = removed
        self.retained = retained
        self.removedPeople = removedPeople
    }
}

// MARK: - 检索条件

public enum ObservationTimeRange: String, CaseIterable, Sendable, Identifiable {
    case today, yesterday, last7Days, custom

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .today: String(localized: "今天")
        case .yesterday: String(localized: "昨天")
        case .last7Days: String(localized: "最近 7 天")
        case .custom: String(localized: "自定义")
        }
    }
}

/// 一次检索实际使用的条件。时间范围在发起检索时定下来，翻页期间不变：
/// 否则新的感知数据不断写入，按偏移量翻页会重复或漏掉。
public struct ObservationSearchCriteria: Sendable, Equatable {
    public var keywords: String
    public var appFilter: String
    public var timeRange: ObservationTimeRange
    public var from: Date
    public var to: Date

    public var hasFilters: Bool { !keywords.isEmpty || !appFilter.isEmpty }
}

// MARK: - 删除流程

/// 删除感知数据的流程状态：选范围 → 看清会删什么 → 单独确认 → 删除。
public struct ObservationEraseFlow: Sendable, Equatable {
    public enum Scope: Hashable, Sendable {
        /// 选中的这一条被记录下来的那一刻。
        case moment
        /// 选中的内容从首次到末次出现的整个时间段。
        case span
        case custom
    }

    public enum Preview: Sendable, Equatable {
        case loading
        /// `isLowerBound`：数量太多没有数完，实际不少于 `count`。
        case ready(count: Int, isLowerBound: Bool, impact: ObservationEraseImpact?)
        case invalidRange
        case failed(ObservationUIError)
    }

    public internal(set) var scope: Scope
    public let moment: Date?
    public let span: ClosedRange<Date>?
    /// `span` 内这份内容出现的次数。
    public let spanCount: Int
    public internal(set) var customStart: Date
    public internal(set) var customEnd: Date
    public internal(set) var preview: Preview = .loading
    /// 用户按下了"删除"，正在等第二步确认。范围一变就作废。
    public internal(set) var awaitingConfirmation = false
    public internal(set) var isErasing = false
    public internal(set) var report: EraseReport?
    public internal(set) var error: ObservationUIError?

    /// 时间在数据库里是浮点秒。按"恰好等于这一刻"去删，可能因为舍入差一个最小单位而删不到，所以两端各放宽半毫秒。
    static let instantPadding: TimeInterval = 0.0005

    /// 将要删除的时间范围（两端都含）；自定义范围不成立时为 nil。
    public var range: ClosedRange<Date>? {
        let pad = Self.instantPadding
        switch scope {
        case .moment: return moment.map { $0.addingTimeInterval(-pad)...$0.addingTimeInterval(pad) }
        case .span: return span.map { $0.lowerBound.addingTimeInterval(-pad)...$0.upperBound.addingTimeInterval(pad) }
        case .custom: return customStart < customEnd ? customStart...customEnd : nil
        }
    }
}

// MARK: - 视图模型

/// 感知数据窗口的状态与操作：检索、分页、详情、调整隐私等级、删除。
@MainActor
@Observable
public final class ObservationBrowserModel {
    public enum Phase: Sendable, Equatable {
        case idle, loading, loaded
        case failed(ObservationUIError)
    }

    public enum DetailPhase: Sendable, Equatable {
        case none, loading
        case loaded(ObservationDetail)
        /// 这一条已经不存在（被删除或已过期）。
        case missing
        case failed(ObservationUIError)
    }

    // 检索条件，由界面直接编辑；调用 `search()` 后生效。
    public var keywords = ""
    public var timeRange = ObservationTimeRange.today
    public var customStart: Date
    public var customEnd: Date
    /// 应用名，子串匹配。
    public var appFilter = ""

    public private(set) var phase = Phase.idle
    /// 按末次出现时间从新到旧；同一内容连续出现多次合并成一条。
    public private(set) var hits: [ObservationHit] = []
    public private(set) var hasMore = false
    public private(set) var isLoadingMore = false
    /// 加载下一页失败：已有的结果保留，单独提示。
    public private(set) var loadMoreError: ObservationUIError?
    /// 当前结果对应的条件。
    public private(set) var submitted: ObservationSearchCriteria?
    /// 本次会话里在结果中见过的应用名，供应用筛选提示。不是全部应用的清单。
    public private(set) var knownApps: [String] = []

    public private(set) var selection: ObservationHit.ID?
    public private(set) var detail = DetailPhase.none
    public private(set) var isApplyingPrivacy = false
    public private(set) var privacyError: ObservationUIError?

    /// 非 nil 时正在走删除流程。
    public private(set) var erase: ObservationEraseFlow?

    private let env: ObservationBrowserEnvironment
    /// 缩略图与详情读截图用。
    var imageLoader: ScreenshotLoader? { env.image }
    private let pageSize: Int
    private let calendar: Calendar
    private var activeQuery: ObservationQuery?
    private var nextOffset = 0
    private var searchGeneration = 0
    private var previewGeneration = 0
    private var lastSearchAt: Date?
    /// 证据跳转定位到的那一条：它不在结果列表里时，重新检索也不清掉对它的选择。用户选了别的就作废。
    private var pinnedSelection: String?

    /// 删除预览里统计数量时，每页与最多的页数。超过后只给出下限。
    static let countPageSize = 200
    static let countPageLimit = 5

    public init(env: ObservationBrowserEnvironment, pageSize: Int = 30, calendar: Calendar = .current) {
        self.env = env
        self.pageSize = max(1, pageSize)
        self.calendar = calendar
        let now = env.now()
        customStart = calendar.startOfDay(for: now)
        customEnd = now
    }

    public var selectedHit: ObservationHit? {
        selection.flatMap { id in hits.first { $0.id == id } }
    }

    // MARK: 检索与分页

    /// 结果放了多久之后，回到这一页时自动刷新。
    static let staleAfter: TimeInterval = 60

    /// 界面出现时调用。第一次进来时检索；之后回到这一页，如果没有正在看的条目而结果已经放了一阵，就重新检索——
    /// "今天"的范围截止到发起检索的那一刻，新的感知数据不会自己出现在列表里。
    public func refreshIfNeeded() async {
        switch phase {
        case .idle:
            await search()
        case .loaded, .failed:
            guard selection == nil, erase == nil, let lastSearchAt, env.now().timeIntervalSince(lastSearchAt) >= Self.staleAfter else { return }
            await search()
        case .loading:
            return
        }
    }

    /// 按当前条件重新检索，从第一页开始。
    public func search() async {
        searchGeneration += 1
        let generation = searchGeneration
        lastSearchAt = env.now()
        let criteria = currentCriteria()
        var query = ObservationQuery()
        query.from = criteria.from
        query.to = criteria.to
        query.keywords = criteria.keywords.isEmpty ? nil : criteria.keywords
        query.appName = criteria.appFilter.isEmpty ? nil : criteria.appFilter
        // 多取一条，用来判断后面还有没有。
        query.limit = pageSize + 1
        phase = .loading
        loadMoreError = nil
        do {
            let page = try await env.search(query)
            guard generation == searchGeneration else { return }
            activeQuery = query
            submitted = criteria
            hits = []
            nextOffset = 0
            append(page)
            phase = .loaded
            if let selection, selection != pinnedSelection, !hits.contains(where: { $0.id == selection }) { await select(nil) }
        } catch {
            guard generation == searchGeneration else { return }
            // 出错时不保留旧结果，也不显示成空列表。
            activeQuery = nil
            submitted = criteria
            hits = []
            hasMore = false
            nextOffset = 0
            phase = .failed(ObservationUIError(error))
            await select(nil)
        }
    }

    /// 读取下一页，接在已有结果后面。
    public func loadMore() async {
        guard phase == .loaded, hasMore, !isLoadingMore, var query = activeQuery else { return }
        let generation = searchGeneration
        query.offset = nextOffset
        isLoadingMore = true
        loadMoreError = nil
        defer { isLoadingMore = false }
        do {
            let page = try await env.search(query)
            guard generation == searchGeneration else { return }
            append(page)
        } catch {
            guard generation == searchGeneration else { return }
            loadMoreError = ObservationUIError(error)
        }
    }

    private func append(_ page: [ObservationHit]) {
        let visible = page.prefix(pageSize)
        hasMore = page.count > pageSize
        nextOffset += visible.count
        let known = Set(hits.map(\.id))
        hits.append(contentsOf: visible.filter { !known.contains($0.id) })
        let apps = Set(knownApps).union(visible.compactMap(\.appName).filter { !$0.isEmpty })
        knownApps = apps.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func currentCriteria() -> ObservationSearchCriteria {
        let now = env.now()
        let today = calendar.startOfDay(for: now)
        let from: Date, to: Date
        switch timeRange {
        case .today:
            (from, to) = (today, now)
        case .yesterday:
            // 检索的时间范围两端都含：结束在今天零点之前。
            (from, to) = (calendar.date(byAdding: .day, value: -1, to: today) ?? today.addingTimeInterval(-86_400), today.addingTimeInterval(-0.001))
        case .last7Days:
            // 含今天在内的七个自然日。
            (from, to) = (calendar.date(byAdding: .day, value: -6, to: today) ?? today.addingTimeInterval(-6 * 86_400), now)
        case .custom:
            // 填反了就调换过来，用户的意思是明确的。
            (from, to) = (min(customStart, customEnd), max(customStart, customEnd))
        }
        return ObservationSearchCriteria(
            keywords: keywords.trimmingCharacters(in: .whitespacesAndNewlines),
            appFilter: appFilter.trimmingCharacters(in: .whitespacesAndNewlines),
            timeRange: timeRange, from: from, to: to
        )
    }

    // MARK: 从别的页面跳转过来

    /// 显示某一天的屏幕记录（活动页的"查看屏幕记录"）。今天、昨天用对应的范围，其余用那一天的自定义范围。
    public func show(day: Date) async {
        let start = calendar.startOfDay(for: day)
        let today = calendar.startOfDay(for: env.now())
        keywords = ""
        appFilter = ""
        if start == today {
            timeRange = .today
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), start == yesterday {
            timeRange = .yesterday
        } else {
            timeRange = .custom
            customStart = start
            customEnd = (calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)).addingTimeInterval(-1)
        }
        await search()
    }

    /// 定位到一条屏幕记录（证据跳转）：把范围收到它被记录的那一刻前后一分钟，检索后选中它。
    /// `search()` 会清掉不在结果里的选择，所以先检索再选中；它已经不存在时详情显示"已不存在"。
    public func show(observationId: String, at wallTime: Date) async {
        keywords = ""
        appFilter = ""
        timeRange = .custom
        customStart = wallTime.addingTimeInterval(-60)
        customEnd = wallTime.addingTimeInterval(60)
        await search()
        // 同样的内容连续出现时结果里只有那一组最新的一条：要定位的这一条可能不在列表里，但仍然要能看它的详情。
        pinnedSelection = observationId
        await select(observationId)
    }

    /// 显示一段时间里的屏幕记录（活动详情里的"在屏幕记录中查看这段时间"）。
    public func show(from start: Date, to end: Date) async {
        keywords = ""
        appFilter = ""
        timeRange = .custom
        customStart = min(start, end)
        customEnd = max(start, end)
        await search()
    }

    // MARK: 详情

    public func select(_ id: ObservationHit.ID?) async {
        if id != pinnedSelection { pinnedSelection = nil }
        guard id != selection else { return }
        selection = id
        privacyError = nil
        guard let id else {
            detail = .none
            return
        }
        detail = .loading
        await reloadDetail(id)
    }

    private func reloadDetail(_ id: String) async {
        do {
            let loaded = try await env.detail(id)
            guard selection == id else { return }
            detail = loaded.map(DetailPhase.loaded) ?? .missing
        } catch {
            guard selection == id else { return }
            detail = .failed(ObservationUIError(error))
        }
    }

    // MARK: 隐私等级

    /// 调整一个内容块的等级。内容块按"应用 + 窗口标题 + 位置"去重，所以这会作用于同一上下文里这段文字的所有出现。
    public func setBlockLevel(_ blockId: Int64, to level: PrivacyLevel) async {
        guard case .loaded(let current) = detail, current.blocks.contains(where: { $0.id == blockId }) else { return }
        await applyPrivacy(to: current.id) { env, _ in try await env.setBlockPrivacy([blockId], level) }
    }

    /// 分别调整"用了这个应用"与"窗口标题"的等级。两者都标在这一组窗口元数据（应用 + 窗口标题）上。
    public func setMetadataLevel(_ field: AmaiDatabase.ContextField, to level: PrivacyLevel) async {
        guard case .loaded(let current) = detail else { return }
        if field == .title, current.windowTitle == nil { return }
        await applyPrivacy(to: current.id) { env, id in try await env.setContextPrivacy(id, field, level) }
    }

    /// 整条调整：全部内容块、应用与窗口标题设为同一个等级。
    public func setObservationLevel(_ level: PrivacyLevel) async {
        guard case .loaded(let current) = detail else { return }
        await applyPrivacy(to: current.id) { env, id in try await env.setObservationPrivacy(id, level) }
    }

    private func applyPrivacy(
        to id: String, _ change: @Sendable (ObservationBrowserEnvironment, String) async throws -> Void
    ) async {
        guard !isApplyingPrivacy else { return }
        isApplyingPrivacy = true
        privacyError = nil
        defer { isApplyingPrivacy = false }
        do {
            try await change(env, id)
        } catch {
            privacyError = ObservationUIError(error)
        }
        // 不在界面上自己改数：成功与否都以数据库里的等级与由来为准。
        await reloadDetail(id)
    }

    // MARK: 删除

    /// 开始删除流程。有选中的条目时默认只删它被记录的那一刻；没有时从自定义范围（最近一小时）开始。
    public func beginErase() async {
        guard erase == nil else { return }
        let now = env.now()
        if case .loaded(let current) = detail {
            let hit = selectedHit
            let span = hit.flatMap { $0.count > 1 && $0.firstSeen < $0.lastSeen ? $0.firstSeen...$0.lastSeen : nil }
            // 自定义范围的初值取这一刻所在的那一分钟：范围由用户自己放大，不替他多选。
            let minute = calendar.dateInterval(of: .minute, for: current.wallTime)?.start ?? current.wallTime
            erase = ObservationEraseFlow(
                scope: .moment, moment: current.wallTime, span: span, spanCount: hit?.count ?? 1,
                customStart: minute, customEnd: minute.addingTimeInterval(60)
            )
        } else {
            erase = ObservationEraseFlow(
                scope: .custom, moment: nil, span: nil, spanCount: 0,
                customStart: now.addingTimeInterval(-3600), customEnd: now
            )
        }
        await refreshErasePreview()
    }

    /// 从别的页面（活动页的"删除时间段"）开始删除流程：直接从给定的自定义范围开始，不看这一页当前选中了什么。
    public func beginErase(from start: Date, to end: Date) async {
        guard erase == nil else { return }
        erase = ObservationEraseFlow(scope: .custom, moment: nil, span: nil, spanCount: 0, customStart: start, customEnd: end)
        await refreshErasePreview()
    }

    public func setEraseScope(_ scope: ObservationEraseFlow.Scope) async {
        guard var flow = erase, !flow.isErasing, flow.report == nil, flow.scope != scope else { return }
        if scope == .moment, flow.moment == nil { return }
        if scope == .span, flow.span == nil { return }
        flow.scope = scope
        flow.awaitingConfirmation = false
        erase = flow
        await refreshErasePreview()
    }

    public func setEraseCustomRange(start: Date, end: Date) async {
        guard var flow = erase, !flow.isErasing, flow.report == nil else { return }
        flow.customStart = start
        flow.customEnd = end
        flow.awaitingConfirmation = false
        erase = flow
        if flow.scope == .custom { await refreshErasePreview() }
    }

    /// 第一步：用户按下"删除"。只有在预览已经算出来（用户看得到会删什么）时才进入确认。
    public func requestEraseConfirmation() {
        guard var flow = erase, !flow.isErasing, flow.report == nil, flow.range != nil, case .ready = flow.preview else { return }
        flow.awaitingConfirmation = true
        erase = flow
    }

    public func cancelEraseConfirmation() {
        erase?.awaitingConfirmation = false
    }

    /// 第二步：确认后才真正删除。没有经过 `requestEraseConfirmation()` 时什么都不做。
    public func confirmErase() async {
        guard var flow = erase, flow.awaitingConfirmation, !flow.isErasing, let range = flow.range else { return }
        flow.awaitingConfirmation = false
        flow.isErasing = true
        flow.error = nil
        erase = flow
        do {
            let report = try await env.erase(range.lowerBound, range.upperBound)
            erase?.report = report
        } catch {
            erase?.error = ObservationUIError(error)
        }
        erase?.isErasing = false
        if erase?.report != nil { await search() }
    }

    /// 关闭删除流程。删除进行中不能关。
    public func endErase() {
        guard erase?.isErasing != true else { return }
        previewGeneration += 1
        erase = nil
    }

    private func refreshErasePreview() async {
        previewGeneration += 1
        let generation = previewGeneration
        guard let flow = erase else { return }
        guard let range = flow.range else {
            erase?.preview = .invalidRange
            return
        }
        erase?.preview = .loading
        let preview: ObservationEraseFlow.Preview
        do {
            let (count, isLowerBound) = try await countObservations(in: range)
            let impact = try await env.derivedImpact?(range.lowerBound, range.upperBound)
            preview = .ready(count: count, isLowerBound: isLowerBound, impact: impact)
        } catch {
            preview = .failed(ObservationUIError(error))
        }
        guard generation == previewGeneration, erase != nil else { return }
        erase?.preview = preview
    }

    /// 时间段内的感知数据条数。存储层目前没有计数接口，这里用检索结果里每组的次数相加；
    /// 组数很多时不数完，只给出下限。
    private func countObservations(in range: ClosedRange<Date>) async throws -> (count: Int, isLowerBound: Bool) {
        var query = ObservationQuery()
        query.from = range.lowerBound
        query.to = range.upperBound
        query.limit = Self.countPageSize
        var total = 0
        for page in 0..<Self.countPageLimit {
            query.offset = page * Self.countPageSize
            let hits = try await env.search(query)
            total += hits.reduce(0) { $0 + $1.count }
            if hits.count < Self.countPageSize { return (total, false) }
        }
        return (total, true)
    }
}
