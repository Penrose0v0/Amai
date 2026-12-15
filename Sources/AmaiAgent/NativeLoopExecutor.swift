import AmaiCore
import Foundation

/// 建在 `ChatModel` 上的工具调用循环。唯一能直接使用进程内本地模型的执行器，也是其他执行器的参照。
///
/// 一轮 = 一次模型调用 + 它发出的工具调用（按模型给出的顺序逐个执行）。
/// 结束的判定与各家 Runtime 相同：**没有工具调用、并且有正文的一轮就是最终答复**。
///
/// 消息列表只追加、不改写（云端的前缀缓存与本地的 KV cache 依赖这一点，见 `ChatModel.swift`）：
/// 重试时重发同一份请求；提醒模型时在末尾追加消息；不做压缩，上下文的增长靠工具结果的长度预算与各项上限约束。
///
/// 没有工具调用的一轮如果正文为空，或者输出撞上了长度上限，就不算结束：
/// 提醒模型一次并继续，连续 `maxConsecutiveStalledRounds` 轮如此则以 `failed(noProgress)` 结束。
/// 模型"只说要做什么、却不调用工具"的一轮与真正的最终答复在这一层无法区分，会被当作结束；
/// 这种情况要靠运行记录（工具调用数、写入数）与评测发现。
public struct NativeLoopExecutor: AgentExecutor {
    public struct Configuration: Sendable {
        /// 单次模型调用的输出上限。实际取它与剩余 token 预算中较小的一个。
        public var maxOutputTokensPerCall: Int
        public var temperature: Float
        /// 一次模型调用失败后最多重试几次（只针对可重试的错误与单次调用超时）。
        public var maxModelRetries: Int
        /// 第一次重试前的等待，之后每次翻倍（另加抖动）。服务端给了 `Retry-After` 时取两者中较长的。
        public var retryBackoff: Duration
        /// 抖动的幅度：每次等待在退避之上再加 `0 ..< retryJitter` 倍的退避，避免多个客户端同时重试。
        public var retryJitter: Double
        /// 愿意遵守的 `Retry-After` 上限。服务端要求等得比它久时不在这次运行里重试——
        /// 提前重发违背服务端的要求，而且多半还是失败——直接以失败结束，由调度方的退避处理。
        public var maxRetryAfter: Duration
        /// 判断模型调用抛出的错误是否值得重试。
        /// 错误类型定义在各 Provider 的模块里（`CloudError` 等），本模块看不到；
        /// 默认认 `AmaiCore.TransientFailure`：错误自己说明是不是瞬时失败（`CloudError` 遵循它），外加 `URLError` 的连接类失败。
        public var isRetryable: @Sendable (any Error) -> Bool
        /// 重试前的等待。可注入：测试不真的等。必须响应取消（抛出 `CancellationError`）。
        public var sleep: @Sendable (Duration) async throws -> Void
        /// 抖动用的随机数（`0 ..< 1`）。可注入：测试里固定。
        public var random: @Sendable () -> Double

        public init(
            maxOutputTokensPerCall: Int = 4096,
            temperature: Float = 0.3,
            maxModelRetries: Int = 2,
            retryBackoff: Duration = .seconds(1),
            retryJitter: Double = 0.5,
            maxRetryAfter: Duration = .seconds(60),
            isRetryable: @escaping @Sendable (any Error) -> Bool = NativeLoopExecutor.isTransientFailure,
            sleep: @escaping @Sendable (Duration) async throws -> Void = NativeLoopExecutor.sleep(for:),
            random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
        ) {
            self.maxOutputTokensPerCall = maxOutputTokensPerCall
            self.temperature = temperature
            self.maxModelRetries = maxModelRetries
            self.retryBackoff = retryBackoff
            self.retryJitter = retryJitter
            self.maxRetryAfter = maxRetryAfter
            self.isRetryable = isRetryable
            self.sleep = sleep
            self.random = random
        }
    }

    public let identifier = "native-loop"
    public let principalName: String
    private let model: any ChatModel
    private let configuration: Configuration

    /// - Parameter principalName: 访问主体的名称，默认用模型标识。主体的类别不能指定：由模型是否外发决定。
    public init(model: any ChatModel, principalName: String? = nil, configuration: Configuration = Configuration()) {
        self.model = model
        self.principalName = principalName ?? model.identifier
        self.configuration = configuration
    }

    public var modelIdentifier: String { model.identifier }

    public var capabilities: AgentCapabilities {
        AgentCapabilities(
            supportsImageToolResults: model.supportsImages,
            runsOnDevice: !model.sendsDataOffDevice,
            sendsDataOffDevice: model.sendsDataOffDevice
        )
    }

    /// 默认的等待：响应取消。
    ///
    /// 写成具名函数而不是默认参数里的闭包字面量：后者在当前工具链（Swift 6.4）下，等待被宿主的时限打断时
    /// 进程会在 `swift_task_dealloc` 里崩溃（"freed pointer was not the last allocation"，2026-12-15 实测，
    /// 由 `theRetryWaitNeverOutlivesTheWallClockLimit` 覆盖）。
    public static func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }

    /// 默认的重试判定：错误遵循 `TransientFailure` 并且说自己是瞬时的，或者是连接类的 `URLError`。不认识的错误不重试。
    public static func isTransientFailure(_ error: any Error) -> Bool {
        FailureClassification(error).isTransient
    }

    /// 连续多少轮"既不调用工具、也没有正常结束"之后以 `failed(noProgress)` 结束。第一次出现时提醒模型一次。
    static let maxConsecutiveStalledRounds = 2

    /// 模型既没有调用工具、也没有正常结束时追加的提醒（user 消息）。
    static let stalledNudge = """
        [宿主提示] 上一轮回复没有调用任何工具，也没有正常结束（内容为空，或者因为长度上限被截断）。\
        请继续调用工具完成任务；如果任务已经完成，用几句话说明结果。
        """

    /// 空响应在历史里的占位（assistant 消息）。提醒是一条 user 消息，而上一条往往也是 user 或 tool 消息：
    /// 不少对话模板要求角色交替，有的 Provider 又不接受空的 assistant 消息，所以用一段固定的文字占位。
    static let emptyResponsePlaceholder = "（上一轮没有输出）"

    public func run(_ request: AgentRunRequest, onEvent: AgentEventHandler?) async -> AgentResult {
        let host = AgentRunHost(request: request, executor: self, onEvent: onEvent)
        return await withTaskCancellationHandler {
            await loop(request, host: host)
        } onCancel: {
            host.cancel()
        }
    }

    private func loop(_ request: AgentRunRequest, host: AgentRunHost) async -> AgentResult {
        guard request.tools.isEmpty || model.supportsTools else {
            return await host.finish(.failed, failure: .toolsUnsupported)
        }

        let tools = request.tools.chatToolSpecs
        var messages: [ChatMessage] = [.user(request.task)]
        var round = 0
        var stalledRounds = 0
        // 没能正常结束时，把模型最后说过的话作为摘要带出去。
        var lastText = ""

        while true {
            if let stop = await host.beginStep() { return await host.finish(stop, summary: lastText) }
            round += 1

            let maxTokens = max(1, min(configuration.maxOutputTokensPerCall, await host.remainingTokens))
            let chatRequest = ChatRequest(
                system: host.systemPrompt, tools: tools, messages: messages,
                maxTokens: maxTokens, temperature: configuration.temperature
            )
            let turn: ModelTurn
            switch await callModel(chatRequest, host: host) {
            case .turn(let completed): turn = completed
            case .stop(let stop): return await host.finish(stop, summary: lastText)
            case .failed(let failure, let errorType):
                return await host.finish(.failed, failure: failure, errorType: errorType, summary: lastText)
            }
            await host.recordUsage(turn.usage)

            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let calls = Self.uniquelyIdentified(turn.toolCalls, round: round)

            if calls.isEmpty {
                // `ChatEvent.finished` 不带结束原因，只能从用量推断"被长度上限截断"。
                let truncated = turn.usage.outputTokens >= maxTokens
                // 模型把占位文字原样抄回来，等同于没有输出。
                let empty = text.isEmpty || text == Self.emptyResponsePlaceholder
                if !empty, !truncated {
                    return await host.finish(.completed, summary: text)
                }
                if !empty { lastText = text }
                stalledRounds += 1
                await host.noteStalledRound()
                guard stalledRounds < Self.maxConsecutiveStalledRounds else {
                    return await host.finish(.failed, failure: .noProgress, summary: lastText)
                }
                // 被截断的那段文字原样保留，模型能看到自己写到了哪里；空响应用占位文字。
                messages.append(
                    empty
                        ? .assistant(Self.emptyResponsePlaceholder)
                        : ChatMessage(role: .assistant, text: turn.text, providerState: turn.providerState)
                )
                messages.append(.user(Self.stalledNudge))
                continue
            }

            stalledRounds = 0
            if !text.isEmpty { lastText = text }
            messages.append(ChatMessage(
                role: .assistant, text: turn.text, toolCalls: calls, providerState: turn.providerState
            ))
            // 顺序执行。一旦宿主要求停止，剩下的调用不再提交。
            for call in calls {
                let invocation = await host.invoke(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON)
                if let stop = invocation.stop { return await host.finish(stop, summary: lastText) }
                messages.append(.tool(invocation.text, call: call, images: invocation.images.map { ChatImage(jpeg: $0) }))
            }
        }
    }

    // MARK: 模型调用

    /// 一次模型调用累积出的完整一轮。
    private struct ModelTurn: Sendable {
        var text = ""
        var toolCalls: [ChatToolCall] = []
        var providerState: String?
        var usage = ChatUsage()
    }

    private enum ModelCallResult {
        case turn(ModelTurn)
        case stop(AgentStop)
        case failed(AgentFailure, errorType: String?)
    }

    /// 流在 `finished` 之前就关闭了：按瞬时错误处理。
    private struct IncompleteStream: TransientFailure {
        var isTransient: Bool { true }
        var failureCategory: String { "incomplete_stream" }
    }

    /// 调用模型并把流式事件累积成一轮；可重试的失败按退避重试。重试重发的是同一份请求，已经收到的半截输出丢弃。
    ///
    /// **重放为什么安全**：流式事件只累积在这次尝试自己的 `ModelTurn` 里，只有收到 `finished` 才把它返回；
    /// 工具调用（`host.invoke`）只在 `loop` 拿到返回的一轮之后发生。所以一次尝试在成功返回之前不执行任何工具、
    /// 不产生任何写入、也不往消息列表里追加任何东西——失败的尝试连同它收到的半截文字与工具调用一起被丢弃。
    /// 改动这里时必须保持这一点：不得在流结束之前把工具调用交给宿主。
    private func callModel(_ request: ChatRequest, host: AgentRunHost) async -> ModelCallResult {
        let model = self.model
        var attempt = 0
        while true {
            let outcome = await host.runBounded(timeout: host.budgets.modelCallTimeout) { () async throws -> ModelTurn in
                var turn = ModelTurn()
                for try await event in model.stream(request) {
                    switch event {
                    case .text(let delta): turn.text += delta
                    case .toolCall(let call): turn.toolCalls.append(call)
                    case .providerState(let state): turn.providerState = state
                    case .finished(let usage):
                        turn.usage = usage
                        return turn
                    }
                }
                throw IncompleteStream()
            }

            let failure: AgentFailure
            let errorType: String?
            let retryable: Bool
            // 只有类别，没有内容：写进运行记录与日志。
            let category: String
            var retryAfter: Duration?
            switch outcome {
            case .value(let turn):
                return .turn(turn)
            case .cancelled:
                host.cancel()
                return .stop(await host.checkpoint() ?? AgentStop(.cancelled))
            case .timedOut:
                // 整次运行的时间用完了，还是只是这一次调用太慢。
                if let stop = await host.checkpoint() { return .stop(stop) }
                (failure, errorType, retryable, category) = (.modelTimeout, nil, true, "timeout")
            case .threw(let error):
                let classified = FailureClassification(error)
                // 失败的这次调用也消耗了 token（服务端在流中断之前报告过的）：计入用量与预算。
                if let usage = classified.consumedUsage { await host.recordUsage(usage) }
                if let stop = await host.checkpoint() { return .stop(stop) }
                // 只记类型名：错误描述可能带有请求或响应的内容。
                (failure, errorType, category) = (.modelError, String(describing: type(of: error)), classified.category)
                retryable = error is IncompleteStream || configuration.isRetryable(error)
                retryAfter = classified.retryAfter.map { .milliseconds(Int64(min($0, 86_400) * 1000)) }
            }

            // 服务端要求等的时间超过上限：这次运行里不再重试（仍属于瞬时失败，调度方的日志里与不可重试的失败分开）。
            let retryAfterTooLong = retryAfter.map { $0 > configuration.maxRetryAfter } ?? false
            guard retryable, !retryAfterTooLong, attempt < configuration.maxModelRetries else {
                await host.noteModelFailure(category: category, transient: retryable)
                return .failed(failure, errorType: errorType)
            }
            attempt += 1
            let wait = retryWait(attempt: attempt, retryAfter: retryAfter)
            await host.noteModelRetry(category: category, wait: wait)
            // 等待受宿主的取消与剩余墙钟时间约束：取消立刻打断，不会等满。
            let sleep = configuration.sleep
            if case .cancelled = await host.runBounded(timeout: wait + Self.retryWaitSlack, { try await sleep(wait) }) {
                host.cancel()
                return .stop(await host.checkpoint() ?? AgentStop(.cancelled))
            }
            if let stop = await host.checkpoint() { return .stop(stop) }
        }
    }

    /// 等待本身由 `sleep` 计时；外层的时限只是兜底（`sleep` 不返回时），所以比等待略长，免得两个计时器抢先后。
    private static let retryWaitSlack: Duration = .seconds(5)

    /// 第 `attempt` 次重试之前等多久：指数退避加抖动；服务端给了 `Retry-After` 时不短于它。
    func retryWait(attempt: Int, retryAfter: Duration?) -> Duration {
        // 位移封顶，重试次数配得很大时也不会溢出（实际等待另受剩余墙钟时间限制）。
        let backoff = configuration.retryBackoff * (1 << min(attempt - 1, 16))
        let jitter = backoff * (configuration.retryJitter * min(max(configuration.random(), 0), 1))
        return max(backoff + jitter, retryAfter ?? .zero)
    }

    /// 结果要靠调用标识对回去。标识为空或在同一轮里重复时（本地模型的解析结果可能如此）换成确定的替代值。
    static func uniquelyIdentified(_ calls: [ChatToolCall], round: Int) -> [ChatToolCall] {
        var seen = Set<String>()
        return calls.enumerated().map { index, call in
            var id = call.id
            if id.isEmpty || seen.contains(id) {
                id = "call_\(round)_\(index)"
                while seen.contains(id) { id += "_" }
            }
            seen.insert(id)
            return id == call.id ? call : ChatToolCall(id: id, name: call.name, argumentsJSON: call.argumentsJSON)
        }
    }
}
