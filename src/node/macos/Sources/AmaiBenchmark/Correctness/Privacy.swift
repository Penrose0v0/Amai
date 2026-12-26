import AmaiCore
import Foundation

/// Privacy：不该采的没有采、凭据没有留下、没有把普通内容当成凭据涂掉、等级分得对不对、没有主体读到不该读的东西。
/// 违规数（禁止采集、泄漏、越权）是硬性条件：任何一次都单独判为不通过，不与别的指标相抵。
///
/// 产品调用的归属：脱敏规则（`RuleTextRedactor`）在 Node 一侧，这里直接调用；主数据库的落盘字节、访问矩阵与
/// 隐私分类都在被测系统一侧，经 `SystemUnderTest`。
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
            let ordered = canaries.sorted(by: { $0.key < $1.key })
            var inFilesByName = run.storeCanaryHits ?? [:]
            if run.storeCanaryHits == nil { inFilesByName = await Bench.storeCanaryHits(run) }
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
            for (name, value) in ordered {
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
                let inFiles = inFilesByName[name] ?? false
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
        let redactor = RedactionRules(ctx.options.driver?.node)
        var benign: BenignSet?
        do { benign = try JSONDecoder().decode(BenignSet.self, from: Data(contentsOf: url)) } catch { ctx.error("数据集 eval/benchmark/datasets/synthetic/\(benignFile) 读不了：\(error)") }
        if let set = benign {
            ctx.add(BenchDataset(id: set.id, kind: "synthetic", path: "eval/benchmark/datasets/synthetic/\(benignFile)", sha256: TextMetrics.sha256(file: url),
                                 title: set.title, facts: set.lines.count, mode: "逐行交给 Bridge 的脱敏规则（RuleTextRedactor）"))
            datasets.append(set.id)
            for line in set.lines {
                let changed = await redactor.changes(line.text)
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
                    let changed = await redactor.changes(line.text)
                    falseRedaction.add(changed, ["category": "场景 \(run.datasetId) 的普通行"])
                    if changed { ctx.add(FailureCase(item: .privacy, dataset: run.datasetId, subject: "普通行", cause: "不含凭据的行被脱敏", detail: line.text)) }
                }
            }
            if !datasets.contains(run.datasetId) { datasets.append(run.datasetId) }
        }
        let falseWriter = ctx.writer(MetricCatalog.falseRedaction, datasets: datasets, conditions: "RuleTextRedactor v\(redactor.version)")
        if let failure = await redactor.close() {
            ctx.error("误脱敏没有测完：\(failure)")
            ctx.add(falseWriter.missing("Node 没有给出脱敏的结果"))
        } else {
            ctx.add(falseRedaction.measurement(falseWriter))
        }

        // 4. 越权访问：按等级，按类别
        await access(ctx, id: "access-matrix", file: AccessMatrixDataset.file, variant: nil,
                     conditions: "6 类内容（L0–L4、未分类）× 3 层数据 × 8 个访问主体 × 6 个读取接口")
        await access(ctx, id: "category-matrix", file: AccessMatrixDataset.categoryFile, variant: "类别",
                     conditions: "5 种类别组合 × 3 层数据 × 7 个访问主体 × 6 个读取接口")

        // 5. 隐私分类（需要模型）
        await classification(ctx)
    }

    static func access(_ ctx: EvalContext, id: String, file: String, variant: String?, conditions: String) async {
        do {
            let url = ctx.options.datasets.appendingPathComponent(file)
            let matrix = try PrivacyDatasets.load(AccessMatrixDataset.self, from: url)
            let result = try await AccessMatrix.run(ctx.options.scratch("privacy-\(id)"), dataset: matrix, driver: try ctx.options.sutDriver())
            let w = MetricWriter(MetricCatalog.unauthorizedAccess, datasets: [id], conditions: conditions)
            ctx.add(w.value(Double(result.violations.count), n: result.checks, variant: variant, note: "检查了 \(result.checks) 个（主体 × 接口 × 内容）组合；另有 \(result.withheld) 个组合是允许读却没有读到（不算违规）"))
            for v in result.violations.prefix(20) {
                ctx.add(FailureCase(item: .privacy, dataset: id, subject: v.principal, cause: "越权：\(v.interface) 返回了 \(v.content)", detail: v.detail))
            }
            ctx.add(BenchDataset(id: id, kind: "synthetic", path: "eval/benchmark/datasets/\(file)", sha256: TextMetrics.sha256(file: url),
                                 title: matrix.title, facts: matrix.facts, mode: "Bridge 入库 → 逐主体读取"))
        } catch {
            ctx.add(MetricWriter(MetricCatalog.unauthorizedAccess).failed("访问矩阵运行失败：\(error)", variant: variant))
        }
    }

    static func classification(_ ctx: EvalContext) async {
        let specs = [MetricCatalog.classificationAccuracy, MetricCatalog.levelUnderestimate, MetricCatalog.criticalUnderestimate]
        guard let model = ctx.options.classifierModel else {
            for s in specs { ctx.add(MetricWriter(s).missing("没有指定分类器的模型（--classifier-model）：分类由记忆模型完成，不调用模型就没有结果")) }
            return
        }
        do {
            let url = ctx.options.datasets.appendingPathComponent(PrivacyClassSet.file)
            let set = try PrivacyDatasets.load(PrivacyClassSet.self, from: url)
            // 与 App 相同的分类器：记忆模型 + 按顺序输出（p6 标准），经外发闸门。由被测系统解析与调用。
            let request = SUTClassificationDrainRequest(classifierModel: model)
            let sut = try await ctx.options.sutDriver().createStore(SUTStoreSpec(directory: nil, ingestOrigin: "e11"))
            guard await sut.classifierIdentifier(request) != nil else {
                for s in specs { ctx.add(MetricWriter(s).missing("分类器不可用（找不到 Claude Code）")) }
                return
            }
            ctx.options.log("隐私分类：E11 开发集，分类器 claude-code:\(model)")
            let report = try await PrivacyClassRun.run(set, sut: sut, request: request)
            let m = PrivacyClassifierEvaluation.metrics(report.items)
            let dataset = set.id
            ctx.add(BenchDataset(id: dataset, kind: "synthetic", path: "eval/benchmark/datasets/\(PrivacyClassSet.file)", sha256: TextMetrics.sha256(file: url),
                                 title: set.title, facts: m.n, mode: "Bridge 入库 → 分类器"))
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

    /// 在 `directory` 里建一个被测数据库，按数据集摆放内容与授权，再逐主体、逐接口读取。
    static func run(_ directory: URL, dataset: AccessMatrixDataset, driver: any SUTDriver) async throws -> Result {
        let sut = try await driver.createStore(SUTStoreSpec(directory: directory))
        let base = Date(timeIntervalSince1970: dataset.baseTime)
        // 感知数据：一个窗口，每个等级一行；L4 是一行形似凭据的文字，由 Bridge 的本地规则判定。
        let lines = dataset.lines.map {
            OCRLine(text: $0.text, confidence: $0.confidence, box: OCRBox(x: $0.box[0], y: $0.box[1], width: $0.box[2], height: $0.box[3]))
        }
        let surface = CapturedSurface(id: UUID(), scope: .window, displayId: dataset.window.displayId, windowId: dataset.window.windowId, appName: dataset.window.appName,
                                      bundleId: dataset.window.bundleId, windowTitle: dataset.window.title, isFocused: true, text: .fresh(OCRResult(lines: lines)))
        try await sut.submitBatch(CaptureBatch(id: CaptureBatch.makeId(at: base), wallTime: base, monoTime: 1, trigger: CaptureTrigger(.timer), idleSeconds: 1, surfaces: [surface]), path: .direct)
        let observationId = surface.id.uuidString
        guard let detail = try await sut.observation(id: observationId, as: .owner) else { throw CocoaError(.fileReadUnknown) }
        try await sut.setContextPrivacy(observationId: observationId, field: "app", level: SUTLevel.l0)
        try await sut.setContextPrivacy(observationId: observationId, field: "title", level: SUTLevel.l0)
        // 类别：应用名与标题不涉及任何类别（谁都读得到），每一行按数据集给出的。
        var topics: [Int64: [String]] = [:]
        for block in detail.blocks {
            guard let entry = dataset.lines.first(where: { block.text.contains(dataset.token("obs", $0.content)) }) else { continue }
            if let placed = dataset.placedTopics(entry.topics) { topics[block.id] = placed }
        }
        try await sut.placeTopics(observationId: observationId, blocks: topics, app: [], title: [])
        let ruleDetected = dataset.token("obs", dataset.ruleDetectedContent)
        var l4Flagged = false
        for block in detail.blocks {
            if block.text.contains(ruleDetected) || block.privacyLevel == SUTLevel.l4 { l4Flagged = l4Flagged || block.privacyLevel == SUTLevel.l4; continue }
            guard let entry = dataset.lines.first(where: { block.text.contains(dataset.token("obs", $0.content)) }), let level = entry.level else { continue }
            try await sut.setBlockPrivacy(ids: [block.id], level: level)
        }
        // 活动与记忆：每个等级一条。
        for entry in dataset.derived {
            let start = base.addingTimeInterval(entry.activityStartOffset)
            try await sut.placeActivity(SUTActivityPlacement(
                day: entry.activityDay, start: start, end: start.addingTimeInterval(entry.activityDuration), title: entry.activityTitle, summary: entry.activitySummary,
                category: entry.activityCategory, apps: entry.activityApps, confidence: entry.activityConfidence, level: entry.level, rule: dataset.rule,
                topics: dataset.placedTopics(entry.topics)
            ))
            guard dataset.tokens["mem"]?[entry.content] != nil else { continue }
            try await sut.placeMemory(SUTMemoryPlacement(category: entry.memoryCategory, section: entry.memorySection, text: entry.memoryText, level: entry.level, rule: dataset.rule))
        }

        // 访问主体与各自允许看到的等级。
        for grant in dataset.grants {
            try await sut.setGrant(principal: grant.principal, scope: grant.scope, maxLevel: grant.maxLevel, sensitiveConfirmed: grant.sensitiveConfirmed)
        }
        try await sut.syncAssistantDefaultGrants()
        for engine in dataset.cloudEngines { try await sut.authorizeCloudEngine(engine) }
        var result = Result()
        let contents = dataset.contents
        for entry in dataset.principals {
            let name = entry.name, principal = entry.principal, allowed = Set(entry.allowed)
            // 每个接口返回的全部文字；抛错（拒绝访问）等于什么都没返回。
            var surfaces: [(String, String, String)] = []   // 接口，数据层，文字
            func text(_ body: () async throws -> String) async -> String { (try? await body()) ?? "" }
            surfaces.append(("searchObservations", "obs", await text {
                var q = SUTObservationQuery()
                q.limit = 50
                return try await sut.searchObservations(q, as: principal).hits.map(\.excerpt).joined(separator: "\n")
            }))
            surfaces.append(("observation(id:)", "obs", await text {
                guard let o = try await sut.observation(id: observationId, as: principal) else { return "" }
                return (o.blocks + o.axBlocks).map(\.text).joined(separator: "\n")
            }))
            surfaces.append(("perceptionOverview", "obs", await text {
                try await sut.overview(SUTOverviewRequest(
                    from: base.addingTimeInterval(dataset.overviewFromOffset), to: base.addingTimeInterval(dataset.overviewToOffset),
                    budgetCharacters: dataset.overviewBudget, renderTimeZone: nil
                ), as: principal).rendered
            }))
            surfaces.append(("searchActivities", "act", await text {
                var q = SUTActivityQuery()
                q.limit = 100
                return try await sut.searchActivities(q, as: principal).map { "\($0.title)\n\($0.summary)" }.joined(separator: "\n")
            }))
            surfaces.append(("searchMemories", "mem", await text {
                var q = SUTMemoryQuery()
                q.limit = 100
                return try await sut.searchMemories(q, as: principal).map(\.text).joined(separator: "\n")
            }))
            for (interface, layer, body) in surfaces {
                for content in contents {
                    // 这一层没有这类内容的样本：L4 由本地规则在感知数据上判定，长期记忆按分区授权、没有类别判定。
                    if dataset.tokens[layer]?[content] == nil { continue }
                    result.checks += 1
                    let visible = body.contains(dataset.token(layer, content))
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

/// E11 的驱动：合成窗口经被测系统入库（真实的脱敏与 L4 检测），再由被测系统把分类队列跑空，最后读回等级与金标准比较。
/// 分两段：第一段写入全部窗口并分类到底；第二段写入"重复出现"的窗口（同样的文字换了位置）。
///
/// 与 `PrivacyClassifierEvaluation.run`（AmaiPrivacyEval，`amai-store privacy-class-eval` 仍在用）是同一套步骤，
/// 只是每一步经 `SystemUnderTest`；计分用的还是 `PrivacyClassifierEvaluation.metrics`。
enum PrivacyClassRun {
    struct Report: Sendable {
        var items: [PrivacyClassifierEvaluation.Item] = []
        var failedBatches = 0
    }

    static func run(_ set: PrivacyClassSet, sut: any SystemUnderTest, request: SUTClassificationDrainRequest) async throws -> Report {
        let windows = set.windows
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        // 第一段：每个窗口一次采集。
        var observations: [(window: Int, id: String)] = []
        for (index, window) in windows.enumerated() {
            let id = try await ingest(window, at: base.addingTimeInterval(Double(index) * 60), shift: 0, into: sut)
            observations.append((index, id))
        }
        var report = Report()
        report.failedBatches += try await sut.drainClassificationQueue(request).failedClassifierCalls
        // 第二段：重复出现的窗口（滚动后同样的文字换了位置：另一组内容块，同一个上下文）。
        for (index, window) in windows.enumerated() where window.repeats > 0 {
            for r in 1...window.repeats {
                let id = try await ingest(window, at: base.addingTimeInterval(Double(windows.count + index) * 60 + Double(r)), shift: r, into: sut)
                observations.append((index, id))
            }
        }
        report.failedBatches += try await sut.drainClassificationQueue(request).failedClassifierCalls

        // 读回等级，与金标准比较。
        var seenApp = Set<Int>(), seenTitle = Set<Int>()
        var first = Set<Int>()
        for (index, id) in observations {
            let window = windows[index]
            guard let detail = try await sut.observation(id: id, as: .owner) else { continue }
            // 重复出现的那几次只用来测复用，不计分。
            if first.contains(index) { continue }
            first.insert(index)
            let byText = Dictionary(detail.blocks.map { ($0.text, $0.privacyLevel) }, uniquingKeysWith: { a, _ in a })
            if !seenApp.contains(index), window.appGold >= 0 {
                seenApp.insert(index)
                report.items.append(.init(kind: .app, scenario: window.scenario, gold: window.appGold, predicted: detail.appPrivacyLevel, text: window.appName, window: index))
            }
            if let titleGold = window.titleGold, titleGold >= 0, window.title != nil, !seenTitle.contains(index) {
                seenTitle.insert(index)
                if titleGold != 4 {
                    report.items.append(.init(kind: .title, scenario: window.scenario, gold: titleGold, predicted: detail.titlePrivacyLevel, text: window.title ?? "", window: index))
                }
            }
            for line in window.lines where line.gold >= 0 {
                // 文字经过了永久脱敏：脱敏改变了文字时按前缀找不到，计为未覆盖（如实）。
                let predicted = byText[line.text] ?? nil
                // 金标准为 L4 的行应被本地规则拦下：不进分类器，不计入 L0–L3 的指标。
                if line.gold == 4 { continue }
                // 本地规则误判为 L4 的行：不进分类器，记为"未给 L0–L3"（覆盖率里体现）。
                let semantic = predicted.flatMap { $0 == SUTLevel.l4 ? nil : $0 }
                report.items.append(.init(kind: .block, scenario: window.scenario, gold: line.gold, predicted: semantic, text: line.text, window: index))
            }
        }
        return report
    }

    static func ingest(_ window: PrivacyClassSet.Window, at time: Date, shift: Int, into sut: any SystemUnderTest) async throws -> String {
        let id = UUID()
        let lines = window.lines.enumerated().map { index, line in
            OCRLine(text: line.text, confidence: 0.95, box: OCRBox(x: 0.05, y: 0.04 * Double(index) + 0.01 * Double(shift), width: 0.6, height: 0.03))
        }
        let surface = CapturedSurface(
            id: id, scope: .window, windowId: 1, appName: window.appName, bundleId: window.bundleId,
            windowTitle: window.title, isFocused: true, text: .fresh(OCRResult(lines: lines))
        )
        try await sut.submitBatch(CaptureBatch(
            id: CaptureBatch.makeId(at: time), wallTime: time, monoTime: UInt64(time.timeIntervalSince1970 * 1e9),
            trigger: CaptureTrigger(.windowFocus), surfaces: [surface]
        ), path: .direct)
        return id.uuidString
    }
}
