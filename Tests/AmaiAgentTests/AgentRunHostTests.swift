import AmaiCore
import Foundation
import Testing
@testable import AmaiAgent

/// 直接驱动宿主的测试：模拟一个"不走原生循环"的执行器（例如之后的内部 MCP 入口）怎样使用它。
private func host(_ catalog: ToolCatalog, budgets: AgentBudgets = budgets(), offDevice: Bool = false, images: Bool = true, events: Box<[AgentEvent]>? = nil) -> AgentRunHost {
    let executor = ScriptedExecutor(sendsDataOffDevice: offDevice, supportsImageToolResults: images, actions: [])
    return AgentRunHost(request: request(catalog, budgets: budgets), executor: executor) { events?.append($0) }
}

@Suite("AgentRunHost")
struct AgentRunHostTests {
    /// 并发提交的工具调用（子进程类 Runtime 经 MCP 可能这样做）在宿主里排队，一次只执行一个。
    @Test func concurrentInvocationsAreSerialized() async throws {
        let running = Box(0)
        let maxRunning = Box(0)
        let tool = try AgentTool(
            name: "write", description: "写入。", parametersJSON: #"{"type":"object","properties":{}}"#, access: .write
        ) { _, _ in
            running.increment()
            let now = running.value
            maxRunning.update { $0 = max($0, now) }
            try await Task.sleep(for: .milliseconds(15))
            running.update { $0 -= 1 }
            return .text("ok")
        }
        let runHost = host(try ToolCatalog([tool]), budgets: budgets(toolCalls: 100))
        await withTaskGroup(of: ToolCallOutcome.self) { group in
            for index in 0..<8 {
                group.addTask { await runHost.invoke(id: "c\(index)", name: "write", argumentsJSON: "{}").outcome }
            }
            for await outcome in group { #expect(outcome == .ok) }
        }
        #expect(maxRunning.value == 1)
        let result = await runHost.finish(.completed)
        #expect(result.record.writesAccepted == 8)
        #expect(result.record.writes.map(\.sequence).sorted() == Array(1...8))
    }

    /// 宿主判定停止之后，执行器无法把结果改成 completed，之后的调用也不再执行。
    @Test func theHostsStopDecisionCannotBeOverriddenByTheExecutor() async {
        let box = ToolBox()
        let runHost = host(box.catalog(box.saveNote), budgets: budgets(toolCalls: 1))
        #expect(await runHost.invoke(id: "1", name: "save_note", argumentsJSON: #"{"content":"第一条"}"#).stop == nil)
        let second = await runHost.invoke(id: "2", name: "save_note", argumentsJSON: #"{"content":"第二条"}"#)
        #expect(second.outcome == .refused)
        #expect(second.stop == AgentStop(.maxSteps))
        #expect(second.text == "[工具 save_note · 未执行] 这次运行已经停止（达到步数上限），不再执行任何工具。")

        let result = await runHost.finish(.completed, summary: "假装正常结束")
        #expect(result.status == .maxSteps)
        #expect(box.calls("save_note").count == 1)
        // 被拒绝的写入也进审计。
        #expect(result.record.writes.map(\.rejectReason) == [nil, "refused"])
        #expect(result.record.refusedToolCalls == 1)
    }

    @Test func finishIsIdempotentAndCallsAfterItAreRefused() async {
        let box = ToolBox()
        let events = Box<[AgentEvent]>([])
        let runHost = host(box.catalog(box.saveNote), events: events)
        let first = await runHost.finish(.completed, summary: "完成")
        let second = await runHost.finish(.failed, failure: .executorError, summary: "另一种说法")
        #expect(first == second)
        #expect(first.status == .completed)
        #expect(events.value.filter { if case .finished = $0 { true } else { false } }.count == 1)

        let late = await runHost.invoke(id: "x", name: "save_note", argumentsJSON: #"{"content":"迟到的写入"}"#)
        #expect(late.outcome == .refused)
        #expect(box.calls("save_note").isEmpty)
        #expect(await runHost.beginStep() == AgentStop(.completed))
    }

    /// `cancel()` 可以从运行任务之外调用：正在执行的工具被打断，之后的调用被拒绝。
    @Test func cancelFromOutsideInterruptsTheRunningToolAndRefusesLaterCalls() async {
        let box = ToolBox()
        let runHost = host(box.catalog(box.slow, box.saveNote))
        async let slow = runHost.invoke(id: "1", name: "slow", argumentsJSON: "{}")
        await box.slowStarted.wait()
        runHost.cancel()
        let interrupted = await slow
        #expect(interrupted.outcome == .cancelled)
        #expect(interrupted.stop == AgentStop(.cancelled))

        let later = await runHost.invoke(id: "2", name: "save_note", argumentsJSON: #"{"content":"取消之后"}"#)
        #expect(later.outcome == .cancelled)
        #expect(box.calls("save_note").isEmpty)
        let result = await runHost.finish(.completed)
        #expect(result.status == .cancelled)
        #expect(result.record.writes == [AgentWriteAudit(sequence: 2, tool: "save_note", accepted: false, rejectReason: "cancelled", target: nil)])
    }

    /// 不响应取消的工具不能拖住运行：宿主到时限（写入类工具再加一段有上限的等待）就返回，不等它跑完。
    @Test func aToolThatIgnoresCancellationCannotHoldTheRun() async throws {
        let tool = try AgentTool(
            name: "stuck", description: "卡住的工具。", parametersJSON: #"{"type":"object","properties":{}}"#, access: .write
        ) { _, _ in
            let end = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
            return .text("迟到的结果")
        }
        let runHost = host(try ToolCatalog([tool]), budgets: budgets(toolCallTimeout: .milliseconds(100)))
        let started = ContinuousClock.now
        let invocation = await runHost.invoke(id: "1", name: "stuck", argumentsJSON: "{}")
        // 时限 + 等待上限（约 2.1 秒）就返回，远早于工具自己结束（8 秒）；余量留给负载。
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(invocation.outcome == .timedOut)
        #expect(invocation.stop == nil)
        // 写入类工具超时：结果未知，审计里如实记为 timeout，并提醒模型先查询确认。
        #expect(invocation.text.contains("写入可能已经生效"))
        let result = await runHost.finish(.completed)
        #expect(result.record.writes.map(\.rejectReason) == ["timeout"])
    }

    /// 写入类工具超过时限、但在随后的等待里完成了：按真实结果记录与回复，而不是"超时"——宿主的审计与存储层一致。
    @Test func aSlowWriteThatFinishesSoonAfterTheTimeoutIsRecordedAsWhatItDid() async throws {
        let tool = try AgentTool(
            name: "save", description: "写入。", parametersJSON: #"{"type":"object","properties":{}}"#, access: .write
        ) { _, _ in
            // 不响应取消，像已经过了提交点的写入。
            let end = ContinuousClock.now + .milliseconds(400)
            while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
            return .text("已保存", writeTarget: WriteTarget(kind: "memory", id: "m-1", operation: "create"))
        }
        let runHost = host(try ToolCatalog([tool]), budgets: budgets(toolCallTimeout: .milliseconds(100)))
        let invocation = await runHost.invoke(id: "1", name: "save", argumentsJSON: "{}")
        #expect(invocation.outcome == .ok)
        #expect(invocation.text.contains("已保存"))
        let result = await runHost.finish(.completed)
        #expect(result.record.writes == [AgentWriteAudit(
            sequence: 1, tool: "save", accepted: true, rejectReason: nil, target: WriteTarget(kind: "memory", id: "m-1", operation: "create")
        )])
    }

    /// 读取类工具超时不等：立刻按超时返回。
    @Test func aSlowReadIsNotWaitedFor() async throws {
        let tool = try AgentTool(
            name: "slow_read", description: "读取。", parametersJSON: #"{"type":"object","properties":{}}"#, access: .read
        ) { _, _ in
            let end = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
            return .text("迟到的结果")
        }
        let runHost = host(try ToolCatalog([tool]), budgets: budgets(toolCallTimeout: .milliseconds(100)))
        let started = ContinuousClock.now
        let invocation = await runHost.invoke(id: "1", name: "slow_read", argumentsJSON: "{}")
        #expect(invocation.outcome == .timedOut)
        // 如果也等了，至少要多花 writeSettleLimit（2 秒）；留足负载下的余量。
        #expect(ContinuousClock.now - started < AgentRunHost.writeSettleLimit)
    }

    /// 调用方给出的运行标识贯穿宿主与运行记录。
    @Test func theCallersRunIDIsUsed() async throws {
        let box = ToolBox()
        let id = UUID()
        var req = request(box.catalog(box.echo), budgets: budgets())
        req.runID = id
        let runHost = AgentRunHost(request: req, executor: ScriptedExecutor(actions: []))
        #expect(runHost.runID == id)
        #expect(await runHost.finish(.completed).record.runID == id.uuidString)
    }

    @Test func budgetsGateNewStepsAndToolCalls() async {
        let box = ToolBox()
        let runHost = host(box.catalog(box.echo), budgets: budgets(steps: 2, tokens: 100))
        #expect(await runHost.beginStep() == nil)
        await runHost.recordUsage(ChatUsage(inputTokens: 40, outputTokens: 20, cachedInputTokens: 30))
        #expect(await runHost.remainingTokens == 40)
        #expect(await runHost.beginStep() == nil)
        // 缓存命中的输入不另外计入：预算按 输入 + 输出 计。
        await runHost.recordUsage(ChatUsage(inputTokens: 30, outputTokens: 10))
        #expect(await runHost.remainingTokens == 0)
        #expect(await runHost.checkpoint() == AgentStop(.budget))
        #expect(await runHost.invoke(id: "1", name: "echo", argumentsJSON: #"{"text":"x"}"#).outcome == .refused)
        #expect(await runHost.finish(.completed).status == .budget)
    }

    @Test func stepLimitIsReportedAsMaxSteps() async {
        let box = ToolBox()
        let runHost = host(box.catalog(box.echo), budgets: budgets(steps: 1))
        #expect(await runHost.beginStep() == nil)
        #expect(await runHost.beginStep() == AgentStop(.maxSteps))
        let result = await runHost.finish(.completed)
        #expect(result.status == .maxSteps)
        #expect(result.steps == 1)
    }

    @Test func argumentEdgeCases() async {
        let box = ToolBox()
        let runHost = host(box.catalog(box.fixed(output: .text("内容")), box.echo), budgets: budgets(toolCalls: 100, invalid: 100))
        // 没有参数的工具：空字符串等同于 {}。
        #expect(await runHost.invoke(id: "1", name: "read_screen", argumentsJSON: "").outcome == .ok)
        #expect(await runHost.invoke(id: "2", name: "read_screen", argumentsJSON: "  \n").outcome == .ok)
        // 顶层不是对象。
        let array = await runHost.invoke(id: "3", name: "echo", argumentsJSON: #"["text"]"#)
        #expect(array.outcome == .invalidArguments)
        #expect(array.text.contains("参数必须是一个 JSON 对象，收到的是 array"))
        // 过大的参数在解析之前就被拒绝。
        let huge = #"{"text":""# + String(repeating: "a", count: AgentRunHost.maxArgumentsBytes) + #""}"#
        let tooBig = await runHost.invoke(id: "4", name: "echo", argumentsJSON: huge)
        #expect(tooBig.outcome == .invalidArguments)
        #expect(tooBig.text.contains("参数过大"))
        #expect(box.calls("echo").isEmpty)
    }

    /// 工具给出的拒绝代码进入审计记录，所以只接受短代码；其他内容一律记为 rejected。
    @Test func rejectCodesThatAreNotShortCodesAreReplaced() async throws {
        func writer(_ name: String, code: String?) throws -> AgentTool {
            try AgentTool(name: name, description: "写入。", parametersJSON: #"{"type":"object","properties":{}}"#, access: .write) { _, _ in
                .failure("被拒绝", code: code)
            }
        }
        let runHost = host(try ToolCatalog([
            writer("a", code: "missing_evidence"), writer("b", code: nil),
            writer("c", code: "用户在 11 月 26 日写下的私人内容"), writer("d", code: String(repeating: "x", count: 49)),
            writer("e", code: "Has-Upper"),
        ]))
        for name in ["a", "b", "c", "d", "e"] { _ = await runHost.invoke(id: name, name: name, argumentsJSON: "{}") }
        let result = await runHost.finish(.completed)
        #expect(result.record.writes.map(\.rejectReason) == ["missing_evidence", "rejected", "rejected", "rejected", "rejected"])
        #expect(result.record.writesRejected == 5)
        #expect(result.record.toolStats["a"] == ToolCallStats(calls: 1, failures: 1))
    }

    /// 读取类工具不进审计；工具上下文里的主体与预算来自宿主。
    @Test func toolContextComesFromTheHost() async throws {
        let seen = Box<[ToolContext]>([])
        let tool = try AgentTool(name: "probe", description: "探针。", parametersJSON: #"{"type":"object","properties":{}}"#, access: .read) { _, context in
            seen.append(context)
            return .text("ok")
        }
        let runHost = host(try ToolCatalog([tool]), budgets: budgets(resultCharacters: 777), offDevice: true, images: false)
        _ = await runHost.invoke(id: "1", name: "probe", argumentsJSON: "{}")
        let context = try #require(seen.value.first)
        #expect(context.principal == .cloudEngine("scripted"))
        #expect(context.principal == runHost.principal)
        #expect(context.runID == runHost.runID)
        #expect(context.resultCharacterBudget == 777)
        #expect(context.supportsImages == false)
        #expect(await runHost.finish(.completed).record.writes.isEmpty)
    }

    /// 没有任何途径让一次运行以用户本人的身份读取数据。
    @Test func anExecutorCanNeverRunAsTheOwner() {
        for offDevice in [false, true] {
            for name in ["owner", "", "device:owner"] {
                let principal = ScriptedExecutor(principalName: name, sendsDataOffDevice: offDevice, actions: []).principal
                #expect(principal != .owner)
                // 外发的执行器是 Amai 自己的云端引擎，不是下游 Agent。
                #expect(principal.sendsDataOffDevice == offDevice)
                #expect(!principal.isExternal)
                #expect(principal.identifier != AccessPrincipal.owner.identifier)
            }
        }
    }

    @Test func eventsCarryNoArgumentOrResultContent() async {
        let box = ToolBox()
        let events = Box<[AgentEvent]>([])
        let runHost = host(box.catalog(box.echo), events: events)
        _ = await runHost.invoke(id: "1", name: "echo", argumentsJSON: #"{"text":"CANARY-参数内容"}"#)
        _ = await runHost.invoke(id: "2", name: "CANARY-编造的工具名", argumentsJSON: "{}")
        _ = await runHost.finish(.completed, summary: "摘要")
        // 摘要是内容，只在 finished 事件的 summary 里；其余事件与运行记录都不含内容。
        let withoutSummary = events.value.map { event -> String in
            if case .finished(let result) = event { return String(describing: result.record) }
            return String(describing: event)
        }.joined(separator: "\n")
        #expect(!withoutSummary.contains("CANARY"))
        #expect(withoutSummary.contains("<unknown>"))
    }
}

@Suite("AgentBudgets")
struct AgentBudgetsTests {
    @Test func theDefaultToolCallLimitScalesWithStepsWithoutOverflowing() {
        #expect(AgentBudgets(maxSteps: 10, maxTokens: 1, maxWallClock: .seconds(1)).maxToolCalls == 40)
        #expect(AgentBudgets(maxSteps: 10, maxTokens: 1, maxWallClock: .seconds(1), maxToolCalls: 7).maxToolCalls == 7)
        #expect(AgentBudgets(maxSteps: .max, maxTokens: 1, maxWallClock: .seconds(1)).maxToolCalls == .max)
    }

    @Test func budgetsRoundTripThroughJSON() throws {
        let value = budgets(steps: 5, tokens: 9_000, wallClock: .seconds(90), toolCalls: 12)
        #expect(try JSONDecoder().decode(AgentBudgets.self, from: JSONEncoder().encode(value)) == value)
    }
}

/// 本机模型常把字符串数组写成一个字符串：宿主对"短字符串的数组"放宽，其余照常严格。
@Suite("Argument coercion")
struct ArgumentCoercionTests {
    let tool = try! AgentTool(
        name: "cite", description: "引用。",
        parametersJSON: #"{"type":"object","properties":{"evidence":{"type":"array","items":{"type":"string","maxLength":70}},"note":{"type":"array","items":{"type":"string","maxLength":2000}},"title":{"type":"string"}},"required":["evidence"]}"#,
        access: .write
    ) { arguments, _ in .text((arguments.strings("evidence") ?? []).joined(separator: "|")) }

    @Test func stringsBecomeArraysForShortStringArrays() throws {
        for (input, expected) in [
            (#"{"evidence":"b:1, b:2"}"#, ["b:1", "b:2"]),
            (#"{"evidence":"[\"b:1\",\"o:x\"]"}"#, ["b:1", "o:x"]),
            (#"{"evidence":"b:1 b:2\nb:3"}"#, ["b:1", "b:2", "b:3"]),
            (#"{"evidence":"b: 1, o: x"}"#, ["b:1", "o:x"]),
            (#"{"evidence":["b:9"]}"#, ["b:9"]),
        ] {
            guard case .success(let arguments) = AgentRunHost.parseArguments(input, for: tool) else {
                Issue.record("rejected \(input)")
                continue
            }
            #expect(arguments.strings("evidence") == expected, "\(input)")
        }
    }

    @Test func otherMismatchesAreStillRejected() {
        // 长文本数组、非数组字段、数字：不放宽。
        for input in [#"{"evidence":["b:1"],"note":"a, b"}"#, #"{"evidence":["b:1"],"title":["x"]}"#, #"{"evidence":5}"#] {
            guard case .failure = AgentRunHost.parseArguments(input, for: tool) else {
                Issue.record("accepted \(input)")
                continue
            }
        }
    }
}
