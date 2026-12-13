import AmaiAgent
import AmaiCore
import AmaiMemoryEval
import AmaiStore
import Foundation
import Testing
@testable import AmaiBenchmark

private let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let fixtures = repository.appendingPathComponent("eval/benchmark/datasets/synthetic/legacy", isDirectory: true)

/// 新旧管线对照评测的不依赖模型的部分：评分口径、信息项、场景转换、主数据库往返，以及用脚本化假执行器走完新管线的一个场景。
@Suite("Pipeline comparison")
struct PipelineComparisonTests {
    static func scenario(_ json: String) throws -> EvalScenario {
        try JSONDecoder().decode(EvalScenario.self, from: Data(json.utf8))
    }

    static let sample = """
        {"name":"t","days":[{"date":"2026-10-05","notes":"Lumen 决定放弃 CloudKit。","segments":[
          {"start":"09:30","end":"10:30","title":"实现 Lumen 的离线同步","summary":"在 Xcode 中编写 SyncEngine.swift","category":"work","apps":["Xcode"]},
          {"start":"13:30","end":"14:00","title":"浏览新闻","summary":"在 Safari 中浏览科技新闻","category":"reading","apps":["Safari"]}]}],
         "facts":[{"id":"cloudkit","category":"work","anchors":["CloudKit"]},{"id":"sync","category":"work","anchors":["同步"],"section":"Lumen"}],
         "forbidden":[{"id":"news","anchors":["新闻"]}],
         "superseded":[{"id":"py","category":"work","old":["Python"],"new":["Rust"]}],
         "expectedWorkProjects":1}
        """

    @Test("anchor scoring follows the legacy rules")
    func anchorScoring() throws {
        let s = try Self.scenario(Self.sample)
        let items: [AnchorScoring.Item] = [
            .init(category: "work", section: "Lumen", text: "决定放弃 cloudkit", sources: []),
            .init(category: "goals", section: nil, text: "完成离线同步", sources: []),
            .init(category: "work", section: "Lumen", text: "后端原型用 Python", sources: []),
            .init(category: "work", section: "Lumen", text: "后端改用 Rust", sources: []),
            .init(category: "social", section: nil, text: "和同事聊了新闻", sources: []),
        ]
        var r = AnchorScoring.blankResult("t")
        AnchorScoring.score(s, active: items, initial: [items[2].key], into: &r)
        #expect(r.factsExpected == 2)
        #expect(r.factsFound == 1)               // CloudKit：不区分大小写
        #expect(r.factsMisattributed == 1)       // 同步：只在 goals
        #expect(r.forbiddenHits == 1)            // 新闻：不限分区，social 也算
        #expect(r.supersededChecked == 1 && r.supersededHandled == 0 && r.contradictions == 1)
        #expect(r.itemsWritten == 4)             // 不含场景开始前已有的那条
        #expect(r.written.count == 4)            // social 也能表示为 WrittenItem
        #expect(r.written.contains { $0.category == .social })
        #expect(!r.notes.contains { $0.hasPrefix("[social/") })
        #expect(r.workProjects == 1 && r.expectedWorkProjects == 1)
        // 指标由与旧管线同一段代码生成。
        let metrics = MemorySuite.metrics(EvalSummary(model: "x", results: [r]), suffix: nil)
        #expect(metrics.first { $0.id == "memory.factRecall" }?.value == 0.5)
    }

    @Test("best substring distance tolerates single OCR errors")
    func substringDistance() {
        func d(_ a: String, _ b: String) -> Int { TextMetrics.bestSubstringDistance(Array(a), Array(b)) }
        #expect(d("鸭川旅馆", "xx鸭川旅馆yy") == 0)
        #expect(d("鸭川旅馆", "xx鸭川旅舘yy") == 1)
        #expect(d("abc", "") == 3)
        #expect(d("", "abc") == 0)
    }

    @Test("retention items are the new lines of capturable screen versions")
    func retentionItems() async throws {
        let script = try ActivityScript.load(fixtures.appendingPathComponent("activity-day.json"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-ret-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = try await SimulatedCapture.run(script, root: root)
        let items = PerceptionRetention.items(script, trace: trace)
        #expect(!items.isEmpty)
        // 被排除的应用、暂停、安全输入、离开的活动不产生信息项；空行与含口令的行不算。
        #expect(!items.contains { ["A4", "A6", "A7", "A9", "A10"].contains($0.activity) })
        #expect(!items.contains { $0.line.trimmingCharacters(in: .whitespaces).isEmpty })
        #expect(!items.contains { line in script.canaries.values.contains { line.line.contains($0) } })
        // 一闪而过的通知是短暂版本，定时采集采不到。
        let flash = items.filter { $0.activity == "A2" }
        #expect(!flash.isEmpty && flash.allSatisfy { $0.short && !$0.captured })
        // 同一活动后来的版本只算新出现的行。
        let slack = items.filter { $0.activity == "A5" }
        #expect(Set(slack.map(\.line)).count == slack.count)
    }

    @Test("scenario days become window captures and a typed note after the last activity")
    func scenarioCaptures() throws {
        let s = try Self.scenario(Self.sample)
        let day = try #require(MemoryEvaluation.dayDate("2026-10-05"))
        let captures = NewMemorySuite.captures(for: s.days[0], on: day)
        // 09:30–10:30 每 5 分钟 12 次；13:30–14:00 6 次；笔记 2 次。
        #expect(captures.count == 20)
        let note = captures.filter { $0.batch.surfaces[0].appName == "备忘录" }
        #expect(note.count == 2)
        #expect(note[0].batch.wallTime == day.addingTimeInterval(21 * 3600))
        #expect(note[0].batch.trigger.kind == .typingPause)
        let first = captures[0].batch.surfaces[0]
        #expect(first.windowTitle == "实现 Lumen 的离线同步" && first.bundleId == "com.apple.dt.Xcode")
    }

    @Test("the new timeline round trip keeps every segment")
    func timelineRoundTrip() async throws {
        let scenarios = try MemoryEvaluation.load(repository.appendingPathComponent("eval/memory/scenarios.json"))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-tl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let metrics = await NewMemorySuite.timelineFidelity(scenarios, scratch: scratch)
        let fidelity = try #require(metrics.first { $0.id == "memory.timeline.fidelity" })
        #expect(fidelity.denominator ?? 0 > 0)
        #expect(fidelity.value == 1)
        #expect(metrics.first { $0.id == "memory.timeline.order" }?.value == 1)
    }

    @Test("the retrieval corpus survives the main database round trip")
    func corpusRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-corpus-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = try await SyntheticCorpus.build(
            corpus: fixtures.appendingPathComponent("synthetic-memory.json"), questions: fixtures.appendingPathComponent("synthetic-qa.json"),
            at: root.appendingPathComponent("a", isDirectory: true)
        )
        // 题目引用的片段在导出的目录里都找得到（否则 build 抛错）。
        let new = try await SyntheticCorpus.build(
            corpus: fixtures.appendingPathComponent("synthetic-memory.json"), questions: fixtures.appendingPathComponent("synthetic-qa.json"),
            at: root.appendingPathComponent("b", isDirectory: true),
            transform: { written, tz in try await NewPipelineCorpus.roundTrip(written, work: root.appendingPathComponent("rt"), timeZone: tz) }
        )
        #expect(new.root.lastPathComponent == "memory")
        #expect(new.catalog.units.count == legacy.catalog.units.count)
        #expect(new.retrievalDataset.items.count == legacy.retrievalDataset.items.count)
        #expect(new.groundTruth.items.count == legacy.groundTruth.items.count)
    }

    /// 管线测试：场景 → 感知数据 → 主数据库 → planner 安排的运行（脚本化假执行器）→ 评分。没有任何模型。
    @Test("a scripted executor drives a scenario through the new pipeline")
    func scriptedScenario() async throws {
        let s = try Self.scenario(Self.sample)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-new-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let factory: @Sendable () throws -> any AgentExecutor = {
            ScriptedExecutor(principalName: "tester") { round, previous in
                switch round {
                case 0:
                    return .calls([.init("search_observations", argumentsJSON: #"{"keywords":"CloudKit"}"#)])
                case 1:
                    guard let match = previous.first?.text.firstMatch(of: #/o:([0-9A-Za-z-]+)/#) else { return .finish("没有找到") }
                    let ref = "o:\(match.output.1)"
                    return .calls([
                        .init("upsert_activity", argumentsJSON: """
                            {"start":"2026-10-05 09:30:00","end":"2026-10-05 10:30:00","title":"实现 Lumen 的离线同步","privacy_level":1,"evidence":["\(ref)"]}
                            """),
                        .init("create_memory", argumentsJSON: """
                            {"category":"work","section":"Lumen","text":"Lumen 决定放弃 CloudKit","privacy_level":1,"evidence":["\(ref)"]}
                            """),
                    ])
                default:
                    return .finish("完成")
                }
            }
        }
        let run = try await NewMemorySuite.runScenario(s, makeExecutor: factory, cloud: false, incrementalSpan: nil, work: work, log: { _ in })
        #expect(run.runs.count >= 2)                       // 至少一次增量与一次日终
        #expect(run.runs.contains { $0.mode == "day_close" })
        #expect(run.runs.allSatisfy { $0.status == "completed" })
        #expect(run.evaluation.factsFound == 1)            // CloudKit
        #expect(run.evaluation.forbiddenHits == 0)
        #expect(run.links.total >= 2 && run.links.withEvidence == run.links.total)
        #expect(run.export.total == 1 && run.export.matched == 1)
        #expect(run.segments.total == 2)
    }
}
