import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

// 四类访问主体在活动、各分区记忆、笔记、证据查询与反向查询上的可见范围（ADR-0015）。规则与感知数据相同：
// - 用户本人：全部；
// - Amai 自己的引擎（本机的 `local`、用户选定的云端模型 `cloudEngine`）：L4 之外的全部，包括未分类的与 L3。
//   L0–L3 只用来限制下游 Agent，不限制引擎；云端引擎要先有用户的引擎授权；
// - 下游 Agent（`downstream`）：必须有对应范围的授权，只读得到已分类、不超过上限的内容（默认 L1，L2 需额外确认），
//   读不到未分类、L3、L4。

private let everyLevel: [PrivacyLevel?] = [.shareable, .personal, .sensitive, .restricted, .cloudProhibited, nil]

/// Amai 自己的两种引擎。它们的可见范围相同，所以相关的测试对两者各跑一遍。
private let engines = [local, cloudEngine]

private func name(_ level: PrivacyLevel?) -> String {
    level.map { "L\($0.rawValue)" } ?? "unclassified"
}

/// 规则与导入给不出 L4（它只来自本地检测与用户）：这样的行先按 L3 写入，再由用户设成 L4。
private func writable(_ level: PrivacyLevel?) -> PrivacyLevel? {
    level == .cloudProhibited ? .restricted : level
}

/// 用户选定这个云端模型作为引擎。本机引擎不需要这一步。
private func authorizeEngine(_ store: AmaiDatabase) async throws {
    try await store.authorizeCloudEngine("claude")
}

/// 断言一次读取因为没有授权被拒绝，并核对被拒绝的范围。
private func expectDenied(
    _ scope: String, as principal: AccessPrincipal = downstream, _ body: () async throws -> Void,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    do {
        try await body()
        Issue.record("expected the read to be denied", sourceLocation: sourceLocation)
    } catch StoreError.accessDenied(let who, let what) {
        #expect(who == principal.identifier, sourceLocation: sourceLocation)
        #expect(what == scope, sourceLocation: sourceLocation)
    } catch {
        Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
    }
}

/// 引擎不按范围授权：给它设授权（想把它"收紧"到某个等级）是不允许的。
private func expectNoGrantPossible(
    _ store: AmaiDatabase, for principal: AccessPrincipal, scope: AccessScope, sourceLocation: SourceLocation = #_sourceLocation
) async {
    do {
        try await store.setGrant(principal: principal, scope: scope, maxLevel: .personal)
        Issue.record("an engine must not take a scoped grant", sourceLocation: sourceLocation)
    } catch StoreError.invalidGrant {
    } catch {
        Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
    }
}

@Suite struct ActivityAccessTests {
    /// 每个等级各一条活动，标题里带着等级名。返回 等级名 → 标识。
    private func seeded() async throws -> (AmaiDatabase, [String: String]) {
        let store = try AmaiDatabase.inMemory()
        var ids: [String: String] = [:]
        for (index, level) in everyLevel.enumerated() {
            let id = try await store.addActivity(
                activityWrite(Double(index) * 1000, title: "活动 \(name(level)) marker\(index)", privacy: fixed(writable(level))),
                by: .system("legacy:extraction")
            )
            if level == .cloudProhibited { try await store.setActivityPrivacy(id: id, level: .cloudProhibited) }
            ids[name(level)] = id
        }
        return (store, ids)
    }

    private func visible(_ store: AmaiDatabase, as principal: AccessPrincipal) async throws -> Set<String> {
        Set(try await searchActivities(store, as: principal).map { String($0.title.split(separator: " ")[1]) })
    }

    @Test func ownerSeesEverything() async throws {
        let (store, ids) = try await seeded()
        #expect(try await visible(store, as: .owner) == ["L0", "L1", "L2", "L3", "L4", "unclassified"])
        for (_, id) in ids {
            #expect(try await store.activity(id: id, as: .owner) != nil)
        }
    }

    /// 引擎读得到未分类与 L3（那些等级只限制下游 Agent），读不到 L4；也不能被授权记录"收紧"。
    @Test(arguments: engines)
    func enginesSeeEverythingExceptCloudProhibited(_ engine: AccessPrincipal) async throws {
        let (store, ids) = try await seeded()
        try await authorizeEngine(store)
        #expect(try await visible(store, as: engine) == ["L0", "L1", "L2", "L3", "unclassified"])
        #expect(try await store.activity(id: try #require(ids["L3"]), as: engine)?.privacyLevel == .restricted)
        #expect(try await store.activity(id: try #require(ids["unclassified"]), as: engine) != nil)
        #expect(try await store.activity(id: try #require(ids["L4"]), as: engine) == nil)
        // 关键词、时间范围也带不出 L4 的那条。
        #expect(try await searchActivities(store, as: engine) { $0.keywords = "marker4" }.isEmpty)
        #expect(try await searchActivities(store, as: .owner) { $0.keywords = "marker4" }.count == 1)
        #expect(try await searchActivities(store, as: engine) { $0.from = at(4000); $0.to = at(4600) }.isEmpty)

        await expectNoGrantPossible(store, for: engine, scope: .activity)
        #expect(try await visible(store, as: engine) == ["L0", "L1", "L2", "L3", "unclassified"])
    }

    /// 云端引擎必须有用户选择它时写下的引擎授权；本机引擎不需要。
    @Test func cloudEngineNeedsTheUsersAuthorization() async throws {
        let (store, ids) = try await seeded()
        #expect(try await visible(store, as: local).count == 5)
        await expectDenied("engine", as: cloudEngine) { _ = try await store.searchActivities(ActivityQuery(), as: cloudEngine) }
        await expectDenied("engine", as: cloudEngine) { _ = try await store.activity(id: try #require(ids["L0"]), as: cloudEngine) }
        await expectDenied("engine", as: cloudEngine) { _ = try await searchActivities(store, as: cloudEngine) { $0.keywords = "the of" } }
        // 给同名的下游 Agent 的授权不是引擎授权。
        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .personal)
        await expectDenied("engine", as: cloudEngine) { _ = try await store.searchActivities(ActivityQuery(), as: cloudEngine) }

        try await authorizeEngine(store)
        #expect(try await visible(store, as: cloudEngine).count == 5)
        // 另一个云端模型没有被选中。
        let other = AccessPrincipal.cloudEngine("other")
        await expectDenied("engine", as: other) { _ = try await store.searchActivities(ActivityQuery(), as: other) }
        // 用户换掉它之后，它立刻读不到。
        try await store.revokeCloudEngine("claude")
        await expectDenied("engine", as: cloudEngine) { _ = try await store.searchActivities(ActivityQuery(), as: cloudEngine) }
    }

    /// 没有授权的下游 Agent 得到的是明确的拒绝，不是空结果。
    @Test func downstreamAgentWithoutGrantIsDenied() async throws {
        let (store, ids) = try await seeded()
        await expectDenied("activity") { _ = try await store.searchActivities(ActivityQuery(), as: downstream) }
        await expectDenied("activity") { _ = try await store.activity(id: try #require(ids["L0"]), as: downstream) }
        // 即使这次查询本来就不会有结果，也是拒绝。
        await expectDenied("activity") { _ = try await searchActivities(store, as: downstream) { $0.keywords = "the of" } }
        await expectDenied("activity") { _ = try await store.activity(id: "not-a-uuid", as: downstream) }
        // 其他范围的授权不算数；同名云端引擎的授权也不算数。
        try await store.setGrant(principal: downstream, scope: .observation, maxLevel: .personal)
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        try await authorizeEngine(store)
        await expectDenied("activity") { _ = try await store.searchActivities(ActivityQuery(), as: downstream) }
    }

    /// 下游 Agent：默认上限 L1；L2 需要额外授权；未分类、L3、L4 永远读不到。
    @Test func downstreamAgentSeesOnlyWhatItsGrantAllows() async throws {
        let (store, ids) = try await seeded()
        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .shareable)
        #expect(try await visible(store, as: downstream) == ["L0"])
        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .personal)
        #expect(try await visible(store, as: downstream) == ["L0", "L1"])
        for hidden in ["L2", "L3", "L4", "unclassified"] {
            #expect(try await store.activity(id: try #require(ids[hidden]), as: downstream) == nil, "\(hidden)")
        }
        #expect(try await store.activity(id: try #require(ids["L1"]), as: downstream)?.privacyLevel == .personal)
        // 时间范围、分类、关键词都不能把看不见的活动带出来。
        #expect(try await searchActivities(store, as: downstream) { $0.keywords = "marker2 marker3 marker4 marker5"; $0.match = .any }.isEmpty)
        #expect(try await searchActivities(store, as: downstream) { $0.from = at(2000); $0.to = at(9000) }.isEmpty)
        #expect(try await searchActivities(store, as: downstream) { $0.categories = ["work"] }.count == 2)

        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .sensitive, sensitiveConfirmed: true)
        #expect(try await visible(store, as: downstream) == ["L0", "L1", "L2"])
        // L3 与 L4 不能授予下游 Agent。
        for level in [PrivacyLevel.restricted, .cloudProhibited] {
            await #expect(throws: StoreError.self) {
                try await store.setGrant(principal: downstream, scope: .activity, maxLevel: level, sensitiveConfirmed: true)
            }
        }
        #expect(try await visible(store, as: downstream) == ["L0", "L1", "L2"])
        // 另一个下游 Agent 仍然没有授权。
        await expectDenied("activity", as: .external("other")) {
            _ = try await store.searchActivities(ActivityQuery(), as: .external("other"))
        }
    }
}

@Suite struct MemoryAccessTests {
    /// work 分区每个等级各一条；health 有 L1 与 L2；goals 有一条 L0。返回 "分区/等级名" → 标识。
    /// 文字里的 token 依次是：work 的 L0–L4 为 token0–token4、未分类 token5，health 为 token6、token7，goals 为 token8。
    private func seeded() async throws -> (AmaiDatabase, [String: String]) {
        let store = try AmaiDatabase.inMemory()
        var ids: [String: String] = [:]
        func add(_ category: String, _ level: PrivacyLevel?) async throws {
            let key = "\(category)/\(name(level))"
            let id = try await store.createMemory(
                memoryWrite("记忆 \(key) token\(ids.count)", category: category, privacy: fixed(writable(level))), by: .importer
            ).id
            if level == .cloudProhibited { try await store.setMemoryPrivacy(id: id, level: .cloudProhibited) }
            ids[key] = id
        }
        for level in everyLevel { try await add("work", level) }
        try await add("health", .personal)
        try await add("health", .sensitive)
        try await add("goals", .shareable)
        return (store, ids)
    }

    private func visible(_ store: AmaiDatabase, as principal: AccessPrincipal, categories: [String] = []) async throws -> Set<String> {
        Set(try await searchMemories(store, as: principal) { $0.categories = categories }.map { String($0.text.split(separator: " ")[1]) })
    }

    @Test func ownerSeesEverything() async throws {
        let (store, ids) = try await seeded()
        #expect(try await visible(store, as: .owner).count == 9)
        #expect(try await store.memory(id: try #require(ids["work/L4"]), as: .owner)?.privacyLevel == .cloudProhibited)
    }

    /// 引擎：所有分区里 L4 之外的全部，不需要、也不接受按分区的授权。
    @Test(arguments: engines)
    func enginesSeeEverythingExceptCloudProhibited(_ engine: AccessPrincipal) async throws {
        let (store, ids) = try await seeded()
        try await authorizeEngine(store)
        let expected: Set<String> = [
            "work/L0", "work/L1", "work/L2", "work/L3", "work/unclassified", "health/L1", "health/L2", "goals/L0",
        ]
        #expect(try await visible(store, as: engine) == expected)
        #expect(try await store.memory(id: try #require(ids["work/L3"]), as: engine) != nil)
        #expect(try await store.memory(id: try #require(ids["work/unclassified"]), as: engine) != nil)
        #expect(try await store.memory(id: try #require(ids["work/L4"]), as: engine) == nil)
        #expect(try await searchMemories(store, as: engine) { $0.keywords = "token4" }.isEmpty)
        #expect(try await searchMemories(store, as: engine) { $0.keywords = "token3" }.count == 1)
        #expect(try await searchMemories(store, as: engine) { $0.statuses = Set(MemoryStatus.allCases) }.count == 8)

        await expectNoGrantPossible(store, for: engine, scope: .memory("health"))
        #expect(try await visible(store, as: engine, categories: ["health"]) == ["health/L1", "health/L2"])
    }

    @Test func cloudEngineNeedsTheUsersAuthorization() async throws {
        let (store, ids) = try await seeded()
        await expectDenied("engine", as: cloudEngine) { _ = try await store.searchMemories(MemoryQuery(), as: cloudEngine) }
        await expectDenied("engine", as: cloudEngine) { _ = try await searchMemories(store, as: cloudEngine) { $0.categories = ["work"] } }
        await expectDenied("engine", as: cloudEngine) { _ = try await store.memory(id: try #require(ids["work/L0"]), as: cloudEngine) }
        // 下游 Agent 的分区授权不是引擎授权。
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        await expectDenied("engine", as: cloudEngine) { _ = try await store.searchMemories(MemoryQuery(), as: cloudEngine) }
        try await authorizeEngine(store)
        #expect(try await visible(store, as: cloudEngine).count == 8)
    }

    @Test func downstreamAgentWithoutAnyGrantIsDenied() async throws {
        let (store, ids) = try await seeded()
        await expectDenied("memory:general") { _ = try await store.searchMemories(MemoryQuery(), as: downstream) }
        await expectDenied("memory:work") { _ = try await searchMemories(store, as: downstream) { $0.categories = ["work"] } }
        await expectDenied("memory:work") { _ = try await store.memory(id: try #require(ids["work/L0"]), as: downstream) }
        // 活动与感知数据的授权不等于记忆的授权。
        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .personal)
        try await store.setGrant(principal: downstream, scope: .observation, maxLevel: .personal)
        await expectDenied("memory:general") { _ = try await store.searchMemories(MemoryQuery(), as: downstream) }
        // 不存在的标识：没有可以判断授权的分区，返回 nil。
        #expect(try await store.memory(id: "m-missing", as: downstream) == nil)
    }

    /// 授权按分区：跨分区检索只返回有授权的分区，一个都没有才拒绝。
    @Test func crossCategorySearchReturnsOnlyGrantedCategories() async throws {
        let (store, ids) = try await seeded()
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        #expect(try await visible(store, as: downstream) == ["work/L0", "work/L1"])
        #expect(try await visible(store, as: downstream, categories: ["work", "health", "goals"]) == ["work/L0", "work/L1"])
        await expectDenied("memory:health") { _ = try await searchMemories(store, as: downstream) { $0.categories = ["health"] } }
        await expectDenied("memory:health") { _ = try await searchMemories(store, as: downstream) { $0.categories = ["health", "goals"] } }
        // 按标识读取没有授权的分区里的记忆：拒绝。
        await expectDenied("memory:health") { _ = try await store.memory(id: try #require(ids["health/L1"]), as: downstream) }
        // 有授权的分区里超过上限、未分类、L3、L4 的：读不到。
        for hidden in ["work/L2", "work/L3", "work/L4", "work/unclassified"] {
            #expect(try await store.memory(id: try #require(ids[hidden]), as: downstream) == nil, "\(hidden)")
        }
        #expect(try await store.memory(id: try #require(ids["work/L1"]), as: downstream)?.category == "work")
        // 关键词、状态筛选都带不出看不见的条目（token6 在没有授权的分区里）。
        #expect(try await searchMemories(store, as: downstream) {
            $0.keywords = "token2 token3 token4 token5 token6"
            $0.match = .any
        }.isEmpty)
        #expect(try await searchMemories(store, as: downstream) { $0.statuses = Set(MemoryStatus.allCases) }.count == 2)

        // 各分区的上限彼此独立；L2 需要额外授权。
        try await store.setGrant(principal: downstream, scope: .memory("health"), maxLevel: .sensitive, sensitiveConfirmed: true)
        try await store.setGrant(principal: downstream, scope: .memory("goals"), maxLevel: .shareable)
        #expect(try await visible(store, as: downstream) == ["work/L0", "work/L1", "health/L1", "health/L2", "goals/L0"])
        try await store.removeGrant(principal: downstream, scope: .memory("work"))
        #expect(try await visible(store, as: downstream) == ["health/L1", "health/L2", "goals/L0"])
    }

    /// 被合并掉的旧标识按保留的那条判断权限。
    @Test func mergedIdsFollowTheSurvivorsVisibility() async throws {
        let store = try AmaiDatabase.inMemory()
        let kept = try await store.createMemory(memoryWrite("保留的", privacy: fixed(.sensitive)), by: .importer).id
        let old = try await store.createMemory(memoryWrite("旧的", privacy: fixed(.shareable)), by: .importer).id
        try await store.mergeMemories(keeping: kept, merging: [old], by: .user)
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        #expect(try await store.memory(id: old, as: downstream) == nil)
        #expect(try await store.memory(id: old, as: local)?.id == kept)
        // 保留的那条被用户设成 L4 之后，旧标识对引擎同样读不到。
        try await store.setMemoryPrivacy(id: kept, level: .cloudProhibited)
        #expect(try await store.memory(id: old, as: local) == nil)
        #expect(try await store.memory(id: old, as: .owner)?.id == kept)
    }

    /// 历史版本里可能有用户已经改掉的内容：只有用户本人可读，引擎也不行。
    @Test func revisionsAreOwnerOnly() async throws {
        let store = try AmaiDatabase.inMemory()
        let id = try await store.addMemory("初稿")
        try await store.updateMemory(id: id, MemoryChange(text: "改稿"), by: agent)
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .sensitive, sensitiveConfirmed: true)
        try await authorizeEngine(store)
        #expect(try await store.memoryRevisions(id: id, as: .owner).count == 1)
        for principal in engines + [downstream] {
            await expectDenied("memory_revision", as: principal) { _ = try await store.memoryRevisions(id: id, as: principal) }
        }
    }
}

@Suite struct NoteAccessTests {
    /// 每个等级各一条。L4 只有用户本人能给，其余的按导入时的规则给。
    private func add(_ scope: NoteScope, _ level: PrivacyLevel?, to store: AmaiDatabase) async throws {
        if level == .cloudProhibited {
            _ = try await store.createNote(scope: scope, body: name(level), privacy: PrivacyVerdict(level: level, basis: .user), by: .user)
        } else {
            _ = try await store.createNote(
                scope: scope, body: name(level), privacy: level.map { PrivacyVerdict(level: $0, basis: .rule("migration")) }, by: .importer
            )
        }
    }

    private func seeded() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        for level in everyLevel {
            try await add(.category("work"), level, to: store)
            try await add(.day("2026-10-19"), level, to: store)
        }
        try await add(.category("health"), .personal, to: store)
        return store
    }

    private func visible(_ store: AmaiDatabase, _ scope: NoteScope, as principal: AccessPrincipal) async throws -> [String] {
        try await store.notes(scope: scope, as: principal).map(\.body)
    }

    /// 引擎读得到所有位置上 L4 之外的笔记；云端引擎要先有引擎授权。
    @Test func ownerAndEngines() async throws {
        let store = try await seeded()
        #expect(try await visible(store, .category("work"), as: .owner) == ["L0", "L1", "L2", "L3", "L4", "unclassified"])
        await expectDenied("engine", as: cloudEngine) { _ = try await visible(store, .category("work"), as: cloudEngine) }
        await expectDenied("engine", as: cloudEngine) { _ = try await visible(store, .day("2026-10-19"), as: cloudEngine) }
        try await authorizeEngine(store)
        for engine in engines {
            #expect(try await visible(store, .category("work"), as: engine) == ["L0", "L1", "L2", "L3", "unclassified"])
            #expect(try await visible(store, .day("2026-10-19"), as: engine) == ["L0", "L1", "L2", "L3", "unclassified"])
            #expect(try await visible(store, .category("health"), as: engine) == ["L1"])
        }
    }

    /// 下游 Agent：笔记与所在的位置同范围——分区的笔记按该分区的授权，某一天的笔记按活动记录的授权。
    @Test func notesFollowTheScopeTheyLiveIn() async throws {
        let store = try await seeded()
        await expectDenied("memory:work") { _ = try await visible(store, .category("work"), as: downstream) }
        await expectDenied("activity") { _ = try await visible(store, .day("2026-10-19"), as: downstream) }
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        #expect(try await visible(store, .category("work"), as: downstream) == ["L0", "L1"])
        // 分区的授权不带来另一个分区，也不带来某一天的笔记。
        await expectDenied("memory:health") { _ = try await visible(store, .category("health"), as: downstream) }
        await expectDenied("activity") { _ = try await visible(store, .day("2026-10-19"), as: downstream) }
        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .sensitive, sensitiveConfirmed: true)
        #expect(try await visible(store, .day("2026-10-19"), as: downstream) == ["L0", "L1", "L2"])
    }

    /// 没有等级的笔记：引擎读得到，下游 Agent 读不到；用户设定等级后按等级开放，设成 L4 则只有用户本人读得到。
    @Test func levelsSetByTheUserDecideWhoReadsANote() async throws {
        let store = try AmaiDatabase.inMemory()
        let id = try await store.createNote(scope: .category("work"), body: "手写的一段", by: .user)
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .sensitive, sensitiveConfirmed: true)
        try await authorizeEngine(store)
        func readers() async throws -> [Bool] {
            var result: [Bool] = []
            for principal in [downstream, local, cloudEngine, .owner] {
                result.append(!(try await store.notes(scope: .category("work"), as: principal).isEmpty))
            }
            return result
        }
        #expect(try await readers() == [false, true, true, true])
        try await store.setNotePrivacy(id: id, level: .personal)
        #expect(try await readers() == [true, true, true, true])
        #expect(try await store.notes(scope: .category("work"), as: downstream).first?.privacyBasis == .user)
        try await store.setNotePrivacy(id: id, level: .restricted)
        #expect(try await readers() == [false, true, true, true])
        try await store.setNotePrivacy(id: id, level: .cloudProhibited)
        #expect(try await readers() == [false, false, false, true])
        await #expect(throws: StoreError.notFound(kind: "note", id: "n-missing")) {
            try await store.setNotePrivacy(id: "n-missing", level: .personal)
        }
    }

    /// L4 只来自本地检测与用户：导入不能给笔记标 L4。
    @Test func importCannotMarkANoteCloudProhibited() async throws {
        let store = try AmaiDatabase.inMemory()
        await #expect(throws: StoreError.self) {
            _ = try await store.createNote(
                scope: .category("work"), body: "x", privacy: PrivacyVerdict(level: .cloudProhibited, basis: .rule("migration")), by: .importer
            )
        }
        #expect(try await store.rowCount("note") == 0)
    }
}

@Suite struct EvidenceAccessTests {
    struct Fixture {
        let store: AmaiDatabase
        let memory: String
        let personalActivity: String
        let restrictedActivity: String
        let prohibitedActivity: String
        let personalBlock: Int64
        let unclassifiedBlock: Int64
    }

    /// 一条 L1 的记忆，证据里各种等级都有（共 9 条）：
    /// 活动 L1、活动 L3、活动 L4、一条随后被删除的活动；
    /// 感知数据 o-c-0.0（一行 L1、一行未分类，应用 L1）、o-c-100.0（内容与应用都是 L2，覆盖范围）、o-c-200.0（内容与应用都是 L4）；
    /// 内容块 L1、内容块未分类。
    private func fixture() async throws -> Fixture {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "可以看的一行\n没分类的一行", levels: [.personal, nil], appLevel: .personal))
        _ = try await store.write(capture(100, text: "敏感的一行", levels: [.sensitive], app: "Bank", bundle: "com.example.bank", appLevel: .sensitive))
        _ = try await store.write(capture(
            200, text: "不能发给云端的一行", levels: [.cloudProhibited], app: "Vault", bundle: "com.example.vault", appLevel: .cloudProhibited
        ))
        let blocks = try await store.blockIds("o-c-0.0")
        let system = WriteAuthor.system("legacy:extraction")
        let personal = try await store.addActivity(activityWrite(0, privacy: fixed(.personal)), by: system)
        let restricted = try await store.addActivity(activityWrite(1000, privacy: fixed(.restricted)), by: system)
        let prohibited = try await store.addActivity(activityWrite(2000, privacy: fixed(.restricted)), by: system)
        try await store.setActivityPrivacy(id: prohibited, level: .cloudProhibited)
        let doomed = try await store.addActivity(activityWrite(3000, privacy: fixed(.personal)), by: system)
        let memory = try await store.createMemory(
            memoryWrite("有各种证据的记忆", privacy: fixed(.personal)),
            links: [
                LinkWrite(.activity(personal)), LinkWrite(.activity(restricted)), LinkWrite(.activity(prohibited)),
                LinkWrite(.activity(doomed)),
                LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-c-100.0"), role: .coverage),
                LinkWrite(.observation("o-c-200.0")),
                LinkWrite(.block(blocks[0])), LinkWrite(.block(blocks[1])),
            ],
            by: .importer
        ).id
        try await store.deleteActivity(id: doomed, by: .user)
        return Fixture(
            store: store, memory: memory, personalActivity: personal, restrictedActivity: restricted, prohibitedActivity: prohibited,
            personalBlock: blocks[0], unclassifiedBlock: blocks[1]
        )
    }

    @Test func ownerSeesAllEvidence() async throws {
        let f = try await fixture()
        let evidence = try #require(try await f.store.evidence(of: .memory(f.memory), as: .owner))
        #expect(evidence.links.count == 9)
        #expect(evidence.hiddenCount == 0)
        #expect(evidence.links.filter { $0.state == .sourceDeleted }.count == 1)
        // 关键证据在前。
        #expect(evidence.links.last?.role == .coverage)
        #expect(try await f.store.evidence(of: .memory("m-missing"), as: .owner) == nil)
    }

    /// 引擎：看不到的只有 L4 的活动与内容全是 L4 的感知数据；L3 的活动、未分类的内容块、失效的关联都拿得到，
    /// 并且知道还有几条它看不到的证据。
    @Test(arguments: engines)
    func enginesSeeEvidenceExceptCloudProhibited(_ engine: AccessPrincipal) async throws {
        let f = try await fixture()
        try await authorizeEngine(f.store)
        let evidence = try #require(try await f.store.evidence(of: .memory(f.memory), as: engine))
        #expect(evidence.links.count == 7)
        #expect(!evidence.links.contains { $0.target == .activity(f.prohibitedActivity) })
        #expect(!evidence.links.contains { $0.target == .observation("o-c-200.0") })
        #expect(evidence.links.contains { $0.target == .activity(f.restrictedActivity) })
        #expect(evidence.links.contains { $0.target == .block(f.unclassifiedBlock) })
        #expect(evidence.links.contains { $0.target == .observation("o-c-100.0") })
        #expect(evidence.links.contains { $0.state == .sourceDeleted })
        #expect(evidence.hiddenCount == 2)
        // 返回的每一条，用同一个主体去读都读得到；没返回的都读不到。
        #expect(try await f.store.activity(id: f.restrictedActivity, as: engine) != nil)
        #expect(try await f.store.activity(id: f.prohibitedActivity, as: engine) == nil)
        #expect(try await f.store.observation(id: "o-c-0.0", as: engine) != nil)
        #expect(try await f.store.observation(id: "o-c-200.0", as: engine) == nil)
    }

    /// 下游 Agent：每一类证据按它在那个范围的授权过滤；看不到的不返回，也不告诉它还有多少。
    @Test func downstreamAgentSeesOnlyEvidenceItMayRead() async throws {
        let f = try await fixture()
        await expectDenied("memory:work") { _ = try await f.store.evidence(of: .memory(f.memory), as: downstream) }

        // 只有记忆分区的授权：读得到记忆，但活动与感知数据一条都看不到。
        try await f.store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        var evidence = try #require(try await f.store.evidence(of: .memory(f.memory), as: downstream))
        #expect(evidence.links.isEmpty)
        #expect(evidence.hiddenCount == nil)

        try await f.store.setGrant(principal: downstream, scope: .activity, maxLevel: .personal)
        evidence = try #require(try await f.store.evidence(of: .memory(f.memory), as: downstream))
        // L3、L4 的活动与来源已删除的那条都不返回。
        #expect(evidence.links.map(\.target) == [.activity(f.personalActivity)])

        try await f.store.setGrant(principal: downstream, scope: .observation, maxLevel: .personal)
        evidence = try #require(try await f.store.evidence(of: .memory(f.memory), as: downstream))
        // 内容与应用都是 L2 / L4 的感知数据、未分类的内容块：不返回。
        #expect(Set(evidence.links.map(\.target)) == [.activity(f.personalActivity), .observation("o-c-0.0"), .block(f.personalBlock)])
        #expect(evidence.links.allSatisfy { $0.state == .valid })
        #expect(evidence.hiddenCount == nil)

        // 返回的每一条，用同一个主体去读都读得到；没返回的都读不到。
        #expect(try await f.store.observation(id: "o-c-0.0", as: downstream) != nil)
        #expect(try await f.store.observation(id: "o-c-100.0", as: downstream) == nil)
        #expect(try await f.store.observation(id: "o-c-200.0", as: downstream) == nil)
        #expect(try await f.store.activity(id: f.restrictedActivity, as: downstream) == nil)

        // 授权到最高（L2）：多出 L2 的那条感知数据；未分类的内容块、L3 与 L4 的仍然没有。
        try await f.store.setGrant(principal: downstream, scope: .observation, maxLevel: .sensitive, sensitiveConfirmed: true)
        try await f.store.setGrant(principal: downstream, scope: .activity, maxLevel: .sensitive, sensitiveConfirmed: true)
        evidence = try #require(try await f.store.evidence(of: .memory(f.memory), as: downstream))
        #expect(Set(evidence.links.map(\.target)) == [
            .activity(f.personalActivity), .observation("o-c-0.0"), .observation("o-c-100.0"), .block(f.personalBlock),
        ])
    }

    /// 起点本身看不到时，证据查询什么都不返回；没有授权时是明确的拒绝。
    @Test func evidenceOfAnInvisibleSourceIsNotReturned() async throws {
        let f = try await fixture()
        await expectDenied("engine", as: cloudEngine) { _ = try await f.store.evidence(of: .memory(f.memory), as: cloudEngine) }
        try await authorizeEngine(f.store)
        try await f.store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .sensitive, sensitiveConfirmed: true)

        // 记忆被调到 L3：下游 Agent 即使授权到最高也读不到；引擎照常。
        try await f.store.setMemoryPrivacy(id: f.memory, level: .restricted)
        #expect(try await f.store.evidence(of: .memory(f.memory), as: downstream) == nil)
        for engine in engines {
            #expect(try await f.store.evidence(of: .memory(f.memory), as: engine) != nil)
        }
        // 调到 L4：引擎也读不到，连同它的证据列表。
        try await f.store.setMemoryPrivacy(id: f.memory, level: .cloudProhibited)
        for engine in engines {
            #expect(try await f.store.evidence(of: .memory(f.memory), as: engine) == nil)
        }
        #expect(try await f.store.evidence(of: .memory(f.memory), as: .owner) != nil)

        // 活动的证据：下游 Agent 按活动记录的授权。
        try await f.store.addLinks(from: .activity(f.personalActivity), [LinkWrite(.observation("o-c-0.0"))], by: agent)
        await expectDenied("activity") { _ = try await f.store.evidence(of: .activity(f.personalActivity), as: downstream) }
        try await f.store.setGrant(principal: downstream, scope: .activity, maxLevel: .personal)
        // 没有感知数据的授权：活动读得到，它的证据看不到。
        #expect(try await f.store.evidence(of: .activity(f.personalActivity), as: downstream)?.links.isEmpty == true)
        #expect(try await f.store.evidence(of: .activity(f.restrictedActivity), as: downstream) == nil)
        for engine in engines {
            #expect(try await f.store.evidence(of: .activity(f.personalActivity), as: engine)?.links.count == 1)
            #expect(try await f.store.evidence(of: .activity(f.prohibitedActivity), as: engine) == nil)
        }
    }

    /// 反向查询：只返回这个主体看得到的活动与记忆。
    @Test func reverseLookupIsFilteredBySourceVisibility() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "被引用的一行", levels: [.personal], appLevel: .personal))
        let target = EvidenceTarget.observation("o-c-0.0")
        let link = [LinkWrite(target)]
        let system = WriteAuthor.system("legacy:extraction")
        let personal = try await store.addActivity(activityWrite(0, privacy: fixed(.personal)), links: link, by: system)
        let restricted = try await store.addActivity(activityWrite(1000, privacy: fixed(.restricted)), links: link, by: system)
        let prohibited = try await store.addActivity(activityWrite(2000, privacy: fixed(.restricted)), links: link, by: system)
        try await store.setActivityPrivacy(id: prohibited, level: .cloudProhibited)
        let work = try await store.createMemory(memoryWrite("工作记忆", privacy: fixed(.personal)), links: link + [LinkWrite(.activity(personal))], by: .importer).id
        let health = try await store.createMemory(memoryWrite("健康记忆", category: "health", privacy: fixed(.personal)), links: link, by: .importer).id
        let unclassified = try await store.createMemory(memoryWrite("没分类的记忆", privacy: fixed(nil)), links: link, by: .importer).id
        func sources(as principal: AccessPrincipal, _ target: EvidenceTarget = target) async throws -> Set<DerivedRef> {
            Set(try await store.references(to: target, as: principal).map(\.source))
        }

        #expect(try await sources(as: .owner) == [
            .activity(personal), .activity(restricted), .activity(prohibited), .memory(work), .memory(health), .memory(unclassified),
        ])
        // 引擎：L4 的活动之外的全部，包括 L3 的活动与没分类的记忆。云端引擎没有引擎授权时被拒绝。
        await expectDenied("engine", as: cloudEngine) { _ = try await sources(as: cloudEngine) }
        await expectDenied("engine", as: cloudEngine) { _ = try await sources(as: cloudEngine, .activity(personal)) }
        try await authorizeEngine(store)
        for engine in engines {
            #expect(try await sources(as: engine) == [
                .activity(personal), .activity(restricted), .memory(work), .memory(health), .memory(unclassified),
            ])
            #expect(try await sources(as: engine, .activity(personal)) == [.memory(work)])
        }

        // 下游 Agent 一个范围的授权都没有：拒绝。
        await expectDenied("activity") { _ = try await sources(as: downstream) }
        await expectDenied("memory:general") { _ = try await sources(as: downstream, .activity(personal)) }
        // 感知数据的授权不等于能看到谁引用了它。
        try await store.setGrant(principal: downstream, scope: .observation, maxLevel: .personal)
        await expectDenied("activity") { _ = try await sources(as: downstream) }

        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        // 同一分区里没分类的那条记忆不返回。
        #expect(try await sources(as: downstream) == [.memory(work)])
        #expect(try await sources(as: downstream, .activity(personal)) == [.memory(work)])
        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .personal)
        #expect(try await sources(as: downstream) == [.activity(personal), .memory(work)])
        try await store.setGrant(principal: downstream, scope: .memory("health"), maxLevel: .personal)
        #expect(try await sources(as: downstream) == [.activity(personal), .memory(work), .memory(health)])

        // 来源已删除的关联给用户本人与引擎，不给下游 Agent。
        try await store.deleteActivity(id: personal, by: .user)
        #expect(try await store.references(to: .activity(personal), as: .owner).map(\.state) == [.sourceDeleted])
        for engine in engines {
            #expect(try await store.references(to: .activity(personal), as: engine).count == 1)
        }
        #expect(try await store.references(to: .activity(personal), as: downstream).isEmpty)
    }

    /// 运行记录与删除预览只有用户本人可读。
    @Test func runRecordsAndErasePreviewAreOwnerOnly() async throws {
        let store = try AmaiDatabase.inMemory()
        try await authorizeEngine(store)
        try await store.beginRun(AgentRunStart(id: "run-1", mode: "incremental", executor: "native"))
        for principal in engines + [downstream] {
            await expectDenied("agent_run", as: principal) { _ = try await store.agentRun(id: "run-1", as: principal) }
            await expectDenied("agent_run", as: principal) { _ = try await store.runWrites(runId: "run-1", as: principal) }
            await expectDenied("erase_preview", as: principal) { _ = try await store.previewErase(from: at(0), to: at(1), as: principal) }
        }
        #expect(try await store.agentRun(id: "run-1", as: .owner) != nil)
    }
}
