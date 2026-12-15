// spec/llm 的参照输出生成器：对一批确定的输入，输出现有 Swift 实现（AmaiCloud）的结果。
// 用 swiftc 直接编译 AmaiCore 与 AmaiCloud 源码的副本，不改动也不链接正式包。见 build.sh。
//
// 不发任何网络请求：只调用构造请求体的函数（chatBody）与流式解析器（*StreamParser）。
// 输入全部在这个文件里，所以重新运行得到同样的向量。
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: llmref <输出目录>\n".data(using: .utf8)!)
    exit(2)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])

func json(_ any: Any) -> String {
    let data = try! JSONSerialization.data(withJSONObject: any, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    return String(decoding: data, as: UTF8.self)
}

func write(_ name: String, _ lines: [String]) {
    let text = lines.joined(separator: "\n") + "\n"
    try! text.write(to: outDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    print("\(name): \(lines.count)")
}

// MARK: - ChatRequest 的 JSON 表示（Go 的测试按同样的字段读回去）

func encode(_ call: ChatToolCall) -> [String: Any] {
    ["id": call.id, "name": call.name, "argumentsJSON": call.argumentsJSON]
}

func encode(_ message: ChatMessage) -> [String: Any] {
    var object: [String: Any] = [
        "role": message.role.rawValue, "text": message.text,
        "images": message.images.map { $0.jpeg.base64EncodedString() },
        "toolCalls": message.toolCalls.map { encode($0) },
    ]
    if let id = message.toolCallId { object["toolCallId"] = id }
    if let name = message.toolName { object["toolName"] = name }
    if let state = message.providerState { object["providerState"] = state }
    return object
}

func encode(_ request: ChatRequest) -> [String: Any] {
    [
        "system": request.system,
        "tools": request.tools.map { ["name": $0.name, "description": $0.description, "parametersJSON": $0.parametersJSON] },
        "messages": request.messages.map { encode($0) },
        "maxTokens": request.maxTokens,
        "temperature": Double(request.temperature),
        "ephemeral": request.ephemeral,
    ]
}

func encode(_ usage: ChatUsage) -> [String: Any] {
    ["inputTokens": usage.inputTokens, "outputTokens": usage.outputTokens, "cachedInputTokens": usage.cachedInputTokens]
}

func encode(_ event: ChatEvent) -> [String: Any] {
    switch event {
    case .text(let text): ["text": text]
    case .toolCall(let call): ["toolCall": encode(call)]
    case .providerState(let state): ["providerState": state]
    case .finished(let usage): ["finished": encode(usage)]
    }
}

// MARK: - 请求体

let searchTool = ChatToolSpec(
    name: "search_memory", description: "Search memory.",
    parametersJSON: #"{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}"#
)
let writeTool = ChatToolSpec(
    name: "upsert_activity", description: "写入一条活动记录。\n可以多行，带 \"引号\" 与 / 斜杠。",
    parametersJSON: #"{"type":"object","properties":{"id":{"type":"string"},"title":{"type":"string","maxLength":120},"score":{"type":"number","minimum":0.5,"maximum":1e2},"count":{"type":"integer","minimum":1.0},"tags":{"type":"array","items":{"type":"string"}},"when":{"type":["string","null"]},"nested":{"type":"object","properties":{"flag":{"type":"boolean","default":false}},"additionalProperties":false}},"required":["title"]}"#
)
let brokenTool = ChatToolSpec(name: "broken", description: "Schema 读不出来。", parametersJSON: "not json")
let fragmentTool = ChatToolSpec(name: "fragment", description: "Schema 是一个片段。", parametersJSON: "\"string\"")
let arrayTool = ChatToolSpec(name: "array_schema", description: "", parametersJSON: "[1,2,3]")

let jpegA = ChatImage(jpeg: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]))
let jpegB = ChatImage(jpeg: Data((0..<64).map { UInt8(truncatingIfNeeded: $0 * 7) }), perceptualHash: 0xDEAD_BEEF)
let callSearch = ChatToolCall(id: "toolu_1", name: "search_memory", argumentsJSON: #"{"query":"论文"}"#)
let callWrite = ChatToolCall(id: "call_2", name: "upsert_activity", argumentsJSON: #"{"title":"写 / 论文","score":0.75,"count":3,"tags":["a","b"],"when":null,"nested":{"flag":true}}"#)
let callBroken = ChatToolCall(id: "call_3", name: "search_memory", argumentsJSON: "")
let callArrayArgs = ChatToolCall(id: "call_4", name: "search_memory", argumentsJSON: "[1,2]")
let callHalf = ChatToolCall(id: "call_5", name: "search_memory", argumentsJSON: #"{"query":"半"#)

let thinkingState = #"[{"signature":"sig123","thinking":"想一想","type":"thinking"},{"text":"我查一下。","type":"text"},{"id":"toolu_1","input":{"query":"论文"},"name":"search_memory","type":"tool_use"}]"#
let redactedState = #"[{"data":"b3BhcXVl","type":"redacted_thinking"},{"text":"好。","type":"text"}]"#
let numbersState = #"[{"type":"text","text":"n"},{"type":"tool_use","id":"t","name":"upsert_activity","input":{"score":0.1,"count":5.0,"big":12345678901234,"exp":1e3,"neg":-2.5}}]"#

struct BodyCase {
    var name: String
    var request: ChatRequest
    var anthropicModel = "claude-sonnet-5-5"
    var anthropicEffort: String? = "high"
    var openaiModel = "gpt-test"
    var openaiEffort: String? = nil
    var chatgptModel = "gpt-plan"
    var chatgptEffort = ""
}

var bodyCases: [BodyCase] = [
    BodyCase(name: "single user message", request: ChatRequest(system: "sys", messages: [.user("你好")])),
    BodyCase(name: "empty system", request: ChatRequest(system: "", messages: [.user("hi")])),
    BodyCase(name: "no messages", request: ChatRequest(system: "sys", messages: [])),
    BodyCase(name: "empty user text", request: ChatRequest(system: "s", messages: [.user("")])),
    BodyCase(name: "defaults: max tokens 2048", request: ChatRequest(system: "s", messages: [.user("a")])),
    BodyCase(name: "max tokens small", request: ChatRequest(system: "s", messages: [.user("a")], maxTokens: 1)),
    BodyCase(name: "max tokens at the cap", request: ChatRequest(system: "s", messages: [.user("a")], maxTokens: 48_000)),
    BodyCase(name: "max tokens over the cap", request: ChatRequest(system: "s", messages: [.user("a")], maxTokens: 200_000)),
    BodyCase(name: "temperature is not sent", request: ChatRequest(system: "s", messages: [.user("a")], maxTokens: 512, temperature: 0)),
    BodyCase(name: "temperature 1", request: ChatRequest(system: "s", messages: [.user("a")], maxTokens: 512, temperature: 1)),
    BodyCase(name: "ephemeral", request: ChatRequest(system: "s", messages: [.user("a")], maxTokens: 256, temperature: 0.3, ephemeral: true)),
    BodyCase(name: "multi-turn text", request: ChatRequest(system: "规则。\nRules with \"quotes\", <tags> & \u{1F600}.", messages: [
        .user("第一问"), .assistant("第一答"), .user("第二问"), .assistant("第二答"), .user("第三问"),
    ], maxTokens: 4096)),
    BodyCase(name: "consecutive user messages", request: ChatRequest(system: "s", messages: [.user("一"), .user("二"), .assistant("答"), .user("三")])),
    BodyCase(name: "tools", request: ChatRequest(system: "sys", tools: [searchTool, writeTool], messages: [.user("上周投了哪个会议？")], maxTokens: 1000)),
    BodyCase(name: "tools with unreadable schemas", request: ChatRequest(system: "sys", tools: [brokenTool, fragmentTool, arrayTool], messages: [.user("x")])),
    BodyCase(name: "tool call and result", request: ChatRequest(system: "sys", tools: [searchTool], messages: [
        .user("上周投了哪个会议？"), .assistant("我查一下。", toolCalls: [callSearch]), .tool("CHI 2027", call: callSearch),
    ])),
    BodyCase(name: "tool call without text", request: ChatRequest(system: "sys", tools: [searchTool], messages: [
        .user("q"), .assistant("", toolCalls: [callSearch]), .tool("", call: callSearch),
    ])),
    BodyCase(name: "assistant with nothing", request: ChatRequest(system: "sys", messages: [.user("q"), .assistant(""), .user("again")])),
    BodyCase(name: "several tool calls in one round", request: ChatRequest(system: "sys", tools: [searchTool, writeTool], messages: [
        .user("整理今天"), .assistant("开始。", toolCalls: [callSearch, callWrite]),
        .tool("结果一", call: callSearch), .tool("ok", call: callWrite), .user("继续"),
    ])),
    BodyCase(name: "tool arguments that do not parse", request: ChatRequest(system: "sys", tools: [searchTool], messages: [
        .user("q"), .assistant("", toolCalls: [callBroken, callArrayArgs, callHalf]),
        .tool("e1", call: callBroken), .tool("e2", call: callArrayArgs), .tool("e3", call: callHalf),
    ])),
    BodyCase(name: "user images", request: ChatRequest(system: "sys", messages: [.user("屏幕上是什么？", images: [jpegA, jpegB])])),
    BodyCase(name: "user image with empty text", request: ChatRequest(system: "sys", messages: [.user("", images: [jpegA])])),
    BodyCase(name: "tool result images", request: ChatRequest(system: "sys", tools: [searchTool], messages: [
        .user("看看屏幕"), .assistant("", toolCalls: [callSearch]), .tool("screenshot attached", call: callSearch, images: [jpegA]),
    ])),
    BodyCase(name: "tool result images across a group, then a user turn", request: ChatRequest(system: "sys", tools: [searchTool, writeTool], messages: [
        .user("看"), .assistant("", toolCalls: [callSearch, callWrite]),
        .tool("图一", call: callSearch, images: [jpegA]), .tool("图二", call: callWrite, images: [jpegB, jpegA]),
        .user("然后呢"), .assistant("好"),
    ])),
    BodyCase(name: "tool result images followed by another round", request: ChatRequest(system: "sys", tools: [searchTool], messages: [
        .user("看"), .assistant("", toolCalls: [callSearch]), .tool("图", call: callSearch, images: [jpegA]),
        .assistant("再看", toolCalls: [callWrite]), .tool("done", call: callWrite),
    ])),
    BodyCase(name: "provider state replayed", request: ChatRequest(system: "sys", tools: [searchTool], messages: [
        .user("上周投了哪个会议？"),
        ChatMessage(role: .assistant, text: "我查一下。", toolCalls: [callSearch], providerState: thinkingState),
        .tool("CHI 2027", call: callSearch, images: [jpegA]),
    ])),
    BodyCase(name: "provider state with redacted thinking", request: ChatRequest(system: "sys", messages: [
        .user("q"), ChatMessage(role: .assistant, text: "好。", providerState: redactedState), .user("next"),
    ])),
    BodyCase(name: "provider state with numbers", request: ChatRequest(system: "sys", messages: [
        .user("q"), ChatMessage(role: .assistant, text: "n", providerState: numbersState), .user("next"),
    ])),
    BodyCase(name: "provider state from another provider is ignored", request: ChatRequest(system: "sys", tools: [searchTool], messages: [
        .user("q"),
        ChatMessage(role: .assistant, text: "t", toolCalls: [callSearch], providerState: #"[{"type":"reasoning","id":"rs_1"}]"#),
        .tool("r", call: callSearch),
    ])),
    BodyCase(name: "provider state that is not a block list", request: ChatRequest(system: "sys", messages: [
        .user("q"), ChatMessage(role: .assistant, text: "a", providerState: "opaque"),
        .user("q2"), ChatMessage(role: .assistant, text: "b", providerState: "[]"),
        .user("q3"), ChatMessage(role: .assistant, text: "c", providerState: #"{"type":"text","text":"x"}"#),
        .user("q4"), ChatMessage(role: .assistant, text: "d", providerState: #"[{"type":"text","text":"x"},null]"#),
        .user("q5"), ChatMessage(role: .assistant, text: "e", providerState: #"[{"text":"no type"}]"#),
        .user("q6"), ChatMessage(role: .assistant, text: "f", providerState: ""),
        .user("q7"),
    ])),
    BodyCase(name: "tool message without a call id", request: ChatRequest(system: "sys", messages: [
        .user("q"), ChatMessage(role: .tool, text: "orphan"), .user("after"),
    ])),
    BodyCase(name: "conversation starting with an assistant message", request: ChatRequest(system: "", messages: [.assistant("先说"), .user("后问")])),
    BodyCase(name: "unicode and control characters", request: ChatRequest(system: "制表\t换行\n回车\r零宽\u{200B}行分隔\u{2028}", messages: [
        .user("e\u{301} 👨‍👩‍👧 \u{0} \u{1F} \\ / \" '"), .assistant("</script> & <b>"), .user("ok"),
    ])),
]
for effort in ["low", "medium", "high", "xhigh", "max", ""] {
    bodyCases.append(BodyCase(
        name: "anthropic effort \(effort.isEmpty ? "empty" : effort)",
        request: ChatRequest(system: "s", tools: [searchTool], messages: [.user("a")]), anthropicEffort: effort
    ))
}
bodyCases.append(BodyCase(name: "anthropic effort nil", request: ChatRequest(system: "s", messages: [.user("a")]), anthropicEffort: nil))
for effort in ["", "minimal", "low", "medium", "high"] {
    bodyCases.append(BodyCase(
        name: "openai reasoning effort \(effort.isEmpty ? "empty" : effort)",
        request: ChatRequest(system: "s", tools: [searchTool], messages: [.user("a")]),
        openaiEffort: effort, chatgptEffort: effort
    ))
}

write("bodies.jsonl", bodyCases.map { c in
    json([
        "name": c.name,
        "in": [
            "request": encode(c.request),
            "anthropic": ["model": c.anthropicModel, "effort": c.anthropicEffort ?? ""],
            "openai": ["model": c.openaiModel, "reasoningEffort": c.openaiEffort ?? ""],
            "chatgpt": ["model": c.chatgptModel, "reasoningEffort": c.chatgptEffort],
        ] as [String: Any],
        "out": [
            "anthropic": AnthropicClient.chatBody(c.request, model: c.anthropicModel, effort: c.anthropicEffort),
            "openai": OpenAIClient.chatBody(c.request, model: c.openaiModel, reasoningEffort: c.openaiEffort),
            "chatgpt": ChatGPTPlanClient.chatBody(c.request, model: c.chatgptModel, reasoningEffort: c.chatgptEffort),
        ] as [String: Any],
    ] as [String: Any])
})

// MARK: - 流式解析

/// 解析的结局：事件、错误的类别（没有错误时为 null）、流有没有收到结束标记、失败时已经报告过的用量。
func outcome(events: [ChatEvent], error: (any Error)?, finished: Bool, usage: ChatUsage?) -> [String: Any] {
    var out: [String: Any] = ["events": events.map { encode($0) }, "finished": finished]
    if let error {
        let failure = FailureClassification(error)
        var e: [String: Any] = ["category": failure.category, "transient": failure.isTransient]
        if let consumed = failure.consumedUsage { e["consumedUsage"] = encode(consumed) }
        out["error"] = e
    } else {
        out["error"] = NSNull()
    }
    if let usage { out["usage"] = encode(usage) }
    return out
}

/// 与 AnthropicClient.stream 的处理相同：逐条交给解析器；流结束时没有 message_stop 算中断；错误带上已报告的用量。
func runAnthropic(_ lines: [String]) -> [String: Any] {
    var parser = AnthropicStreamParser()
    var events: [ChatEvent] = []
    do {
        do {
            for line in lines { events += try parser.consume(line) }
            guard parser.finished else { throw CloudError.network("响应流中断") }
        } catch let error as CloudError {
            throw error.attaching(parser.usage)
        }
        return outcome(events: events, error: nil, finished: true, usage: parser.usage)
    } catch {
        return outcome(events: events, error: error, finished: parser.finished, usage: parser.usage)
    }
}

/// 与 OpenAIClient.stream 的处理相同：逐条交给解析器，响应体读完之后调用 finish。
func runOpenAI(_ lines: [String]) -> [String: Any] {
    var parser = OpenAIStreamParser()
    var events: [ChatEvent] = []
    do {
        for line in lines { events += try parser.consume(line) }
        events += try parser.finish()
        return outcome(events: events, error: nil, finished: true, usage: nil)
    } catch {
        return outcome(events: events, error: error, finished: false, usage: nil)
    }
}

/// 与 ChatGPTPlanClient.stream 的处理相同：没有 response.completed 就结束算中断。
func runResponses(_ lines: [String]) -> [String: Any] {
    var parser = ResponsesStreamParser()
    var events: [ChatEvent] = []
    do {
        for line in lines { events += try parser.consume(line) }
        guard parser.finished else { throw CloudError.network("响应流在 response.completed 之前结束") }
        return outcome(events: events, error: nil, finished: true, usage: nil)
    } catch {
        return outcome(events: events, error: error, finished: parser.finished, usage: nil)
    }
}

struct StreamCase {
    var name: String
    var provider: String
    var lines: [String]
}

let anthropicFull = [
    #"{"type":"message_start","message":{"usage":{"input_tokens":20,"cache_read_input_tokens":300,"cache_creation_input_tokens":5}}}"#,
    #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#,
    #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"想"}}"#,
    #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"一想"}}"#,
    #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig123"}}"#,
    #"{"type":"content_block_stop","index":0}"#,
    #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
    #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"我查"}}"#,
    #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"一下。"}}"#,
    #"{"type":"content_block_stop","index":1}"#,
    #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"search_memory","input":{}}}"#,
    #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"que"}}"#,
    #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"ry\":\"论文\"}"}}"#,
    #"{"type":"content_block_stop","index":2}"#,
    #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}"#,
    #"{"type":"message_stop"}"#,
]

func anthropicTool(_ partials: [String], id: String = "toolu_9", name: String = "upsert_activity") -> [String] {
    var lines = [
        #"{"type":"message_start","message":{"usage":{"input_tokens":7,"output_tokens":1}}}"#,
        json(["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": id, "name": name, "input": [String: Any]()]] as [String: Any]),
    ]
    for partial in partials {
        lines.append(json(["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": partial]] as [String: Any]))
    }
    lines += [
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":9}}"#,
        #"{"type":"message_stop"}"#,
    ]
    return lines
}

func openAITool(_ fragments: [String], id: String? = "call_9", name: String? = "upsert_activity", finish: Bool = true) -> [String] {
    var lines: [String] = []
    for (i, fragment) in fragments.enumerated() {
        var call: [String: Any] = ["index": 0, "function": ["arguments": fragment]]
        if i == 0 {
            var function: [String: Any] = ["arguments": fragment]
            if let name { function["name"] = name }
            call = ["index": 0, "type": "function", "function": function]
            if let id { call["id"] = id }
        }
        lines.append(json(["choices": [["delta": ["tool_calls": [call]]]]] as [String: Any]))
    }
    if finish {
        lines.append(#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#)
        lines.append("[DONE]")
    }
    return lines
}

/// 工具参数的各种写法：规范化之后的字符串进入对话历史，Go 必须得到同样的字节。
let argumentVariants: [(String, [String])] = [
    ("simple", [#"{"title":"写论文"}"#]),
    ("split mid-escape", [#"{"title":"a\"#, #"nb","n":1}"#]),
    ("empty", []),
    ("empty object", ["{}"]),
    ("key order", [#"{"title":"t","id":"x","evidence_ids":["b","a"],"Evidence":1,"evidence":2,"end_time":"e","endtime":"f","a10":1,"a9":2,"a_b":3,"ab":4,"_x":5,"0":6}"#]),
    ("numbers", [#"{"int":5,"float":0.1,"whole":5.0,"exp":1e2,"neg":-3,"negf":-0.25,"big":9007199254740993,"small":1e-7,"large":1.5e20,"zero":0,"negzero":-0.0}"#]),
    ("nested", [#"{"a":{"c":[1,{"z":null,"y":true,"x":false}],"b":"v"},"list":[[],{}]}"#]),
    ("slashes and unicode", [#"{"url":"https://example.test/a/b","text":"é 😀 汉字   </x> & \u0000\u001f\u007f"}"#]),
    ("escapes", [#"{"s":"quote \" backslash \\ tab \t newline \n cr \r bs \b ff \f"}"#]),
    ("not json", ["{\"title\":"]),
    ("array instead of object", ["[1,2,3]"]),
    ("string instead of object", ["\"x\""]),
    ("whitespace", ["  { \"a\" : 1 ,\n \"b\" : [ 1 , 2 ] }  "]),
]

var streamCases: [StreamCase] = [
    StreamCase(name: "anthropic: thinking, text and a tool call", provider: "anthropic", lines: anthropicFull),
    StreamCase(name: "anthropic: text only", provider: "anthropic", lines: [
        #"{"type":"message_start","message":{"usage":{"input_tokens":3,"output_tokens":1}}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"好"}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":""}}"#,
        #"{"type":"ping"}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}"#,
        #"{"type":"message_stop"}"#,
    ]),
    StreamCase(name: "anthropic: nothing but message_stop", provider: "anthropic", lines: [#"{"type":"message_stop"}"#]),
    StreamCase(name: "anthropic: empty stream", provider: "anthropic", lines: []),
    StreamCase(name: "anthropic: cut after a partial tool call", provider: "anthropic", lines: [
        #"{"type":"message_start","message":{"usage":{"input_tokens":20,"cache_read_input_tokens":300,"cache_creation_input_tokens":5,"output_tokens":1}}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"我先"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"upsert_activity","input":{}}}"#,
        #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"title\":\"写"}}"#,
    ]),
    StreamCase(name: "anthropic: cut before any usage", provider: "anthropic", lines: [
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"半"}}"#,
    ]),
    StreamCase(name: "anthropic: refusal", provider: "anthropic", lines: [
        #"{"type":"message_start","message":{"usage":{"input_tokens":9}}}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"refusal"}}"#, #"{"type":"message_stop"}"#,
    ]),
    StreamCase(name: "anthropic: max_tokens", provider: "anthropic", lines: [
        #"{"type":"message_start","message":{"usage":{"input_tokens":9}}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"截"}}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":4096}}"#, #"{"type":"message_stop"}"#,
    ]),
    StreamCase(name: "anthropic: text delta for a block that never started", provider: "anthropic", lines: [
        #"{"type":"content_block_delta","index":3,"delta":{"type":"text_delta","text":"孤"}}"#,
        #"{"type":"content_block_stop","index":3}"#,
        #"{"type":"message_stop"}"#,
    ]),
    StreamCase(name: "anthropic: blocks arriving out of order and a server tool block", provider: "anthropic", lines: [
        #"{"type":"content_block_start","index":2,"content_block":{"type":"text","text":"后"}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"redacted_thinking","data":"b3BhcXVl"}}"#,
        #"{"type":"content_block_start","index":1,"content_block":{"type":"server_tool_use","id":"srv_1","name":"web_search","input":{}}}"#,
        #"{"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"面"}}"#,
        #"{"type":"message_delta","delta":{},"usage":{"input_tokens":4,"output_tokens":2,"cache_read_input_tokens":1}}"#,
        #"{"type":"message_stop"}"#,
    ]),
    StreamCase(name: "anthropic: usage with fractional and missing fields", provider: "anthropic", lines: [
        #"{"type":"message_start","message":{"usage":{"input_tokens":10.0,"cache_creation_input_tokens":2,"output_tokens":"x"}}}"#,
        #"{"type":"message_delta","delta":{"stop_reason":null},"usage":{"output_tokens":3,"cache_read_input_tokens":6}}"#,
        #"{"type":"message_stop"}"#,
    ]),
    StreamCase(name: "anthropic: malformed lines are skipped", provider: "anthropic", lines: [
        "not json", "[1,2]", #"{"no_type":1}"#, #"{"type":5}"#, #"{"type":"content_block_start","index":"0","content_block":{"type":"text"}}"#,
        #"{"type":"content_block_start","index":0}"#, #"{"type":"content_block_delta","index":0}"#,
        #"{"type":"message_stop"}"#,
    ]),
    StreamCase(name: "anthropic: two tool calls", provider: "anthropic", lines: [
        #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"a","input":{}}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"x\":1}"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","name":"b"}}"#,
        #"{"type":"content_block_stop","index":1}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}"#,
        #"{"type":"message_stop"}"#,
    ]),
]
for type in ["overloaded_error", "rate_limit_error", "api_error", "invalid_request_error", "authentication_error", ""] {
    streamCases.append(StreamCase(name: "anthropic: error event \(type.isEmpty ? "without a type" : type)", provider: "anthropic", lines: [
        #"{"type":"message_start","message":{"usage":{"input_tokens":11,"output_tokens":1}}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"半"}}"#,
        json(["type": "error", "error": ["type": type, "message": "m"]] as [String: Any]),
    ]))
}
streamCases.append(StreamCase(name: "anthropic: error event before any usage", provider: "anthropic", lines: [
    #"{"type":"error","error":{"type":"overloaded_error","message":"m"}}"#,
]))
for (label, partials) in argumentVariants {
    streamCases.append(StreamCase(name: "anthropic: tool arguments, \(label)", provider: "anthropic", lines: anthropicTool(partials)))
    streamCases.append(StreamCase(name: "openai: tool arguments, \(label)", provider: "openai", lines: openAITool(partials.isEmpty ? [""] : partials)))
}

streamCases += [
    StreamCase(name: "openai: text and a tool call split across chunks", provider: "openai", lines: [
        #"{"choices":[{"delta":{"role":"assistant","content":"好"}}]}"#,
        #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"get_timeline","arguments":"{\"da"}}]}}]}"#,
        #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"te\":\"today\"}"}}]}}]}"#,
        #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        #"{"choices":[],"usage":{"prompt_tokens":50,"completion_tokens":7,"prompt_tokens_details":{"cached_tokens":32}}}"#,
        "[DONE]",
    ]),
    StreamCase(name: "openai: text only with finish_reason, no [DONE]", provider: "openai", lines: [
        #"{"choices":[{"delta":{"content":"好"},"finish_reason":"stop"}]}"#,
    ]),
    StreamCase(name: "openai: [DONE] without finish_reason", provider: "openai", lines: [
        #"{"choices":[{"delta":{"content":"好"}}]}"#, "[DONE]",
    ]),
    StreamCase(name: "openai: cut after a partial tool call", provider: "openai", lines: [
        #"{"choices":[{"delta":{"role":"assistant","content":"好"}}]}"#,
        #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"upsert_activity","arguments":"{\"ti"}}]}}]}"#,
    ]),
    StreamCase(name: "openai: cut after complete-looking arguments", provider: "openai", lines: openAITool([#"{"title":"完整"}"#], finish: false)),
    StreamCase(name: "openai: empty stream", provider: "openai", lines: []),
    StreamCase(name: "openai: only [DONE]", provider: "openai", lines: ["[DONE]"]),
    StreamCase(name: "openai: only a usage chunk", provider: "openai", lines: [
        #"{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":0}}"#, "[DONE]",
    ]),
    StreamCase(name: "openai: truncated", provider: "openai", lines: [
        #"{"choices":[{"delta":{"content":"a"},"finish_reason":"length"}]}"#, "[DONE]",
    ]),
    StreamCase(name: "openai: refusal", provider: "openai", lines: [
        #"{"choices":[{"delta":{"refusal":"no"}}]}"#, #"{"choices":[{"delta":{"refusal":" way"},"finish_reason":"stop"}]}"#, "[DONE]",
    ]),
    StreamCase(name: "openai: error chunk", provider: "openai", lines: [
        #"{"choices":[{"delta":{"content":"半"}}]}"#, #"{"error":{"message":"The server had an error","type":"server_error"}}"#,
    ]),
    StreamCase(name: "openai: several tool calls, indexes out of order, one without id, one without name", provider: "openai", lines: [
        #"{"choices":[{"delta":{"tool_calls":[{"index":2,"id":"c2","function":{"name":"b","arguments":"{}"}},{"index":0,"function":{"name":"a","arguments":"{\"x\""}}]}}]}"#,
        #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"","function":{"arguments":":1}"}},{"index":1,"id":"c1","function":{"arguments":"{\"lost\":true}"}}]}}]}"#,
        #"{"choices":[{"delta":{"tool_calls":[{"function":{"name":"_more","arguments":""}}]},"finish_reason":"tool_calls"}]}"#,
        "[DONE]",
    ]),
    StreamCase(name: "openai: usage updated across chunks, null content, extra choices", provider: "openai", lines: [
        #"{"choices":[{"delta":{"content":null}},{"delta":{"content":"ignored"}}],"usage":null}"#,
        #"{"choices":[{"delta":{"content":"a"}}],"usage":{"prompt_tokens":3}}"#,
        #"{"choices":[{"delta":{"content":"b"},"finish_reason":null}],"usage":{"completion_tokens":2,"prompt_tokens_details":{}}}"#,
        #"{"choices":[{"finish_reason":"stop"}]}"#,
        #"{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":4,"prompt_tokens_details":{"cached_tokens":8}}}"#,
    ]),
    StreamCase(name: "openai: malformed lines are skipped", provider: "openai", lines: [
        "not json", "[]", #"{"choices":"x"}"#, #"{"choices":[1]}"#, #"{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}"#,
    ]),

    StreamCase(name: "responses: text deltas, a function call and completion", provider: "responses", lines: [
        #"{"type":"response.created","response":{"id":"r1"}}"#,
        #"{"type":"response.output_text.delta","delta":"Hi"}"#,
        #"{"type":"response.output_text.delta","delta":""}"#,
        #"{"type":"response.output_item.done","item":{"type":"message","content":[]}}"#,
        #"{"type":"response.output_item.done","item":{"type":"function_call","call_id":"c1","name":"get_memory","arguments":"{\"category\":\"work\"}"}}"#,
        #"{"type":"response.completed","response":{"usage":{"input_tokens":9,"output_tokens":3,"input_tokens_details":{"cached_tokens":4}}}}"#,
    ]),
    StreamCase(name: "responses: full text only in the completed event", provider: "responses", lines: [
        #"{"type":"response.completed","response":{"output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"全"},{"type":"refusal","refusal":"x"},{"type":"output_text","text":"文"}]}],"usage":{"input_tokens":2,"output_tokens":2}}}"#,
    ]),
    StreamCase(name: "responses: completed without usage or output", provider: "responses", lines: [#"{"type":"response.completed"}"#]),
    StreamCase(name: "responses: function call falling back to the item id, empty and broken arguments", provider: "responses", lines: [
        #"{"type":"response.output_item.done","item":{"type":"function_call","id":"fc_1","name":"a","arguments":""}}"#,
        #"{"type":"response.output_item.done","item":{"type":"function_call","name":"b"}}"#,
        #"{"type":"response.output_item.done","item":{"type":"function_call","call_id":"c3","id":"fc_3","name":"c","arguments":"{\"k\":"}}"#,
        #"{"type":"response.output_item.done","item":{"type":"function_call","call_id":"c4","name":"d","arguments":"{\"b\":1,\"a\":\"x/y\"}"}}"#,
        #"{"type":"response.completed","response":{"usage":{"input_tokens":1,"output_tokens":1}}}"#,
    ]),
    StreamCase(name: "responses: cut before completion", provider: "responses", lines: [
        #"{"type":"response.output_text.delta","delta":"x"}"#,
    ]),
    StreamCase(name: "responses: [DONE] is ignored", provider: "responses", lines: ["[DONE]"]),
    StreamCase(name: "responses: incomplete", provider: "responses", lines: [
        #"{"type":"response.output_text.delta","delta":"x"}"#, #"{"type":"response.incomplete","response":{}}"#,
    ]),
]
for code in [
    "subscription_sharing_usage_limit_exceeded", "subscription_sharing_user_not_eligible", "subscription_sharing_invalid_user",
    "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable", "subscription_sharing_unsupported_capability",
    "subscription_sharing_route_not_supported", "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context",
    "server_error", "something_else", "",
] {
    let label = code.isEmpty ? "no code" : code
    streamCases.append(StreamCase(name: "responses: failed with \(label)", provider: "responses", lines: [
        #"{"type":"response.output_text.delta","delta":"{"}"#,
        json(["type": "response.failed", "response": ["error": ["code": code, "message": "m"]]] as [String: Any]),
    ]))
    streamCases.append(StreamCase(name: "responses: error event with \(label)", provider: "responses", lines: [
        json(["type": "error", "code": code, "message": "m"] as [String: Any]),
    ]))
    streamCases.append(StreamCase(name: "responses: nested error event with \(label)", provider: "responses", lines: [
        json(["type": "error", "error": ["code": code, "message": "m"]] as [String: Any]),
    ]))
}

write("streams.jsonl", streamCases.map { c in
    let out: [String: Any]
    switch c.provider {
    case "anthropic": out = runAnthropic(c.lines)
    case "openai": out = runOpenAI(c.lines)
    default: out = runResponses(c.lines)
    }
    return json(["name": c.name, "provider": c.provider, "in": c.lines, "out": out] as [String: Any])
})

// MARK: - HTTP 状态码与 Retry-After

var statusLines: [String] = []
for status in [400, 401, 403, 404, 408, 409, 413, 422, 429, 500, 502, 503, 504, 529, 599, 302, 600] {
    for body in ["", "{}", #"{"error":{"message":"no"}}"#, #"{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"limit"}}"#, #"{"detail":"d"}"#] {
        let standard = FailureClassification(HTTPTransport.standardError(status: status, data: Data(body.utf8)))
        let plan = FailureClassification(ChatGPTPlanClient.mapError(status: status, data: Data(body.utf8)))
        statusLines.append(json([
            "in": ["status": status, "body": body],
            "out": [
                "standard": ["category": standard.category, "transient": standard.isTransient],
                "chatgpt": ["category": plan.category, "transient": plan.isTransient],
            ],
        ] as [String: Any]))
    }
}
write("status.jsonl", statusLines)

let now = Date(timeIntervalSince1970: 1_797_328_800) // 2026-12-15 10:00:00 UTC
var retryLines: [String] = []
for header in [
    "7", "0", " 12 ", "1.5", ".5", "5.", "1.2.3", "-1", "+3", "1e3", "abc", "", "  ", "inf", "nan", "007", "86400",
    "Tue, 15 Dec 2026 10:00:30 GMT", "Tue, 15 Dec 2026 09:59:00 GMT", "Tuesday, 15-Dec-26 10:01:00 GMT",
    "Tue Dec 15 10:00:45 2026", "Tue, 15 Dec 2026 10:00:30", "2026-12-15T10:00:30Z",
] {
    let seconds = RetryAfter.seconds(from: header, now: now)
    retryLines.append(json(["in": header, "out": seconds.map { $0 as Any } ?? NSNull()] as [String: Any]))
}
write("retry-after.jsonl", retryLines)

// MARK: - 推理服务的线上格式（InferenceWire）

func wireJSON<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try! encoder.encode(value), as: UTF8.self)
}

var wireLines: [String] = []
// 对话请求：Swift 编码出的 `POST /v1/chat` 请求体（字符串形式，原样保留）。
for (index, c) in bodyCases.enumerated() {
    var request = c.request
    if index % 7 == 3 {
        // 带感知哈希的图片（含 64 位无符号整数的最大值）。
        request.messages.append(.user("带哈希的图", images: [ChatImage(jpeg: Data([1, 2, 3]), perceptualHash: UInt64.max), jpegB]))
    }
    let call = InferenceWire.ChatCall(
        model: "mlx-community/test-model", priority: index % 2 == 0 ? .background : .interactive, request: InferenceWire.Request(request)
    )
    var input = encode(request)
    input["hashes"] = request.messages.map { $0.images.map { $0.perceptualHash.map { String($0) } ?? "" } }
    wireLines.append(json([
        "kind": "chat", "name": c.name, "request": input,
        "priority": index % 2 == 0 ? "background" : "interactive", "wire": wireJSON(call),
    ] as [String: Any]))
}
// 事件：Swift 编码出的每一行，与它对应的 ChatEvent。
let wireEvents: [ChatEvent] = [
    .text("he"), .text("换行\n与 \"引号\" / 斜杠"), .text(""),
    .toolCall(ChatToolCall(id: "call_1", name: "search", argumentsJSON: #"{"q":"x"}"#)),
    .toolCall(ChatToolCall(id: "", name: "search", argumentsJSON: "")),
    .providerState("opaque"), .finished(ChatUsage(inputTokens: 12, outputTokens: 2, cachedInputTokens: 7)), .finished(ChatUsage()),
]
for event in wireEvents {
    wireLines.append(json(["kind": "event", "event": encode(event), "wire": wireJSON(InferenceWire.Event(event))] as [String: Any]))
}
// 其他请求体与响应体。
func other<T: Encodable>(_ name: String, _ value: T) {
    wireLines.append(json(["kind": "other", "name": name, "wire": wireJSON(value)] as [String: Any]))
}
other("reset", InferenceWire.ModelCall(model: "m/x"))
other("residency-resident", InferenceWire.ResidencyCall(model: "m/x", idleUnloadSeconds: nil, warmUp: true))
other("residency-idle", InferenceWire.ResidencyCall(model: "m/x", idleUnloadSeconds: 90, warmUp: false))
other("embed-default", InferenceWire.EmbedCall(model: nil, texts: ["ab", "汉字"], kind: "query"))
other("embed-model", InferenceWire.EmbedCall(model: "m/e", texts: [], kind: "passage"))
other("embed-response", InferenceWire.EmbedResponse(identifier: "fake:embedder", vectors: [[2, 1, 0.5], []]))
other("error", InferenceWire.ErrorResponse(error: .init(code: InferenceWire.ErrorCode.modelNotInstalled, message: "missing/model")))
other("error-event", InferenceWire.Event(type: "error", code: InferenceWire.ErrorCode.generationFailed, message: "boom"))
other("models", InferenceWire.ModelsResponse(models: [
    InferenceWire.ModelInfo(tag: "test/model", identifier: "mlx:model", kind: "chat", displayName: "Test", diskGB: 1, memoryGB: 2, verified: true, installed: true, loaded: false),
    InferenceWire.ModelInfo(tag: "test/embed", identifier: "mlx:embed", kind: "embedding", displayName: "E", diskGB: nil, memoryGB: nil, verified: nil, installed: false, loaded: nil),
]))
other("health", InferenceWire.Health(
    status: "ok", wireVersion: InferenceWire.version, backend: "mlx", gateBusy: true, activeRequests: 2, uptimeSeconds: 12.5,
    interactiveRecentlyActive: true, interactiveWindowSeconds: 30
))
other("health-old", InferenceWire.Health(
    status: "ok", wireVersion: InferenceWire.version, backend: "mlx", gateBusy: false, activeRequests: 0, uptimeSeconds: 1
))
write("inference-wire.jsonl", wireLines)

// MARK: - Sign in with ChatGPT（SIWC）

let siwc = SIWCEndpoints()
struct AuthorizeCase {
    var clientId: String?
    var idTokenHint: String?
    var loginHint: String?
    var redirectURI = "http://127.0.0.1:1455/auth/callback"
    var state = "st-_~.A/b+c d"
    var nonce = "nonce-1"
    var challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
}
func authorize(_ c: AuthorizeCase) -> [String: Any] {
    let url = siwc.authorizeURL(.init(
        clientId: c.clientId, hostId: "urn:uuid:0f8fad5b-d9cb-469f-a165-70867728950e", redirectURI: c.redirectURI,
        state: c.state, nonce: c.nonce, codeChallenge: c.challenge, idTokenHint: c.idTokenHint, loginHint: c.loginHint
    ))
    var input: [String: Any] = ["redirectURI": c.redirectURI, "state": c.state, "nonce": c.nonce, "challenge": c.challenge]
    if let id = c.clientId { input["clientId"] = id }
    if let hint = c.idTokenHint { input["idTokenHint"] = hint }
    if let hint = c.loginHint { input["loginHint"] = hint }
    // URLComponents 解出来的参数（名称与值），按出现的顺序。
    let items = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { [$0.name, $0.value ?? ""] }
    return ["in": input, "url": url.absoluteString, "query": items]
}

let formFields = [
    "grant_type": "authorization_code", "client_id": "oaiapp_test", "code": "a b+c/d=e&f?g#h%i",
    "code_verifier": "v-._~", "redirect_uri": "http://127.0.0.1:1455/auth/callback", "resource": "https://api.openai.com/v1",
    "unicode": "汉字 é",
]

let isoEncoder = JSONEncoder()
isoEncoder.dateEncodingStrategy = .iso8601
isoEncoder.outputFormatting = [.sortedKeys]
let sampleCredential = ChatGPTCredential(
    email: "test@example.com", subject: "user-123", clientId: "oaiapp_test", hostId: "urn:uuid:host",
    idToken: "id.token.value", accessToken: "access-1", refreshToken: "refresh-1",
    expiresAt: Date(timeIntervalSince1970: 1_797_332_400), scopes: ["openid", "chatgpt.tokens.use.direct"],
    savedAt: Date(timeIntervalSince1970: 1_797_328_800.75), welcomed: true
)
var noEmail = sampleCredential
noEmail.email = nil
noEmail.welcomed = false

var tokenErrors: [[String: Any]] = []
for status in [400, 401, 403, 429, 500, 503] {
    for body in [
        "", "{}", #"{"error":"invalid_grant"}"#, #"{"error":"refresh_token_reused"}"#, #"{"error":{"code":"token_expired"}}"#,
        #"{"error":"invalid_client"}"#, #"{"error":"slow_down"}"#, #"{"error":{"message":"no code"}}"#,
        #"{"error":"invalid_refresh_token"}"#, #"{"error":"refresh_token_expired"}"#, #"{"error":"refresh_token_invalidated"}"#,
    ] {
        let failure = FailureClassification(SIWCEndpoints.tokenError(status: status, data: Data(body.utf8)))
        tokenErrors.append(["status": status, "body": body, "category": failure.category, "transient": failure.isTransient])
    }
}

write("siwc.json", [json([
    "pkce": ["verifier": "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", "challenge": PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")],
    "authorize": [
        authorize(AuthorizeCase()),
        authorize(AuthorizeCase(clientId: "oaiapp_x", idTokenHint: "old.id.token", loginHint: "a+b@example.com")),
        authorize(AuthorizeCase(clientId: "oaiapp_x")),
    ],
    "form": ["fields": formFields, "body": String(decoding: SIWCEndpoints.formBody(formFields), as: UTF8.self)],
    "credentials": [
        String(decoding: try! isoEncoder.encode(sampleCredential), as: UTF8.self),
        String(decoding: try! isoEncoder.encode(noEmail), as: UTF8.self),
    ],
    "tokenErrors": tokenErrors,
    "configuration": [
        "issuer": SIWCConfiguration().issuer, "authorizeURL": SIWCConfiguration().authorizeURL.absoluteString,
        "tokenURL": SIWCConfiguration().tokenURL.absoluteString,
        "openIDConfigurationURL": SIWCConfiguration().openIDConfigurationURL.absoluteString,
        "resource": SIWCConfiguration().resource, "apiBase": SIWCConfiguration().apiBase.absoluteString,
        "scopes": SIWCConfiguration().scopes, "planScope": SIWCConfiguration().planScope,
        "dynamicClientID": SIWCConfiguration().dynamicClientID, "appName": SIWCConfiguration().appName,
        "callbackPath": SIWCConfiguration().callbackPath, "preferredPort": Int(SIWCConfiguration().preferredPort),
        "manageUsageURL": SIWCConfiguration().manageUsageURL.absoluteString,
        "credentialName": ChatGPTSession.credentialName, "hostIdName": ChatGPTSession.hostIdName,
    ] as [String: Any],
] as [String: Any])])

// MARK: - 模型配置（ConsolidationModelConfiguration）的容错解码

func describe(_ c: ConsolidationModelConfiguration) -> [String: Any] {
    [
        "mode": c.mode.rawValue, "provider": c.provider.rawValue, "anthropicModel": c.anthropicModel,
        "anthropicEffort": c.anthropicEffort, "openaiModel": c.openaiModel, "openaiReasoningEffort": c.openaiReasoningEffort,
        "openaiBaseURL": c.openaiBaseURL, "chatgptModel": c.chatgptModel, "chatgptReasoningEffort": c.chatgptReasoningEffort,
        "claudeCodeModel": c.claudeCodeModel, "claudeCodePath": c.claudeCodePath,
    ]
}

/// API Key 模式下 `apiKeyClient` 构造出的客户端。
func describeClient(_ c: ConsolidationModelConfiguration) -> [String: Any] {
    let client = c.apiKeyClient(apiKey: "k")
    if let anthropic = client as? AnthropicClient {
        return ["identifier": anthropic.identifier, "model": anthropic.model, "effort": anthropic.effort ?? "", "baseURL": anthropic.baseURL.absoluteString]
    }
    if let openai = client as? OpenAIClient {
        return ["identifier": openai.identifier, "model": openai.model, "effort": openai.reasoningEffort ?? "", "baseURL": openai.baseURL.absoluteString]
    }
    return [:]
}

let configInputs = [
    "{}",
    #"{"mode":"local"}"#, #"{"mode":"apiKey"}"#, #"{"mode":"chatgptPlan"}"#, #"{"mode":"claudeCode"}"#,
    #"{"mode":"cloud"}"#, #"{"mode":"something-else"}"#, #"{"mode":7}"#, #"{"mode":null}"#,
    #"{"mode":"apiKey","provider":"openai","openaiModel":" gpt-test ","openaiReasoningEffort":"high","openaiBaseURL":" https://example.test/v1 "}"#,
    #"{"mode":"apiKey","provider":"openai","openaiModel":"m","openaiBaseURL":""}"#,
    #"{"mode":"apiKey","provider":"openai","openaiModel":"m","openaiBaseURL":"not a url"}"#,
    #"{"mode":"apiKey","provider":"anthropic","anthropicModel":" claude-opus-5-5 ","anthropicEffort":""}"#,
    #"{"mode":"apiKey","provider":"anthropic","anthropicEffort":"max"}"#,
    #"{"mode":"apiKey","provider":"mistral"}"#, #"{"mode":"apiKey","provider":3}"#,
    #"{"anthropicModel":5,"openaiModel":"kept","chatgptReasoningEffort":""}"#,
    #"{"mode":"chatgptPlan","chatgptModel":"gpt-plan","chatgptReasoningEffort":"medium"}"#,
    #"{"mode":"claudeCode","claudeCodeModel":"opus","claudeCodePath":"~/bin/claude"}"#,
    #"{"unknownField":true,"mode":"apiKey"}"#,
]
write("model-config.jsonl", configInputs.map { text in
    let decoded = try! JSONDecoder().decode(ConsolidationModelConfiguration.self, from: Data(text.utf8))
    let reencoded = String(decoding: try! { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return try e.encode(decoded) }(), as: UTF8.self)
    return json(["in": text, "out": ["config": describe(decoded), "isCloud": decoded.mode.isCloud, "client": describeClient(decoded), "encoded": reencoded]] as [String: Any])
})
