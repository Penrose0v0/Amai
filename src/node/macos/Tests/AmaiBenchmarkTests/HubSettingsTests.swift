import AmaiCore
import AmaiHubClient
import AmaiHubReadPath
@testable import AmaiMemoryUI
import AmaiModels
import AmaiProtocol
import Foundation
import Testing

// 设置与账户以 Hub 为准（docs/host-client-architecture.md §8.7），以及 0.5.0 及之前内置助手留下的对话（ADR-0030）。
// 都起真实的 Go Hub 子进程（PATH 里没有 go 时跳过），从空的数据目录启动，记忆生成关闭。
//
// **不发起任何模型调用**：设置页的检测只用不会联网的路径（找不到的 Claude Code、没有 Key 的 API Key 来源）。

@Suite("Hub settings and the former assistant's conversations", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct HubSettingsTests {
    /// 在 Hub 运行时直接读写它保存对话的文件。
    @discardableResult
    static func sql(_ hub: AdoptedHub, _ statements: String) throws -> String {
        let run = Process(), out = Pipe()
        run.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        run.arguments = ["-bail", hub.dataDirectory.appendingPathComponent("index/assistant.sqlite").path, statements]
        run.standardOutput = out
        try run.run()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @Test("the former assistant's conversations of this device can be read and deleted")
    func formerConversations() async throws {
        let hub = try await AdoptedHub(copying: nil)
        defer { hub.stop() }
        let readPath = hub.readPath()
        let device = try #require(try await readPath.client.devices().first(where: \.isCaller)).id
        let mine = UUID(), other = UUID(), question = UUID(), answer = UUID()
        // 产品不再写这份记录：照 0.5.0 的写法放两段进去，一段属于别的设备。
        try Self.sql(hub, """
        INSERT INTO sessions VALUES ('\(device)/\(mine)', 'Lumen sync', 1000, 2000), ('another-device/\(other)', 'not mine', 1000, 3000);
        INSERT INTO messages VALUES ('\(question)', '\(device)/\(mine)', 'user', 'When is the Lumen sync?', '[]', 1500);
        INSERT INTO messages VALUES ('\(answer)', '\(device)/\(mine)', 'assistant', 'At ten.',
            '[{"category":"work","file":"work.md","section":"Lumen"},{"category":"daily","file":"daily/2026-12-20.md","date":"2026-12-20"}]', 1600);
        """)

        let archive = HubAssistantArchive(client: readPath.client)
        #expect(try await archive.recentSessions() == [SessionSummary(id: mine, title: "Lumen sync", updatedAt: Date(timeIntervalSince1970: 2000))])
        #expect(try await archive.messages(in: mine) == [
            DisplayMessage(id: question, role: .user, text: "When is the Lumen sync?", createdAt: Date(timeIntervalSince1970: 1500)),
            DisplayMessage(id: answer, role: .assistant, text: "At ten.", sources: [
                MemorySource(category: .work, file: "work.md", section: "Lumen"),
                MemorySource(category: .daily, file: "daily/2026-12-20.md", date: "2026-12-20"),
            ], createdAt: Date(timeIntervalSince1970: 1600)),
        ])
        #expect(try await archive.messages(in: other).isEmpty)

        // 删除全部只删这台设备的。
        try await archive.deleteSession(nil)
        #expect(try await archive.recentSessions().isEmpty)
        #expect(try Self.sql(hub, "SELECT title FROM sessions;") == "not mine\n")
    }

    @Test("memory model, generation, language, keys, grants, accounts and image retention follow the hub")
    @MainActor func settings() async throws {
        let hub = try await AdoptedHub(copying: nil)
        defer { hub.stop() }
        let readPath = hub.readPath()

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

        // 检查用户输入的开关：缺省打开；改它不碰别的设置。
        #expect(saved.screensAssistantInput)
        let quiet = try await readPath.setScreensAssistantInput(false)
        #expect(!quiet.screensAssistantInput && quiet.memoryModel == saved.memoryModel && quiet.memoryLanguage == "en")
        #expect(try await !readPath.modelSettings().screensAssistantInput)

        // 助手（Amai Agent）的授权在 Hub 的授权表里，与以前的内置助手的分开；后者只作为建议读出来。
        #expect(try await readPath.access(of: AssistantAccess.principal) == AssistantAccess())
        try await readPath.setGrant(
            principal: AssistantAccess.principal, scope: .memory("work"), level: .personal, sensitiveConfirmed: false, allowsImages: false
        )
        var former = Amai_V1_SyncAssistantGrantsRequest()
        former.ceilings = [.with { $0.scope = "memory:goals"; $0.maxLevel = .l1 }]
        let _: Amai_V1_SyncAssistantGrantsResponse = try await readPath.client.unary("amai.v1.PrivacyService/SyncAssistantGrants", former)
        #expect(try await readPath.access(of: AssistantAccess.principal) == AssistantAccess([.memory("work"): .personal]))
        #expect(try await readPath.access(of: .assistant) == AssistantAccess([.memory("goals"): .personal]))

        // 画面的保留方式从 Hub 读（界面接口是异步的）。
        let retention = try await readPath.retention()
        let model2 = PrivacySettingsModel(env: .hub(readPath))
        await model2.load()
        let expected: PrivacySettingsEnvironment.ImageRetention =
            !retention.storesImages ? .notStored : retention.hasImageRetentionDays ? .days(Int(retention.imageRetentionDays)) : .forever
        #expect(model2.imageRetention == expected)
    }
}
