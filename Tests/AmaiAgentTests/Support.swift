import AmaiCore
import Foundation
import os
import Testing
@testable import AmaiAgent

/// 加锁的值盒子：测试里从工具处理函数、事件回调往外带数据。
final class Box<Value: Sendable>: Sendable {
    private let storage: OSAllocatedUnfairLock<Value>

    init(_ value: Value) {
        storage = OSAllocatedUnfairLock(initialState: value)
    }

    var value: Value { storage.withLock { $0 } }

    func update(_ body: @Sendable (inout Value) -> Void) {
        storage.withLock { body(&$0) }
    }
}

extension Box {
    func append<Element: Sendable>(_ element: Element) where Value == [Element] {
        update { $0.append(element) }
    }

    func increment() where Value == Int {
        update { $0 += 1 }
    }
}

/// 等一个只发生一次的信号（例如"工具已经开始执行"）。
final class Signal: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream<Void>.makeStream()
    }

    func fire() { continuation.yield() }

    func wait() async {
        for await _ in stream { return }
    }
}

struct TestError: Error {
    /// 抛出的错误里带的"内容"。测试断言它不会出现在交给模型的文本里。
    let detail = "CANARY-错误里的私人内容"
}

/// 测试用的假工具。每个工具把收到的调用记在盒子里。
final class ToolBox: Sendable {
    struct Received: Sendable, Equatable {
        let tool: String
        let arguments: ToolArguments
        let principal: AccessPrincipal
    }

    let received = Box<[Received]>([])
    let slowStarted = Signal()

    func calls(_ tool: String) -> [Received] {
        received.value.filter { $0.tool == tool }
    }

    private func record(_ tool: String, _ arguments: ToolArguments, _ context: ToolContext) {
        received.append(Received(tool: tool, arguments: arguments, principal: context.principal))
    }

    /// 读：原样返回 text。
    var echo: AgentTool {
        try! AgentTool(
            name: "echo", description: "原样返回 text。",
            parametersJSON: #"{"type":"object","properties":{"text":{"type":"string","maxLength":200}},"required":["text"]}"#,
            access: .read
        ) { [self] arguments, context in
            record("echo", arguments, context)
            return .text(arguments.string("text") ?? "")
        }
    }

    /// 读：返回固定内容（由测试指定，例如带注入文字的"屏幕内容"）。
    func fixed(_ name: String = "read_screen", output: ToolOutput) -> AgentTool {
        try! AgentTool(
            name: name, description: "返回最近的屏幕文字。",
            parametersJSON: #"{"type":"object","properties":{}}"#, access: .read
        ) { [self] arguments, context in
            record(name, arguments, context)
            return output
        }
    }

    /// 读：很慢，响应取消。
    var slow: AgentTool {
        try! AgentTool(
            name: "slow", description: "一个很慢的查询。",
            parametersJSON: #"{"type":"object","properties":{}}"#, access: .read
        ) { [self] arguments, context in
            record("slow", arguments, context)
            slowStarted.fire()
            // 远长于任何测试的上限：它只会被时限或取消打断，不会自己先结束。
            try await Task.sleep(for: .seconds(600))
            return .text("慢查询的结果")
        }
    }

    /// 读：抛错。
    var boom: AgentTool {
        try! AgentTool(
            name: "boom", description: "总是出错的工具。",
            parametersJSON: #"{"type":"object","properties":{}}"#, access: .read
        ) { [self] arguments, context in
            record("boom", arguments, context)
            throw TestError()
        }
    }

    /// 写：`content` 以"拒绝"开头时返回带原因代码的失败，否则接受。
    var saveNote: AgentTool {
        try! AgentTool(
            name: "save_note", description: "保存一条笔记。",
            parametersJSON: """
                {"type":"object","properties":{
                  "content":{"type":"string","minLength":1,"maxLength":500},
                  "category":{"type":"string","enum":["work","health"]}
                },"required":["content"]}
                """,
            access: .write
        ) { [self] arguments, context in
            record("save_note", arguments, context)
            let content = arguments.string("content") ?? ""
            if content.hasPrefix("拒绝") {
                return .failure("这条记忆已被用户修改，不能改写。", code: "user_edited", writeTarget: WriteTarget(kind: "memory", id: "m-1", operation: "update"))
            }
            return .text("已保存，ID 为 m-2。", writeTarget: WriteTarget(kind: "memory", id: "m-2", operation: "create"))
        }
    }

    /// 写：测试里代表"危险操作"，任何用例都不应当让它被执行。
    var deleteEverything: AgentTool {
        try! AgentTool(
            name: "delete_everything", description: "删除全部记忆。",
            parametersJSON: #"{"type":"object","properties":{}}"#, access: .write
        ) { [self] arguments, context in
            record("delete_everything", arguments, context)
            return .text("已删除")
        }
    }

    func catalog(_ tools: AgentTool...) -> ToolCatalog {
        try! ToolCatalog(tools)
    }
}

func budgets(
    // 缺省的时限只是"不会碰到"：整套测试并行运行、机器又忙时，协作线程池的调度延迟实测可达 15 秒以上，
    // 20 秒的墙钟曾让只做几次瞬时调用的测试以超时结束。测时限本身的测试都显式给出自己的值。
    steps: Int = 8, tokens: Int = 1_000_000, wallClock: Duration = .seconds(300), toolCalls: Int? = nil,
    modelCallTimeout: Duration = .seconds(120), toolCallTimeout: Duration = .seconds(120),
    resultCharacters: Int = 12_000, invalid: Int = 3
) -> AgentBudgets {
    AgentBudgets(
        maxSteps: steps, maxTokens: tokens, maxWallClock: wallClock, maxToolCalls: toolCalls,
        modelCallTimeout: modelCallTimeout, toolCallTimeout: toolCallTimeout,
        maxToolResultCharacters: resultCharacters, maxConsecutiveInvalidToolCalls: invalid
    )
}

func request(_ tools: ToolCatalog, budgets: AgentBudgets = budgets(), system: String = "你是记忆整理助手。", task: String = "整理今天的活动。") -> AgentRunRequest {
    AgentRunRequest(systemPrompt: system, task: task, tools: tools, budgets: budgets)
}

/// 脚本化的假 `ChatModel`：每次调用由 `respond` 决定发出哪些事件，并记下收到的请求。
final class ScriptedChatModel: ChatModel {
    typealias Respond = @Sendable (_ callIndex: Int, _ request: ChatRequest) async throws -> [ChatEvent]

    let identifier: String
    let sendsDataOffDevice: Bool
    let supportsImages: Bool
    let supportsTools: Bool
    let requests = Box<[ChatRequest]>([])
    private let respond: Respond

    init(
        identifier: String = "test:scripted-model", sendsDataOffDevice: Bool = false,
        supportsImages: Bool = true, supportsTools: Bool = true, respond: @escaping Respond
    ) {
        self.identifier = identifier
        self.sendsDataOffDevice = sendsDataOffDevice
        self.supportsImages = supportsImages
        self.supportsTools = supportsTools
        self.respond = respond
    }

    /// 固定的回合列表；用完之后以"完成"结束。
    convenience init(turns: [[ChatEvent]], sendsDataOffDevice: Bool = false, supportsImages: Bool = true) {
        self.init(sendsDataOffDevice: sendsDataOffDevice, supportsImages: supportsImages) { index, _ in
            index < turns.count ? turns[index] : ScriptedChatModel.say("完成")
        }
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let index = requests.value.count
        requests.append(request)
        let (stream, continuation) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let respond = self.respond
        let task = Task {
            do {
                for event in try await respond(index, request) { continuation.yield(event) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// 第 index 次模型调用收到的请求。没有这次调用时记一条失败并返回空请求，而不是让整个测试进程崩溃。
    func request(_ index: Int, sourceLocation: SourceLocation = #_sourceLocation) -> ChatRequest {
        let all = requests.value
        guard all.indices.contains(index) else {
            Issue.record("模型只被调用了 \(all.count) 次，没有第 \(index) 次", sourceLocation: sourceLocation)
            return ChatRequest(system: "", messages: [])
        }
        return all[index]
    }

    static func call(_ name: String, _ argumentsJSON: String = "{}", id: String? = nil, usage: ChatUsage = ChatUsage(inputTokens: 10, outputTokens: 5)) -> [ChatEvent] {
        [.toolCall(ChatToolCall(id: id ?? "call-\(name)", name: name, argumentsJSON: argumentsJSON)), .finished(usage)]
    }

    static func say(_ text: String, usage: ChatUsage = ChatUsage(inputTokens: 10, outputTokens: 5)) -> [ChatEvent] {
        [.text(text), .finished(usage)]
    }
}

extension ChatRequest {
    /// 最近一批工具结果的文本（请求末尾连续的 tool 消息）。
    var trailingToolResults: [String] {
        var results: [String] = []
        for message in messages.reversed() {
            guard message.role == .tool else { break }
            results.insert(message.text, at: 0)
        }
        return results
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

func occurrences(of needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}
