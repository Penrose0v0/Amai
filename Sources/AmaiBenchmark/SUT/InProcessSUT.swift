import AmaiAgent
import AmaiAssistant
import AmaiBridge
import AmaiCloud
import AmaiCore
import AmaiInference
import AmaiMemory
import AmaiMemoryAgent
import AmaiPrivacy
import AmaiPrivacyEval
import AmaiQAEval
import AmaiSealing
import AmaiStore
import Foundation

// 进程内驱动：被测系统就是本进程里的 Swift 产品代码。
// 这里的每个方法都是改造之前评测直接做的那几步调用，原样搬过来；除了把结果换成接口的值类型之外不做任何事。

/// 进程内驱动的装配。测试用的替身（脚本化的执行器、固定回答的作答模型、规则分类器）从这里注入，不进接口。
public struct InProcessDriver: SUTDriver {
    public let name = "in-process"
    /// Claude Code 的转接进程：`[可执行文件, "mcp-relay"]`（amai-bench 自己提供这个子命令）。
    public var relay: [String] = []
    /// 测试用：代替记忆生成引擎的执行器。
    public var executorOverride: (@Sendable () -> any AgentExecutor)?
    /// 测试用：代替助手的作答模型。
    public var chatOverride: (@Sendable () -> any ChatModel)?
    /// 测试用：代替隐私分类器。
    public var classifierOverride: (@Sendable () -> any PrivacyClassifying)?

    public init() {}

    public func createStore(_ spec: SUTStoreSpec) async throws -> any SystemUnderTest {
        try InProcessSUT.verifyMappings()
        let database: AmaiDatabase
        if let directory = spec.directory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            database = try AmaiDatabase(directory: directory)
            if spec.writesSyntheticMarker {
                try Data("synthetic data written by amai-bench\n".utf8).write(to: directory.appendingPathComponent(NewPipelineStore.marker))
            }
        } else {
            database = try AmaiDatabase.inMemory()
        }
        return InProcessSUT(database: database, spec: spec, driver: self)
    }
}

/// 事后补做识别要用的感知一侧的东西（原始缓冲的读取、识别器、场景时钟）。
struct DeferredRecognitionContext: Sendable {
    var reader: any PerceptionReading
    var ocr: any TextRecognizer
    var clock: any AmaiClock
}

public final class InProcessSUT: SystemUnderTest, DeferredRecognitionSupporting, @unchecked Sendable {
    /// 白盒测试直接往库里写"记忆生成的产物"时用；评价器与 `ScenarioRunner` 不碰它。
    public let database: AmaiDatabase
    let spec: SUTStoreSpec
    let driver: InProcessDriver
    let bridge: ObservationBridge
    let toolLog = ToolCallLog()
    private let state = State()

    /// 用到才建的部件。
    private actor State {
        var windowIngest: WindowBatchIngest?
        var readClassification: ReadClassification?
        var assistant: Assistant?
        var classification: Classification?

        struct Assistant {
            var with: AssistantSession
            var bare: AssistantSession
        }

        struct Classification {
            var model: String
            var classifier: CountingClassifier
            var worker: PrivacyClassificationWorker
        }

        func ingest(_ make: () -> WindowBatchIngest) -> WindowBatchIngest {
            if let windowIngest { return windowIngest }
            let made = make()
            windowIngest = made
            return made
        }

        func set(_ value: ReadClassification?) { readClassification = value }
        func set(_ value: Assistant) { assistant = value }
        func set(_ value: Classification) { classification = value }
    }

    init(database: AmaiDatabase, spec: SUTStoreSpec, driver: InProcessDriver) {
        self.database = database
        self.spec = spec
        self.driver = driver
        bridge = ObservationBridge(store: database, origin: spec.ingestOrigin ?? ObservationBridge.batchOrigin)
    }

    static func principal(_ p: SUTPrincipal) -> AccessPrincipal {
        switch p {
        case .owner: return AccessPrincipal.owner
        case .onDevice(let name): return AccessPrincipal.onDevice(name)
        case .cloudEngine(let name): return AccessPrincipal.cloudEngine(name)
        case .external(let name): return AccessPrincipal.external(name)
        case .assistant: return AccessPrincipal.assistant
        }
    }

    static func scope(_ s: SUTScope) -> AccessScope {
        switch s {
        case .observation: return AccessScope.observation
        case .activity: return AccessScope.activity
        case .memory(let category): return AccessScope.memory(category)
        }
    }

    static func derivedRef(_ ref: SUTDerivedRef) -> DerivedRef {
        switch ref {
        case .memory(let id): return DerivedRef.memory(id)
        case .activity(let id): return DerivedRef.activity(id)
        }
    }

    static func level(_ level: SUTPrivacyLevel?) throws -> PrivacyLevel? {
        guard let level else { return nil }
        guard let value = PrivacyLevel(rawValue: level) else { throw SUTError.unsupported("隐私等级 \(level)") }
        return value
    }

    /// 接口的值与存储层的值之间的对应，在每次建库时核对一遍：对应错了，访问主体或等级就换了一个，
    /// 读到的范围随之改变而不报任何错，测出来的数字是另一个问题的答案。
    static func verifyMappings() throws {
        let principals: [(SUTPrincipal, AccessPrincipal)] = [
            (.owner, .owner), (.assistant, .assistant), (.onDevice("a"), .onDevice("a")), (.cloudEngine("b"), .cloudEngine("b")), (.external("c"), .external("c")),
        ]
        for (dto, product) in principals where principal(dto) != product || dto.identifier != product.identifier {
            throw SUTError.mapping("访问主体 \(dto.identifier) 被对应成了 \(principal(dto).identifier)")
        }
        let scopes: [(SUTScope, AccessScope)] = [(.observation, .observation), (.activity, .activity), (.memory("work"), .memory("work"))]
        for (dto, product) in scopes where scope(dto) != product {
            throw SUTError.mapping("授权范围 \(dto) 被对应成了 \(scope(dto).storageValue)")
        }
        for product in PrivacyLevel.allCases where try level(product.rawValue) != product {
            throw SUTError.mapping("隐私等级 \(product.rawValue) 的对应不对")
        }
        guard derivedRef(.memory("m")) == .memory("m"), derivedRef(.activity("a")) == .activity("a") else { throw SUTError.mapping("派生数据的引用对应不对") }
        let targets: [(EvidenceTarget, SUTEvidenceLink.Target)] = [(.activity("a"), .activity("a")), (.observation("o"), .observation("o")), (.block(7), .block(7))]
        for (product, dto) in targets where evidenceTarget(product) != dto {
            throw SUTError.mapping("证据的终点 \(product.kind) 的对应不对")
        }
    }

    static func evidenceTarget(_ target: EvidenceTarget) -> SUTEvidenceLink.Target {
        switch target {
        case .activity(let id): return SUTEvidenceLink.Target.activity(id)
        case .observation(let id): return SUTEvidenceLink.Target.observation(id)
        case .block(let id): return SUTEvidenceLink.Target.block(id)
        }
    }

    // MARK: A. 生命周期

    public func destroyStore() async {
        if let directory = spec.directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: B. 提交批次

    private func windowIngest() async -> WindowBatchIngest {
        let bridge = bridge, storesImages = spec.storesImages
        return await state.ingest {
            var options = WindowBatchIngest.Options()
            options.storesImages = storesImages
            return WindowBatchIngest(bridge: bridge, options: options)
        }
    }

    @discardableResult
    public func submitBatch(_ batch: CaptureBatch, path: SUTIngestPath) async throws -> SUTIngestReceipt {
        switch path {
        // 窗口级采集的接收方：内部先封装文字、入库，再把画面放进有界队列逐张封装后入库。
        case .windowBatch: try await windowIngest().receive(batch)
        // 直接入库：先封装（设备侧），再把已封装的批次交给存储（与 `ObservationBridge.receive` 相同的两步，拆开写以示边界）。
        case .direct:
            let sealed = bridge.sealer.seal(batch)
            try await bridge.ingest(sealed.batch, report: sealed.report)
        }
        // 耗时由评测在调用前后量（与改造之前量的是同一段：`receive` 的往返）。
        return SUTIngestReceipt()
    }

    public func waitIngestIdle() async {
        await state.windowIngest?.waitUntilIdle()
    }

    public func ingestStatistics() async -> SUTIngestStatistics {
        let s = await bridge.statistics
        var out = SUTIngestStatistics()
        out.batches = s.batches
        out.observations = s.observations
        out.newBlocks = s.newBlocks
        out.redactions = s.redactions
        out.withheldTexts = s.withheldTexts
        out.truncatedAXContents = s.truncatedAXContents
        out.duplicates = s.duplicates
        out.tombstoned = s.tombstoned
        out.deferredObservations = s.deferredObservations
        out.deferredCompleted = s.deferredCompleted
        out.deferredGone = s.deferredGone
        return out
    }

    func runDeferredRecognition(_ context: DeferredRecognitionContext) async -> (completed: Int, failed: Int) {
        var deferred = DeferredRecognizer.RunReport()
        var options = DeferredRecognizer.Options()
        options.dutyCycle = 1
        options.maxRecognitionsPerRun = 200
        let later = DeferredRecognizer(
            dependencies: .init(reader: context.reader, ocr: context.ocr, sink: bridge, sealer: bridge.sealer, clock: context.clock),
            options: options
        )
        for _ in 0..<20 {
            let report = await later.runOnce()
            deferred.recognized += report.recognized
            deferred.completed += report.completed
            deferred.failed += report.failed
            deferred.expired += report.expired
            if report.completed == 0, report.recognized == 0 { break }
        }
        return (deferred.completed, deferred.failed + deferred.expired)
    }

    // MARK: C. 读感知数据

    public func observation(id: String, as principal: SUTPrincipal) async throws -> SUTObservation? {
        guard let detail = try await database.observation(id: id, as: Self.principal(principal)) else { return nil }
        func block(_ b: ObservationBlock) -> SUTBlock { SUTBlock(id: b.id, text: b.text, privacyLevel: b.privacyLevel?.rawValue, role: b.role) }
        return SUTObservation(
            id: detail.id, wallTime: detail.wallTime, appName: detail.appName, bundleId: detail.bundleId, windowTitle: detail.windowTitle,
            appPrivacyLevel: detail.appPrivacyLevel?.rawValue, titlePrivacyLevel: detail.titlePrivacyLevel?.rawValue, isFocused: detail.isFocused,
            blocks: detail.blocks.map(block), axBlocks: detail.axBlocks.map(block), redactionCount: detail.redactionCount
        )
    }

    // MARK: D. 概览

    public func overview(_ request: SUTOverviewRequest, as principal: SUTPrincipal) async throws -> SUTOverview {
        let started = DispatchTime.now().uptimeNanoseconds
        let overview = try await database.perceptionOverview(
            from: request.from, to: request.to, budget: .characters(request.budgetCharacters), as: Self.principal(principal)
        )
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        func excerpt(_ e: PerceptionOverview.Excerpt) -> SUTOverview.Excerpt { .init(text: e.text, observationId: e.observationId, isDraft: e.isDraft) }
        let rendered: String
        if let identifier = request.renderTimeZone {
            guard let zone = TimeZone(identifier: identifier) else { throw SUTError.unsupported("时区 \(identifier)") }
            rendered = overview.rendered(timeZone: zone)
        } else {
            rendered = overview.rendered()
        }
        return SUTOverview(
            captureCount: overview.statistics.captureCount,
            apps: overview.statistics.apps.map { .init(appName: $0.appName, seconds: $0.seconds) },
            segments: overview.segments.map { segment in
                SUTOverview.Segment(
                    observationIds: segment.observationIds, groupedByWindow: segment.groupedByWindow,
                    contexts: segment.contexts.map { .init(appName: $0.appName, windowTitle: $0.windowTitle) }, contextCount: segment.contextCount,
                    excerpts: segment.excerpts.map(excerpt),
                    windows: segment.windows.map { .init(appName: $0.appName, windowTitle: $0.windowTitle, observationIds: $0.observationIds, excerpts: $0.excerpts.map(excerpt)) },
                    backgroundWindows: segment.backgroundWindows.map {
                        .init(observationId: $0.observationId, appName: $0.appName, windowTitle: $0.windowTitle, excerpt: $0.excerpt.map(excerpt))
                    }
                )
            },
            rendered: rendered, serverMilliseconds: ms
        )
    }

    // MARK: E. 检索

    public func searchObservations(_ query: SUTObservationQuery, as principal: SUTPrincipal) async throws -> SUTSearchResult {
        var request = ObservationQuery()
        request.keywords = query.keywords
        request.match = query.match == .any ? .any : .all
        request.limit = query.limit
        request.offset = query.offset
        let started = DispatchTime.now().uptimeNanoseconds
        let hits = try await database.searchObservations(request, as: Self.principal(principal))
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        return SUTSearchResult(hits: hits.map { SUTObservationHit(id: $0.id, firstSeen: $0.firstSeen, excerpt: $0.excerpt) }, serverMilliseconds: ms)
    }

    // MARK: F. 记忆生成

    public func generationDefaults() async -> SUTGenerationDefaults {
        SUTGenerationDefaults(dayCloseGrace: GenerationPlanner.Configuration().dayCloseGrace)
    }

    public func planGeneration(_ request: SUTGenerationPlanRequest) async throws -> SUTGenerationWindow? {
        guard let zone = TimeZone(identifier: request.timeZone) else { throw SUTError.unsupported("时区 \(request.timeZone)") }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var configuration = GenerationPlanner.Configuration()
        if let span = request.maxIncrementalSpan { configuration.maxIncrementalSpan = span }
        let run = GenerationPlanner(configuration: configuration, calendar: calendar).nextRun(
            now: request.now, incrementalCursor: request.incrementalCursor, dayCloseCursor: request.dayCloseCursor, ingestedUntil: request.ingestedUntil,
            nextAfterIncremental: request.nextAfterIncremental, nextAfterDayClose: request.nextAfterDayClose
        )
        return run.map { SUTGenerationWindow(mode: $0.mode.rawValue, start: $0.start, end: $0.end) }
    }

    public func enableReadClassification(engine: GenerationEngine) async throws -> Bool {
        // 测试用的替身执行器没有可用的分类器：与改造之前相同，不开启。
        guard driver.executorOverride == nil else { return false }
        let made = try await ReadClassificationBench.make(engine: engine, store: NewPipelineStore(directory: spec.directory ?? FileManager.default.temporaryDirectory, database: database))
        await state.set(made)
        return made != nil
    }

    public func runGeneration(_ request: SUTGenerationRequest) async -> SUTGenerationRecord {
        var out = SUTGenerationRecord()
        out.status = AmaiAgent.AgentRunStatus.failed.rawValue
        do {
            guard let mode = GenerationMode(rawValue: request.window.mode) else { throw SUTError.unsupported("运行模式 \(request.window.mode)") }
            guard let zone = TimeZone(identifier: request.timeZone) else { throw SUTError.unsupported("时区 \(request.timeZone)") }
            // 每次运行新建一个执行器（Claude Code 每次运行是一个新的子进程），外面包一层旁听。
            let executor = TracingExecutor(inner: try driver.executorOverride?() ?? request.engine.makeExecutor(relay: driver.relay), log: toolLog)
            var configuration = MemoryGenerationTask.Configuration()
            configuration.readClassification = await state.readClassification
            let task = MemoryGenerationTask(
                database: database, executor: executor, language: request.language == "en" ? .en : .zhHans, timeZone: zone, configuration: configuration
            )
            let outcome = try await task.run(GenerationRun(mode: mode, start: request.window.start, end: request.window.end))
            let record = outcome.result.record
            out.status = record.status.rawValue
            out.failure = record.failure?.rawValue ?? record.errorType
            out.steps = record.steps
            out.toolCalls = record.toolCalls
            out.invalidToolCalls = record.invalidToolCalls
            out.inputTokens = record.usage.inputTokens
            out.cachedInputTokens = record.usage.cachedInputTokens
            out.outputTokens = record.usage.outputTokens
            out.writesAccepted = outcome.writesAccepted
            out.writesRejected = outcome.writesRejected
            out.promptDigest = record.promptDigest
            out.toolsDigest = record.toolsDigest
            for write in (try? await database.runWrites(runId: outcome.runID, as: .owner)) ?? [] where !write.accepted {
                out.rejectReasons[write.rejectReason ?? "rejected", default: 0] += 1
            }
        } catch {
            out.error = String(describing: type(of: error)) + ": \(error)"
        }
        return out
    }

    public func releaseEngine(_ engine: GenerationEngine) async {
        // 替身执行器没有加载任何模型。
        if driver.executorOverride == nil { await engine.unload() }
    }

    // MARK: G. 读活动、记忆、人物、证据链

    static func activity(_ a: ActivityRecord) -> SUTActivity {
        SUTActivity(
            id: a.id, day: a.day, start: a.start, end: a.end, title: a.title, summary: a.summary, category: a.category, apps: a.apps,
            confidence: a.confidence, origin: a.origin, status: a.status.rawValue, privacyLevel: a.privacyLevel?.rawValue
        )
    }

    static func memory(_ m: MemoryRecord) -> SUTMemory {
        SUTMemory(
            id: m.id, category: m.category, section: m.section, text: m.text, attributes: m.attributes, sourceDays: m.sourceDays, position: m.position,
            status: SUTMemoryStatus(rawValue: m.status.rawValue) ?? .active, mergedInto: m.mergedInto, origin: m.origin, privacyLevel: m.privacyLevel?.rawValue
        )
    }

    public func searchActivities(_ query: SUTActivityQuery, as principal: SUTPrincipal) async throws -> [SUTActivity] {
        var request = ActivityQuery()
        request.from = query.from
        request.to = query.to
        request.limit = query.limit
        request.offset = query.offset
        return try await database.searchActivities(request, as: Self.principal(principal)).map(Self.activity)
    }

    public func searchMemories(_ query: SUTMemoryQuery, as principal: SUTPrincipal) async throws -> [SUTMemory] {
        var request = MemoryQuery()
        request.statuses = Set(query.statuses.compactMap { MemoryStatus(rawValue: $0.rawValue) })
        request.limit = query.limit
        request.offset = query.offset
        return try await database.searchMemories(request, as: Self.principal(principal)).map(Self.memory)
    }

    public func people(as principal: SUTPrincipal) async throws -> [SUTPerson] {
        try await database.searchPeople(PersonQuery(), as: Self.principal(principal)).map {
            SUTPerson(id: $0.id, displayName: $0.displayName, aliases: $0.aliases, attributes: $0.attributes)
        }
    }

    public func memories(ofPerson id: String, as principal: SUTPrincipal) async throws -> [SUTMemory]? {
        try await database.memories(ofPerson: id, as: Self.principal(principal))?.map(Self.memory)
    }

    public func evidence(of source: SUTDerivedRef, as principal: SUTPrincipal) async throws -> [SUTEvidenceLink]? {
        return try await database.evidence(of: Self.derivedRef(source), as: Self.principal(principal))?.links.map { link in
            SUTEvidenceLink(target: Self.evidenceTarget(link.target), state: link.state.rawValue)
        }
    }

    public func blockEvidence(id: Int64, as principal: SUTPrincipal) async throws -> SUTBlockEvidence? {
        try await database.blockEvidence(id: id, as: Self.principal(principal)).map { SUTBlockEvidence(appName: $0.appName, windowTitle: $0.windowTitle, text: $0.text) }
    }

    // MARK: H. 运行的转录与记账

    public func toolCallTranscript() async -> [ToolCallRecord] { await toolLog.calls }

    public func classificationStatistics() async throws -> [SUTClassificationGroup] {
        try await database.privacyClassificationStats(since: .distantPast).groups.map {
            SUTClassificationGroup(
                trigger: $0.trigger, events: $0.events, failed: $0.failed, partial: $0.partial, inputTokens: $0.inputTokens,
                cachedInputTokens: $0.cachedInputTokens, outputTokens: $0.outputTokens
            )
        }
    }

    // MARK: I. 助手问答

    /// 两个会话（提供 / 不提供 Amai 上下文）共用一个作答模型，第一次提问时建好。
    private func assistant(_ request: SUTAskRequest) async throws -> State.Assistant {
        if let made = await state.assistant { return made }
        guard let zone = TimeZone(identifier: request.timeZone) else { throw SUTError.unsupported("时区 \(request.timeZone)") }
        let work = (spec.scratch ?? FileManager.default.temporaryDirectory).appendingPathComponent("qa", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        // 助手读得到的分区：新安装的默认授权（综合、工作、目标、活动记录、屏幕历史开放到 L1）。
        let access = AssistantAccess.default
        var categories = Set(access.memoryCategories.compactMap(MemoryCategory.init(rawValue:)))
        if access.grantsActivity { categories.insert(.daily) }
        let indexRoot = work.appendingPathComponent("recall", isDirectory: true)
        try FileManager.default.createDirectory(at: indexRoot, withIntermediateDirectories: true)
        let index = MemoryIndex(root: indexRoot, database: try MemoryIndexDatabase(path: work.appendingPathComponent("recall.sqlite").path), timeZone: zone)
        let source = DatabaseMemorySource(database: database, principal: .assistant, categories: categories, index: index, embedder: nil, timeZone: zone)
        let model = try driver.chatOverride?() ?? QARunnerV2.chat(request.model, work: work, judge: false)
        let clock = QAFixedClock(date: request.now)
        let made = State.Assistant(
            with: AssistantSession(model: model, memorySource: source, live: nil, builder: ContextBuilder(language: request.language), clock: clock),
            bare: AssistantSession(model: model, memorySource: nil, live: nil, builder: ContextBuilder(language: request.language), clock: clock)
        )
        await state.set(made)
        return made
    }

    public func ask(_ request: SUTAskRequest) async throws -> SUTAnswer {
        let sessions = try await assistant(request)
        let turn = await AssistantSessionResponder(session: request.withMemory ? sessions.with : sessions.bare).ask(request.question, startsConversation: request.startsConversation)
        var out = SUTAnswer()
        out.answer = turn.answer
        out.error = turn.error
        out.sources = turn.sources.map { SUTMemorySource(file: $0.file, section: $0.section, date: $0.date) }
        out.prompt = turn.prompt
        out.prepareMs = turn.prepareMs
        out.totalMs = turn.totalMs
        out.preparationMs = turn.preparationMs
        out.memoryMs = turn.memoryMs
        out.firstTextMs = turn.firstTextMs
        return out
    }

    public func releaseAssistant(model: QAOptions.Model) async {
        if driver.chatOverride == nil, case .mlx(let tag) = model { await MLXModelProvider(modelTag: tag).unload(reason: "benchmark qa answering finished") }
    }

    // MARK: J. 授权、等级、摆放、分类

    public func authorizeCloudEngine(_ name: String) async throws {
        try await database.authorizeCloudEngine(name)
    }

    public func syncAssistantDefaultGrants() async throws {
        try await database.syncAssistantGrants(.default)
    }

    public func setGrant(principal: SUTPrincipal, scope: SUTScope, maxLevel: SUTPrivacyLevel, sensitiveConfirmed: Bool) async throws {
        guard let level = try Self.level(maxLevel) else { return }
        try await database.setGrant(principal: Self.principal(principal), scope: Self.scope(scope), maxLevel: level, sensitiveConfirmed: sensitiveConfirmed)
    }

    public func setContextPrivacy(observationId: String, field: String, level: SUTPrivacyLevel?) async throws {
        guard let field = AmaiDatabase.ContextField(rawValue: field) else { throw SUTError.unsupported("字段 \(field)") }
        _ = try await database.setContextPrivacy(observationId: observationId, field: field, level: try Self.level(level), basis: .user)
    }

    public func setBlockPrivacy(ids: [Int64], level: SUTPrivacyLevel?) async throws {
        _ = try await database.setBlockPrivacy(ids: ids, level: try Self.level(level), basis: .user)
    }

    public func placeActivity(_ a: SUTActivityPlacement) async throws {
        let verdict = PrivacyVerdict(level: try Self.level(a.level), basis: .rule(a.rule))
        _ = try await database.upsertActivity(
            ActivityWrite(day: a.day, start: a.start, end: a.end, title: a.title, summary: a.summary, category: a.category, apps: a.apps,
                          confidence: a.confidence, privacy: .fixed(verdict)),
            by: .system(a.rule)
        )
    }

    public func placeMemory(_ m: SUTMemoryPlacement) async throws {
        let verdict = PrivacyVerdict(level: try Self.level(m.level), basis: .rule(m.rule))
        _ = try await database.createMemory(MemoryWrite(category: m.category, section: m.section, text: m.text, privacy: .fixed(verdict)), by: .importer)
    }

    /// 记下分类器被调用了几批、失败几批（改造之前由 `PrivacyClassifierEvaluation.Timing` 记）。
    final class CountingClassifier: PrivacyClassifying, @unchecked Sendable {
        let inner: any PrivacyClassifying
        private let lock = NSLock()
        private var calls = 0, failed = 0

        init(_ inner: any PrivacyClassifying) { self.inner = inner }
        var identifier: String { inner.identifier }
        var counts: (calls: Int, failed: Int) { lock.withLock { (calls, failed) } }

        func classify(_ batch: PrivacyClassificationBatch) async throws -> PrivacyClassificationResult {
            do {
                let result = try await inner.classify(batch)
                lock.withLock { calls += 1 }
                return result
            } catch {
                lock.withLock { calls += 1; failed += 1 }
                throw error
            }
        }
    }

    private func resolveClassifier(_ model: String) -> (any PrivacyClassifying)? {
        if let override = driver.classifierOverride { return override() }
        var config = ConsolidationModelConfiguration()
        config.mode = .claudeCode
        config.claudeCodeModel = model
        // 与 App 相同的分类器：记忆模型 + 按顺序输出（p6 标准），经外发闸门。
        guard case .available(let resolved) = MemoryEngineClassifierFactory.make(config, context: .init(keychain: KeychainStore())) else { return nil }
        return resolved.classifier
    }

    private func classification(_ model: String) async -> State.Classification? {
        if let made = await state.classification, made.model == model { return made }
        guard let classifier = resolveClassifier(model) else { return nil }
        let counting = CountingClassifier(classifier)
        // 评测用的批处理驱动的设置（立即重试、达到上限后停在长间隔），与 E11 相同。
        let worker = PrivacyClassificationWorker(dependencies: .init(store: database, classifier: counting), options: PrivacyClassifierEvaluation.Configuration().worker)
        let made = State.Classification(model: model, classifier: counting, worker: worker)
        await state.set(made)
        return made
    }

    public func classifierIdentifier(_ request: SUTClassificationDrainRequest) async -> String? {
        await classification(request.classifierModel)?.classifier.identifier
    }

    public func drainClassificationQueue(_ request: SUTClassificationDrainRequest) async throws -> SUTClassificationDrainReport {
        guard let made = await classification(request.classifierModel) else { throw SUTError.unsupported("分类器 \(request.classifierModel) 不可用") }
        let before = made.classifier.counts
        // 反复做到没有可做的为止。
        for _ in 0..<10_000 {
            let report = await made.worker.runOnce()
            if report.batches == 0 && report.reused == 0 { break }
        }
        let after = made.classifier.counts
        var out = SUTClassificationDrainReport()
        out.classifierCalls = after.calls - before.calls
        out.failedClassifierCalls = after.failed - before.failed
        return out
    }

    // MARK: K. 统计与字节

    public func storeStatistics() async throws -> SUTStoreStatistics {
        let s = try await database.statistics()
        var out = SUTStoreStatistics()
        out.blocks = s.blocks
        out.blockBytes = s.blockBytes
        out.axBlockBytes = s.axBlockBytes
        out.indexBytes = s.indexBytes
        out.imageBytes = s.imageBytes
        out.unclassifiedBlocks = s.unclassifiedBlocks
        return out
    }

    public func storeDirectoryBytes() async -> Int64 {
        spec.directory.map(directoryBytes) ?? 0
    }

    public func storeContains(_ needles: [Data]) async -> [Bool] {
        guard let directory = spec.directory else { return needles.map { _ in false } }
        var bytes = Data()
        let files = (FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        for url in files where !url.hasDirectoryPath && url.pathExtension != "heic" { bytes.append((try? Data(contentsOf: url)) ?? Data()) }
        return needles.map { bytes.range(of: $0) != nil }
    }

    // MARK: L. 资源

    public func hostProcessIdentifiers() async -> [Int32] { [] }

    public func resourceReading() async -> SUTResourceReading? { nil }
}
