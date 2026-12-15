import AmaiCloud
import AmaiCore
import Foundation
import Testing
@testable import AmaiAgent

/// 一次模型调用的脚本：先发出这些事件，然后（如果给了）以这个错误结束。
private struct Attempt: Sendable {
    var events: [ChatEvent] = []
    var error: (any Error)?

    static func fails(_ error: any Error, after events: [ChatEvent] = []) -> Attempt {
        Attempt(events: events, error: error)
    }

    static func succeeds(_ events: [ChatEvent]) -> Attempt {
        Attempt(events: events)
    }
}

/// 流式路径上会中途出错的假模型：与云端客户端一样，先产出若干事件，再让流以错误结束。
private final class FlakyModel: ChatModel {
    let identifier = "test:flaky-model"
    let sendsDataOffDevice = true
    let supportsImages = true
    let supportsTools = true
    let requests = Box<[ChatRequest]>([])
    private let attempts: [Attempt]

    /// 脚本用完之后以"完成"结束。
    init(_ attempts: [Attempt]) {
        self.attempts = attempts
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let index = requests.value.count
        requests.append(request)
        let attempt = index < attempts.count ? attempts[index] : .succeeds(ScriptedChatModel.say("完成"))
        return AsyncThrowingStream { continuation in
            for event in attempt.events { continuation.yield(event) }
            if let error = attempt.error {
                continuation.finish(throwing: error)
            } else {
                continuation.finish()
            }
        }
    }
}

/// **默认**的重试判定（不注入 `isRetryable`）。只替换等待与抖动的随机数：等待被记下来而不是真的等，抖动固定。
/// 应用里构造执行器用的就是默认配置（`MemoryGenerationEngine.make`），所以这里测的是实际生效的行为。
private func defaultExecutor(
    _ model: any ChatModel, waits: Box<[Duration]>, retries: Int? = nil, random: Double = 0
) -> NativeLoopExecutor {
    var configuration = NativeLoopExecutor.Configuration(sleep: { waits.append($0) }, random: { random })
    if let retries { configuration.maxModelRetries = retries }
    return NativeLoopExecutor(model: GatedChatModel(model), configuration: configuration)
}

private func retryEvents(_ result: AgentResult) -> [String] {
    result.record.executorTrace.filter { $0.kind == "model.retry" }.compactMap(\.detail)
}

/// 缺陷 Q2（`docs/host-client-architecture.md` §12.2）：流式的云端模型调用遇到瞬时失败时重试，重试不重复执行工具。
@Suite("NativeLoopExecutor retries (default policy)")
struct NativeLoopExecutorRetryTests {
    // MARK: 哪些失败会重试

    @Test func theDefaultConfigurationIsConservative() {
        let configuration = NativeLoopExecutor.Configuration()
        #expect(configuration.maxModelRetries == 2)
        #expect(configuration.retryBackoff == .seconds(1))
        #expect(configuration.maxRetryAfter == .seconds(60))
        #expect(configuration.isRetryable(CloudError.network("-1005")))
        #expect(configuration.isRetryable(URLError(.networkConnectionLost)))
        #expect(!configuration.isRetryable(CloudError.unauthorized("")))
        #expect(!configuration.isRetryable(CancellationError()))
    }

    @Test func aNetworkErrorOnTheStreamingPathIsRetriedWithTheSameRequest() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([.fails(CloudError.network("-1005"))])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))

        #expect(result.status == .completed)
        #expect(result.summary == "完成")
        #expect(result.record.modelRetries == 1)
        #expect(result.record.modelRetryCategories == ["network": 1])
        #expect(result.record.modelFailureCategory == nil && result.record.modelFailureTransient == nil)
        #expect(result.steps == 1)
        #expect(waits.value == [.seconds(1)])
        let requests = model.requests.value
        #expect(requests.count == 2)
        #expect(requests[0] == requests[1])
    }

    @Test func aRateLimitWithoutRetryAfterBacksOffExponentially() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([.fails(CloudError.rateLimited()), .fails(CloudError.rateLimited())])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))

        #expect(result.status == .completed)
        #expect(result.record.modelRetries == 2)
        #expect(result.record.modelRetryCategories == ["rate_limited": 2])
        #expect(waits.value == [.seconds(1), .seconds(2)])
        #expect(model.requests.value.count == 3)
    }

    @Test func aRateLimitWithRetryAfterWaitsAsLongAsTheServerAsks() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([.fails(CloudError.rateLimited(retryAfter: 7)), .fails(CloudError.rateLimited(retryAfter: 0.2))])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))

        #expect(result.status == .completed)
        // 第一次：服务端要求 7 秒，比退避（1 秒）长，按 7 秒。第二次：服务端只要求 0.2 秒，不短于自己的退避（2 秒）。
        #expect(waits.value == [.seconds(7), .seconds(2)])
        #expect(retryEvents(result) == ["attempt=1 category=rate_limited wait_ms=7000", "attempt=2 category=rate_limited wait_ms=2000"])
    }

    @Test func backoffCarriesJitterOnTopOfTheExponentialDelay() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([.fails(CloudError.server(503)), .fails(CloudError.server(503))])
        // 随机数取最大值：每次多等半个退避。
        let result = await defaultExecutor(model, waits: waits, random: 1).run(request(box.catalog(box.echo)))
        #expect(result.status == .completed)
        #expect(waits.value == [.milliseconds(1500), .seconds(3)])
    }

    @Test(arguments: [408, 500, 502, 503, 504, 529])
    func serverErrorsAreRetried(status: Int) async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([.fails(CloudError.server(status))])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))
        #expect(result.status == .completed)
        #expect(result.record.modelRetryCategories == ["server_\(status)": 1])
        #expect(model.requests.value.count == 2)
    }

    @Test func aTransientURLErrorIsRetriedAndOtherURLErrorsAreNot() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let dropped = FlakyModel([.fails(URLError(.networkConnectionLost))])
        #expect(await defaultExecutor(dropped, waits: waits).run(request(box.catalog(box.echo))).status == .completed)
        #expect(dropped.requests.value.count == 2)

        let malformed = FlakyModel([.fails(URLError(.badURL))])
        let result = await defaultExecutor(malformed, waits: waits).run(request(box.catalog(box.echo)))
        #expect(result.status == .failed)
        #expect(malformed.requests.value.count == 1)
        #expect(result.record.modelFailureTransient == false)
    }

    @Test func aStreamInterruptedBeforeAnyContentIsRetried() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([.fails(CloudError.network("响应流中断"))])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))
        #expect(result.status == .completed)
        #expect(result.record.modelRetries == 1)
        #expect(waits.value == [.seconds(1)])
    }

    // MARK: 重试不重复执行工具

    /// 模型流式输出了一段文字和一个完整的写入类工具调用之后，流断了。这一轮被整轮重放。
    /// 断言：半截那一轮的工具调用没有执行；工具只执行一次、写入只发生一次；半截输出没有进入消息历史。
    @Test func aStreamInterruptedAfterAPartialToolUseIsReplayedWithoutRunningTheToolTwice() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([
            .fails(CloudError.network("响应流中断"), after: [
                .text("我先记一条。"),
                .toolCall(ChatToolCall(id: "toolu_cut", name: "save_note", argumentsJSON: #"{"content":"半截的那一轮，不应写入"}"#)),
            ]),
            .succeeds([
                .text("我先记一条。"),
                .toolCall(ChatToolCall(id: "toolu_ok", name: "save_note", argumentsJSON: #"{"content":"完整的一轮"}"#)),
                .finished(ChatUsage(inputTokens: 10, outputTokens: 5)),
            ]),
        ])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.saveNote, box.deleteEverything)))

        #expect(result.status == .completed)
        #expect(result.record.modelRetries == 1)
        // 工具只执行了一次，执行的是完整那一轮的调用。
        let executed = box.calls("save_note")
        #expect(executed.count == 1)
        #expect(executed.first?.arguments.string("content") == "完整的一轮")
        // 宿主的记录与审计同样只有一次调用、一次写入。
        #expect(result.record.toolCalls == 1)
        #expect(result.record.toolStats["save_note"]?.calls == 1)
        #expect(result.record.writes.count == 1)
        #expect(result.record.writesAccepted == 1)
        #expect(result.record.writesRejected == 0)

        let requests = model.requests.value
        #expect(requests.count == 3)
        // 重放的请求与第一次完全相同：半截的文字与工具调用没有进入历史。
        #expect(requests[0] == requests[1])
        #expect(requests[1].messages == [.user("整理今天的活动。")])
        // 下一轮的历史里只有完整那一轮的 assistant 消息与它的一条工具结果。
        let next = requests[2].messages
        #expect(next.count == 3)
        #expect(next[safe: 1]?.toolCalls.map(\.id) == ["toolu_ok"])
        #expect(next.filter { $0.role == .tool }.map(\.toolCallId) == ["toolu_ok"])
        #expect(!next.contains { $0.text.contains("半截的那一轮") || $0.toolCalls.contains { $0.id == "toolu_cut" } })
    }

    /// 同一轮反复中断：每次都带着工具调用，重试用尽后失败。一次工具都不应执行，一次写入都不应发生。
    @Test func aToolCallFromAStreamThatNeverCompletesIsNeverExecuted() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let cut = Attempt.fails(CloudError.network("响应流中断"), after: [
            .toolCall(ChatToolCall(id: "toolu_cut", name: "delete_everything", argumentsJSON: "{}")),
        ])
        let model = FlakyModel([cut, cut, cut])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.saveNote, box.deleteEverything)))

        #expect(result.status == .failed)
        #expect(model.requests.value.count == 3)
        #expect(box.received.value.isEmpty)
        #expect(result.record.toolCalls == 0)
        #expect(result.record.writes.isEmpty)
    }

    /// 前一轮的工具已经执行过；下一轮的模型调用中断并重试。已经执行的工具不会因为重试再执行一遍。
    @Test func retryingALaterRoundDoesNotRepeatTheToolsOfEarlierRounds() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([
            .succeeds(ScriptedChatModel.call("save_note", #"{"content":"第一条"}"#)),
            .fails(CloudError.server(503), after: [.text("接着")]),
            .fails(CloudError.rateLimited()),
            .succeeds(ScriptedChatModel.say("都记好了。")),
        ])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.saveNote)))

        #expect(result.status == .completed)
        #expect(result.summary == "都记好了。")
        #expect(result.steps == 2)
        #expect(result.record.modelRetries == 2)
        #expect(box.calls("save_note").count == 1)
        #expect(result.record.writesAccepted == 1)
        let requests = model.requests.value
        #expect(requests.count == 4)
        #expect(requests[1] == requests[2] && requests[2] == requests[3])
        #expect(requests[3].messages.filter { $0.role == .tool }.count == 1)
    }

    // MARK: 不重试的失败

    @Test func authAndRequestErrorsAreNotRetried() async {
        let errors: [(CloudError, String)] = [
            (.unauthorized("invalid x-api-key"), "unauthorized"),
            (.badRequest("HTTP 400"), "bad_request"),
            (.refusal(nil), "refusal"),
            (.truncated, "truncated"),
            (.planUsageLimit(""), "plan_usage_limit"),
            (.signInRequired(""), "sign_in_required"),
        ]
        for (error, category) in errors {
            let box = ToolBox()
            let waits = Box<[Duration]>([])
            let model = FlakyModel([.fails(error)])
            let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))

            #expect(result.status == .failed, "\(category)")
            #expect(result.record.failure == .modelError)
            #expect(result.record.errorType == "CloudError")
            #expect(model.requests.value.count == 1, "\(category)")
            #expect(result.record.modelRetries == 0)
            #expect(waits.value.isEmpty)
            #expect(result.record.modelFailureCategory == category)
            #expect(result.record.modelFailureTransient == false)
        }
    }

    @Test func retriesAreBoundedAndTheRecordSaysTheyWereExhausted() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel(Array(repeating: .fails(CloudError.server(503)), count: 10))
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))

        #expect(result.status == .failed)
        #expect(result.record.failure == .modelError)
        #expect(model.requests.value.count == 3)
        #expect(result.record.modelRetries == 2)
        #expect(waits.value == [.seconds(1), .seconds(2)])
        #expect(result.record.modelFailureCategory == "server_503")
        #expect(result.record.modelFailureTransient == true)
        let kinds = result.record.executorTrace.map(\.kind)
        #expect(kinds.filter { $0 == "model.retry" }.count == 2)
        #expect(result.record.executorTrace.last { $0.kind == "model.failed" }?.detail == "category=server_503 transient=true")
    }

    @Test func aConfiguredRetryLimitOfZeroDisablesRetries() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([.fails(CloudError.network("x"))])
        let result = await defaultExecutor(model, waits: waits, retries: 0).run(request(box.catalog(box.echo)))
        #expect(result.status == .failed)
        #expect(model.requests.value.count == 1)
        #expect(result.record.modelFailureTransient == true)
    }

    /// 服务端要求等的时间超过上限：提前重发违背它的要求，这次运行里不重试；记为瞬时失败。
    @Test func aRetryAfterBeyondTheCapIsNotRetriedInThisRun() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([.fails(CloudError.rateLimited(retryAfter: 600))])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))

        #expect(result.status == .failed)
        #expect(model.requests.value.count == 1)
        #expect(waits.value.isEmpty)
        #expect(result.record.modelRetries == 0)
        #expect(result.record.modelFailureCategory == "rate_limited")
        #expect(result.record.modelFailureTransient == true)

        // 正好等于上限：照常等。
        let atCap = FlakyModel([.fails(CloudError.rateLimited(retryAfter: 60))])
        #expect(await defaultExecutor(atCap, waits: waits).run(request(box.catalog(box.echo))).status == .completed)
        #expect(waits.value == [.seconds(60)])
    }

    // MARK: 用量与诊断

    /// 失败的那次调用已经报告过用量（流在 `message_start` 之后中断）：计入这次运行的用量与这一步的记录。
    @Test func usageReportedByAFailedAttemptIsCounted() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let consumed = ChatUsage(inputTokens: 300, outputTokens: 2, cachedInputTokens: 250)
        let model = FlakyModel([
            .fails(CloudError.interrupted(.network("响应流中断"), usage: consumed), after: [.text("半截")]),
            .succeeds(ScriptedChatModel.say("完成", usage: ChatUsage(inputTokens: 310, outputTokens: 20, cachedInputTokens: 300))),
        ])
        let usageEvents = Box<[AgentUsage]>([])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo))) { event in
            if case .usage(let usage) = event { usageEvents.append(usage) }
        }

        #expect(result.status == .completed)
        #expect(result.usage == AgentUsage(inputTokens: 610, outputTokens: 22, cachedInputTokens: 550))
        #expect(result.record.stepTrace.count == 1)
        #expect(result.record.stepTrace.first?.inputTokens == 610)
        #expect(usageEvents.value.count == 2)
        #expect(result.record.modelRetries == 1)
        #expect(result.record.modelRetryCategories == ["network": 1])
    }

    /// 失败的调用消耗的 token 同样受预算约束：用完了就停，不再重试。
    @Test func usageOfFailedAttemptsCountsAgainstTheTokenBudget() async {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let model = FlakyModel([
            .fails(CloudError.interrupted(.server(529), usage: ChatUsage(inputTokens: 900, outputTokens: 200))),
        ])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo), budgets: budgets(tokens: 1000)))
        #expect(result.status == .budget)
        #expect(model.requests.value.count == 1)
        #expect(result.usage.totalTokens == 1100)
    }

    /// 运行记录里只有重试的数量与失败的类别：错误里的文字（可能是服务端回显的内容）不进入记录。
    @Test func theRecordCarriesCountsAndCategoriesButNoErrorText() async throws {
        let box = ToolBox()
        let waits = Box<[Duration]>([])
        let canary = "CANARY-错误里的私人内容"
        let model = FlakyModel([.fails(CloudError.network(canary)), .fails(CloudError.network(canary)), .fails(CloudError.badRequest(canary))])
        let result = await defaultExecutor(model, waits: waits).run(request(box.catalog(box.echo)))

        #expect(result.status == .failed)
        #expect(result.record.modelRetries == 2)
        #expect(result.record.modelFailureCategory == "bad_request")
        #expect(result.record.modelFailureTransient == false)
        let encoded = String(decoding: try JSONEncoder().encode(result.record), as: UTF8.self)
        #expect(!encoded.contains("CANARY"))
        #expect(!String(describing: result.record).contains("CANARY"))
    }

    // MARK: 等待与取消、时限

    @Test func cancellingDuringTheRetryWaitStopsTheRunPromptly() async {
        let box = ToolBox()
        let waiting = Signal()
        let model = FlakyModel([.fails(CloudError.rateLimited(retryAfter: 300))])
        // 真的等（300 秒），等待必须被取消打断。
        var configuration = NativeLoopExecutor.Configuration(sleep: { duration in
            waiting.fire()
            try await Task.sleep(for: duration)
        })
        configuration.maxRetryAfter = .seconds(600)
        let executor = NativeLoopExecutor(model: model, configuration: configuration)
        let started = ContinuousClock.now
        let run = Task { await executor.run(request(box.catalog(box.echo), budgets: budgets(wallClock: .seconds(600)))) }
        await waiting.wait()
        run.cancel()
        let result = await run.value

        #expect(result.status == .cancelled)
        #expect(model.requests.value.count == 1)
        // 远早于等待结束（300 秒）就返回；上限放宽到 60 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(ContinuousClock.now - started < .seconds(60))
    }

    /// 默认的等待（不注入）同样被取消打断。
    @Test func cancellingDuringTheDefaultRetryWaitStopsTheRunPromptly() async {
        let box = ToolBox()
        let model = FlakyModel([.fails(CloudError.rateLimited(retryAfter: 300))])
        var configuration = NativeLoopExecutor.Configuration()
        configuration.maxRetryAfter = .seconds(600)
        let executor = NativeLoopExecutor(model: model, configuration: configuration)
        let started = ContinuousClock.now
        let retrying = Signal()
        let run = Task {
            await executor.run(request(box.catalog(box.echo), budgets: budgets(wallClock: .seconds(600)))) { event in
                // 重试之前宿主先记下失败那次调用的结局；这里用第一次请求已经发出作为"进入等待"的近似信号。
                if case .started = event { retrying.fire() }
            }
        }
        await retrying.wait()
        while model.requests.value.isEmpty { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))
        run.cancel()
        let result = await run.value

        #expect(result.status == .cancelled)
        #expect(result.record.modelRetries == 1)
        #expect(model.requests.value.count == 1)
        // 远早于等待结束（300 秒）就返回；上限放宽到 60 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(ContinuousClock.now - started < .seconds(60))
    }

    /// `Retry-After` 在上限之内、但比这次运行剩下的时间长：等到时间用完就以超时结束，不会越过墙钟上限。
    @Test func theRetryWaitNeverOutlivesTheWallClockLimit() async {
        let box = ToolBox()
        let model = FlakyModel([.fails(CloudError.rateLimited(retryAfter: 300))])
        var configuration = NativeLoopExecutor.Configuration()
        configuration.maxRetryAfter = .seconds(600)
        let executor = NativeLoopExecutor(model: model, configuration: configuration)
        let started = ContinuousClock.now
        let result = await executor.run(request(box.catalog(box.echo), budgets: budgets(wallClock: .milliseconds(300))))

        #expect(result.status == .timeout)
        #expect(model.requests.value.count == 1)
        // 远早于 Retry-After（300 秒）就返回；上限放宽到 60 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(ContinuousClock.now - started < .seconds(60))
    }
}
