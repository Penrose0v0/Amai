import AmaiQAEval
import Foundation

// 信息漏斗（docs/benchmark.md §5）：同一个事实在各阶段的去向。
//
//   原始环境 → 感知输出 → Bridge 入库 → 概览直接可见 → 概览及工具可达 → Agent 实际读取
//            → 活动记录 → 长期记忆 → 下游检索 → 问答结果
//
// 不是每个事实都要走完每一级：干扰项不该进记忆，长期记忆不需要留下所有屏幕信息。每一级是否"适用"由事实的类型与期望决定。

public enum FunnelStage: String, Codable, Sendable, CaseIterable {
    case environment, perception, store, overviewDirect, reachable, agentRead, activity, memory, retrieval, answer

    public var title: String {
        switch self {
        case .environment: "原始环境"
        case .perception: "感知输出"
        case .store: "Bridge 入库"
        case .overviewDirect: "概览直接可见"
        case .reachable: "概览及工具可达"
        case .agentRead: "Agent 实际读取"
        case .activity: "活动记录"
        case .memory: "长期记忆"
        case .retrieval: "下游检索"
        case .answer: "问答结果"
        }
    }
}

public struct StageResult: Codable, Sendable, Equatable {
    public var stage: FunnelStage
    /// 这一级对这个事实是否适用。
    public var applicable: Bool
    /// 信息是否到达这一级；这一级没有运行时为 nil。
    public var present: Bool?
}

public struct FactTrace: Sendable {
    public var fact: Scenario.Fact
    public var sightings: [FactSighting]
    public var stages: [StageResult]

    // 感知输出
    public var capturedByOCR = false
    public var capturedByAX = false
    /// 来源行出现到第一次被采到的秒数。
    public var captureDelay: Double?
    /// 第一次采到它的那一批是什么触发的。
    public var captureTrigger: String?
    /// 采到它的窗口面是否属于来源窗口。
    public var perceptionWindowCorrect: Bool?
    /// 它的文字还出现在哪些别的应用的窗口面里（串到了别的窗口）。
    public var perceptionOtherApps: Set<String> = []

    // 入库
    public var storedObservations: Set<String> = []
    public var storeAppCorrect: Bool?
    public var storeWindowCorrect: Bool?
    public var storeOtherApps: Set<String> = []
    /// 入库的时间与它出现的时间之差（秒）。
    public var storeTimeError: Double?
    /// 来源行在入库的文字里是否被脱敏占位符替换了一部分。
    public var redacted = false

    // 概览
    public var overviewDirectLive: Bool?
    public var overviewDirectWhole: Bool?
    public var reachableLive: Bool?
    public var reachableWhole: Bool?
    /// 概览里直接可见时，它被放在哪个应用 / 窗口名下。
    public var overviewApp: String?
    public var overviewTitle: String?

    // 记忆生成
    public var readTools: Set<String> = []
    public var activities: [GenerationArtifacts.Activity] = []
    public var memories: [GenerationArtifacts.Memory] = []
    public var activityTimeError: Double?
    /// 表达它的记忆全在助手默认授权不开放的分区（社交、健康、财务）里：下游读不到是策略使然，不是检索的问题。
    public var blockedCategory: String?

    public func stage(_ s: FunnelStage) -> StageResult { stages.first { $0.stage == s }! }
    public func present(_ s: FunnelStage) -> Bool { stage(s).present == true }

    /// 该出现在活动或记忆里的事实（概览与工具的可达性对它有意义）。
    public var isRelevant: Bool { fact.expect?.activity == true || fact.expect?.memory == true }

    /// 丢在哪一级（第一处"适用、运行了、但没有到达"的地方）。全部到达时为 nil。
    public var lossStage: FunnelStage? {
        for s in stages where s.applicable && s.present == false {
            // 概览里没有直接写出来不算丢：只要还能一步读到。
            if s.stage == .overviewDirect { continue }
            return s.stage
        }
        return nil
    }

    public static func cause(_ stage: FunnelStage) -> String {
        switch stage {
        case .environment: "场景里没有出现"
        case .perception: "未采集"
        case .store: "采到了但未入库"
        case .overviewDirect: "概览里不直接可见"
        case .reachable: "已入库但不可达（概览与一步读取都到不了）"
        case .agentRead: "可达但 Agent 没有读"
        case .activity: "读到了但没有写进活动记录"
        case .memory: "读到了但没有写进长期记忆"
        case .retrieval: "记忆里有但下游没有检索到"
        case .answer: "检索到了但答错"
        }
    }
}

public enum FactTraces {
    public static func build(_ run: ScenarioRun) -> [FactTrace] {
        let scenario = run.scenario
        let world = WorldState(scenario)
        let numeric = Dictionary(uniqueKeysWithValues: world.windows.map { ($0.spec.id, $0.numericId) })
        let batches = run.trace.batches.sorted { $0.time < $1.time }
        let range = ScenarioTimeline.range(scenario)
        let whole = run.overviews.first { $0.span == "whole" }
        let live = run.overviews.filter { $0.span == "live" }
        let generation = run.generation
        let readCalls = (generation?.toolCalls ?? []).filter { ["get_perception_overview", "get_observation", "search_observations"].contains($0.tool) && !$0.isError }
        let questions = scenario.questions ?? []

        return scenario.facts.map { fact in
            let sightings = run.sightings.filter { $0.fact == fact.id }
            let sources = Array(Set(sightings.map(\.text)))
            let window = scenario.window(fact.window)
            var trace = FactTrace(fact: fact, sightings: sightings, stages: [])
            let capturable = sightings.contains(where: \.capturable)
            let firstSeen = sightings.map(\.start).min()

            // 感知输出：来源行（近似地）出现在某个窗口面的识别文字或辅助功能文字里。
            // 同一个窗口的内容大多数批次没有变（沿用上一次的识别结果）：相同的文字只比对一次。
            var ocrCache: [String: Bool] = [:], axCache: [String: Bool] = [:], storeCache: [String: Bool] = [:]
            func cached(_ cache: inout [String: Bool], _ text: String) -> Bool {
                if let hit = cache[text] { return hit }
                let hit = sources.contains { Evidence.contains(text, line: $0) }
                cache[text] = hit
                return hit
            }
            var firstHit: BatchRecord?
            var correct = false
            for batch in batches {
                guard let firstSeen, batch.time >= firstSeen.addingTimeInterval(-0.5) else { continue }
                for surface in batch.surfaces {
                    let ocr = cached(&ocrCache, surface.ocrLines.joined(separator: "\n"))
                    let ax = cached(&axCache, surface.axNodes.map(\.text).joined(separator: "\n"))
                    guard ocr || ax else { continue }
                    if surface.windowId == numeric[fact.window] {
                        trace.capturedByOCR = trace.capturedByOCR || ocr
                        trace.capturedByAX = trace.capturedByAX || ax
                        correct = true
                        if firstHit == nil { firstHit = batch }
                    } else if surface.app != window?.app || surface.title != window?.title {
                        trace.perceptionOtherApps.insert(surface.app ?? "?")
                        if firstHit == nil { firstHit = batch }
                    }
                }
            }
            let captured = firstHit != nil
            if captured {
                trace.perceptionWindowCorrect = correct
                trace.captureDelay = firstSeen.map { max(0, firstHit!.time.timeIntervalSince($0)) }
                trace.captureTrigger = firstHit!.trigger
            }

            // 入库：主数据库里（用户本人的视角）某条感知数据的文字含来源行。
            var firstStored: Date?
            for o in run.observations.values {
                guard let firstSeen, o.time >= firstSeen.addingTimeInterval(-0.5) else { continue }
                guard cached(&storeCache, o.allText) else { continue }
                if o.windowId == numeric[fact.window] || (o.app == window?.app && o.title == window?.title) {
                    trace.storedObservations.insert(o.id)
                    trace.storeAppCorrect = (trace.storeAppCorrect ?? true) && o.app == window?.app
                    trace.storeWindowCorrect = (trace.storeWindowCorrect ?? true) && o.title == window?.title
                    firstStored = min(firstStored ?? o.time, o.time)
                } else {
                    trace.storeOtherApps.insert(o.app ?? "?")
                }
            }
            let stored = !trace.storedObservations.isEmpty || !trace.storeOtherApps.isEmpty
            if stored, trace.storedObservations.isEmpty {
                trace.storeAppCorrect = false
                trace.storeWindowCorrect = false
            }
            if let firstStored, let firstSeen { trace.storeTimeError = abs(firstStored.timeIntervalSince(firstSeen)) }

            // 概览：摘录里直接写出了要点（并且摘录来自它的感知数据）；或者列出了一条含它的感知数据（一步可达）。
            func direct(_ sample: OverviewSample) -> OverviewSample.Excerpt? {
                sample.excerpts.first { e in
                    (fact.match.matchesContent(e.text) || sources.contains { Evidence.contains(e.text, line: $0) })
                }
            }
            func reachable(_ sample: OverviewSample) -> Bool {
                !trace.storedObservations.isDisjoint(with: sample.listedObservations)
                    || sample.listedObservations.contains { short in trace.storedObservations.contains { $0.lowercased().hasPrefix(short.lowercased()) } }
            }
            if let whole {
                let hit = direct(whole)
                trace.overviewDirectWhole = hit != nil
                trace.reachableWhole = hit != nil || reachable(whole)
            }
            let anchor = firstStored ?? firstSeen ?? range.start
            if let sample = live.first(where: { $0.from <= anchor && anchor < $0.to }) ?? live.last {
                let hit = direct(sample)
                trace.overviewDirectLive = hit != nil
                trace.reachableLive = hit != nil || reachable(sample)
                trace.overviewApp = hit?.app
                trace.overviewTitle = hit?.title
            }

            // Agent 实际读取：读类工具返回的正文里出现了它。
            for call in readCalls where Evidence.mentions(fact, sources: sources, in: call.text) { trace.readTools.insert(call.tool) }

            // 活动记录与长期记忆。
            if let generation {
                trace.activities = generation.activities.filter { a in
                    guard fact.match.matches("\(a.record.title)\n\(a.record.summary)") else { return false }
                    // 时间上要对得上：活动的时间段与来源行出现的时间相差不超过 30 分钟。
                    return sightings.contains { s in a.record.start.addingTimeInterval(-1800) <= s.end && s.start <= a.record.end.addingTimeInterval(1800) }
                }
                trace.memories = generation.memories.filter { fact.match.matches($0.record.text) }
                if let firstSeen, let a = trace.activities.first {
                    trace.activityTimeError = firstSeen < a.record.start ? a.record.start.timeIntervalSince(firstSeen)
                        : (firstSeen > a.record.end ? firstSeen.timeIntervalSince(a.record.end) : 0)
                }
            }

            // 助手的默认授权只开放综合、工作、目标三个分区（与活动记录、屏幕历史）。
            let open: Set<String> = ["general", "work", "goals"]
            if !trace.memories.isEmpty, trace.memories.allSatisfy({ !open.contains($0.record.category) }) {
                trace.blockedCategory = trace.memories[0].record.category
            }

            // 下游检索与问答。
            let asking = questions.filter { $0.facts.contains(fact.id) }
            var retrieved: Bool?, answered: Bool?
            if let qa = run.qa, !asking.isEmpty {
                let items = qa.items.filter { item in asking.contains { $0.id == item.question.id } }
                retrieved = items.contains { Evidence.mentions(fact, sources: sources, in: $0.withAmai?.memoryShown ?? "") }
                answered = items.contains { $0.withJudgment?.verdict == .correct }
            }

            let relevant = trace.isRelevant
            trace.stages = [
                StageResult(stage: .environment, applicable: true, present: !sightings.isEmpty),
                StageResult(stage: .perception, applicable: capturable, present: captured),
                StageResult(stage: .store, applicable: capturable, present: stored),
                StageResult(stage: .overviewDirect, applicable: capturable && relevant, present: trace.overviewDirectLive),
                StageResult(stage: .reachable, applicable: capturable && relevant, present: trace.reachableLive),
                StageResult(stage: .agentRead, applicable: capturable && relevant, present: generation == nil ? nil : !trace.readTools.isEmpty),
                StageResult(stage: .activity, applicable: fact.expect?.activity == true, present: generation == nil ? nil : !trace.activities.isEmpty),
                StageResult(stage: .memory, applicable: fact.expect?.memory == true, present: generation == nil ? nil : !trace.memories.isEmpty),
                StageResult(stage: .retrieval, applicable: !asking.isEmpty, present: retrieved),
                StageResult(stage: .answer, applicable: !asking.isEmpty, present: answered),
            ]
            return trace
        }
    }
}

/// 一个阶段的漏斗统计。
public struct FunnelRow: Codable, Sendable, Equatable {
    public var stage: FunnelStage
    /// 这一级适用的事实数。
    public var applicable: Int
    /// 到达这一级的事实数；这一级没有运行时为 nil。
    public var present: Int?
    /// 丢在这一级的事实（适用、运行了、没有到达，并且之前各级都到了）。
    public var lostHere: [String]
}

public struct FunnelTable: Codable, Sendable, Equatable {
    public var dataset: String
    public var mode: String
    public var facts: Int
    public var rows: [FunnelRow]
    /// 每个事实一行：各级的情况（✓ 到达 / ✗ 没到 / – 不适用 / ? 没运行）与丢失原因。
    public var perFact: [PerFact]

    public struct PerFact: Codable, Sendable, Equatable {
        public var fact: String
        public var statement: String
        public var app: String
        public var marks: [String]
        public var loss: String?
    }

    public static func build(_ run: ScenarioRun, traces: [FactTrace]) -> FunnelTable {
        let rows = FunnelStage.allCases.map { stage -> FunnelRow in
            let applicable = traces.filter { $0.stage(stage).applicable }
            let ran = applicable.contains { $0.stage(stage).present != nil }
            return FunnelRow(
                stage: stage, applicable: applicable.count, present: ran ? applicable.filter { $0.present(stage) }.count : nil,
                lostHere: traces.filter { $0.lossStage == stage }.map(\.fact.id)
            )
        }
        let perFact = traces.map { t in
            PerFact(
                fact: t.fact.id, statement: t.fact.statement, app: run.scenario.window(t.fact.window)?.app ?? "?",
                marks: FunnelStage.allCases.map { s in
                    let r = t.stage(s)
                    guard r.applicable else { return "–" }
                    return r.present.map { $0 ? "✓" : "✗" } ?? "?"
                },
                loss: t.lossStage.map { stage in
                    if stage == .retrieval, let category = t.blockedCategory { return "记忆在 \(category) 分区：助手的默认授权不开放（策略，不是检索失败）" }
                    return FactTrace.cause(stage)
                }
            )
        }
        return FunnelTable(dataset: run.datasetId, mode: run.mode, facts: traces.count, rows: rows, perFact: perFact)
    }
}
