import AmaiAgent
import AmaiBridge
import AmaiCore
import AmaiMemory
import AmaiMemoryEval
import AmaiMemoryMigration
import AmaiStore
import Foundation

/// 记忆生成·新管线：与 `MemorySuite` 同样的 17 个场景、同样的锚点评分（`AnchorScoring` = `MemoryEvaluation.score` 的口径），
/// 被测的是 `MemoryGenerationTask`（记忆生成 Agent，按正式的 `GenerationPlanner` 安排增量与日终运行）。
///
/// 场景怎样变成新管线的输入（新管线只读感知数据，不读片段，也不读 daily 里的"我的笔记"）：
/// - 已有的记忆文件（`files`）→ 用正式的 `MemoryImporter` 导入主数据库（`origin = import`，不受用户保护，可以被更新与撤下）。
/// - 每个活动片段 → 片段时间内每 5 分钟一次的窗口采集：应用取片段的第一个应用，窗口标题是片段标题，
///   屏幕文字是标题与摘要两行。片段的标题与摘要本来就是旧管线抽取的产物，新管线因此拿到的是**同样多的信息**，
///   只是形式是屏幕文字、需要自己切分活动。
/// - "我的笔记" → 当天最后一段活动之后（至少 21:00）在备忘录里打字（`typingPause` 触发），屏幕文字是笔记原文。旧管线把它当作用户写下的笔记读；
///   新管线只看到屏幕文字，要自己判断是用户写的——这是新管线的真实处境（主数据库里的笔记不是 Agent 的输入）。
/// - 按天喂数据：一天的数据入库后，planner 给出当天的各段增量与日终，然后才喂下一天（不让运行看到"未来"的数据）。
///
/// 评分读主数据库里 `active` 的记忆。另外检查：活动记录与场景片段的对应（新管线特有）、证据关联、导出 Markdown 的保真。
enum NewMemorySuite {
    static let utc = TimeZone(identifier: "UTC")!
    static let interval: TimeInterval = 5 * 60

    struct ScenarioOutcome: Codable {
        var scenario: String
        var runs: [AgentRunStat]
        var activities: [String]
        var memories: [String]
    }

    static func run(_ ctx: BenchmarkContext, sets: [(String, [EvalScenario])], into result: inout SuiteResult) async {
        guard let engine = ctx.engine else {
            result.reason = "没有选择记忆生成引擎（--engine claude|mlx）：只运行了不依赖模型的时间线检查"
            result.metrics += MemorySuite.modelMetricsMissing("未运行（没有引擎）")
            return
        }
        result.models["engine"] = engine.label
        var summaries: [(String, EvalSummary)] = []
        var allRuns: [AgentRunStat] = []
        var outcomes: [ScenarioOutcome] = []
        var segmentTotal = 0, segmentMatched = 0
        var linkTotal = 0, linkWithEvidence = 0, factEvidence = 0, factEvidenceTotal = 0
        var exportTotal = 0, exportMatched = 0
        var failedDays = 0, days = 0
        for (name, scenarios) in sets {
            let selected = scenarios
            guard !selected.isEmpty else { continue }
            ctx.log("记忆生成（新管线）：\(name) \(selected.count) 个场景（\(engine.label)）")
            var results: [EvalResult] = []
            for scenario in selected {
                ctx.log("  场景 \(scenario.name)")
                let work = ctx.scratch("new-memory-\(scenario.name)")
                var evaluation = AnchorScoring.blankResult(scenario.name)
                do {
                    let relay = ctx.relay
                    let r = try await runScenario(
                        scenario, makeExecutor: { try engine.makeExecutor(relay: relay) }, cloud: engine.sendsDataOffDevice,
                        incrementalSpan: ctx.incrementalSpan, work: work, log: ctx.log
                    )
                    evaluation = r.evaluation
                    allRuns += r.runs
                    outcomes.append(ScenarioOutcome(scenario: scenario.name, runs: r.runs, activities: r.activityLines, memories: r.memoryLines))
                    segmentTotal += r.segments.total
                    segmentMatched += r.segments.matched
                    linkTotal += r.links.total
                    linkWithEvidence += r.links.withEvidence
                    factEvidence += r.links.factSupported
                    factEvidenceTotal += r.links.factChecked
                    exportTotal += r.export.total
                    exportMatched += r.export.matched
                    failedDays += r.failedDays
                    days += scenario.days.count
                } catch {
                    evaluation.errors.append("场景运行失败：\(error)")
                    failedDays += scenario.days.count
                    days += scenario.days.count
                }
                results.append(evaluation)
            }
            summaries.append((name, EvalSummary(model: engine.label, results: results)))
        }
        await engine.unload()
        let all = EvalSummary(model: engine.label, results: summaries.flatMap { $0.1.results })
        // 同一段代码生成指标：口径与旧管线一致。旧管线特有的（类别路由、结构化输出不合格）在新管线里不存在，去掉。
        let legacyOnly: Set<String> = ["memory.routingRecall", "memory.routeExtra", "memory.malformed", "memory.modelCalls"]
        result.metrics += MemorySuite.metrics(all, suffix: nil).filter { !legacyOnly.contains($0.id) }
        for (name, s) in summaries { result.metrics += MemorySuite.metrics(s, suffix: name).filter { $0.id.contains("factRecall") || $0.id.contains("falseMemory") } }
        result.metrics += [
            .ratio("memory.dayFailureRate", "有运行失败的天数比例", failedDays, days, direction: .lowerIsBetter, gt: .measured,
                   note: "新管线：这一天有任一次 Agent 运行未正常结束；旧管线：整理重试 3 次仍失败的天"),
            .ratio("memory.activity.segmentMatch", "活动记录与场景片段对应（IoU ≥ 0.5）", segmentMatched, segmentTotal, direction: .higherIsBetter, gt: .synthetic,
                   note: "新管线特有：活动由 Agent 从屏幕文字切分；场景片段是 GT"),
            .ratio("memory.links.withEvidence", "Agent 写下的活动与记忆中有有效证据关联的比例", linkWithEvidence, linkTotal, direction: .higherIsBetter, gt: .synthetic,
                   note: "写入校验要求有证据；不是 100% 说明有写入绕过了校验或证据后来失效"),
            .ratio("memory.links.supportsFact", "命中期望事实的记忆，其证据原文含该事实的全部锚点", factEvidence, factEvidenceTotal, direction: .higherIsBetter, gt: .anchor,
                   note: "证据经活动转引时取活动的标题与摘要；锚点近似，下界"),
            .ratio("memory.export.fidelity", "主数据库的有效记忆在导出的 Markdown 中原样可读", exportMatched, exportTotal, direction: .higherIsBetter, gt: .synthetic,
                   note: "MemoryExporter → MemoryLibrary 读回；social 分区旧 Schema 读不到，不计入"),
        ]
        result.metrics += AgentRunMetrics.metrics(allRuns, prefix: "memory", engine: engine)
        result.metrics.append(.missing(
            "memory.precision.human", "事实准确率（人工审计）",
            reason: "需要对本次写入逐条人工审计（明细 details/memory-report.md 与 details/memory-new-outcomes.json）", direction: .higherIsBetter
        ))
        do {
            try ctx.writeDetail("memory-report.md", text: all.report())
            try ctx.writeDetail("memory-results.json", all.results)
            try ctx.writeDetail("memory-new-outcomes.json", outcomes)
            result.details += ["details/memory-report.md", "details/memory-results.json", "details/memory-new-outcomes.json"]
        } catch {
            result.notes.append("明细写入失败：\(error)")
        }
        result.notes.append("新管线：场景片段转成每 5 分钟一次的屏幕文字（标题 + 摘要），笔记转成当天最后一段活动之后在备忘录里的输入；按正式的 GenerationPlanner 逐天运行增量与日终。")
        result.notes.append("新管线没有单独的 General 整理步骤：runGeneral 的场景由日终运行自行决定是否写 general。")
        let errors = all.results.flatMap(\.errors)
        if !errors.isEmpty { result.notes.append("出错 \(errors.count) 次（见明细）") }
    }

    struct ScenarioRun {
        var evaluation: EvalResult
        var runs: [AgentRunStat]
        var segments: (matched: Int, total: Int)
        var links: (withEvidence: Int, total: Int, factSupported: Int, factChecked: Int)
        var export: (matched: Int, total: Int)
        var failedDays: Int
        var activityLines: [String]
        var memoryLines: [String]
    }

    static func runScenario(
        _ scenario: EvalScenario, makeExecutor: @escaping @Sendable () throws -> any AgentExecutor, cloud: Bool,
        incrementalSpan: TimeInterval?, work: URL, log: @escaping @Sendable (String) -> Void
    ) async throws -> ScenarioRun {
        let markdown = work.appendingPathComponent("memory-in", isDirectory: true)
        try FileManager.default.createDirectory(at: markdown, withIntermediateDirectories: true)
        for (path, text) in scenario.files ?? [:] {
            try text.write(to: markdown.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        let store = try await NewPipelineStore.create(at: work.appendingPathComponent("store", isDirectory: true), cloud: cloud)
        if !(scenario.files ?? [:]).isEmpty {
            _ = try await MemoryImporter(root: markdown, extracted: nil, database: store.database,
                                         ledger: MemoryMigrationLedger(database: store.database), timeZone: utc).run()
        }
        let initial = Set(try await store.activeMemories().map { AnchorScoring.Item(category: $0.category, section: $0.section, text: $0.text, sources: $0.sourceDays).key })

        let bridge = ObservationBridge(store: store.database, origin: "bench:scenario")
        var driver = GenerationDriver(store: store, makeExecutor: makeExecutor, timeZone: utc, log: log)
        if let span = incrementalSpan { driver.planner.maxIncrementalSpan = span }
        var cursors = GenerationDriver.Cursors()
        var times: [Date] = []
        var runs: [AgentRunStat] = []
        var failedDays = 0
        var allSegments: [TimeRange] = []
        for d in scenario.days {
            guard let day = MemoryEvaluation.dayDate(d.date) else { continue }
            let captures = captures(for: d, on: day)
            for c in captures { try await bridge.ingest(c.batch) }
            times += captures.map(\.batch.wallTime)
            allSegments += (d.segments ?? []).compactMap { seg in
                guard let s = clock(seg.start, on: day), let e = clock(seg.end, on: day), e > s else { return nil }
                return TimeRange(start: s, end: e)
            }
            let dayRuns = await driver.run(captureTimes: times, now: driver.afterDayClose(of: day), cursors: &cursors, label: "\(scenario.name) \(d.date)")
            if dayRuns.contains(where: { $0.status != "completed" }) { failedDays += 1 }
            runs += dayRuns
        }

        // 评分：主数据库里的有效记忆。
        let memories = try await store.activeMemories()
        let items = memories.map { AnchorScoring.Item(category: $0.category, section: $0.section, text: $0.text, sources: $0.sourceDays) }
        var evaluation = AnchorScoring.blankResult(scenario.name)
        AnchorScoring.score(scenario, active: items, initial: initial, into: &evaluation)
        evaluation.modelCalls = runs.reduce(0) { $0 + $1.steps }
        evaluation.rejectedOperations = runs.reduce(0) { $0 + $1.writesRejected }
        evaluation.operationsProposed = runs.reduce(0) { $0 + $1.writesAccepted + $1.writesRejected }
        for r in runs { evaluation.rejectionReasons.merge(r.rejectReasons, uniquingKeysWith: +) }
        for r in runs where r.status != "completed" { evaluation.errors.append("\(r.label) \(r.mode)：\(r.status)\(r.failure.map { "（\($0)）" } ?? "")\(r.error.map { " \($0)" } ?? "")") }

        // 活动记录与场景片段。
        let activities = try await store.activities().filter { !$0.origin.hasPrefix("fallback:") && !$0.origin.hasPrefix("rule:") }
        var matched = 0
        for range in allSegments where activities.contains(where: { iou($0, range) >= 0.5 }) { matched += 1 }

        // 证据关联。
        var withEvidence = 0, total = 0
        for a in activities where a.origin.hasPrefix("agent:") {
            total += 1
            if let list = try await store.database.evidence(of: .activity(a.id), as: .owner), list.links.contains(where: { $0.state == .valid }) { withEvidence += 1 }
        }
        var factSupported = 0, factChecked = 0
        for m in memories where m.origin.hasPrefix("agent:") {
            total += 1
            let list = try await store.database.evidence(of: .memory(m.id), as: .owner)
            if list?.links.contains(where: { $0.state == .valid }) == true { withEvidence += 1 }
            let item = AnchorScoring.Item(category: m.category, section: m.section, text: m.text, sources: m.sourceDays)
            guard let fact = (scenario.facts ?? []).first(where: { $0.category.rawValue == item.category && $0.anchors.allSatisfy { item.text.localizedCaseInsensitiveContains($0) } }) else { continue }
            factChecked += 1
            let text = try await evidenceText(list?.links ?? [], store: store)
            if fact.anchors.allSatisfy({ text.localizedCaseInsensitiveContains($0) }) { factSupported += 1 }
        }

        // 导出 Markdown 的保真：旧 Schema 的分区（不含 social）逐条可读回。
        let exported = work.appendingPathComponent("memory-out", isDirectory: true)
        _ = try await store.export(to: exported, timeZone: utc)
        let library = MemoryLibrary(root: exported, index: nil, timeZone: utc)
        let readBack = Set(MemoryCategory.documents.flatMap { c in
            (library.document(c)?.systemItems ?? []).filter { !MemorySchema.isHistory($0.section) }.map { "\(c.rawValue)|\($0.text)" }
        })
        let legacyCategories = Set(MemoryCategory.documents.map(\.rawValue))
        let exportable = items.filter { legacyCategories.contains($0.category) }
        let exportMatched = exportable.filter { readBack.contains($0.key) }.count

        let f = DateFormatter()
        f.timeZone = utc
        f.dateFormat = "MM-dd HH:mm"
        return ScenarioRun(
            evaluation: evaluation, runs: runs, segments: (matched, allSegments.count),
            links: (withEvidence, total, factSupported, factChecked), export: (exportMatched, exportable.count), failedDays: failedDays,
            activityLines: activities.map { "\(f.string(from: $0.start))–\(f.string(from: $0.end)) [\($0.category)] \($0.title)：\($0.summary)" },
            memoryLines: memories.map { "[\($0.category)/\($0.section ?? "-")] \($0.text)（\($0.origin.hasPrefix("agent:") ? "agent" : $0.origin)）" }
        )
    }

    static func evidenceText(_ links: [EvidenceLink], store: NewPipelineStore) async throws -> String {
        var parts: [String] = []
        for link in links where link.state == .valid {
            switch link.target {
            case .block(let id):
                if let b = try await store.database.blockEvidence(id: id, as: .owner) { parts.append(b.text) }
            case .observation(let id):
                if let o = try await store.database.observation(id: id, as: .owner) { parts.append((o.blocks + o.axBlocks).map(\.text).joined(separator: "\n")) }
            case .activity(let id):
                if let a = try await store.database.activity(id: id, as: .owner) { parts.append("\(a.title)\n\(a.summary)") }
            }
        }
        return parts.joined(separator: "\n")
    }

    static func iou(_ a: ActivityRecord, _ r: TimeRange) -> Double {
        let overlap = max(0, min(a.end, r.end).timeIntervalSince(max(a.start, r.start)))
        let union = max(a.end, r.end).timeIntervalSince(min(a.start, r.start))
        return union > 0 ? overlap / union : 0
    }

    // MARK: - 场景 → 感知数据

    struct SyntheticCapture {
        var batch: CaptureBatch
    }

    static func clock(_ hhmm: String, on day: Date) -> Date? {
        let p = hhmm.split(separator: ":").compactMap { Int($0) }
        guard p.count == 2 else { return nil }
        return day.addingTimeInterval(TimeInterval(p[0] * 3600 + p[1] * 60))
    }

    static func bundleId(for app: String) -> String {
        let known = ["Xcode": "com.apple.dt.Xcode", "Safari": "com.apple.Safari", "Notion": "notion.id", "Mail": "com.apple.mail",
                     "备忘录": "com.apple.Notes", "Notes": "com.apple.Notes", "微信": "com.tencent.xinWeChat", "Slack": "com.tinyspeck.slackmacgap"]
        if let id = known[app] { return id }
        let slug = app.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
        return "com.example." + (slug.isEmpty ? "app\(abs(app.hashValue % 10_000))" : String(String.UnicodeScalarView(slug)))
    }

    /// 一天的合成采集：片段内每 5 分钟一次；笔记在最后一段活动之后（至少 21:00）连续两分钟各一次。
    static func captures(for d: EvalScenario.Day, on day: Date) -> [SyntheticCapture] {
        var out: [SyntheticCapture] = []
        func surface(app: String, title: String, lines: [String], windowId: UInt32) -> CapturedSurface {
            let ocr = lines.enumerated().map { i, text in
                OCRLine(text: text, confidence: 0.95, box: OCRBox(x: 0.05, y: 0.08 + Double(i) * 0.06, width: 0.8, height: 0.04))
            }
            return CapturedSurface(
                id: UUID(), scope: .window, displayId: 1, windowId: windowId, appName: app, bundleId: bundleId(for: app),
                windowTitle: title, isFocused: true, text: .fresh(OCRResult(lines: ocr))
            )
        }
        for (index, seg) in (d.segments ?? []).enumerated() {
            guard let start = clock(seg.start, on: day), let end = clock(seg.end, on: day), end > start else { continue }
            let app = seg.apps?.first ?? "未知应用"
            let lines = [seg.title] + ((seg.summary ?? "").isEmpty ? [] : [seg.summary!])
            var t = start
            var first = true
            while t < end {
                out.append(SyntheticCapture(batch: CaptureBatch(
                    id: UUID(), wallTime: t, monoTime: UInt64(t.timeIntervalSince1970 * 1e9), trigger: CaptureTrigger(first ? .appSwitch : .timer),
                    idleSeconds: 3, skipReason: nil, surfaces: [surface(app: app, title: seg.title, lines: lines, windowId: UInt32(100 + index))]
                )))
                first = false
                t = t.addingTimeInterval(interval)
            }
        }
        if let notes = d.notes, !notes.isEmpty {
            // 笔记写在当天最后一段活动之后（至少 21:00），不与活动的窗口重叠。
            let lastEnd = (d.segments ?? []).compactMap { clock($0.end, on: day) }.max() ?? day
            let noteStart = min(max(day.addingTimeInterval(21 * 3600), lastEnd.addingTimeInterval(10 * 60)), day.addingTimeInterval(23 * 3600 + 50 * 60))
            let lines = ["我的笔记"] + notes.split(whereSeparator: { "。\n".contains($0) }).map { String($0).trimmingCharacters(in: .whitespaces) + "。" }
                .filter { $0.count > 1 }
            for minute in [0.0, 1.0] {
                let t = noteStart.addingTimeInterval(minute * 60)
                out.append(SyntheticCapture(batch: CaptureBatch(
                    id: UUID(), wallTime: t, monoTime: UInt64(t.timeIntervalSince1970 * 1e9), trigger: CaptureTrigger(.typingPause),
                    idleSeconds: 1, skipReason: nil, surfaces: [surface(app: "备忘录", title: "我的笔记", lines: lines, windowId: 99)]
                )))
            }
        }
        return out.sorted { $0.batch.wallTime < $1.batch.wallTime }
    }

    // MARK: - 时间线保真（不需要模型）

    /// 场景片段写成主数据库的活动 → `MemoryExporter` 导出 → 现有的 `MemoryAPI.timeline` 读回：起止时间、标题、摘要与顺序都应不变。
    /// 与旧管线的同名指标（片段写进 daily 再读回）同口径。
    static func timelineFidelity(_ scenarios: [EvalScenario], scratch: URL) async -> [Metric] {
        var total = 0, exact = 0, ordered = 0, days = 0
        for (n, s) in scenarios.enumerated() {
            for (k, d) in s.days.enumerated() {
                guard let segs = d.segments, !segs.isEmpty, let day = MemoryEvaluation.dayDate(d.date) else { continue }
                let dir = scratch.appendingPathComponent("tl-\(n)-\(k)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: dir) }
                guard let store = try? await NewPipelineStore.create(at: dir.appendingPathComponent("store"), cloud: false) else { continue }
                for seg in segs {
                    guard let start = clock(seg.start, on: day), let end = clock(seg.end, on: day), end > start else { continue }
                    _ = try? await store.database.upsertActivity(
                        ActivityWrite(day: d.date, start: start, end: end, title: seg.title, summary: seg.summary ?? "",
                                      category: (seg.category ?? .work).rawValue, apps: seg.apps ?? [], confidence: seg.confidence ?? 0.85,
                                      privacy: .fixed(MemoryMigrationPrivacy.activity)),
                        by: .system("legacy:extraction")
                    )
                }
                let root = dir.appendingPathComponent("memory", isDirectory: true)
                guard (try? await store.export(to: root, timeZone: utc)) != nil else { continue }
                let api = MemoryAPI(root: root, index: nil, access: .all, timeZone: utc)
                guard let timeline = try? api.timeline(on: d.date) else { continue }
                days += 1
                let sorted = segs.sorted { $0.start < $1.start }
                for seg in sorted {
                    total += 1
                    if timeline.entries.contains(where: { $0.start == seg.start && $0.end == seg.end && $0.title == seg.title && $0.summary == (seg.summary ?? "") }) {
                        exact += 1
                    }
                }
                if timeline.entries.map(\.start) == sorted.map(\.start) { ordered += 1 }
            }
        }
        return [
            .ratio("memory.timeline.fidelity", "时间线保真度（片段写入后起止时间、标题、摘要一致）", exact, total, direction: .higherIsBetter, gt: .synthetic,
                   note: "新管线：写成主数据库的活动 → MemoryExporter 导出 → MemoryAPI 读回"),
            .ratio("memory.timeline.order", "时间线顺序正确的天数", ordered, days, direction: .higherIsBetter, gt: .synthetic),
        ]
    }
}

extension MemoryEvaluation {
    /// 场景日期（UTC 零点），与 `MemoryEvaluation` 内部的换算相同。
    static func dayDate(_ name: String) -> Date? {
        MemoryDirectory.day(ofDailyFile: "daily/\(name).md", timeZone: TimeZone(identifier: "UTC")!)
    }
}
