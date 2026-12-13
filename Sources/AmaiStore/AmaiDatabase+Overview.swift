import AmaiCore
import Foundation
import GRDB

/// 一次概览计算的开销，供日志与实验使用。只有数量与耗时。
struct OverviewDiagnostics: Sendable, Equatable {
    var queries = 0
    var captures = 0
    var visibleCaptures = 0
    var contents = 0
    var blocks = 0
    var blockReferences = 0
    var loadSeconds = 0.0
    var buildSeconds = 0.0
}

extension AmaiDatabase {
    /// 感知概览：`[from, to)` 这段时间里屏幕上发生了什么，长度不超过 `budget`。不调用任何模型，结果确定。
    ///
    /// 访问控制与检索一致（ADR-0015），并且在**读取时**完成：算法只拿到这个主体看得到的东西——
    /// 看不到的内容块不取出来，看不到的应用与标题在分组之前就置空。所以摘录、标题、统计里不会有它看不到的内容，
    /// 切分的位置也不会因为它看不到的变化（例如被隐藏的标题换了）而不同。
    ///
    /// 没有任何可见内容的采集，对这个主体当作不存在：它占的时间落在"无可见数据"的空档里，与真正没有采集的时间不可区分。
    /// 这与 `observation(id:as:)` 对"不存在"和"不可见"不加区分是同一个取舍："这段时间有活动但你看不到"本身就是信息——
    /// 分类越准，它越接近"此刻在做敏感的事"。被隐私策略跳过的采集没有等级，按未分类处理：
    /// 用户本人与本机主体看得到（只有原因），外部主体看不到。
    ///
    /// 每次采集由一个面代表：有焦点的窗口，其次是有焦点的显示器；切分、窗口列表与摘录都按它算。
    /// 窗口级采集里其他可见窗口（没有焦点、有可见文字）新出现的文字另外按窗口列在段下（`Segment.backgroundWindows`）。
    /// 外部主体没有授权时抛 `StoreError.accessDenied`。
    public func perceptionOverview(
        from: Date, to: Date, budget: OverviewBudget, as principal: AccessPrincipal
    ) async throws -> PerceptionOverview {
        try await perceptionOverview(from: from, to: to, budget: budget, as: principal, parameters: OverviewParameters()).overview
    }

    func perceptionOverview(
        from: Date, to: Date, budget: OverviewBudget, as principal: AccessPrincipal, parameters: OverviewParameters
    ) async throws -> (overview: PerceptionOverview, diagnostics: OverviewDiagnostics) {
        // 整个计算在一次读取里：时间线与最后取回的摘录文字来自同一个快照。
        let result = try await writer.read { db in
            var diagnostics = OverviewDiagnostics()
            let started = DispatchTime.now().uptimeNanoseconds
            let visibility = try Self.visibility(for: principal, scope: .observation, in: db)
            diagnostics.queries += principal == .owner ? 0 : 1
            let timeline = try Self.overviewTimeline(
                from: from, to: to, visibility: visibility, budget: budget, parameters: parameters, diagnostics: &diagnostics, in: db
            )
            let loaded = DispatchTime.now().uptimeNanoseconds
            let condition = visibility.condition("privacy_level")
            let labels = ObservationLabelCache(db)
            let overview = try OverviewBuilder.build(
                timeline, from: from, to: to, budget: budget, isFiltered: visibility != .everything, parameters: parameters,
                observationLabel: labels.label
            ) { blockIds in
                guard !blockIds.isEmpty else { return [:] }
                diagnostics.queries += 1
                var texts: [Int64: String] = [:]
                let rows = try Row.fetchCursor(
                    db,
                    // 这些块在读取时已经按权限筛过；这里再带一次条件，不依赖前面的步骤没有出错。
                    sql: "SELECT id, text FROM block WHERE id IN (SELECT value FROM json_each(?)) AND \(condition.sql)",
                    arguments: [Self.jsonArray(blockIds)] + condition.arguments
                )
                while let row = try rows.next() {
                    texts[row[0]] = row[1]
                }
                return texts
            }
            let finished = DispatchTime.now().uptimeNanoseconds
            diagnostics.loadSeconds = Double(loaded - started) / 1e9
            diagnostics.buildSeconds = Double(finished - loaded) / 1e9
            return (overview, diagnostics)
        }
        let d = result.1
        log.info("""
            overview: captures=\(d.captures) visible=\(d.visibleCaptures) contents=\(d.contents) blocks=\(d.blocks) \
            segments=\(result.0.segments.count) excerpts=\(result.0.statistics.excerptCount) queries=\(d.queries) \
            loadMs=\(Int(d.loadSeconds * 1000)) buildMs=\(Int(d.buildSeconds * 1000))
            """)
        return result
    }

    /// 读出时间范围内的采集，并投影成访问主体看得到的样子。四条查询，行数分别与采集数、窗口数、内容块数、
    /// 内容到块的引用数成正比；内容块的文字只在计算指纹与长度时经过内存，不保留。
    private static func overviewTimeline(
        from: Date, to: Date, visibility: Visibility, budget: OverviewBudget, parameters: OverviewParameters,
        diagnostics: inout OverviewDiagnostics, in db: Database
    ) throws -> OverviewTimeline {
        var timeline = OverviewTimeline()
        let range: StatementArguments = [from.timeIntervalSince1970, to.timeIntervalSince1970]
        guard from < to else { return timeline }

        // 1. 采集与它的主感知数据：有焦点的优先，窗口先于显示器，只有应用信息的排最后。
        struct RawStep {
            var time: Double
            var idleSeconds: Double?
            var skipReason: String?
            var observationId: String?
            var contextId: Int64?
            var contentId: Int64?
        }
        var raw: [RawStep] = []
        // 同一次采集里没有焦点、有文字的窗口面：(raw 的下标, 感知数据, 上下文, 内容)。
        var rawBackground: [(step: Int, observationId: String, contextId: Int64, contentId: Int64)] = []
        do {
            diagnostics.queries += 1
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT c.id, c.wall_time, c.idle_seconds, c.skip_reason, o.id, o.context_id, o.text_content_id,
                           o.scope, o.is_focused
                    FROM capture c LEFT JOIN observation o ON o.capture_id = c.id
                    WHERE c.wall_time >= ? AND c.wall_time < ?
                    ORDER BY c.wall_time, c.id, o.is_focused DESC,
                             CASE o.scope WHEN 'window' THEN 0 WHEN 'display' THEN 1 ELSE 2 END, o.id
                    """,
                arguments: range
            )
            var previous: String?
            while let row = try rows.next() {
                let captureId: String = row[0]
                if captureId == previous {
                    let scope: String? = row[7]
                    let focused: Bool? = row[8]
                    if parameters.backgroundShare > 0, scope == "window", focused == false,
                       let id: String = row[4], let context: Int64 = row[5], let content: Int64 = row[6] {
                        rawBackground.append((raw.count - 1, id, context, content))
                    }
                    continue
                }
                previous = captureId
                raw.append(RawStep(
                    time: row[1], idleSeconds: row[2], skipReason: row[3], observationId: row[4], contextId: row[5], contentId: row[6]
                ))
            }
        }
        diagnostics.captures = raw.count

        // 2. 窗口元数据。看不到的字段在这里置空，之后的分组与切分只认可见的部分。
        struct ContextInfo {
            var index: Int32
            var appVisible: Bool
            var titleVisible: Bool
        }
        var contextInfo: [Int64: ContextInfo] = [:]
        let contextIds = Set(raw.compactMap(\.contextId)).union(rawBackground.map(\.contextId))
        if !contextIds.isEmpty {
            diagnostics.queries += 1
            var indexes: [OverviewTimeline.Context: Int32] = [:]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT id, app_name, bundle_id, window_title, app_level, title_level FROM context
                    WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id
                    """,
                arguments: [jsonArray(contextIds.sorted())]
            )
            while let row = try rows.next() {
                let appVisible = visibility.allows(row[4])
                let title: String? = row[3]
                let titleVisible = title != nil && visibility.allows(row[5])
                let visible = OverviewTimeline.Context(
                    appName: appVisible ? row[1] : nil, bundleId: appVisible ? row[2] : nil, windowTitle: titleVisible ? title : nil
                )
                let index = indexes[visible] ?? {
                    timeline.contexts.append(visible)
                    indexes[visible] = Int32(timeline.contexts.count - 1)
                    return Int32(timeline.contexts.count - 1)
                }()
                contextInfo[row[0]] = ContextInfo(index: index, appVisible: appVisible, titleVisible: titleVisible)
            }
        }

        // 3. 可见的内容块：指纹、长度、写成摘录的开销。看不到的块不取出来。
        let contentIds = Set(raw.compactMap(\.contentId)).union(rawBackground.map(\.contentId)).sorted()
        var blockIndex: [Int64: Int32] = [:]
        var contentIndex: [Int64: Int32] = [:]
        if !contentIds.isEmpty {
            let contentList = jsonArray(contentIds)
            let condition = visibility.condition("b.privacy_level")
            diagnostics.queries += 2
            let blocks = try Row.fetchCursor(
                db,
                sql: """
                    SELECT b.id, b.text FROM block b
                    WHERE b.id IN (SELECT cb.block_id FROM content_block cb
                                   WHERE cb.content_id IN (SELECT value FROM json_each(?)))
                      AND \(condition.sql)
                    ORDER BY b.id
                    """,
                arguments: [contentList] + condition.arguments
            )
            // 同一行文字（滚动、换了位置）是不同的块、相同的指纹：线索只按指纹算一次。
            var cues: [UInt64: Int8] = [:]
            while let row = try blocks.next() {
                let text: String = row[1]
                let measure = OverviewText.measure(text, limit: parameters.maxLineScalars, budget: budget)
                let key = fingerprint(text)
                var cue: Int8 = 0
                if parameters.cueBonus > 0 {
                    cue = cues[key] ?? Int8(OverviewCues.count(in: text))
                    cues[key] = cue
                }
                blockIndex[row[0]] = Int32(timeline.blocks.count)
                timeline.blocks.append(OverviewTimeline.Block(
                    id: row[0], key: key, scalars: Int32(clamping: measure.scalars), units: Int32(clamping: measure.units), cues: cue
                ))
            }

            // 4. 每份内容由哪些块组成。只留可见的块；同一行文字在一份内容里出现多次时留第一次。
            let references = try Row.fetchCursor(
                db,
                sql: """
                    SELECT content_id, block_id FROM content_block
                    WHERE content_id IN (SELECT value FROM json_each(?)) ORDER BY content_id, ordinal
                    """,
                arguments: [contentList]
            )
            var currentId: Int64 = -1
            var current: [Int32] = []
            var keys = Set<UInt64>()
            func close() {
                guard currentId >= 0, !current.isEmpty else { return }
                contentIndex[currentId] = Int32(timeline.contents.count)
                timeline.contents.append(current)
            }
            while let row = try references.next() {
                let contentId: Int64 = row[0]
                if contentId != currentId {
                    close()
                    currentId = contentId
                    current = []
                    keys.removeAll(keepingCapacity: true)
                }
                diagnostics.blockReferences += 1
                if let index = blockIndex[row[1]], keys.insert(timeline.blocks[Int(index)].key).inserted {
                    current.append(index)
                }
            }
            close()
        }
        diagnostics.blocks = timeline.blocks.count
        diagnostics.contents = timeline.contents.count

        // 5. 逐次采集判断可见性。规则与 `observation(id:as:)` 相同：有可见的内容块、或应用可见、或标题可见。
        //    没有等级的记录（被跳过的采集、没有任何面的采集）按未分类处理。
        var reasonIndex: [String: Int32] = [:]
        timeline.steps.reserveCapacity(raw.count)
        func visibleStep(_ item: RawStep) -> OverviewTimeline.Step? {
            var step = OverviewTimeline.Step(time: item.time)
            if let reason = item.skipReason {
                guard visibility.allows(nil) else { return nil }
                step.skipReason = reasonIndex[reason] ?? {
                    timeline.skipReasons.append(reason)
                    reasonIndex[reason] = Int32(timeline.skipReasons.count - 1)
                    return Int32(timeline.skipReasons.count - 1)
                }()
            } else if let observationId = item.observationId, let context = item.contextId.flatMap({ contextInfo[$0] }) {
                let content = item.contentId.flatMap { contentIndex[$0] }
                guard content != nil || context.appVisible || context.titleVisible else { return nil }
                step.observationId = observationId
                step.context = context.index
                step.content = content ?? -1
                step.isIdle = (item.idleSeconds ?? 0) >= parameters.idleSeconds
            } else {
                guard visibility.allows(nil) else { return nil }
                step.isIdle = (item.idleSeconds ?? 0) >= parameters.idleSeconds
            }
            return step
        }
        var nextBackground = 0
        for (rawIndex, item) in raw.enumerated() {
            let step = visibleStep(item)
            if let step { timeline.steps.append(step) }
            // 后台窗口跟着它所在的采集：采集对这个主体不存在时它们也不存在；没有可见文字的后台窗口不列。
            while nextBackground < rawBackground.count, rawBackground[nextBackground].step == rawIndex {
                let side = rawBackground[nextBackground]
                nextBackground += 1
                guard step != nil, let context = contextInfo[side.contextId], let content = contentIndex[side.contentId] else { continue }
                timeline.background.append(OverviewTimeline.Background(
                    step: Int32(timeline.steps.count - 1), context: context.index, content: content, observationId: side.observationId
                ))
            }
        }
        diagnostics.visibleCaptures = timeline.steps.count
        let shown = timeline.steps.compactMap(\.observationId) + timeline.background.map(\.observationId)
        let annotations = try overviewAnnotations(
            observations: shown, visibility: visibility, budget: budget, parameters: parameters, in: db
        )
        timeline.drafts = annotations.drafts
        timeline.labels = annotations.labels
        return timeline
    }

    /// 概览里的行需要的两种标注，都来自辅助功能内容，一起算（每一对内容只读一次）：
    ///
    /// - `drafts`：哪些行落在输入框里（尚未发送的草稿）：感知数据标识 → 内容块标识。
    ///   判定规则与 `get_observation` 的标记相同（`DraftGeometry`）。
    /// - `labels`：识别出的一行所在的界面元素的辅助功能文字（`ElementLabels`）：感知数据标识 → 识别行的块标识 → 标签。
    ///   摘录用标签代替这一行（聊天消息因此带上发言人）。
    ///
    /// 只看访问主体能看到的块：输入框的范围、标签都只取可见的辅助功能块，与 `get_observation` 给同一个主体看到的一致。
    /// 只有读到辅助功能内容的感知数据可能有标注，其余不查。
    static func overviewAnnotations(
        observations: [String], visibility: Visibility, budget: OverviewBudget, parameters: OverviewParameters, in db: Database
    ) throws -> (drafts: [String: Set<Int64>], labels: [String: [Int64: OverviewTimeline.Label]]) {
        guard !observations.isEmpty else { return ([:], [:]) }
        var drafts: [String: Set<Int64>] = [:]
        var labels: [String: [Int64: OverviewTimeline.Label]] = [:]
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT id, text_content_id, ax_content_id FROM observation
                WHERE ax_content_id IS NOT NULL AND id IN (SELECT value FROM json_each(?))
                """,
            arguments: [String(decoding: try JSONEncoder().encode(Array(Set(observations))), as: UTF8.self)]
        )
        // 画面不变时每次感知都是同一对内容（真实数据：两小时 3604 条感知数据只有 1085 份不同的辅助功能内容），
        // 同一对内容的结果相同：按这一对缓存，每份内容只读一次。
        struct Pair: Hashable { let ax: Int64, text: Int64? }
        struct Computed { var drafts: Set<Int64> = [], labels: [Int64: OverviewTimeline.Label] = [:] }
        var computed: [Pair: Computed] = [:]
        for row in rows {
            let pair = Pair(ax: row["ax_content_id"], text: row["text_content_id"])
            if computed[pair] == nil {
                var entry = Computed()
                let ax = try Self.blocks(of: pair.ax, in: db).filter { visibility.allows($0.privacyLevel?.rawValue) }
                let wantsLabels = parameters.labelExtraScalars > 0 && pair.text != nil && !ax.isEmpty
                let hasInput = ax.contains(where: \.isEditable)
                if hasInput || wantsLabels {
                    let text = try pair.text.map { try Self.blocks(of: $0, in: db) }?
                        .filter { visibility.allows($0.privacyLevel?.rawValue) } ?? []
                    if hasInput {
                        let boxes = DraftGeometry.inputBoxes(in: ax)
                        entry.drafts = Set((ax + text).filter { DraftGeometry.isDraft($0, inputBoxes: boxes) }.map(\.id))
                    }
                    if wantsLabels {
                        let found = ElementLabels.labels(
                            for: text, among: ax,
                            maxExtraScalars: parameters.labelExtraScalars, maxHeightMultiple: parameters.labelHeightMultiple
                        )
                        for (line, element) in found {
                            let measure = OverviewText.measure(element.text, limit: parameters.maxLineScalars, budget: budget)
                            entry.labels[line] = OverviewTimeline.Label(id: element.id, units: Int32(clamping: measure.units))
                        }
                    }
                }
                computed[pair] = entry
            }
            guard let entry = computed[pair] else { continue }
            if !entry.drafts.isEmpty { drafts[row["id"], default: []].formUnion(entry.drafts) }
            if !entry.labels.isEmpty { labels[row["id"]] = entry.labels }
        }
        return (drafts, labels)
    }

    private static func jsonArray(_ ids: [Int64]) -> String {
        "[" + ids.map(String.init).joined(separator: ",") + "]"
    }

    /// 文字的 64 位指纹（FNV-1a）。不用 `Hasher`：它每个进程的种子不同，而概览要求同样的数据得到同样的结果。
    /// 只用来判断"这行文字是否出现过"；万一碰撞，后果是少摘录一行。
    static func fingerprint(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return hash
    }
}

extension OverviewText {
    /// `clipped(text, limit)` 的标量数与开销，不生成字符串：读取时每个内容块都要算一次。
    static func measure(_ text: String, limit: Int, budget: OverviewBudget) -> (scalars: Int, units: Int) {
        var count = 0
        var units = 0
        var last = 0
        for scalar in text.unicodeScalars {
            if count < limit {
                last = budget.units(isLineBreaking(scalar) ? " " : scalar)
                units += last
            }
            count += 1
        }
        if count > limit { units += budget.units("…" as Unicode.Scalar) - last }
        return (count, units)
    }
}
