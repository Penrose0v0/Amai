import Foundation

// 把一个场景跑过整条管线，收齐证据。感知一侧（场景世界、正式的采集器、Apple Vision）在本进程里运行；
// 批次从 `RecordingBatchSink` 出来之后交给被测系统，之后的入库、读取、记忆生成与问答全部经 `SystemUnderTest`。
// 评价另一个进程里的 Node 时（`SUTDriver.node`），本进程里只有场景世界，采集器、识别与封装在那个进程里。

public enum ScenarioRunner {
    /// 没有选引擎时读主数据库用的访问主体：与本机引擎相同的可见范围（L4 之外的全部）。
    static let offlinePrincipal = SUTPrincipal.onDevice("amai-bench")

    static func driver(_ options: RunOptions) throws -> any SUTDriver {
        guard let driver = options.driver else { throw BenchError.noDriver }
        return driver
    }

    public static func run(_ scenario: Scenario, datasetId: String, options: RunOptions, work: URL) async throws -> ScenarioRun {
        let log = options.log
        let engine = options.engine
        let cloud = engine?.sendsDataOffDevice ?? false
        // 库建在隔离的临时目录里，带合成数据的标记：它不含任何真实数据。引擎会把内容发出本机（Claude Code）时，
        // 存储层要求"用户选定了这个云端引擎"的授权才让它读；这里只有 Benchmark 生成的合成数据，直接写下授权。
        let directory = work.appendingPathComponent("store", isDirectory: true)
        // 外部 Agent 问答时，对外 MCP 的"现在"固定在提问的时刻（与助手问答相同，§7.8）。
        let externalNow = options.agentQA != nil && engine != nil ? AgentQARunner.now(scenario) : nil
        let driver = try driver(options)
        let sut = try await driver.createStore(
            SUTStoreSpec(directory: directory, storesImages: options.storesImages, writesSyntheticMarker: true, scratch: work, externalNow: externalNow)
        )
        if cloud { try await sut.authorizeCloudEngine("claude-code") }
        // 被测系统在别的进程里：各阶段另外读那几个进程的资源。
        let hubPIDs = await sut.hubProcessIdentifiers()
        func probe() async -> HubProbe? { await HubProbe.take(sut, pids: hubPIDs) }
        let range = ScenarioTimeline.range(scenario)
        let content = ScenarioTimeline.activeSeconds(scenario)
        let feed: any ScenarioFeed
        // 感知所在的另一个进程：入库阶段的资源改读它的。
        var nodePID: Int32?
        if options.mode == "direct" {
            feed = DirectSession(scenario, sut: sut)
        } else if let node = driver.node {
            let session = try await NodeProcessSession(scenario, node: node, sut: sut, work: work, storesImages: options.storesImages)
            nodePID = session.pid
            feed = session
        } else {
            feed = try PerceptionSession(scenario, sut: sut, work: work, storesImages: options.storesImages)
        }

        var resources: [StageResources] = []
        var generation: GenerationArtifacts?
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = scenario.tz
        let lastDay = scenario.events.map { $0.day ?? 0 }.max() ?? 0

        // 入库与记忆生成按天交替：某一天的记忆生成运行时，之后几天的屏幕记录还不在数据库里。
        var ingestMeters: [StageResources] = []
        var generationMeters: [StageResources] = []
        var loop: GenerationLoop?
        var cursors = GenerationLoop.Cursors()
        var readClassification = false
        if let engine {
            var l = GenerationLoop(sut: sut, engine: engine, timeZone: scenario.tz, dayCloseGrace: await sut.generationDefaults().dayCloseGrace, log: log)
            l.language = scenario.language == "en" ? "en" : "zh-Hans"
            l.maxIncrementalSpan = options.incrementalSpan
            if options.readClassification { readClassification = try await sut.enableReadClassification(engine: engine) }
            loop = l
            generation = GenerationArtifacts(engine: engine.label)
        }
        for day in 0...lastDay {
            let dayEnd = calendar.date(byAdding: .day, value: day + 1, to: scenario.day0)!
            log("\(scenario.id)：\(options.mode == "direct" ? "按构造入库" : "采集与入库")（第 \(day + 1)/\(lastDay + 1) 天）")
            let meter = ResourceMeter("ingest", hub: await probe(), node: nodePID)
            try await feed.advance(to: min(dayEnd, range.end.addingTimeInterval(1)))
            ingestMeters.append(meter.stop(hub: await probe()))
            if let loop {
                log("\(scenario.id)：记忆生成（\(engine!.label)，第 \(day + 1) 天）")
                let meter = ResourceMeter("generation", hub: await probe())
                let times = await feed.captureTimes()
                let runs = try await loop.run(captureTimes: times, now: loop.afterDayClose(of: scenario.day0.addingTimeInterval(Double(day) * 86_400)),
                                              cursors: &cursors, label: "\(scenario.id) d\(day)")
                generation?.runs += runs
                generationMeters.append(meter.stop(hub: await probe()))
            }
        }
        let trace = try await feed.finish()
        resources.append(merge(ingestMeters, stage: options.mode == "direct" ? "bridge+store" : "perception+bridge+store", content: content))
        if !generationMeters.isEmpty { resources.append(merge(generationMeters, stage: "memory-generation", content: content)) }

        let excluded: (Scenario.Window) -> Bool = { $0.excluded == true }
        var run = ScenarioRun(
            scenario: scenario, datasetId: datasetId, mode: options.mode, directory: directory, sut: sut, trace: trace,
            sightings: ScenarioTimeline.sightings(scenario, excluded: excluded)
        )
        run.notes += trace.notes.map { "\(datasetId)：\($0)" }

        // 主数据库里的感知数据（每个窗口面一条）。
        for batch in trace.batches {
            for surface in batch.surfaces {
                guard let detail = try await sut.observation(id: surface.observationId, as: .owner) else { continue }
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
        run.statistics = try await sut.storeStatistics()
        run.storeBytes = await sut.storeDirectoryBytes()

        // 概览与检索：用记忆生成引擎的访问主体读（没有引擎时用本机引擎的可见范围）。
        let principal: SUTPrincipal = cloud ? .cloudEngine("claude-code") : offlinePrincipal
        let overviewMeter = ResourceMeter("overview", hub: await probe())
        var spans: [(String, Date, Date)] = [("whole", range.start, range.end)]
        var t = range.start
        while t < range.end {
            let next = min(range.end, t.addingTimeInterval(options.incrementalSpan))
            spans.append(("live", t, next))
            t = next
        }
        for (name, from, to) in spans {
            if let sample = try await overview(sut, span: name, from: from, to: to, budget: options.overviewBudget, principal: principal) {
                run.overviews.append(sample)
            }
        }
        resources.append(overviewMeter.stop(contentSeconds: content, hub: await probe()))

        let searchMeter = ResourceMeter("search", hub: await probe())
        run.searches = try await searches(run, k: options.searchK, principal: principal)
        resources.append(searchMeter.stop(contentSeconds: content, hub: await probe()))

        if var g = generation {
            g.toolCalls = await sut.toolCallTranscript()
            try await collect(&g, sut: sut)
            if readClassification {
                let groups = try await sut.classificationStatistics()
                func sum(_ k: KeyPath<SUTClassificationGroup, Int>) -> Int { groups.reduce(0) { $0 + $1[keyPath: k] } }
                g.classification = ClassificationUsage(
                    requests: sum(\.events), failed: sum(\.failed) + sum(\.partial), inputTokens: sum(\.inputTokens), cachedInputTokens: sum(\.cachedInputTokens),
                    outputTokens: sum(\.outputTokens), unclassifiedBlocks: try await sut.storeStatistics().unclassifiedBlocks
                )
            }
            run.generation = g
        }
        run.resources = resources

        // 在问答之前：快照里只有记忆生成留下的分类，没有问答时为助手补上的。
        if options.mcpLatency, readClassification, let engine {
            log("\(scenario.id)：对外 MCP 的首次与再次读取")
            run.mcpLatency = try await MCPLatencyRunner.run(run, engine: engine, options: options, work: work.appendingPathComponent("mcp-latency", isDirectory: true))
        }

        if let qa = options.qa {
            log("\(scenario.id)：问答（\(qa.label)）")
            let meter = ResourceMeter("qa", hub: await probe())
            run.qa = try await QARunnerV2.run(run, options: qa, work: work.appendingPathComponent("qa", isDirectory: true), log: log)
            run.resources.append(meter.stop(contentSeconds: content, hub: await probe()))
        }
        if let agentQA = options.agentQA, engine != nil, !(scenario.questions ?? []).isEmpty {
            log("\(scenario.id)：外部 Agent 经 MCP 问答（\(agentQA.label)）")
            let meter = ResourceMeter("agent-qa", hub: await probe())
            run.agentQA = try await AgentQARunner.run(run, options: agentQA, work: work.appendingPathComponent("agent-qa", isDirectory: true), log: log)
            run.resources.append(meter.stop(contentSeconds: content, hub: await probe()))
        }
        return run
    }

    static func merge(_ parts: [StageResources], stage: String, content: Double) -> StageResources {
        let wall = parts.reduce(0) { $0 + $1.wallSeconds }
        let energies = parts.compactMap(\.energyJoules), gpus = parts.compactMap(\.gpuSeconds)
        var merged = StageResources(
            stage: stage, wallSeconds: wall, cpuSeconds: parts.reduce(0) { $0 + $1.cpuSeconds },
            childCpuSeconds: parts.reduce(0) { $0 + $1.childCpuSeconds },
            energyJoules: energies.count == parts.count && !parts.isEmpty ? energies.reduce(0, +) : nil,
            gpuSeconds: gpus.isEmpty ? nil : gpus.reduce(0, +),
            averageFootprintMB: wall > 0 ? parts.reduce(0) { $0 + $1.averageFootprintMB * $1.wallSeconds } / wall : 0,
            peakFootprintMB: parts.map(\.peakFootprintMB).max() ?? 0, contentSeconds: content
        )
        // Hub 进程的读数按同样的规则合并（每一段都有时才有）。
        let hosts = parts.compactMap { part in part.hub.map { (part.wallSeconds, $0) } }
        if hosts.count == parts.count, !hosts.isEmpty {
            let hubEnergies = hosts.compactMap(\.1.energyJoules), children = hosts.compactMap(\.1.childCpuSeconds)
            func weighted(_ value: (HubResources) -> Double) -> Double { wall > 0 ? hosts.reduce(0) { $0 + value($1.1) * $1.0 } / wall : 0 }
            merged.hub = HubResources(
                cpuSeconds: hosts.reduce(0) { $0 + $1.1.cpuSeconds }, childCpuSeconds: children.count == hosts.count ? children.reduce(0, +) : nil,
                energyJoules: hubEnergies.count == hosts.count ? hubEnergies.reduce(0, +) : nil,
                averageFootprintMB: weighted(\.averageFootprintMB), peakFootprintMB: hosts.map(\.1.peakFootprintMB).max() ?? 0,
                combinedAverageFootprintMB: weighted(\.combinedAverageFootprintMB), combinedPeakFootprintMB: hosts.map(\.1.combinedPeakFootprintMB).max() ?? 0
            )
        }
        return merged
    }

    static func overview(_ sut: any SystemUnderTest, span: String, from: Date, to: Date, budget: Int, principal: SUTPrincipal) async throws -> OverviewSample? {
        let started = DispatchTime.now().uptimeNanoseconds
        let overview = try await sut.overview(SUTOverviewRequest(from: from, to: to, budgetCharacters: budget, renderTimeZone: "UTC"), as: principal)
        // 被测系统报告了自己的计算耗时就用它（不含渲染与传输：与改造之前量的是同一段）；没有报告时用往返耗时。
        let ms = overview.serverMilliseconds ?? Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        guard overview.captureCount > 0 else { return nil }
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
        for app in overview.apps { seconds[app.appName ?? "?", default: 0] += app.seconds }
        return OverviewSample(
            span: span, from: from, to: to, budget: budget, rendered: overview.rendered, excerpts: excerpts,
            listedObservations: listed, milliseconds: ms, excerptCharactersByApp: characters, secondsByApp: seconds
        )
    }

    /// 屏幕记录的全文检索（`searchObservations`，Agent 的 `search_observations` 与对外 MCP 用的同一个接口）。
    static func searches(_ run: ScenarioRun, k: Int, principal: SUTPrincipal) async throws -> [SearchSample] {
        var out: [SearchSample] = []
        for q in run.scenario.questions ?? [] {
            guard let query = q.query, !q.facts.isEmpty else { continue }
            let facts = q.facts.compactMap { run.scenario.fact($0) }
            func relevant(_ text: String) -> Bool {
                facts.contains { fact in Evidence.mentions(fact, sources: run.sightings.filter { $0.fact == fact.id }.map(\.text), in: text) }
            }
            var request = SUTObservationQuery()
            request.keywords = query
            request.match = .any
            request.limit = k
            let started = DispatchTime.now().uptimeNanoseconds
            let result = try await run.sut.searchObservations(request, as: principal)
            let ms = result.serverMilliseconds ?? Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            var scored: [(String, Bool)] = []
            var contents: [String] = []
            for hit in result.hits {
                let detail = try await run.sut.observation(id: hit.id, as: principal)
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

    /// 读出记忆生成写下的活动、记忆、人物与证据（用户本人的视角）。
    static func collect(_ g: inout GenerationArtifacts, sut: any SystemUnderTest) async throws {
        func items(_ links: [SUTEvidenceLink], depth: Int = 0) async throws -> [GenerationArtifacts.EvidenceItem] {
            var out: [GenerationArtifacts.EvidenceItem] = []
            for link in links where link.isValid {
                switch link.target {
                case .observation(let id):
                    if let o = try await sut.observation(id: id, as: .owner) {
                        out.append(.init(app: o.appName, title: o.windowTitle, text: (o.blocks + o.axBlocks).map(\.text).joined(separator: "\n")))
                    }
                case .block(let id):
                    if let b = try await sut.blockEvidence(id: id, as: .owner) { out.append(.init(app: b.appName, title: b.windowTitle, text: b.text)) }
                case .activity(let id):
                    guard depth < 2, let list = try await sut.evidence(of: .activity(id), as: .owner) else { continue }
                    out += try await items(list, depth: depth + 1)
                }
            }
            return out
        }
        for a in try await activities(sut) where a.origin.hasPrefix("agent:") {
            let links = try await sut.evidence(of: .activity(a.id), as: .owner) ?? []
            g.activities.append(.init(record: a, evidence: try await items(links), hasValidEvidence: links.contains { $0.isValid }))
        }
        g.people = try await sut.people(as: .owner)
        var personOf: [String: [String]] = [:]
        for p in g.people {
            for m in try await sut.memories(ofPerson: p.id, as: .owner) ?? [] { personOf[m.id, default: []].append(p.displayName) }
        }
        for m in try await activeMemories(sut) {
            let links = try await sut.evidence(of: .memory(m.id), as: .owner) ?? []
            g.memories.append(.init(record: m, evidence: try await items(links), hasValidEvidence: links.contains { $0.isValid }, people: personOf[m.id] ?? []))
        }
        var query = SUTMemoryQuery()
        query.statuses = [.retired, .merged]
        query.limit = 500
        g.retired = try await sut.searchMemories(query, as: .owner)
    }

    /// 全部活动记录，按开始时间。
    static func activities(_ sut: any SystemUnderTest) async throws -> [SUTActivity] {
        var query = SUTActivityQuery()
        query.limit = 2000
        return try await sut.searchActivities(query, as: .owner).sorted { $0.start < $1.start }
    }

    /// 全部有效的长期记忆（分页读完）。
    static func activeMemories(_ sut: any SystemUnderTest) async throws -> [SUTMemory] {
        var all: [SUTMemory] = []
        var query = SUTMemoryQuery()
        query.limit = 500
        while true {
            let page = try await sut.searchMemories(query, as: .owner)
            all += page
            if page.count < query.limit { break }
            query.offset += page.count
        }
        return all
    }
}
