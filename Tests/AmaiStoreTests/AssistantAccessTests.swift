import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 内置助手的访问授权（`AssistantAccess`）：旧版勾选的迁移、上限的约束、写进授权表的同步、配置文件里的格式。
@Suite("Assistant access ceilings")
struct AssistantAccessTests {
    /// 旧版勾选的分区开放到 L1，`daily` 对应活动记录，屏幕历史开放到 L1；不勾的禁止访问。不会出现 L2。
    @Test func legacyCategoriesMigrateToL1WithoutWidening() {
        let access = AssistantAccess.migrating(legacyCategories: ["general", "work", "daily", "health", "unknown"])
        #expect(access.ceilings == [
            .memory("general"): .personal, .memory("work"): .personal, .memory("health"): .personal,
            .activity: .personal, .observation: .personal,
        ])
        #expect(!access.grantsSensitive)
        // 旧版一个分区都没勾时整个不检索（连屏幕历史也不读）：迁移后同样什么都不开放。
        #expect(AssistantAccess.migrating(legacyCategories: []).ceilings.isEmpty)
        #expect(AssistantAccess.migrating(legacyCategories: ["unknown"]).ceilings.isEmpty)
    }

    @Test func defaultsKeepSocialHealthAndFinanceClosed() {
        let access = AssistantAccess.default
        #expect(access.memoryCategories == ["general", "work", "goals"])
        #expect(access.grantsActivity && access.ceiling(.observation) == .personal)
        #expect(access.ceiling(.memory("social")) == nil && access.ceiling(.memory("health")) == nil && access.ceiling(.memory("finance")) == nil)
    }

    /// 上限最高 L2；不是助手的范围（引擎、不认识的主题）不能设。
    @Test func ceilingsAreClampedAndScopesRestricted() {
        var access = AssistantAccess()
        access.set(.memory("work"), .restricted)
        access.set(.memory("health"), .cloudProhibited)
        access.set(.engine, .personal)
        access.set(.memory("diary"), .personal)
        #expect(access.ceilings == [.memory("work"): .sensitive, .memory("health"): .sensitive])
        access.set(.memory("work"), nil)
        #expect(access.ceilings == [.memory("health"): .sensitive])
    }

    @Test func wideningIsDetectedPerScope() {
        let base = AssistantAccess([.memory("work"): .personal])
        #expect(AssistantAccess([.memory("work"): .sensitive]).widens(from: base))
        #expect(AssistantAccess([.memory("work"): .personal, .activity: .shareable]).widens(from: base))
        #expect(!AssistantAccess([.memory("work"): .shareable]).widens(from: base))
        #expect(!AssistantAccess().widens(from: base))
    }

    /// 配置文件里是 `{"memory:work": 1, …}`；不认识的范围与等级忽略，高于 L2 的按 L2。
    @Test func codableFormatIsAScopeToLevelMap() throws {
        let access = AssistantAccess([.memory("work"): .personal, .observation: .shareable])
        let data = try JSONEncoder().encode(access)
        #expect(try JSONSerialization.jsonObject(with: data) as? [String: Int] == ["memory:work": 1, "observation": 0])
        let decoded = try JSONDecoder().decode(AssistantAccess.self, from: Data(#"{"memory:work":3,"engine":1,"memory:":1,"activity":9,"memory:social":2}"#.utf8))
        #expect(decoded.ceilings == [.memory("work"): .sensitive, .memory("social"): .sensitive])
    }

    /// 同步：设置里没有的范围撤销，其余按上限写入；L2 记为已确认；只动助手自己的授权。
    @Test func syncWritesTheSettingIntoTheGrantTable() async throws {
        let database = try AmaiDatabase.inMemory()
        try await database.setGrant(principal: .external("mcp:desktop"), scope: .activity, maxLevel: .personal)
        try await database.syncAssistantGrants(AssistantAccess([.memory("work"): .personal, .memory("finance"): .sensitive, .activity: .shareable]))
        var assistant = try await database.grants().filter { $0.principal == "assistant" }
        #expect(Set(assistant.map(\.scope)) == ["memory:work", "memory:finance", "activity"])
        #expect(assistant.first { $0.scope == "memory:finance" }?.sensitiveConfirmed == true)
        #expect(assistant.first { $0.scope == "memory:work" }?.sensitiveConfirmed == false)
        #expect(assistant.allSatisfy { !$0.allowsImages })

        try await database.syncAssistantGrants(AssistantAccess([.memory("work"): .sensitive]))
        assistant = try await database.grants().filter { $0.principal == "assistant" }
        #expect(assistant.map(\.scope) == ["memory:work"] && assistant.first?.maxLevel == .sensitive)
        // 外部 Agent 的授权不受影响。
        #expect(try await database.grants().contains { $0.principal == "external:mcp:desktop" })
        try await database.syncAssistantGrants(AssistantAccess())
        #expect(try await database.grants().allSatisfy { $0.principal != "assistant" })
    }

    /// 助手按下游规则读取：没有授权被拒绝；未分类读不到；上限之上读不到。
    @Test func theAssistantFollowsDownstreamRules() async throws {
        let database = try AmaiDatabase.inMemory()
        func memory(_ text: String, _ level: PrivacyLevel?) async throws -> String {
            try await database.createMemory(
                MemoryWrite(category: "work", text: text, privacy: .fixed(PrivacyVerdict(level: level, basis: .rule("test")))), by: .importer
            ).id
        }
        let open = try await memory("公开的论文", .shareable)
        let ordinary = try await memory("普通的工作内容", .personal)
        let confidential = try await memory("机密报价", .sensitive)
        let unclassified = try await memory("还没有分类", nil)
        await #expect(throws: StoreError.self) { try await database.searchMemories(MemoryQuery(), as: .assistant) }
        try await database.syncAssistantGrants(AssistantAccess([.memory("work"): .personal]))
        let visible = Set(try await database.searchMemories(MemoryQuery(), as: .assistant).map(\.id))
        #expect(visible == [open, ordinary])
        #expect(!visible.contains(confidential) && !visible.contains(unclassified))
        #expect(try await database.memory(id: unclassified, as: .assistant) == nil)
    }
}
