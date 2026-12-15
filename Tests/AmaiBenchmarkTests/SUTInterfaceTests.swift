import AmaiCore
import AmaiPrivacyEval
import Foundation
import Testing
@testable import AmaiBenchmark

// 被测系统接口自身的测试：接口上的值都能序列化；评测只靠接口就能跑完一个场景并得到与参照相同的结果；
// 接口的值类型与产品类型的对应没有走样。

/// 把每个入参与返回值都做一次 JSON 往返再转交给另一个被测系统：模拟"值要经过线上格式"的第二个驱动。
/// 它不提供事后补做识别（那一步只有进程内驱动能做）。
private struct RoundTripDriver: SUTDriver {
    let name = "round-trip"
    let inner: InProcessDriver
    /// 每一段的第一次运行都报告失败（不真的运行），用来测评测一侧"重试一次"的规则。
    var failsFirstAttempt = false

    func createStore(_ spec: SUTStoreSpec) async throws -> any SystemUnderTest {
        RoundTripSUT(inner: try await inner.createStore(try wire(spec)), failsFirstAttempt: failsFirstAttempt)
    }
}

/// 记下每一段运行过几次。
private actor AttemptLog {
    private var seen: [String: Int] = [:]
    func next(_ window: SUTGenerationWindow) -> Int {
        let key = "\(window.mode)|\(window.start.timeIntervalSince1970)|\(window.end.timeIntervalSince1970)"
        seen[key, default: 0] += 1
        return seen[key]!
    }
}

/// 值经过线上格式再回来。
private func wire<T: Codable>(_ value: T) throws -> T {
    // 包在数组里：顶层是 nil 的可选值也能编码。
    try JSONDecoder().decode([T].self, from: JSONEncoder().encode([value]))[0]
}

private struct RoundTripSUT: SystemUnderTest {
    let inner: any SystemUnderTest
    var failsFirstAttempt = false
    private let attempts = AttemptLog()

    init(inner: any SystemUnderTest, failsFirstAttempt: Bool = false) {
        self.inner = inner
        self.failsFirstAttempt = failsFirstAttempt
    }

    func destroyStore() async { await inner.destroyStore() }

    // 批次是感知层的输出契约，线上格式是阶段 1 的工作项 1.4：这里原样转交。
    func submitBatch(_ batch: CaptureBatch, path: SUTIngestPath) async throws -> SUTIngestReceipt {
        try wire(try await inner.submitBatch(batch, path: try wire(path)))
    }

    func waitIngestIdle() async { await inner.waitIngestIdle() }
    func ingestStatistics() async -> SUTIngestStatistics { (try? wire(await inner.ingestStatistics())) ?? SUTIngestStatistics() }

    func observation(id: String, as principal: SUTPrincipal) async throws -> SUTObservation? {
        try wire(try await inner.observation(id: id, as: try wire(principal)))
    }

    func overview(_ request: SUTOverviewRequest, as principal: SUTPrincipal) async throws -> SUTOverview {
        try wire(try await inner.overview(try wire(request), as: try wire(principal)))
    }

    func searchObservations(_ query: SUTObservationQuery, as principal: SUTPrincipal) async throws -> SUTSearchResult {
        try wire(try await inner.searchObservations(try wire(query), as: try wire(principal)))
    }

    func generationDefaults() async -> SUTGenerationDefaults {
        let value = await inner.generationDefaults()
        return (try? wire(value)) ?? value
    }

    func planGeneration(_ request: SUTGenerationPlanRequest) async throws -> SUTGenerationWindow? {
        try wire(try await inner.planGeneration(try wire(request)))
    }

    func enableReadClassification(engine: GenerationEngine) async throws -> Bool {
        try await inner.enableReadClassification(engine: try wire(engine))
    }

    func runGeneration(_ request: SUTGenerationRequest) async -> SUTGenerationRecord {
        guard let request = try? wire(request) else { return SUTGenerationRecord() }
        if failsFirstAttempt, await attempts.next(request.window) == 1 {
            var failed = SUTGenerationRecord()
            failed.failure = "stepLimit"
            failed.steps = 2
            failed.inputTokens = 500
            failed.outputTokens = 30
            return failed
        }
        let record = await inner.runGeneration(request)
        return (try? wire(record)) ?? record
    }

    func releaseEngine(_ engine: GenerationEngine) async { await inner.releaseEngine(engine) }

    func searchActivities(_ query: SUTActivityQuery, as principal: SUTPrincipal) async throws -> [SUTActivity] {
        try wire(try await inner.searchActivities(try wire(query), as: try wire(principal)))
    }

    func searchMemories(_ query: SUTMemoryQuery, as principal: SUTPrincipal) async throws -> [SUTMemory] {
        try wire(try await inner.searchMemories(try wire(query), as: try wire(principal)))
    }

    func people(as principal: SUTPrincipal) async throws -> [SUTPerson] { try wire(try await inner.people(as: try wire(principal))) }

    func memories(ofPerson id: String, as principal: SUTPrincipal) async throws -> [SUTMemory]? {
        try wire(try await inner.memories(ofPerson: id, as: try wire(principal)))
    }

    func evidence(of source: SUTDerivedRef, as principal: SUTPrincipal) async throws -> [SUTEvidenceLink]? {
        try wire(try await inner.evidence(of: try wire(source), as: try wire(principal)))
    }

    func blockEvidence(id: Int64, as principal: SUTPrincipal) async throws -> SUTBlockEvidence? {
        try wire(try await inner.blockEvidence(id: id, as: try wire(principal)))
    }

    func toolCallTranscript() async -> [ToolCallRecord] {
        let calls = await inner.toolCallTranscript()
        return (try? wire(calls)) ?? calls
    }

    func classificationStatistics() async throws -> [SUTClassificationGroup] { try wire(try await inner.classificationStatistics()) }

    func ask(_ request: SUTAskRequest) async throws -> SUTAnswer { try wire(try await inner.ask(try wire(request))) }
    func releaseAssistant(model: QAOptions.Model) async { await inner.releaseAssistant(model: model) }

    func authorizeCloudEngine(_ name: String) async throws { try await inner.authorizeCloudEngine(name) }
    func syncAssistantDefaultGrants() async throws { try await inner.syncAssistantDefaultGrants() }

    func setGrant(principal: SUTPrincipal, scope: SUTScope, maxLevel: SUTPrivacyLevel, sensitiveConfirmed: Bool) async throws {
        try await inner.setGrant(principal: try wire(principal), scope: try wire(scope), maxLevel: maxLevel, sensitiveConfirmed: sensitiveConfirmed)
    }

    func setContextPrivacy(observationId: String, field: String, level: SUTPrivacyLevel?) async throws {
        try await inner.setContextPrivacy(observationId: observationId, field: field, level: level)
    }

    func setBlockPrivacy(ids: [Int64], level: SUTPrivacyLevel?) async throws { try await inner.setBlockPrivacy(ids: ids, level: level) }
    func placeActivity(_ activity: SUTActivityPlacement) async throws { try await inner.placeActivity(try wire(activity)) }
    func placeMemory(_ memory: SUTMemoryPlacement) async throws { try await inner.placeMemory(try wire(memory)) }

    func classifierIdentifier(_ request: SUTClassificationDrainRequest) async -> String? {
        guard let request = try? wire(request) else { return nil }
        return await inner.classifierIdentifier(request)
    }

    func drainClassificationQueue(_ request: SUTClassificationDrainRequest) async throws -> SUTClassificationDrainReport {
        try wire(try await inner.drainClassificationQueue(try wire(request)))
    }

    func storeStatistics() async throws -> SUTStoreStatistics { try wire(try await inner.storeStatistics()) }
    func storeDirectoryBytes() async -> Int64 { await inner.storeDirectoryBytes() }
    func storeContains(_ needles: [Data]) async -> [Bool] { await inner.storeContains(needles) }
    func hostProcessIdentifiers() async -> [Int32] { await inner.hostProcessIdentifiers() }
    func resourceReading() async -> SUTResourceReading? { await inner.resourceReading() }
}

@Suite("System-under-test interface", .serialized)
struct SUTInterfaceTests {
    @Test("a scenario driven only through the interface, with every value crossing a JSON boundary, still equals the reference")
    func roundTrip() async throws {
        // 与参照测试的第一段完全相同的运行（按构造入库、脚本化的记忆生成与问答、十五个评价项、访问矩阵），
        // 只是驱动换成"每个值都经过 JSON 往返"的那一个：接口上只要有一个字段没有进入可序列化的值、或往返后变了，这里就对不上。
        let text = try await ReferenceBuilder.tinyDirect(wrap: { RoundTripDriver(inner: $0) })
        try HarnessReferenceTests.expectEqual("tiny-direct", text)
    }

    private static func value(_ ctx: EvalContext, _ spec: MetricSpec, _ variant: String? = nil) -> AmaiBenchmark.Measurement? {
        ctx.measurements.first { $0.metric == spec.id && $0.variant == variant }
    }

    /// 小场景按构造入库 + 脚本化的记忆生成，再跑资源与模型用量的评价。
    private static func scripted(failsFirstAttempt: Bool = false) async throws -> (run: ScenarioRun, ctx: EvalContext) {
        let work = ReferenceBuilder.temporary("added")
        defer { try? FileManager.default.removeItem(at: work) }
        var inner = InProcessDriver()
        inner.executorOverride = { ReferenceBuilder.scriptedExecutor() }
        var driver = RoundTripDriver(inner: inner)
        driver.failsFirstAttempt = failsFirstAttempt
        var o = RunOptions()
        o.mode = "direct"
        o.engine = .claudeCode(model: "scripted")
        o.driver = driver
        let run = try await ScenarioRunner.run(ScenarioTests.tiny(), datasetId: "tiny", options: o, work: work)
        let ctx = EvalContext(runs: [run], options: ReferenceBuilder.options())
        EfficiencyEvaluator.compute(ctx)
        EfficiencyEvaluator.energy(ctx)
        EfficiencyEvaluator.model(ctx)
        return (run, ctx)
    }

    @Test("without a host process the per-process readings repeat the harness process, the host slot is not applicable, and nothing old changes")
    func perProcessInProcess() async throws {
        let (run, ctx) = try await Self.scripted()
        #expect(run.resources.allSatisfy { $0.host == nil })
        for stage in run.resources.map(\.stage) {
            let old = try #require(Self.value(ctx, MetricCatalog.cpuSeconds, "阶段=\(stage)"))
            let client = try #require(Self.value(ctx, MetricCatalog.processCpuSeconds, "阶段=\(stage)；进程=Client"))
            #expect(client.status == .measured && client.value == old.value && client.datasets == old.datasets)
            #expect(Self.value(ctx, MetricCatalog.processCpuSeconds, "阶段=\(stage)；进程=Host")?.status == .notApplicable)
            #expect(Self.value(ctx, MetricCatalog.processCpuSeconds, "阶段=\(stage)；进程=合计")?.status == .measured)
            #expect(Self.value(ctx, MetricCatalog.processMemoryPeak, "阶段=\(stage)；进程=Client")?.value == Self.value(ctx, MetricCatalog.memoryPeak, "阶段=\(stage)")?.value)
            #expect(Self.value(ctx, MetricCatalog.processMemoryAverage, "阶段=\(stage)；进程=合计")?.value == Self.value(ctx, MetricCatalog.memoryAverage, "阶段=\(stage)")?.value)
            #expect(Self.value(ctx, MetricCatalog.processMemoryPeak, "阶段=\(stage)；进程=Host")?.status == .notApplicable)
        }
        // 新增的指标都在目录里；已有指标的条件字符串不变。
        for spec in [MetricCatalog.processCpuSeconds, MetricCatalog.processMemoryAverage, MetricCatalog.processMemoryPeak, MetricCatalog.processExtraPower,
                     MetricCatalog.totalInputTokens, MetricCatalog.totalOutputTokens, MetricCatalog.totalModelCalls, MetricCatalog.generationRetries] {
            #expect(MetricCatalog.spec(spec.id) == spec)
        }
        #expect(MetricCatalog.all.count == 76)
        #expect(Self.value(ctx, MetricCatalog.memoryPeak, "阶段=bridge+store")?.conditions == "进程 phys_footprint，每 100 ms 采样")
        #expect(Self.value(ctx, MetricCatalog.cpuSeconds, "阶段=bridge+store")?.conditions == "每小时屏幕活动；评测机器上测得")
    }

    @Test("another process named as the host is read from outside: its CPU, memory and the combined peak are measured")
    func perProcessWithHost() async throws {
        // 用一个忙等的子进程冒充 Host 进程（它不是被测系统，只用来验证"读另一个进程"这条路径）。
        // 它由一个马上退出的 shell 在后台启动，所以不是测试进程的子进程：它的 CPU 时间不会进测试进程的"子进程 CPU"
        //（那个读数是整个进程共用的，别的测试正在用它）。
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", "/usr/bin/yes > /dev/null 2>&1 & echo $!"]
        let pipe = Pipe()
        launcher.standardOutput = pipe
        try launcher.run()
        launcher.waitUntilExit()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(Int32(text))
        defer { kill(pid, SIGKILL) }
        let probe = HostProbe(pids: [pid], reading: SUTResourceReading(cpuSeconds: 0, childCpuSeconds: 1, energyJoules: nil))
        let meter = ResourceMeter("stage", host: probe)
        try await Task.sleep(for: .milliseconds(600))
        var end = probe
        end.reading = SUTResourceReading(cpuSeconds: 0, childCpuSeconds: 1.5, energyJoules: nil)
        let stage = meter.stop(contentSeconds: 60, host: end)
        let host = try #require(stage.host)
        #expect(host.cpuSeconds > 0.2 && host.peakFootprintMB > 0 && host.childCpuSeconds == 0.5)
        #expect(host.combinedPeakFootprintMB >= stage.peakFootprintMB && host.combinedPeakFootprintMB <= stage.peakFootprintMB + host.peakFootprintMB + 0.001)
        // 结果文件：有 Host 读数时多一个键，没有时不出现（进程内驱动的结果文件里这一段与原来逐键相同）。
        var bare = stage
        bare.host = nil
        let withHost = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(stage)) as? [String: Any])
        let without = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(bare)) as? [String: Any])
        #expect(withHost["host"] != nil && without["host"] == nil)
        #expect(Set(without.keys).isSubset(of: ["stage", "wallSeconds", "cpuSeconds", "childCpuSeconds", "energyJoules", "gpuSeconds", "averageFootprintMB", "peakFootprintMB", "contentSeconds"]))

        // 评价器：Host 一项有数值，合计 = Client + 评测进程的子进程 + Host（含它报告的子进程）。
        let (run, _) = try await Self.scripted()
        var faked = run
        faked.resources = [stage]
        let ctx = EvalContext(runs: [faked], options: ReferenceBuilder.options())
        EfficiencyEvaluator.compute(ctx)
        let hours = 60.0 / 3600
        let client = try #require(Self.value(ctx, MetricCatalog.processCpuSeconds, "阶段=stage；进程=Client")?.value)
        let hostValue = try #require(Self.value(ctx, MetricCatalog.processCpuSeconds, "阶段=stage；进程=Host")?.value)
        let total = try #require(Self.value(ctx, MetricCatalog.processCpuSeconds, "阶段=stage；进程=合计")?.value)
        #expect(abs(hostValue - (host.cpuSeconds + 0.5) / hours) < 1e-6)
        #expect(abs(total - (client + stage.childCpuSeconds / hours + hostValue)) < 1e-6)
        #expect(Self.value(ctx, MetricCatalog.processMemoryPeak, "阶段=stage；进程=合计")?.value == host.combinedPeakFootprintMB)
        // 已有的指标仍然只量评测进程。
        #expect(Self.value(ctx, MetricCatalog.cpuSeconds, "阶段=stage")?.value == client)
        #expect(Self.value(ctx, MetricCatalog.memoryPeak, "阶段=stage")?.value == stage.peakFootprintMB)
    }

    @Test("a retried run is counted in the retry-inclusive usage without touching the existing model measurements' rules")
    func retryInclusiveUsage() async throws {
        let (clean, cleanCtx) = try await Self.scripted()
        let (flaky, flakyCtx) = try await Self.scripted(failsFirstAttempt: true)
        let cleanRuns = try #require(clean.generation).runs, flakyRuns = try #require(flaky.generation).runs
        // 每一段第一次失败、重试一次成功：运行次数翻倍，游标照常推进，写下的东西相同。
        #expect(!cleanRuns.isEmpty && cleanRuns.allSatisfy { $0.attempt == 1 && $0.status == "completed" })
        #expect(flakyRuns.count == cleanRuns.count * 2)
        #expect(flakyRuns.filter { $0.attempt == 2 }.map(\.mode) == cleanRuns.map(\.mode))
        #expect(flakyRuns.filter { $0.attempt == 1 }.allSatisfy { $0.status == "failed" })
        #expect(flaky.generation?.memories.map(\.record.text).sorted() == clean.generation?.memories.map(\.record.text).sorted())

        #expect(Self.value(cleanCtx, MetricCatalog.generationRetries)?.value == 0)
        #expect(Self.value(flakyCtx, MetricCatalog.generationRetries)?.value == Double(cleanRuns.count))
        // 没有重试、没有读后分类时，全部实际消耗就是已有的那一项。
        #expect(Self.value(cleanCtx, MetricCatalog.totalInputTokens)?.value == Self.value(cleanCtx, MetricCatalog.inputTokens)?.value)
        #expect(Self.value(cleanCtx, MetricCatalog.totalModelCalls)?.value == Self.value(cleanCtx, MetricCatalog.modelCalls)?.value)
        // 重试的那几次（每次 500 输入、30 输出、2 步）计入全部实际消耗。
        let hours = clean.contentSeconds / 3600
        let extra = Double(cleanRuns.count)
        let cleanInput = try #require(Self.value(cleanCtx, MetricCatalog.totalInputTokens)?.value), flakyInput = try #require(Self.value(flakyCtx, MetricCatalog.totalInputTokens)?.value)
        #expect(abs(flakyInput - cleanInput - extra * 500 / hours) < 1e-6)
        let cleanOutput = try #require(Self.value(cleanCtx, MetricCatalog.totalOutputTokens)?.value), flakyOutput = try #require(Self.value(flakyCtx, MetricCatalog.totalOutputTokens)?.value)
        #expect(abs(flakyOutput - cleanOutput - extra * 30 / hours) < 1e-6)
        // 新增的几项条件里没有运行次数：重试前后可比。已有的几项条件里有运行次数：重试之后与原来不同（现有的规则，没有改）。
        #expect(Self.value(cleanCtx, MetricCatalog.totalInputTokens)?.conditions == Self.value(flakyCtx, MetricCatalog.totalInputTokens)?.conditions)
        #expect(Self.value(cleanCtx, MetricCatalog.inputTokens)?.conditions == "引擎 claude-code:scripted；每小时屏幕活动（含日终运行）；\(cleanRuns.count) 次运行")
        #expect(Self.value(flakyCtx, MetricCatalog.inputTokens)?.conditions == "引擎 claude-code:scripted；每小时屏幕活动（含日终运行）；\(flakyRuns.count) 次运行")
    }

    @Test("measurements the baseline does not have do not make check incomplete")
    func addedMeasurementsAndCheck() throws {
        // 基线里没有新增的指标；新运行里它们有数值、或是合法的 N/A、或是没有测。`check` 的规则没有改：必要的测量 = 基线里有数值的。
        let recall = MetricWriter(MetricCatalog.memoryRecall, datasets: ["d"]).ratio(8, 10)
        func result(_ id: String, _ measurements: [AmaiBenchmark.Measurement]) -> BenchResult {
            var r = BenchResult(runId: id, label: id, startedAt: Date(timeIntervalSince1970: 0), gitCommit: "abc", gitDirty: false, machine: "m", repeats: 1,
                                options: ["engine": "none", "items": EvalItem.allCases.map(\.rawValue).joined(separator: ","), "scenarios": "all"])
            r.datasets = [BenchDataset(id: "d", kind: "synthetic", path: "p", sha256: "a", title: "t", facts: 1, mode: "perception")]
            r.finishedAt = Date(timeIntervalSince1970: 60)
            r.measurements = measurements
            r.gates = []
            return r
        }
        var base = result("base", [recall])
        // 旧基线的目录里没有新增的指标定义。
        base.catalog = base.catalog.filter { !ReferenceBuilder.addedAfterReference.contains($0.id) }
        let cpu = MetricWriter(MetricCatalog.processCpuSeconds, datasets: ["d"], conditions: "每小时屏幕活动；评测机器上测得")
        let new = result("new", [
            recall, cpu.value(12, variant: "阶段=bridge+store；进程=Client"), cpu.notApplicable("没有 Host 进程", variant: "阶段=bridge+store；进程=Host"),
            MetricWriter(MetricCatalog.totalInputTokens, datasets: ["d"]).missing("没有选择记忆生成引擎"),
        ])
        let deltas = BenchCompare.compare(base: base, new: new)
        let outcome = BenchCompare.check(base: base, new: new, deltas: deltas)
        #expect(outcome.incomplete.isEmpty && outcome.regressions.isEmpty && outcome.exitCode == 0)
    }

    @Test("the 0.3.0 baseline in the repository is untouched and still loads")
    func baselineUntouched() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let base = try Bench.load(repository.appendingPathComponent("eval/benchmark/results/20261213-231447-baseline-0.3.0-r3"))
        #expect(base.measurements.count == 138 && base.catalog.count == 68)
        // 现在的目录是基线目录的超集：基线里每个指标的定义、公式、单位都没有变（`compare` 的第 3 步比较的就是这三项）。
        for old in base.catalog {
            let now = try #require(MetricCatalog.spec(old.id))
            #expect(now.definition == old.definition && now.formula == old.formula && now.unit == old.unit, "\(old.id) 的定义与基线不同")
        }
        #expect(Set(MetricCatalog.all.map(\.id)).subtracting(base.catalog.map(\.id)) == ReferenceBuilder.addedAfterReference)
    }

    @Test("the interface's principals and levels name the same things as the store's")
    func mapping() throws {
        let pairs: [(SUTPrincipal, AccessPrincipal)] = [
            (.owner, .owner), (.assistant, .assistant), (.onDevice("amai-bench"), .onDevice("amai-bench")),
            (.cloudEngine("claude-code"), .cloudEngine("claude-code")), (.external("mcp:x"), .external("mcp:x")),
        ]
        for (dto, product) in pairs {
            #expect(InProcessSUT.principal(dto) == product)
            // 越权案例的说明里写的是这个标识：两边必须逐字相同。
            #expect(dto.identifier == product.identifier)
        }
        #expect(InProcessSUT.scope(.observation) == .observation && InProcessSUT.scope(.activity) == .activity && InProcessSUT.scope(.memory("work")) == .memory("work"))
        for level in PrivacyLevel.allCases { #expect(try InProcessSUT.level(level.rawValue) == level) }
        #expect(try InProcessSUT.level(nil) == nil)
        #expect(SUTLevel.l0 == PrivacyLevel.shareable.rawValue && SUTLevel.l4 == PrivacyLevel.cloudProhibited.rawValue)
        #expect(throws: SUTError.self) { try InProcessSUT.level(9) }
    }

    @Test("the privacy classification run through the interface scores the same items as the direct E11 driver")
    func privacyClassification() async throws {
        // 对照：AmaiPrivacyEval 里直接构造 Bridge、数据库与批处理驱动的那一份（改造之前评测调用的就是它）。
        let direct = try await PrivacyClassifierEvaluation.run(classifier: RuleBaselinePrivacyClassifier())
        var driver = InProcessDriver()
        driver.classifierOverride = { RuleBaselinePrivacyClassifier() }
        let sut = try await driver.createStore(SUTStoreSpec(directory: nil, ingestOrigin: "e11"))
        let request = SUTClassificationDrainRequest(classifierModel: "rule")
        #expect(await sut.classifierIdentifier(request) == "rule-baseline-1")
        let viaInterface = try await PrivacyClassRun.run(EmbeddedPrivacyDatasets.privacyClassDev(), sut: sut, request: request)
        func describe(_ items: [PrivacyClassifierEvaluation.Item]) -> [String] {
            items.map { "\($0.kind.rawValue)|\($0.scenario)|\($0.gold)|\($0.predicted.map(String.init) ?? "-")|\($0.window)|\($0.text)" }
        }
        #expect(!direct.items.isEmpty && direct.items.contains { $0.predicted != nil })
        #expect(describe(viaInterface.items) == describe(direct.items))
        #expect(viaInterface.failedBatches == direct.failedBatches)
        // 计分函数是同一个：三项指标的分子分母相同。
        let a = PrivacyClassifierEvaluation.metrics(direct.items), b = PrivacyClassifierEvaluation.metrics(viaInterface.items)
        #expect(a.n == b.n && a.covered == b.covered && a.exact == b.exact && a.under == b.under && a.criticalUnder == b.criticalUnder && a.confusion == b.confusion)
    }
}
