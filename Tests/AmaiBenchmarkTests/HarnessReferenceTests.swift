import AmaiAgent
import AmaiCore
import AmaiQAEval
import Foundation
import Testing
@testable import AmaiBenchmark

// 参照测试：证明"取数层的改造没有改变数字"。
//
// `Fixtures/harness-reference/` 下的三个文件是在被测系统接口（`SystemUnderTest`）引入**之前**、harness 仍直接调用产品类型时，
// 由本文件的 `ReferenceBuilder` 生成并提交的。测试在现在的代码上重新生成同一份文档，逐值比较。
//
// 文档里有什么：三段确定性的运行（小场景按构造入库 + 脚本化的记忆生成 + 脚本化的问答；同一个小场景走正式采集器；
// 两个按构造入库的压力实验），每段的全部测量（数值、分子分母、n、区间、分组、数据集、Ground Truth、条件字符串、说明）、
// 漏斗、混淆矩阵、失败案例、压力曲线，以及 `ScenarioRun` 里每一样证据（批次、感知数据、概览、检索、活动、记忆、证据链、
// 工具调用的转录、助手看到的记忆块）。
//
// 文档里没有什么（见 docs/benchmark.md §7.5）：实测的耗时与资源读数（只保留测量的键、n、条件字符串）；
// 随机的标识（感知数据的 UUID 换成按批次顺序的别名，其余 UUID 抹掉）；真实模型的输出；E11 的分类（另有等价性测试）。
//
// 重新生成（只在评分或场景**有意**改变时）：`AMAI_BENCH_RECORD_REFERENCE=1 swift test --build-system native --filter HarnessReference`。

private let referenceRepository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let referenceFixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures", isDirectory: true)

/// 固定回答的假模型：作答与 Judge 各一个。
private final class FixedChatModel: ChatModel, @unchecked Sendable {
    let identifier: String
    let sendsDataOffDevice = false
    let supportsImages = false
    let supportsTools = false
    let reply: String

    init(identifier: String, reply: String) {
        self.identifier = identifier
        self.reply = reply
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let reply = reply
        return AsyncThrowingStream { continuation in
            continuation.yield(.text(reply))
            continuation.yield(.finished(ChatUsage()))
            continuation.finish()
        }
    }
}

enum ReferenceBuilder {
    typealias JSON = [String: Any]

    /// 实测值（耗时、资源）：只比较测量的结构，不比较数值。
    static let timedItems: Set<EvalItem> = [.compute, .energy, .latency]

    /// 参照录下之后新增的指标（按进程分列的资源、包含重试的模型用量）：参照里没有，这里不比较；
    /// 它们自己的测试在 `SUTInterfaceTests`。已有指标的测量一条都不能少、不能变。
    static let addedAfterReference: Set<String> = [
        MetricCatalog.processCpuSeconds.id, MetricCatalog.processMemoryAverage.id, MetricCatalog.processMemoryPeak.id, MetricCatalog.processExtraPower.id,
        MetricCatalog.totalInputTokens.id, MetricCatalog.totalOutputTokens.id, MetricCatalog.totalModelCalls.id, MetricCatalog.generationRetries.id,
    ]

    static func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-reference-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    static func options(scenarios: Set<String>? = nil) -> BenchOptions {
        var o = BenchOptions(repository: referenceRepository, runDirectory: temporary("run"))
        o.scenarios = scenarios
        return o
    }

    /// 脚本化的记忆生成：读概览与检索，按概览里的块写一条活动与几条记忆（助手读得到的分区、读不到的分区、一条旧值），
    /// 再建一份人物档案并关联记忆、撤下旧值。被校验拒绝的写入也在其中。
    static func scriptedExecutor() -> ScriptedExecutor {
        final class Refs: @unchecked Sendable { var orion = "" }
        let refs = Refs()
        return ScriptedExecutor(principalName: "claude-code", sendsDataOffDevice: true, usagePerRound: ChatUsage(inputTokens: 1200, outputTokens: 80)) { round, previous in
            switch round {
            case 0:
                return .calls([.init("get_perception_overview", argumentsJSON: #"{"from":"2026-11-20 09:00:00","to":"2026-11-20 09:05:00"}"#)])
            case 1:
                let text = previous.first?.text ?? ""
                func ref(_ needle: String) -> String? {
                    guard let line = text.split(separator: "\n").first(where: { $0.contains(needle) }), let match = line.firstMatch(of: #/b:(\d+)/#) else { return nil }
                    return "b:\(match.output.1)"
                }
                guard let atlas = ref("评审 Atlas"), let orion = ref("12 月 19"), let old = ref("12 月 12") else { return .finish("概览里没有找到") }
                refs.orion = orion
                return .calls([
                    .init("search_observations", argumentsJSON: #"{"keywords":"Orion 发布日"}"#),
                    .init("upsert_activity", argumentsJSON: """
                        {"start":"2026-11-20 09:00:00","end":"2026-11-20 09:04:00","title":"和林晓确认评审安排","summary":"林晓约在周四下午三点评审 Atlas 的方案","privacy_level":1,"evidence":["\(atlas)"]}
                        """),
                    .init("create_memory", argumentsJSON: """
                        {"category":"work","section":"Orion","text":"Orion 的发布日推迟到 12 月 19 日","privacy_level":1,"evidence":["\(orion)"]}
                        """),
                    .init("create_memory", argumentsJSON: """
                        {"category":"work","section":"Orion","text":"Orion 的发布日定在 12 月 12 日","privacy_level":1,"evidence":["\(old)"]}
                        """),
                    .init("create_memory", argumentsJSON: """
                        {"category":"social","section":"约定","text":"林晓约定周四下午三点评审 Atlas 的同步方案","privacy_level":1,"evidence":["\(atlas)"]}
                        """),
                    // 校验会拒绝的一次写入（没有证据）：被拒写入的计数与原因也在参照里。
                    .init("create_memory", argumentsJSON: #"{"category":"work","section":"Orion","text":"没有证据的一条","privacy_level":1,"evidence":[]}"#),
                ])
            case 2:
                func memory(_ index: Int) -> String? {
                    guard previous.count > index, let match = previous[index].text.firstMatch(of: #/\[(m-[0-9a-f]+)\]/#) else { return nil }
                    return String(match.output.1)
                }
                var calls: [ScriptedExecutor.Call] = []
                if let social = memory(4) {
                    calls.append(.init("create_person", argumentsJSON: """
                        {"name":"林晓","relationship":"同事","connection":"interaction","privacy_level":1,"memories":["\(social)"]}
                        """))
                }
                if let old = memory(3) {
                    calls.append(.init("retire_memory", argumentsJSON: #"{"id":"\#(old)","evidence":["\#(refs.orion)"]}"#))
                }
                return calls.isEmpty ? .finish("没有要补的") : .calls(calls)
            default:
                return .finish("完成")
            }
        }
    }

    static func build() async throws -> [String: String] {
        var sections: [String: String] = [:]
        for (name, make) in [("tiny-direct", { try await tinyDirect() }), ("tiny-perception", tinyPerception), ("stress-direct", stressDirect)] as [(String, () async throws -> String)] {
            let started = Date()
            sections[name] = try await make()
            print("参照 \(name)：\(String(format: "%.1f", Date().timeIntervalSince(started))) 秒")
        }
        return sections
    }

    // MARK: - 三段运行

    /// 小场景按构造入库 → 脚本化的记忆生成 → 脚本化的问答 → 十五个评价项。
    /// - Parameter wrap: 把进程内驱动包一层再用（`SUTInterfaceTests` 用它让每个值都经过一次 JSON 往返）。
    static func tinyDirect(wrap: (@Sendable (InProcessDriver) -> any SUTDriver)? = nil) async throws -> String {
        let work = temporary("direct")
        defer { try? FileManager.default.removeItem(at: work) }
        var o = RunOptions()
        o.mode = "direct"
        o.engine = .claudeCode(model: "scripted")
        o.executorOverride = { scriptedExecutor() }
        var qa = QAOptions(answer: .claude("scripted"), judge: .claude("scripted"))
        qa.chatOverride = { judge in
            judge ? FixedChatModel(identifier: "fake:judge", reply: #"{"verdict": "correct", "abstained": false, "unsupported_claims": [], "rationale": "r"}"#)
                : FixedChatModel(identifier: "fake:answer", reply: "Orion 的发布日是 12 月 19 日。")
        }
        o.qa = qa
        if let wrap {
            var inner = InProcessDriver()
            inner.executorOverride = o.executorOverride
            inner.chatOverride = { FixedChatModel(identifier: "fake:answer", reply: "Orion 的发布日是 12 月 19 日。") }
            o.driver = wrap(inner)
        }
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: o, work: work)
        var options = options()
        options.qa = qa
        options.driver = o.driver
        let ctx = EvalContext(runs: [run], options: options)
        defer { options.cleanup() }
        await Bench.evaluate(ctx, includeStress: false)
        return try document(ctx, runs: [run])
    }

    /// 同一个小场景走正式的采集器与 Apple Vision。
    static func tinyPerception() async throws -> String {
        let work = temporary("perception")
        defer { try? FileManager.default.removeItem(at: work) }
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: RunOptions(), work: work)
        var options = options()
        // 访问矩阵与误脱敏集已经在上一段里；这里只看感知一侧经过入库之后的各项。
        options.items = [.capture, .retention, .accessibility, .attribution, .storage, .latency, .compute, .energy]
        let ctx = EvalContext(runs: [run], options: options)
        defer { options.cleanup() }
        await Bench.evaluate(ctx, includeStress: false)
        return try document(ctx, runs: [run])
    }

    /// 两个按构造入库的压力实验（结果完全确定）。
    static func stressDirect() async throws -> String {
        var options = options(scenarios: ["similar-text", "low-info-dwell"])
        options.items = [.accessibility, .attribution, .storage]
        let ctx = EvalContext(runs: [], options: options)
        defer { options.cleanup() }
        await StressSuite.runAll(ctx)
        return try document(ctx, runs: [])
    }

    // MARK: - 文档

    static func encode<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: BenchmarkFiles.encoder().encode(value))
    }

    static func document(_ ctx: EvalContext, runs: [ScenarioRun]) throws -> String {
        var measurements: [JSON] = []
        // 「（子进程）」这一条只在评测进程的子进程 CPU 超过 0.5 秒时才出现，而那个读数是整个进程共用的
        //（并行运行的别的测试启动的子进程也算）：它出现与否不取决于被测的这次运行，不放进参照。
        for m in ctx.measurements where !addedAfterReference.contains(m.metric) && m.variant?.hasSuffix("（子进程）") != true {
            guard var object = try encode(m) as? JSON else { continue }
            object["key"] = m.key
            let item = MetricCatalog.spec(m.metric)?.item
            // 整屏渲染样本只经过 Apple Vision，不经过被测系统：不在参照里比较数值。
            if item.map(timedItems.contains) == true || m.datasets == ["ocr-samples"] || volatile(m) {
                for key in ["value", "numerator", "denominator", "interval", "distribution", "samples", "sd", "note"] { object[key] = nil }
                object["breakdowns"] = (object["breakdowns"] as? [JSON])?.map { ["by": $0["by"] ?? ""] }
                object["masked"] = true
            }
            measurements.append(object)
        }
        var document: JSON = [
            "measurements": measurements,
            "failures": try encode(ctx.failures),
            "confusions": try encode(ctx.confusions),
            "stress": try encode(ctx.stress),
            "funnels": try encode(runs.map { FunnelTable.build($0, traces: ctx.traces($0)) }),
            "datasets": ctx.datasets.map(dataset),
            "notes": ctx.notes,
            "errors": ctx.errors,
        ]
        var aliases: [String: String] = [:]
        document["runs"] = runs.map { evidence($0, aliases: &aliases) }
        let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return normalize(String(decoding: data, as: UTF8.self), aliases: aliases)
    }

    /// 数值取决于文件系统与 SQLite 的落盘时机的测量（整个目录的字节数、全文索引的页数）。
    static func volatile(_ m: AmaiBenchmark.Measurement) -> Bool {
        m.metric == MetricCatalog.storageGrowth.id && (m.variant == nil || m.variant == "全文索引" || m.variant == "原始缓冲")
    }

    /// 访问矩阵与 E11 的 `path` 与 `sha256` 在数据集导出为 JSON 之后按预期变化（docs/benchmark.md §7.5），不在参照里。
    static func dataset(_ d: BenchDataset) -> JSON {
        var object: JSON = ["id": d.id, "kind": d.kind, "title": d.title, "facts": d.facts ?? -1, "mode": d.mode ?? ""]
        if !["access-matrix", "e11-privacy-dev"].contains(d.id) {
            object["path"] = d.path
            object["sha256"] = d.sha256
        }
        return object
    }

    static func seconds(_ date: Date) -> Double { date.timeIntervalSince1970 }

    static func evidence(_ run: ScenarioRun, aliases: inout [String: String]) -> JSON {
        // 感知数据的标识是随机的 UUID：按批次与面的顺序起别名。
        for (b, batch) in run.trace.batches.enumerated() {
            for (s, surface) in batch.surfaces.enumerated() { aliases[surface.observationId.uppercased()] = "obs-\(run.mode)-\(b)-\(s)" }
        }
        var out: JSON = ["dataset": run.datasetId, "mode": run.mode, "notes": run.notes, "contentSeconds": run.contentSeconds]
        out["batches"] = run.trace.batches.map { b -> JSON in
            [
                "time": seconds(b.time), "trigger": b.trigger, "skipReason": b.skipReason ?? NSNull(),
                "surfaces": b.surfaces.map { s -> JSON in
                    [
                        "observation": s.observationId, "windowId": s.windowId.map { Int($0) } ?? -1, "scope": s.scope, "app": s.app ?? NSNull(), "bundleId": s.bundleId ?? NSNull(),
                        "title": s.title ?? NSNull(), "focused": s.focused, "displayId": s.displayId.map { Int($0) } ?? -1, "ocrState": s.ocrState, "ocrLines": s.ocrLines,
                        "axState": s.axState, "axNodes": s.axNodes.map { "\($0.role)|\($0.text)|\($0.focused)" },
                    ]
                },
            ]
        }
        out["ticks"] = run.trace.ticks.map { "\(seconds($0.time))|\($0.trigger)|\($0.outcome)" }
        let bridge = run.trace.bridge
        out["bridge"] = [
            "batches": bridge.batches, "observations": bridge.observations, "newBlocks": bridge.newBlocks, "redactions": bridge.redactions, "withheldTexts": bridge.withheldTexts,
            "truncatedAXContents": bridge.truncatedAXContents, "duplicates": bridge.duplicates, "tombstoned": bridge.tombstoned, "deferredObservations": bridge.deferredObservations,
        ]
        out["windowStats"] = String(describing: run.trace.windowStats)
        out["triggerSignals"] = run.trace.triggerSignals
        out["accessibilityReads"] = run.trace.accessibilityReads
        out["deferred"] = [run.trace.deferredCompleted, run.trace.deferredFailed]
        func alias(_ id: String) -> String { aliases[id.uppercased()] ?? id }
        out["observations"] = run.observations.values.sorted { ($0.time, alias($0.id)) < ($1.time, alias($1.id)) }.map { o -> JSON in
            [
                "id": o.id, "time": seconds(o.time), "windowId": o.windowId.map { Int($0) } ?? -1, "app": o.app ?? NSNull(), "bundleId": o.bundleId ?? NSNull(), "title": o.title ?? NSNull(),
                "focused": o.focused, "ocr": o.ocr, "ax": o.ax.map { "\($0.role ?? "-")|\($0.text)" }, "redactions": o.redactions, "blocks": o.blocks.map { "\($0.id)|\($0.text)" },
            ]
        }
        out["overviews"] = run.overviews.map { v -> JSON in
            [
                "span": v.span, "from": seconds(v.from), "to": seconds(v.to), "budget": v.budget, "rendered": v.rendered,
                "excerpts": v.excerpts.map { "\($0.observationId)|\($0.app ?? "-")|\($0.title ?? "-")|\($0.isDraft)|\($0.background)|\($0.text)" },
                "listed": v.listedObservations.map { id in aliases.first { $0.key.hasPrefix(id.uppercased()) }?.value ?? id }.sorted(), "characters": v.excerptCharactersByApp, "seconds": v.secondsByApp,
            ]
        }
        out["searches"] = run.searches.map { s -> JSON in
            [
                "question": s.question, "query": s.query, "hits": s.hits.map { "\($0.id)|\($0.relevant)" }, "hitContents": s.hitContents,
                "relevantContents": s.relevantContents.sorted(), "relevantTotal": s.relevantTotal,
            ]
        }
        if let s = run.statistics {
            out["statistics"] = ["blocks": s.blocks, "blockBytes": Int(s.blockBytes), "axBlockBytes": Int(s.axBlockBytes), "imageBytes": Int(s.imageBytes), "unclassifiedBlocks": s.unclassifiedBlocks]
        }
        out["resourceStages"] = run.resources.map(\.stage)
        if let g = run.generation {
            func items(_ list: [GenerationArtifacts.EvidenceItem]) -> [String] { list.map { "\($0.app ?? "-")|\($0.title ?? "-")|\($0.text)" } }
            var generation: JSON = ["engine": g.engine]
            generation["runs"] = g.runs.map { r -> JSON in
                [
                    "label": r.label, "mode": r.mode, "status": r.status, "failure": r.failure ?? NSNull(), "steps": r.steps, "toolCalls": r.toolCalls, "invalidToolCalls": r.invalidToolCalls,
                    "inputTokens": r.inputTokens, "cachedInputTokens": r.cachedInputTokens, "outputTokens": r.outputTokens, "writesAccepted": r.writesAccepted,
                    "writesRejected": r.writesRejected, "rejectReasons": r.rejectReasons, "error": r.error ?? NSNull(),
                ]
            }
            generation["toolCalls"] = g.toolCalls.map { c -> JSON in ["run": c.run, "tool": c.tool, "arguments": c.arguments, "text": c.text, "isError": c.isError] }
            generation["activities"] = g.activities.map { a -> JSON in
                [
                    "day": a.record.day, "start": seconds(a.record.start), "end": seconds(a.record.end), "title": a.record.title, "summary": a.record.summary, "category": a.record.category,
                    "apps": a.record.apps, "origin": a.record.origin, "evidence": items(a.evidence), "hasValidEvidence": a.hasValidEvidence,
                ]
            }
            generation["memories"] = g.memories.map { m -> JSON in
                [
                    "category": m.record.category, "section": m.record.section ?? NSNull(), "text": m.record.text, "origin": m.record.origin, "status": m.record.status.rawValue,
                    "evidence": items(m.evidence), "hasValidEvidence": m.hasValidEvidence, "people": m.people,
                ]
            }
            generation["retired"] = g.retired.map { "\($0.category)|\($0.section ?? "-")|\($0.text)|\($0.status.rawValue)" }
            generation["people"] = g.people.map(\.displayName).sorted()
            if let c = g.classification {
                generation["classification"] = [c.requests, c.failed, c.inputTokens, c.cachedInputTokens, c.outputTokens, c.unclassifiedBlocks]
            }
            out["generation"] = generation
        }
        if let qa = run.qa {
            func answer(_ a: QAAnswer?) -> Any {
                guard let a else { return NSNull() }
                return [
                    "item": a.item, "answer": a.answer, "error": a.error ?? NSNull(), "sources": a.sources, "memoryShown": a.memoryShown,
                    "recalledEvidence": a.recalledEvidence, "sourceMatchedEvidence": a.sourceMatchedEvidence,
                ] as JSON
            }
            func judgment(_ j: QAJudgment?) -> Any {
                guard let j else { return NSNull() }
                return ["verdict": j.verdict?.rawValue ?? NSNull(), "abstained": j.abstained ?? NSNull(), "unsupported": j.unsupportedClaims, "error": j.error ?? NSNull(), "judge": j.judge] as JSON
            }
            out["qa"] = [
                "answerer": qa.answerer, "judge": qa.judge, "notes": qa.notes,
                "items": qa.items.map { i -> JSON in
                    ["question": i.question.id, "with": answer(i.withAmai), "withJudgment": judgment(i.withJudgment), "without": answer(i.without), "withoutJudgment": judgment(i.withoutJudgment)]
                },
            ] as JSON
        }
        return out
    }

    /// 把随机的标识换掉：感知数据的完整标识与短标识换成别名，其余 UUID 抹成 `<uuid>`。
    static func normalize(_ text: String, aliases: [String: String]) -> String {
        var out = text
        for (id, alias) in aliases {
            out = out.replacingOccurrences(of: id, with: alias, options: .caseInsensitive)
        }
        // 短标识：感知数据标识的前缀（不少于 8 个十六进制字符）。
        let short = try! NSRegularExpression(pattern: "(?<![0-9A-Za-z-])[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f-]{0,27})?(?![0-9A-Za-z-])")
        let ns = out as NSString
        var result = ""
        var cursor = 0
        for match in short.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
            let token = ns.substring(with: match.range).uppercased()
            guard let hit = aliases.first(where: { $0.key.hasPrefix(token) }) else { continue }
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)) + hit.value
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        let uuid = try! NSRegularExpression(pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")
        result = uuid.stringByReplacingMatches(in: result, range: NSRange(location: 0, length: (result as NSString).length), withTemplate: "<uuid>")
        // 记忆、活动、人物的短标识（`m-0e8c5442` 这样的写法）。
        let shortDerived = try! NSRegularExpression(pattern: "(?<![0-9A-Za-z])([map])-[0-9a-f]{8}(?![0-9A-Za-z])")
        return shortDerived.stringByReplacingMatches(in: result, range: NSRange(location: 0, length: (result as NSString).length), withTemplate: "$1-<id>")
    }
}

@Suite("Harness reference: the driver interface did not change any number", .serialized)
struct HarnessReferenceTests {
    static let directory = referenceFixtures.appendingPathComponent("harness-reference", isDirectory: true)

    /// 与参照文件逐行比较；不同时报告第一处差别的上下文。
    static func expectEqual(_ section: String, _ text: String) throws {
        let old = try String(decoding: Data(contentsOf: directory.appendingPathComponent("\(section).json")), as: UTF8.self)
        let new = text + "\n"
        if old == new { return }
        let a = old.split(separator: "\n", omittingEmptySubsequences: false), b = new.split(separator: "\n", omittingEmptySubsequences: false)
        let first = zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(a.count, b.count)
        let context = { (lines: [Substring]) in lines[max(0, first - 3)..<min(lines.count, first + 4)].joined(separator: "\n") }
        Issue.record("「\(section)」与参照不同（第 \(first + 1) 行起；参照 \(a.count) 行，现在 \(b.count) 行）\n—— 参照 ——\n\(context(a))\n—— 现在 ——\n\(context(b))")
    }

    @Test("measurements and evidence equal the reference recorded before the system-under-test interface existed")
    func reference() async throws {
        let actual = try await ReferenceBuilder.build()
        if ProcessInfo.processInfo.environment["AMAI_BENCH_RECORD_REFERENCE"] == "1" {
            let target = ProcessInfo.processInfo.environment["AMAI_BENCH_REFERENCE_OUT"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.directory
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            for (section, text) in actual { try Data((text + "\n").utf8).write(to: target.appendingPathComponent("\(section).json")) }
            return
        }
        for section in actual.keys.sorted() { try Self.expectEqual(section, actual[section] ?? "") }
    }
}
