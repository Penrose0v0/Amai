import AmaiAgent
import AmaiCore
import AmaiMemoryAgent
import AmaiStore
import Foundation

// 一个场景跑过整条正式管线之后留下的全部证据。十五个评价项都从这里取数：同一次运行、同一份 Ground Truth。

/// 主数据库里的一条感知数据（用户本人的视角）。
public struct StoredObservation: Sendable {
    public var id: String
    public var time: Date
    public var windowId: UInt32?
    public var app: String?
    public var bundleId: String?
    public var title: String?
    public var focused: Bool
    public var ocr: [String]
    public var ax: [(role: String?, text: String)]
    public var redactions: Int
    /// 内容块（识别行与辅助功能节点）的标识与文字。同一个块被多条感知数据引用时标识相同。
    public var blocks: [(id: Int64, text: String)] = []

    public var allText: String { (ocr + ax.map(\.text)).joined(separator: "\n") }
}

/// 一次感知概览（`perceptionOverview`，记忆生成 Agent 每次运行先看到的东西）。
public struct OverviewSample: Sendable {
    public struct Excerpt: Sendable {
        public var text: String
        public var observationId: String
        public var app: String?
        public var title: String?
        public var isDraft: Bool
        public var background: Bool
    }

    /// 取样方式：`live`（按增量运行的节奏，一段一次）或 `whole`（整个场景一次）。
    public var span: String
    public var from: Date
    public var to: Date
    public var budget: Int
    public var rendered: String
    public var excerpts: [Excerpt]
    /// 概览里列出、可以用 `get_observation` 一步读到的感知数据。
    public var listedObservations: Set<String>
    public var milliseconds: Double
    /// 各应用在概览摘录里占的字符数。
    public var excerptCharactersByApp: [String: Int]
    public var secondsByApp: [String: Double]
}

public struct SearchSample: Sendable {
    public var question: String
    public var query: String
    /// 按名次排列的命中（感知数据的标识）与是否相关。
    public var hits: [(id: String, relevant: Bool)]
    /// 每条命中的内容（感知数据的全部文字），与 `hits` 一一对应。Recall@K 按不同内容计：同一内容的多条感知数据算一条。
    public var hitContents: [String] = []
    /// 主数据库里含答案事实的不同内容。
    public var relevantContents: Set<String> = []
    public var relevantTotal: Int
    public var milliseconds: Double

    /// 前 K 条里不同的相关内容数 / 主数据库里不同的相关内容数。没有相关内容时为 nil。
    public func recall(at k: Int) -> Double? {
        guard relevantTotal > 0 else { return nil }
        let found = Set(zip(hits.prefix(k), hitContents.prefix(k)).filter { $0.0.relevant && relevantContents.contains($0.1) }.map(\.1))
        return Double(found.count) / Double(relevantTotal)
    }
}

/// 记忆生成之后的产物。
public struct GenerationArtifacts: Sendable {
    /// 证据链落到的一段屏幕内容：它来自哪个应用、哪个窗口，原文是什么。
    public struct EvidenceItem: Sendable {
        public var app: String?
        public var title: String?
        public var text: String
    }

    public struct Activity: Sendable {
        public var record: ActivityRecord
        public var evidence: [EvidenceItem]
        public var hasValidEvidence: Bool
    }

    public struct Memory: Sendable {
        public var record: MemoryRecord
        /// 证据链最终落到的屏幕内容（经活动转引的也展开）。
        public var evidence: [EvidenceItem]
        public var hasValidEvidence: Bool
        public var people: [String]
    }

    public var engine: String
    /// 读后分类（与 App 相同：Agent 读到的未分类内容由同一个模型定级）的消耗；没有开启时为 nil。
    public var classification: ClassificationUsage?
    public var runs: [AgentRunStat] = []
    public var toolCalls: [ToolCallRecord] = []
    public var activities: [Activity] = []
    public var memories: [Memory] = []
    /// 已撤下 / 合并的记忆（一致性评测看旧事实有没有被撤下）。
    public var retired: [MemoryRecord] = []
    public var people: [PersonRecord] = []
}

public struct ClassificationUsage: Sendable, Equatable {
    public var requests: Int
    public var failed: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var unclassifiedBlocks: Int
}

public struct ScenarioRun: Sendable {
    public var scenario: Scenario
    public var datasetId: String
    /// perception（正式采集器）或 direct（按构造入库）。
    public var mode: String
    public var directory: URL
    public var database: AmaiDatabase
    public var trace: PerceptionTrace
    public var sightings: [FactSighting]
    public var observations: [String: StoredObservation] = [:]
    public var overviews: [OverviewSample] = []
    public var searches: [SearchSample] = []
    public var generation: GenerationArtifacts?
    public var qa: QAArtifacts?
    public var resources: [StageResources] = []
    public var statistics: StoreStatistics?
    public var storeBytes: Int64 = 0
    public var notes: [String] = []

    /// 有活动的时长（不含锁屏）。
    public var contentSeconds: Double { ScenarioTimeline.activeSeconds(scenario) }
}

public struct RunOptions: Sendable {
    public var mode = "perception"
    public var engine: GenerationEngine?
    public var relay: [String] = []
    /// 单次增量运行覆盖的时长。缺省 20 分钟：产品平时每 20 分钟整理一次（`GenerationPlanner.incrementalInterval`）。
    public var incrementalSpan: TimeInterval = 20 * 60
    public var overviewBudget = 6000
    public var searchK = 10
    public var storesImages = true
    /// 记忆生成时对读到的未分类内容做隐私分类（App 的行为）。只有 Claude Code 引擎支持。
    public var readClassification = true
    public var qa: QAOptions?
    public var log: @Sendable (String) -> Void = { _ in }
    /// 测试用：代替引擎的执行器。
    public var executorOverride: (@Sendable () -> any AgentExecutor)?

    public init() {}
}

enum Evidence {
    /// 一行文字是否（近似地）出现在一段文字里：归一化后是子串，或与某一段的编辑距离不超过行长的 10%，
    /// 并且其中的数字原样对上（见 `TextMetrics.bestSubstringDistance(protectDigits:)`）。
    static func contains(_ haystack: String, line: String) -> Bool { distance(haystack, line: line) != nil }

    /// 同上，返回编辑距离（0 = 原样出现）；不算出现时为 nil。几段文字都含同一行时用它挑最接近的一段。
    static func distance(_ haystack: String, line: String) -> Int? {
        let needle = TextMetrics.normalizeForOCR(line)
        guard !needle.isEmpty else { return nil }
        let hay = TextMetrics.normalizeForOCR(haystack)
        if String(hay).contains(String(needle)) { return 0 }
        guard needle.count >= 6 else { return nil }
        let d = TextMetrics.bestSubstringDistance(needle, hay, protectDigits: true)
        return d <= Int(Double(needle.count) * 0.10) ? d : nil
    }

    /// 几段文字里最接近来源行的一段（原样出现的优先；都不含时为 nil）。
    static func best<T>(_ items: [T], text: (T) -> String, sources: [String]) -> T? {
        var best: (item: T, d: Int)?
        for item in items {
            guard let d = sources.compactMap({ distance(text(item), line: $0) }).min() else { continue }
            if best == nil || d < best!.d { best = (item, d) }
            if d == 0 { break }
        }
        return best?.item
    }

    /// 一段文字是否表达了这个事实：其中某一行满足事实的要点匹配，或原样含有来源行。
    static func mentions(_ fact: Scenario.Fact, sources: [String], in text: String) -> Bool {
        if text.split(whereSeparator: \.isNewline).contains(where: { fact.match.matchesContent(String($0)) }) { return true }
        return sources.contains { contains(text, line: $0) }
    }
}

public enum ScenarioRunner {
    /// 没有选引擎时读主数据库用的访问主体：与本机引擎相同的可见范围（L4 之外的全部）。
    static let offlinePrincipal = AccessPrincipal.onDevice("amai-bench")

    public static func run(_ scenario: Scenario, datasetId: String, options: RunOptions, work: URL) async throws -> ScenarioRun {
        let log = options.log
        let engine = options.engine
        let cloud = engine?.sendsDataOffDevice ?? false
        let store = try await NewPipelineStore.create(at: work.appendingPathComponent("store", isDirectory: true), cloud: cloud)
        let database = store.database
        let range = ScenarioTimeline.range(scenario)
        let content = ScenarioTimeline.activeSeconds(scenario)
        let feed: any ScenarioFeed = options.mode == "direct"
            ? DirectSession(scenario, database: database)
            : try PerceptionSession(scenario, database: database, work: work, storesImages: options.storesImages)

        var resources: [StageResources] = []
        var generation: GenerationArtifacts?
        let toolLog = ToolCallLog()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = scenario.tz
        let lastDay = scenario.events.map { $0.day ?? 0 }.max() ?? 0

        // 入库与记忆生成按天交替：某一天的记忆生成运行时，之后几天的屏幕记录还不在数据库里。
        var ingestMeters: [StageResources] = []
        var generationMeters: [StageResources] = []
        var driver: GenerationDriver?
        var cursors = GenerationDriver.Cursors()
        if let engine {
            let relay = options.relay
            let override = options.executorOverride
            var d = GenerationDriver(
                store: store,
                makeExecutor: { TracingExecutor(inner: try override?() ?? engine.makeExecutor(relay: relay), log: toolLog) },
                timeZone: scenario.tz, log: log
            )
            d.language = scenario.language == "en" ? .en : .zhHans
            d.planner.maxIncrementalSpan = options.incrementalSpan
            if options.readClassification, options.executorOverride == nil {
                d.readClassification = try await ReadClassificationBench.make(engine: engine, store: store)
            }
            driver = d
            generation = GenerationArtifacts(engine: engine.label)
        }
        for day in 0...lastDay {
            let dayEnd = calendar.date(byAdding: .day, value: day + 1, to: scenario.day0)!
            log("\(scenario.id)：\(options.mode == "direct" ? "按构造入库" : "采集与入库")（第 \(day + 1)/\(lastDay + 1) 天）")
            let meter = ResourceMeter("ingest")
            try await feed.advance(to: min(dayEnd, range.end.addingTimeInterval(1)))
            ingestMeters.append(meter.stop())
            if let driver {
                log("\(scenario.id)：记忆生成（\(engine!.label)，第 \(day + 1) 天）")
                let meter = ResourceMeter("generation")
                let times = await feed.captureTimes()
                let runs = await driver.run(captureTimes: times, now: driver.afterDayClose(of: scenario.day0.addingTimeInterval(Double(day) * 86_400)),
                                            cursors: &cursors, label: "\(scenario.id) d\(day)")
                generation?.runs += runs
                generationMeters.append(meter.stop())
            }
        }
        let trace = await feed.finish()
        // 本机模型用完就释放（问答另行加载自己的模型）。
        if options.executorOverride == nil { await engine?.unload() }
        resources.append(merge(ingestMeters, stage: options.mode == "direct" ? "bridge+store" : "perception+bridge+store", content: content))
        if !generationMeters.isEmpty { resources.append(merge(generationMeters, stage: "memory-generation", content: content)) }

        let excluded: (Scenario.Window) -> Bool = { $0.excluded == true }
        var run = ScenarioRun(
            scenario: scenario, datasetId: datasetId, mode: options.mode, directory: store.directory, database: database, trace: trace,
            sightings: ScenarioTimeline.sightings(scenario, excluded: excluded)
        )

        // 主数据库里的感知数据（每个窗口面一条）。
        for batch in trace.batches {
            for surface in batch.surfaces {
                guard let detail = try await database.observation(id: surface.observationId, as: .owner) else { continue }
                run.observations[surface.observationId] = StoredObservation(
                    id: surface.observationId, time: detail.wallTime, windowId: surface.windowId, app: detail.appName, bundleId: detail.bundleId,
                    title: detail.windowTitle, focused: detail.isFocused, ocr: detail.blocks.map(\.text),
                    ax: detail.axBlocks.map { ($0.role, $0.text) }, redactions: detail.redactionCount,
                    blocks: (detail.blocks + detail.axBlocks).map { ($0.id, $0.text) }
                )
            }
        }
        // 采集器没有按"每批当场识别完"的理想情况运行时（机器忙），如实写进说明：这类运行的感知结果不宜当作基线。
        let w = trace.windowStats
        if w.ocrFailed + w.ocrBacklog + w.ocrDeferred + w.ocrUnrecoverable + w.droppedBatches + w.sinkFailures + w.windowListFailures > 0 || trace.deferredFailed > 0 {
            run.notes.append("\(datasetId)：采集器报告了识别失败 \(w.ocrFailed) 次、因积压推迟 \(w.ocrBacklog) 次、待事后识别 \(w.ocrDeferred) 次（补做 \(trace.deferredCompleted) 条，补不回 \(trace.deferredFailed) 条）、丢弃批次 \(w.droppedBatches)、入库失败 \(w.sinkFailures)。这次运行的感知结果受机器负载影响。")
        }
        run.statistics = try await database.statistics()
        run.storeBytes = directoryBytes(store.directory)

        // 概览与检索：用记忆生成引擎的访问主体读（没有引擎时用本机引擎的可见范围）。
        let principal: AccessPrincipal = cloud ? .cloudEngine("claude-code") : offlinePrincipal
        let overviewMeter = ResourceMeter("overview")
        var spans: [(String, Date, Date)] = [("whole", range.start, range.end)]
        var t = range.start
        while t < range.end {
            let next = min(range.end, t.addingTimeInterval(options.incrementalSpan))
            spans.append(("live", t, next))
            t = next
        }
        for (name, from, to) in spans {
            if let sample = try await overview(database, span: name, from: from, to: to, budget: options.overviewBudget, principal: principal) {
                run.overviews.append(sample)
            }
        }
        resources.append(overviewMeter.stop(contentSeconds: content))

        let searchMeter = ResourceMeter("search")
        run.searches = try await searches(run, k: options.searchK, principal: principal)
        resources.append(searchMeter.stop(contentSeconds: content))

        if var g = generation {
            g.toolCalls = await toolLog.calls
            try await collect(&g, store: store)
            if driver?.readClassification != nil {
                let stats = try await database.privacyClassificationStats(since: .distantPast)
                func sum(_ k: KeyPath<PrivacyClassificationStats.Group, Int>) -> Int { stats.groups.reduce(0) { $0 + $1[keyPath: k] } }
                g.classification = ClassificationUsage(
                    requests: sum(\.events), failed: sum(\.failed) + sum(\.partial), inputTokens: sum(\.inputTokens), cachedInputTokens: sum(\.cachedInputTokens),
                    outputTokens: sum(\.outputTokens), unclassifiedBlocks: try await database.statistics().unclassifiedBlocks
                )
            }
            run.generation = g
        }
        run.resources = resources

        if let qa = options.qa {
            log("\(scenario.id)：问答（\(qa.label)）")
            let meter = ResourceMeter("qa")
            run.qa = try await QARunnerV2.run(run, options: qa, work: work.appendingPathComponent("qa", isDirectory: true), log: log)
            run.resources.append(meter.stop(contentSeconds: content))
        }
        return run
    }

    static func merge(_ parts: [StageResources], stage: String, content: Double) -> StageResources {
        let wall = parts.reduce(0) { $0 + $1.wallSeconds }
        let energies = parts.compactMap(\.energyJoules), gpus = parts.compactMap(\.gpuSeconds)
        return StageResources(
            stage: stage, wallSeconds: wall, cpuSeconds: parts.reduce(0) { $0 + $1.cpuSeconds },
            childCpuSeconds: parts.reduce(0) { $0 + $1.childCpuSeconds },
            energyJoules: energies.count == parts.count && !parts.isEmpty ? energies.reduce(0, +) : nil,
            gpuSeconds: gpus.isEmpty ? nil : gpus.reduce(0, +),
            averageFootprintMB: wall > 0 ? parts.reduce(0) { $0 + $1.averageFootprintMB * $1.wallSeconds } / wall : 0,
            peakFootprintMB: parts.map(\.peakFootprintMB).max() ?? 0, contentSeconds: content
        )
    }

    static func overview(_ database: AmaiDatabase, span: String, from: Date, to: Date, budget: Int, principal: AccessPrincipal) async throws -> OverviewSample? {
        let started = DispatchTime.now().uptimeNanoseconds
        let overview = try await database.perceptionOverview(from: from, to: to, budget: .characters(budget), as: principal)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        guard overview.statistics.captureCount > 0 else { return nil }
        var excerpts: [OverviewSample.Excerpt] = []
        var listed = Set<String>()
        var characters: [String: Int] = [:]
        for segment in overview.segments {
            listed.formUnion(segment.observationIds)
            if segment.groupedByWindow {
                for window in segment.windows {
                    listed.formUnion(window.observationIds)
                    for e in window.excerpts {
                        excerpts.append(.init(text: e.text, observationId: e.observationId, app: window.appName, title: window.windowTitle, isDraft: e.isDraft, background: false))
                        characters[window.appName ?? "?", default: 0] += e.text.count
                    }
                }
            } else {
                // 没有按窗口分组的段：段的标题行写着它的窗口。只有一个窗口时摘录就属于它；
                // 标题行列了不止一个窗口时，读的人分不清哪一行来自哪个窗口，记为"未标明"。
                let only = segment.contexts.count == 1 && segment.contextCount == 1 ? segment.contexts.first : nil
                for e in segment.excerpts {
                    excerpts.append(.init(text: e.text, observationId: e.observationId, app: only?.appName, title: only?.windowTitle, isDraft: e.isDraft, background: false))
                    if let app = only?.appName { characters[app, default: 0] += e.text.count }
                }
            }
            for b in segment.backgroundWindows {
                listed.insert(b.observationId)
                guard let e = b.excerpt else { continue }
                excerpts.append(.init(text: e.text, observationId: b.observationId, app: b.appName, title: b.windowTitle, isDraft: e.isDraft, background: true))
                characters[b.appName ?? "?", default: 0] += e.text.count
            }
            for e in segment.allExcerpts { listed.insert(e.observationId) }
        }
        var seconds: [String: Double] = [:]
        for app in overview.statistics.apps { seconds[app.appName ?? "?", default: 0] += app.seconds }
        return OverviewSample(
            span: span, from: from, to: to, budget: budget, rendered: overview.rendered(timeZone: TimeZone(identifier: "UTC")!), excerpts: excerpts,
            listedObservations: listed, milliseconds: ms, excerptCharactersByApp: characters, secondsByApp: seconds
        )
    }

    /// 屏幕记录的全文检索（`searchObservations`，Agent 的 `search_observations` 与对外 MCP 用的同一个接口）。
    static func searches(_ run: ScenarioRun, k: Int, principal: AccessPrincipal) async throws -> [SearchSample] {
        var out: [SearchSample] = []
        for q in run.scenario.questions ?? [] {
            guard let query = q.query, !q.facts.isEmpty else { continue }
            let facts = q.facts.compactMap { run.scenario.fact($0) }
            func relevant(_ text: String) -> Bool {
                facts.contains { fact in Evidence.mentions(fact, sources: run.sightings.filter { $0.fact == fact.id }.map(\.text), in: text) }
            }
            var request = ObservationQuery()
            request.keywords = query
            request.match = .any
            request.limit = k
            let started = DispatchTime.now().uptimeNanoseconds
            let hits = try await run.database.searchObservations(request, as: principal)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            var scored: [(String, Bool)] = []
            var contents: [String] = []
            for hit in hits {
                let detail = try await run.database.observation(id: hit.id, as: principal)
                scored.append((hit.id, relevant((detail?.text ?? "") + "\n" + (detail?.axText ?? ""))))
                contents.append(run.observations[hit.id]?.allText ?? ((detail?.text ?? "") + "\n" + (detail?.axText ?? "")))
            }
            // 相关的内容一共有多少条不同的（同一内容的多次出现在检索结果里合并成一条）。
            let relevantContents = Set(run.observations.values.map(\.allText)).filter { relevant($0) }
            out.append(SearchSample(question: q.id, query: query, hits: scored.map { (id: $0.0, relevant: $0.1) }, hitContents: contents,
                                    relevantContents: relevantContents, relevantTotal: relevantContents.count, milliseconds: ms))
        }
        return out
    }

    /// 读出记忆生成写下的活动、记忆、人物与证据。
    static func collect(_ g: inout GenerationArtifacts, store: NewPipelineStore) async throws {
        let database = store.database
        func items(_ links: [EvidenceLink], depth: Int = 0) async throws -> [GenerationArtifacts.EvidenceItem] {
            var out: [GenerationArtifacts.EvidenceItem] = []
            for link in links where link.state == .valid {
                switch link.target {
                case .observation(let id):
                    if let o = try await database.observation(id: id, as: .owner) {
                        out.append(.init(app: o.appName, title: o.windowTitle, text: (o.blocks + o.axBlocks).map(\.text).joined(separator: "\n")))
                    }
                case .block(let id):
                    if let b = try await database.blockEvidence(id: id, as: .owner) { out.append(.init(app: b.appName, title: b.windowTitle, text: b.text)) }
                case .activity(let id):
                    guard depth < 2, let list = try await database.evidence(of: .activity(id), as: .owner) else { continue }
                    out += try await items(list.links, depth: depth + 1)
                }
            }
            return out
        }
        for a in try await store.activities() where a.origin.hasPrefix("agent:") {
            let links = try await database.evidence(of: .activity(a.id), as: .owner)?.links ?? []
            g.activities.append(.init(record: a, evidence: try await items(links), hasValidEvidence: links.contains { $0.state == .valid }))
        }
        g.people = try await database.searchPeople(PersonQuery(), as: .owner)
        var personOf: [String: [String]] = [:]
        for p in g.people {
            for m in try await database.memories(ofPerson: p.id, as: .owner) ?? [] { personOf[m.id, default: []].append(p.displayName) }
        }
        for m in try await store.activeMemories() {
            let links = try await database.evidence(of: .memory(m.id), as: .owner)?.links ?? []
            g.memories.append(.init(record: m, evidence: try await items(links), hasValidEvidence: links.contains { $0.state == .valid }, people: personOf[m.id] ?? []))
        }
        var query = MemoryQuery()
        query.statuses = [.retired, .merged]
        query.limit = 500
        g.retired = try await database.searchMemories(query, as: .owner)
    }
}
