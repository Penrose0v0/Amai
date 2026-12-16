import AmaiCore
import AmaiStore
import Foundation

/// 后台批量分类的执行者：扫描全部未分类的内容、按窗口组批、带重试与退避。
///
/// **2026-11-27 起不在 App 里运行**（ADR-0015 第三次调整：Bridge 不做 LLM 分类）。保留给 E11 评测驱动正式的组批与回写，
/// 以及将来接入合格的本地分类器时使用；正式的分类改由 `PrivacyClassificationService` 在 Memory 层与下游 API 按需进行。
///
/// 原设计（refactor-plan §13「异步隐私分类器」）：
///
/// 数据流：L4 检测 → 永久脱敏 → 去重与持久化（`ObservationBridge.ingest`，同步）→ **这里**：
/// 取出有未分类内容的上下文 → 先复用已有分类（不调用模型）→ 按窗口组批 → 分类器 → 经 `setBlockPrivacy` /
/// `setContextPrivacy` 回写（依据 `auto:llm:<分类器>`：存储层强制只升不降、用户设定优先、L4 不动）。
///
/// - 每个非 L4、非用户设定的内容块，以及每个上下文的应用与窗口标题，都会进入这个流程，而不只是记忆生成引用到的。
/// - 失败（超时、输出解析不了、模型出错、漏给了条目）只让内容保持未分类，并按上下文记下失败次数与退避时间；
///   不影响感知数据的写入与记忆生成（两者都不等待这里）。
/// - 记忆生成 Agent 仍可以用 `classify_content` 调高等级；两边的写入都经过同一条存储层规则，先后顺序不影响结果的下限。
/// - 日志只有数量与错误种类，不含任何内容。
///
/// 批次大小、频率与占空比的默认值是**保守的占位值，待 E11 评测之后再定**（eval/experiments/E11-privacy-classifier）。
public actor PrivacyClassificationWorker {
    public struct Dependencies: Sendable {
        public var store: AmaiDatabase
        public var classifier: any PrivacyClassifying
        public var clock: any AmaiClock
        /// 返回 false 时这一轮不做（省电档、用户正在用助手、本机模型正忙）。由调用方注入，同 `DeferredRecognizer`。
        public var shouldRun: @Sendable () -> Bool

        public init(
            store: AmaiDatabase, classifier: any PrivacyClassifying, clock: any AmaiClock = SystemClock(),
            shouldRun: @escaping @Sendable () -> Bool = { true }
        ) {
            self.store = store
            self.classifier = classifier
            self.clock = clock
            self.shouldRun = shouldRun
        }
    }

    /// 全部默认值待评测（E11）。
    public struct Options: Sendable, Equatable {
        /// 两轮之间的间隔（秒）。待评测。
        public var interval: TimeInterval = 120
        /// 一批最多几个窗口。小模型的上下文短，先按一个窗口一批。待评测。
        public var windowsPerBatch = 1
        /// 一批最多几个待分类的内容块（跨窗口合计；单个窗口超出的部分下一轮再做）。待评测。
        public var blocksPerBatch = 40
        /// 每个窗口附带几个已分类的块作为上下文。待评测。
        public var contextBlocksPerWindow = 8
        /// 一轮最多几批；达到后很快开始下一轮，让暂停与省电检查有机会生效。
        public var maxBatchesPerRun = 5
        /// 分类占用的时间不超过这个比例（同 `DeferredRecognizer.Options.dutyCycle`）。待评测。
        public var dutyCycle = 0.2
        /// 单批的超时（秒）。超时按一次失败计。
        public var batchTimeout: TimeInterval = 180
        /// 失败几次之后改为按 `parkedRetryDelay` 的长间隔重试（不永久放弃：之后新到的内容块仍需要分类）。
        public var maxAttempts = 4
        /// 第 n 次失败后等待 `retryDelay * 2^(n-1)` 秒，最多 `maxRetryDelay`。
        public var retryDelay: TimeInterval = 60
        public var maxRetryDelay: TimeInterval = 3600
        public var parkedRetryDelay: TimeInterval = 6 * 3600

        public init() {}

        /// 第 `attempts` 次失败之后的等待时间。
        public func backoff(attempts: Int) -> TimeInterval {
            if attempts >= maxAttempts { return parkedRetryDelay }
            return min(maxRetryDelay, retryDelay * pow(2, Double(max(0, attempts - 1))))
        }
    }

    public struct RunReport: Sendable, Equatable {
        /// 调用分类器的批次数。
        public var batches = 0
        /// 回写时等级发生了变化的内容块与字段数。
        public var classifiedBlocks = 0
        public var classifiedFields = 0
        /// 复用已有分类填上的条目数（没有调用模型）。
        public var reused = 0
        /// 整批失败的批次数。
        public var failedBatches = 0
        /// 分类器给了结果、但漏掉了部分条目的窗口数（这些条目之后重试）。
        public var incompleteWindows = 0
        /// 模型输出里被丢弃的条目数（批次之外的标识、不合法的等级）。
        public var discarded = 0
        /// 分类器耗时合计（秒）。
        public var classifierSeconds = 0.0
        public var inputTokens = 0
        public var outputTokens = 0
        /// 被要求推迟（不允许做重活），或上一轮还没结束。
        public var deferred = false
        public var hitBudget = false

        public init() {}

        mutating func add(_ other: RunReport) {
            batches += other.batches
            classifiedBlocks += other.classifiedBlocks
            classifiedFields += other.classifiedFields
            reused += other.reused
            failedBatches += other.failedBatches
            incompleteWindows += other.incompleteWindows
            discarded += other.discarded
            classifierSeconds += other.classifierSeconds
            inputTokens += other.inputTokens
            outputTokens += other.outputTokens
        }
    }

    private let deps: Dependencies
    private var options: Options
    private let log = AmaiLog.logger("bridge.privacy-class")
    private var loop: Task<Void, Never>?
    private var running = false
    public private(set) var lastReport = RunReport()
    public private(set) var totals = RunReport()

    public init(dependencies: Dependencies, options: Options = Options()) {
        self.deps = dependencies
        self.options = options
    }

    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let report = await self.runOnce()
                let pause = report.hitBudget ? 1 : await self.options.interval
                try? await Task.sleep(for: .seconds(pause))
            }
        }
    }

    /// 停止。进行中的分类被取消，它的结果不写入；那些内容仍未分类，之后再做（不计为失败）。
    public func stop() {
        loop?.cancel()
        loop = nil
    }

    public func update(_ options: Options) {
        self.options = options
    }

    /// 做一轮。同一时刻只有一轮在跑：后台循环与手动调用重叠时，后来的那次直接返回 `deferred`。
    @discardableResult
    public func runOnce() async -> RunReport {
        var report = RunReport()
        guard !running else {
            report.deferred = true
            return report
        }
        running = true
        defer {
            running = false
            lastReport = report
            totals.add(report)
            if report.failedBatches + report.incompleteWindows > 0 {
                log.error("privacy classification: \(report.failedBatches) failed batch(es), \(report.incompleteWindows) incomplete window(s) this run")
            }
        }
        do {
            guard deps.shouldRun() else {
                report.deferred = true
                return report
            }
            let options = options
            let windowsWanted = max(1, options.windowsPerBatch) * max(1, options.maxBatchesPerRun)
            let pending = try await deps.store.pendingPrivacyContexts(now: deps.clock.now(), limit: windowsWanted)
            guard !pending.isEmpty else { return report }
            // 先复用：同一上下文里相同的文字、同一个应用。不调用模型。
            report.reused = try await deps.store.reusePrivacyClassifications(contextIds: pending.map(\.contextId))
            var windows: [PrivacyClassificationWindow] = []
            for item in pending {
                try Task.checkCancellation()
                if let window = try await deps.store.privacyClassificationWindow(
                    contextId: item.contextId, maxPendingBlocks: max(1, options.blocksPerBatch),
                    maxContextBlocks: max(0, options.contextBlocksPerWindow)
                ) {
                    windows.append(window)
                }
            }
            let batches = Self.pack(windows, windowsPerBatch: max(1, options.windowsPerBatch), blocksPerBatch: max(1, options.blocksPerBatch))
            for batch in batches {
                try Task.checkCancellation()
                guard deps.shouldRun() else {
                    report.deferred = true
                    return report
                }
                let started = deps.clock.monotonicNanoseconds()
                try await process(batch, options: options, report: &report)
                await throttle(since: started, dutyCycle: options.dutyCycle)
            }
            if pending.count >= windowsWanted { report.hitBudget = true }
        } catch is CancellationError {
            return report
        } catch {
            log.error("privacy classification run failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        return report
    }

    /// 按窗口组批：窗口按取出的顺序放进去，直到窗口数或待分类块数达到上限。单个窗口本身已不超过块数上限。
    /// 把一批的结果写回：只接受批次之内的目标；经 `setBlockPrivacy` / `setContextPrivacy`，存储层保证只升不降、用户优先、L4 不动。
    /// 返回写入的数量，以及每个窗口是否全部答到（没答到的条目保持未分类）。后台执行者与按需分类共用。
    package static func apply(
        _ result: PrivacyClassificationResult, to batch: PrivacyClassificationBatch, store: AmaiDatabase, basis: PrivacyBasis
    ) async throws -> (blocks: Int, fields: Int, complete: [Int64], incomplete: [Int64]) {
        let targets = batch.targets
        let levels = result.levels.filter { targets.contains($0.key) }
        var blocks = 0, fields = 0
        var complete: [Int64] = [], incomplete: [Int64] = []
        for window in batch.windows {
            var byLevel: [PrivacyLevel: [Int64]] = [:]
            for id in window.pendingBlockIds {
                if let level = levels[.block(id)] { byLevel[level, default: []].append(id) }
            }
            for (level, ids) in byLevel {
                blocks += try await store.setBlockPrivacy(ids: ids, level: level, basis: basis)
            }
            for (field, target, needed) in [
                (AmaiDatabase.ContextField.app, PrivacyTarget.app(context: window.contextId), window.needsApp),
                (.title, .title(context: window.contextId), window.needsTitle),
            ] where needed {
                if let level = levels[target],
                   try await store.setContextPrivacy(observationId: window.observationId, field: field, level: level, basis: basis) {
                    fields += 1
                }
            }
            let answered = window.pendingBlockIds.allSatisfy { levels[.block($0)] != nil }
                && (!window.needsApp || levels[.app(context: window.contextId)] != nil)
                && (!window.needsTitle || levels[.title(context: window.contextId)] != nil)
            if answered { complete.append(window.contextId) } else { incomplete.append(window.contextId) }
        }
        return (blocks, fields, complete, incomplete)
    }

    package static func pack(_ windows: [PrivacyClassificationWindow], windowsPerBatch: Int, blocksPerBatch: Int) -> [PrivacyClassificationBatch] {
        var batches: [PrivacyClassificationBatch] = []
        var current: [PrivacyClassificationWindow] = []
        var blocks = 0
        // 待分类的块超过单批上限的窗口先拆开：按顺序输出时，一次要给出的值越多越容易数错（实测：一个窗口 100 块时
        // Sonnet 给出的个数不对，整批被拒）。应用与标题只在第一段里分类；上下文块（已有等级的）每段都带上。
        for window in windows.flatMap({ split($0, maxPending: max(1, blocksPerBatch)) }) {
            let count = window.pendingBlockIds.count
            if !current.isEmpty, current.count >= windowsPerBatch || blocks + count > blocksPerBatch {
                batches.append(PrivacyClassificationBatch(windows: current))
                current = []
                blocks = 0
            }
            current.append(window)
            blocks += count
        }
        if !current.isEmpty { batches.append(PrivacyClassificationBatch(windows: current)) }
        return batches
    }

    /// 把待分类块多于 `maxPending` 的窗口拆成几段，每段至多 `maxPending` 个待分类块。
    package static func split(_ window: PrivacyClassificationWindow, maxPending: Int) -> [PrivacyClassificationWindow] {
        let pending = window.blocks.filter(\.pending)
        guard pending.count > maxPending else { return [window] }
        let context = window.blocks.filter { !$0.pending }
        return stride(from: 0, to: pending.count, by: maxPending).enumerated().map { index, start in
            let chunk = pending[start..<min(start + maxPending, pending.count)]
            return PrivacyClassificationWindow(
                contextId: window.contextId, observationId: window.observationId, appName: window.appName, bundleId: window.bundleId,
                windowTitle: window.windowTitle, needsApp: index == 0 && window.needsApp, needsTitle: index == 0 && window.needsTitle,
                contentBelongsToApp: window.contentBelongsToApp, blocks: (Array(chunk) + context).sorted { $0.id < $1.id },
                remainingPending: window.remainingPending
            )
        }
    }

    private func process(_ batch: PrivacyClassificationBatch, options: Options, report: inout RunReport) async throws {
        let contextIds = batch.windows.map(\.contextId)
        let classifier = deps.classifier
        report.batches += 1
        let started = deps.clock.monotonicNanoseconds()
        let result: PrivacyClassificationResult
        do {
            result = try await Self.withTimeout(options.batchTimeout) { try await classifier.classify(batch) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            report.classifierSeconds += Self.seconds(since: started, clock: deps.clock)
            report.failedBatches += 1
            let kind = (error as? PrivacyClassificationError)?.kind ?? "model_error"
            try await recordFailure(contextIds, kind: kind, options: options)
            return
        }
        report.classifierSeconds += Self.seconds(since: started, clock: deps.clock)
        report.discarded += result.discarded
        report.inputTokens += result.usage?.inputTokens ?? 0
        report.outputTokens += result.usage?.outputTokens ?? 0
        // 取消之后不写：那些内容仍未分类，之后再做。
        try Task.checkCancellation()
        let applied = try await Self.apply(result, to: batch, store: deps.store, basis: .model(classifier.identifier))
        report.classifiedBlocks += applied.blocks
        report.classifiedFields += applied.fields
        let complete = applied.complete, incomplete = applied.incomplete
        try await deps.store.clearPrivacyClassificationFailures(contextIds: complete)
        if !incomplete.isEmpty {
            // 漏给的条目：按失败退避，避免每一轮都拿同一批去问、又被同样漏掉。
            report.incompleteWindows += incomplete.count
            try await recordFailure(incomplete, kind: "incomplete", options: options)
        }
    }

    private func recordFailure(_ contextIds: [Int64], kind: String, options: Options) async throws {
        let now = deps.clock.now()
        try await deps.store.recordPrivacyClassificationFailure(
            contextIds: contextIds, error: kind, classifier: deps.classifier.identifier,
            retryAfter: { attempts in now.addingTimeInterval(options.backoff(attempts: attempts)) }, now: now
        )
    }

    /// 分类占用的时间不超过 `dutyCycle`。
    private func throttle(since started: UInt64, dutyCycle: Double) async {
        guard dutyCycle < 1, dutyCycle > 0 else { return }
        let elapsed = Self.seconds(since: started, clock: deps.clock)
        let rest = min(elapsed * (1 / dutyCycle - 1), 60)
        if rest > 0.001 { try? await Task.sleep(for: .seconds(rest)) }
    }

    static func seconds(since started: UInt64, clock: any AmaiClock) -> Double {
        Double(clock.monotonicNanoseconds() &- started) / 1_000_000_000
    }

    /// 超时后取消分类调用（`ChatModel` 的实现在取消时终止生成或子进程）。
    package static func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Deadline.sleep(for: .seconds(seconds))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw PrivacyClassificationError.timedOut }
            guard let value = first else { throw PrivacyClassificationError.timedOut }
            return value
        }
    }
}
