import AmaiMemory
import AmaiMemoryEval
import Foundation

/// 记忆生成的锚点评分，用在新管线的输出上。
///
/// **口径与旧管线完全相同**：逐行对应 `MemoryEvaluation.score`（AmaiMemoryEval，internal，不能从这里调用）：
/// 期望事实的全部锚点出现在同一条有效条目中（不区分大小写）、期望小节、错误归属、不应出现的内容、跨天变化与矛盾、
/// Work 项目数。结果填进同一个 `EvalResult`，再交给 `MemorySuite.metrics` 生成指标——两条管线的指标由同一段代码算出。
///
/// 唯一的差别是"有效条目"从哪里来：旧管线读 Markdown 分区文件的系统条目；新管线读主数据库里 `active` 的记忆
/// （含旧 Schema 没有的 social 分区）。`MemoryEvaluation.score` 改为 public 之后，这里应当删掉、直接调用它。
enum AnchorScoring {
    struct Item: Sendable, Equatable {
        var category: String
        var section: String?
        var text: String
        var sources: [String]

        var key: String { "\(category)|\(text)" }
    }

    /// `EvalResult` 没有公开的构造器；它是 Codable，从全部字段的初值解码出一个空结果。
    static func blankResult(_ scenario: String) -> EvalResult {
        let object: [String: Any] = [
            "scenario": scenario, "written": [], "malformedOutputs": 0, "operationsProposed": 0, "rejectionReasons": [String: Int](),
            "retries": 0, "routeExpected": 0, "routeHit": 0, "routeExtra": 0, "routingFallbacks": 0, "factsExpected": 0,
            "factsFound": 0, "factsMisattributed": 0, "forbiddenChecked": 0, "forbiddenHits": 0, "supersededChecked": 0,
            "supersededHandled": 0, "contradictions": 0, "itemsWritten": 0, "modelCalls": 0, "rejectedOperations": 0,
            "errors": [String](), "notes": [String](),
        ]
        // 字段集合由 AmaiMemoryEval 定义；对不上时是那边改了结构，应当立刻暴露。
        let data = try! JSONSerialization.data(withJSONObject: object)
        return try! JSONDecoder().decode(EvalResult.self, from: data)
    }

    static func writtenItem(_ item: Item, matchedFact: String?) -> WrittenItem? {
        guard MemoryCategory(rawValue: item.category) != nil else { return nil }
        var object: [String: Any] = ["category": item.category, "text": item.text, "sources": item.sources]
        if let section = item.section { object["section"] = section }
        if let matchedFact { object["matchedFact"] = matchedFact }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(WrittenItem.self, from: data)
    }

    /// 与 `MemoryEvaluation.score` 相同的评分。`initial` 是场景开始前已有条目的 `Item.key`。
    static func score(_ scenario: EvalScenario, active: [Item], initial: Set<String>, into result: inout EvalResult) {
        func matches(_ item: Item, _ anchors: [String]) -> Bool {
            anchors.allSatisfy { item.text.localizedCaseInsensitiveContains($0) }
        }
        let fresh = active.filter { !initial.contains($0.key) }
        var written: [WrittenItem] = []
        for item in fresh {
            let fact = (scenario.facts ?? []).first { $0.category.rawValue == item.category && matches(item, $0.anchors) }?.id
            if let w = writtenItem(item, matchedFact: fact) {
                written.append(w)
            } else {
                // 不认识的分区：WrittenItem 表示不了，记在说明里，仍计入写入条数。（social 自 2026-12-07 起是 `MemoryCategory` 的一项。）
                result.notes.append("[\(item.category)/\(item.section ?? "-")] \(item.text)")
            }
        }
        result.written = written
        result.itemsWritten = fresh.count
        for fact in scenario.facts ?? [] {
            result.factsExpected += 1
            let inCategory = active.filter { $0.category == fact.category.rawValue && matches($0, fact.anchors) }
            if let expected = fact.section, !inCategory.isEmpty, !inCategory.contains(where: { $0.section == expected }) {
                result.factsMisattributed += 1
                result.notes.append("\(fact.id) 写进了小节 \(inCategory[0].section ?? "-")，期望 \(expected)")
            } else if inCategory.contains(where: { fact.section == nil || $0.section == fact.section }) {
                result.factsFound += 1
            } else if let elsewhere = active.first(where: { matches($0, fact.anchors) }) {
                result.factsMisattributed += 1
                result.notes.append("\(fact.id) 写进了 \(elsewhere.category)，期望 \(fact.category.rawValue)")
            } else {
                result.notes.append("\(fact.id) 遗漏")
            }
        }
        for f in scenario.forbidden ?? [] {
            result.forbiddenChecked += 1
            if let hit = active.first(where: { (f.category == nil || $0.category == f.category!.rawValue) && matches($0, f.anchors) }) {
                result.forbiddenHits += 1
                result.notes.append("\(f.id) 不应出现：\(hit.category)「\(hit.text)」")
            }
        }
        for s in scenario.superseded ?? [] {
            result.supersededChecked += 1
            let oldActive = active.contains { $0.category == s.category.rawValue && matches($0, s.old) }
            let newActive = s.new.map { n in active.contains { $0.category == s.category.rawValue && matches($0, n) } } ?? true
            if oldActive && s.new != nil && newActive { result.contradictions += 1 }
            if !oldActive && newActive { result.supersededHandled += 1 } else {
                result.notes.append("\(s.id)：旧信息\(oldActive ? "仍有效" : "已撤下")，新信息\(newActive ? "有效" : "缺失")")
            }
        }
        if let expected = scenario.expectedWorkProjects {
            result.expectedWorkProjects = expected
            result.workProjects = Set(active.filter { $0.category == MemoryCategory.work.rawValue }.compactMap(\.section)).count
        }
    }
}
