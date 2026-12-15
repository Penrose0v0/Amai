import AmaiCore
import Foundation
import os

/// `AgentRunHost.invoke` 的返回值：交给模型的工具结果，以及这次调用之后运行是否必须停止。
public struct ToolInvocation: Sendable, Equatable {
    /// 目录里的工具名；模型调用了不存在的工具时为 nil。
    public let tool: String?
    public let outcome: ToolCallOutcome
    /// 交给模型的文本：工具的输出已放进"不可信数据"标记，宿主的说明在标记之外。
    public let text: String
    /// 随结果交给模型的 JPEG 图像（执行器不支持图像时为空）。
    public let images: [Data]
    /// 非 nil 时执行器必须立即结束运行（调用 `finish`），不得再提交工具调用或开始新的一轮。
    public let stop: AgentStop?
}

/// 一次 Agent 运行的宿主：所有工具调用的唯一入口，也是预算、访问主体、结果封装、审计与运行记录的唯一实现。
///
/// 每次运行创建一个，执行器按下面的顺序使用：
///
///     每一轮开始        beginStep()           → 非 nil 就停止
///     模型调用结束      recordUsage(_:)
///     每个工具调用      invoke(id:name:argumentsJSON:) → 把 text / images 交回模型；stop 非 nil 就停止
///     结束              finish(...)           → 返回值就是 `AgentExecutor.run` 的返回值
///
/// 宿主一旦判定停止（超限、取消、连续无效调用），这个判定不可撤销：之后的工具调用一律拒绝，
/// `finish` 给出的状态以宿主的判定为准，执行器无法把它改成 `completed`。
///
/// 取消：调用宿主方法的 Task 被取消，或调用 `cancel()`，两者等价。
public actor AgentRunHost {
    public nonisolated let runID: UUID
    public nonisolated let principal: AccessPrincipal
    /// 实际交给模型的系统提示（`AgentRunRequest.effectiveSystemPrompt`）。
    public nonisolated let systemPrompt: String
    public nonisolated let catalog: ToolCatalog
    public nonisolated let budgets: AgentBudgets

    private let executorIdentifier: String
    private let modelIdentifier: String
    private let capabilities: AgentCapabilities
    private let onEvent: AgentEventHandler?
    private let promptDigest: String
    private let taskDigest: String
    private let startedAt: Date
    private let startInstant: ContinuousClock.Instant
    private let deadline: ContinuousClock.Instant
    private let logger = AmaiLog.logger("agent")

    private struct Cancellation: Sendable {
        var cancelled = false
        var cancelInFlight: (@Sendable () -> Void)?
    }
    private nonisolated let cancellation = OSAllocatedUnfairLock(initialState: Cancellation())

    /// 诊断事件。执行器的读取线程、内部 MCP 入口与宿主自己都会写，所以放在锁里而不是 actor 状态里。
    private struct TraceState: Sendable {
        var events: [AgentTraceEvent] = []
        var dropped = 0
        var lastAt: ContinuousClock.Instant
        var lastKind = "run.started"
    }
    private nonisolated let traceState: OSAllocatedUnfairLock<TraceState>
    /// 一次运行最多保留的诊断事件数；超出的只计数（`trace.dropped`）。
    static let maxTraceEvents = 600

    private var stopped: AgentStop?
    private var result: AgentResult?
    private var steps = 0
    private var usage = AgentUsage()
    private var toolCalls = 0
    private var consecutiveInvalid = 0
    private var toolStats: [String: ToolCallStats] = [:]
    private var unknownToolCalls = 0
    private var refusedToolCalls = 0
    private var truncatedToolResults = 0
    private var modelRetries = 0
    private var modelRetryCategories: [String: Int] = [:]
    private var modelFailure: (category: String, transient: Bool)?
    private var stalledRounds = 0
    private var writes: [AgentWriteAudit] = []
    private var stepTrace: [AgentStepTrace] = []

    // 工具一个一个执行：写入类工具不能并发，读取类工具并发也没有收益（结果反正要按顺序交回模型）。
    // 串行在宿主这里保证，子进程类 Runtime 经 MCP 并发发来的调用也会排队。
    private var toolRunning = false
    private var toolWaiters: [CheckedContinuation<Void, Never>] = []

    public init(request: AgentRunRequest, executor: some AgentExecutor, onEvent: AgentEventHandler? = nil) {
        runID = request.runID ?? UUID()
        principal = executor.principal
        systemPrompt = request.effectiveSystemPrompt
        catalog = request.tools
        budgets = request.budgets
        executorIdentifier = executor.identifier
        modelIdentifier = executor.modelIdentifier
        capabilities = executor.capabilities
        self.onEvent = onEvent
        promptDigest = AgentDigest.sha256(request.effectiveSystemPrompt)
        taskDigest = AgentDigest.sha256(request.task)
        startedAt = Date()
        startInstant = ContinuousClock.now
        deadline = startInstant.advanced(by: request.budgets.maxWallClock)
        traceState = OSAllocatedUnfairLock(initialState: TraceState(lastAt: startInstant))

        for name in request.tools.names { toolStats[name] = ToolCallStats() }
        logger.notice(
            "run started executor=\(executor.identifier, privacy: .public) model=\(executor.modelIdentifier, privacy: .public) tools=\(request.tools.tools.count) maxSteps=\(request.budgets.maxSteps) maxTokens=\(request.budgets.maxTokens)"
        )
        onEvent?(.started(AgentRunStart(
            runID: runID, executor: executor.identifier, model: executor.modelIdentifier, principal: executor.principal
        )))
    }

    // MARK: 预算

    /// 开始新的一轮（一次模型调用）之前调用。返回非 nil 表示不得开始，必须结束运行。
    public func beginStep() -> AgentStop? {
        if let stop = gate() { return stop }
        guard steps < budgets.maxSteps else { return stop(AgentStop(.maxSteps)) }
        steps += 1
        stepTrace.append(AgentStepTrace(step: steps))
        return nil
    }

    /// 检查是否已经必须停止（取消、墙钟、token）。不计步。
    public func checkpoint() -> AgentStop? {
        gate()
    }

    /// 累加一次模型调用的用量。超出预算的后果在下一次 `beginStep` / `invoke` 时生效：
    /// 用量只有在调用结束后才知道，能拦住的是"继续"，不是已经发生的那一次。
    public func recordUsage(_ callUsage: ChatUsage) {
        usage.inputTokens += callUsage.inputTokens
        usage.outputTokens += callUsage.outputTokens
        usage.cachedInputTokens += callUsage.cachedInputTokens
        if !stepTrace.isEmpty {
            stepTrace[stepTrace.count - 1].inputTokens += callUsage.inputTokens
            stepTrace[stepTrace.count - 1].outputTokens += callUsage.outputTokens
            stepTrace[stepTrace.count - 1].cachedInputTokens += callUsage.cachedInputTokens
        }
        onEvent?(.usage(usage))
    }

    /// 距离墙钟上限还有多久（不小于零）。执行器用它给模型调用设时限。
    public var remainingWallClock: Duration {
        max(.zero, deadline - ContinuousClock.now)
    }

    /// 距离 token 预算还有多少（不小于零）。
    public var remainingTokens: Int {
        max(0, budgets.maxTokens - usage.totalTokens)
    }

    /// 执行器重试了一次模型调用。只用于运行记录与诊断。
    /// - Parameters:
    ///   - category: 导致重试的失败的类别（`TransientFailure.failureCategory`、`timeout`）。只能是固定的短代码，不得带内容。
    ///   - wait: 重试之前等多久。
    public func noteModelRetry(category: String = "unknown", wait: Duration = .zero) {
        modelRetries += 1
        modelRetryCategories[category, default: 0] += 1
        trace("model.retry", "attempt=\(modelRetries) category=\(category) wait_ms=\(Int(wait.seconds * 1000))")
    }

    /// 一次模型调用最终失败（不再重试）。`transient` 表示这类失败本来值得重试，只是重试用尽或服务端要求等得太久。
    public func noteModelFailure(category: String, transient: Bool) {
        modelFailure = (category, transient)
        trace("model.failed", "category=\(category) transient=\(transient)")
    }

    /// 模型这一轮既没有调用工具，也没有正常结束。只用于运行记录。
    public func noteStalledRound() {
        stalledRounds += 1
    }

    // MARK: 取消

    /// 取消这次运行：正在执行的工具被取消，之后的调用一律拒绝。可以从任何线程调用。
    public nonisolated func cancel() {
        let cancelInFlight = cancellation.withLock { state -> (@Sendable () -> Void)? in
            state.cancelled = true
            return state.cancelInFlight
        }
        cancelInFlight?()
    }

    /// 在宿主的时限与取消之下运行一次调用。执行器用它包住模型调用，这样 `cancel()` 也能打断它。
    /// - Parameter settleAfterTimeout: 超时（不含取消）之后，再等被包住的调用自己结束这么久，按它的真实结果返回。
    func runBounded<Value: Sendable>(
        timeout: Duration, settleAfterTimeout: Duration? = nil, _ operation: @escaping @Sendable () async throws -> Value
    ) async -> BoundedOutcome<Value> {
        let call = BoundedCall(timeout: min(timeout, remainingWallClock), operation: operation)
        let alreadyCancelled = cancellation.withLock { state -> Bool in
            state.cancelInFlight = { call.cancel() }
            return state.cancelled
        }
        if alreadyCancelled { call.cancel() }
        var outcome = await call.outcome()
        if case .timedOut = outcome, let settleAfterTimeout, let settled = await call.settled(within: settleAfterTimeout) {
            outcome = settled
        }
        cancellation.withLock { $0.cancelInFlight = nil }
        return outcome
    }

    /// 写入类工具超时之后最多再等多久它自己结束。等的时候仍占着工具槽：下一个写入不会与它交错。
    static let writeSettleLimit: Duration = .seconds(2)

    // MARK: 诊断

    /// 记下一条诊断事件（同时写进日志，notice 级会落盘）。可以从任何线程调用。
    /// `detail` 只能放结构信息（工具名、状态、次数、状态码），见 `AgentTraceEvent`。
    public nonisolated func trace(_ kind: String, _ detail: String? = nil) {
        let now = ContinuousClock.now
        let ms = Int((now - startInstant).seconds * 1000)
        traceState.withLock { state in
            state.lastAt = now
            state.lastKind = kind
            if state.events.count < Self.maxTraceEvents {
                state.events.append(AgentTraceEvent(ms: ms, kind: kind, detail: detail))
            } else {
                state.dropped += 1
            }
        }
        logger.notice("trace run=\(self.runID.uuidString.prefix(8), privacy: .public) +\(ms)ms \(kind, privacy: .public) \(detail ?? "", privacy: .public)")
    }

    /// 距上一条诊断事件过了多久，以及那条事件是什么。执行器用它判断"长时间没有进展"时在等什么。
    public nonisolated var sinceLastTrace: (seconds: Double, kind: String) {
        traceState.withLock { ((ContinuousClock.now - $0.lastAt).seconds, $0.lastKind) }
    }

    /// 当前是否有工具在执行、几个在排队。只用于诊断。
    public var toolSlotState: (running: Bool, waiting: Int) {
        (toolRunning, toolWaiters.count)
    }

    // MARK: 工具调用

    /// 执行一次工具调用。**从不抛错**：无效的调用、工具的失败、超时都变成给模型看的结果。
    ///
    /// - Parameters:
    ///   - id: 模型给这次调用的标识，只用于执行器把结果对回去；宿主不解释它。
    ///   - name: 模型给出的工具名（可能不存在）。
    ///   - argumentsJSON: 模型给出的参数文本（可能不是合法的 JSON）。
    public func invoke(id: String, name: String, argumentsJSON: String) async -> ToolInvocation {
        let queued = toolRunning
        if queued { trace("tool.queued", catalog.tool(named: name)?.name ?? AgentEvent.unknownToolName) }
        await acquireToolSlot()
        defer { releaseToolSlot() }

        let tool = catalog.tool(named: name)
        toolCalls += 1
        let sequence = toolCalls
        // 模型编造的工具名可能带有内容，事件里统一用占位名。
        onEvent?(.toolCall(
            name: tool?.name ?? AgentEvent.unknownToolName, argumentsDigest: AgentDigest.sha256(argumentsJSON)
        ))

        // 运行已经停止、或这次调用超出了次数上限：不执行。
        var refusal = gate()
        if refusal == nil, toolCalls > budgets.maxToolCalls { refusal = stop(AgentStop(.maxSteps)) }
        if let refusal {
            refusedToolCalls += 1
            let rendered = ToolResultRenderer.hostMessage(
                tool: tool?.name, state: "未执行", detail: "这次运行已经停止（\(Self.reason(refusal.status))），不再执行任何工具。"
            )
            return conclude(
                tool: tool, sequence: sequence, outcome: refusal.status == .cancelled ? .cancelled : .refused,
                rendered: rendered, started: nil
            )
        }

        guard let tool else {
            unknownToolCalls += 1
            let available = catalog.names.joined(separator: "、")
            let rendered = ToolResultRenderer.hostMessage(
                tool: nil, state: "未执行", detail: "没有这个工具。可用的工具：\(available.isEmpty ? "（无）" : available)。"
            )
            return conclude(tool: nil, sequence: sequence, outcome: .unknownTool, rendered: rendered, started: nil)
        }
        toolStats[tool.name, default: ToolCallStats()].calls += 1

        let arguments: ToolArguments
        switch Self.parseArguments(argumentsJSON, for: tool) {
        case .success(let parsed):
            arguments = parsed
        case .failure(let problem):
            let rendered = ToolResultRenderer.hostMessage(tool: tool.name, state: "未执行", detail: problem.message)
            return conclude(tool: tool, sequence: sequence, outcome: .invalidArguments, rendered: rendered, started: nil)
        }

        let context = ToolContext(
            principal: principal, runID: runID,
            resultCharacterBudget: budgets.maxToolResultCharacters,
            supportsImages: capabilities.supportsImageToolResults
        )
        let handler = tool.handler
        let started = ContinuousClock.now
        trace("tool.start", tool.name)
        // 写入类工具：超时时调用被取消，但写入可能已经过了提交点。等它一小会儿，按真实结果记录与回复，
        // 宿主的审计因此与存储层一致；等不到时才记为超时。
        let outcome = await runBounded(
            timeout: budgets.toolCallTimeout, settleAfterTimeout: tool.access == .write ? Self.writeSettleLimit : nil
        ) {
            try await handler(arguments, context)
        }

        switch outcome {
        case .value(let output):
            let rendered = ToolResultRenderer.render(
                tool: tool.name, output: output,
                characterBudget: budgets.maxToolResultCharacters,
                allowImages: capabilities.supportsImageToolResults
            )
            return conclude(
                tool: tool, sequence: sequence, outcome: output.isError ? .toolError : .ok,
                rendered: rendered, started: started, output: output
            )
        case .threw:
            // 抛出的错误可能带有数据内容（例如存储层的错误描述），不交给模型，也不进日志。
            let rendered = ToolResultRenderer.hostMessage(
                tool: tool.name, state: "失败", detail: "工具内部出错，这次调用没有结果。可以换一种方式再试。"
            )
            return conclude(tool: tool, sequence: sequence, outcome: .toolFailure, rendered: rendered, started: started)
        case .timedOut:
            let rendered = ToolResultRenderer.hostMessage(
                tool: tool.name, state: "超时",
                detail: "工具没有在时限内返回，这次调用的结果未知。" + (tool.access == .write ? "写入可能已经生效，重试前先查询确认。" : "可以缩小范围后再试。")
            )
            return conclude(tool: tool, sequence: sequence, outcome: .timedOut, rendered: rendered, started: started)
        case .cancelled:
            cancel()
            let rendered = ToolResultRenderer.hostMessage(tool: tool.name, state: "已取消", detail: "这次运行已被取消。")
            return conclude(tool: tool, sequence: sequence, outcome: .cancelled, rendered: rendered, started: started)
        }
    }

    // MARK: 结束

    /// 结束运行并给出结果。只有第一次调用生效，之后返回同一个结果。
    /// 宿主已经判定停止时，以宿主的判定为准，忽略传入的状态。
    ///
    /// 调用之前，执行器必须确保没有仍在执行的工具调用（原生循环是顺序的，天然满足；
    /// 并发提交调用的执行器要先等它们返回或调用 `cancel()`）：结果在这里定格，之后才结束的调用不会进入运行记录。
    public func finish(
        _ status: AgentRunStatus, failure: AgentFailure? = nil, errorType: String? = nil, summary: String = ""
    ) -> AgentResult {
        if let result { return result }
        let final = stopped ?? AgentStop(status, failure: status == .failed ? failure : nil)
        // 结束之后仍被提交的工具调用一律拒绝。
        if stopped == nil { stopped = final }

        var accepted = 0
        for write in writes where write.accepted { accepted += 1 }
        let elapsed = ContinuousClock.now - startInstant
        let record = AgentRunRecord(
            runID: runID.uuidString,
            executor: executorIdentifier,
            model: modelIdentifier,
            principal: principal.identifier,
            promptDigest: promptDigest,
            taskDigest: taskDigest,
            toolsDigest: catalog.digest,
            status: final.status,
            failure: final.failure,
            errorType: final.status == .failed ? errorType : nil,
            steps: steps,
            usage: usage,
            startedAt: startedAt,
            finishedAt: startedAt.addingTimeInterval(elapsed.seconds),
            durationSeconds: elapsed.seconds,
            toolCalls: toolCalls,
            toolStats: toolStats,
            unknownToolCalls: unknownToolCalls,
            refusedToolCalls: refusedToolCalls,
            truncatedToolResults: truncatedToolResults,
            modelRetries: modelRetries,
            modelRetryCategories: modelRetryCategories,
            // 只在运行确实因为模型调用失败而结束时带出（宿主自己的判定，如超限、取消，优先于它）。
            modelFailureCategory: Self.endedByModelFailure(final) ? modelFailure?.category : nil,
            modelFailureTransient: Self.endedByModelFailure(final) ? modelFailure?.transient : nil,
            stalledRounds: stalledRounds,
            writesAccepted: accepted,
            writesRejected: writes.count - accepted,
            writes: writes,
            stepTrace: stepTrace
        )
        var finishedRecord = record
        let (events, dropped) = traceState.withLock { ($0.events, $0.dropped) }
        finishedRecord.executorTrace = events
        if dropped > 0 {
            finishedRecord.executorTrace.append(AgentTraceEvent(ms: Int(elapsed.seconds * 1000), kind: "trace.dropped", detail: "\(dropped)"))
        }
        let finished = AgentResult(summary: summary, record: finishedRecord)
        result = finished
        logger.notice(
            "run finished status=\(final.status.rawValue, privacy: .public) failure=\(final.failure?.rawValue ?? "-", privacy: .public) steps=\(self.steps) toolCalls=\(self.toolCalls) invalid=\(record.invalidToolCalls) tokens=\(self.usage.totalTokens) ms=\(Int(elapsed.seconds * 1000))"
        )
        onEvent?(.finished(finished))
        return finished
    }

    /// 按宿主或执行器给出的停止原因结束。
    public func finish(_ stop: AgentStop, errorType: String? = nil, summary: String = "") -> AgentResult {
        finish(stop.status, failure: stop.failure, errorType: errorType, summary: summary)
    }

    // MARK: 内部

    /// 运行是否已经必须停止。判定一旦作出就保持不变。
    private func gate() -> AgentStop? {
        if let stopped { return stopped }
        if Task.isCancelled || cancellation.withLock({ $0.cancelled }) { return stop(AgentStop(.cancelled)) }
        if ContinuousClock.now >= deadline { return stop(AgentStop(.timeout)) }
        if usage.totalTokens >= budgets.maxTokens { return stop(AgentStop(.budget)) }
        return nil
    }

    private func stop(_ stop: AgentStop) -> AgentStop {
        if let stopped { return stopped }
        stopped = stop
        return stop
    }

    /// 一次调用的收尾：统计、审计、事件、日志，以及"连续无效调用"与墙钟的判定。
    private func conclude(
        tool: AgentTool?, sequence: Int, outcome: ToolCallOutcome, rendered: RenderedToolResult,
        started: ContinuousClock.Instant?, output: ToolOutput? = nil
    ) -> ToolInvocation {
        switch outcome {
        case .unknownTool, .invalidArguments:
            if let tool { toolStats[tool.name, default: ToolCallStats()].invalid += 1 }
            consecutiveInvalid += 1
            if consecutiveInvalid >= budgets.maxConsecutiveInvalidToolCalls {
                _ = stop(AgentStop(.failed, failure: .invalidToolCalls))
            }
        case .toolError, .toolFailure, .timedOut:
            if let tool { toolStats[tool.name, default: ToolCallStats()].failures += 1 }
            consecutiveInvalid = 0
        case .ok:
            consecutiveInvalid = 0
        case .refused, .cancelled:
            break
        }
        if rendered.truncated { truncatedToolResults += 1 }

        // 工具超时如果是因为整次运行的时间用完了，运行到此为止。
        if outcome == .timedOut || outcome == .cancelled { _ = gate() }

        if let tool, tool.access == .write {
            let accepted = outcome == .ok
            writes.append(AgentWriteAudit(
                sequence: sequence, tool: tool.name, accepted: accepted,
                rejectReason: accepted ? nil : Self.rejectReason(outcome, code: output?.rejectCode),
                target: output?.writeTarget
            ))
        }

        let name = tool?.name ?? AgentEvent.unknownToolName
        let milliseconds = started.map { Int((ContinuousClock.now - $0).seconds * 1000) } ?? 0
        trace("tool.end", "\(name) \(outcome.rawValue) \(milliseconds)ms chars=\(rendered.text.count)")
        logger.info(
            "tool call tool=\(name, privacy: .public) outcome=\(outcome.rawValue, privacy: .public) ms=\(milliseconds) truncated=\(rendered.truncated)"
        )
        onEvent?(.toolResult(name: name, outcome: outcome))
        if stepTrace.isEmpty { stepTrace.append(AgentStepTrace(step: 0)) }
        stepTrace[stepTrace.count - 1].toolCalls.append(AgentStepTrace.ToolCall(
            tool: name, outcome: outcome, resultCharacters: rendered.text.count,
            rejectReason: (tool?.access == .write && outcome != .ok) ? Self.rejectReason(outcome, code: output?.rejectCode) : nil
        ))
        return ToolInvocation(
            tool: tool?.name, outcome: outcome, text: rendered.text, images: rendered.images, stop: stopped
        )
    }

    private func acquireToolSlot() async {
        if !toolRunning {
            toolRunning = true
            return
        }
        await withCheckedContinuation { toolWaiters.append($0) }
    }

    private func releaseToolSlot() {
        if toolWaiters.isEmpty {
            toolRunning = false
        } else {
            // 直接把执行权交给下一个等待者，`toolRunning` 保持为真。
            toolWaiters.removeFirst().resume()
        }
    }

    /// 参数文本的大小上限。工具参数是查询条件与要写入的短文本，远小于它；超过的多半是模型失控。
    static let maxArgumentsBytes = 64 * 1024

    struct ArgumentProblem: Error {
        let message: String
    }

    static func parseArguments(_ json: String, for tool: AgentTool) -> Result<ToolArguments, ArgumentProblem> {
        guard json.utf8.count <= maxArgumentsBytes else {
            return .failure(ArgumentProblem(message: "参数过大（上限 \(maxArgumentsBytes / 1024) KB）。请缩短后重试。"))
        }
        // 没有参数的工具，模型常常给空字符串而不是 `{}`。
        let text = json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : json
        guard let value = try? JSONValue(parsing: text) else {
            return .failure(ArgumentProblem(message: "参数不是合法的 JSON。请给出一个 JSON 对象。"))
        }
        guard case .object(let raw) = value else {
            return .failure(ArgumentProblem(message: "参数必须是一个 JSON 对象，收到的是 \(JSONType.name(of: value))。"))
        }
        let members = tool.schema.coerced(raw)
        let problems = tool.schema.validate(members)
        guard problems.isEmpty else {
            let listed = problems.map { "- \($0)" }.joined(separator: "\n")
            return .failure(ArgumentProblem(message: "参数不符合这个工具的定义，没有执行：\n\(listed)"))
        }
        return .success(ToolArguments(members))
    }

    private static func endedByModelFailure(_ stop: AgentStop) -> Bool {
        stop.status == .failed && (stop.failure == .modelError || stop.failure == .modelTimeout)
    }

    private static func reason(_ status: AgentRunStatus) -> String {
        switch status {
        case .maxSteps: "达到步数上限"
        case .budget: "token 预算用尽"
        case .timeout: "时间用尽"
        case .cancelled: "已取消"
        case .failed: "运行失败"
        case .completed: "已结束"
        }
    }

    private static func rejectReason(_ outcome: ToolCallOutcome, code: String?) -> String {
        switch outcome {
        case .invalidArguments: return "invalid_arguments"
        case .refused: return "refused"
        case .timedOut: return "timeout"
        case .toolFailure: return "tool_failure"
        case .cancelled: return "cancelled"
        case .unknownTool: return "unknown_tool"
        case .ok, .toolError:
            // 工具给的代码进入审计记录，只接受短代码，防止内容被当成"原因"写进去。
            guard let code, (1...48).contains(code.utf8.count),
                  code.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F })
            else { return "rejected" }
            return code
        }
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
