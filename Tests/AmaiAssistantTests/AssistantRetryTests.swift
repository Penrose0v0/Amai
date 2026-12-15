import AmaiCore
import Foundation
import os
import Testing
@testable import AmaiAssistant

/// 一次模型调用的脚本：先发出这些文字，然后（如果给了）以这个错误结束。
private struct Attempt: Sendable {
    var text: [String] = []
    var error: (any Error)?
}

/// 流式路径上会中途出错的假模型。脚本用完之后回答"好"。
private final class FlakyModel: ChatModel {
    let identifier = "fake:flaky"
    let sendsDataOffDevice = true
    let supportsImages = true
    let supportsTools = false
    private let state: OSAllocatedUnfairLock<(attempts: [Attempt], requests: [ChatRequest])>

    init(_ attempts: [Attempt]) {
        state = OSAllocatedUnfairLock(initialState: (attempts, []))
    }

    var requests: [ChatRequest] { state.withLock { $0.requests } }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let attempt = state.withLock { state -> Attempt in
            state.requests.append(request)
            return state.attempts.isEmpty ? Attempt(text: ["好"]) : state.attempts.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            for text in attempt.text { continuation.yield(.text(text)) }
            if let error = attempt.error {
                continuation.finish(throwing: error)
            } else {
                continuation.yield(.finished(ChatUsage()))
                continuation.finish()
            }
        }
    }
}

/// 云端客户端抛出的瞬时失败的替身（本测试目标不依赖 AmaiCloud）。
private struct Overloaded: TransientFailure, Equatable {
    var retryAfter: TimeInterval?
    var isTransient: Bool { true }
    var failureCategory: String { "server_529" }
}

private struct Unauthorized: TransientFailure, Equatable {
    var isTransient: Bool { false }
    var failureCategory: String { "unauthorized" }
}

private final class Sleeps: Sendable {
    private let recorded = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
    var value: [TimeInterval] { recorded.withLock { $0 } }
    func record(_ seconds: TimeInterval) { recorded.withLock { $0.append(seconds) } }
}

private let builder = ContextBuilder(language: "Chinese", timeZone: TimeZone(identifier: "UTC")!)

private func makeSession(_ model: FlakyModel, sleeps: Sleeps) -> AssistantSession {
    var configuration = AssistantSession.Configuration()
    // 不真的等：只记下要等多久。
    configuration.sleep = { sleeps.record($0) }
    return AssistantSession(model: model, memory: nil, live: nil, builder: builder, configuration: configuration)
}

/// 收集一轮的事件；出错时连同已经收到的事件一起返回。
private func run(_ session: AssistantSession, _ text: String) async -> (events: [AssistantEvent], error: (any Error)?) {
    var events: [AssistantEvent] = []
    do {
        for try await event in session.send(text, options: .init(includeLiveContext: false)) { events.append(event) }
        return (events, nil)
    } catch {
        return (events, error)
    }
}

private func texts(_ events: [AssistantEvent]) -> [String] {
    events.compactMap { if case .text(let delta) = $0 { delta } else { nil } }
}

/// 助手的一轮遇到瞬时失败（Q2）：只在第一段文字之前重发一次；已经开始向界面输出之后不重放。
@Suite("Assistant session: transient model failures")
struct AssistantRetryTests {
    @Test("a transient failure before the first text is retried once, and the turn completes")
    func retriesBeforeFirstText() async {
        let model = FlakyModel([Attempt(error: Overloaded()), Attempt(text: ["你", "好"])])
        let sleeps = Sleeps()
        let session = makeSession(model, sleeps: sleeps)
        let result = await run(session, "在吗")

        #expect(result.error == nil)
        #expect(texts(result.events) == ["你", "好"])
        guard case .finished(let text, _) = result.events.last else { Issue.record("no finish event"); return }
        #expect(text == "你好")
        // 重发的是同一份请求；等了默认的 1 秒。
        #expect(model.requests.count == 2)
        #expect(model.requests[0] == model.requests[1])
        #expect(sleeps.value == [1])
        #expect(await session.lastTimings.modelRetries == 1)
        let transcript = await session.transcript
        #expect(transcript.count == 2)
        #expect(transcript.last == .assistant("你好"))
    }

    @Test("only one retry: a second transient failure goes to the user and the turn is rolled back")
    func retriesOnlyOnce() async {
        let model = FlakyModel([Attempt(error: Overloaded()), Attempt(error: Overloaded()), Attempt(text: ["不应到这里"])])
        let sleeps = Sleeps()
        let session = makeSession(model, sleeps: sleeps)
        let result = await run(session, "在吗")

        #expect(result.error as? Overloaded == Overloaded())
        #expect(model.requests.count == 2)
        #expect(sleeps.value == [1])
        #expect(texts(result.events).isEmpty)
        #expect(await session.transcript.isEmpty)
    }

    @Test("a transient failure after the first text is not replayed: the text already shown is not repeated")
    func doesNotReplayAfterFirstText() async {
        let model = FlakyModel([Attempt(text: ["今天"], error: Overloaded()), Attempt(text: ["今天", "天气不错"])])
        let sleeps = Sleeps()
        let session = makeSession(model, sleeps: sleeps)
        let result = await run(session, "天气怎么样")

        #expect(result.error as? Overloaded == Overloaded())
        #expect(model.requests.count == 1)
        #expect(sleeps.value.isEmpty)
        // 界面只收到过一次"今天"。
        #expect(texts(result.events) == ["今天"])
        #expect(await session.transcript.isEmpty)

        // 会话还能继续：下一轮照常（用的是脚本里剩下的那一条）。
        let next = await run(session, "再说一遍")
        #expect(next.error == nil)
        #expect(texts(next.events) == ["今天", "天气不错"])
        #expect(await session.transcript.count == 2)
    }

    @Test("a failure that is not transient is never retried")
    func doesNotRetryPermanentFailures() async {
        struct Unknown: Error {}
        for error in [Unauthorized() as any Error, Unknown(), URLError(.badURL)] {
            let model = FlakyModel([Attempt(error: error)])
            let sleeps = Sleeps()
            let result = await run(makeSession(model, sleeps: sleeps), "在吗")
            #expect(result.error != nil)
            #expect(model.requests.count == 1)
            #expect(sleeps.value.isEmpty)
        }
    }

    @Test("a dropped connection before the first text is retried")
    func retriesConnectionFailures() async {
        let model = FlakyModel([Attempt(error: URLError(.networkConnectionLost))])
        let sleeps = Sleeps()
        let result = await run(makeSession(model, sleeps: sleeps), "在吗")
        #expect(result.error == nil)
        #expect(model.requests.count == 2)
    }

    @Test("Retry-After is honoured up to what a waiting user can be asked to bear; beyond that the error is shown")
    func retryAfter() async {
        let short = FlakyModel([Attempt(error: Overloaded(retryAfter: 5))])
        let sleeps = Sleeps()
        #expect(await run(makeSession(short, sleeps: sleeps), "在吗").error == nil)
        #expect(sleeps.value == [5])

        let long = FlakyModel([Attempt(error: Overloaded(retryAfter: 120))])
        let none = Sleeps()
        let result = await run(makeSession(long, sleeps: none), "在吗")
        #expect(result.error as? Overloaded == Overloaded(retryAfter: 120))
        #expect(long.requests.count == 1)
        #expect(none.value.isEmpty)
    }

    @Test("the default wait (not injected) is interrupted by cancellation too")
    func cancelDuringDefaultWait() async {
        let model = FlakyModel([Attempt(error: Overloaded(retryAfter: 300))])
        // 等待用缺省实现；只把可接受的 Retry-After 上限调高，让等待（300 秒）远长于下面的上限。
        var configuration = AssistantSession.Configuration()
        configuration.maxRetryAfter = 600
        let session = AssistantSession(model: model, memory: nil, live: nil, builder: builder, configuration: configuration)
        let started = ContinuousClock.now
        let turn = Task { await run(session, "在吗") }
        while model.requests.isEmpty { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))
        turn.cancel()
        let result = await turn.value

        #expect(!result.events.contains { if case .finished = $0 { true } else { false } })
        #expect(model.requests.count == 1)
        for _ in 0..<200 where await !session.transcript.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(await session.transcript.isEmpty)
        // 远早于等待结束（300 秒）就返回；上限放宽到 60 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(ContinuousClock.now - started < .seconds(60))
    }

    @Test("cancelling while waiting to retry ends the turn without sending again")
    func cancelDuringWait() async {
        let model = FlakyModel([Attempt(error: Overloaded())])
        var configuration = AssistantSession.Configuration()
        let waiting = AsyncStream<Void>.makeStream()
        configuration.sleep = { _ in
            waiting.continuation.yield()
            try await Task.sleep(for: .seconds(300))
        }
        let session = AssistantSession(model: model, memory: nil, live: nil, builder: builder, configuration: configuration)
        let started = ContinuousClock.now
        let turn = Task { await run(session, "在吗") }
        for await _ in waiting.stream { break }
        turn.cancel()
        let result = await turn.value

        // 取消时对流的迭代直接结束：没有完成事件，也没有重发。
        #expect(!result.events.contains { if case .finished = $0 { true } else { false } })
        #expect(model.requests.count == 1)
        // 这一轮被撤回（撤回发生在等待被打断之后，稍等它完成）。
        for _ in 0..<200 where await !session.transcript.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(await session.transcript.isEmpty)
        // 远早于等待结束（300 秒）就返回；上限放宽到 60 秒：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒。
        #expect(ContinuousClock.now - started < .seconds(60))
    }
}
