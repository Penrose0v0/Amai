import Foundation
import Testing
@testable import AmaiCore

/// 瞬时失败的契约：`Retry-After` 的解析、`URLError` 的归类、经外发闸门包装后判定仍然成立。
@Suite("Transient failure")
struct TransientFailureTests {
    static let now = Date(timeIntervalSince1970: 1_797_000_000) // 2026-12-11 14:40:00 UTC

    @Test("Retry-After as a number of seconds")
    func retryAfterSeconds() {
        #expect(RetryAfter.seconds(from: "120", now: Self.now) == 120)
        #expect(RetryAfter.seconds(from: " 7 ", now: Self.now) == 7)
        #expect(RetryAfter.seconds(from: "0", now: Self.now) == 0)
        #expect(RetryAfter.seconds(from: "1.5", now: Self.now) == 1.5)
    }

    @Test("Retry-After as an HTTP date, in the three formats RFC 9110 allows")
    func retryAfterDate() throws {
        // now + 90 秒 = 2026-12-11 14:41:30 UTC（星期五）。
        #expect(RetryAfter.seconds(from: "Fri, 11 Dec 2026 14:41:30 GMT", now: Self.now) == 90)
        #expect(RetryAfter.seconds(from: "Friday, 11-Dec-26 14:41:30 GMT", now: Self.now) == 90)
        #expect(RetryAfter.seconds(from: "Fri Dec 11 14:41:30 2026", now: Self.now) == 90)
        // 已经过去的时间：不用等，而不是负数。
        #expect(RetryAfter.seconds(from: "Fri, 11 Dec 2026 07:00:00 GMT", now: Self.now) == 0)
    }

    @Test("a missing or malformed Retry-After is ignored")
    func retryAfterMalformed() {
        for header in [nil, "", "   ", "soon", "-5", "+5", "1e9", "inf", "nan", "0x10", "1.2.3", "5 seconds", "Fri, 99 Foo 2026"] {
            #expect(RetryAfter.seconds(from: header, now: Self.now) == nil, "\(header ?? "nil")")
        }
    }

    @Test("URLError: connection failures are transient, the rest are not")
    func urlErrors() {
        for code in [URLError.Code.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed] {
            let failure = FailureClassification(URLError(code))
            #expect(failure.isTransient && failure.category == "network", "\(code.rawValue)")
        }
        for code in [URLError.Code.badURL, .unsupportedURL, .serverCertificateUntrusted, .userAuthenticationRequired, .cancelled] {
            #expect(!FailureClassification(URLError(code)).isTransient, "\(code.rawValue)")
        }
    }

    struct Unknown: Error {}

    struct Throttled: TransientFailure, Equatable {
        var isTransient = true
        var retryAfter: TimeInterval? = 12
        var failureCategory: String { "rate_limited" }
        var consumedUsage: ChatUsage? = ChatUsage(inputTokens: 40)
    }

    @Test("errors that do not say they are transient are not retried; cancellation is never transient")
    func unknownErrors() {
        #expect(FailureClassification(Unknown()) == FailureClassification(isTransient: false, category: "other"))
        #expect(FailureClassification(CancellationError()) == FailureClassification(isTransient: false, category: "cancelled"))
        #expect(FailureClassification(Throttled()) == FailureClassification(
            isTransient: true, retryAfter: 12, category: "rate_limited", consumedUsage: ChatUsage(inputTokens: 40)
        ))
        // 不是瞬时的失败，带的等待时间没有意义。
        #expect(FailureClassification(Throttled(isTransient: false)).retryAfter == nil)
    }

    /// 流式抛错的假模型。
    struct Failing: ChatModel {
        let identifier = "test:failing"
        let sendsDataOffDevice: Bool
        let supportsImages = true
        let supportsTools = true
        let error: any Error

        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
            AsyncThrowingStream { continuation in
                continuation.yield(.text("半截"))
                continuation.finish(throwing: error)
            }
        }
    }

    /// 应用里云端与本机模型都包在 `GatedChatModel` 里：它不得改变或吞掉模型抛出的错误，否则默认的重试判定失效。
    @Test("the egress gate passes the model's error through unchanged", arguments: [true, false])
    func gatedModelKeepsTheError(offDevice: Bool) async {
        let gated = GatedChatModel(Failing(sendsDataOffDevice: offDevice, error: Throttled()))
        var received: [ChatEvent] = []
        do {
            for try await event in gated.stream(ChatRequest(system: "s", messages: [.user("hi")])) { received.append(event) }
            Issue.record("expected an error")
        } catch {
            #expect(error as? Throttled == Throttled())
            #expect(FailureClassification(error).isTransient)
            #expect(FailureClassification(error).retryAfter == 12)
        }
        #expect(received == [.text("半截")])
    }
}
