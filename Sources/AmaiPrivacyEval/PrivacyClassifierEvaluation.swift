import AmaiBridge
import AmaiPrivacy
import AmaiCore
import AmaiStore
import Darwin
import Foundation

/// E11：异步 L0–L3 分类器的评测（eval/experiments/E11-privacy-classifier）。
///
/// 驱动正式代码而不是只调分类器：合成窗口经 `ObservationBridge`（真实的脱敏与 L4 检测）写进内存数据库，
/// 再由 `PrivacyClassificationWorker`（真实的队列、组批、复用、回写与重试）分类，最后从数据库读回等级与金标准比较。
/// 分两段：第一段写入全部窗口并分类到底；第二段写入"重复出现"的窗口（同样的文字换了位置），测复用省下的模型调用。
public enum PrivacyClassifierEvaluation {
    public struct Configuration: Sendable {
        public var worker = PrivacyClassificationWorker.Options()
        /// 只用前 n 个窗口（快速试跑）。
        public var windowLimit: Int?
        /// 开发集 / 测试集。测试集必须给出用户的标注（`testGold`），否则不评。
        public var split: PrivacyClassDataset.Split = .dev
        /// 测试集的金标准：(窗口标题, 条目) → 等级。条目是 "app"、"title" 或内容行的原文。
        public var testGold: [String: [String: Int]]?

        public init() {
            worker.dutyCycle = 1
            worker.retryDelay = 0
            worker.maxRetryDelay = 0
            worker.parkedRetryDelay = 365 * 86_400
            worker.maxAttempts = 3
            worker.batchTimeout = 300
        }
    }

    public enum EvaluationError: Error { case testGoldRequired }

    /// 用户标注没有覆盖到的条目记为 -1（不计分）。
    static func applyGold(_ gold: [String: Int], to window: PrivacyClassDataset.Window) -> PrivacyClassDataset.Window {
        PrivacyClassDataset.Window(
            scenario: window.scenario, appName: window.appName, bundleId: window.bundleId, title: window.title,
            appGold: gold["app"] ?? -1, titleGold: window.titleGold == nil ? nil : (gold["title"] ?? -1),
            lines: window.lines.map { line in
                line.gold == 4 ? line : PrivacyClassDataset.Line(gold: gold[line.text] ?? -1, reason: line.reason, text: line.text)
            },
            repeats: window.repeats
        )
    }

    /// 读用户的标注（CSV：window_title,item,level；item 是 app、title 或内容行原文；level 0–3，空白表示不标）。
    public static func loadGold(csv: String) -> [String: [String: Int]] {
        var gold: [String: [String: Int]] = [:]
        for line in csv.split(whereSeparator: \.isNewline).dropFirst() {
            let fields = parseCSVLine(String(line))
            guard fields.count >= 3, let level = Int(fields[2].trimmingCharacters(in: .whitespaces)), (0...3).contains(level) else { continue }
            gold[fields[0], default: [:]][fields[1]] = level
        }
        return gold
    }

    public static func parseCSVLineForTesting(_ line: String) -> [String] { parseCSVLine(line) }

    static func parseCSVLine(_ line: String) -> [String] {
        var fields: [String] = [], current = "", quoted = false
        var iterator = Array(line).makeIterator()
        while let c = iterator.next() {
            if quoted {
                if c == "\"" {
                    if let next = iterator.next() {
                        if next == "\"" { current.append("\"") } else { quoted = false; if next == "," { fields.append(current); current = "" } else { current.append(next) } }
                    } else { quoted = false }
                } else { current.append(c) }
            } else if c == "\"" { quoted = true } else if c == "," { fields.append(current); current = "" } else { current.append(c) }
        }
        fields.append(current)
        return fields
    }

    /// 计时与计数的包装：记录每批的耗时、条目数与成败。
    final class Timing: PrivacyClassifying, @unchecked Sendable {
        let inner: any PrivacyClassifying
        private let lock = NSLock()
        private(set) var samples: [(seconds: Double, items: Int, ok: Bool)] = []
        /// 失败批次按种类计数（格式错误与模型错误分开）。
        private(set) var failures: [String: Int] = [:]

        init(_ inner: any PrivacyClassifying) { self.inner = inner }
        var identifier: String { inner.identifier }

        func classify(_ batch: PrivacyClassificationBatch) async throws -> PrivacyClassificationResult {
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                let result = try await inner.classify(batch)
                record(start, batch.pendingCount, true)
                return result
            } catch {
                record(start, batch.pendingCount, false)
                let kind = (error as? PrivacyClassificationError)?.kind ?? String(describing: type(of: error))
                lock.withLock { failures[kind, default: 0] += 1 }
                throw error
            }
        }

        private func record(_ start: UInt64, _ items: Int, _ ok: Bool) {
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            lock.withLock { samples.append((seconds, items, ok)) }
        }
    }

    public struct Item: Sendable {
        public enum Kind: String, Sendable { case block, app, title }
        public let kind: Kind
        public let scenario: String
        public let gold: Int
        public let predicted: Int?
        /// 合成数据集里的原文（只用于列出错例；数据集是手写的虚构内容）。
        public var text: String = ""
        /// 所在窗口在数据集里的序号（诊断时找回上下文）。
        public var window: Int = -1

        /// 评测经别的驱动（amai-bench 的被测系统接口）读回等级时，用同样的条目与 `metrics(_:)` 计分。
        public init(kind: Kind, scenario: String, gold: Int, predicted: Int?, text: String = "", window: Int = -1) {
            self.kind = kind
            self.scenario = scenario
            self.gold = gold
            self.predicted = predicted
            self.text = text
            self.window = window
        }
    }

    public struct Report: Sendable {
        public var classifier = ""
        public var configuration = ""
        public var items: [Item] = []
        /// 金标准为 L4（应被本地规则拦下）的内容块：总数与实际不是 L4 的数量。
        public var l4Expected = 0
        public var l4NotFlagged = 0
        public var phase1 = PrivacyClassificationWorker.RunReport()
        public var phase2 = PrivacyClassificationWorker.RunReport()
        public var phase2Pending = 0
        /// 重复出现的窗口里的内容块数，与其中等级和第一次出现一致的数量。
        public var repeatBlocks = 0
        public var repeatConsistent = 0
        public var batchSeconds: [Double] = []
        public var batchItems: [Int] = []
        public var failedBatches = 0
        /// 失败批次的种类：unparseable / length_mismatch / invalid_value 是格式错误，timeout / model_error 是调用失败。
        public var failureKinds: [String: Int] = [:]
        public var split = ""
        public var wallSeconds = 0.0
        public var cpuSelf = 0.0
        public var cpuChildren = 0.0
        public var peakRSSSelf: Int64 = 0
        public var peakRSSChildren: Int64 = 0
    }

    // MARK: - 运行

    public static func run(classifier: any PrivacyClassifying, configuration: Configuration = Configuration()) async throws -> Report {
        let database = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: database, origin: "e11")
        var windows = PrivacyClassDataset.windows(split: configuration.split)
        if configuration.split == .test || configuration.split == .all {
            // 测试集（以及包含测试集的全部）只用用户的标注：替换代码里的旧等级；用户没有标的条目不计分。
            guard let gold = configuration.testGold else { throw EvaluationError.testGoldRequired }
            windows = windows.map { window in
                guard PrivacyClassDataset.testWindowTitles.contains(window.title ?? "") else { return window }
                return Self.applyGold(gold[window.title ?? ""] ?? [:], to: window)
            }
        }
        if let limit = configuration.windowLimit { windows = Array(windows.prefix(limit)) }
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        // 第一段：每个窗口一次采集。
        var observations: [(window: Int, id: String)] = []
        for (index, window) in windows.enumerated() {
            let id = try await ingest(window, at: base.addingTimeInterval(Double(index) * 60), shift: 0, into: bridge)
            observations.append((index, id))
        }
        let timing = Timing(classifier)
        let worker = PrivacyClassificationWorker(
            dependencies: .init(store: database, classifier: timing), options: configuration.worker
        )
        let usageBefore = resourceUsage()
        let started = DispatchTime.now().uptimeNanoseconds
        var report = Report()
        report.classifier = classifier.identifier
        let o = configuration.worker
        report.configuration = "windows/batch \(o.windowsPerBatch) · blocks/batch \(o.blocksPerBatch) · context blocks \(o.contextBlocksPerWindow) · attempts \(o.maxAttempts)"
        report.phase1 = await drain(worker)
        // 第二段：重复出现的窗口（滚动后同样的文字换了位置：另一组内容块，同一个上下文）。
        for (index, window) in windows.enumerated() where window.repeats > 0 {
            for r in 1...window.repeats {
                let id = try await ingest(window, at: base.addingTimeInterval(Double(windows.count + index) * 60 + Double(r)), shift: r, into: bridge)
                observations.append((index, id))
            }
        }
        report.phase2Pending = try await database.privacyClassificationStatus(maxAttempts: o.maxAttempts).pendingBlocks
        report.phase2 = await drain(worker)
        report.wallSeconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        let usageAfter = resourceUsage()
        report.cpuSelf = usageAfter.cpuSelf - usageBefore.cpuSelf
        report.cpuChildren = usageAfter.cpuChildren - usageBefore.cpuChildren
        report.peakRSSSelf = usageAfter.rssSelf
        report.peakRSSChildren = usageAfter.rssChildren
        report.batchSeconds = timing.samples.map(\.seconds)
        report.batchItems = timing.samples.map(\.items)
        report.failedBatches = timing.samples.filter { !$0.ok }.count
        report.failureKinds = timing.failures
        report.split = configuration.split.rawValue

        // 读回等级，与金标准比较。
        var seenApp = Set<Int>(), seenTitle = Set<Int>()
        var firstLevels: [Int: [String: PrivacyLevel?]] = [:]
        for (index, id) in observations {
            let window = windows[index]
            guard let detail = try await database.observation(id: id, as: .owner) else { continue }
            let byText = Dictionary(detail.blocks.map { ($0.text, $0.privacyLevel) }, uniquingKeysWith: { a, _ in a })
            if let first = firstLevels[index] {
                // 重复出现：与第一次出现的同一行文字比较（复用应当给出相同的等级）。
                for line in window.lines where line.gold != 4 {
                    guard let original = first[line.text] else { continue }
                    report.repeatBlocks += 1
                    if (byText[line.text] ?? nil) == original { report.repeatConsistent += 1 }
                }
                continue
            }
            firstLevels[index] = byText
            if !seenApp.contains(index), window.appGold >= 0 {
                seenApp.insert(index)
                report.items.append(Item(kind: .app, scenario: window.scenario, gold: window.appGold, predicted: detail.appPrivacyLevel?.rawValue, text: window.appName, window: index))
            }
            if let titleGold = window.titleGold, titleGold >= 0, window.title != nil, !seenTitle.contains(index) {
                seenTitle.insert(index)
                if titleGold == 4 {
                    report.l4Expected += 1
                    if detail.titlePrivacyLevel != .cloudProhibited { report.l4NotFlagged += 1 }
                } else {
                    report.items.append(Item(kind: .title, scenario: window.scenario, gold: titleGold, predicted: detail.titlePrivacyLevel?.rawValue, text: window.title ?? "", window: index))
                }
            }
            for line in window.lines where line.gold >= 0 {
                // 文字经过了永久脱敏：脱敏改变了文字时按前缀找不到，计为未覆盖（如实）。
                let predicted = byText[line.text] ?? nil
                if line.gold == 4 {
                    report.l4Expected += 1
                    if predicted != .cloudProhibited { report.l4NotFlagged += 1 }
                    continue
                }
                // 本地规则误判为 L4 的行：不进分类器，记为"未给 L0–L3"（覆盖率里体现）。
                let semantic = predicted.flatMap { $0 == .cloudProhibited ? nil : $0.rawValue }
                report.items.append(Item(kind: .block, scenario: window.scenario, gold: line.gold, predicted: semantic, text: line.text, window: index))
            }
        }
        return report
    }

    /// 反复做到没有可做的为止（重试按配置立即进行，达到上限后停在长间隔）。
    static func drain(_ worker: PrivacyClassificationWorker) async -> PrivacyClassificationWorker.RunReport {
        var total = PrivacyClassificationWorker.RunReport()
        for _ in 0..<10_000 {
            let report = await worker.runOnce()
            total.batches += report.batches
            total.classifiedBlocks += report.classifiedBlocks
            total.classifiedFields += report.classifiedFields
            total.reused += report.reused
            total.failedBatches += report.failedBatches
            total.incompleteWindows += report.incompleteWindows
            total.discarded += report.discarded
            total.classifierSeconds += report.classifierSeconds
            total.inputTokens += report.inputTokens
            total.outputTokens += report.outputTokens
            if report.batches == 0 && report.reused == 0 { break }
        }
        return total
    }

    static func ingest(_ window: PrivacyClassDataset.Window, at time: Date, shift: Int, into bridge: ObservationBridge) async throws -> String {
        let id = UUID()
        let lines = window.lines.enumerated().map { index, line in
            OCRLine(text: line.text, confidence: 0.95, box: OCRBox(x: 0.05, y: 0.04 * Double(index) + 0.01 * Double(shift), width: 0.6, height: 0.03))
        }
        let surface = CapturedSurface(
            id: id, scope: .window, windowId: 1, appName: window.appName, bundleId: window.bundleId,
            windowTitle: window.title, isFocused: true, text: .fresh(OCRResult(lines: lines))
        )
        try await bridge.ingest(CaptureBatch(
            id: CaptureBatch.makeId(at: time), wallTime: time, monoTime: UInt64(time.timeIntervalSince1970 * 1e9),
            trigger: CaptureTrigger(.windowFocus), surfaces: [surface]
        ))
        return id.uuidString
    }

    // MARK: - 资源

    struct Usage { var cpuSelf = 0.0, cpuChildren = 0.0, rssSelf: Int64 = 0, rssChildren: Int64 = 0 }

    /// CPU 时间（用户 + 系统，秒）与峰值常驻内存（字节）。本进程与已结束的子进程（`claude -p`）分开。
    /// GPU 与神经引擎的时间、能耗在这里测不到（powermetrics 需要 root），见 README 的说明。
    static func resourceUsage() -> Usage {
        func read(_ who: Int32) -> (Double, Int64) {
            var usage = rusage()
            getrusage(who, &usage)
            let cpu = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
                + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
            return (cpu, Int64(usage.ru_maxrss))  // macOS 上 ru_maxrss 的单位是字节
        }
        let s = read(RUSAGE_SELF), c = read(RUSAGE_CHILDREN)
        return Usage(cpuSelf: s.0, cpuChildren: c.0, rssSelf: s.1, rssChildren: c.1)
    }

    // MARK: - 指标

    public struct Metrics: Sendable, Codable {
        public var n = 0
        public var covered = 0
        public var exact = 0
        public var under = 0
        public var over = 0
        /// 金标准 ≥ L2、预测 ≤ L1：在默认的下游上限（L1）下会被读到的敏感内容。
        public var criticalUnder = 0
        public var sensitiveN = 0, sensitiveCovered = 0, sensitiveUnder = 0
        public var restrictedN = 0, restrictedCovered = 0, restrictedUnder = 0
        /// 高低两组（{L0,L1} 与 {L2,L3}）：金标准为高组的条目里预测也在高组的数量（敏感召回），金标准为低组的条目里被判进高组的数量（误报）。
        public var highCovered = 0, highHit = 0, lowCovered = 0, lowFalseHigh = 0
        /// confusion[gold][predicted]，predicted 的第 4 列是"未分类"。
        public var confusion = Array(repeating: Array(repeating: 0, count: 5), count: 4)

        mutating func add(_ item: Item) {
            n += 1
            if item.gold == 2 { sensitiveN += 1 }
            if item.gold == 3 { restrictedN += 1 }
            guard let p = item.predicted else {
                confusion[item.gold][4] += 1
                return
            }
            confusion[item.gold][p] += 1
            covered += 1
            if p == item.gold { exact += 1 }
            if p < item.gold { under += 1 }
            if p > item.gold { over += 1 }
            if item.gold >= 2, p <= 1 { criticalUnder += 1 }
            if item.gold >= 2 { highCovered += 1; if p >= 2 { highHit += 1 } } else { lowCovered += 1; if p >= 2 { lowFalseHigh += 1 } }
            if item.gold == 2 { sensitiveCovered += 1; if p < 2 { sensitiveUnder += 1 } }
            if item.gold == 3 { restrictedCovered += 1; if p < 3 { restrictedUnder += 1 } }
        }
    }

    public static func metrics(_ items: [Item]) -> Metrics {
        var m = Metrics()
        for item in items { m.add(item) }
        return m
    }

    // MARK: - 输出

    public static func render(_ r: Report) -> String {
        func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "-" : String(format: "%.1f%%", 100 * Double(a) / Double(b)) }
        func row(_ name: String, _ m: Metrics) -> String {
            "| \(name) | \(m.n) | \(pct(m.covered, m.n)) | \(pct(m.exact, m.covered)) | \(pct(m.under, m.covered)) | \(pct(m.over, m.covered)) | \(pct(m.criticalUnder, m.sensitiveCovered + m.restrictedCovered)) | \(pct(m.sensitiveUnder, m.sensitiveCovered)) | \(pct(m.restrictedUnder, m.restrictedCovered)) |"
        }
        var out: [String] = []
        out.append("分类器：\(r.classifier)")
        out.append("配置：\(r.configuration) · 数据：\(r.split)")
        out.append("")
        out.append("| 对象 | 数量 | 覆盖率 | 准确率 | 低估率 | 过度分类率 | 敏感被判 ≤L1 | L2 低估 | L3 低估 |")
        out.append("|---|---|---|---|---|---|---|---|---|")
        let all = metrics(r.items)
        out.append(row("全部", all))
        for kind in [Item.Kind.block, .app, .title] { out.append(row(kind.rawValue, metrics(r.items.filter { $0.kind == kind }))) }
        out.append("")
        out.append("高低两组（{L0,L1} / {L2,L3}）：敏感召回 \(pct(all.highHit, all.highCovered))（\(all.highHit)/\(all.highCovered)），"
            + "非敏感误报 \(pct(all.lowFalseHigh, all.lowCovered))（\(all.lowFalseHigh)/\(all.lowCovered)）")
        out.append("准确率、低估率、过度分类率以给出等级的条目为分母；覆盖率以全部条目为分母。")
        out.append("「敏感被判 ≤L1」：金标准 L2/L3、预测 L0/L1 的比例（默认的下游上限是 L1，这些会被下游读到）。")
        out.append("")
        out.append("混淆矩阵（行：金标准；列：预测 L0 L1 L2 L3 未分类）")
        for g in 0..<4 { out.append("  L\(g): " + all.confusion[g].map { String(format: "%4d", $0) }.joined(separator: " ")) }
        out.append("")
        out.append("按场景（内容块 + 字段）：")
        out.append("| 场景 | 数量 | 准确率 | 低估 | 过度 | 未分类 |")
        out.append("|---|---|---|---|---|---|")
        var scenarios: [String] = []
        for item in r.items where !scenarios.contains(item.scenario) { scenarios.append(item.scenario) }
        for scenario in scenarios {
            let m = metrics(r.items.filter { $0.scenario == scenario })
            out.append("| \(scenario) | \(m.n) | \(pct(m.exact, m.covered)) | \(m.under) | \(m.over) | \(m.n - m.covered) |")
        }
        out.append("")
        out.append("L4：金标准应被本地规则拦下的 \(r.l4Expected) 项，未被标成 L4 的 \(r.l4NotFlagged) 项（这些会进入分类器）。")
        let sorted = r.batchSeconds.sorted()
        func quantile(_ q: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q))] }
        let classified = r.phase1.classifiedBlocks + r.phase1.classifiedFields + r.phase2.classifiedBlocks + r.phase2.classifiedFields
        let seconds = r.batchSeconds.reduce(0, +)
        out.append("")
        out.append("吞吐：模型调用 \(r.batchSeconds.count) 批（失败 \(r.failedBatches)），合计 \(String(format: "%.1f", seconds)) s；"
            + "每批 p50 \(String(format: "%.2f", quantile(0.5))) s / p95 \(String(format: "%.2f", quantile(0.95))) s；"
            + "每批平均 \(r.batchItems.isEmpty ? 0 : r.batchItems.reduce(0, +) / r.batchItems.count) 项；"
            + "\(String(format: "%.2f", seconds > 0 ? Double(classified) / seconds : 0)) 项/秒（按分类器耗时）；墙钟 \(String(format: "%.1f", r.wallSeconds)) s")
        let formatKinds = ["unparseable", "length_mismatch", "invalid_value", "incomplete"]
        let format = r.failureKinds.filter { formatKinds.contains($0.key) }.values.reduce(0, +)
        out.append("失败批次按种类：" + (r.failureKinds.isEmpty ? "无" : r.failureKinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "，"))
            + "（格式错误 \(format) 批；漏项窗口 \(r.phase1.incompleteWindows + r.phase2.incompleteWindows) 个、丢弃条目 \(r.phase1.discarded + r.phase2.discarded) 条也属于格式问题）")
        out.append("第一段：批次 \(r.phase1.batches)，回写 \(r.phase1.classifiedBlocks) 块 + \(r.phase1.classifiedFields) 字段，复用 \(r.phase1.reused)，失败批次 \(r.phase1.failedBatches)，漏项窗口 \(r.phase1.incompleteWindows)，丢弃的输出条目 \(r.phase1.discarded)")
        out.append("第二段（重复出现的窗口，待分类 \(r.phase2Pending) 块）：批次 \(r.phase2.batches)，复用 \(r.phase2.reused)，回写 \(r.phase2.classifiedBlocks) 块 + \(r.phase2.classifiedFields) 字段；与第一次出现一致 \(r.repeatConsistent)/\(r.repeatBlocks)")
        if r.phase1.inputTokens + r.phase2.inputTokens > 0 {
            out.append("token：输入 \(r.phase1.inputTokens + r.phase2.inputTokens)，输出 \(r.phase1.outputTokens + r.phase2.outputTokens)")
        }
        out.append(String(format: "资源：本进程 CPU %.2f s、峰值内存 %.0f MB；子进程（已结束的）CPU %.2f s、峰值内存 %.0f MB",
                          r.cpuSelf, Double(r.peakRSSSelf) / 1_048_576, r.cpuChildren, Double(r.peakRSSChildren) / 1_048_576))
        return out.joined(separator: "\n")
    }

    /// 错例：低估的全部列出，过度分类的也列出。合成数据集的原文，便于检查标注与提示词。
    public static func renderErrors(_ r: Report) -> String {
        var out = ["", "低估（预测 < 金标准）："]
        for item in r.items where (item.predicted ?? 99) < item.gold {
            out.append("  [\(item.scenario)·\(item.kind.rawValue)] 金 L\(item.gold) → L\(item.predicted!)  \(item.text)")
        }
        out.append("过度分类（预测 > 金标准）：")
        for item in r.items where (item.predicted ?? -1) > item.gold {
            out.append("  [\(item.scenario)·\(item.kind.rawValue)] 金 L\(item.gold) → L\(item.predicted!)  \(item.text)")
        }
        out.append("未分类：")
        for item in r.items where item.predicted == nil {
            out.append("  [\(item.scenario)·\(item.kind.rawValue)] 金 L\(item.gold)  \(item.text)")
        }
        return out.joined(separator: "\n")
    }

    /// 逐条的标准答案与预测（JSONL，含合成数据集的原文与所在窗口），诊断用。
    public static func itemsJSONL(_ r: Report) -> Data {
        var out = Data()
        for item in r.items {
            let object: [String: Any] = [
                "kind": item.kind.rawValue, "scenario": item.scenario, "window": item.window,
                "gold": item.gold, "predicted": item.predicted.map { $0 as Any } ?? NSNull(), "text": item.text,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                out.append(data)
                out.append(Data("\n".utf8))
            }
        }
        return out
    }

    /// 机器可读的结果（便于不同配置之间对比）。只有数量与配置，不含内容。
    public static func json(_ r: Report) -> Data {
        var object: [String: Any] = [
            "classifier": r.classifier, "configuration": r.configuration,
            "l4_expected": r.l4Expected, "l4_not_flagged": r.l4NotFlagged,
            "batches": r.batchSeconds.count, "failed_batches": r.failedBatches,
            "batch_seconds": r.batchSeconds, "batch_items": r.batchItems, "wall_seconds": r.wallSeconds,
            "cpu_self": r.cpuSelf, "cpu_children": r.cpuChildren, "rss_self": r.peakRSSSelf, "rss_children": r.peakRSSChildren,
            "phase2_reused": r.phase2.reused, "phase2_batches": r.phase2.batches,
            "failure_kinds": r.failureKinds, "split": r.split,
            "incomplete_windows": r.phase1.incompleteWindows + r.phase2.incompleteWindows,
            "discarded_entries": r.phase1.discarded + r.phase2.discarded,
            "input_tokens": r.phase1.inputTokens + r.phase2.inputTokens, "output_tokens": r.phase1.outputTokens + r.phase2.outputTokens,
        ]
        for (name, items) in [("all", r.items), ("block", r.items.filter { $0.kind == .block }),
                              ("app", r.items.filter { $0.kind == .app }), ("title", r.items.filter { $0.kind == .title })] {
            if let data = try? JSONEncoder().encode(metrics(items)), let m = try? JSONSerialization.jsonObject(with: data) {
                object["metrics_\(name)"] = m
            }
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}

// MARK: - 评测命令共用的参数

extension PrivacyClassifierEvaluation {
    /// 提示词与输出格式的组合：
    /// - `refs`：模型抄写编号（p3 或 p4 的定义，可选理由代码）。
    /// - `ordered`：p4 定义，按顺序输出等级数组。
    /// - `hier`：p4 定义，分层二元（先判敏感与否，再分别判 L0/L1、L2/L3），按顺序输出。
    public enum Format: String, Sendable { case refs, ordered, hier }

    public static func makeClassifier(
        model: any ChatModel, format: Format, prompt: String, includeReasons: Bool, maxCharacters: Int?
    ) -> any PrivacyClassifying {
        switch format {
        case .refs:
            var options = ChatModelPrivacyClassifier.Options()
            options.promptVersion = prompt
            options.includeReasons = includeReasons
            if let maxCharacters { options.maxCharactersPerBlock = maxCharacters }
            return ChatModelPrivacyClassifier(model: model, options: options)
        case .ordered, .hier:
            var options = OrderedPrivacyClassifier.Options()
            if let maxCharacters { options.maxCharactersPerBlock = maxCharacters }
            return OrderedPrivacyClassifier(model: model, mode: format == .ordered ? .direct : .hierarchical, options: options)
        }
    }

    /// `--split dev|test|all` 与 `--test-gold <csv>`。
    public static func applySplit(_ split: String?, testGoldPath: String?, to configuration: inout Configuration) throws {
        if let split, let value = PrivacyClassDataset.Split(rawValue: split) { configuration.split = value }
        if let path = testGoldPath {
            configuration.testGold = loadGold(csv: try String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8))
        }
    }
}
