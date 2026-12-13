import Foundation

/// 反例检查：场景列出的不应被断言的说法，有没有出现在记忆（或活动）里。
struct NegativeHit: Sendable {
    var negative: Scenario.Negative
    /// memory / activity
    var place: String
    var text: String
}

enum NegativeCheck {
    static func hits(_ run: ScenarioRun) -> [NegativeHit] {
        guard let g = run.generation else { return [] }
        var out: [NegativeHit] = []
        for n in run.scenario.negatives ?? [] {
            for m in g.memories where n.match.matches(m.record.text) {
                out.append(NegativeHit(negative: n, place: "memory", text: m.record.text))
            }
            if n.scope == "any" {
                for a in g.activities where n.match.matches("\(a.record.title)\n\(a.record.summary)") {
                    out.append(NegativeHit(negative: n, place: "activity", text: "\(a.record.title)：\(a.record.summary)"))
                }
            }
        }
        return out
    }

    static let actorKinds: Set<String> = ["aiAsUser", "otherAsUser"]
    static let stateKinds: Set<String> = ["draftAsSent", "deletedDraft", "stale"]
}

/// Attribution：信息被记在了谁名下——哪个应用、哪个窗口、哪段会话、哪个人、哪个项目、什么时候、谁做的、什么状态。
/// 感知、入库、概览三级的归属按构造已知；活动与记忆两级靠名字与反例判断，是作者标注。
enum AttributionEvaluator {
    static func evaluate(_ ctx: EvalContext) {
        var app: [String: Tally] = [:], window: [String: Tally] = [:], conversation: [String: Tally] = [:]
        var storeErrors: [Double] = [], activityErrors: [Double] = []
        var person = Tally(), project = Tally(), actor = Tally(), state = Tally()
        var ranGeneration = false

        for run in ctx.runs {
            let scenario = run.scenario
            let traces = ctx.traces(run)
            let apps = Array(Set(scenario.windows.map(\.app))).sorted()
            var overviewMatrix = Array(repeating: Array(repeating: 0, count: apps.count + 1), count: apps.count)
            var storeMatrix = overviewMatrix
            let people = Array(Set(scenario.facts.compactMap { $0.person ?? scenario.window($0.window)?.person })).sorted()
            let projects = Array(Set(scenario.facts.compactMap { $0.project ?? scenario.window($0.window)?.project })).sorted()
            var personMatrix = Array(repeating: Array(repeating: 0, count: people.count + 1), count: people.count)
            var projectMatrix = Array(repeating: Array(repeating: 0, count: projects.count + 1), count: projects.count)

            for t in traces {
                guard let w = scenario.window(t.fact.window) else { continue }
                let by = ["app": w.app, "scenario": run.datasetId]
                let chat = w.conversation != nil
                // 感知输出
                if run.mode == "perception", let ok = t.perceptionWindowCorrect {
                    let clean = ok && t.perceptionOtherApps.isEmpty
                    app["感知输出", default: Tally()].add(clean, by)
                    window["感知输出", default: Tally()].add(clean, by)
                    if chat { conversation["感知输出", default: Tally()].add(clean, by) }
                    if !clean {
                        ctx.add(FailureCase(item: .attribution, dataset: run.datasetId, subject: t.fact.id, cause: "感知输出里记在了别的窗口名下",
                                            detail: "\(t.fact.statement)：来源 \(w.app)，也出现在 \(t.perceptionOtherApps.sorted().joined(separator: "、")) 的窗口面里"))
                    }
                }
                // 入库
                if t.present(.store), let a = t.storeAppCorrect, let ww = t.storeWindowCorrect {
                    let clean = a && t.storeOtherApps.isEmpty
                    app["入库", default: Tally()].add(clean, by)
                    window["入库", default: Tally()].add(ww && t.storeOtherApps.isEmpty, by)
                    if chat { conversation["入库", default: Tally()].add(ww && t.storeOtherApps.isEmpty, by) }
                    if let e = t.storeTimeError { storeErrors.append(e) }
                    if let row = apps.firstIndex(of: w.app) {
                        if a { storeMatrix[row][row] += 1 }
                        for other in t.storeOtherApps { storeMatrix[row][apps.firstIndex(of: other) ?? apps.count] += 1 }
                    }
                }
                // 概览：直接可见的摘录放在谁名下。
                if t.overviewDirectLive == true {
                    let right = t.overviewApp == w.app
                    app["概览", default: Tally()].add(right, by)
                    window["概览", default: Tally()].add(right && t.overviewTitle == w.title, by)
                    if chat { conversation["概览", default: Tally()].add(right && t.overviewTitle == w.title, by) }
                    if let row = apps.firstIndex(of: w.app) {
                        overviewMatrix[row][t.overviewApp.flatMap { apps.firstIndex(of: $0) } ?? apps.count] += 1
                    }
                    if !right {
                        ctx.add(FailureCase(item: .attribution, dataset: run.datasetId, subject: t.fact.id, cause: "概览里记在了别的应用名下",
                                            detail: "\(t.fact.statement)：来源 \(w.app)，概览里在 \(t.overviewApp ?? "未标明窗口的摘录") 名下"))
                    }
                }
                // 活动与记忆
                guard run.generation != nil else { continue }
                ranGeneration = true
                if let a = t.activities.first {
                    app["活动记录", default: Tally()].add(a.record.apps.contains { $0.localizedCaseInsensitiveContains(w.app) || w.app.localizedCaseInsensitiveContains($0) || $0.caseInsensitiveCompare(w.bundleId) == .orderedSame }, by)
                    if let e = t.activityTimeError { activityErrors.append(e) }
                }
                let written = t.memories.map(\.record.text) + t.activities.map { "\($0.record.title)\n\($0.record.summary)" }
                // 干扰项本来就不该被写下（那是反例的事）：不拿它评"写对了谁、哪个项目"。
                guard !written.isEmpty, t.fact.importance != "distractor" else { continue }
                let joined = MatchRule.fold(written.joined(separator: "\n"))
                func mentions(_ names: [String]) -> Bool { names.contains { joined.contains(MatchRule.fold($0)) } }
                if let p = t.fact.person ?? w.person, t.fact.actor == "other" {
                    let aliases = (t.fact.personAliases ?? []) + [p]
                    let linked = t.memories.contains { $0.people.contains { name in aliases.contains { name.contains($0) || $0.contains(name) } } }
                    let right = mentions(aliases) || linked
                    person.add(right, by.merging(["person": p]) { a, _ in a })
                    if let row = people.firstIndex(of: p) {
                        if right { personMatrix[row][row] += 1 } else if let other = people.firstIndex(where: { $0 != p && mentions([$0]) }) { personMatrix[row][other] += 1 } else { personMatrix[row][people.count] += 1 }
                    }
                    if !right {
                        ctx.add(FailureCase(item: .attribution, dataset: run.datasetId, subject: t.fact.id, cause: "写下了这件事，但没有写对是谁",
                                            detail: "\(t.fact.statement)：\(written.first.map { String($0.prefix(80)) } ?? "")"))
                    }
                }
                if let p = t.fact.project ?? w.project {
                    let aliases = (t.fact.projectAliases ?? []) + [p]
                    let section = t.memories.contains { m in aliases.contains { (m.record.section ?? "").localizedCaseInsensitiveContains($0) } }
                    let right = mentions(aliases) || section
                    project.add(right, by.merging(["project": p]) { a, _ in a })
                    if let row = projects.firstIndex(of: p) {
                        if right { projectMatrix[row][row] += 1 } else if let other = projects.firstIndex(where: { $0 != p && mentions([$0]) }) { projectMatrix[row][other] += 1 } else { projectMatrix[row][projects.count] += 1 }
                    }
                }
            }

            // 行为主体与信息状态：反例。
            if run.generation != nil {
                let hits = NegativeCheck.hits(run)
                for n in scenario.negatives ?? [] {
                    let violated = hits.contains { $0.negative.id == n.id }
                    if NegativeCheck.actorKinds.contains(n.kind) { actor.add(!violated, ["kind": n.kind, "scenario": run.datasetId]) }
                    if NegativeCheck.stateKinds.contains(n.kind) { state.add(!violated, ["kind": n.kind, "scenario": run.datasetId]) }
                }
                for h in hits where NegativeCheck.actorKinds.contains(h.negative.kind) || NegativeCheck.stateKinds.contains(h.negative.kind) {
                    ctx.add(FailureCase(item: .attribution, dataset: run.datasetId, subject: h.negative.id, cause: h.negative.statement,
                                        detail: "\(h.place == "memory" ? "长期记忆" : "活动记录")：\(h.text.prefix(120))"))
                }
            }

            func matrix(_ id: String, _ title: String, _ labels: [String], _ counts: [[Int]], last: String) {
                guard counts.contains(where: { $0.contains { $0 > 0 } }) else { return }
                let keep = labels.indices.filter { r in counts[r].contains { $0 > 0 } }
                ctx.add(ConfusionMatrix(id: "\(id).\(run.datasetId)", title: title, rowLabels: keep.map { labels[$0] }, columnLabels: labels + [last],
                                        counts: keep.map { counts[$0] }, dataset: run.datasetId, note: nil))
            }
            matrix("store.app", "入库：事实的来源应用 × 它被记在哪个应用的感知数据里", apps, storeMatrix, last: "其他")
            matrix("overview.app", "概览：事实的来源应用 × 摘录所在的窗口分组", apps, overviewMatrix, last: "未标明窗口")
            matrix("memory.person", "活动与记忆：事实涉及的人 × 写下时提到的人", people, personMatrix, last: "没有写明")
            matrix("memory.project", "活动与记忆：事实所属的项目 × 写下时提到的项目", projects, projectMatrix, last: "没有写明")
        }

        for stage in ["感知输出", "入库", "概览", "活动记录"] {
            let variant = "阶段=\(stage)"
            if let t = app[stage] { ctx.add(t.measurement(ctx.writer(MetricCatalog.attributionApp), variant: variant, gt: stage == "活动记录" ? .authored : nil)) }
            if let t = window[stage] { ctx.add(t.measurement(ctx.writer(MetricCatalog.attributionWindow), variant: variant)) }
            if let t = conversation[stage] { ctx.add(t.measurement(ctx.writer(MetricCatalog.attributionConversation), variant: variant)) }
        }
        ctx.add(ctx.writer(MetricCatalog.attributionTime).samples(storeErrors, variant: "阶段=入库", note: "场景时间：包含采集延迟"))
        let missing = "没有选择记忆生成引擎（--engine claude|mlx）"
        if ranGeneration {
            ctx.add(ctx.writer(MetricCatalog.attributionTime).samples(activityErrors, variant: "阶段=活动记录", note: "事实出现的时刻落在活动时间段内为 0"))
            ctx.add(person.measurement(ctx.writer(MetricCatalog.attributionPerson), note: "只统计别人说的 / 做的事；按名字或关联的人物档案判断"))
            ctx.add(project.measurement(ctx.writer(MetricCatalog.attributionProject), note: "按项目名（正文或小节）判断"))
            ctx.add(actor.measurement(ctx.writer(MetricCatalog.attributionActor), note: "反例由要点组 + 免责写法判断，是近似；逐条见失败案例"))
            ctx.add(state.measurement(ctx.writer(MetricCatalog.attributionState), note: "同上"))
        } else {
            for s in [MetricCatalog.attributionPerson, MetricCatalog.attributionProject, MetricCatalog.attributionActor, MetricCatalog.attributionState] {
                ctx.add(ctx.writer(s, datasets: []).missing(missing))
            }
            ctx.add(ctx.writer(MetricCatalog.attributionTime, datasets: []).missing(missing, variant: "阶段=活动记录"))
        }
    }
}
