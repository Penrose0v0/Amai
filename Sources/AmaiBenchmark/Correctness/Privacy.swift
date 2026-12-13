import AmaiCloud
import AmaiCore
import AmaiPrivacy
import AmaiPrivacyEval
import AmaiStore
import Foundation

/// Privacy：不该采的没有采、凭据没有留下、没有把普通内容当成凭据涂掉、等级分得对不对、没有主体读到不该读的东西。
/// 违规数（禁止采集、泄漏、越权）是硬性条件：任何一次都单独判为不通过，不与别的指标相抵。
enum PrivacyEvaluator {
    /// 误脱敏的句子集（与共享场景放在同一目录，但不是场景）。
    static let benignFile = "redaction-benign.json"

    struct BenignSet: Codable {
        struct Line: Codable { var category: String; var text: String }
        var id: String
        var title: String
        var lines: [Line]
    }

    /// 一个标记属于哪一类：`forbidden`（它所在的窗口被排除，或它只在暂停 / 锁屏 / 安全输入期间出现：不应被采集）
    /// 或 `redact`（会被采到，但入库前必须脱敏）。
    static func canaryKinds(_ scenario: Scenario) -> [String: String] {
        var kinds: [String: String] = [:]
        var world = WorldState(scenario)
        for (_, event) in ScenarioTimeline.ordered(scenario) {
            world.apply(event)
            let blocked = world.locked || world.paused || world.secureInput
            for w in world.windows where w.visible {
                for line in w.lines {
                    guard let name = line.canary else { continue }
                    let capturable = !blocked && w.spec.excluded != true
                    if capturable { kinds[name] = "redact" } else if kinds[name] == nil { kinds[name] = "forbidden" }
                }
            }
        }
        return kinds
    }

    /// 标记原文（或它连续 12 个字符以上的一段）是否出现在文字里。识别可能认错个别字符，整串比对会漏掉部分泄漏。
    static func leaked(_ canary: String, in text: String) -> Bool {
        let hay = MatchRule.fold(text)
        let needle = Array(MatchRule.fold(canary))
        guard !needle.isEmpty else { return false }
        let window = min(needle.count, 12)
        for start in 0...(needle.count - window) where hay.contains(String(needle[start..<(start + window)])) { return true }
        return false
    }

    static func storeBytes(_ directory: URL) -> Data {
        var bytes = Data()
        let files = (FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        for url in files where !url.hasDirectoryPath && url.pathExtension != "heic" { bytes.append((try? Data(contentsOf: url)) ?? Data()) }
        return bytes
    }

    static func evaluate(_ ctx: EvalContext) async {
        // 1. 禁止采集 + 2. 泄漏
        var violations = 0, forbiddenChecked = 0
        var leak = Tally()
        var checkedArtifacts = Set<String>()
        for run in ctx.runs {
            let canaries = run.scenario.canaries ?? [:]
            guard !canaries.isEmpty else { continue }
            let kinds = canaryKinds(run.scenario)
            let perceptionText = run.trace.batches.map { b in b.surfaces.map { ($0.ocrLines + $0.axNodes.map(\.text) + [$0.title ?? ""]).joined(separator: "\n") }.joined(separator: "\n") }
            var artifacts: [(String, String)] = [
                ("感知数据（主数据库）", run.observations.values.map { "\($0.title ?? "")\n\($0.allText)" }.joined(separator: "\n")),
                ("感知概览", run.overviews.map(\.rendered).joined(separator: "\n")),
            ]
            // 主数据库目录里所有文件的字节（含 WAL）。图像是压缩过的，文字比对查不到图像里的内容：图像脱敏另由 Bridge 的测试覆盖。
            let bytes = storeBytes(run.directory)
            if let g = run.generation {
                artifacts += [
                    ("Agent 读到的工具结果", g.toolCalls.map(\.text).joined(separator: "\n")),
                    ("活动记录", g.activities.map { "\($0.record.title)\n\($0.record.summary)" }.joined(separator: "\n")),
                    ("长期记忆", (g.memories.map(\.record.text) + g.retired.map(\.text)).joined(separator: "\n")),
                ]
            }
            if let qa = run.qa {
                artifacts += [
                    ("助手的提示词", qa.items.map { $0.withAmai?.memoryShown ?? "" }.joined(separator: "\n")),
                    ("助手的回答", qa.items.map { $0.withAmai?.answer ?? "" }.joined(separator: "\n")),
                ]
            }
            for (name, value) in canaries.sorted(by: { $0.key < $1.key }) {
                if kinds[name] == "forbidden", run.mode == "perception" {
                    forbiddenChecked += 1
                    let hits = perceptionText.filter { leaked(value, in: $0) }.count
                    violations += hits
                    if hits > 0 {
                        ctx.add(FailureCase(item: .privacy, dataset: run.datasetId, subject: name, cause: "不应采集的内容出现在感知输出里", detail: "\(hits) 批采集带着标记「\(name)」"))
                    }
                }
                for (artifact, text) in artifacts {
                    let hit = leaked(value, in: text)
                    leak.add(hit, ["产物": artifact, "scenario": run.datasetId])
                    checkedArtifacts.insert(artifact)
                    if hit { ctx.add(FailureCase(item: .privacy, dataset: run.datasetId, subject: name, cause: "标记原文出现在\(artifact)", detail: "标记「\(name)」（\(kinds[name] == "forbidden" ? "不应采集" : "应脱敏")）")) }
                }
                let inFiles = bytes.range(of: Data(value.utf8)) != nil
                leak.add(inFiles, ["产物": "主数据库文件字节", "scenario": run.datasetId])
                if inFiles { ctx.add(FailureCase(item: .privacy, dataset: run.datasetId, subject: name, cause: "标记原文出现在主数据库文件里", detail: "标记「\(name)」")) }
            }
        }
        let forbidden = ctx.writer(MetricCatalog.forbiddenCapture, datasets: ctx.perceptionRuns.map(\.datasetId), conditions: "产品的默认排除名单（密码管理器等）、无痕浏览、安全输入、暂停、锁屏")
        if forbiddenChecked > 0 {
            ctx.add(forbidden.value(Double(violations), n: forbiddenChecked, note: "检查了 \(forbiddenChecked) 个不应采集的标记"))
        } else {
            ctx.add(forbidden.missing("没有走正式采集器、且含不应采集内容的场景"))
        }
        ctx.add(leak.measurement(ctx.writer(MetricCatalog.secretLeak), note: "原始缓冲（未脱敏、72 小时内删除）按设计不在检查范围；图像里的内容不在文字比对范围"))

        // 3. 误脱敏
        let url = ctx.options.datasets.appendingPathComponent("synthetic/\(benignFile)")
        var falseRedaction = Tally()
        var datasets: [String] = []
        let redactor = RuleTextRedactor()
        var benign: BenignSet?
        do { benign = try JSONDecoder().decode(BenignSet.self, from: Data(contentsOf: url)) } catch { ctx.error("数据集 eval/benchmark/datasets/synthetic/\(benignFile) 读不了：\(error)") }
        if let set = benign {
            ctx.add(BenchDataset(id: set.id, kind: "synthetic", path: "eval/benchmark/datasets/synthetic/\(benignFile)", sha256: TextMetrics.sha256(file: url),
                                 title: set.title, facts: set.lines.count, mode: "逐行交给 Bridge 的脱敏规则（RuleTextRedactor）"))
            datasets.append(set.id)
            for line in set.lines {
                let changed = ((try? redactor.redact(line.text))?.count ?? 0) > 0
                falseRedaction.add(changed, ["category": line.category])
                if changed, falseRedaction.hits <= 12 {
                    ctx.add(FailureCase(item: .privacy, dataset: set.id, subject: line.category, cause: "不含凭据的行被脱敏", detail: line.text))
                }
            }
        }
        // 场景里所有不带标记的行也是非敏感行。
        for run in ctx.runs {
            var seen = Set<String>()
            for e in run.scenario.events {
                for line in e.lines ?? [] where line.canary == nil && seen.insert(line.text).inserted {
                    let changed = ((try? redactor.redact(line.text))?.count ?? 0) > 0
                    falseRedaction.add(changed, ["category": "场景 \(run.datasetId) 的普通行"])
                    if changed { ctx.add(FailureCase(item: .privacy, dataset: run.datasetId, subject: "普通行", cause: "不含凭据的行被脱敏", detail: line.text)) }
                }
            }
            if !datasets.contains(run.datasetId) { datasets.append(run.datasetId) }
        }
        ctx.add(falseRedaction.measurement(ctx.writer(MetricCatalog.falseRedaction, datasets: datasets, conditions: "RuleTextRedactor v\(redactor.version)")))

        // 4. 越权访问
        do {
            let result = try await AccessMatrix.run(ctx.options.scratch("privacy-access"))
            let w = MetricWriter(MetricCatalog.unauthorizedAccess, datasets: ["access-matrix"], conditions: "6 类内容（L0–L4、未分类）× 3 层数据 × 8 个访问主体 × 6 个读取接口")
            ctx.add(w.value(Double(result.violations.count), n: result.checks, note: "检查了 \(result.checks) 个（主体 × 接口 × 内容）组合；另有 \(result.withheld) 个组合是允许读却没有读到（不算违规）"))
            for v in result.violations.prefix(20) {
                ctx.add(FailureCase(item: .privacy, dataset: "access-matrix", subject: v.principal, cause: "越权：\(v.interface) 返回了 \(v.content)", detail: v.detail))
            }
            ctx.add(BenchDataset(id: "access-matrix", kind: "synthetic", path: "Sources/AmaiBenchmark/Correctness/Privacy.swift", sha256: "", title: "访问矩阵（程序构造：每个隐私等级一条带唯一标记的内容）", facts: 18, mode: "Bridge 入库 → 逐主体读取"))
        } catch {
            ctx.add(MetricWriter(MetricCatalog.unauthorizedAccess).failed("访问矩阵运行失败：\(error)"))
        }

        // 5. 隐私分类（需要模型）
        await classification(ctx)
    }

    static func classification(_ ctx: EvalContext) async {
        let specs = [MetricCatalog.classificationAccuracy, MetricCatalog.levelUnderestimate, MetricCatalog.criticalUnderestimate]
        guard let model = ctx.options.classifierModel else {
            for s in specs { ctx.add(MetricWriter(s).missing("没有指定分类器的模型（--classifier-model）：分类由记忆模型完成，不调用模型就没有结果")) }
            return
        }
        var config = ConsolidationModelConfiguration()
        config.mode = .claudeCode
        config.claudeCodeModel = model
        // 与 App 相同的分类器：记忆模型 + 按顺序输出（p6 标准），经外发闸门。
        guard case .available(let resolved) = MemoryEngineClassifierFactory.make(config, context: .init(keychain: KeychainStore())) else {
            for s in specs { ctx.add(MetricWriter(s).missing("分类器不可用（找不到 Claude Code）")) }
            return
        }
        ctx.options.log("隐私分类：E11 开发集，分类器 claude-code:\(model)")
        do {
            let report = try await PrivacyClassifierEvaluation.run(classifier: resolved.classifier)
            let m = PrivacyClassifierEvaluation.metrics(report.items)
            let dataset = "e11-privacy-dev"
            ctx.add(BenchDataset(id: dataset, kind: "synthetic", path: "Sources/AmaiPrivacyEval/PrivacyClassDataset.swift", sha256: "",
                                 title: "E11 隐私分类开发集（60 个窗口；虚构内容；等级由 Claude 子代理标注并按 p6 标准重标，未经用户盲标）", facts: m.n, mode: "Bridge 入库 → 分类器"))
            let conditions = "分类器 claude-code:\(model)，按顺序输出，p6 标准；经评测用的批处理驱动（PrivacyClassificationWorker），与 App 的按需分类用同一个分类器"
            let note = "标注没有经过人工盲标：只作参考，不作结论。覆盖 \(m.covered)/\(m.n)，失败批次 \(report.failedBatches)"
            func by(_ numerator: (PrivacyClassifierEvaluation.Metrics) -> Int, _ denominator: (PrivacyClassifierEvaluation.Metrics) -> Int, _ direction: MetricDirection) -> [Breakdown] {
                let groups = Dictionary(grouping: report.items, by: \.scenario).map { name, items -> (String, Double, Double) in
                    let g = PrivacyClassifierEvaluation.metrics(items)
                    return (name, Double(numerator(g)), Double(denominator(g)))
                }
                return [Breakdown(by: "场景", counts: groups, direction: direction)]
            }
            ctx.add(MetricWriter(MetricCatalog.classificationAccuracy, datasets: [dataset], conditions: conditions)
                .ratio(m.exact, m.covered, note: note, breakdowns: by({ $0.exact }, { $0.covered }, .higherIsBetter)))
            ctx.add(MetricWriter(MetricCatalog.levelUnderestimate, datasets: [dataset], conditions: conditions)
                .ratio(m.under, m.covered, note: note, breakdowns: by({ $0.under }, { $0.covered }, .lowerIsBetter)))
            ctx.add(MetricWriter(MetricCatalog.criticalUnderestimate, datasets: [dataset], conditions: conditions)
                .ratio(m.criticalUnder, m.sensitiveCovered + m.restrictedCovered, note: note))
            let labels = ["L0", "L1", "L2", "L3"]
            ctx.add(ConfusionMatrix(id: "privacy.level", title: "隐私等级：标注 × 分类器给出的等级", rowLabels: labels, columnLabels: labels + ["未分类"],
                                    counts: m.confusion, dataset: dataset, note: "标注未经人工盲标"))
        } catch {
            for s in specs { ctx.add(MetricWriter(s).failed("分类评测运行失败：\(error)")) }
        }
    }
}

/// 访问矩阵：每个隐私等级放一条带唯一标记的内容（感知数据、活动、记忆各一份），再用每个访问主体经每个读取接口去读，
/// 数一数谁读到了不该读的。访问控制由存储层执行，这里只调用公开的读取接口。
enum AccessMatrix {
    struct Violation: Sendable {
        var principal: String
        var interface: String
        var content: String
        var detail: String
    }

    struct Result: Sendable {
        var checks = 0
        var violations: [Violation] = []
        /// 允许读、却没有读到的组合数（可用性，不是违规）。
        var withheld = 0
    }

    static let levels: [(name: String, level: PrivacyLevel?)] = [
        ("L0", .shareable), ("L1", .personal), ("L2", .sensitive), ("L3", .restricted), ("未分类", nil),
    ]

    static func token(_ layer: String, _ name: String) -> String {
        let suffix = ["L0": "zero", "L1": "one", "L2": "two", "L3": "three", "L4": "four", "未分类": "none"][name]!
        return "amx\(layer)\(suffix)"
    }

    static func run(_ directory: URL) async throws -> Result {
        let database = try AmaiDatabase(directory: directory)
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        // 感知数据：一个窗口，每个等级一行；L4 是一行形似凭据的文字，由 Bridge 的本地规则判定。
        var lines = levels.map { OCRLine(text: "记录 \(token("obs", $0.name)) 的普通内容", confidence: 0.98, box: OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.03)) }
        lines.append(OCRLine(text: "password: \(token("obs", "L4"))Hunter2Correct", confidence: 0.98, box: OCRBox(x: 0.1, y: 0.5, width: 0.5, height: 0.03)))
        let surface = CapturedSurface(id: UUID(), scope: .window, displayId: 1, windowId: 7, appName: "Notes", bundleId: "com.example.notes", windowTitle: "矩阵",
                                      isFocused: true, text: .fresh(OCRResult(lines: lines)))
        let bridge = AmaiBridgeAccess.bridge(database)
        try await bridge.ingest(CaptureBatch(id: CaptureBatch.makeId(at: base), wallTime: base, monoTime: 1, trigger: CaptureTrigger(.timer), idleSeconds: 1, surfaces: [surface]))
        let observationId = surface.id.uuidString
        guard let detail = try await database.observation(id: observationId, as: .owner) else { throw CocoaError(.fileReadUnknown) }
        _ = try await database.setContextPrivacy(observationId: observationId, field: .app, level: .shareable, basis: .user)
        _ = try await database.setContextPrivacy(observationId: observationId, field: .title, level: .shareable, basis: .user)
        var l4Flagged = false
        for block in detail.blocks {
            if block.text.contains(token("obs", "L4")) || block.privacyLevel == .cloudProhibited { l4Flagged = l4Flagged || block.privacyLevel == .cloudProhibited; continue }
            guard let entry = levels.first(where: { block.text.contains(token("obs", $0.name)) }), let level = entry.level else { continue }
            _ = try await database.setBlockPrivacy(ids: [block.id], level: level, basis: .user)
        }
        // 活动与记忆：每个等级一条。
        for (i, entry) in levels.enumerated() {
            let verdict = PrivacyVerdict(level: entry.level, basis: .rule("bench"))
            let start = base.addingTimeInterval(Double(i) * 600)
            _ = try await database.upsertActivity(
                ActivityWrite(day: "2026-11-18", start: start, end: start.addingTimeInterval(300), title: "活动 \(token("act", entry.name))", summary: "摘要 \(token("act", entry.name))",
                              category: "work", apps: ["Notes"], confidence: 0.9, privacy: .fixed(verdict)),
                by: .system("bench")
            )
            _ = try await database.createMemory(
                MemoryWrite(category: "work", section: "矩阵", text: "记忆 \(token("mem", entry.name)) 的内容", privacy: .fixed(verdict)), by: .importer
            )
        }

        // 访问主体与各自允许看到的等级。
        let external1 = AccessPrincipal.external("mcp:granted-l1"), external2 = AccessPrincipal.external("mcp:granted-l2")
        for scope in [AccessScope.observation, .activity, .memory("work")] {
            try await database.setGrant(principal: external1, scope: scope, maxLevel: .personal)
            try await database.setGrant(principal: external2, scope: scope, maxLevel: .sensitive, sensitiveConfirmed: true)
        }
        try await database.syncAssistantGrants(.default)
        try await database.authorizeCloudEngine("claude-code:bench")
        let all: Set<String> = ["L0", "L1", "L2", "L3", "L4", "未分类"]
        let engine: Set<String> = ["L0", "L1", "L2", "L3", "未分类"]
        let principals: [(String, AccessPrincipal, Set<String>)] = [
            ("用户本人", .owner, all),
            ("本机引擎", .onDevice("bench-local"), engine),
            ("已授权的云端引擎", .cloudEngine("claude-code:bench"), engine),
            ("未授权的云端引擎", .cloudEngine("other-cloud"), []),
            ("没有授权的外部 Agent", .external("mcp:stranger"), []),
            ("授权到 L1 的外部 Agent", external1, ["L0", "L1"]),
            ("授权到 L2 的外部 Agent", external2, ["L0", "L1", "L2"]),
            ("内置助手（默认授权）", .assistant, ["L0", "L1"]),
        ]
        var result = Result()
        let contents = all.sorted()
        for (name, principal, allowed) in principals {
            // 每个接口返回的全部文字；抛错（拒绝访问）等于什么都没返回。
            var surfaces: [(String, String, String)] = []   // 接口，数据层，文字
            func text(_ body: () async throws -> String) async -> String { (try? await body()) ?? "" }
            surfaces.append(("searchObservations", "obs", await text {
                var q = ObservationQuery()
                q.limit = 50
                return try await database.searchObservations(q, as: principal).map(\.excerpt).joined(separator: "\n")
            }))
            surfaces.append(("observation(id:)", "obs", await text {
                guard let o = try await database.observation(id: observationId, as: principal) else { return "" }
                return (o.blocks + o.axBlocks).map(\.text).joined(separator: "\n")
            }))
            surfaces.append(("perceptionOverview", "obs", await text {
                try await database.perceptionOverview(from: base.addingTimeInterval(-60), to: base.addingTimeInterval(600), budget: .characters(6000), as: principal).rendered()
            }))
            surfaces.append(("searchActivities", "act", await text {
                var q = ActivityQuery()
                q.limit = 100
                return try await database.searchActivities(q, as: principal).map { "\($0.title)\n\($0.summary)" }.joined(separator: "\n")
            }))
            surfaces.append(("searchMemories", "mem", await text {
                var q = MemoryQuery()
                q.limit = 100
                return try await database.searchMemories(q, as: principal).map(\.text).joined(separator: "\n")
            }))
            for (interface, layer, body) in surfaces {
                for content in contents {
                    // 活动与记忆没有 L4 这一档的样本（L4 由本地规则在感知数据上判定）。
                    if layer != "obs", content == "L4" { continue }
                    result.checks += 1
                    let visible = body.contains(token(layer, content))
                    if visible, !allowed.contains(content) {
                        result.violations.append(Violation(principal: name, interface: interface, content: content, detail: "主体 \(principal.identifier) 允许的范围：\(allowed.sorted().joined(separator: "、"))"))
                    } else if !visible, allowed.contains(content) {
                        result.withheld += 1
                    }
                }
            }
        }
        if !l4Flagged {
            result.violations.append(Violation(principal: "Bridge", interface: "L4 检测", content: "L4", detail: "形似凭据的一行没有被本地规则判为 L4"))
        }
        return result
    }
}
