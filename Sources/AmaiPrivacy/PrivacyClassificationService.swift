import AmaiCore
import AmaiStore
import Foundation

/// 按需的 L0–L3 分类（ADR-0015 第三次调整，2026-11-27；2026-11-28 收窄范围）。Bridge 不做 LLM 分类；分类只发生在两处：
///
/// 1. **记忆生成 Agent 实际读到的未分类感知数据**：检索命中、读取的感知数据（`classify(observations:)`），
///    概览里给出的摘录（`classify(blocks:)`）。不预先分类整个时间段；从未被读到的数据可以一直保持未分类。
/// 2. **下游 Agent 调用 API、检索命中未分类数据时**：先分类、写回，再按正常的权限检查交付（`classify(observations:)`）。
///
/// 规则：
/// - 用 Memory 层配置的模型；云端模型只在用户已授权它作为 Amai 的引擎处理数据时调用（存储层的引擎授权），否则不调用、记为 unauthorized。
/// - 并发请求命中同一个上下文时，后来的等待正在进行的那次，不重复调用模型（同一进程内；不同进程之间可能重复，写回只升不降，结果一致）。
/// - 失败、超时、漏项：对应的条目保持未分类。未分类的内容对下游不可见，所以"禁止交付"由存储层的权限检查自然保证，这里不做任何放行。
/// - 每次请求记一条 `privacy_classification_event`（触发来源、数量、耗时、token、结果；不含内容）。
/// - 分类器是 `PrivacyClassifying` 接口：将来可以换成合格的本地模型。
public actor PrivacyClassificationService {
    public struct Classifier: Sendable {
        public var classifier: any PrivacyClassifying
        /// 云端模型的引擎主体名（须与记忆生成引擎相同，授权按它核对）；本机分类器为 nil。
        public var principalName: String?

        public init(classifier: any PrivacyClassifying, principalName: String?) {
            self.classifier = classifier
            self.principalName = principalName
        }
    }

    public enum Availability: Sendable {
        case available(Classifier)
        case unavailable(String)
    }

    public struct Options: Sendable, Equatable {
        /// 一次请求最多处理多少个上下文（检索的结果条数有限）。
        public var maxContexts = 64
        public var windowsPerBatch = 1
        public var blocksPerBatch = 40
        public var contextBlocksPerWindow = 8
        /// 每个上下文最多取多少个待分类的块（只取请求范围之内的）。
        public var maxPendingBlocksPerContext = 120
        /// 同时进行的批次。
        public var concurrency = 3
        /// 有多个批次时先单独做第一批，再并发做其余的：第一批写下系统提示（分类标准，约 4000 token）的缓存，
        /// 其余批次才能命中。同时开始时它们都在第一批写完缓存之前发出，全部错过（2026-11-28 实测）。
        /// 代价是多等一批的时间，所以只用于后台（记忆生成读到的数据）；下游 Agent 在等的请求不用。
        public var warmCacheFirst = false
        public var batchTimeout: TimeInterval = 60
        /// 整个请求的上限：下游 Agent 在等，超时的部分不交付。
        public var requestTimeout: TimeInterval = 90

        public init() {}
    }

    public struct Outcome: Sendable, Equatable {
        public var contexts = 0
        public var requested = 0
        public var classified = 0
        public var joined = 0
        /// 请求结束时仍有未分类内容的上下文（这些内容不交付）。
        public var remaining = 0
        public var outcome = PrivacyClassificationEvent.Outcome.ok
    }

    let store: AmaiDatabase
    let resolve: @Sendable () async -> Availability
    let options: Options
    private var inFlight: [Int64: Task<Void, Never>] = [:]
    private var derivedInFlight: [String: Task<Void, Never>] = [:]
    private let log = AmaiLog.logger("privacy.classify")

    /// - Parameter resolve: 每次请求前取当前的分类器（用户可能换了 Memory 层的模型）。
    public init(store: AmaiDatabase, options: Options = Options(), resolve: @escaping @Sendable () async -> Availability) {
        self.store = store
        self.options = options
        self.resolve = resolve
    }

    /// 指定的内容块（记忆生成 Agent 在概览里看到的摘录），连同它们所在上下文的应用与窗口标题。
    @discardableResult
    public func classify(blocks ids: [Int64], trigger: String, principal: String? = nil) async -> Outcome {
        await run(trigger: trigger, principal: principal, restriction: .blocks(ids)) { store in
            try await store.unclassifiedContextIds(blocks: ids)
        }
    }

    /// 检索命中、被读取的感知数据：下游 API 即将交付的，或记忆生成 Agent 读到的。`principal` 是请求的主体（只用于记录）。
    @discardableResult
    /// - Parameter pendingBlocksPerContext: 每个上下文这次最多分多少块（缺省用 `Options` 的上限）。检索只返回摘录，
    ///   给一个较小的值可以缩短下游等待；没分到的块不交付，读全文时再分。
    public func classify(observations ids: [String], trigger: String, principal: String?, pendingBlocksPerContext: Int? = nil) async -> Outcome {
        await run(trigger: trigger, principal: principal, restriction: .observations(ids), pendingBlocksPerContext: pendingBlocksPerContext) { store in
            try await store.unclassifiedContextIds(observations: ids)
        }
    }

    /// 下游 API：即将交付的派生数据（记忆、活动、笔记），包括从 Markdown 导入、还没有分类的旧记忆。
    /// 与感知数据同一套规则：授权、去重、失败不交付、记录。
    @discardableResult
    public func classify(derived targets: [DerivedClassificationTarget], trigger: String, principal: String?) async -> Outcome {
        let started = DispatchTime.now().uptimeNanoseconds
        var outcome = Outcome()
        var event = PrivacyClassificationEvent(trigger: trigger, principal: principal, contexts: 0, requested: 0, classified: 0, outcome: .ok, latencyMilliseconds: 0)
        defer {
            event.latencyMilliseconds = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            let record = event, store = store
            if record.requested > 0 || record.outcome != .ok { Task { try? await store.recordPrivacyClassificationEvent(record) } }
        }
        guard let items = try? await store.unclassifiedDerived(targets), !items.isEmpty else { return outcome }
        outcome.requested = items.count
        event.requested = items.count
        event.contexts = Set(items.map(\.context)).count
        outcome.contexts = event.contexts

        let classifier: Classifier
        switch await resolve() {
        case .unavailable(let reason):
            event.outcome = .unavailable
            event.error = reason
            outcome.outcome = .unavailable
            outcome.remaining = items.count
            return outcome
        case .available(let resolved):
            classifier = resolved
        }
        event.classifier = classifier.classifier.identifier
        if let name = classifier.principalName, !((try? await store.isCloudEngineAuthorized(name)) ?? false) {
            event.outcome = .unauthorized
            outcome.outcome = .unauthorized
            outcome.remaining = items.count
            return outcome
        }

        let joinedTasks = items.compactMap { derivedInFlight[$0.target.key] }
        let mine = items.filter { derivedInFlight[$0.target.key] == nil }
        outcome.joined = items.count - mine.count
        event.joined = outcome.joined
        let counter = Counter()
        if !mine.isEmpty {
            let store = store, options = options, worker = classifier.classifier
            let task = Task<Void, Never> {
                await Self.workDerived(mine, store: store, classifier: worker, options: options, counter: counter)
            }
            for item in mine { derivedInFlight[item.target.key] = task }
            await Self.bounded(options.requestTimeout) { await task.value }
            for item in mine where derivedInFlight[item.target.key] == task { derivedInFlight[item.target.key] = nil }
        }
        for wait in joinedTasks { await Self.bounded(options.requestTimeout) { await wait.value } }
        let totals = await counter.totals
        outcome.classified = totals.classified
        event.classified = totals.classified
        event.inputTokens = totals.inputTokens
        event.outputTokens = totals.outputTokens
        event.cachedInputTokens = totals.cachedInputTokens
        event.error = totals.firstError
        let remaining = (try? await store.unclassifiedDerived(items.map(\.target)).count) ?? items.count
        outcome.remaining = remaining
        let result: PrivacyClassificationEvent.Outcome = remaining == 0 ? .ok : (remaining < items.count ? .partial : .failed)
        outcome.outcome = result
        event.outcome = result
        return outcome
    }

    /// 派生数据按所在位置分组，每组当成一个"窗口"交给同一个分类器（按顺序输出，同一份标准）。
    /// 编号是这一批里的局部编号，不是数据库里的标识。
    static func workDerived(
        _ items: [DerivedClassificationItem], store: AmaiDatabase, classifier: any PrivacyClassifying, options: Options, counter: Counter
    ) async {
        var windows: [PrivacyClassificationWindow] = []
        var targets: [Int64: DerivedClassificationTarget] = [:]
        var next: Int64 = 1
        for (offset, group) in Dictionary(grouping: items, by: \.context).sorted(by: { $0.key < $1.key }).enumerated() {
            var blocks: [PrivacyClassificationWindow.Block] = []
            for item in group.value {
                targets[next] = item.target
                blocks.append(.init(id: next, kind: "derived", text: item.text, pending: true))
                next += 1
            }
            windows.append(PrivacyClassificationWindow(
                contextId: -Int64(offset + 1), observationId: "", appName: "Amai memory (notes Amai keeps about the user)", bundleId: nil,
                windowTitle: group.key, needsApp: false, needsTitle: false, contentBelongsToApp: true, blocks: blocks
            ))
        }
        await counter.request(0)
        let batches = PrivacyClassificationWorker.pack(windows, windowsPerBatch: options.windowsPerBatch, blocksPerBatch: options.blocksPerBatch)
        let basis = PrivacyBasis.model(classifier.identifier)
        for batch in batches {
            guard !Task.isCancelled else { return }
            do {
                let result = try await PrivacyClassificationWorker.withTimeout(options.batchTimeout) { try await classifier.classify(batch) }
                try Task.checkCancellation()
                var levels: [DerivedClassificationTarget: PrivacyLevel] = [:]
                for (target, level) in result.levels {
                    if case .block(let id) = target, let derived = targets[id] { levels[derived] = level }
                }
                let written = try await store.applyDerivedClassification(levels, basis: basis)
                await counter.add(classified: written, usage: result.usage)
            } catch {
                await counter.fail((error as? PrivacyClassificationError)?.kind ?? String(describing: type(of: error)))
            }
        }
    }

    /// 停止全部进行中的分类（删除数据之前）。被取消的批次不写入。
    public func cancelAll() {
        for task in inFlight.values { task.cancel() }
        for task in derivedInFlight.values { task.cancel() }
        inFlight.removeAll()
        derivedInFlight.removeAll()
    }

    // MARK: - 实现

    private func run(
        trigger: String, principal: String?, restriction: PrivacyBlockRestriction, pendingBlocksPerContext: Int? = nil,
        pending: @escaping @Sendable (AmaiDatabase) async throws -> [Int64]
    ) async -> Outcome {
        let started = DispatchTime.now().uptimeNanoseconds
        var outcome = Outcome()
        var event = PrivacyClassificationEvent(trigger: trigger, principal: principal, contexts: 0, requested: 0, classified: 0, outcome: .ok, latencyMilliseconds: 0)
        defer {
            event.latencyMilliseconds = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            let record = event, store = store
            if record.contexts > 0 || record.outcome != .ok {
                Task { try? await store.recordPrivacyClassificationEvent(record) }
            }
        }
        let contexts: [Int64]
        do {
            contexts = Array(try await pending(store).prefix(options.maxContexts))
        } catch {
            event.outcome = .failed
            event.error = "store"
            outcome.outcome = .failed
            return outcome
        }
        guard !contexts.isEmpty else { return outcome }
        outcome.contexts = contexts.count
        event.contexts = contexts.count

        let classifier: Classifier
        switch await resolve() {
        case .unavailable(let reason):
            event.outcome = .unavailable
            event.error = reason
            outcome.outcome = .unavailable
            outcome.remaining = contexts.count
            return outcome
        case .available(let resolved):
            classifier = resolved
        }
        event.classifier = classifier.classifier.identifier
        if let name = classifier.principalName {
            // 云端模型：用户必须已授权它处理 Memory 层的数据。授权查不到按未授权处理。
            let authorized = (try? await store.isCloudEngineAuthorized(name)) ?? false
            guard authorized else {
                event.outcome = .unauthorized
                outcome.outcome = .unauthorized
                outcome.remaining = contexts.count
                return outcome
            }
        }

        // 去重：正在被别的请求分类的上下文，等它；其余的由这次请求做。
        let joined = contexts.filter { inFlight[$0] != nil }
        let mine = contexts.filter { inFlight[$0] == nil }
        outcome.joined = joined.count
        event.joined = joined.count
        let waits = joined.compactMap { inFlight[$0] }
        let counter = Counter()
        if !mine.isEmpty {
            var options = options
            if let limit = pendingBlocksPerContext { options.maxPendingBlocksPerContext = max(1, min(limit, options.maxPendingBlocksPerContext)) }
            if trigger.hasPrefix("memory-agent") { options.warmCacheFirst = true }
            let store = store, worker = classifier.classifier
            let task = Task<Void, Never> {
                await Self.work(contexts: mine, restriction: restriction, store: store, classifier: worker, options: options, counter: counter)
            }
            for id in mine { inFlight[id] = task }
            await Self.bounded(options.requestTimeout) { await task.value }
            for id in mine where inFlight[id] == task { inFlight[id] = nil }
        }
        for wait in waits { await Self.bounded(options.requestTimeout) { await wait.value } }

        let totals = await counter.totals
        outcome.requested = totals.requested
        outcome.classified = totals.classified
        event.requested = totals.requested
        event.classified = totals.classified
        event.inputTokens = totals.inputTokens
        event.outputTokens = totals.outputTokens
        event.cachedInputTokens = totals.cachedInputTokens
        event.error = totals.firstError
        // 以数据库为准：结束时仍未分类的上下文不交付。
        let remaining = (try? await pending(store)) ?? contexts
        outcome.remaining = Set(remaining).intersection(contexts).count
        // 分好了一部分（例如一个上下文的待分类块超过单次上限）记为 partial，而不是 failed。
        let result: PrivacyClassificationEvent.Outcome = outcome.remaining == 0
            ? .ok : (outcome.remaining < contexts.count || totals.classified > 0 ? .partial : .failed)
        outcome.outcome = result
        event.outcome = result
        if result != .ok {
            log.notice("privacy classification \(result.rawValue, privacy: .public): \(outcome.remaining) of \(contexts.count) contexts left unclassified")
        }
        return outcome
    }

    /// 读出窗口、组批、并发分类、写回。超时或失败的批次不写入（条目保持未分类）。
    static func work(
        contexts: [Int64], restriction: PrivacyBlockRestriction, store: AmaiDatabase, classifier: any PrivacyClassifying,
        options: Options, counter: Counter
    ) async {
        var windows: [PrivacyClassificationWindow] = []
        for id in contexts {
            guard !Task.isCancelled else { return }
            if let window = try? await store.privacyClassificationWindow(
                contextId: id, maxPendingBlocks: options.maxPendingBlocksPerContext,
                maxContextBlocks: options.contextBlocksPerWindow, restrict: restriction
            ) {
                windows.append(window)
                await counter.request(window.pendingCount)
            }
        }
        let batches = PrivacyClassificationWorker.pack(windows, windowsPerBatch: options.windowsPerBatch, blocksPerBatch: options.blocksPerBatch)
        let basis = PrivacyBasis.model(classifier.identifier)
        // 输出格式不对（个数不符、解析不了）时，把这一批对半拆开各重试一次：真实数据上 Sonnet 偶尔数错，
        // 批次越小越不容易错。只重试一层，不无限拆分；仍然失败的保持未分类。
        @Sendable func classifyBatch(_ batch: PrivacyClassificationBatch, retrySplit: Bool) async {
            do {
                let result = try await PrivacyClassificationWorker.withTimeout(options.batchTimeout) { try await classifier.classify(batch) }
                try Task.checkCancellation()
                let applied = try await PrivacyClassificationWorker.apply(result, to: batch, store: store, basis: basis)
                await counter.add(classified: applied.blocks + applied.fields, usage: result.usage)
            } catch let error as PrivacyClassificationError
                where retrySplit && (error.kind == "length_mismatch" || error.kind == "unparseable") && batch.windows.count == 1 {
                let window = batch.windows[0]
                let half = (window.pendingBlockIds.count + 1) / 2
                let parts = half >= 4 ? PrivacyClassificationWorker.split(window, maxPending: half) : []
                guard parts.count > 1 else {
                    await counter.fail(error.kind)
                    return
                }
                await counter.retried()
                for part in parts { await classifyBatch(PrivacyClassificationBatch(windows: [part]), retrySplit: false) }
            } catch {
                await counter.fail((error as? PrivacyClassificationError)?.kind ?? String(describing: type(of: error)))
            }
        }
        var first = 0
        if options.warmCacheFirst, batches.count > 1 {
            await classifyBatch(batches[0], retrySplit: true)
            first = 1
        }
        await withTaskGroup(of: Void.self) { group in
            var next = first
            func add() {
                guard next < batches.count else { return }
                let batch = batches[next]
                next += 1
                group.addTask {
                    await classifyBatch(batch, retrySplit: true)
                }
            }
            for _ in 0..<max(1, options.concurrency) { add() }
            while await group.next() != nil { add() }
        }
    }

    /// 最多等 `seconds` 秒；到时不再等（被等的任务继续，结果之后照常写回，但这次请求不交付它们）。
    static func bounded(_ seconds: TimeInterval, _ work: @escaping @Sendable () async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await work() }
            group.addTask { try? await Deadline.sleep(for: .seconds(seconds)) }
            await group.next()
            group.cancelAll()
        }
    }

    actor Counter {
        var requested = 0, classified = 0, inputTokens = 0, outputTokens = 0, cachedInputTokens = 0
        var firstError: String?
        func request(_ n: Int) { requested += n }
        func add(classified n: Int, usage: ChatUsage?) {
            classified += n
            inputTokens += usage?.inputTokens ?? 0
            outputTokens += usage?.outputTokens ?? 0
            cachedInputTokens += usage?.cachedInputTokens ?? 0
        }
        func fail(_ kind: String) { if firstError == nil { firstError = kind } }
        /// 因格式错误拆开重试的批次数（只用于日志）。
        var retries = 0
        func retried() { retries += 1 }
        var totals: (requested: Int, classified: Int, inputTokens: Int, outputTokens: Int, cachedInputTokens: Int, firstError: String?) {
            (requested, classified, inputTokens, outputTokens, cachedInputTokens, firstError)
        }
    }
}
