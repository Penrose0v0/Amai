import AmaiCore
import Foundation
import Testing
@testable import AmaiCloud

private func sse(_ events: [String]) -> String {
    events.map { "data: \($0)\n\n" }.joined()
}

private func failure(of stream: AsyncThrowingStream<ChatEvent, Error>) async -> (events: [ChatEvent], error: (any Error)?) {
    var events: [ChatEvent] = []
    do {
        for try await event in stream { events.append(event) }
        return (events, nil)
    } catch {
        return (events, error)
    }
}

private let hello = ChatRequest(system: "", messages: [.user("hi")])

/// 哪些云端错误算瞬时失败（Q2，`docs/host-client-architecture.md` §12.2）。
@Suite("Cloud error classification")
struct CloudErrorClassificationTests {
    @Test("network errors, rate limits and server errors are transient")
    func transient() {
        let cases: [(CloudError, String)] = [
            (.network("-1005"), "network"),
            (.rateLimited(), "rate_limited"),
            (.rateLimited(retryAfter: 3), "rate_limited"),
            (.server(408), "server_408"),
            (.server(500), "server_500"),
            (.server(502), "server_502"),
            (.server(503, retryAfter: 9), "server_503"),
            (.server(504), "server_504"),
            (.server(529), "server_529"),
        ]
        for (error, category) in cases {
            let failure = FailureClassification(error)
            #expect(failure.isTransient, "\(category)")
            #expect(failure.category == category)
        }
        #expect(FailureClassification(CloudError.rateLimited(retryAfter: 3)).retryAfter == 3)
        #expect(FailureClassification(CloudError.server(503, retryAfter: 9)).retryAfter == 9)
        #expect(FailureClassification(CloudError.rateLimited()).retryAfter == nil)
    }

    @Test("auth, bad requests, refusals, truncation, plan limits and local failures are not transient")
    func permanent() {
        let cases: [CloudError] = [
            .missingAPIKey(.anthropic), .missingModel(.openai), .unauthorized("invalid key"), .badRequest("bad"),
            .refusal(nil), .truncated, .invalidResponse, .planUsageLimit(""), .planNotEligible(""),
            .signInRequired(""), .toolNotFound("claude"), .local("exit 1"),
        ]
        for error in cases {
            #expect(!FailureClassification(error).isTransient, "\(error.failureCategory)")
            #expect(!error.isRetryable)
        }
    }

    /// 类别进入运行记录与日志：只能是固定的短代码，不能带错误里的文字（可能是服务端回显的请求内容）。
    @Test("the category never carries the error's message")
    func categoryHasNoContent() {
        let secret = "CANARY-私人内容"
        let cases: [CloudError] = [
            .unauthorized(secret), .badRequest(secret), .network(secret), .refusal(secret), .planUsageLimit(secret),
            .planNotEligible(secret), .signInRequired(secret), .toolNotFound(secret), .local(secret),
            .interrupted(.network(secret), usage: ChatUsage(inputTokens: 1)),
        ]
        for error in cases {
            #expect(!error.failureCategory.contains("CANARY"))
            #expect(error.failureCategory.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F })
        }
    }

    @Test("HTTP status mapping: 408, 429 and 5xx are transient; 400, 401, 403, 404 are not")
    func statusMapping() {
        #expect(HTTPTransport.standardError(status: 408, data: Data()) == .server(408))
        #expect(HTTPTransport.standardError(status: 429, data: Data()) == .rateLimited())
        for status in [500, 502, 503, 504, 529] {
            #expect(HTTPTransport.standardError(status: status, data: Data()) == .server(status))
        }
        for status in [400, 401, 403, 404, 413, 422] {
            #expect(!HTTPTransport.standardError(status: status, data: Data()).isTransient, "\(status)")
        }
        // ChatGPT 订阅：429 是套餐额度用尽，等几秒不会好，不重试；5xx 与 408 重试。
        #expect(!ChatGPTPlanClient.mapCode("", message: "", status: 429).isTransient)
        #expect(!ChatGPTPlanClient.mapCode("", message: "", status: 401).isTransient)
        #expect(ChatGPTPlanClient.mapCode("", message: "", status: 503) == .server(503))
        #expect(ChatGPTPlanClient.mapCode("", message: "", status: 408) == .server(408))
        #expect(ChatGPTPlanClient.mapCode("server_error", message: "", status: 0) == .server(500))
        #expect(!ChatGPTPlanClient.mapCode("subscription_sharing_usage_limit_exceeded", message: "", status: 0).isTransient)
    }

    @Test("Retry-After is recorded on rate limits and server errors only")
    func retryAfterAttachment() {
        #expect(CloudError.rateLimited().withRetryAfter(7) == .rateLimited(retryAfter: 7))
        #expect(CloudError.server(503).withRetryAfter(7) == .server(503, retryAfter: 7))
        #expect(CloudError.rateLimited(retryAfter: 2).withRetryAfter(nil) == .rateLimited(retryAfter: 2))
        #expect(CloudError.badRequest("x").withRetryAfter(7) == .badRequest("x"))
        #expect(CloudError.unauthorized("x").withRetryAfter(7).retryAfter == nil)
    }

    @Test("usage reported before a transient failure travels with the error; the cause keeps deciding everything else")
    func interruptedCarriesUsage() {
        let usage = ChatUsage(inputTokens: 120, outputTokens: 4, cachedInputTokens: 100)
        let wrapped = CloudError.rateLimited(retryAfter: 5).attaching(usage)
        #expect(wrapped == .interrupted(.rateLimited(retryAfter: 5), usage: usage))
        #expect(wrapped.isTransient && wrapped.retryAfter == 5 && wrapped.failureCategory == "rate_limited")
        #expect(wrapped.consumedUsage == usage)
        #expect(wrapped.description == CloudError.rateLimited().description)
        // 没有用量、或不是瞬时失败：原样。
        #expect(CloudError.network("x").attaching(ChatUsage()) == .network("x"))
        #expect(CloudError.refusal(nil).attaching(usage) == .refusal(nil))
        #expect(wrapped.attaching(ChatUsage(inputTokens: 1)) == wrapped)
        #expect(CloudError.network("x").consumedUsage == nil)
    }

    @Test("Anthropic stream: overloaded, rate limit and api_error events are transient; other error events are not")
    func anthropicStreamErrors() {
        func thrown(_ type: String) -> CloudError? {
            var parser = AnthropicStreamParser()
            do {
                _ = try parser.consume(#"{"type":"error","error":{"type":"\#(type)","message":"m"}}"#)
                return nil
            } catch {
                return error as? CloudError
            }
        }
        #expect(thrown("overloaded_error") == .server(529))
        #expect(thrown("rate_limit_error") == .rateLimited())
        #expect(thrown("api_error") == .server(500))
        #expect(thrown("invalid_request_error") == .badRequest("m"))
    }

    /// 连接干净地关闭但流没有结束标记：已经收到的工具调用参数可能只有半截，不能当作完整的一轮交出去。
    @Test("OpenAI stream: a stream that ends without finish_reason or [DONE] is an interruption, not a finished turn")
    func openAIInterruptedStream() throws {
        var cut = OpenAIStreamParser()
        _ = try cut.consume(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"upsert_activity","arguments":"{\"title\":\"写"}}]}}]}"#)
        #expect(throws: CloudError.network("响应流中断")) { try cut.finish() }

        var withReason = OpenAIStreamParser()
        _ = try withReason.consume(#"{"choices":[{"delta":{"content":"好"},"finish_reason":"stop"}]}"#)
        #expect(try withReason.finish() == [.finished(ChatUsage())])

        // 有的兼容服务不给 finish_reason，只发 [DONE]：仍然算正常结束。
        var withDone = OpenAIStreamParser()
        _ = try withDone.consume(#"{"choices":[{"delta":{"content":"好"}}]}"#)
        _ = try withDone.consume("[DONE]")
        #expect(try withDone.finish() == [.finished(ChatUsage())])
    }
}

// 走 URLProtocol 桩的测试放进同一个串行 Suite（桩是全局状态）。
// 这里核对的是流式路径上真实客户端抛出的错误：类型、是否瞬时、`Retry-After`；以及这一层自己不重试（请求只发一次）。
extension CloudClientTests {
    @Test("streaming: 429 with Retry-After in seconds is a transient failure that carries the wait")
    func streamingRateLimitWithRetryAfter() async {
        MockURLProtocol.reset([.init(status: 429, body: "{}", headers: ["Retry-After": "7"])])
        let client = AnthropicClient(apiKey: "sk-test", transport: mockTransport())
        let result = await failure(of: client.stream(hello))
        #expect(result.error as? CloudError == .rateLimited(retryAfter: 7))
        #expect(result.error.map { FailureClassification($0) } == FailureClassification(isTransient: true, retryAfter: 7, category: "rate_limited"))
        #expect(MockURLProtocol.requestCount == 1)
    }

    @Test("streaming: 429 without Retry-After and 503 with an HTTP-date Retry-After")
    func streamingRateLimitAndServerError() async throws {
        MockURLProtocol.reset([.init(status: 429, body: "{}")])
        let client = OpenAIClient(apiKey: "sk-test", model: "gpt-test", transport: mockTransport())
        var result = await failure(of: client.stream(hello))
        #expect(result.error as? CloudError == .rateLimited())
        #expect(result.error.map { FailureClassification($0).isTransient } == true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        MockURLProtocol.reset([.init(status: 503, body: "{}", headers: ["Retry-After": formatter.string(from: Date().addingTimeInterval(40))])])
        result = await failure(of: client.stream(hello))
        guard case .server(503, let retryAfter)? = result.error as? CloudError else {
            Issue.record("expected 503, got \(String(describing: result.error))")
            return
        }
        // 头里的时间精确到秒，测试自己也要花一点时间。
        let wait = try #require(retryAfter)
        #expect(wait > 30 && wait <= 40)
        #expect(MockURLProtocol.requestCount == 1)
    }

    @Test("streaming: a connection failure before the response is a transient network error")
    func streamingConnectionFailure() async {
        MockURLProtocol.reset([.init(status: 0, body: "", failure: .networkConnectionLost)])
        let client = AnthropicClient(apiKey: "sk-test", transport: mockTransport())
        let result = await failure(of: client.stream(hello))
        guard case .network? = result.error as? CloudError else {
            Issue.record("expected a network error, got \(String(describing: result.error))")
            return
        }
        #expect(result.error.map { FailureClassification($0).isTransient } == true)
        #expect(result.events.isEmpty)
        #expect(MockURLProtocol.requestCount == 1)
    }

    @Test("streaming: 401 and 400 are not transient")
    func streamingPermanentErrors() async {
        let client = AnthropicClient(apiKey: "sk-test", transport: mockTransport())
        for status in [401, 400] {
            MockURLProtocol.reset([.init(status: status, body: #"{"error":{"message":"no"}}"#, headers: ["Retry-After": "1"])])
            let result = await failure(of: client.stream(hello))
            #expect(result.error.map { FailureClassification($0).isTransient } == false, "\(status)")
            #expect(result.error.map { FailureClassification($0).retryAfter } == .some(nil))
            #expect(MockURLProtocol.requestCount == 1)
        }
    }

    /// 流在产出了半个工具调用之后结束（没有 `message_stop`）：瞬时失败；`message_start` 报告过的用量随错误带出。
    @Test("Anthropic streaming: a stream cut after a partial tool call is transient and carries the usage already reported")
    func anthropicStreamCutMidToolCall() async {
        MockURLProtocol.reset([.init(status: 200, body: sse([
            #"{"type":"message_start","message":{"usage":{"input_tokens":20,"cache_read_input_tokens":300,"cache_creation_input_tokens":5,"output_tokens":1}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"我先"}}"#,
            #"{"type":"content_block_stop","index":0}"#,
            #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"upsert_activity","input":{}}}"#,
            #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"title\":\"写"}}"#,
        ]))])
        let client = AnthropicClient(apiKey: "sk-test", transport: mockTransport())
        let result = await failure(of: client.stream(hello))
        let usage = ChatUsage(inputTokens: 325, outputTokens: 1, cachedInputTokens: 300)
        #expect(result.error as? CloudError == .interrupted(.network("响应流中断"), usage: usage))
        #expect(result.error.map { FailureClassification($0) } == FailureClassification(isTransient: true, category: "network", consumedUsage: usage))
        // 半截的工具调用没有作为事件发出去，更没有 `finished`。
        #expect(result.events == [.text("我先")])
        #expect(MockURLProtocol.requestCount == 1)
    }

    @Test("OpenAI streaming: a stream cut after a partial tool call is a transient error, not a finished turn")
    func openAIStreamCutMidToolCall() async {
        MockURLProtocol.reset([.init(status: 200, body: sse([
            #"{"choices":[{"delta":{"role":"assistant","content":"好"}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"upsert_activity","arguments":"{\"ti"}}]}}]}"#,
        ]))])
        let client = OpenAIClient(apiKey: "sk-test", model: "gpt-test", transport: mockTransport())
        let result = await failure(of: client.stream(hello))
        #expect(result.error as? CloudError == .network("响应流中断"))
        #expect(result.events == [.text("好")])
        #expect(MockURLProtocol.requestCount == 1)
    }
}
