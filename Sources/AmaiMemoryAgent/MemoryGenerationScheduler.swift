import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

/// 记忆生成的定时运行（P5 影子模式，ADR-0013）：按 `GenerationPlanner` 决定何时跑增量、何时跑日终，游标存在主数据库。
///
/// - 有引擎时跑 `MemoryGenerationTask`；没有可用的模型时跑无模型的兜底时间线（`FallbackTimeline`）。两者的游标分开：
///   兜底时间线写过的时段，之后有了模型仍会被 Agent 处理（它的运行会清掉被正式活动覆盖的占位）。
/// - 只有 `MemoryGenerationOutcome.advancesCursor`（模型自己正常结束，并且确实做完了，见 `GenerationCompletion`）时推进游标；其他结局下次得到同一段时间，
///   连续失败后按 `failureBackoff` 退避，不反复调用一个出错的引擎。
/// - 能否做重活由调用方给出（与旧管线共用的判断：省电档、用户正在用助手时不跑）。兜底时间线不调用模型、很便宜，不受它限制。
/// - 系统睡眠（2026-12-13）：合盖期间系统会短暂地后台唤醒几秒，定时器正好在这时到期；在这几秒里启动的运行随即被睡眠打断，
///   墙钟上限在睡眠中过期，醒来时被记成超时（12-09 起的 18 次超时全部如此）。所以上一次查看之后系统睡过，这一次就不启动运行；
///   运行期间系统睡过而没有做完的，不算引擎的失败，不计数也不退避。判断只看时钟（`SystemSleepTime`），不依赖睡眠通知。
/// - 第一次运行（没有游标）时从 `initialBackfill` 之前开始，不回头处理全部历史。
/// - 取消 = `stop()`：进行中的运行以 `cancelled` 结束并写完运行记录，游标不动。
///
/// 这里只调度，不读任何内容：读内容的是那次运行，它带着执行器决定的访问主体。
public actor MemoryGenerationScheduler {
    public enum Engine: Sendable {
        /// 用这个执行器跑记忆生成 Agent。
        case agent(any AgentExecutor)
        /// 没有可用的模型（未安装、未配置、未确认云端发送范围……）：跑兜底时间线。附原因（只给日志与状态显示）。
        case fallback(reason: String)
    }

    public struct Dependencies: Sendable {
        public var database: AmaiDatabase
        public var language: @Sendable () async -> MemoryLanguage
        public var timeZone: TimeZone
        /// 每次运行前取一次：设置改了（换模型、确认发送范围）之后下一次运行就用新的。
        public var engine: @Sendable () async -> Engine
        public var shouldRun: @Sendable () -> Bool
        /// 感知数据已经入库到的时刻（供数水位）。`windows` 来源是"现在"，`spool` 来源是旧缓冲供数的游标。
        public var ingestedUntil: @Sendable () async throws -> Date
        public var clock: any AmaiClock
        /// 运行中读到的未分类感知数据怎样做 L0–L3 分类（ADR-0015，2026-11-28：只分类实际读到的，不预先分类整段时间）。
        /// 每次运行前取一次（用户可能换了模型、撤销了授权）；nil 表示这次不自动分类。失败不影响运行：
        /// 引擎本来就能读未分类的内容，没分好的只是暂时不对下游开放。
        public var readClassification: (@Sendable () async -> ReadClassification?)?
        /// 系统累计睡了多久（秒）。只比较两次读数的差：上一次查看之后、或一次运行期间，系统睡过没有。
        public var systemSleepTime: @Sendable () -> TimeInterval

        public init(
            database: AmaiDatabase, language: @escaping @Sendable () async -> MemoryLanguage, timeZone: TimeZone = .current,
            engine: @escaping @Sendable () async -> Engine, shouldRun: @escaping @Sendable () -> Bool = { true },
            ingestedUntil: @escaping @Sendable () async throws -> Date, clock: any AmaiClock = SystemClock(),
            readClassification: (@Sendable () async -> ReadClassification?)? = nil,
            systemSleepTime: @escaping @Sendable () -> TimeInterval = { SystemSleepTime.seconds() }
        ) {
            self.readClassification = readClassification
            self.systemSleepTime = systemSleepTime
            self.database = database
            self.language = language
            self.timeZone = timeZone
            self.engine = engine
            self.shouldRun = shouldRun
            self.ingestedUntil = ingestedUntil
            self.clock = clock
        }
    }

    public struct Options: Sendable {
        /// 没有要跑的时多久再看一次（秒）。
        public var interval: TimeInterval = 120
        /// 运行失败（非正常结束）之后多久内不再调用引擎（秒）。
        public var failureBackoff: TimeInterval = 30 * 60
        /// 两次读数之间系统睡了至少这么久（秒）才算"睡过"；两次读时钟之间的抖动远小于它。
        public var sleepTolerance: TimeInterval = 1
        /// 第一次运行时往回处理多久。
        public var initialBackfill: TimeInterval = 24 * 3600
        public var planner = GenerationPlanner.Configuration()
        public var task = MemoryGenerationTask.Configuration()

        public init() {}
    }

    /// 一次 `runOnce` 的结局。只有数量与状态，不含内容。
    public enum Tick: Sendable, Equatable {
        /// 没有到该跑的时候（数据不够、还没稳定、已入库的都处理完了）。
        case idle
        /// 该跑了，但现在不允许做重活。
        case deferred
        /// 上次失败后的退避期内。
        case backingOff(until: Date)
        /// 跑了一次 Agent。`advanced` 表示游标推进了。
        case agentRun(mode: GenerationMode, status: String, advanced: Bool)
        /// 写了兜底时间线（或跳过了兜底时间线不需要的日终）。
        case fallback(mode: GenerationMode)
        /// 这段时间没有采到任何内容（暂停、只有被隐私策略跳过的采集）：没有调用模型，只由规则写下空白时段，游标推进。
        case nothingToDescribe(mode: GenerationMode)
        /// 存储出错（读游标、写运行记录）。
        case failed(errorType: String)
    }

    /// 一次计入失败（进入退避）的运行是怎么失败的。只用于日志与诊断：三种情况的退避完全相同。
    public enum FailureKind: String, Sendable, Equatable {
        /// 模型调用的瞬时失败（网络、限流、服务端错误、超时），执行器的重试已经用尽。
        case retriesExhausted = "retries_exhausted"
        /// 模型调用的不可重试的失败（鉴权、参数、内容被拒等）：不改配置的话重跑也不会成功。
        case notRetryable = "not_retryable"
        /// 不是模型调用失败：超出步数、预算或时间，或者模型自己结束但任务没有做完。
        case incomplete
    }

    public struct Status: Sendable, Equatable {
        public var lastTick: Tick?
        public var lastRunAt: Date?
        public var consecutiveFailures = 0
        /// 最近一次计入失败的运行的失败种类；运行成功后清空。
        public var lastFailureKind: FailureKind?
        public var agentRuns = 0
        public var fallbackRuns = 0

        public init() {}
    }

    public static let incrementalCursor = "memory-generation.incremental"
    public static let dayCloseCursor = "memory-generation.day-close"
    public static let fallbackIncrementalCursor = "memory-generation.fallback.incremental"
    public static let fallbackDayCloseCursor = "memory-generation.fallback.day-close"

    private let deps: Dependencies
    private let options: Options
    private var loop: Task<Void, Never>?
    private var backoffUntil: Date?
    /// 上一次查看时系统累计睡了多久。这一次的读数比它大，说明两次查看之间系统睡过——多半是刚醒，也可能只是后台唤醒的几秒。
    private var sleepSeen: TimeInterval?
    /// 上一次记进日志的决策（只在决策的种类变化时记一条，免得每两分钟一条）。
    private var lastLogged: String?
    /// 这一次 `plan` 看到的时间（游标、已入库到、最早的数据），决策为 idle 时记进日志。只有时间，没有内容。
    private var lastInputs = ""
    public private(set) var status = Status()
    /// 有一次 Agent 运行正在进行（定时的，或用户发起的"识别人物"）。同一时间只跑一个：
    /// actor 在等待执行器时可以重入，另一条路径不能趁机再启动一个。
    private var agentBusy = false
    private let log = AmaiLog.logger("memory-agent.schedule")

    public init(dependencies: Dependencies, options: Options = Options()) {
        self.deps = dependencies
        self.options = options
    }

    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let tick = await self.runOnce()
                // 刚跑完一段：积压时紧接着看下一段（每段都有自己的预算）；否则按间隔再看。
                let ran: Bool = switch tick {
                case .agentRun(_, _, let advanced): advanced
                case .fallback, .nothingToDescribe: true
                default: false
                }
                try? await Task.sleep(for: .seconds(ran ? 1 : self.options.interval))
            }
        }
    }

    /// 停止。进行中的运行被取消（执行器以 `cancelled` 结束、运行记录照常写完），游标不动。
    public func stop() async {
        let running = loop
        loop?.cancel()
        loop = nil
        await running?.value
    }

    @discardableResult
    public func runOnce() async -> Tick {
        let tick: Tick
        do {
            tick = try await plan()
        } catch is CancellationError {
            tick = .idle
        } catch {
            tick = .failed(errorType: String(describing: type(of: error)))
            log.error("memory generation schedule failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        status.lastTick = tick
        logDecision(tick)
        return tick
    }

    // MARK: - 识别人物（用户发起）

    /// 一次"识别人物"运行的结局。只有状态与数量，不含内容。
    public enum PeopleIdentification: Sendable, Equatable {
        /// 运行结束。`completed` 为 false 表示中途停下（超限、超时、取消、失败）：已经写下的关联保留，可以再运行一次继续。
        case finished(completed: Bool, status: String, accepted: Int, rejected: Int)
        /// 另一次记忆生成运行正在进行，稍后再试。
        case busy
        /// 没有可用的模型（未开启、未安装、未确认云端发送范围）。
        case unavailable(reason: String)
        case failed(errorType: String)
    }

    /// 把已有的长期记忆关联到人物档案（ADR-0016）。由用户在界面上发起，不在定时计划里，也不动任何游标。
    ///
    /// 用的是记忆生成的同一个引擎与同样的访问权限；没有引擎时不运行（兜底时间线与人物无关）。
    /// 用户明确要求的操作，不受"能否做重活"的限制；但不与另一次 Agent 运行同时进行。
    public func identifyPeople() async -> PeopleIdentification {
        guard !agentBusy else { return .busy }
        guard case .agent(let executor) = await deps.engine() else {
            if case .fallback(let reason) = await deps.engine() { return .unavailable(reason: reason) }
            return .unavailable(reason: "no engine")
        }
        agentBusy = true
        defer { agentBusy = false }
        let now = deps.clock.now()
        var configuration = options.task
        configuration.readClassification = await deps.readClassification?()
        let task = MemoryGenerationTask(
            database: deps.database, executor: executor, language: await deps.language(), timeZone: deps.timeZone,
            configuration: configuration
        )
        do {
            let outcome = try await task.run(GenerationRun(mode: .people, start: now, end: now))
            status.agentRuns += 1
            status.lastRunAt = deps.clock.now()
            log.notice(
                "people identification run \(outcome.runID, privacy: .public): \(outcome.statusLabel, privacy: .public), steps \(outcome.result.steps), accepted \(outcome.writesAccepted), rejected \(outcome.writesRejected)"
            )
            return .finished(
                completed: outcome.isComplete, status: outcome.statusLabel,
                accepted: outcome.writesAccepted, rejected: outcome.writesRejected
            )
        } catch {
            log.error("people identification failed: \(String(describing: type(of: error)), privacy: .public)")
            return .failed(errorType: String(describing: type(of: error)))
        }
    }

    /// 调度决策写进日志（notice，会落盘）：只在种类变化时写。2026-11-28 重启后不再运行时，info 级日志没有留下任何线索。
    private func logDecision(_ tick: Tick) {
        let kind: String = switch tick {
        case .idle: "idle"
        case .deferred: "deferred"
        case .backingOff: "backingOff"
        case .agentRun: "agentRun"
        case .fallback: "fallback"
        case .nothingToDescribe: "nothingToDescribe"
        case .failed: "failed"
        }
        guard kind != lastLogged else { return }
        lastLogged = kind
        log.notice("schedule decision \(kind, privacy: .public) \(kind == "idle" ? self.lastInputs : "", privacy: .public)")
    }

    private func plan() async throws -> Tick {
        let engine = await deps.engine()
        let fallback: Bool = if case .fallback = engine { true } else { false }
        let names = fallback
            ? (Self.fallbackIncrementalCursor, Self.fallbackDayCloseCursor)
            : (Self.incrementalCursor, Self.dayCloseCursor)
        let now = deps.clock.now()
        let asleepTotal = deps.systemSleepTime()
        let sleptSinceLastLook = sleepSeen.map { asleepTotal - $0 } ?? 0
        sleepSeen = asleepTotal
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = deps.timeZone
        let planner = GenerationPlanner(configuration: options.planner, calendar: calendar)
        let db = deps.database

        var incremental = try await db.cursor(names.0)
        var dayClose = try await db.cursor(names.1)
        if incremental == nil || dayClose == nil {
            // 第一次：从回填范围的起点开始；那一天之前的日子视为已经做过日终（不回头整理全部历史）。
            let start = now.addingTimeInterval(-options.initialBackfill)
            if incremental == nil {
                try await db.setCursor(names.0, to: start, now: now)
                incremental = start
            }
            if dayClose == nil {
                let day = calendar.startOfDay(for: start)
                try await db.setCursor(names.1, to: day, now: now)
                dayClose = day
            }
        }
        var ingested = try await deps.ingestedUntil()
        // 还在等事后识别的感知数据缺着文字：不越过它。
        if let pending = try await db.earliestPendingDeferredRecognition() { ingested = min(ingested, pending) }
        let nextIncremental = try await db.firstCaptureTime(atOrAfter: incremental!)
        let nextDayClose = try await db.firstCaptureTime(atOrAfter: dayClose!)
        let stamp = { (date: Date?) in date.map { ISO8601DateFormatter().string(from: $0) } ?? "-" }
        lastInputs = "incremental=\(stamp(incremental)) ingested=\(stamp(ingested)) nextData=\(stamp(nextIncremental))"
        guard let run = planner.nextRun(
            now: now, incrementalCursor: incremental, dayCloseCursor: dayClose, ingestedUntil: ingested,
            nextAfterIncremental: nextIncremental, nextAfterDayClose: nextDayClose
        ) else { return .idle }
        let cursor = run.mode == .incremental ? names.0 : names.1

        switch engine {
        case .fallback(let reason):
            // 日终对兜底时间线没有意义：只推进游标。
            if run.mode == .incremental {
                let timeline = FallbackTimeline(database: db, language: await deps.language(), timeZone: deps.timeZone)
                let report = try await timeline.fill(from: run.start, to: run.end)
                log.info("fallback timeline (\(reason, privacy: .public)): created \(report.created), unchanged \(report.unchanged), removed \(report.removed), covered \(report.covered)")
            }
            try await db.setCursor(cursor, to: run.end, now: deps.clock.now())
            status.fallbackRuns += 1
            status.lastRunAt = deps.clock.now()
            return .fallback(mode: run.mode)
        case .agent(let executor):
            if let until = backoffUntil, now < until { return .backingOff(until: until) }
            // 没有可描述的内容就不调用模型（2026-11-30：暂停的 7.5 小时里每 20 分钟一次空跑，每次约 2.2 万输入 token）。
            // 空白时段与一次正常完成的运行一样由规则写下。不调用模型，所以不受 shouldRun 限制。
            if try await !db.hasRecordedContent(from: run.start, to: run.end) {
                let report = try await FallbackTimeline(database: db, language: await deps.language(), timeZone: deps.timeZone)
                    .fill(from: run.start, to: run.end, origins: FallbackTimeline.ruleOrigins)
                try await db.setCursor(cursor, to: run.end, now: deps.clock.now())
                log.info("memory generation \(run.mode.rawValue, privacy: .public): nothing recorded, model not called; rule placeholders created \(report.created), removed \(report.removed)")
                return .nothingToDescribe(mode: run.mode)
            }
            guard deps.shouldRun() else { return .deferred }
            // 上一次查看之后系统睡过：现在可能只是合盖期间几秒钟的后台唤醒，启动的运行会被睡眠打断。
            // 等到下一次查看（系统在这之间一直醒着）再跑；真的醒来时只晚一个查看间隔。
            guard sleptSinceLastLook < options.sleepTolerance else {
                log.notice("memory generation \(run.mode.rawValue, privacy: .public) deferred: system slept \(Int(sleptSinceLastLook))s since the last look")
                return .deferred
            }
            // 用户发起的"识别人物"正在进行：等它结束。
            guard !agentBusy else { return .deferred }
            var configuration = options.task
            configuration.readClassification = await deps.readClassification?()
            let task = MemoryGenerationTask(
                database: db, executor: executor, language: await deps.language(), timeZone: deps.timeZone,
                configuration: configuration
            )
            agentBusy = true
            defer { agentBusy = false }
            let asleepBeforeRun = deps.systemSleepTime()
            let outcome = try await task.run(run)
            let sleptDuringRun = deps.systemSleepTime() - asleepBeforeRun
            status.agentRuns += 1
            status.lastRunAt = deps.clock.now()
            let record = outcome.result.record
            // 逐步的结构只有数量：每步的 token 与工具调用的结局。
            let rejectedCalls = record.stepTrace.reduce(0) { $0 + $1.toolCalls.filter { $0.outcome != .ok }.count }
            log.info(
                "memory generation \(run.mode.rawValue, privacy: .public) run \(outcome.runID, privacy: .public): \(outcome.statusLabel, privacy: .public), steps \(record.steps), tool calls \(record.toolCalls) (not ok \(rejectedCalls)), tokens \(record.usage.inputTokens)/\(record.usage.outputTokens), writes \(outcome.writesAccepted)/\(outcome.writesRejected)"
            )
            if outcome.advancesCursor {
                try await db.setCursor(cursor, to: run.end, now: deps.clock.now())
                status.consecutiveFailures = 0
                status.lastFailureKind = nil
                backoffUntil = nil
            } else if outcome.result.status != .cancelled {
                if sleptDuringRun >= options.sleepTolerance {
                    // 运行期间系统睡过：没做完是被睡眠打断的（连接断了、墙钟上限在睡眠里过期），不是引擎出了问题。
                    // 不计失败、不退避；游标没动，系统醒着之后重跑同一段时间。
                    log.notice(
                        "memory generation \(run.mode.rawValue, privacy: .public) run \(outcome.runID, privacy: .public) interrupted by system sleep (\(Int(sleptDuringRun))s asleep): \(outcome.statusLabel, privacy: .public), not counted as a failure"
                    )
                } else {
                    status.consecutiveFailures += 1
                    backoffUntil = deps.clock.now().addingTimeInterval(options.failureBackoff)
                    // 退避对三种失败一视同仁；日志里分开，排查时能看出是服务不稳（重试用尽）还是配置有问题（不可重试）。
                    let kind: FailureKind = switch record.modelFailureTransient {
                    case true?: .retriesExhausted
                    case false?: .notRetryable
                    case nil: .incomplete
                    }
                    status.lastFailureKind = kind
                    log.notice(
                        "memory generation \(run.mode.rawValue, privacy: .public) run \(outcome.runID, privacy: .public) failed (\(kind.rawValue, privacy: .public), category \(record.modelFailureCategory ?? "-", privacy: .public), model retries \(record.modelRetries)): backing off \(Int(self.options.failureBackoff))s, consecutive failures \(self.status.consecutiveFailures)"
                    )
                }
            }
            return .agentRun(mode: run.mode, status: outcome.statusLabel, advanced: outcome.advancesCursor)
        }
    }
}

/// 云端引擎的授权记录（ADR-0015：用户的选择即授权）怎样与设置保持一致。
///
/// 只有同时满足下面三条时，存储层才有这个云端引擎的授权记录：记忆生成已开启；用户为记忆整理选的是这个云端模型；
/// 用户在设置里对**这一个**模型确认过发送范围（换了模型要重新确认）。其余情况撤销已有的引擎授权——
/// 包括之前确认过、后来换掉的那个。本机引擎不需要授权记录。
public enum CloudEngineGrant {
    /// 应当持有引擎授权的主体名；nil 表示不应有任何云端引擎授权。
    public static func desiredPrincipal(
        generationEnabled: Bool, engineSendsDataOffDevice: Bool, principalName: String?, confirmedPrincipal: String?
    ) -> String? {
        guard generationEnabled, engineSendsDataOffDevice, let principalName, !principalName.isEmpty,
              principalName == confirmedPrincipal else { return nil }
        return principalName
    }

    /// 让存储里的引擎授权与 `desired` 一致：写下（或刷新图像开关）desired 的授权，撤销其他云端引擎的授权。
    /// 返回撤销的主体名。助手不借用引擎授权（它是下游主体 `assistant`），这里只有记忆生成引擎。
    @discardableResult
    public static func sync(_ database: AmaiDatabase, desired: String?, allowsImages: Bool) async throws -> [String] {
        let prefix = AccessPrincipal.cloudEngine("").identifier
        var revoked: [String] = []
        for grant in try await database.grants() where grant.scope == AccessScope.engine.storageValue && grant.principal.hasPrefix(prefix) {
            let name = String(grant.principal.dropFirst(prefix.count))
            guard name != desired else { continue }
            try await database.revokeCloudEngine(name)
            revoked.append(name)
        }
        if let desired { try await database.authorizeCloudEngine(desired, allowsImages: allowsImages) }
        return revoked
    }
}
