import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

/// `upsert_activity` 的每条校验：接受与拒绝各有用例；被拒绝时数据库没有改动，审计里有一条只含代码的记录。
@Suite struct ActivityWriteTests {
    /// 一条已分级的感知数据（两个内容块），运行范围是 03:00–05:00。
    private func seeded() async throws -> (store: AmaiDatabase, blocks: [Int64]) {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-plan", lines: [
            ("重构方案 第九节 数据迁移与回滚", .personal), ("记忆迁移 P4 导入 P6 切换", .personal),
        ], title: "refactor-plan.md")
        return (store, try await Fixture.blocks(store, "obs-plan"))
    }

    private func activity(
        start: Double = 5, end: Double = 30, title: String = "修改重构方案的数据迁移一节",
        summary: String = "调整了迁移的三个步骤，补充了回滚方式", evidence: [String]? = ["o:obs-plan"], level: Int = 1,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var arguments: [String: Any] = [
            "start": Fixture.time(start), "end": Fixture.time(end), "title": title, "summary": summary,
            "privacy_level": level,
        ]
        if let evidence { arguments["evidence"] = evidence }
        return arguments.merging(extra) { _, new in new }
    }

    // MARK: 接受

    @Test func createsAnActivityWithBlockEvidence() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let result = await session.call("upsert_activity", activity(evidence: ["o:obs-plan", "b:\(blocks[0])", "b:\(blocks[1])"]))
        try await session.expectAccepted(result)
        #expect(result.text.contains("已新建活动"))
        #expect(result.text.contains("等级 L1"))
        let id = try activityID(in: result)

        let record = try #require(try await store.activity(id: id, as: .owner))
        #expect(record.title == "修改重构方案的数据迁移一节")
        #expect(record.day == "2026-10-19")
        #expect(record.start == Fixture.at(5) && record.end == Fixture.at(30))
        #expect(record.origin == "agent:\(session.runID)")
        #expect(record.status == .closed)
        // 涉及的应用取自证据，不由模型填写。
        #expect(record.apps == ["com.apple.dt.Xcode"])
        #expect(record.privacyLevel == .personal && record.privacyBasis == .inherited)
        // 同时给出了内容块与它所在的感知数据：关联只落在内容块上，感知数据只用来定位。
        let links = try #require(try await store.evidence(of: .activity(id), as: .owner)).links
        #expect(Set(links.map(\.target)) == [.block(blocks[0]), .block(blocks[1])])
        #expect(links.allSatisfy { $0.role == .key && $0.createdBy == "agent:\(session.runID)" })
        #expect(try await session.audit() == [AgentRunWrite(targetKind: "activity", targetId: id, operation: "create", accepted: true)])
    }

    @Test func citingAWholeObservationLinksTheObservation() async throws {
        let (store, _) = try await seeded()
        let session = try await Session(store)
        let result = await session.call("upsert_activity", activity())
        try await session.expectAccepted(result)
        let links = try #require(try await store.evidence(of: .activity(try activityID(in: result)), as: .owner)).links
        #expect(links.map(\.target) == [.observation("obs-plan")])
    }

    /// 更新：标识不变，时间可以延长，状态可以从进行中变成结束；补充证据不是必须的。
    @Test func updatesByIdAndKeepsTheIdentifier() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let created = await session.call("upsert_activity", activity(extra: ["status": "open"]))
        let id = try activityID(in: created)
        #expect(try await store.activity(id: id, as: .owner)?.status == .open)

        let updated = await session.call("upsert_activity", activity(
            end: 45, summary: "调整了迁移的三个步骤，补充了回滚方式，并写了验收标准", evidence: ["b:\(blocks[1])"],
            extra: ["id": "a:\(id.lowercased())", "status": "closed"]
        ))
        try await session.expectAccepted(updated)
        #expect(updated.text.contains("已更新活动 [a:\(id)]"))
        let record = try #require(try await store.activity(id: id, as: .owner))
        #expect(record.end == Fixture.at(45) && record.status == .closed)
        #expect(record.summary.hasSuffix("并写了验收标准"))
        #expect(try await DerivedCounts(store).activities == 1)
        // 原样再写一遍：没有改动。
        let again = await session.call("upsert_activity", activity(
            end: 45, summary: "调整了迁移的三个步骤，补充了回滚方式，并写了验收标准", evidence: nil, extra: ["id": id, "status": "closed"]
        ))
        #expect(again.text.contains("没有改动"))
    }

    /// 在这次运行之前开始、现在还在继续的活动可以延续（开始时间早于运行范围，但在回看的范围之内）。
    @Test func anActivityThatBeganBeforeTheRunCanContinue() async throws {
        let (store, _) = try await seeded()
        let session = try await Session(store)
        let result = await session.call("upsert_activity", activity(start: -90, end: 30))
        try await session.expectAccepted(result)
    }

    // MARK: 证据

    @Test func aNewActivityNeedsEvidence() async throws {
        let (store, _) = try await seeded()
        let session = try await Session(store)
        for evidence in [nil, [String]()] as [[String]?] {
            let result = await session.call("upsert_activity", activity(evidence: evidence))
            try await session.expectRejected(result, "missing_evidence")
        }
        #expect(try await DerivedCounts(store).activities == 0)
        // 审计：两条被拒绝的记录，没有标识，没有内容。
        let audit = try await session.audit()
        #expect(audit == Array(repeating: AgentRunWrite(targetKind: "activity", targetId: nil, operation: "create", accepted: false, rejectReason: "missing_evidence"), count: 2))
    }

    /// 内容块的标识是小整数，凭印象填一个也可能真的存在：没有在这次运行里确认过位置的内容块不能引用。
    @Test func aBlockMustBeLocatedInThisRunBeforeItCanBeCited() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let before = try await DerivedCounts(store)
        let blind = await session.call("upsert_activity", activity(evidence: ["b:\(blocks[0])"]))
        try await session.expectRejected(blind, "evidence_unverified")
        #expect(blind.text.contains("o:"))
        #expect(try await DerivedCounts(store) == before)

        // 连同它所在的感知数据一起给出：通过。之后同一条感知数据里的内容块可以单独引用。
        let anchored = await session.call("upsert_activity", activity(evidence: ["o:obs-plan", "b:\(blocks[0])"]))
        try await session.expectAccepted(anchored)
        let alone = await session.call("upsert_activity", activity(start: 40, end: 60, title: "整理迁移步骤的验收标准", evidence: ["b:\(blocks[1])"]))
        try await session.expectAccepted(alone)
    }

    /// 读取工具把内容块返回给模型时记下它的位置之后（`ObservationTools` 接入 `RunEvidenceIndex.note` 之后的行为），
    /// 内容块可以直接引用。
    @Test func blocksNotedByAReadToolCanBeCitedDirectly() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        await session.evidence.note(try #require(try await store.observation(id: "obs-plan", as: session.principal)))
        let result = await session.call("upsert_activity", activity(evidence: ["b:\(blocks[0])"]))
        try await session.expectAccepted(result)
    }

    @Test func forgedAndMissingEvidenceIsRejected() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let before = try await DerivedCounts(store)
        let cases: [([String], String)] = [
            (["o:no-such-observation"], "evidence_not_found"),
            // 感知数据存在，但这个内容块不在其中。
            (["o:obs-plan", "b:999999"], "evidence_unverified"),
            (["b:1; DROP TABLE activity"], "invalid_evidence_ref"),
            (["o:../../etc/passwd"], "invalid_evidence_ref"),
            (["memory:m-1a2b3c4d"], "invalid_evidence_ref"),
            (["o:obs-plan", "b:\(blocks[0])", "第 3 块"], "invalid_evidence_ref"),
            // 活动不能引用活动。
            (["a:1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"], "evidence_kind_not_allowed"),
        ]
        for (evidence, code) in cases {
            let result = await session.call("upsert_activity", activity(evidence: evidence))
            try await session.expectRejected(result, code)
            // 写错的标识不回显给模型。
            #expect(!result.text.contains("DROP") && !result.text.contains("passwd"))
        }
        #expect(try await DerivedCounts(store) == before)
    }

    /// 感知数据里有这个主体读不到的内容时不能整条引用：整条引用会让活动继承它没有看到的那部分的等级。
    @Test func aPartiallyHiddenObservationCannotBeCitedAsAWhole() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-mixed", lines: [("评审会议纪要 第二版", .personal), ("不发给云端的内容", .cloudProhibited)])
        let visible = try await Fixture.blocks(store, "obs-mixed")[0]
        let session = try await Session(store)
        let whole = await session.call("upsert_activity", activity(evidence: ["o:obs-mixed"]))
        try await session.expectRejected(whole, "evidence_partially_hidden")
        let precise = await session.call("upsert_activity", activity(evidence: ["o:obs-mixed", "b:\(visible)"]))
        try await session.expectAccepted(precise)
        #expect(try await store.activity(id: try activityID(in: precise), as: .owner)?.privacyLevel == .personal)
    }

    // MARK: 时间范围

    @Test func theTimeRangeMustBeValidAndInsideTheRun() async throws {
        let (store, _) = try await seeded()
        let session = try await Session(store)
        let before = try await DerivedCounts(store)
        let cases: [([String: Any], String)] = [
            (activity(start: 30, end: 30), "invalid_time_range"),
            (activity(start: 30, end: 5), "invalid_time_range"),
            // 不到一分钟（起止只差 30 秒）。
            (activity(start: 30, end: 30.5), "too_short"),
            (activity(extra: ["start": "上周三下午"]), "invalid_time"),
            // 结束在运行范围之后：那段时间的数据还没有稳定。
            (activity(start: 100, end: 150), "outside_run_range"),
            // 完全在运行范围之前。
            (activity(start: -60, end: -10), "outside_run_range"),
            // 开始得太早（超出回看的范围）。
            (activity(start: -13 * 60, end: 30), "outside_run_range"),
        ]
        for (arguments, code) in cases {
            try await session.expectRejected(await session.call("upsert_activity", arguments), code)
        }
        #expect(try await DerivedCounts(store) == before)
    }

    /// 增量运行不能改写很久以前的活动。
    @Test func anOldActivityCannotBeRewritten() async throws {
        let (store, _) = try await seeded()
        let old = try #require(try await store.upsertActivity(
            ActivityWrite(day: "2026-10-17", start: Fixture.at(-2 * 24 * 60), end: Fixture.at(-2 * 24 * 60 + 30), title: "两天前的活动", summary: "", category: "work", privacy: .inherited(floor: PrivacyFloor(level: .personal))),
            by: .agent(run: "earlier")
        ).id)
        let session = try await Session(store)
        let result = await session.call("upsert_activity", activity(title: "改写两天前的活动", extra: ["id": old]))
        try await session.expectRejected(result, "outside_run_range")
        #expect(try await store.activity(id: old, as: .owner)?.title == "两天前的活动")
    }

    @Test func updatingAnUnknownActivityIsRejectedInsteadOfCreatingIt() async throws {
        let (store, _) = try await seeded()
        let session = try await Session(store)
        for id in ["1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071", "../../activity", "' OR 1=1 --"] {
            try await session.expectRejected(await session.call("upsert_activity", activity(extra: ["id": id])), "not_found")
        }
        #expect(try await DerivedCounts(store).activities == 0)
    }

    // MARK: 重叠

    @Test func aNewActivityMustNotOverlapAnExistingOne() async throws {
        let (store, _) = try await seeded()
        let session = try await Session(store)
        let first = await session.call("upsert_activity", activity(start: 5, end: 30))
        let id = try activityID(in: first)
        let before = try await DerivedCounts(store)

        // 同一段时间再写一条：应当更新已有的那条。
        let duplicate = await session.call("upsert_activity", activity(start: 5, end: 30, title: "编辑重构方案"))
        try await session.expectRejected(duplicate, "overlaps_existing")
        #expect(duplicate.text.contains("[a:\(id)]"))
        // 大部分重叠也不行。
        try await session.expectRejected(await session.call("upsert_activity", activity(start: 10, end: 40, title: "编辑重构方案")), "overlaps_existing")
        #expect(try await DerivedCounts(store) == before)

        // 首尾相接、少量重叠：是另一件事。
        try await session.expectAccepted(await session.call("upsert_activity", activity(start: 30, end: 50, title: "回复评审意见")))
        try await session.expectAccepted(await session.call("upsert_activity", activity(start: 48, end: 80, title: "运行全量测试")))
        // 把一条活动延长到盖住另一条：同样被拒绝。
        let stretched = await session.call("upsert_activity", activity(start: 5, end: 50, extra: ["id": id]))
        try await session.expectRejected(stretched, "overlaps_existing")
    }

    // MARK: 文字

    @Test func titleAndSummaryAreChecked() async throws {
        let (store, _) = try await seeded()
        let session = try await Session(store)
        let before = try await DerivedCounts(store)
        let cases: [([String: Any], String)] = [
            (activity(title: "   "), "empty_text"),
            (activity(title: String(repeating: "很长的标题", count: 20)), "text_too_long"),
            (activity(summary: String(repeating: "很长的摘要。", count: 120)), "text_too_long"),
            (activity(summary: "把令牌 ghp_abcdefghijklmnopqrstuvwxyz0123456789 写进了配置"), "contains_secret"),
            (activity(title: "标题里有\u{0}空字符"), "invalid_text"),
            (activity(summary: "方向覆盖符\u{202E}反过来显示"), "invalid_text"),
        ]
        for (arguments, code) in cases {
            try await session.expectRejected(await session.call("upsert_activity", arguments), code)
        }
        // 超出参数定义的长度：宿主在校验参数时就拒绝，工具没有执行。
        let huge = await session.call("upsert_activity", activity(summary: String(repeating: "啊", count: 5000)))
        #expect(huge.outcome == .invalidArguments)
        // 活动不再有主题分类：多给的 category 字段在参数校验时就被拒绝。
        let category = await session.call("upsert_activity", activity(extra: ["category": "gaming"]))
        #expect(category.outcome == .invalidArguments)
        #expect(try await DerivedCounts(store) == before)
    }

    /// 摘要不能是屏幕文字的副本。
    @Test func theSummaryMustNotCopyTheEvidence() async throws {
        let store = try AmaiDatabase.inMemory()
        let lines = [
            "底层架构重构方案：感知数据独立于理解，持久化不再被模型能力卡住",
            "第一阶段只建立主数据库与 Bridge 骨架，尚未在日常使用的实例上运行",
        ]
        try await Fixture.observe(store, minute: 10, id: "obs-doc", lines: lines.map { ($0, .personal) })
        let session = try await Session(store)
        let copied = await session.call("upsert_activity", activity(summary: lines.joined(separator: " "), evidence: ["o:obs-doc"]))
        try await session.expectRejected(copied, "copies_evidence")
        // 被拒绝的说明不带原文。
        #expect(!copied.text.contains("Bridge 骨架"))
        let written = await session.call("upsert_activity", activity(
            summary: "阅读重构方案的开头部分，了解到第一阶段只搭主数据库与 Bridge 的骨架，还没有上线", evidence: ["o:obs-doc"]
        ))
        try await session.expectAccepted(written)
    }

    // MARK: 存储层的拒绝

    @Test func aDeletedTimeRangeCannotBeWrittenAgain() async throws {
        let (store, _) = try await seeded()
        try await Fixture.observe(store, minute: 70, id: "obs-later", lines: [("之后的内容", .personal)])
        // 用户删除了 03:00–04:00 的数据。
        _ = try await store.erase(from: Fixture.at(0), to: Fixture.at(60), now: Fixture.at(200))
        let session = try await Session(store)
        let result = await session.call("upsert_activity", activity(start: 50, end: 80, evidence: ["o:obs-later"]))
        try await session.expectRejected(result, "tombstoned")
        #expect(result.text.contains("已被用户删除"))
        #expect(try await DerivedCounts(store).activities == 0)
    }

    /// 用户修改过的活动：标题与摘要保持用户的版本，只接受时间的延长与新的证据，并把这一点告诉模型。
    @Test func aUserEditedActivityKeepsTheUsersText() async throws {
        let (store, blocks) = try await seeded()
        let session = try await Session(store)
        let id = try activityID(in: await session.call("upsert_activity", activity()))
        let existing = try #require(try await store.activity(id: id, as: .owner))
        _ = try await store.upsertActivity(
            ActivityWrite(id: id, day: existing.day, start: existing.start, end: existing.end, title: "用户改过的标题", summary: existing.summary, category: "work", privacy: .inherited(floor: .none)),
            by: .user
        )
        let result = await session.call("upsert_activity", activity(end: 40, title: "模型想改回去的标题", evidence: ["o:obs-plan", "b:\(blocks[1])"], extra: ["id": id]))
        #expect(result.outcome == .ok)
        #expect(result.text.contains("被用户修改过"))
        let record = try #require(try await store.activity(id: id, as: .owner))
        #expect(record.title == "用户改过的标题")
        #expect(record.end == Fixture.at(40))
        let found = await session.call("search_activities", [:])
        #expect(found.text.contains("用户修改过"))
    }
}
