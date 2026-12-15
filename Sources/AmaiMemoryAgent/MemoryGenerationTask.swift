import AmaiAgent
import AmaiCore
import AmaiStore
import CryptoKit
import Foundation
import os

/// 模型自己"正常结束"的一次运行，有没有真的把任务做完。
///
/// 执行器只知道模型不再调用工具、说了一段话——说的可以是"已经记完"，也可以是"我接下来打算……"。
/// 这里只用**这次运行实际做过什么**来判断，不读那段话：
///
/// - 没有成功读过这次运行的输入：没法完成任务。输入按运行的种类算——增量运行是这段时间的感知数据
///   （概览或感知数据的检索、读取），日终运行还包括当天的活动记录，"识别人物"是已有的记忆与人物。只查了别的东西不算。
/// - 最后一次写入尝试是**没写成的**（参数不合 schema、证据引用写错或没给、时间写错……）：模型想写而没写成就结束了。
///
/// 其余情况算完成，包括**一次写入都没有**：读过这段时间之后判断没有值得记的、或已有的记录已经覆盖，是常见而合理的结果
///（2026-12-07：真实数据上 397 次正常结束的增量运行里有 58 次没有被接受的写入）。写入因为"已经有了"
/// 或者写入规则本身不允许（与已有活动重叠、近似重复、用户改过、社交推断、条目已满……）而被拒绝，同样是任务做完了的样子——
/// 那些拒绝说的是"这条不该写"，不是"没写成"。写入校验、证据要求与隐私限制都不因为这里而放宽：这里只决定这次运行算不算完成。
public enum GenerationCompletion: Sendable, Equatable {
    case complete
    case incomplete(Reason)

    public enum Reason: String, Sendable, Equatable {
        /// 没有成功读过任何输入。
        case inputNotRead = "input_not_read"
        /// 最后一次写入尝试没写成，模型没有改对就结束了。
        case unresolvedWrite = "unresolved_write"
    }

    public var isComplete: Bool { self == .complete }

    /// "没写成"的拒绝原因：调用本身没有形成一次合格的写入。与之相对的是"这条不该写"（重复、受保护、规则不允许），那些不在这里。
    static let unformedWriteReasons: Set<String> = [
        "invalid_arguments", "invalid_evidence_ref", "missing_evidence", "evidence_not_found",
        "invalid_time", "invalid_time_range", "invalid_privacy_level",
        "unknown_category", "unknown_section", "unknown_activity_category", "invalid_text", "empty_text",
    ]

    /// 各种运行的"输入"由哪些读取工具给出。
    static func inputTools(for mode: GenerationMode) -> Set<String> {
        let perception: Set<String> = ["get_perception_overview", "search_observations", "get_observation"]
        switch mode {
        case .incremental: return perception
        case .dayClose: return perception.union(["search_activities", "get_activity"])
        case .people: return ["search_memories", "get_memory", "get_memory_evidence", "search_person", "get_person"]
        }
    }

    /// 按这次运行逐步的工具调用来判断。只在执行器报告 `completed` 时有意义。
    /// - Parameters:
    ///   - steps: 运行的逐步记录（工具名、结局、拒绝原因；没有任何内容）。
    ///   - readTools: 工具目录里读取类工具的名字。其余的调用——写入类工具，以及目录里没有的名字（模型编的、或读不出来的调用）——都按写入尝试算。
    static func assess(steps: [AgentStepTrace], mode: GenerationMode, readTools: Set<String>) -> GenerationCompletion {
        let calls = steps.flatMap(\.toolCalls)
        let inputs = inputTools(for: mode)
        guard calls.contains(where: { inputs.contains($0.tool) && $0.outcome == .ok }) else {
            return .incomplete(.inputNotRead)
        }
        if let last = calls.last(where: { !readTools.contains($0.tool) }), last.outcome != .ok {
            switch last.outcome {
            case .invalidArguments, .unknownTool:
                return .incomplete(.unresolvedWrite)
            case .toolError:
                if let reason = last.rejectReason, unformedWriteReasons.contains(reason) { return .incomplete(.unresolvedWrite) }
            default:
                // 超时、被拒绝执行、被取消：运行本身不会以 completed 结束，这里不另作判断。
                break
            }
        }
        return .complete
    }
}

/// 一次记忆生成运行的结果。
public struct MemoryGenerationOutcome: Sendable {
    /// `agent_run.id`：运行记录、审计记录与这次运行写入的数据（`origin = agent:<id>`）都按它关联。
    public let runID: String
    public let run: GenerationRun
    /// 执行器给出的结果（状态、步数、用量、工具调用统计）。
    public let result: AgentResult
    /// 被接受 / 被拒绝的写入次数（进入了 `MemoryWriter` 校验的那些）。
    public let writesAccepted: Int
    public let writesRejected: Int
    /// 执行器报告 `completed` 时，这次运行是否真的做完了（见 `GenerationCompletion`）。其他状态下是 `.complete`，不参与判断。
    public let completion: GenerationCompletion

    /// 这次运行算不算做完：模型自己正常结束，并且不是"没读输入"或"没写成就停了"。
    public var isComplete: Bool { result.status == .completed && completion.isComplete }

    /// 给日志与界面的状态名：执行器的状态；正常结束但没做完时是 `incomplete`。
    public var statusLabel: String {
        if result.status == .completed, case .incomplete = completion { return "incomplete" }
        return result.status.rawValue
    }

    /// 只有做完了（`isComplete`）才可以把对应的游标推进到 `run.end`。
    ///
    /// 其他情况（超限、超时、取消、失败、没做完）下游标不动，下次会得到同一段时间。这次已经写入的活动与记忆**保留**——
    /// 它们各自都通过了校验，丢掉只会浪费已经做完的部分。重跑时：
    /// - 模型按提示先查已有的记录，延续或更新它们；
    /// - 即使它不查、原样再写一遍：与已有活动大段重叠的新活动被拒绝，文字相同的记忆并入已有的那条，
    ///   近似相同的被拒绝——不会出现重复的条目。
    /// - 做不到的部分：模型换了一种切分方式（重叠不到阈值）或换了一种说法（相似度不到阈值）时，校验认不出是同一件事。
    public var advancesCursor: Bool { isComplete }
}

/// 把一次记忆生成运行串起来（ADR-0013）：运行记录 → 工具目录 → 提示词 → 执行器 → 收尾。
///
/// 这里只管"跑一次"。什么时候跑、跑哪一段由 `GenerationPlanner` 的调用方决定，游标的读写也在调用方：
/// 按 `MemoryGenerationOutcome.advancesCursor` 决定是否推进。
public struct MemoryGenerationTask: Sendable {
    public struct Configuration: Sendable {
        /// 各模式的预算。**初值，待评测**：需要用真实模型的影子运行来定（方案 §11 E8）。
        /// 增量运行覆盖至多两小时的数据，日终运行覆盖一整天并且要通读活动、对照已有记忆，所以给得更多。
        public var incrementalBudgets = AgentBudgets(maxSteps: 40, maxTokens: 600_000, maxWallClock: .seconds(10 * 60))
        public var dayCloseBudgets = AgentBudgets(maxSteps: 80, maxTokens: 1_500_000, maxWallClock: .seconds(30 * 60))
        /// "识别人物"运行：通读已有的记忆并逐条关联，步数多、每步的结果小。**初值，待评测。**
        public var peopleBudgets = AgentBudgets(maxSteps: 120, maxTokens: 1_500_000, maxWallClock: .seconds(30 * 60))
        /// "识别人物"运行一次最多新建多少个人物（平常的运行见 `MemoryPolicy.maxNewPeoplePerRun`）。
        public var maxNewPeoplePerIdentification = 60
        public var policy = MemoryPolicy()
        /// 工具目录的组成。再加一组工具时在这里追加。
        public var toolGroups = GenerationTools.standardGroups
        /// 读到的未分类感知数据怎样分类（ADR-0015，2026-11-28）。nil：不自动分类，由模型用 `classify_content` 定级（评测默认如此）。
        public var readClassification: ReadClassification?
        /// 运行结束时最多等多久，让这次运行读到的数据分类完（秒）。超时的部分之后照常写回。
        public var readClassificationDrain: TimeInterval = 120

        public init() {}

        public func budgets(for mode: GenerationMode) -> AgentBudgets {
            switch mode {
            case .incremental: incrementalBudgets
            case .dayClose: dayCloseBudgets
            case .people: peopleBudgets
            }
        }
    }

    public let database: AmaiDatabase
    public let executor: any AgentExecutor
    public let language: MemoryLanguage
    public let timeZone: TimeZone
    public var configuration: Configuration
    private let logger = AmaiLog.logger("memory-agent")

    public init(
        database: AmaiDatabase, executor: any AgentExecutor, language: MemoryLanguage,
        timeZone: TimeZone = .current, configuration: Configuration = Configuration()
    ) {
        self.database = database
        self.executor = executor
        self.language = language
        self.timeZone = timeZone
        self.configuration = configuration
    }

    /// 跑一次。结束状态都在返回值里；只有存储层出错（运行记录写不进去）或工具定义不合格时才抛错。
    ///
    /// 取消 = 取消调用它的 Task：执行器以 `cancelled` 结束，这里照常等最后一次写入收尾、写完运行记录再返回。
    public func run(_ run: GenerationRun, onEvent: AgentEventHandler? = nil) async throws -> MemoryGenerationOutcome {
        // 运行记录要在执行器开始之前登记，所以标识由这里生成，再交给宿主：两边的标识一致。
        let runUUID = UUID()
        let runID = runUUID.uuidString
        let ledger = RunReadLedger()
        let evidence = RunEvidenceIndex()
        let scope = RunScope(id: runID, mode: run.mode, start: run.start, end: run.end, model: executor.modelIdentifier)
        let readClassifier = configuration.readClassification.map(RunReadClassifier.init)
        var policy = configuration.policy
        if run.mode == .people { policy.maxNewPeoplePerRun = configuration.maxNewPeoplePerIdentification }
        let writer = MemoryWriter(
            database: database, run: scope, evidence: evidence, language: language, timeZone: timeZone, policy: policy,
            suggestsClassification: readClassifier == nil
        )
        let catalog = try GenerationTools.catalog(
            GenerationToolEnvironment(
                database: database, ledger: ledger, evidence: evidence, writer: writer,
                timeZone: timeZone, language: language, policy: policy, readClassifier: readClassifier
            ),
            groups: configuration.toolGroups,
            only: run.mode == .people ? PersonTools.identificationToolNames : nil
        )
        let request = AgentRunRequest(
            systemPrompt: GenerationPrompts.system(language: language, autoClassifiesReads: readClassifier != nil),
            task: GenerationPrompts.task(for: run, timeZone: timeZone),
            tools: catalog,
            budgets: configuration.budgets(for: run.mode),
            runID: runUUID
        )
        try await database.beginRun(AgentRunStart(
            id: runID, mode: run.mode.rawValue, rangeStart: run.start, rangeEnd: run.end,
            executor: executor.identifier, model: executor.modelIdentifier,
            promptDigest: Self.digest(request.effectiveSystemPrompt), toolsDigest: catalog.digest
        ))
        logger.notice("generation run started mode=\(run.mode.rawValue, privacy: .public) tools=\(catalog.tools.count)")

        let result = await executor.run(request, onEvent: onEvent)

        // 收尾不受取消影响：这次调用可能正是因为被取消才走到这里，运行记录仍然要写完。
        let database = database
        let drain = configuration.readClassificationDrain
        let outcome = try await Task { () -> MemoryGenerationOutcome in
            await readClassifier?.drain(timeout: drain)
            // 宿主在超时或取消时不等工具返回；最后一次写入可能还在提交。等它结束，运行记录才与数据一致。
            await writer.quiesce()
            // 没有进入 `MemoryWriter` 的写入调用（参数不合格、运行停止之后才提交）也记入审计。
            // 它们排在这次运行其余记录的后面，不是发生的先后：审计表没有序号列。
            let writeTools = Dictionary(uniqueKeysWithValues: catalog.tools.filter { $0.access == .write }.map { ($0.name, $0) })
            for write in result.record.writes where !write.accepted {
                guard writeTools[write.tool] != nil, let reason = write.rejectReason, Self.hostOnlyReasons.contains(reason) else { continue }
                let (kind, operation) = Self.auditTarget(tool: write.tool)
                try await database.recordRunWrite(runId: runID, AgentRunWrite(
                    targetKind: kind, targetId: nil, operation: operation, accepted: false, rejectReason: reason
                ))
            }
            let read = await ledger.disclosure
            // 模型自己结束了，不等于任务做完了：没读输入、或者想写没写成就停下的，记为失败，游标不动（见 `GenerationCompletion`）。
            let completion: GenerationCompletion = result.status == .completed
                ? GenerationCompletion.assess(
                    steps: result.record.stepTrace, mode: run.mode,
                    readTools: Set(catalog.tools.filter { $0.access == .read }.map(\.name))
                )
                : .complete
            var incompleteReason: String?
            if case .incomplete(let reason) = completion { incompleteReason = "task_incomplete:\(reason.rawValue)" }
            try await database.finishRun(id: runID, AgentRunFinish(
                status: incompleteReason == nil ? Self.storeStatus(result.status) : .failed, steps: result.steps,
                inputTokens: result.usage.inputTokens, outputTokens: result.usage.outputTokens,
                read: PrivacyFloor(level: read.maxLevel, unclassified: read.includesUnclassified),
                // 只有类别与类型名，不含内容。
                error: incompleteReason ?? result.record.failure?.rawValue ?? result.record.errorType,
                diagnostics: Self.diagnostics(result.record, drainedClassification: await readClassifier?.requests)
            ))
            // "识别人物"不写活动，也不对应一段时间：不碰时间线上的占位。没做完的运行也不碰：那段时间还要重跑。
            if result.status == .completed, completion.isComplete, run.mode != .people {
                // 兜底时间线的占位：被这次运行写下的正式活动大段覆盖的，清掉；Agent 没有描述的时段保留占位。
                // 清理失败不影响这次运行的结果。
                do {
                    try await Self.clearCoveredPlaceholders(in: run, database: database)
                    // 空闲与隐私暂停的时段由规则写下（Agent 只描述在做的事）；被正式活动大段覆盖的不写。
                    _ = try await FallbackTimeline(database: database, language: language, timeZone: timeZone)
                        .fill(from: run.start, to: run.end, origins: FallbackTimeline.ruleOrigins)
                } catch {
                    logger.error("could not update rule placeholders: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
            return MemoryGenerationOutcome(
                runID: runID, run: run, result: result,
                writesAccepted: await writer.acceptedCount, writesRejected: await writer.rejectedCount,
                completion: completion
            )
        }.value
        logger.notice(
            "generation run finished mode=\(run.mode.rawValue, privacy: .public) status=\(outcome.statusLabel, privacy: .public) steps=\(result.steps) accepted=\(outcome.writesAccepted) rejected=\(outcome.writesRejected)"
        )
        return outcome
    }

    /// 写进 `agent_run.diagnostics` 的 JSON：逐步用量与工具调用、执行器事件时间线、工具统计。只有结构信息（见 `AgentTraceEvent`）。
    struct Diagnostics: Codable {
        var durationSeconds: Double
        var toolCalls: Int
        var toolStats: [String: ToolCallStats]
        var modelRetries: Int
        /// 重试按失败类别的计数；没有重试时不写。
        var modelRetryCategories: [String: Int]?
        /// 运行因模型调用失败而结束时：失败的类别，以及它是瞬时失败（重试用尽）还是不可重试的失败。
        var modelFailureCategory: String?
        var modelFailureTransient: Bool?
        var stalledRounds: Int
        var cachedInputTokens: Int
        /// 这次运行发出的读后分类请求次数（合并后的批次）。
        var classificationRequests: Int?
        var steps: [AgentStepTrace]
        var events: [AgentTraceEvent]
    }

    static func diagnostics(_ record: AmaiAgent.AgentRunRecord, drainedClassification: Int?) -> String? {
        let value = Diagnostics(
            durationSeconds: (record.durationSeconds * 10).rounded() / 10, toolCalls: record.toolCalls,
            toolStats: record.toolStats.filter { $0.value.calls > 0 },
            modelRetries: record.modelRetries,
            modelRetryCategories: record.modelRetryCategories.isEmpty ? nil : record.modelRetryCategories,
            modelFailureCategory: record.modelFailureCategory, modelFailureTransient: record.modelFailureTransient,
            stalledRounds: record.stalledRounds,
            cachedInputTokens: record.usage.cachedInputTokens, classificationRequests: drainedClassification,
            steps: record.stepTrace, events: record.executorTrace
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }

    static func clearCoveredPlaceholders(in run: GenerationRun, database: AmaiDatabase) async throws {
        var query = ActivityQuery()
        query.from = run.start
        query.to = run.end
        query.limit = 2000
        let activities = try await database.searchActivities(query, as: .owner)
        let formal = activities.filter { !FallbackTimeline.isPlaceholder($0) }
        for placeholder in activities where FallbackTimeline.isPlaceholder(placeholder) {
            let covered = formal.contains {
                FallbackTimeline.overlapFraction(placeholder.start, placeholder.end, $0.start, $0.end) >= 0.5
            }
            if covered { try await database.deleteActivity(id: placeholder.id, by: .system(placeholder.origin)) }
        }
    }

    /// 宿主拒绝、工具的处理函数没有运行的情况。超时、取消、工具抛错时处理函数运行过，`MemoryWriter` 已经自己记了审计。
    static let hostOnlyReasons: Set<String> = ["invalid_arguments", "refused"]

    static func auditTarget(tool: String) -> (kind: String, operation: String) {
        switch tool {
        case "upsert_activity": ("activity", "upsert")
        case "create_memory": ("memory", "create")
        case "update_memory": ("memory", "update")
        case "merge_memories": ("memory", "merge")
        case "retire_memory": ("memory", "retire")
        case "classify_content": ("classification", "classify")
        case "create_person": ("person", "create")
        case "update_person": ("person", "update")
        case "link_person_memory": ("person", "link")
        case "unlink_person_memory": ("person", "unlink")
        case "merge_person": ("person", "propose_merge")
        default: ("tool", tool)
        }
    }

    static func storeStatus(_ status: AmaiAgent.AgentRunStatus) -> AmaiStore.AgentRunStatus {
        switch status {
        case .completed: .completed
        case .maxSteps: .maxSteps
        case .budget: .budget
        case .timeout: .timeout
        case .cancelled: .cancelled
        case .failed: .failed
        }
    }

    /// 与宿主运行记录里的 `promptDigest` 同一种算法（实际系统提示的 SHA-256）。
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
