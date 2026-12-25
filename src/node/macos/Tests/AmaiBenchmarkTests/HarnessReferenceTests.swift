import AmaiCore
import Foundation
import Testing
@testable import AmaiBenchmark

// 参照测试：证明"取数层的改造没有改变数字"。
//
// `Fixtures/harness-reference/` 下的文件是在被测系统接口（`SystemUnderTest`）引入**之前**、harness 仍直接调用产品类型时，
// 由本文件的 `ReferenceBuilder` 生成并提交的（进程内的 Swift 后端）。Swift 后端删除之后，同样的运行改经 Hub 驱动
//（amai-hub 的测试构建），重新生成同一份文档，逐值比较。
//
// 文档里有什么：每段运行的全部测量（数值、分子分母、n、区间、分组、数据集、Ground Truth、条件字符串、说明）、漏斗、混淆矩阵、
// 失败案例、压力曲线，以及 `ScenarioRun` 里每一样证据（批次、感知数据、概览、检索、活动、记忆、证据链、工具调用的转录、
// 助手看到的记忆块）。
//
// 文档里没有什么（见 docs/benchmark.md §7.5）：实测的耗时与资源读数（只保留测量的键、n、条件字符串）；
// 随机的标识（感知数据的 UUID 换成按批次顺序的别名，其余 UUID 抹掉）；真实模型的输出；E11 的分类（另有等价性测试）。
//
// 现在经 Hub 比较的三段：同一个小场景走正式采集器（`tiny-perception`，逐字比较）、两个按构造入库的压力实验（`stress-direct`，
// 逐字比较；另由 `StressWorkerTests` 在子进程里比较一次）、小场景按构造入库（`tiny-direct`，只比较与记忆生成和问答无关的部分）。
// `tiny-direct` 录制时的脚本化记忆生成与固定回答只在进程内存在，Hub 测试构建里的假引擎（BenchScript）与假作答是另一份脚本，
// 写下的东西不同：取决于它们的测量（记忆、事实性、一致性、问答、模型用量，以及活动 / 记忆一级的归属）与证据（generation、qa）
// 不在这里比较，它们经 Hub 的检查在 `HubModelItemsTests`（与进程内录下的值比较）与 `ScoringTests`。
//
// 文件不再重录：录它们的进程内实现已经删除。有意改变评分或场景之后，按 docs/benchmark.md 处理基线，并删去或替换这里的比较。

private let referenceRepository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let referenceFixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures", isDirectory: true)

enum ReferenceBuilder {
    typealias JSON = [String: Any]

    /// 实测值（耗时、资源）：只比较测量的结构，不比较数值。
    static let timedItems: Set<EvalItem> = [.compute, .energy, .latency]

    /// 参照录下之后新增的指标（按进程分列的资源、包含重试的模型用量、外部 Agent 问答）：参照里没有，这里不比较；
    /// 它们自己的测试在 `SUTInterfaceTests`。已有指标的测量一条都不能少、不能变。
    static let addedAfterReference: Set<String> = Set([
        MetricCatalog.processCpuSeconds.id, MetricCatalog.processMemoryAverage.id, MetricCatalog.processMemoryPeak.id, MetricCatalog.processExtraPower.id,
        MetricCatalog.totalInputTokens.id, MetricCatalog.totalOutputTokens.id, MetricCatalog.totalModelCalls.id, MetricCatalog.generationRetries.id,
        // 对外 MCP 的首次与再次读取（2026-12-25，docs/benchmark.md §7.12）；测试在 `MCPLatencyTests`。
        MetricCatalog.mcpFirstCall.id, MetricCatalog.mcpRepeatCall.id, MetricCatalog.classificationCoverage.id, MetricCatalog.onDemandCompletion.id,
        MetricCatalog.mcpModelCalls.id,
    ]).union(MetricCatalog.specs(for: .agentQA).map(\.id))

    static func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-reference-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    static func options(scenarios: Set<String>? = nil) -> BenchOptions {
        var o = BenchOptions(repository: referenceRepository, runDirectory: temporary("run"))
        o.scenarios = scenarios
        return o
    }

    /// 小场景按构造入库 → Hub 测试构建里的假引擎（BenchScript）做记忆生成 → 假作答与固定 Judge 的问答 → 各评价项（含访问矩阵；外部 Agent 问答没有配置，记为未测）。
    static func tinyDirect(driver: any SUTDriver) async throws -> String {
        let work = temporary("direct")
        defer { try? FileManager.default.removeItem(at: work) }
        var o = RunOptions()
        o.mode = "direct"
        o.engine = .claudeCode(model: "scripted")
        o.readClassification = false
        o.driver = driver
        var qa = QAOptions(answer: .claude("scripted"), judge: .claude("scripted"))
        qa.chatOverride = { judge in judge ? FixedJudge() as any ChatModel : ScriptedAnswerModel() }
        o.qa = qa
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: o, work: work)
        var options = options()
        options.qa = qa
        options.driver = driver
        let ctx = EvalContext(runs: [run], options: options)
        defer { options.cleanup() }
        await Bench.evaluate(ctx, includeStress: false)
        await run.sut.destroyStore()
        #expect(ctx.errors.isEmpty, "\(ctx.errors)")
        return try document(ctx, runs: [run])
    }

    /// 同一个小场景走正式的采集器与 Apple Vision。
    static func tinyPerception(driver: any SUTDriver) async throws -> String {
        let work = temporary("perception")
        defer { try? FileManager.default.removeItem(at: work) }
        var o = RunOptions()
        o.driver = driver
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: o, work: work)
        var options = options()
        options.driver = driver
        // 访问矩阵与误脱敏集在原来的上一段（tiny-direct）里；这里只看感知一侧经过入库之后的各项。
        options.items = [.capture, .retention, .accessibility, .attribution, .storage, .latency, .compute, .energy]
        let ctx = EvalContext(runs: [run], options: options)
        defer { options.cleanup() }
        await Bench.evaluate(ctx, includeStress: false)
        await run.sut.destroyStore()
        return try document(ctx, runs: [run])
    }

    /// 两个按构造入库的压力实验（结果完全确定）。
    static func stressDirect(driver: any SUTDriver) async throws -> String {
        var options = options(scenarios: ["similar-text", "low-info-dwell"])
        options.driver = driver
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

    /// 参照录下之后有意改动的文字：比较之前先在参照上替换。每一条都写明原因。
    static let intendedChanges: [(old: String, new: String)] = [
        // 本机模型（mlx）的记忆生成引擎随 Swift 后端移除，"没有选择引擎"的说明不再提它。
        ("没有选择记忆生成引擎（--engine claude|mlx）", "没有选择记忆生成引擎（--engine claude）"),
    ]

    /// 与参照文件逐行比较；不同时报告第一处差别的上下文。
    static func expectEqual(_ section: String, _ text: String) throws {
        var old = try String(decoding: Data(contentsOf: directory.appendingPathComponent("\(section).json")), as: UTF8.self)
        for change in intendedChanges { old = old.replacingOccurrences(of: change.old, with: change.new) }
        let new = text + "\n"
        if old == new { return }
        let a = old.split(separator: "\n", omittingEmptySubsequences: false), b = new.split(separator: "\n", omittingEmptySubsequences: false)
        let first = zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(a.count, b.count)
        let context = { (lines: [Substring]) in lines[max(0, first - 3)..<min(lines.count, first + 4)].joined(separator: "\n") }
        // 整份文档写到临时目录，便于与参照逐行 diff。
        let written = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bench-reference-\(section)-\(UUID().uuidString).json")
        try? Data(new.utf8).write(to: written)
        Issue.record("「\(section)」与参照不同（第 \(first + 1) 行起；参照 \(a.count) 行，现在 \(b.count) 行；现在的文档：\(written.path)）\n—— 参照 ——\n\(context(a))\n—— 现在 ——\n\(context(b))")
    }

    @Test(
        "the real capturer through the Hub gives the measurements and evidence recorded in process before the interface existed",
        .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub")
    )
    func perception() async throws {
        let driver = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        try Self.expectEqual("tiny-perception", try await ReferenceBuilder.tinyPerception(driver: driver))
    }

    /// `tiny-direct` 里取决于记忆生成与问答写下了什么的部分（见文件开头）。
    static func dependsOnGeneration(_ key: String) -> Bool {
        let metric = key.split(separator: "[").first.map(String.init) ?? key
        if let item = MetricCatalog.spec(metric)?.item, [.memory, .factuality, .consistency, .qa, .model].contains(item) { return true }
        let derivedAttribution = ["person", "project", "actor", "state"].map { "correctness.attribution.\($0)" }
        return derivedAttribution.contains(metric) || key.contains("阶段=活动记录") || key.contains("阶段=记忆")
    }

    /// 参照录下之后新增的测量与数据集（类别矩阵，2026-12-24）：参照里没有，不比较；`HubSUTTests.accessMatrix` 测它。
    static let addedSince = (measurement: "correctness.privacy.unauthorized_access[类别]", dataset: "category-matrix")

    /// 文档里与记忆生成、问答无关的部分：测量（按键）、数据集、说明、错误、存入与概览一级的混淆矩阵、运行的感知一侧证据。
    static func modelIndependent(_ text: String) throws -> [String: Any] {
        let document = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        var out: [String: Any] = [:]
        for case let m as [String: Any] in document["measurements"] as? [Any] ?? [] {
            guard let key = m["key"] as? String, !dependsOnGeneration(key), key != addedSince.measurement else { continue }
            out["measurement \(key)"] = m
        }
        for key in ["notes", "errors", "stress"] { out[key] = document[key] }
        out["datasets"] = (document["datasets"] as? [[String: Any]] ?? []).filter { $0["id"] as? String != addedSince.dataset }
        out["confusions"] = (document["confusions"] as? [[String: Any]] ?? []).filter { ($0["id"] as? String).map { !$0.hasPrefix("memory.") } ?? true }
        out["runs"] = (document["runs"] as? [[String: Any]] ?? []).map { $0.filter { !["generation", "qa"].contains($0.key) } }
        return out
    }

    @Test(
        "the constructed scenario through the Hub gives the recorded measurements and evidence wherever generation and QA play no part",
        .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub")
    )
    func direct() async throws {
        var reference = try String(decoding: Data(contentsOf: Self.directory.appendingPathComponent("tiny-direct.json")), as: UTF8.self)
        for change in Self.intendedChanges { reference = reference.replacingOccurrences(of: change.old, with: change.new) }
        let expected = try Self.modelIndependent(reference)
        let actual = try Self.modelIndependent(try await ReferenceBuilder.tinyDirect(driver: try HubModelItemsTests.hubDriver()))
        // 访问矩阵、误脱敏集、存储、入库与概览的归属、可达性都在比较之内。
        #expect(expected.keys.filter { $0.hasPrefix("measurement ") }.count >= 50)
        #expect(Set(actual.keys) == Set(expected.keys), "keys: \(Set(actual.keys).symmetricDifference(expected.keys).sorted())")
        for key in expected.keys.sorted() {
            let a = Golden.text(expected[key] ?? NSNull()), b = Golden.text(actual[key] ?? NSNull())
            #expect(a == b, "\(key)\n—— 参照 ——\n\(a.prefix(3000))\n—— 现在 ——\n\(b.prefix(3000))")
        }
    }

    @Test(
        "two constructed stress experiments through the Hub, in the evaluation process, give the recorded measurements",
        .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub")
    )
    func stress() async throws {
        let driver = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        try Self.expectEqual("stress-direct", try await ReferenceBuilder.stressDirect(driver: driver))
    }
}
