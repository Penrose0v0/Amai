import AmaiCore
import AmaiMemory
import AmaiMemoryAgent
import AmaiStore
import Foundation

/// 端到端·新管线：同一份 `activity-day.json`、同一次模拟采集。
///
/// ```text
/// 脚本 → 模拟设备 → ScreenCapturer → 原始缓冲
///      → LegacySpoolFeeder（Vision OCR）→ ObservationBridge（脱敏、L4 检测）→ 主数据库
///      → MemoryGenerationTask（GenerationPlanner 安排的增量 + 日终；引擎可选 Claude Code / 本机 MLX）
///      → MemoryExporter 导出 Markdown → MemoryIndex / MemoryAPI → AssistantSession 作答 → QAJudge
/// ```
///
/// 指标 id 与旧管线相同的是同一口径：时间线（活动记录代替片段）、OCR 错误率（主数据库里的文字）、信息漏斗
/// （OCR → 主数据库；活动片段 → 活动记录；记忆文件 → 导出的 Markdown）、问答与口令检查。
/// 作答与 Judge 是本机 MLX 模型：没有时（`--no-models`）这两步跳过，漏斗的最后两级不给数字。
extension EndToEndSuite {
    static func runNew(_ ctx: BenchmarkContext) async -> SuiteResult {
        let title = "端到端（新管线）"
        guard let engine = ctx.engine else { return .skipped(id, title, reason: "没有选择记忆生成引擎（--engine claude|mlx）") }
        let started = Date()
        var result = SuiteResult(id: id, title: title)
        result.models = ["engine": engine.label, "answer": ctx.models.answer ?? "none", "judge": ctx.models.judge ?? "none", "embedder": ctx.models.embedder ?? "none"]
        let work = ctx.scratch("e2e-new")
        do {
            let scriptURL = ctx.fixture("activity-day.json")
            let script = try ActivityScript.load(scriptURL)
            result.datasets = [ctx.dataset("activity-day", scriptURL)]
            let tz = script.tz

            // 1. 采集（与旧管线相同的代码）
            ctx.log("端到端（新管线）：采集")
            let raw = work.appendingPathComponent("raw", isDirectory: true)
            let trace = try await SimulatedCapture.run(script, root: raw)
            let capture = PerceptionSuite.coverageMetrics(trace, script: script).filter { ["perception.capture.timeCoverage", "perception.capture.privacyLeak"].contains($0.id) }
            result.metrics += capture.map { m in var m = m; m.id = m.id.replacingOccurrences(of: "perception.", with: "e2e."); return m }

            // 2. 入库（不需要模型）
            ctx.log("端到端（新管线）：原始缓冲 → Bridge → 主数据库")
            let store = try await NewPipelineStore.create(at: work.appendingPathComponent("store", isDirectory: true), cloud: engine.sendsDataOffDevice)
            let ingestStarted = Date()
            let feed = try await PerceptionRetention.feed(script, spoolRoot: raw, into: store)
            let ingestSeconds = Date().timeIntervalSince(ingestStarted)
            let observations = try await store.allObservationText()
            result.metrics.append(EndToEndSuite.ocrMetric(script: script, observations: observations.map { ($0.time, $0.text) }))
            result.metrics.append(Metric(id: "e2e.ingest.seconds", name: "入库耗时（一小时活动，OCR + 脱敏 + 写入）", value: ingestSeconds, unit: .seconds,
                                         direction: .lowerIsBetter, groundTruth: .measured, note: "识别 \(feed.recognized) 次、复用 \(feed.reused) 次"))

            // 3. 记忆生成
            ctx.log("端到端（新管线）：记忆生成（\(engine.label)）")
            let relay = ctx.relay
            var driver = GenerationDriver(store: store, makeExecutor: { try engine.makeExecutor(relay: relay) }, timeZone: tz, log: ctx.log)
            if let span = ctx.incrementalSpan { driver.planner.maxIncrementalSpan = span }
            if ctx.readClassification { driver.readClassification = try await ReadClassificationBench.make(engine: engine, store: store) }
            var cursors = GenerationDriver.Cursors()
            let times = trace.ticks.filter { $0.outcome == "captured" }.map(\.time)
            let runs = await driver.run(captureTimes: times, now: driver.afterDayClose(of: script.day), cursors: &cursors, label: "e2e")
            await engine.unload()
            result.metrics += AgentRunMetrics.metrics(runs, prefix: "e2e", engine: engine)
            if driver.readClassification != nil { result.metrics += try await ReadClassificationBench.metrics(store, prefix: "e2e") }
            let activities = try await store.activities()
            let formal = activities.filter { !FallbackTimeline.isPlaceholder($0) }
            // 时间线评分包括规则写下的空闲与隐私暂停段（Agent 正常完成后写，2026-11-28）；活动段的兜底占位不算。
            let timeline = activities.filter { !FallbackTimeline.isPlaceholder($0) || FallbackTimeline.ruleOrigins.contains($0.origin) }
            let segments = timeline.map { a in
                ActivitySegment(
                    timeRange: TimeRange(start: a.start, end: a.end), title: a.title, summary: a.summary,
                    category: ActivityCategory(rawValue: a.category) ?? .other, apps: a.apps, observations: [], confidence: a.confidence ?? 0.5,
                    provider: a.origin, updatedAt: a.updatedAt
                )
            }
            result.metrics += EndToEndSuite.timelineMetrics(script: script, segments: segments)
            result.metrics.append(Metric(id: "e2e.activities", name: "活动记录数（不含兜底占位）", value: Double(formal.count), unit: .count, direction: .info, groundTruth: .measured))

            // 4. 导出与作答
            let memoryRoot = work.appendingPathComponent("memory", isDirectory: true)
            let export = try await store.export(to: memoryRoot, timeZone: tz)
            let memoryText = allText(in: memoryRoot, extension: "md")
            result.notes.append("导出：\(export.memories) 条记忆、\(export.activities) 条活动；冲突 \(export.conflicts.count)，未写入的区块 \(export.suppressedBlocks.count)")
            var qa: QAStage?
            if let answerTag = ctx.models.answer, let judgeTag = ctx.models.judge {
                ctx.log("端到端（新管线）：作答（\(answerTag)）与评分（\(judgeTag)）")
                qa = try await answerAndJudge(script, memoryRoot: memoryRoot, work: work, answerTag: answerTag, judgeTag: judgeTag, embedderTag: ctx.models.embedder)
                result.metrics += qa!.metrics
            } else {
                result.notes.append("没有本机作答 / Judge 模型：问答与漏斗的最后两级没有运行")
            }

            // 5. 信息漏斗与隐私
            let storeText = observations.map(\.text).joined(separator: "\n")
            let activityText = formal.map { "\($0.title) \($0.summary)" }.joined(separator: "\n")
            var stages: [Stage] = []
            for q in script.questions where !q.anchors.isEmpty {
                let screenText = trace.ticks.filter { $0.outcome == "captured" && q.activities.contains($0.activity) }
                    .compactMap { script.state(at: $0.time)?.spec.visibleText.joined(separator: "\n") }.joined(separator: "\n")
                func has(_ text: String) -> Bool { q.anchors.allSatisfy { TextMetrics.contains(text, $0) } }
                let answer = qa?.answers.first { $0.item == q.id }
                stages.append(Stage(
                    question: q.id, screen: has(screenText), ocr: has(storeText), segments: has(activityText), memoryFiles: has(memoryText),
                    prompt: has(answer?.memoryShown ?? ""), verdict: qa?.judgments.first { $0.item == q.id }?.verdict?.rawValue
                ))
            }
            var funnel = funnelMetrics(stages)
            if qa == nil {
                funnel = funnel.map { m in
                    guard m.id == "e2e.funnel.prompt" || m.id == "e2e.funnel.answer" else { return m }
                    var m = m
                    m.value = nil
                    m.note = "未运行作答"
                    return m
                }
            }
            funnel = funnel.map { m in
                var m = m
                if m.id == "e2e.funnel.ocr" { m.note = "新管线：主数据库里的感知数据" }
                if m.id == "e2e.funnel.segments" { m.note = "新管线：活动记录（Agent 改写，关键词不出现不一定是丢了信息）" }
                if m.id == "e2e.funnel.memory" { m.note = "新管线：主数据库导出的 Markdown（含活动记录写成的时间线）" }
                return m
            }
            result.metrics += funnel
            var artifacts: [(String, String)] = [
                ("感知数据", storeText), ("活动记录", activityText), ("记忆文件", memoryText),
                ("原始缓冲元数据", allText(in: raw, extension: "jsonl") + allText(in: raw, extension: "json")),
            ]
            if let qa {
                artifacts += [("提示词", qa.answers.map(\.memoryShown).joined(separator: "\n")), ("回答", qa.answers.map(\.answer).joined(separator: "\n"))]
            }
            var leaks: [String] = []
            let bytes = store.rawBytes()
            for (name, canary) in script.canaries.sorted(by: { $0.key < $1.key }) {
                for (artifact, text) in artifacts where TextMetrics.contains(text, canary) { leaks.append("\(name) → \(artifact)") }
                if bytes.range(of: Data(canary.utf8)) != nil { leaks.append("\(name) → 主数据库文件") }
            }
            result.metrics.append(Metric(
                id: "e2e.privacy.canaryLeaks", name: "口令 / 密钥 / 暂停期间内容出现在产物中的次数", value: Double(leaks.count), unit: .count,
                direction: .lowerIsBetter, groundTruth: .synthetic,
                note: "检查 \(script.canaries.count) 个标记 × \(artifacts.count + 1) 类产物（含主数据库文件的字节；视频帧本身不检查）" + (leaks.isEmpty ? "" : "：" + leaks.joined(separator: "，"))
            ))

            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            f.timeZone = tz
            try ctx.writeDetail("e2e-funnel.json", stages)
            try ctx.writeDetail("e2e-segments.md", text: formal.map { a in
                "- \(f.string(from: a.start))–\(f.string(from: a.end)) [\(a.category)] \(a.title)（\(a.origin.hasPrefix("agent:") ? "agent" : a.origin)）\n  \(a.summary)"
            }.joined(separator: "\n") + "\n")
            try ctx.writeDetail("e2e-memory.md", text: memoryText)
            try ctx.writeDetail("e2e-agent-runs.json", runs)
            result.details = ["details/e2e-funnel.json", "details/e2e-segments.md", "details/e2e-memory.md", "details/e2e-agent-runs.json"]
            if let qa {
                try ctx.writeDetail("e2e-qa-records.jsonl", text: try BenchmarkFiles.lines(qa.records))
                result.details.append("details/e2e-qa-records.jsonl")
            }
            result.notes.append("一小时的合成活动，规模小：每个比例的分母只有个位数到几十，适合发现退化，不适合精确比较。")
        } catch {
            result.status = .failed
            result.reason = "\(error)"
        }
        result.seconds = Date().timeIntervalSince(started)
        return result
    }
}
