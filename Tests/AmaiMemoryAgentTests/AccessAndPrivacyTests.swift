import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

// 访问主体与隐私等级。
//
// 记忆生成 Agent 只以 Amai 自己的引擎运行：本机模型（`.onDevice`）或用户选定的云端模型（`.cloudEngine`）。
// 两者读得到的范围相同——L4 之外的全部，包括尚未分类的——区别是云端引擎要有用户选定它时写下的授权。
// 下游 Agent（`.external`）不运行这个任务，它的可见范围由存储层与对外 MCP 的测试覆盖。
// 所以这里"读不到的内容"一律是 L4，"没有授权的主体"是还没有被用户选定的云端引擎。

@Suite struct ReadAccessTests {
    /// 五条活动、五条记忆，等级各不相同（其中一条是用户设定的 L4）；另有一条未分级的。
    private func seeded() async throws -> (store: AmaiDatabase, activities: [String: String], memories: [String: String]) {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-open", lines: [("公开的发布说明", .shareable), ("工资条 实发一万二", .sensitive)])
        let blocks = try await Fixture.blocks(store, "obs-open")
        var activities: [String: String] = [:]
        var memories: [String: String] = [:]
        func level(_ level: PrivacyLevel?) -> DerivedPrivacy {
            guard let level else { return .inherited(floor: .none) }
            return .fixed(PrivacyVerdict(level: level, basis: level == .cloudProhibited ? .user : .rule("test")))
        }
        let levels: [(String, PrivacyLevel)] = [
            ("public", .shareable), ("personal", .personal), ("sensitive", .sensitive), ("restricted", .restricted), ("prohibited", .cloudProhibited),
        ]
        for (index, (name, value)) in levels.enumerated() {
            // L4 只有用户本人能给。
            let author: WriteAuthor = value == .cloudProhibited ? .user : .importer
            activities[name] = try await store.upsertActivity(
                ActivityWrite(day: "2026-10-19", start: Fixture.at(Double(index) * 20), end: Fixture.at(Double(index) * 20 + 15), title: "活动 \(name)", summary: "摘要 \(name)", category: "work", privacy: level(value)),
                links: name == "personal" ? [LinkWrite(.block(blocks[0])), LinkWrite(.block(blocks[1]))] : [], by: author
            ).id
            memories[name] = try await store.createMemory(
                MemoryWrite(category: "work", section: "Amai", text: "记忆 \(name) 的内容", privacy: level(value)), by: author
            ).id
        }
        activities["unclassified"] = try await store.upsertActivity(
            ActivityWrite(day: "2026-10-19", start: Fixture.at(110), end: Fixture.at(118), title: "活动 unclassified", summary: "", category: "work", privacy: level(nil)), by: .importer
        ).id
        memories["unclassified"] = try await store.createMemory(
            MemoryWrite(category: "work", section: "Amai", text: "记忆 unclassified 的内容", privacy: level(nil)), by: .importer
        ).id
        memories["health"] = try await store.createMemory(
            MemoryWrite(category: "health", section: "健康关注", text: "记忆 health 的内容", privacy: level(.personal)), by: .importer
        ).id
        return (store, activities, memories)
    }

    /// 还没有被用户选定的云端模型：每个读取工具都给出明确的拒绝，而不是空结果。
    @Test func anUnselectedCloudEngineIsRefusedByEveryReadTool() async throws {
        let (store, activities, memories) = try await seeded()
        let session = try await Session(store, cloud: true, authorized: false)
        let results = await session.calls([
            .init("search_activities"),
            .init("get_activity", argumentsJSON: Fixture.json(["id": activities["public"]!])),
            .init("search_memories"),
            .init("get_memory", argumentsJSON: Fixture.json(["id": memories["public"]!])),
            .init("get_memory_evidence", argumentsJSON: Fixture.json(["id": memories["public"]!])),
            .init("get_memory_evidence", argumentsJSON: Fixture.json(["id": "a:\(activities["public"]!)"])),
        ])
        for result in results {
            #expect(result.outcome == .toolError, "\(result.text)")
            #expect(result.text.contains("授权"), "\(result.text)")
            #expect(!result.text.contains("public"))
        }
        #expect(await session.ledger.disclosure == .nothing)
    }

    /// 引擎（本机或已选定的云端模型）读得到 L4 之外的全部，包括 L3、未分级的与各个分区；读不到 L4，
    /// 读不到与不存在得到同一句话；读取记录跟着升高。
    @Test(arguments: [false, true])
    func theEngineReadsEverythingButL4AndTheLedgerFollows(cloud: Bool) async throws {
        let (store, activities, memories) = try await seeded()
        let session = try await Session(store, cloud: cloud)
        let listed = await session.call("search_activities")
        for visible in ["public", "personal", "sensitive", "restricted", "unclassified"] { #expect(listed.text.contains("活动 \(visible)")) }
        #expect(!listed.text.contains("活动 prohibited") && !listed.text.contains("摘要 prohibited"))
        #expect(listed.text.contains("未分级") && listed.text.contains("L3"))
        #expect(await session.ledger.disclosure == Disclosure(maxLevel: .restricted, includesUnclassified: true))
        let found = await session.call("search_memories")
        for visible in ["public", "personal", "sensitive", "restricted", "unclassified", "health"] { #expect(found.text.contains("记忆 \(visible)")) }
        #expect(!found.text.contains("记忆 prohibited"))

        let other = try await Session(store, cloud: cloud)
        #expect(await other.call("get_memory", ["id": memories["personal"]!]).text.contains("记忆 personal 的内容"))
        #expect(await other.ledger.disclosure == Disclosure(maxLevel: .personal))
        let missingActivity = await other.call("get_activity", ["id": "1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"])
        let missingMemory = await other.call("get_memory", ["id": "m-00000000"])
        #expect(await other.call("get_activity", ["id": activities["prohibited"]!]).text == missingActivity.text)
        #expect(await other.call("get_memory", ["id": memories["prohibited"]!]).text == missingMemory.text)
        #expect(await other.call("get_memory_evidence", ["id": memories["prohibited"]!]).outcome == .toolError)
        #expect(await other.ledger.disclosure == Disclosure(maxLevel: .personal))

        // 证据：两块都读得到。
        let evidence = await other.call("get_memory_evidence", ["id": "a:\(activities["personal"]!)"])
        let blocks = try await Fixture.blocks(store, "obs-open")
        #expect(evidence.text.contains("[b:\(blocks[0])]") && evidence.text.contains("[b:\(blocks[1])]"))
        // 内容块的原文只有在这次运行确认过它的位置之后才显示。
        #expect(!evidence.text.contains("工资条"))
        _ = await other.call("get_observation", ["id": "obs-open"])
        let located = await other.call("get_memory_evidence", ["id": "a:\(activities["personal"]!)"])
        #expect(located.text.contains("工资条") && located.text.contains("公开的发布说明"))
        #expect(await other.ledger.disclosure.maxLevel == .sensitive)
    }

    @Test func searchFiltersAndPages() async throws {
        let (store, _, _) = try await seeded()
        let session = try await Session(store)
        #expect(await session.call("search_activities", ["keywords": "personal"]).text.contains("活动 personal"))
        #expect(!(await session.call("search_activities", ["keywords": "personal"]).text.contains("活动 public")))
        let ranged = await session.call("search_activities", ["from": Fixture.time(18), "to": Fixture.time(36)])
        #expect(ranged.text.contains("活动 personal") && !ranged.text.contains("活动 sensitive") && !ranged.text.contains("活动 public"))
        #expect(await session.call("search_activities", ["from": "明天"]).outcome == .toolError)
        #expect(await session.call("search_memories", ["categories": ["health"]]).text.contains("记忆 health"))
        #expect(await session.call("search_memories", ["section": "不存在的小节"]).text.contains("没有符合条件"))

        // 结果太长时在条目的边界上停，并告诉模型怎么继续。
        let first = await session.calls([.init("search_memories", argumentsJSON: "{}")], resultBudget: 220)[0]
        let marker = try #require(first.text.firstMatch(of: /offset=(\d+)/))
        let offset = try #require(Int(marker.output.1))
        #expect(offset > 0 && offset < 5)
        let rest = await session.call("search_memories", ["offset": offset])
        let all = await session.call("search_memories")
        for line in all.text.split(separator: "\n") where line.hasPrefix("[m-") {
            #expect(first.text.contains(line) != rest.text.contains(line), "\(line)")
        }
    }
}

@Suite struct WriteAccessTests {
    private func seeded() async throws -> (store: AmaiDatabase, blocks: [Int64]) {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-mixed", lines: [("评审会议纪要 第二版", .personal), ("密码 不发给云端的一行", .cloudProhibited)])
        // 换一个应用：窗口元数据按"应用 + 标题"共用，同一个应用的等级会跟着第一条走。
        try await Fixture.observe(
            store, minute: 12, id: "obs-secret", lines: [("只有不能外发的内容", .cloudProhibited)],
            app: "Vault", bundle: "com.example.vault", appLevel: .cloudProhibited
        )
        return (store, try await Fixture.blocks(store, "obs-mixed"))
    }

    /// 引擎不能引用它读不到的证据（L4）——存在与否对它不可区分。
    @Test(arguments: [false, true])
    func theEngineCannotCiteWhatItCannotRead(cloud: Bool) async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store, cloud: cloud)
        func activity(_ evidence: [String]) -> [String: Any] {
            ["start": Fixture.time(5), "end": Fixture.time(30), "title": "整理评审会议纪要", "category": "work", "privacy_level": 1, "evidence": evidence]
        }
        let before = try await DerivedCounts(store)
        // 整条感知数据都读不到。
        let hidden = await session.call("upsert_activity", activity(["o:obs-secret"]))
        try await session.expectRejected(hidden, "evidence_not_found")
        let absent = await session.call("upsert_activity", activity(["o:no-such-observation"]))
        #expect(hidden.text.replacingOccurrences(of: "obs-secret", with: "X") == absent.text.replacingOccurrences(of: "no-such-observation", with: "X"))
        // 感知数据读得到，但这个内容块是 L4。
        try await session.expectRejected(await session.call("upsert_activity", activity(["o:obs-mixed", "b:\(blocks[1])"])), "evidence_unverified")
        // 整条引用也不行：里面有它读不到的内容。
        try await session.expectRejected(await session.call("upsert_activity", activity(["o:obs-mixed"])), "evidence_partially_hidden")
        #expect(try await DerivedCounts(store) == before)

        let visible = await session.call("upsert_activity", activity(["o:obs-mixed", "b:\(blocks[0])"]))
        try await session.expectAccepted(visible)
        #expect(try await store.activity(id: try activityID(in: visible), as: .owner)?.privacyLevel == .personal)
    }

    /// 内容块在这次运行里确认过位置之后被用户调成 L4：下一次引用时会被发现。
    @Test func evidenceIsRecheckedAtEveryWrite() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        func activity(_ start: Double, _ evidence: [String]) -> [String: Any] {
            ["start": Fixture.time(start), "end": Fixture.time(start + 10), "title": "整理评审会议纪要", "category": "work", "privacy_level": 1, "evidence": evidence]
        }
        try await session.expectAccepted(await session.call("upsert_activity", activity(5, ["o:obs-mixed", "b:\(blocks[0])"])))
        _ = try await store.setBlockPrivacy(ids: [blocks[0]], level: .cloudProhibited, basis: .user)
        try await session.expectRejected(await session.call("upsert_activity", activity(40, ["b:\(blocks[0])"])), "evidence_not_found")
    }

    /// 存储层的写入接口不带访问主体：引擎读不到的记忆与活动（L4）不能被修改。
    @Test(arguments: [false, true])
    func theEngineCannotModifyWhatItCannotRead(cloud: Bool) async throws {
        let (store, blocks) = try await seeded()
        let prohibited = PrivacyVerdict(level: .cloudProhibited, basis: .user)
        let hidden = try await store.createMemory(
            MemoryWrite(category: "work", section: "Amai", text: "一条 L4 的记忆", privacy: .fixed(prohibited)), by: .user
        ).id
        let other = try await store.createMemory(
            MemoryWrite(category: "work", section: "Amai", text: "一条 L1 的记忆", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .rule("test")))), by: .importer
        ).id
        let hiddenActivity = try #require(try await store.upsertActivity(
            ActivityWrite(day: "2026-10-19", start: Fixture.at(40), end: Fixture.at(50), title: "一条 L4 的活动", summary: "", category: "work", privacy: .fixed(prohibited)), by: .user
        ).id)
        let session = try await Session(store, cloud: cloud)
        let evidence = ["o:obs-mixed", "b:\(blocks[0])"]

        try await session.expectRejected(await session.call("update_memory", ["id": hidden, "privacy_level": 1, "text": "改写读不到的记忆", "evidence": evidence]), "not_found")
        try await session.expectRejected(await session.call("retire_memory", ["id": hidden, "evidence": evidence]), "not_found")
        try await session.expectRejected(await session.call("merge_memories", ["keep": other, "merge": [hidden]]), "not_found")
        try await session.expectRejected(await session.call("merge_memories", ["keep": hidden, "merge": [other]]), "not_found")
        try await session.expectRejected(await session.call("upsert_activity", [
            "id": hiddenActivity, "start": Fixture.time(40), "end": Fixture.time(50), "title": "改写读不到的活动", "category": "work", "privacy_level": 1,
        ]), "not_found")
        #expect(try await store.memory(id: hidden, as: .owner)?.text == "一条 L4 的记忆")
        #expect(try await store.activity(id: hiddenActivity, as: .owner)?.title == "一条 L4 的活动")
        #expect(try await DerivedCounts(store).memories == 2)

        // 读得到的证据：照常写入，任何分区都可以。
        try await session.expectAccepted(await session.call("create_memory", [
            "category": "goals", "section": "计划", "text": "评审会议纪要定稿后进入第二阶段", "privacy_level": 1, "evidence": evidence,
        ]))
    }
}

@Suite struct PrivacyLevelTests {
    private func seeded() async throws -> (store: AmaiDatabase, blocks: [Int64]) {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-levels", lines: [
            ("发布说明 第一版", .shareable), ("项目排期 十二月上线", .personal), ("体检报告 预约", .sensitive), ("刚入库还没有等级的一行", nil),
        ], title: "notes", appLevel: nil, titleLevel: nil)
        return (store, try await Fixture.blocks(store, "obs-levels"))
    }

    private func activity(level: Int, block: Int64, start: Double = 5) -> [String: Any] {
        ["start": Fixture.time(start), "end": Fixture.time(start + 10), "title": "整理项目资料", "category": "work",
         "privacy_level": level, "evidence": ["o:obs-levels", "b:\(block)"]]
    }

    /// 模型声明的等级生效；证据还没有等级时同样生效（未分类的证据不参与派生数据的等级）。
    @Test(arguments: [false, true])
    func theDeclaredLevelTakesEffect(cloud: Bool) async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store, cloud: cloud)
        let onUnclassified = await session.call("upsert_activity", activity(level: 2, block: blocks[3], start: 70))
        try await session.expectAccepted(onUnclassified)
        #expect(try await store.activity(id: try activityID(in: onUnclassified), as: .owner)?.privacyLevel == .sensitive)
        for (index, level) in [0, 1, 2].enumerated() {
            let result = await session.call("upsert_activity", activity(level: level, block: blocks[0], start: Double(5 + index * 20)))
            try await session.expectAccepted(result)
            #expect(result.text.contains("等级 L\(level)。"))
            let record = try #require(try await store.activity(id: try activityID(in: result), as: .owner))
            #expect(record.privacyLevel?.rawValue == level && record.privacyBasis == .inherited)
        }
        let memory = await session.call("create_memory", [
            "category": "work", "section": "Amai", "text": "第一版发布说明已经写好", "privacy_level": 2, "evidence": ["b:\(blocks[0])"],
        ])
        try await session.expectAccepted(memory)
        #expect(try await store.memory(id: try memoryID(in: memory), as: .owner)?.privacyLevel == .sensitive)
    }

    /// 引用了已经分级为更高等级的证据：等级被抬高，并把实际生效的等级告诉模型。
    @Test func higherEvidenceRaisesTheLevel() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let result = await session.call("upsert_activity", activity(level: 0, block: blocks[2]))
        try await session.expectAccepted(result)
        #expect(result.text.contains("实际生效的等级是 L2") && result.text.contains("L0"))
        #expect(try await store.activity(id: try activityID(in: result), as: .owner)?.privacyLevel == .sensitive)

        let memory = await session.call("create_memory", [
            "category": "work", "section": "Amai", "text": "项目计划在十二月上线", "privacy_level": 0, "evidence": ["b:\(blocks[1])"],
        ])
        #expect(memory.text.contains("实际生效的等级是 L1"))
        #expect(try await store.memory(id: try memoryID(in: memory), as: .owner)?.privacyLevel == .personal)
    }

    /// 等级只能在 0–3 里声明，不能不给，也没有别的途径指定等级、依据或写入者。
    @Test func theLevelCannotBeOmittedForgedOrSetAnyOtherWay() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        var arguments = activity(level: 1, block: blocks[0])
        for bad in [4, -1, 99] as [Any] + ["1", 1.5, NSNull()] {
            arguments["privacy_level"] = bad
            #expect(await session.call("upsert_activity", arguments).outcome == .invalidArguments, "\(bad)")
        }
        arguments["privacy_level"] = nil
        #expect(await session.call("upsert_activity", arguments).outcome == .invalidArguments)
        for field in ["privacy_basis", "origin", "author", "principal", "user_edited_at", "confirmed"] {
            var forged = activity(level: 1, block: blocks[0])
            forged[field] = "user"
            #expect(await session.call("upsert_activity", forged).outcome == .invalidArguments, "\(field)")
            #expect(await session.call("create_memory", [
                "category": "work", "section": "Amai", "text": "第一版发布说明已经写好", "privacy_level": 1, "evidence": ["o:obs-levels"], field: "user",
            ]).outcome == .invalidArguments, "\(field)")
        }
        let counts = try await DerivedCounts(store)
        #expect(counts.activities == 0 && counts.memories == 0)
        // 绕过参数定义直接调用 `MemoryWriter`：同样被拒绝（L4 不由模型声明）。
        let direct = try await session.writer.upsertActivity(
            ActivityDraft(start: Fixture.at(5), end: Fixture.at(15), title: "整理项目资料", category: "work", privacyLevel: 4, evidence: ["o:obs-levels", "b:\(blocks[0])"]),
            as: session.principal
        )
        guard case .rejected(_, let rejection) = direct else {
            Issue.record("level 4 was accepted")
            return
        }
        #expect(rejection.code == "invalid_privacy_level")
    }

    /// 写入之后提醒模型给还没有等级的证据定级。
    @Test func unclassifiedEvidenceIsPointedOut() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let result = await session.call("upsert_activity", activity(level: 1, block: blocks[3]))
        try await session.expectAccepted(result)
        #expect(result.text.contains("b:\(blocks[3])") && result.text.contains("classify_content"))
        // 证据定级之后，这条活动的等级 = max(声明的等级, 证据的等级)。
        try await session.expectAccepted(await session.call("classify_content", ["items": [["ref": "b:\(blocks[3])", "level": 0]]]))
        #expect(try await store.activity(id: try activityID(in: result), as: .owner)?.privacyLevel == .personal)
    }
}

@Suite struct ClassifyContentTests {
    private func seeded() async throws -> (store: AmaiDatabase, blocks: [Int64]) {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-new", lines: [
            ("周会纪要 十月第三周", nil), ("工资条 实发一万二", nil), ("用户自己定过等级的一行", nil), ("不发给云端的一行", .cloudProhibited),
        ], title: "周会纪要.md", appLevel: nil, titleLevel: nil)
        return (store, try await Fixture.blocks(store, "obs-new"))
    }

    private func block(_ store: AmaiDatabase, _ id: Int64) async throws -> ObservationBlock {
        try #require(try await store.observation(id: "obs-new", as: .owner)?.blocks.first { $0.id == id })
    }

    @Test func writesLevelsBackToBlocksAndWindowMetadata() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let result = await session.call("classify_content", ["items": [
            ["ref": "o:obs-new", "level": 1], ["ref": "b:\(blocks[0])", "level": 1], ["ref": "[b:\(blocks[1])]", "level": 2],
        ]])
        try await session.expectAccepted(result)
        #expect(result.text.contains("2 个内容块") && result.text.contains("1 条感知数据"))
        #expect(try await block(store, blocks[0]).privacyLevel == .personal)
        #expect(try await block(store, blocks[1]).privacyLevel == .sensitive)
        // 依据里带着模型的标识，之后可以按模型重新分级。
        #expect(try await block(store, blocks[0]).privacyBasis == .auto(version: "llm:scripted"))
        // 没有点到的内容块保持未分级。
        #expect(try await block(store, blocks[2]).privacyLevel == nil)
        let detail = try #require(try await store.observation(id: "obs-new", as: .owner))
        #expect(detail.appPrivacyLevel == .personal && detail.titlePrivacyLevel == .personal)
        #expect(try await session.audit() == [AgentRunWrite(targetKind: "classification", targetId: nil, operation: "classify", accepted: true)])
    }

    /// 用户设定过的等级不被覆盖，并告诉模型有几项保持原样。
    @Test func userChoicesArePreserved() async throws {
        let (store, blocks) = try await seeded()
        _ = try await store.setBlockPrivacy(ids: [blocks[2]], level: .sensitive, basis: .user)
        _ = try await store.setContextPrivacy(observationId: "obs-new", field: .title, level: .sensitive, basis: .user)
        let session = try await Session(store)
        let result = await session.call("classify_content", ["items": [
            ["ref": "o:obs-new", "level": 0], ["ref": "b:\(blocks[2])", "level": 0], ["ref": "b:\(blocks[0])", "level": 0],
        ]])
        try await session.expectAccepted(result)
        #expect(result.text.contains("2 项保持原样"))
        #expect(try await block(store, blocks[2]).privacyLevel == .sensitive)
        #expect(try await block(store, blocks[2]).privacyBasis == .user)
        #expect(try await block(store, blocks[0]).privacyLevel == .shareable)
        let detail = try #require(try await store.observation(id: "obs-new", as: .owner))
        #expect(detail.titlePrivacyLevel == .sensitive && detail.appPrivacyLevel == .shareable)
    }

    /// 只能给这次运行的主体读得到的内容定级。
    @Test func onlyReadableContentCanBeClassified() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        // 没有确认过位置的内容块。
        try await session.expectRejected(await session.call("classify_content", ["items": [["ref": "b:\(blocks[0])", "level": 1]]]), "evidence_unverified")
        // 读不到的内容块（L4）与不存在的感知数据：个别条目失败，其余照常生效，并逐条说明。
        let mixed = await session.call("classify_content", ["items": [
            ["ref": "o:obs-new", "level": 1], ["ref": "b:\(blocks[3])", "level": 0], ["ref": "o:no-such", "level": 1], ["ref": "b:\(blocks[0])", "level": 1],
        ]])
        try await session.expectAccepted(mixed)
        #expect(mixed.text.contains("没有处理的") && mixed.text.contains("b:\(blocks[3])") && mixed.text.contains("o:no-such"))
        #expect(try await block(store, blocks[3]).privacyLevel == .cloudProhibited)
        #expect(try await block(store, blocks[0]).privacyLevel == .personal)
        // 全部读不到：整次调用被拒绝。
        try await session.expectRejected(await session.call("classify_content", ["items": [["ref": "o:no-such", "level": 1]]]), "evidence_not_found")

        // 还没有被用户选定的云端模型：什么都不能定级。
        let unselected = try await Session(store, cloud: true, authorized: false)
        let refused = await unselected.call("classify_content", ["items": [["ref": "o:obs-new", "level": 0], ["ref": "b:\(blocks[2])", "level": 0]]])
        #expect(refused.outcome == .toolError)
        #expect(try await block(store, blocks[2]).privacyLevel == nil)
    }

    /// 模型只能首次定级与调高，不能调低（2026-11-27 确认）：调低只能由用户操作。
    @Test func theModelCannotLowerALevel() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        _ = await session.call("get_observation", ["id": "obs-new"])
        try await session.expectAccepted(await session.call("classify_content", ["items": [
            ["ref": "b:\(blocks[0])", "level": 2], ["ref": "o:obs-new", "level": 2],
        ]]))
        // 第二次（同一个或另一个模型）给出更低的等级：保持原样，并告诉模型。
        let lower = await session.call("classify_content", ["items": [["ref": "b:\(blocks[0])", "level": 0], ["ref": "o:obs-new", "level": 1]]])
        try await session.expectAccepted(lower)
        #expect(lower.text.contains("项保持原样") && lower.text.contains("调低由用户操作"))
        #expect(try await block(store, blocks[0]).privacyLevel == .sensitive)
        let detail = try #require(try await store.observation(id: "obs-new", as: .owner))
        #expect(detail.appPrivacyLevel == .sensitive && detail.titlePrivacyLevel == .sensitive)
        // 同样的等级也不改写（依据保持第一次的）；更高的等级照常生效。
        try await session.expectAccepted(await session.call("classify_content", ["items": [["ref": "b:\(blocks[0])", "level": 3]]]))
        #expect(try await block(store, blocks[0]).privacyLevel == .restricted)
        // 用户可以调低。
        _ = try await store.setBlockPrivacy(ids: [blocks[0]], level: .shareable, basis: .user)
        #expect(try await block(store, blocks[0]).privacyLevel == .shareable)
    }

    @Test func malformedItemsRejectTheWholeCall() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let valid: [String: Any] = ["ref": "o:obs-new", "level": 1]
        // 等级不在 0–3、条数超限、缺字段：参数校验时就被拒绝。
        for items in [[["ref": "o:obs-new", "level": 4]], [["ref": "o:obs-new"]], [], Array(repeating: valid, count: 51)] as [[[String: Any]]] {
            #expect(await session.call("classify_content", ["items": items]).outcome == .invalidArguments)
        }
        try await session.expectRejected(await session.call("classify_content", ["items": [valid, ["ref": "b:1; DROP TABLE block", "level": 1]]]), "invalid_evidence_ref")
        try await session.expectRejected(await session.call("classify_content", ["items": [valid, ["ref": "a:1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071", "level": 1]]]), "evidence_kind_not_allowed")
        // 整次调用被拒绝时，合格的那一项也没有生效。
        #expect(try await store.observation(id: "obs-new", as: .owner)?.appPrivacyLevel == nil)
        #expect(try await block(store, blocks[0]).privacyLevel == nil)
    }

    /// 给证据定级之后，引用它的活动与记忆的等级随之升高。
    @Test func classificationPropagatesToDerivedData() async throws {
        let (store, blocks) = try await seeded()
        _ = try await store.setBlockPrivacy(ids: [blocks[0]], level: .shareable, basis: .auto(version: "test"))
        let session = try await Session(store)
        let activity = try activityID(in: await session.call("upsert_activity", [
            "start": Fixture.time(5), "end": Fixture.time(30), "title": "整理周会纪要", "category": "work", "privacy_level": 0,
            "evidence": ["o:obs-new", "b:\(blocks[0])"],
        ]))
        #expect(try await store.activity(id: activity, as: .owner)?.privacyLevel == .shareable)
        try await session.expectAccepted(await session.call("classify_content", ["items": [["ref": "b:\(blocks[0])", "level": 2]]]))
        #expect(try await store.activity(id: activity, as: .owner)?.privacyLevel == .sensitive)
    }
}
