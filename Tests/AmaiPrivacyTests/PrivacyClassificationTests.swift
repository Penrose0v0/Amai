import AmaiCore
import AmaiPrivacyEval
import AmaiStore
import Foundation
import Testing
@testable import AmaiPrivacy
import AmaiBridge

/// 异步 L0–L3 分类：队列与重试、只升不降与用户优先（经由存储层）、L4 不进入分类输入、批次之外的标识被丢弃、
/// 解析失败重试、复用、分类失败不影响写入、并发与取消。全部是合成数据。
@Suite("Async privacy classification")
struct PrivacyClassificationTests {
    // MARK: - 支持

    /// 写入一个窗口（一次采集）。返回感知数据的标识。行按顺序排在不同的位置；`shift` 把整体下移（同样的文字换了位置）。
    @discardableResult
    static func ingest(
        _ bridge: ObservationBridge, app: String = "Notes", bundle: String = "com.apple.Notes", title: String? = "plan",
        lines: [String], at seconds: TimeInterval = 0, shift: Double = 0
    ) async throws -> String {
        let id = UUID()
        let ocr = OCRResult(lines: lines.enumerated().map { index, text in
            OCRLine(text: text, confidence: 0.9, box: OCRBox(x: 0.1, y: 0.05 * Double(index) + shift, width: 0.5, height: 0.03))
        })
        try await bridge.ingest(CaptureBatch(
            id: CaptureBatch.makeId(at: at(seconds)), wallTime: at(seconds), monoTime: UInt64(seconds * 1e9) + 1,
            trigger: CaptureTrigger(.click),
            surfaces: [CapturedSurface(id: id, scope: .window, windowId: 1, appName: app, bundleId: bundle, windowTitle: title, isFocused: true, text: .fresh(ocr))]
        ))
        return id.uuidString
    }

    static func setup() throws -> (AmaiDatabase, ObservationBridge) {
        let database = try AmaiDatabase.inMemory()
        return (database, ObservationBridge(store: database, origin: "test"))
    }

    static func levels(_ database: AmaiDatabase, _ observation: String) async throws -> [String: PrivacyLevel?] {
        let detail = try #require(try await database.observation(id: observation, as: .owner))
        return Dictionary(detail.blocks.map { ($0.text, $0.privacyLevel) }, uniquingKeysWith: { a, _ in a })
    }

    static func options() -> PrivacyClassificationWorker.Options {
        var options = PrivacyClassificationWorker.Options()
        options.dutyCycle = 1
        return options
    }

    /// 可编程的假分类器：记下每一批，按给定的函数回答。
    final class FakeClassifier: PrivacyClassifying, @unchecked Sendable {
        let identifier: String
        private let lock = NSLock()
        private var seen: [PrivacyClassificationBatch] = []
        var answer: @Sendable (PrivacyClassificationBatch) async throws -> PrivacyClassificationResult

        init(identifier: String = "fake", answer: @escaping @Sendable (PrivacyClassificationBatch) async throws -> PrivacyClassificationResult) {
            self.identifier = identifier
            self.answer = answer
        }

        var batches: [PrivacyClassificationBatch] { lock.withLock { seen } }

        func classify(_ batch: PrivacyClassificationBatch) async throws -> PrivacyClassificationResult {
            lock.withLock { seen.append(batch) }
            return try await answer(batch)
        }

        /// 每个目标都给同一个等级。
        static func constant(_ level: PrivacyLevel, identifier: String = "fake") -> FakeClassifier {
            FakeClassifier(identifier: identifier) { batch in
                PrivacyClassificationResult(levels: Dictionary(uniqueKeysWithValues: batch.targets.map { ($0, level) }))
            }
        }
    }

    /// 固定回复的 ChatModel。
    struct ScriptedChatModel: ChatModel {
        let identifier = "scripted"
        let sendsDataOffDevice = false
        let supportsImages = false
        let supportsTools = false
        let reply: @Sendable (ChatRequest) -> String

        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
            let text = reply(request)
            return AsyncThrowingStream { continuation in
                continuation.yield(.text(text))
                continuation.yield(.finished(ChatUsage(inputTokens: 10, outputTokens: 5, cachedInputTokens: 4)))
                continuation.finish()
            }
        }
    }

    // MARK: - 队列

    /// 换了分类器（模型或提示词版本，包括跨重启）：旧分类器记下的失败与退避被清掉，新分类器的保留。
    @Test func retriesOfOtherClassifiersAreClearedOnChange() async throws {
        let (database, bridge) = try Self.setup()
        try await Self.ingest(bridge, title: "a", lines: ["第一个窗口的一行"])
        try await Self.ingest(bridge, title: "b", lines: ["第二个窗口的一行"], at: 10)
        let contexts = try await database.pendingPrivacyContexts(now: Date(), limit: 10).map(\.contextId)
        #expect(contexts.count == 2)
        let later: @Sendable (Int) -> Date = { _ in Date().addingTimeInterval(3600) }
        try await database.recordPrivacyClassificationFailure(contextIds: [contexts[0]], error: "timeout", classifier: "old#p2", retryAfter: later, now: Date())
        try await database.recordPrivacyClassificationFailure(contextIds: [contexts[1]], error: "timeout", classifier: "new#p3", retryAfter: later, now: Date())
        #expect(try await database.privacyClassificationStatus(maxAttempts: 4).backingOff == 2)
        try await database.resetPrivacyClassificationRetries(except: "new#p3")
        #expect(try await database.privacyClassificationStatus(maxAttempts: 4).backingOff == 1)
        #expect(try await database.pendingPrivacyContexts(now: Date(), limit: 10).map(\.contextId) == [contexts[0]])
    }

    @Test func l4AndUserSetContentNeverEnterTheClassifierInput() async throws {
        let (database, bridge) = try Self.setup()
        let obs = try await Self.ingest(bridge, lines: ["普通的一行", "数据库密码：hunter2", "另一行"])
        let ids = try #require(try await database.observation(id: obs, as: .owner)).blocks
        let userBlock = try #require(ids.first { $0.text == "另一行" })
        _ = try await database.setBlockPrivacy(ids: [userBlock.id], level: .shareable, basis: .user)
        // 密码管理器里的窗口：标题也是 L4，内容整块 L4。
        try await Self.ingest(bridge, app: "1Password", bundle: "com.1password.1password", title: "Vault", lines: ["GitHub"], at: 10)

        let fake = FakeClassifier.constant(.personal)
        let worker = PrivacyClassificationWorker(dependencies: .init(store: database, classifier: fake), options: Self.options())
        await worker.runOnce()
        let texts = fake.batches.flatMap { $0.windows.flatMap { $0.blocks.map(\.text) } }
        let titles = fake.batches.flatMap { $0.windows.compactMap(\.windowTitle) }
        #expect(texts.contains("普通的一行"))
        #expect(!texts.contains { $0.contains("hunter2") })
        #expect(!texts.contains("GitHub"))
        #expect(!titles.contains("Vault"))
        // 用户设定的块不在待分类之列，也不被改写。
        #expect(!fake.batches.flatMap { $0.windows.flatMap(\.pendingBlockIds) }.contains(userBlock.id))
        let levels = try await Self.levels(database, obs)
        #expect(levels["另一行"] == .shareable)
        #expect(levels["数据库密码：hunter2"] == .cloudProhibited)
        #expect(levels["普通的一行"] == .personal)
        let detail = try #require(try await database.observation(id: obs, as: .owner))
        #expect(detail.appPrivacyLevel == .personal && detail.titlePrivacyLevel == .personal)
        // 1Password 的应用字段（"用了这个应用"）不属于 L4 检测的对象，进入分类；标题与内容不进入。
        let status = try await database.privacyClassificationStatus(maxAttempts: 4)
        #expect(status.pendingBlocks == 0 && status.pendingFields == 0)
    }

    @Test func modelLevelsOnlyFillOrRaiseAndTheMemoryAgentCanStillRaise() async throws {
        let (database, bridge) = try Self.setup()
        let obs = try await Self.ingest(bridge, lines: ["一", "二"])
        let blocks = try #require(try await database.observation(id: obs, as: .owner)).blocks
        // 记忆生成 Agent 先给了"二"一个更高的等级。
        _ = try await database.setBlockPrivacy(ids: [blocks[1].id], level: .sensitive, basis: .model("memory-agent"))
        let worker = PrivacyClassificationWorker(
            dependencies: .init(store: database, classifier: FakeClassifier.constant(.shareable)), options: Self.options()
        )
        await worker.runOnce()
        var levels = try await Self.levels(database, obs)
        #expect(levels["一"] == .shareable)
        #expect(levels["二"] == .sensitive)
        // 之后 Agent 仍能调高分类器给的等级；分类器（或另一个模型）不能把它调回去。
        #expect(try await database.setBlockPrivacy(ids: [blocks[0].id], level: .restricted, basis: .model("memory-agent")) == 1)
        #expect(try await database.setBlockPrivacy(ids: [blocks[0].id], level: .shareable, basis: .model("fake")) == 0)
        levels = try await Self.levels(database, obs)
        #expect(levels["一"] == .restricted)
    }

    @Test func idsOutsideTheBatchAreDiscarded() async throws {
        let (database, bridge) = try Self.setup()
        let a = try await Self.ingest(bridge, title: "A", lines: ["甲"])
        let b = try await Self.ingest(bridge, title: "B", lines: ["乙"], at: 5)
        let blockA = try #require(try await database.observation(id: a, as: .owner)).blocks[0].id
        let blockB = try #require(try await database.observation(id: b, as: .owner)).blocks[0].id
        // 一批只有一个窗口；回答里夹带另一个窗口的内容块与一个不存在的字段。
        let fake = FakeClassifier { batch in
            var levels = Dictionary(uniqueKeysWithValues: batch.targets.map { ($0, PrivacyLevel.personal) })
            let outsider = batch.targets.contains(.block(blockA)) ? blockB : blockA
            levels[.block(outsider)] = .shareable
            levels[.title(context: 999_999)] = .shareable
            return PrivacyClassificationResult(levels: levels)
        }
        var options = Self.options()
        options.windowsPerBatch = 1
        options.maxBatchesPerRun = 1
        let worker = PrivacyClassificationWorker(dependencies: .init(store: database, classifier: fake), options: options)
        await worker.runOnce()
        let first = fake.batches[0].windows[0]
        let other = first.observationId == a ? b : a
        let otherLevels = try await Self.levels(database, other)
        #expect(otherLevels.count == 1 && otherLevels.values.allSatisfy { $0 == nil })
        #expect(try await database.observation(id: other, as: .owner)?.titlePrivacyLevel == nil)
    }

    @Test func theChatModelClassifierMapsLocalRefsAndDropsEverythingElse() async throws {
        let window = PrivacyClassificationWindow(
            contextId: 7, observationId: "o", appName: "WeChat", bundleId: "com.tencent.xinWeChat", windowTitle: "妈妈",
            needsApp: true, needsTitle: true, contentBelongsToApp: true,
            blocks: [
                .init(id: 100, kind: "ocr_line", text: "已分类的上下文", pending: false),
                .init(id: 101, kind: "ocr_line", text: "妈妈：你爸这周复查", pending: true),
                .init(id: 102, kind: "ocr_line", text: "我：好的", pending: true),
            ]
        )
        let batch = PrivacyClassificationBatch(windows: [window])
        let rendered = PrivacyClassificationPrompt.render(batch, maxCharacters: 300)
        #expect(rendered.text.contains("[-] 已分类的上下文"))
        #expect(!rendered.text.contains("100") && !rendered.text.contains("101"))
        #expect(rendered.text.contains("[w1.1] 妈妈：你爸这周复查") && rendered.refs["w1.2"] == .block(102))
        let model = ScriptedChatModel { _ in
            """
            ```json
            {"levels":[{"ref":"w1.1","level":2,"reason":"private_message"},{"ref":"w1.2","level":1},{"ref":"w1.1","level":1},
             {"ref":"w1.app","level":1},{"ref":"w1.title","level":"L2"},{"ref":"w1.99","level":0},{"ref":"w2.app","level":0},
             {"ref":"w1.2","level":4},{"ref":1,"level":0}]}
            ```
            """
        }
        let result = try await ChatModelPrivacyClassifier(model: model).classify(batch)
        #expect(result.levels[.block(101)] == .sensitive)  // 重复给出时取高
        #expect(result.levels[.block(102)] == .personal)
        #expect(result.levels[.app(context: 7)] == .personal)
        #expect(result.levels[.title(context: 7)] == nil)  // 等级格式不对：丢弃
        #expect(result.levels[.block(100)] == nil)
        #expect(result.levels.count == 3)
        #expect(result.discarded == 5)  // "L2"、w1.99、w2.app、level 4、数字编号
        #expect(result.reasons[.block(101)] == .privateMessage)
        #expect(result.usage?.inputTokens == 10)
    }

    @Test func strictParsingRejectsProse() throws {
        let refs: [String: PrivacyTarget] = ["w1.1": .block(1)]
        #expect(throws: PrivacyClassificationError.unparseable) { try PrivacyClassificationPrompt.parse("Sure! Here: {\"levels\":[]}", refs: refs) }
        #expect(throws: PrivacyClassificationError.unparseable) { try PrivacyClassificationPrompt.parse("{\"items\":[]}", refs: refs) }
        #expect(throws: PrivacyClassificationError.unparseable) { try PrivacyClassificationPrompt.parse("{\"levels\":[", refs: refs) }
        let thought = try PrivacyClassificationPrompt.parse("<think>hmm</think>\n{\"levels\":[{\"ref\":\"w1.1\",\"level\":3}]}", refs: refs)
        #expect(thought.levels[.block(1)] == .restricted)
        // 布尔值不是等级。
        #expect(try PrivacyClassificationPrompt.parse("{\"levels\":[{\"ref\":\"w1.1\",\"level\":true}]}", refs: refs).levels.isEmpty)
    }

    // MARK: - 失败与重试

    @Test func parseFailureLeavesContentUnclassifiedAndRetriesWithBackoff() async throws {
        let (database, bridge) = try Self.setup()
        let obs = try await Self.ingest(bridge, lines: ["一", "二"])
        let clock = TestClock(at(100))
        final class Flag: @unchecked Sendable { var broken = true }
        let flag = Flag()
        let model = ScriptedChatModel { request in
            flag.broken ? "I cannot comply." : #"{"levels":[{"ref":"w1.1","level":1},{"ref":"w1.2","level":1},{"ref":"w1.app","level":1},{"ref":"w1.title","level":1}]}"#
        }
        var options = Self.options()
        options.retryDelay = 60
        let worker = PrivacyClassificationWorker(
            dependencies: .init(store: database, classifier: ChatModelPrivacyClassifier(model: model), clock: clock), options: options
        )
        var report = await worker.runOnce()
        #expect(report.failedBatches == 1)
        #expect(try await Self.levels(database, obs).values.allSatisfy { $0 == nil })
        var status = try await database.privacyClassificationStatus(now: clock.now(), maxAttempts: options.maxAttempts)
        #expect(status.backingOff == 1)
        // 退避期间不再取出。
        report = await worker.runOnce()
        #expect(report.batches == 0)
        // 第二次失败：等待翻倍。
        clock.set(at(161))
        report = await worker.runOnce()
        #expect(report.failedBatches == 1)
        clock.set(at(161 + 100))
        #expect(await worker.runOnce().batches == 0)
        // 模型恢复正常之后完成，重试状态清掉。
        flag.broken = false
        clock.set(at(161 + 121))
        report = await worker.runOnce()
        #expect(report.failedBatches == 0 && report.classifiedBlocks == 2 && report.classifiedFields == 2)
        status = try await database.privacyClassificationStatus(now: clock.now(), maxAttempts: options.maxAttempts)
        #expect(status.backingOff == 0 && status.parked == 0 && status.pendingBlocks == 0)
    }

    @Test func retriesAreBoundedAndThenParkedNotDropped() async throws {
        var options = PrivacyClassificationWorker.Options()
        options.retryDelay = 10
        options.maxRetryDelay = 30
        options.maxAttempts = 4
        options.parkedRetryDelay = 1000
        #expect(options.backoff(attempts: 1) == 10)
        #expect(options.backoff(attempts: 2) == 20)
        #expect(options.backoff(attempts: 3) == 30)
        #expect(options.backoff(attempts: 4) == 1000)
        #expect(options.backoff(attempts: 9) == 1000)
    }

    @Test func missingItemsCountAsAnIncompleteWindow() async throws {
        let (database, bridge) = try Self.setup()
        let obs = try await Self.ingest(bridge, lines: ["一", "二"])
        let first = try #require(try await database.observation(id: obs, as: .owner)).blocks[0].id
        let fake = FakeClassifier { _ in PrivacyClassificationResult(levels: [.block(first): .personal]) }
        let clock = TestClock(at(100))
        let worker = PrivacyClassificationWorker(dependencies: .init(store: database, classifier: fake, clock: clock), options: Self.options())
        let report = await worker.runOnce()
        #expect(report.classifiedBlocks == 1 && report.incompleteWindows == 1)
        #expect(try await database.privacyClassificationStatus(now: clock.now(), maxAttempts: 4).backingOff == 1)
        #expect(await worker.runOnce().batches == 0)
    }

    @Test func aClassifierThatHangsTimesOut() async throws {
        let (database, bridge) = try Self.setup()
        try await Self.ingest(bridge, lines: ["一"])
        let fake = FakeClassifier { _ in
            try await Task.sleep(for: .seconds(30))
            return PrivacyClassificationResult()
        }
        var options = Self.options()
        options.batchTimeout = 0.2
        let worker = PrivacyClassificationWorker(dependencies: .init(store: database, classifier: fake), options: options)
        let report = await worker.runOnce()
        #expect(report.failedBatches == 1)
    }

    @Test func classificationFailureDoesNotAffectIngestOrEngineReads() async throws {
        let (database, bridge) = try Self.setup()
        let fake = FakeClassifier { _ in throw CocoaError(.featureUnsupported) }
        let worker = PrivacyClassificationWorker(dependencies: .init(store: database, classifier: fake), options: Self.options())
        try await Self.ingest(bridge, lines: ["会议纪要：分类器上线"])
        await worker.runOnce()
        // 失败之后照常写入；引擎（本机）照常能检索与读取未分类的内容。
        let later = try await Self.ingest(bridge, title: "other", lines: ["第二个窗口"], at: 30)
        var query = ObservationQuery()
        query.keywords = "分类器"
        #expect(try await database.searchObservations(query, as: .onDevice("engine")).count == 1)
        #expect(try await database.observation(id: later, as: .onDevice("engine"))?.blocks.count == 1)
        // 下游 Agent 读不到未分类的内容（设计如此）。
        try await database.setGrant(principal: .external("mcp"), scope: .observation, maxLevel: .personal)
        #expect(try await database.searchObservations(query, as: .external("mcp")).isEmpty)
    }

    // MARK: - 复用

    @Test func sameTextInTheSameContextAndTheSameAppAreReusedWithoutTheModel() async throws {
        let (database, bridge) = try Self.setup()
        try await Self.ingest(bridge, lines: ["体检报告", "普通"])
        let fake = FakeClassifier { batch in
            var levels: [PrivacyTarget: PrivacyLevel] = [:]
            for window in batch.windows {
                for block in window.blocks where block.pending { levels[.block(block.id)] = block.text == "体检报告" ? .sensitive : .personal }
                if window.needsApp { levels[.app(context: window.contextId)] = .personal }
                if window.needsTitle { levels[.title(context: window.contextId)] = .personal }
            }
            return PrivacyClassificationResult(levels: levels)
        }
        let worker = PrivacyClassificationWorker(dependencies: .init(store: database, classifier: fake), options: Self.options())
        await worker.runOnce()
        #expect(fake.batches.count == 1)
        // 滚动之后同样的文字换了位置：另一组内容块，同一个上下文。不调用模型。
        let moved = try await Self.ingest(bridge, lines: ["体检报告", "普通"], at: 60, shift: 0.3)
        var report = await worker.runOnce()
        #expect(report.reused == 2 && report.batches == 0)
        #expect(fake.batches.count == 1)
        let levels = try await Self.levels(database, moved)
        #expect(levels["体检报告"] == .sensitive && levels["普通"] == .personal)
        // 同一个应用的另一个窗口：应用字段复用，标题与内容仍要分类。
        let another = try await Self.ingest(bridge, title: "另一个标题", lines: ["新内容"], at: 120)
        report = await worker.runOnce()
        #expect(report.reused == 1 && report.batches == 1)
        let window = try #require(fake.batches.last?.windows.first)
        #expect(!window.needsApp && window.needsTitle)
        #expect(try await database.observation(id: another, as: .owner)?.appPrivacyLevel == .personal)
    }

    @Test func reuseNeverCrossesContexts() async throws {
        let (database, bridge) = try Self.setup()
        try await Self.ingest(bridge, title: "A", lines: ["同一行字"])
        let worker = PrivacyClassificationWorker(
            dependencies: .init(store: database, classifier: FakeClassifier.constant(.sensitive)), options: Self.options()
        )
        await worker.runOnce()
        let other = try await Self.ingest(bridge, app: "Safari", bundle: "com.apple.Safari", title: "B", lines: ["同一行字"], at: 60)
        #expect(try await database.reusePrivacyClassifications(contextIds: try await database.pendingPrivacyContexts(now: Date(), limit: 10).map(\.contextId)) == 0)
        #expect(try await Self.levels(database, other)["同一行字"] == .some(nil))
    }

    // MARK: - 并发与取消

    @Test func overlappingRunsDoNotDoubleClassifyAndStopCancelsWithoutWriting() async throws {
        let (database, bridge) = try Self.setup()
        let obs = try await Self.ingest(bridge, lines: ["一"])
        let fake = FakeClassifier { batch in
            try await Task.sleep(for: .milliseconds(300))
            return PrivacyClassificationResult(levels: Dictionary(uniqueKeysWithValues: batch.targets.map { ($0, PrivacyLevel.personal) }))
        }
        let worker = PrivacyClassificationWorker(dependencies: .init(store: database, classifier: fake), options: Self.options())
        async let first = worker.runOnce()
        try await Task.sleep(for: .milliseconds(50))
        let second = await worker.runOnce()
        #expect(second.deferred)
        #expect(await first.batches == 1)
        #expect(fake.batches.count == 1)

        // 取消：进行中的分类结果不写入，也不计为失败。
        let next = try await Self.ingest(bridge, title: "other", lines: ["二"], at: 30)
        let task = Task { await worker.runOnce() }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let cancelled = await task.value
        #expect(cancelled.failedBatches == 0)
        #expect(try await Self.levels(database, next)["二"] == .some(nil))
        #expect(try await database.privacyClassificationStatus(maxAttempts: 4).backingOff == 0)
        _ = obs
    }

    @Test func shouldRunFalseDefersTheWholeRun() async throws {
        let (database, bridge) = try Self.setup()
        try await Self.ingest(bridge, lines: ["一"])
        let fake = FakeClassifier.constant(.personal)
        let worker = PrivacyClassificationWorker(
            dependencies: .init(store: database, classifier: fake, shouldRun: { false }), options: Self.options()
        )
        #expect(await worker.runOnce().deferred)
        #expect(fake.batches.isEmpty)
    }

    @Test func userErasureRemovesQueueStateWithTheContext() async throws {
        let (database, bridge) = try Self.setup()
        try await Self.ingest(bridge, lines: ["一"])
        let worker = PrivacyClassificationWorker(
            dependencies: .init(store: database, classifier: FakeClassifier { _ in throw PrivacyClassificationError.unparseable }),
            options: Self.options()
        )
        await worker.runOnce()
        #expect(try await database.privacyClassificationStatus(maxAttempts: 4).backingOff == 1)
        try await database.erase(from: at(-10), to: at(10), now: at(20))
        let status = try await database.privacyClassificationStatus(maxAttempts: 4)
        #expect(status.backingOff == 0 && status.pendingContexts == 0)
    }

    // MARK: - 组批与评测

    @Test func batchesRespectWindowAndBlockLimits() {
        func window(_ id: Int64, blocks: Int) -> PrivacyClassificationWindow {
            PrivacyClassificationWindow(
                contextId: id, observationId: "o\(id)", appName: nil, bundleId: nil, windowTitle: nil, needsApp: false, needsTitle: false,
                contentBelongsToApp: true, blocks: (0..<blocks).map { .init(id: id * 100 + Int64($0), kind: "ocr_line", text: "x", pending: true) }
            )
        }
        let batches = PrivacyClassificationWorker.pack([window(1, blocks: 10), window(2, blocks: 10), window(3, blocks: 25), window(4, blocks: 1)], windowsPerBatch: 3, blocksPerBatch: 30)
        #expect(batches.map { $0.windows.map(\.contextId) } == [[1, 2], [3, 4]])
    }

    /// 待分类块超过单批上限的窗口被拆成几段：每段不超过上限，应用与标题只在第一段，上下文块每段都有。
    @Test func oversizedWindowsAreSplitAcrossBatches() {
        let blocks: [PrivacyClassificationWindow.Block] = (0..<100).map { .init(id: Int64($0), kind: "ocr_line", text: "x", pending: true) }
            + [.init(id: 1000, kind: "ocr_line", text: "context", pending: false)]
        let window = PrivacyClassificationWindow(
            contextId: 7, observationId: "o7", appName: "App", bundleId: nil, windowTitle: "T", needsApp: true, needsTitle: true,
            contentBelongsToApp: true, blocks: blocks
        )
        let batches = PrivacyClassificationWorker.pack([window], windowsPerBatch: 1, blocksPerBatch: 40)
        #expect(batches.map { $0.windows.first!.pendingBlockIds.count } == [40, 40, 20])
        #expect(batches.map { $0.windows.first!.needsApp } == [true, false, false])
        #expect(batches.allSatisfy { $0.windows.first!.blocks.contains { $0.id == 1000 && !$0.pending } })
        #expect(Set(batches.flatMap { $0.windows.first!.pendingBlockIds }).count == 100)
    }

    @Test func theRuleBaselineEvaluationRunsEndToEnd() async throws {
        // 缺省只评开发集（测试集的金标准来自用户盲标，没有时不评）。
        let report = try await PrivacyClassifierEvaluation.run(classifier: RuleBaselinePrivacyClassifier())
        let metrics = PrivacyClassifierEvaluation.metrics(report.items)
        #expect(metrics.n > 350 && metrics.n < 400)
        var testOnly = PrivacyClassifierEvaluation.Configuration()
        testOnly.split = .test
        await #expect(throws: PrivacyClassifierEvaluation.EvaluationError.self) {
            try await PrivacyClassifierEvaluation.run(classifier: RuleBaselinePrivacyClassifier(), configuration: testOnly)
        }
        #expect(metrics.covered == metrics.n)
        #expect(report.l4Expected > 0 && report.l4NotFlagged == 0)
        #expect(report.phase2.batches == 0 && report.phase2.reused > 0)
        #expect(report.repeatConsistent == report.repeatBlocks)
    }
}
