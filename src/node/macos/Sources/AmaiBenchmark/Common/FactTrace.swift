import Foundation

// 信息漏斗（docs/benchmark.md §5）：同一个事实在各阶段的去向。
//
//   原始环境 → 感知输出 → Bridge 入库 → 概览直接可见 → 概览及工具可达 → Agent 实际读取
//            → 活动记录 → 长期记忆 ┬→ 内置助手检索 → 内置助手回答
//                                  └→ 外部 Agent 获取 → 外部 Agent 回答
//
// 长期记忆之后是两条并列的下游路径（内置助手的 QA、外部 Agent 经对外 MCP 的问答）：各自检索、各自回答，一条路径上丢了不影响另一条，
// 所以"第一处缺口"与"最终丢失"按路径分别计算。
//
// 不是每个事实都要走完每一级：干扰项不该进记忆，长期记忆不需要留下所有屏幕信息。每一级是否"适用"由事实的类型与期望决定。

public enum FunnelStage: String, Codable, Sendable, CaseIterable {
    case environment, perception, store, overviewDirect, reachable, agentRead, activity, memory, retrieval, answer
    // 外部 Agent 的两级排在最后：旧结果的逐事实标记（按位置存）只有前面十级，仍然对得上。
    case externalRetrieval, externalAnswer

    /// 长期记忆之后的下游路径。
    public enum Path: String, Codable, Sendable { case assistant, external }

    /// 这一级属于哪条下游路径；两条路径共用的主干为 nil。
    public var path: Path? {
        switch self {
        case .retrieval, .answer: .assistant
        case .externalRetrieval, .externalAnswer: .external
        default: nil
        }
    }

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
        case .retrieval: "内置助手检索"
        case .answer: "内置助手回答"
        case .externalRetrieval: "外部 Agent 获取"
        case .externalAnswer: "外部 Agent 回答"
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
    /// 内置助手的哪些题（题号）拿到的上下文里有它。漏斗按事实统计：任何一道题取到就算到达；逐题归因要看这道题自己的。
    public var shownIn: Set<String> = []

    public func stage(_ s: FunnelStage) -> StageResult { stages.first { $0.stage == s }! }
    public func present(_ s: FunnelStage) -> Bool { stage(s).present == true }

    /// 该出现在活动或记忆里的事实（概览与工具的可达性对它有意义）。
    public var isRelevant: Bool { fact.expect?.activity == true || fact.expect?.memory == true }

    /// 一条下游路径（连同共用的主干）上适用并且运行了的各级（概览里没有直接写出来不算缺口：只要还能一步读到，由「概览及工具可达」那一级判断）。
    private func judged(_ path: FunnelStage.Path) -> [StageResult] {
        stages.filter { $0.applicable && $0.present != nil && $0.stage != .overviewDirect && ($0.stage.path == nil || $0.stage.path == path) }
    }
    private var judged: [StageResult] { judged(.assistant) }

    /// 第一处缺口：第一处"适用、运行了、但没有到达"的地方。后面的阶段可能又到达了
    /// （例如活动记录里没有、长期记忆里有），所以它不一定是信息最终丢掉的地方。全部到达时为 nil。
    public var firstGap: FunnelStage? { judged.first { $0.present == false }?.stage }

    /// 到 `stage` 为止（含）的第一处缺口：解释"为什么这一级没有到达"时用，不被后面恢复的阶段掩盖。
    public func firstGap(upTo stage: FunnelStage) -> FunnelStage? {
        let limit = FunnelStage.allCases.firstIndex(of: stage)!
        return judged.first { $0.present == false && FunnelStage.allCases.firstIndex(of: $0.stage)! <= limit }?.stage
    }

    /// 最终丢失：最后一处到达之后的第一处缺口 —— 从这里起后面再没有任何一级到达，信息在这里断了。
    /// 全部到达、或缺口之后后面的阶段又到达了（已恢复）时为 nil。
    public var lossStage: FunnelStage? { lossStage(.assistant) }

    /// 同上，沿指定的下游路径。没有 `path` 的写法是内置助手那一条（外部 Agent 的路径加入之前的口径）。
    public func lossStage(_ path: FunnelStage.Path) -> FunnelStage? {
        let ran = judged(path)
        guard let last = ran.lastIndex(where: { $0.present == true }) else { return ran.first?.stage }
        return ran[(last + 1)...].first?.stage
    }

    /// 有缺口，但信息没有在那里断掉（后面的阶段又到达了）。
    public var recoveredAfterGap: Bool { firstGap != nil && firstGap != lossStage }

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
        case .externalRetrieval: "Amai 里有但外部 Agent 没有取到"
        case .externalAnswer: "外部 Agent 取到了但答错"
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
            // 几条摘录都像它时（相似文本）取与来源行最接近的一条，归属按那一条算，而不是第一条。
            func direct(_ sample: OverviewSample) -> OverviewSample.Excerpt? {
                Evidence.best(sample.excerpts, text: \.text, sources: sources)
                    ?? sample.excerpts.first { fact.match.matchesContent($0.text) }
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
                // 作答出错的题不算检索或回答的结果；Judge 没有结论的题不算回答的结果（这一级记为没有运行）。
                let items = qa.items.filter { item in asking.contains { $0.id == item.question.id } && item.withAmai != nil && item.withAmai?.error == nil }
                trace.shownIn = Set(items.filter { Evidence.mentions(fact, sources: sources, in: $0.withAmai?.memoryShown ?? "") }.map(\.question.id))
                retrieved = items.isEmpty ? nil : !trace.shownIn.isEmpty
                let judged = items.filter { $0.withJudgment?.verdict != nil }
                answered = judged.isEmpty ? nil : judged.contains { $0.withJudgment?.verdict == .correct }
            }

            // 外部 Agent（MCP 组）：同一道题作答几次，至少一半的作答取到 / 答对才算到达，不因为某一次碰巧取到就算。
            var fetched: Bool?, externallyAnswered: Bool?
            if let agentQA = run.agentQA, !asking.isEmpty {
                let ids = Set(asking.map(\.id))
                let trials = agentQA.trials.filter { $0.group == .mcp && $0.completed && ids.contains($0.question) }
                func reached(_ ok: (AgentTrial) -> Bool, among: [AgentTrial]) -> Bool? {
                    guard !among.isEmpty else { return nil }
                    return Dictionary(grouping: among, by: \.question).values.contains { ts in 2 * ts.filter(ok).count >= ts.count }
                }
                fetched = reached({ $0.evidenceObtained[fact.id] == true }, among: trials)
                externallyAnswered = reached({ $0.judgment?.verdict == .correct }, among: trials.filter { $0.judgment?.verdict != nil })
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
                StageResult(stage: .externalRetrieval, applicable: !asking.isEmpty, present: fetched),
                StageResult(stage: .externalAnswer, applicable: !asking.isEmpty, present: externallyAnswered),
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
    /// 最终丢在这一级的事实（这里没有到达，后面也再没有任何一级到达）。
    public var lostHere: [String]
    /// 第一处缺口在这一级的事实（包括之后又恢复的）。2026-12-13 复核之前的结果里没有（读出来是 nil）。
    public var firstGapHere: [String]?
    /// 沿外部 Agent 那条路径，最终丢在这一级的事实。没有运行外部 Agent 问答时（以及 2026-12-23 之前的结果）为 nil。
    public var lostHereExternal: [String]?
}

public struct FunnelTable: Codable, Sendable, Equatable {
    public var dataset: String
    public var mode: String
    public var facts: Int
    public var rows: [FunnelRow]
    /// 每个事实一行：各级的情况（✓ 到达 / ✗ 没到 / – 不适用 / ? 没运行）与丢失原因。
    public var perFact: [PerFact]
    /// 重复运行时是第几次（从 1 起）；只跑一次时为 nil。
    public var run: Int?

    public struct PerFact: Codable, Sendable, Equatable {
        public var fact: String
        public var statement: String
        public var app: String
        public var marks: [String]
        /// 最终丢失的原因；没有丢（全部到达或已恢复）时为 nil。
        public var loss: String?
        /// 第一处缺口（与最终丢失不同时才有意义：说明中间缺了一级、后来又恢复了）。
        public var firstGap: String?
        /// 沿外部 Agent 那条路径的最终丢失；没有丢或没有运行时为 nil。
        public var externalLoss: String?
    }

    public static func build(_ run: ScenarioRun, traces: [FactTrace]) -> FunnelTable {
        // 外部 Agent 的两级只在运行了它的时候列出。
        let external = run.agentQA != nil
        let stages = FunnelStage.allCases.filter { external || $0.path != .external }
        let rows = stages.map { stage -> FunnelRow in
            let applicable = traces.filter { $0.stage(stage).applicable }
            let ran = applicable.contains { $0.stage(stage).present != nil }
            return FunnelRow(
                stage: stage, applicable: applicable.count, present: ran ? applicable.filter { $0.present(stage) }.count : nil,
                lostHere: traces.filter { $0.lossStage == stage }.map(\.fact.id),
                firstGapHere: traces.filter { $0.firstGap == stage }.map(\.fact.id),
                lostHereExternal: external ? traces.filter { $0.lossStage(.external) == stage }.map(\.fact.id) : nil
            )
        }
        let perFact = traces.map { t in
            PerFact(
                fact: t.fact.id, statement: t.fact.statement, app: run.scenario.window(t.fact.window)?.app ?? "?",
                marks: stages.map { s in
                    let r = t.stage(s)
                    guard r.applicable else { return "–" }
                    return r.present.map { $0 ? "✓" : "✗" } ?? "?"
                },
                loss: t.lossStage.map { stage in
                    if stage == .retrieval, let category = t.blockedCategory { return "记忆在 \(category) 分区：助手的默认授权不开放（策略，不是检索失败）" }
                    return FactTrace.cause(stage)
                },
                firstGap: t.recoveredAfterGap ? t.firstGap.map { "\(FactTrace.cause($0))（之后恢复）" } : nil,
                externalLoss: external ? t.lossStage(.external).map(FactTrace.cause) : nil
            )
        }
        return FunnelTable(dataset: run.datasetId, mode: run.mode, facts: traces.count, rows: rows, perFact: perFact)
    }
}
