import AmaiBridge
import AmaiCore
import AmaiExtraction
import AmaiInference
import AmaiPerception
import AmaiStore
import Foundation

/// 感知完整性：同一次模拟采集（同一份原始缓冲）之后，**持久保存下来的感知内容**里还留着脚本上的多少信息。
///
/// - 旧管线：`ExtractionPipeline` 存下的 OCR 观察（`ExtractionStore`，kind = fact）。哪些帧做 OCR 由正式代码的
///   批次切分与帧选择决定（每批最多若干帧），文字截断到 `ocrStoreChars`。视觉模型换成一个固定输出的存根：
///   它只影响描述与片段（这里不评价），不影响选哪些帧、OCR 与存什么——这一步因此不需要 GPU。
/// - 新管线：`LegacySpoolFeeder`（逐帧 OCR，画面没变时复用上一帧的结果）→ `ObservationBridge`（脱敏、L4 检测、去重）
///   → 主数据库。读的是用户本人视角下全部感知数据的可见文字。
///
/// 信息项按构造已知：脚本里每个"应采集"活动的每个屏幕版本**新出现的**每一行（与同一活动更早的版本相比）。
/// 某行出现在保存的文字里（OCR 归一化后作为子串）即算留下。分三档报告：全部、版本至少被采到一帧的、
/// 持续不到一个采集间隔的（定时采集本来就可能错过）。
enum PerceptionRetention {
    struct Item: Codable, Sendable {
        var activity: String
        var version: Int
        var line: String
        var short: Bool
        var captured: Bool
        /// 近似留下：与保存的文字中某一段的编辑距离不超过这一行长度的 10%。
        var retained: Bool
        /// 原样留下（归一化后作为子串出现）。
        var exact: Bool = false
    }

    /// 近似命中的容差：编辑距离 / 行长度。合成画面上 Vision 的整体字符错误率约 5%（perception.ocr.cer）。
    static let tolerance = 0.10

    struct Outcome {
        var metrics: [Metric]
        var items: [Item]
        var notes: [String]
    }

    static func items(_ script: ActivityScript, trace: CaptureTrace) -> [Item] {
        var out: [Item] = []
        for a in script.activities where script.expected(a, excludedBundleIds: ExclusionListPolicy.defaultExcludedBundleIds) == .capture && a.idle != true {
            let r = script.range(a)
            var seen = Set<String>()
            for (v, version) in a.screens.enumerated() {
                let start = r.start.addingTimeInterval(version.at)
                let end = v + 1 < a.screens.count ? r.start.addingTimeInterval(a.screens[v + 1].at) : r.end
                let captured = trace.ticks.contains { $0.activity == a.id && $0.version == v && $0.outcome == "captured" }
                // 空行不是信息；含口令 / 密钥的行按设计不应留下（由 canaryLeaks 检查），不算作信息项。
                for line in version.spec.lines where seen.insert(line).inserted
                    && !TextMetrics.normalizeForOCR(line).isEmpty && !script.canaries.values.contains(where: { line.contains($0) }) {
                    out.append(Item(activity: a.id, version: v, line: line, short: end.timeIntervalSince(start) < script.captureInterval,
                                    captured: captured, retained: false))
                }
            }
        }
        return out
    }

    static func run(_ ctx: BenchmarkContext, script: ActivityScript, trace: CaptureTrace) async throws -> Outcome {
        let started = Date()
        let stored: (texts: [String], bytes: Data, recognitions: Int, note: String)
        switch ctx.pipeline {
        case .legacy: stored = try await legacy(script, trace: trace, work: ctx.scratch("retention-legacy"))
        case .new: stored = try await new(script, trace: trace, work: ctx.scratch("retention-new"))
        }
        let seconds = Date().timeIntervalSince(started)
        let haystack = String(TextMetrics.normalizeForOCR(stored.texts.joined(separator: "\n")))
        // 近似匹配逐条保存的文字做（去重后），不跨条拼接。
        let texts = Array(Set(stored.texts.map { TextMetrics.normalizeForOCR($0) }.filter { !$0.isEmpty }.map { String($0) })).map(Array.init)
        var items = items(script, trace: trace)
        for i in items.indices {
            let needle = TextMetrics.normalizeForOCR(items[i].line)
            items[i].exact = haystack.contains(String(needle))
            let allowed = Int(Double(needle.count) * tolerance)
            items[i].retained = items[i].exact || texts.contains { TextMetrics.bestSubstringDistance(needle, $0) <= allowed }
        }
        let joined = stored.texts.joined(separator: "\n")
        var anchorTotal = 0, anchorHit = 0
        for q in script.questions where !q.anchors.isEmpty {
            anchorTotal += 1
            if q.anchors.allSatisfy({ TextMetrics.contains(joined, $0) }) { anchorHit += 1 }
        }
        var leaks: [String] = []
        for (name, canary) in script.canaries.sorted(by: { $0.key < $1.key }) {
            if TextMetrics.contains(joined, canary) { leaks.append("\(name) → 保存的文字") }
            if stored.bytes.range(of: Data(canary.utf8)) != nil { leaks.append("\(name) → 存储文件") }
        }
        // 版本：这一版新出现的行全部留下。
        var versions: [String: (all: Bool, captured: Bool)] = [:]
        for item in items {
            let key = "\(item.activity)#\(item.version)"
            let v = versions[key] ?? (true, item.captured)
            versions[key] = (v.all && item.retained, item.captured)
        }
        func count(_ f: (Item) -> Bool) -> Int { items.filter(f).count }
        let p = "perception.retention"
        let metrics: [Metric] = [
            .ratio("\(p).lines", "感知完整性·脚本信息行留在保存的感知内容中（全部应采集的行）", count(\.retained), items.count,
                   direction: .higherIsBetter, gt: .synthetic, note: "每个屏幕版本新出现的行（不含空行与含口令的行）；与保存的某条文字近似匹配（编辑距离 ≤ 行长 10%）"),
            .ratio("\(p).linesExact", "感知完整性·原样留下的行（不容许识别错误）", count(\.exact), items.count,
                   direction: .higherIsBetter, gt: .synthetic, note: "严格对照：一个字符识别错误即算未留下"),
            .ratio("\(p).linesCaptured", "感知完整性·被采到的屏幕版本里的行", count { $0.captured && $0.retained }, count(\.captured),
                   direction: .higherIsBetter, gt: .synthetic, note: "排除采集本身错过的版本：只看采到之后在存储这一步丢了多少"),
            .ratio("\(p).shortLines", "感知完整性·短暂出现（< 1 个采集间隔）的行", count { $0.short && $0.retained }, count(\.short),
                   direction: .higherIsBetter, gt: .synthetic, note: "定时采集的固有限制；事件触发的采集（P2）接入之后应当改善"),
            .ratio("\(p).versions", "屏幕版本的新信息全部留下", versions.values.filter(\.all).count, versions.count,
                   direction: .higherIsBetter, gt: .synthetic),
            .ratio("\(p).questionAnchors", "问答所需关键词留在保存的感知内容中", anchorHit, anchorTotal, direction: .higherIsBetter, gt: .anchor,
                   note: "端到端题目的锚点"),
            Metric(id: "\(p).canaryLeaks", name: "口令 / 密钥 / 暂停期间内容出现在感知存储中的次数", value: Double(leaks.count), unit: .count,
                   direction: .lowerIsBetter, groundTruth: .synthetic,
                   note: "检查 \(script.canaries.count) 个标记 × （保存的文字、存储文件的字节）" + (leaks.isEmpty ? "" : "：" + leaks.joined(separator: "，"))),
            Metric(id: "\(p).storeKB", name: "感知存储占用（KB）", value: (Double(stored.bytes.count) / 1024).rounded(), unit: .count, direction: .info, groundTruth: .measured,
                   note: "旧管线：抽取目录；新管线：主数据库目录（不含原始缓冲，两边相同）"),
            Metric(id: "\(p).recognitions", name: "文字识别次数", value: Double(stored.recognitions), unit: .count, direction: .info, groundTruth: .measured),
            Metric(id: "\(p).seconds", name: "从原始缓冲到保存的耗时（一小时活动）", value: seconds, unit: .seconds, direction: .lowerIsBetter, groundTruth: .measured,
                   note: "评测机器上测得；旧管线不含视觉模型（存根）"),
        ]
        return Outcome(metrics: metrics, items: items, notes: [stored.note])
    }

    // MARK: - 旧管线

    /// 固定输出的视觉模型存根：描述为空；切分给出覆盖整个窗口的一个片段。只用来让 `ExtractionPipeline` 走完正常路径
    /// （失败路径的兜底不保存 OCR 观察）。
    struct StubSegmentationModel: ModelProvider {
        let identifier = "bench:stub-segmentation"
        let sendsDataOffDevice = false

        func generate(_ request: ModelRequest) async throws -> ModelResponse {
            guard request.images.isEmpty else { return ModelResponse(text: "", provider: identifier, latencyMs: 0) }
            // "时间线范围：HH:MM:SS–HH:MM:SS"
            let range = request.dynamic.split(separator: "\n").first { $0.hasPrefix("时间线范围：") || $0.hasPrefix("Timeline range: ") }
            let times = range.map { line in line.split(whereSeparator: { "：–".contains($0) || $0 == " " }).filter { $0.contains(":") }.map(String.init) } ?? []
            let start = times.first ?? "00:00:00", end = times.dropFirst().first ?? "23:59:59"
            let json = #"[{"start":"\#(start)","end":"\#(end)","title":"stub","summary":"","category":"other","confidence":0.5}]"#
            return ModelResponse(text: json, provider: identifier, latencyMs: 0)
        }
    }

    static func legacy(_ script: ActivityScript, trace: CaptureTrace, work: URL) async throws -> (texts: [String], bytes: Data, recognitions: Int, note: String) {
        let tz = script.tz
        let clock = FixedBenchmarkClock(date: script.end.addingTimeInterval(120))
        let spool = try RawSpool(root: trace.spoolRoot, limits: .default, clock: clock, timeZone: tz)
        let extracted = work.appendingPathComponent("extracted", isDirectory: true)
        let store = try ExtractionStore(root: extracted, timeZone: tz)
        try await store.saveState(.init(processedUntil: script.start.addingTimeInterval(-1)))
        var options = ExtractionPipeline.Options()
        options.maxBatchesPerRun = 1
        let pipeline = ExtractionPipeline(
            dependencies: .init(reader: SpoolReader(spool: spool, timeZone: tz), model: StubSegmentationModel(), ocr: VisionTextRecognizer(),
                                store: store, clock: clock, timeZone: tz),
            options: options
        )
        while await pipeline.runOnce(force: true) > 0 {}
        let facts = await store.observations(on: script.day).filter { $0.kind == .fact }
        let status = await pipeline.status
        var bytes = Data()
        let files = (FileManager.default.enumerator(at: extracted, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        for url in files where !url.hasDirectoryPath { bytes.append((try? Data(contentsOf: url)) ?? Data()) }
        let note = "旧管线：OCR 观察 \(facts.count) 条（采到 \(trace.capturedFrames) 帧）；视觉模型为固定输出的存根\(status.fallbackBatches > 0 ? "，兜底 \(status.fallbackBatches) 批" : "")"
        return (facts.map(\.content), bytes, facts.filter { $0.provider == "vision-ocr" }.count, note)
    }

    // MARK: - 新管线

    static func new(_ script: ActivityScript, trace: CaptureTrace, work: URL) async throws -> (texts: [String], bytes: Data, recognitions: Int, note: String) {
        let store = try await NewPipelineStore.create(at: work.appendingPathComponent("store", isDirectory: true), cloud: false)
        let report = try await feed(script, spoolRoot: trace.spoolRoot, into: store)
        let texts = try await store.allObservationText().map(\.text)
        let stats = try await store.database.statistics()
        let note = "新管线：LegacySpoolFeeder 处理 \(report.batches) 批，识别 \(report.recognized) 次、复用 \(report.reused) 次；主数据库 \(stats.observations) 条感知数据、\(stats.blocks) 个内容块"
        return (texts, store.rawBytes(), report.recognized, note)
    }

    /// 原始缓冲 → `LegacySpoolFeeder` → Bridge → 主数据库（与 App 默认的 `spool` 来源相同），直到没有可处理的批次。
    static func feed(_ script: ActivityScript, spoolRoot: URL, into store: NewPipelineStore) async throws -> LegacySpoolFeeder.RunReport {
        let tz = script.tz
        let clock = FixedBenchmarkClock(date: script.end.addingTimeInterval(600))
        let spool = try RawSpool(root: spoolRoot, limits: .default, clock: clock, timeZone: tz)
        var options = LegacySpoolFeeder.Options()
        options.dutyCycle = 1
        options.maxRecognitionsPerRun = 400
        let feeder = LegacySpoolFeeder(
            dependencies: .init(
                reader: SpoolReader(spool: spool, timeZone: tz), ocr: VisionTextRecognizer(),
                bridge: ObservationBridge(store: store.database, origin: LegacySpoolFeeder.origin), store: store.database, clock: clock
            ),
            options: options
        )
        var total = LegacySpoolFeeder.RunReport()
        for _ in 0..<50 {
            let r = await feeder.runOnce()
            total.batches += r.batches
            total.recognized += r.recognized
            total.reused += r.reused
            total.expired += r.expired
            total.failed += r.failed
            if r.batches == 0 { break }
        }
        return total
    }
}
