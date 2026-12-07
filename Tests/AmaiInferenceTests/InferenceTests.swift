import AmaiCore
import Foundation
import os
import Testing
@testable import AmaiInference

@Suite("Thinking filter")
struct ThinkingFilterTests {
    @Test("removes thinking blocks split across chunks")
    func streaming() {
        var filter = ThinkingFilter()
        var out = ""
        for chunk in ["你好", "<th", "ink>内部", "推理</thi", "nk>，世界", "<|channel>thought", "<channel|>！"] {
            out += filter.feed(chunk)
        }
        out += filter.finish()
        #expect(out == "你好，世界！")
    }

    @Test("text that only looks like a marker prefix is kept")
    func falsePrefix() {
        var filter = ThinkingFilter()
        var out = filter.feed("a < b and <thin")
        out += filter.feed("g> c")
        out += filter.finish()
        #expect(out == "a < b and <thing> c")
    }

    @Test("an unclosed thinking block is dropped")
    func unclosed() {
        var filter = ThinkingFilter()
        let out = filter.feed("答案<think>还没想完") + filter.finish()
        #expect(out == "答案")
        #expect(MLXModelProvider.clean("<think>hmm</think>\n 在编辑文件 ") == "在编辑文件")
    }
}

@Suite("Inference gate")
struct InferenceGateTests {
    @Test("interactive waiters run before background waiters")
    func priorityOrder() async throws {
        let gate = InferenceGate()
        let order = OSAllocatedUnfairLock(initialState: [String]())
        try await gate.acquire(.background)

        let background = Task {
            try await gate.run(.background) { order.withLock { $0.append("background") } }
        }
        try await Task.sleep(for: .milliseconds(50))
        let interactive = Task {
            try await gate.run(.interactive) { order.withLock { $0.append("interactive") } }
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(gate.interactiveRecentlyActive(within: 0))

        gate.release(.background)
        try await interactive.value
        try await background.value
        #expect(order.withLock { $0 } == ["interactive", "background"])
    }

    @Test("only one holder at a time")
    func exclusive() async throws {
        let gate = InferenceGate()
        let counters = OSAllocatedUnfairLock(initialState: (current: 0, peak: 0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask {
                    try await gate.run(index % 3 == 0 ? .interactive : .background) {
                        counters.withLock { $0.current += 1; $0.peak = max($0.peak, $0.current) }
                        try await Task.sleep(for: .milliseconds(2))
                        counters.withLock { $0.current -= 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(counters.withLock { $0.peak } == 1)
    }

    @Test("a cancelled waiter gives up its place without blocking others")
    func cancellation() async throws {
        let gate = InferenceGate()
        try await gate.acquire(.background)
        let waiter = Task { try await gate.acquire(.interactive) }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        gate.release(.background)
        // 闸门已空：下一个请求立即拿到。
        try await gate.acquire(.background)
        gate.release(.background)
    }

    @Test("interactive activity is remembered for a grace period")
    func grace() async throws {
        let gate = InferenceGate()
        #expect(!gate.interactiveRecentlyActive())
        try await gate.run(.interactive) {}
        #expect(gate.interactiveRecentlyActive(within: 30))
        #expect(!gate.interactiveRecentlyActive(within: 0))
    }
}

@Suite("Local model sessions")
struct FingerprintTests {
    @Test("fingerprints ignore images but not text, role or tool calls")
    func fingerprint() {
        let plain = ChatMessage.user("看一下屏幕")
        let withImage = ChatMessage.user("看一下屏幕", images: [ChatImage(jpeg: Data([1, 2, 3]))])
        #expect(LocalModelHost.fingerprint(plain) == LocalModelHost.fingerprint(withImage))
        #expect(LocalModelHost.fingerprint(plain) != LocalModelHost.fingerprint(.assistant("看一下屏幕")))
        let call = ChatToolCall(id: "c1", name: "search_memory", argumentsJSON: #"{"query":"Amai"}"#)
        #expect(LocalModelHost.fingerprint(.assistant("")) != LocalModelHost.fingerprint(.assistant("", toolCalls: [call])))
    }

    @Test("the same model tag shares one host")
    func sharedHost() {
        let a = LocalModelRuntime.host(for: "test/shared-model")
        let b = LocalModelRuntime.host(for: "test/shared-model")
        #expect(a === b)
        #expect(LocalModelRuntime.host(for: "test/other-model") !== a)
    }
}

@Suite("Prefix cache")
struct PrefixCacheTests {
    @Test("the common token prefix decides how much of a cached prompt can be reused")
    func commonPrefix() {
        #expect(LocalModelHost.commonPrefix([1, 2, 3], [1, 2, 3, 4, 5]) == 3)
        #expect(LocalModelHost.commonPrefix([1, 2, 9, 4], [1, 2, 3, 4]) == 2)
        #expect(LocalModelHost.commonPrefix([], [1]) == 0)
        #expect(LocalModelHost.commonPrefix([7], [8]) == 0)
    }

    @Test("text-only requests, with or without tools, use the prefix cache; an image in the current exchange does not")
    func routing() {
        let tool = ChatToolSpec(name: "lookup", description: "Look something up.", parametersJSON: #"{"type":"object","properties":{}}"#)
        let call = ChatToolCall(id: "c1", name: "lookup", argumentsJSON: "{}")
        let image = ChatImage(jpeg: Data([0xFF, 0xD8]))
        func request(_ messages: [ChatMessage], tools: [ChatToolSpec] = [], ephemeral: Bool = false) -> ChatRequest {
            ChatRequest(system: "s", tools: tools, messages: messages, ephemeral: ephemeral)
        }

        // 多轮工具调用：全是文字，走前缀缓存。
        let rounds: [ChatMessage] = [.user("q"), .assistant("", toolCalls: [call]), .tool("result", call: call)]
        #expect(LocalModelHost.usesPrefixCache(request(rounds, tools: [tool])))
        #expect(LocalModelHost.usesPrefixCache(request([.user("q")], tools: [tool])))
        // 一次性请求不碰对话缓存。
        #expect(!LocalModelHost.usesPrefixCache(request(rounds, tools: [tool], ephemeral: true)))

        // 这一次交互里有图片（提问带图，或工具结果带图）：交给会话路径，工具调用之后模型还要看得到它。
        let asked: [ChatMessage] = [.user("q", images: [image]), .assistant("", toolCalls: [call]), .tool("result", call: call)]
        #expect(!LocalModelHost.usesPrefixCache(request(asked, tools: [tool])))
        let returned: [ChatMessage] = [.user("q"), .assistant("", toolCalls: [call]), .tool("result", call: call, images: [image])]
        #expect(!LocalModelHost.usesPrefixCache(request(returned, tools: [tool])))
        // 更早的交互里的图片不算：之后的一轮是纯文字。
        let earlier = asked + [.assistant("done"), .user("next")]
        #expect(LocalModelHost.usesPrefixCache(request(earlier, tools: [tool])))

        // 不带工具的请求只看最后一条消息（原有的规则）。
        #expect(LocalModelHost.usesPrefixCache(request([.user("a", images: [image]), .assistant("b"), .user("c")])))
        #expect(!LocalModelHost.usesPrefixCache(request([.user("a", images: [image])])))
    }

    @Test("an embedder whose model is not downloaded reports unavailable and refuses to embed")
    func embedderUnavailable() async {
        let embedder = MLXTextEmbedder(modelTag: "amai-tests/not-a-real-embedding-model")
        #expect(!embedder.isAvailable)
        await #expect(throws: ModelProviderError.self) { _ = try await embedder.embed(["你好"], kind: .query) }
        #expect((try? await embedder.embed([], kind: .query)) == [])
    }
}

@Suite("Gemma tool-call arguments")
struct GemmaToolArgumentsTests {
    private func object(_ json: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func encode(_ arguments: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
    }

    @Test("an array of delimited strings that fell back to raw text becomes an array of strings")
    func arrayOfStrings() throws {
        // 上游解析器交回来的样子：evidence 是一整段文字。
        let raw = try encode([
            "title": "实现同步队列",
            "evidence": "[<|\"|>o:86AAAD85-4AA3-47A1-B748-4E0D6DD2DCF3<|\"|>,<|\"|>b:12<|\"|>]",
            "privacy_level": 1,
        ])
        let repaired = try object(GemmaToolArguments.repairing(raw))
        #expect(repaired["evidence"] as? [String] == ["o:86AAAD85-4AA3-47A1-B748-4E0D6DD2DCF3", "b:12"])
        #expect(repaired["title"] as? String == "实现同步队列")
        #expect(repaired["privacy_level"] as? Int == 1)
    }

    @Test("punctuation inside a delimited string does not break the structure")
    func punctuationInsideStrings() throws {
        let raw = try encode(["aliases": "[<|\"|>a, \"b\": [c]<|\"|>, <|\"|>{x:1}<|\"|>]"])
        let repaired = try object(GemmaToolArguments.repairing(raw))
        #expect(repaired["aliases"] as? [String] == ["a, \"b\": [c]", "{x:1}"])
    }

    @Test("an object with bare keys and delimited strings becomes an object")
    func objectWithBareKeys() throws {
        let raw = try encode(["fields": "{amount:85000,currency:<|\"|>JPY<|\"|>,tags:[<|\"|>rent<|\"|>]}"])
        let fields = try #require(try object(GemmaToolArguments.repairing(raw))["fields"] as? [String: Any])
        #expect(fields["amount"] as? Int == 85000)
        #expect(fields["currency"] as? String == "JPY")
        #expect(fields["tags"] as? [String] == ["rent"])
    }

    @Test("values that are not this dialect are left exactly as they were")
    func untouched() throws {
        // 普通字符串、已经是数组的值、没有定界符的方括号文字、配不上对的定界符。
        for arguments: [String: Any] in [
            ["summary": "读了 [CRDT] 的文章，{仅此而已}"],
            ["evidence": ["o:1", "b:2"]],
            ["note": "[not json at all"],
            ["evidence": "[<|\"|>o:1<|\"|>,<|\"|>b:2]"],
        ] {
            let raw = try encode(arguments)
            #expect(GemmaToolArguments.repairing(raw) == raw)
        }
    }
}

@Suite("Gemma tool-call text")
struct GemmaToolCallTextTests {
    private let m = "<|\"|>"

    private func arguments(_ raw: String) throws -> [String: Any] {
        let call = try #require(GemmaToolCallText.parse(raw))
        return try #require(try JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8)) as? [String: Any])
    }

    @Test("a plain call: delimited strings, numbers, an array of delimited strings")
    func plainCall() throws {
        let raw = "<|tool_call>call:upsert_activity{end:\(m)2026-10-20 14:28:00\(m),evidence:[\(m)o:004599AD-98BB-4B18-B89F-4F2018910753\(m),\(m)b:12\(m)],privacy_level:1,start:\(m)2026-10-20 14:00:00\(m),status:\(m)closed\(m),summary:\(m)在 Code 里写计费逻辑，涉及 {按天}, [比例] 计算。\(m),title:\(m)编写计费逻辑\(m)}<tool_call|>"
        let call = try #require(GemmaToolCallText.parse(raw))
        #expect(call.name == "upsert_activity")
        let args = try arguments(raw)
        #expect(args["evidence"] as? [String] == ["o:004599AD-98BB-4B18-B89F-4F2018910753", "b:12"])
        #expect(args["privacy_level"] as? Int == 1)
        #expect(args["summary"] as? String == "在 Code 里写计费逻辑，涉及 {按天}, [比例] 计算。")
        #expect(args["end"] as? String == "2026-10-20 14:28:00")
    }

    /// 2026-12-07 在 Gemma 4 26B 上看到的写法：整个数组外面又包了一层定界符。上游读到第一个内层定界符为止，只剩一个 "["。
    @Test("an array wrapped in string delimiters is read as the array it is")
    func stringifiedArray() throws {
        let raw = "<|tool_call>call:upsert_activity{end:\(m)2026-10-20 14:30:00\(m),evidence:\(m)[\(m)b:36\(m),\(m)b:37\(m),\(m)o:36CD2205-1C19-4A5C-941F-E5073E903A6D\(m)]\(m),privacy_level:1,title:\(m)查看 Slack 消息\(m)}<tool_call|>"
        let args = try arguments(raw)
        #expect(args["evidence"] as? [String] == ["b:36", "b:37", "o:36CD2205-1C19-4A5C-941F-E5073E903A6D"])
        #expect(args["title"] as? String == "查看 Slack 消息")
        #expect(args["privacy_level"] as? Int == 1)
    }

    @Test("a string that merely starts with a bracket stays a string")
    func bracketString() throws {
        // 标题就是 "["；以及一段以方括号开头的普通文字。
        let single = try arguments("call:f{title:\(m)[\(m),n:2}")
        #expect(single["title"] as? String == "[")
        #expect(single["n"] as? Int == 2)
        let text = try arguments("call:f{summary:\(m)[草稿] 回复导师, 改时间\(m),n:2}")
        #expect(text["summary"] as? String == "[草稿] 回复导师, 改时间")
    }

    @Test("nested objects with bare keys, JSON-quoted strings, booleans and null")
    func nestedValues() throws {
        let args = try arguments("call:create_memory{fields:{amount:85000,currency:\(m)JPY\(m),tags:[\(m)rent\(m),\"monthly\"],paid:true,note:null},text:\"含 \\\"引号\\\" 的文字\",ratio:0.5}")
        let fields = try #require(args["fields"] as? [String: Any])
        #expect(fields["amount"] as? Int == 85000)
        #expect(fields["currency"] as? String == "JPY")
        #expect(fields["tags"] as? [String] == ["rent", "monthly"])
        #expect(fields["paid"] as? Bool == true)
        #expect(fields["note"] is NSNull)
        #expect(args["text"] as? String == "含 \"引号\" 的文字")
        #expect(args["ratio"] as? Double == 0.5)
    }

    @Test("identifiers are passed through exactly as written")
    func identifiersVerbatim() throws {
        // 读的只是写法，不改内容：写错的标识原样交给工具自己的校验去拒绝。
        let args = try arguments("call:upsert_activity{evidence:[\(m)b1\(m),\(m)x:??\(m)],id:\(m) a:123 \(m)}")
        #expect(args["evidence"] as? [String] == ["b1", "x:??"])
        #expect(args["id"] as? String == " a:123 ")
    }

    @Test("text that is not a complete call is refused")
    func malformed() {
        for raw in [
            "", "just prose", "call:", "call:f", "call:f{", "call:f{a:}", "call:f{a:\(m)unterminated}",
            "call:f{a:[1,2}", "call:f{a 1}", "call:f{a:1,}",
        ] {
            #expect(GemmaToolCallText.parse(raw) == nil, "\(raw)")
        }
    }

    @Test("FunctionGemma's escape marker is read the same way")
    func otherMarker() throws {
        let call = try #require(GemmaToolCallText.parse("<start_function_call>call:f{a:<escape>x, y<escape>,b:[<escape>p<escape>]}<end_function_call>", marker: "<escape>"))
        let args = try #require(try JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8)) as? [String: Any])
        #expect(args["a"] as? String == "x, y")
        #expect(args["b"] as? [String] == ["p"])
        #expect(GemmaToolCallText.marker(forFormat: "gemma4") == "<|\"|>")
        #expect(GemmaToolCallText.marker(forFormat: "json") == nil)
    }
}
