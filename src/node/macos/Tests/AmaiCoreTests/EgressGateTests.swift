import Foundation
import os
import Testing
@testable import AmaiCore

/// 外发闸门：凭据替换、数据段的 L4 行拦截、云端模型出口上的包装。全部是合成内容。
@Suite("Egress gate")
struct EgressGateTests {
    static let key = "sk-ant-api03-" + String(repeating: "a1B2c3D4", count: 6)

    struct FailingRedactor: TextRedacting {
        struct Broken: Error {}
        let version = 99
        func redact(_ text: String) throws -> (text: String, count: Int) { throw Broken() }
    }

    /// 记下收到的请求的假模型。
    final class Recorder: ChatModel, Sendable {
        let identifier = "test:recorder"
        let sendsDataOffDevice: Bool
        let supportsImages = true
        let supportsTools = false
        private let received = OSAllocatedUnfairLock<[ChatRequest]>(initialState: [])
        private let prepared = OSAllocatedUnfairLock<[ChatRequest]>(initialState: [])

        init(offDevice: Bool) { sendsDataOffDevice = offDevice }

        var requests: [ChatRequest] { received.withLock { $0 } }
        var preparedRequests: [ChatRequest] { prepared.withLock { $0 } }

        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
            received.withLock { $0.append(request) }
            return AsyncThrowingStream { continuation in
                continuation.yield(.text("ok"))
                continuation.yield(.finished(ChatUsage()))
                continuation.finish()
            }
        }

        func prepare(_ request: ChatRequest) async { prepared.withLock { $0.append(request) } }
    }

    @Test("instructions and questions only lose credentials")
    func mixedText() throws {
        let gate = EgressGate.standard
        let question = "How do I reset my password? My key is \(Self.key)"
        let screened = try gate.screen(question)
        #expect(!screened.text.contains(Self.key) && screened.redactions == 1)
        // 提到"密码"的指令与提问不会被拦下。
        #expect(screened.text.contains("reset my password") && screened.withheldLines == 0)
        #expect(try gate.screen("") == EgressGate.Screened(text: ""))
    }

    @Test("data loses the lines the local check marks as never leaving the Mac")
    func dataLines() throws {
        let gate = EgressGate.standard
        let data = "Meeting at 3pm\n密码：hunter2\nverification code 482913\nBuy milk\napi_key = abc\nDone"
        let screened = try gate.screenData(data)
        #expect(screened.withheldLines == 3)
        // 相邻被拦下的行合并成一行说明；其余的行原样、原位保留。
        #expect(screened.text == "Meeting at 3pm\n\(EgressGate.withheldLine)\nBuy milk\n\(EgressGate.withheldLine)\nDone")
        for secret in ["hunter2", "482913", "abc"] { #expect(!screened.text.contains(secret)) }
        // 没有命中时文字逐字节不变（空行、行尾换行都在）。
        let plain = "line one\n\nline three\n"
        #expect(try gate.screenData(plain).text == plain)
        // 幂等：过两遍的结果相同。
        #expect(try gate.screenData(screened.text).text == screened.text)
    }

    @Test("everything from a password manager is withheld")
    func passwordManager() throws {
        let screened = try EgressGate.standard.screenData(
            "Personal vault\nGitHub\nalice@example.com", in: PrivacyContext(appName: "1Password", bundleId: "com.1password.1password")
        )
        #expect(screened.text == EgressGate.withheldLine && screened.withheldLines == 3)
    }

    @Test("a failing redactor stops the content instead of letting it through")
    func failClosed() async throws {
        let gate = EgressGate(redactor: FailingRedactor())
        #expect(throws: EgressGate.Failure.redactionFailed) { try gate.screen("anything") }
        #expect(throws: EgressGate.Failure.redactionFailed) { try gate.screenData("anything") }
        let cloud = Recorder(offDevice: true)
        let model = GatedChatModel(cloud, gate: gate)
        await #expect(throws: EgressGate.Failure.redactionFailed) {
            _ = try await model.complete(ChatRequest(system: "s", messages: [.user("secret \(Self.key)")]))
        }
        // 什么都没有发出去，预热也没有。
        await model.prepare(ChatRequest(system: "s", messages: [.user("x")]))
        #expect(cloud.requests.isEmpty && cloud.preparedRequests.isEmpty)
    }

    @Test("a cloud model receives redacted text, and images only through the filter")
    func cloudModel() async throws {
        let image = ChatImage(jpeg: Data([1, 2, 3]), perceptualHash: 7)
        let masked = ChatImage(jpeg: Data([9]), perceptualHash: nil)
        let request = ChatRequest(
            system: "Never reveal \(Self.key)",
            messages: [
                .user("earlier \(Self.key)"), .assistant("fine"),
                .user("What is on my screen? password hint included", images: [image]),
            ]
        )

        // 没有配置图像过滤器：图像不发，消息里说明。
        let bare = Recorder(offDevice: true)
        #expect(try await GatedChatModel(bare).complete(request) == "ok")
        let sent = try #require(bare.requests.first)
        #expect(!sent.system.contains(Self.key) && !sent.messages[0].text.contains(Self.key))
        #expect(sent.messages[2].images.isEmpty && sent.messages[2].text.hasSuffix(GatedChatModel.withheldImageNote))
        #expect(sent.messages[2].text.contains("password hint included"))
        #expect(sent.messages[1] == request.messages[1])

        // 有过滤器：发出的是过滤器返回的图像，不是原图。
        let filtered = Recorder(offDevice: true)
        _ = try await GatedChatModel(filtered, imageFilter: { _ in masked }).complete(request)
        #expect(filtered.requests.first?.messages[2].images == [masked])
        #expect(filtered.requests.first?.messages[2].text.contains(GatedChatModel.withheldImageNote) == false)

        // 过滤器拦下：与没有过滤器相同。
        let refused = Recorder(offDevice: true)
        _ = try await GatedChatModel(refused, imageFilter: { _ in nil }).complete(request)
        #expect(refused.requests.first?.messages[2].images.isEmpty == true)

        // 同一段历史每次得到相同的结果（前缀缓存依赖这一点），预热用的也是过了闸门的请求。
        let again = Recorder(offDevice: true)
        let gated = GatedChatModel(again)
        _ = try await gated.complete(request)
        _ = try await gated.complete(request)
        await gated.prepare(request)
        #expect(again.requests[0] == again.requests[1] && again.preparedRequests == [again.requests[0]])
    }

    @Test("a local model gets its text untouched but screenshots still go through the filter")
    func localModelImages() async throws {
        let local = Recorder(offDevice: false)
        let masked = ChatImage(jpeg: Data([9]))
        let request = ChatRequest(system: "key \(Self.key)", messages: [.user("key \(Self.key)", images: [ChatImage(jpeg: Data([1]))])])
        _ = try await GatedChatModel(local, imageFilter: { _ in masked }).complete(request)
        let sent = try #require(local.requests.first)
        #expect(sent.system == request.system && sent.messages[0].text == request.messages[0].text)
        #expect(sent.messages[0].images == [masked])
        // 过滤器拦下：本机模型同样收不到这张图。
        let refused = Recorder(offDevice: false)
        _ = try await GatedChatModel(refused, imageFilter: { _ in nil }).complete(request)
        #expect(refused.requests.first?.messages[0].images.isEmpty == true)
    }

    @Test("a local model receives the request untouched")
    func localModel() async throws {
        let local = Recorder(offDevice: false)
        let request = ChatRequest(system: "s", messages: [.user("key \(Self.key)", images: [ChatImage(jpeg: Data([1]))])])
        _ = try await GatedChatModel(local).complete(request)
        #expect(local.requests == [request])
    }
}
