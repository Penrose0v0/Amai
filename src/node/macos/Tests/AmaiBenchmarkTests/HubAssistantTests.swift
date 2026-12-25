import AmaiCore
import AmaiHubClient
@testable import AmaiHubReadPath
import AmaiMemoryUI
import AmaiModels
import AmaiProtocol
import Foundation
import Testing

// 阶段 4 的其余部分（docs/host-client-architecture.md §8.7）：助手面板经 `AssistantService`、设置与账户以 Hub 为准、
// amai-mcp 换成 Hub 的薄转发。都起真实的 Go Hub 子进程（PATH 里没有 go 时跳过）。
//
// **不发起任何模型调用**：助手用测试构建（amai_testcontrol）里的脚本模型（AMAI_HUB_TEST_ASSISTANT_MODEL=scripted：
// 分三段回 "Scripted answer to: <问题>"；问题里有 "[hold]" 时只发第一段然后一直等到被取消），不连推理服务、不联网。
// 设置页的检测只用不会联网的路径（找不到的 Claude Code、没有 Key 的 API Key 来源）。

/// 只读屏幕的替身：给出固定的焦点、屏幕文字与最近状态。
struct FakeLiveContext: LiveContextReading {
    var focusSnapshot = FocusSnapshot(appName: "Notes", bundleId: "com.apple.Notes", windowTitle: "Plan", selectedText: nil, accessibilityGranted: true)
    var text = "Quarterly plan\nfinish the Lumen sync"
    var recent: [RecentTextState] = []

    func focus() async -> FocusSnapshot { focusSnapshot }
    func screen(_ scope: ScreenScope, maxAge: TimeInterval, maxHeight: Int) async throws -> ScreenImage {
        throw LiveContextError.unavailable("no screen in tests")
    }
    func screenText(_ scope: ScreenScope, maxAge: TimeInterval) async throws -> String { text }
    func recentStates() async -> [RecentTextState] { recent }
}

@Suite("Hub assistant, settings and MCP forwarding", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct HubAssistantTests {
    /// 测试构建的 Hub，从空的数据目录启动（这些检查不读记忆与感知数据），助手用脚本模型，记忆生成关闭（只影响这个进程）。
    static func startHub(selectAssistant: Bool = true) async throws -> (AdoptedHub, HubReadPath, URL) {
        let directory = HubTestSupport.temporary("assistant")
        let hub = try await AdoptedHub(
            copying: nil, tags: ["amai_testcontrol"], extraEnvironment: ["AMAI_HUB_TEST_ASSISTANT_MODEL": "scripted"]
        )
        let readPath = hub.readPath()
        // 助手没有默认模型：选一个在本机运行的模型服务（不发出这台机器，不用确认、不要 Key；脚本模型取代它，不联网）。
        if selectAssistant {
            var onDevice = ConsolidationModelConfiguration()
            onDevice.mode = .apiKey
            onDevice.provider = .openai
            onDevice.openaiModel = "local-test"
            onDevice.openaiBaseURL = "http://127.0.0.1:9/v1"
            _ = try await readPath.setAssistant(HubAssistantSettings(
                model: onDevice, cloudAcknowledged: false, screenUserInput: true
            ))
        }
        return (hub, readPath, directory)
    }

    static func collect(_ stream: AsyncThrowingStream<HubAssistantSession.Event, Error>) async throws -> [HubAssistantSession.Event] {
        var events: [HubAssistantSession.Event] = []
        for try await event in stream { events.append(event) }
        return events
    }

    @Test("the panel streams, records, regenerates, deletes and cancels through AssistantService")
    func assistant() async throws {
        let (hub, readPath, directory) = try await Self.startHub()
        defer { hub.stop(); try? FileManager.default.removeItem(at: directory) }
        let assistant = HubAssistantSession(client: readPath.client, device: .init(live: FakeLiveContext()))
        let session = UUID()

        // 准备：屏幕上下文交给 Hub，摘要说明"正在看什么"。
        let prepared = try await assistant.prepare(session: session)
        #expect(prepared.appName == "Notes")
        #expect(prepared.includesScreenText)

        // 流式回答：先上下文摘要，再若干段文字，最后完整的回答（与拼起来的文字相同）。
        let question = "What is on my screen?"
        let events = try await Self.collect(assistant.send(session: session, text: question, options: .init()))
        guard case .context(let summary) = events.first else { Issue.record("first event is not the context: \(events)"); return }
        #expect(summary.appName == "Notes")
        let deltas = events.compactMap { if case .text(let delta) = $0 { delta } else { nil } }
        #expect(deltas.count >= 2)
        guard case .finished(let answer, _, let messageId) = events.last else { Issue.record("no finished event: \(events)"); return }
        #expect(answer == "Scripted answer to: \(question)")
        #expect(deltas.joined() == answer)
        #expect(messageId != nil)

        // 对话记录在 Hub：会话列表、问题与回答。
        let sessions = try await assistant.recentSessions()
        #expect(sessions.contains { $0.id == session })
        var transcript = try await assistant.messages(in: session)
        #expect(transcript.map(\.role) == [.user, .assistant])
        #expect(transcript.map(\.text) == [question, answer])
        #expect(transcript.last?.id == messageId)

        // 重新生成：Hub 撤回最后一条回答再问一次，记录里仍是一问一答。
        let regenerated = try await Self.collect(assistant.send(session: session, text: "", options: .init(), regenerate: true))
        guard case .finished(let again, _, let againId) = regenerated.last else { Issue.record("no finished event"); return }
        #expect(again == answer)
        transcript = try await assistant.messages(in: session)
        #expect(transcript.map(\.role) == [.user, .assistant])
        #expect(transcript.last?.id == againId && againId != messageId)

        // 删除一条消息。
        try await assistant.deleteMessage(try #require(againId))
        #expect(try await assistant.messages(in: session).map(\.role) == [.user])

        // 取消：脚本模型发出第一段之后一直等；停止迭代即断开连接，Hub 取消这一轮，回答不写进记录。
        let held = UUID()
        let cancelled = Task { () -> [HubAssistantSession.Event] in
            var seen: [HubAssistantSession.Event] = []
            for try await event in assistant.send(session: held, text: "[hold] wait for me", options: .init()) {
                seen.append(event)
                if case .text = event { break }
            }
            return seen
        }
        let seen = try await cancelled.value
        #expect(seen.contains { if case .text = $0 { true } else { false } })
        // 断开之后这段对话不再"正在回答"：下一轮可以开始（Hub 收到断开需要一点时间）。
        var next: [HubAssistantSession.Event] = []
        for attempt in 0..<50 {
            do {
                next = try await Self.collect(assistant.send(session: held, text: "after the cancel", options: .init()))
                break
            } catch AssistantError.busy where attempt < 49 {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard case .finished(let afterCancel, _, _) = next.last else { Issue.record("the turn after the cancel did not finish: \(next)"); return }
        #expect(afterCancel == "Scripted answer to: after the cancel")
        let heldTranscript = try await assistant.messages(in: held)
        // 被取消的那一轮：问题在发送时已经写进记录（与进程内的面板相同），回答没有。
        #expect(heldTranscript.map(\.text) == ["[hold] wait for me", "after the cancel", afterCancel])

        // 删除会话；nil 删除这台设备的全部会话。
        try await assistant.deleteSession(session)
        #expect(!(try await assistant.recentSessions()).contains { $0.id == session })
        try await assistant.deleteSession(nil)
        #expect(try await assistant.recentSessions().isEmpty)
    }

    @Test("screen context leaves the device only after the egress gate")
    func egressGate() async throws {
        let secret = "sk-ant-api03-" + String(repeating: "A", count: 40)
        var live = FakeLiveContext()
        live.text = "deploy notes\nANTHROPIC key \(secret)\nmy password is hunter2"
        live.focusSnapshot.selectedText = "token \(secret)"
        live.recent = [RecentTextState(firstSeen: Date(), lastSeen: Date(), appName: "Terminal", windowTitle: "zsh", text: "export KEY=\(secret)", source: .ocr)]
        let client = HubClient(configuration: .init(socketPath: "/nonexistent.sock"), authenticator: LocalTokenAuthenticator(dataDirectory: URL(fileURLWithPath: "/nonexistent")))
        let assistant = HubAssistantSession(client: client, device: .init(live: live))
        let context = await assistant.screenContext(focus: nil)
        let sent = [context.screenText, context.focus.selectedText] + context.recentStates.map(\.text)
        for text in sent { #expect(!text.contains(secret)) }
        #expect(context.screenText.contains("deploy notes"))
        #expect(context.screenText.contains(EgressGate.withheldLine))
        #expect(!context.screenText.contains("hunter2"))
        #expect(!context.l4RulesVersion.isEmpty)

        // 前台是密码管理器：整段不给。
        live.focusSnapshot = FocusSnapshot(appName: "1Password", bundleId: "com.1password.1password", windowTitle: "Vault", accessibilityGranted: true)
        live.text = "GitHub\nuser octocat"
        let manager = await HubAssistantSession(client: client, device: .init(live: live)).screenContext(focus: nil)
        #expect(!manager.screenText.contains("octocat"))
        #expect(!manager.focus.windowTitle.contains("Vault"))
    }

    @Test("memory model, generation, language, keys, grants, accounts and image retention follow the hub")
    @MainActor func settings() async throws {
        let (hub, readPath, directory) = try await Self.startHub()
        defer { hub.stop(); try? FileManager.default.removeItem(at: directory) }

        // 记忆模型：写到 Hub、读回来相同；云端引擎的主体名由 Hub 算，与保存后的一致。
        var model = ConsolidationModelConfiguration()
        model.mode = .apiKey
        model.provider = .anthropic
        model.anthropicModel = "claude-sonnet-5-5"
        let described = try await readPath.describeMemoryEngine(model)
        #expect(described.cloud && !described.principalName.isEmpty && !described.confirmed)
        var saved = try await readPath.setMemoryModel(model, generation: true)
        #expect(saved.memoryModel?.mode == .apiKey && saved.memoryModel?.anthropicModel == "claude-sonnet-5-5")
        #expect(saved.memoryGenerationEnabled)
        #expect(saved.engine.principalName == described.principalName && !saved.engine.confirmed)
        saved = try await readPath.setMemoryGeneration(enabled: true, confirmCloudEngine: described.principalName)
        #expect(saved.engine.confirmed && saved.confirmedCloudEngine == described.principalName)
        #expect(try await readPath.modelSettings() == saved)
        saved = try await readPath.setMemoryLanguage("en")
        #expect(saved.memoryLanguage == "en")

        // 状态：本次进程以 --memory-generation=off 启动，开关仍按设置表，引擎状态是"没有接入"。
        let status = try await readPath.memoryGenerationStatus()
        #expect(status.enabled && !status.running && status.readiness == .notWired)

        // API Key：存进 Hub 的凭据存储，读回来只有掩码。
        let key = "sk-ant-test-" + String(repeating: "x", count: 20) + "wxyz"
        let masked = try await readPath.setAPIKey(key, for: .anthropic)
        #expect(!masked.contains("sk-ant") && masked.hasSuffix("wxyz"))
        #expect(try await readPath.apiKeys() == [.anthropic: masked])
        try await readPath.deleteAPIKey(for: .anthropic)
        #expect(try await readPath.apiKeys().isEmpty)

        // 没有 Key 的 API Key 来源：Hub 在调用之前就判定，不联网。
        switch try await readPath.testConnection(model, apiKey: nil) {
        case .failure(.missingAPIKey(.anthropic)): break
        case let other: Issue.record("unexpected: \(other)")
        }
        // 没有选来源（旧配置里的内置本地模型也读作没有选）：不能测试。
        await #expect(throws: StoreError.self) { _ = try await readPath.testConnection(ConsolidationModelConfiguration(), apiKey: nil) }

        // Claude Code 的检测在 Hub 所在的机器上进行；给一个不存在的路径。
        switch try await readPath.detectClaudeCode(configuredPath: "/nonexistent/amai-test/claude") {
        case .failure(.toolNotFound): break
        case let other: Issue.record("unexpected: \(other)")
        }

        // ChatGPT：在 Hub 上没有登录。
        #expect(try await readPath.chatGPTAccount().signedIn == false)

        // 初始值只写一次；之后以 Hub 为准，读回来的就是 Hub 上的授权。
        #expect(try await readPath.initializeAssistantGrants(AssistantAccess([.memory("goals"): .personal])))
        #expect(try await !readPath.initializeAssistantGrants(.default))
        #expect(try await readPath.assistantAccess() == AssistantAccess([.memory("goals"): .personal]))
        // 助手的授权整体同步到 Hub 的授权表；空的授权撤销全部。
        try await readPath.syncAssistantGrants(AssistantAccess([.memory("work"): .personal, .activity: .shareable]))
        var grants = try await readPath.grants().filter { $0.principal == "assistant" }
        #expect(Set(grants.map(\.scope)) == ["memory:work", "activity"])
        #expect(grants.first { $0.scope == "memory:work" }?.maxLevel == .personal)
        try await readPath.syncAssistantGrants(AssistantAccess([.observation: .sensitive]))
        grants = try await readPath.grants().filter { $0.principal == "assistant" }
        #expect(grants.map(\.scope) == ["observation"] && grants.first?.sensitiveConfirmed == true)
        try await readPath.syncAssistantGrants(AssistantAccess())
        #expect(try await readPath.grants().filter { $0.principal == "assistant" }.isEmpty)
        #expect(try await !readPath.initializeAssistantGrants(.default))
        #expect(try await readPath.assistantAccess() == AssistantAccess())

        // 画面的保留方式从 Hub 读（界面接口是异步的）。
        let retention = try await readPath.retention()
        let model2 = PrivacySettingsModel(env: .hub(readPath))
        await model2.load()
        let expected: PrivacySettingsEnvironment.ImageRetention =
            !retention.storesImages ? .notStored : retention.hasImageRetentionDays ? .days(Int(retention.imageRetentionDays)) : .forever
        #expect(model2.imageRetention == expected)
    }

    /// 开关打开时助手用 Hub 设置里自己的模型（不是记忆模型）：没有默认值、云端要助手自己的确认、改记忆模型不影响它；
    /// "检查我输入的内容"在 Hub 组装提示词时按设置执行（脚本模型回显它看到的最后一行）。
    @Test("the assistant's own model, cloud acknowledgement and input screening live on the hub")
    func assistantSettings() async throws {
        let (hub, readPath, directory) = try await Self.startHub(selectAssistant: false)
        defer { hub.stop(); try? FileManager.default.removeItem(at: directory) }
        let assistant = HubAssistantSession(client: readPath.client, device: .init(live: FakeLiveContext()))

        // 缺省：没有模型、没有确认、检查用户输入；助手不可用。
        var settings = try await readPath.modelSettings()
        #expect(settings.assistant.model == nil && !settings.assistant.cloudAcknowledged && settings.assistant.screenUserInput)
        #expect(settings.assistant.readiness == .noModel)
        await #expect(throws: HubCallError.self) { _ = try await Self.collect(assistant.send(session: UUID(), text: "hi", options: .init())) }

        // 云端模型、没有确认：不可用（记忆引擎的确认不算）。
        var cloud = ConsolidationModelConfiguration()
        cloud.mode = .apiKey
        cloud.provider = .anthropic
        cloud.anthropicModel = "claude-sonnet-5-5"
        var section = HubAssistantSettings(model: cloud, cloudAcknowledged: false, screenUserInput: true)
        settings = try await readPath.setAssistant(section)
        #expect(settings.assistant.model?.anthropicModel == "claude-sonnet-5-5" && settings.assistant.readiness == .cloudNotAcknowledged)
        // 确认之后可用（测试构建里由脚本模型取代它，不联网）。
        section.cloudAcknowledged = true
        settings = try await readPath.setAssistant(section)
        #expect(settings.assistant.readiness == .ready)

        // 改记忆模型（换成 Claude 订阅并确认）不改变助手的设置与可用性。
        var memory = ConsolidationModelConfiguration()
        memory.mode = .claudeCode
        memory.claudeCodeModel = "opus"
        settings = try await readPath.setMemoryModel(memory, confirmCloudEngine: "claude-code:opus")
        #expect(settings.assistant.model?.mode == .apiKey && settings.assistant.cloudAcknowledged && settings.assistant.readiness == .ready)

        // 用户输入的检测：开着时凭据替换、含密码字样的行不发给模型；关掉之后原样发送。屏幕上下文不受影响。
        let question = "my password is hunter2"
        var events = try await Self.collect(assistant.send(session: UUID(), text: question, options: .init()))
        guard case .finished(let screened, _, _) = events.last else { Issue.record("no answer: \(events)"); return }
        #expect(!screened.contains("hunter2"))
        #expect(screened.contains(EgressGate.withheldLine))
        section.screenUserInput = false
        settings = try await readPath.setAssistant(section)
        #expect(!settings.assistant.screenUserInput)
        events = try await Self.collect(assistant.send(session: UUID(), text: question, options: .init()))
        guard case .finished(let raw, _, _) = events.last else { Issue.record("no answer: \(events)"); return }
        #expect(raw == "Scripted answer to: \(question)")

        // 清除选择：又不可用。
        settings = try await readPath.setAssistant(HubAssistantSettings(model: nil, cloudAcknowledged: false, screenUserInput: true))
        #expect(settings.assistant.model == nil && settings.assistant.readiness == .noModel)
    }
}
