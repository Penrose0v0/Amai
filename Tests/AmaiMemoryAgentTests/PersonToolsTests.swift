import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

// 人物工具与写入校验（ADR-0016）。合成数据；工具调用走完整路径（宿主的参数校验 → 工具 → `MemoryWriter` → 存储层）。

/// 从工具结果里取出人物的标识（`[p:UUID]`）。
private func personID(in invocation: ToolInvocation, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
    let match = try #require(invocation.text.firstMatch(of: /\[p:([0-9A-F\-]{36})\]/), "\(invocation.text)", sourceLocation: sourceLocation)
    return String(match.output.1)
}

/// 一段合成的聊天与邮件：两个都叫"陈晓"的人、一个有两种称呼的人，以及一篇新闻里出现的名字。
private struct Scene {
    let store: AmaiDatabase
    let chat: [Int64]
    let mail: [Int64]
    let news: [Int64]

    init() async throws {
        store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 10, id: "obs-chat", lines: [
            ("陈晓：下周二的组会改到三点", .personal), ("陈晓（牙科）：您的复诊预约在周五上午", .personal),
            ("林溪：评测脚本我周四之前给你", .personal),
        ], app: "Messages", bundle: "com.apple.MobileSMS", title: "消息")
        try await Fixture.observe(store, minute: 30, id: "obs-mail", lines: [
            ("发件人：Katherine Liu <kliu@example.edu>", .personal), ("Kate 说论文的第三节需要重写", .personal),
            ("周远：和林溪一起把数据集整理完了", .personal),
        ], app: "Mail", bundle: "com.apple.mail", title: "收件箱")
        try await Fixture.observe(store, minute: 50, id: "obs-news", lines: [
            ("某公司首席执行官王某某宣布新的产品计划", .shareable),
        ], app: "Safari", bundle: "com.apple.Safari", title: "新闻")
        chat = try await Fixture.blocks(store, "obs-chat")
        mail = try await Fixture.blocks(store, "obs-mail")
        news = try await Fixture.blocks(store, "obs-news")
    }

    func session(cloud: Bool = false, authorized: Bool = true, mode: GenerationMode = .dayClose, policy: MemoryPolicy = MemoryPolicy()) async throws -> Session {
        let session = try await Session(store, cloud: cloud, authorized: authorized, mode: mode, policy: policy)
        // 这次运行读过这三条感知数据（引用其中的内容块需要先读到）。
        for id in ["obs-chat", "obs-mail", "obs-news"] { _ = await session.call("get_observation", ["id": id]) }
        return session
    }

    func person(
        _ name: String, relationship: String, block: Int64, observation: String = "obs-chat", extra: [String: Any] = [:]
    ) -> [String: Any] {
        var arguments: [String: Any] = [
            "name": name, "relationship": relationship, "connection": "interaction", "privacy_level": 1,
            "evidence": ["b:\(block)", "o:\(observation)"],
        ]
        arguments.merge(extra) { _, new in new }
        return arguments
    }
}

@Suite("Person tools · identity") struct PersonIdentityToolTests {
    /// 同名不同人：已有同名档案时不表态不能新建；明确说是不同的人之后，两份档案并存。
    @Test func aNamesakeIsOnlyCreatedAfterAnExplicitDecision() async throws {
        let scene = try await Scene()
        let session = try await scene.session()
        let advisor = try personID(in: await session.call("create_person", scene.person("陈晓", relationship: "导师", block: scene.chat[0])))
        let refused = await session.call("create_person", scene.person("陈晓", relationship: "牙医", block: scene.chat[1]))
        try await session.expectRejected(refused, "possible_duplicate")
        #expect(refused.text.contains("[p:\(advisor)]"))
        #expect(refused.text.contains("distinct_from"))
        #expect(try await scene.store.derivedStatistics().people == 1)

        let dentist = try personID(in: await session.call(
            "create_person", scene.person("陈晓", relationship: "牙医", block: scene.chat[1], extra: ["distinct_from": ["p:\(advisor)"]])
        ))
        #expect(dentist != advisor)
        let found = await session.call("search_person", ["query": "陈晓"])
        #expect(found.text.contains(advisor) && found.text.contains(dentist))
        #expect(found.text.contains("关系：导师") && found.text.contains("关系：牙医"))
        // 别名撞上已有的名称同样要表态。
        let alias = await session.call("create_person", scene.person("陈医生", relationship: "牙医", block: scene.chat[1], extra: ["aliases": ["陈晓"]]))
        try await session.expectRejected(alias, "possible_duplicate")
    }

    /// 同人不同称呼：给已有档案加别名，而不是再建一份；按新称呼找得到同一个人。
    @Test func aNewNameForAKnownPersonBecomesAnAlias() async throws {
        let scene = try await Scene()
        let session = try await scene.session()
        let id = try personID(in: await session.call(
            "create_person", scene.person("Katherine Liu", relationship: "导师", block: scene.mail[0], observation: "obs-mail", extra: ["organization": "东都大学"])
        ))
        let updated = await session.call("update_person", ["id": "p:\(id)", "add_aliases": ["Kate"], "privacy_level": 1, "evidence": ["b:\(scene.mail[1])"]])
        try await session.expectAccepted(updated)
        let found = await session.call("search_person", ["query": "Kate"])
        #expect(found.text.contains(id))
        #expect(found.text.contains("别名：Kate"))
        #expect(try await scene.store.derivedStatistics().people == 1)
        // 再加一次同样的称呼、不给新内容：没有可改的。
        try await session.expectRejected(await session.call("update_person", ["id": id, "add_aliases": ["kate"], "privacy_level": 1]), "nothing_to_change")
        // 修改内容必须有依据。
        try await session.expectRejected(await session.call("update_person", ["id": id, "role": "教授", "privacy_level": 1]), "missing_evidence")
        let record = try #require(try await scene.store.person(id: id, as: .owner))
        #expect(record.aliases == ["Kate"])
        #expect(record.attributes[PersonAttribute.organization] == "东都大学")
        #expect(try await scene.store.personSources(id: id, as: .owner).count == 2)
    }

    /// 多人共同参与的事：一条记忆关联多个人；其他分区的记忆同样可以关联。
    @Test func oneMemoryLinksSeveralPeopleAcrossCategories() async throws {
        let scene = try await Scene()
        let session = try await scene.session()
        let lin = try personID(in: await session.call("create_person", scene.person("林溪", relationship: "研究室同学", block: scene.chat[2])))
        let zhou = try personID(in: await session.call("create_person", scene.person("周远", relationship: "研究室同学", block: scene.mail[2], observation: "obs-mail")))
        let created = await session.call("create_memory", [
            "category": "work", "section": "Atlas", "text": "周远与林溪已经整理完评测用的数据集", "privacy_level": 1,
            "evidence": ["b:\(scene.mail[2])", "o:obs-mail"], "subject": "third_party", "people": ["p:\(lin)", "[p:\(zhou)]"],
        ])
        #expect(created.outcome == .ok, "\(created.text)")
        let memory = try memoryID(in: created)
        #expect(Set(try #require(try await scene.store.people(linkedTo: [memory], as: .owner)[memory]).map(\.id)) == [lin, zhou])
        // 检索记忆时能看到已经关联了谁；只看未关联的时不再列出它。
        let listed = await session.call("search_memories", ["categories": ["work"]])
        #expect(listed.text.contains("人物：") && listed.text.contains("[p:\(lin)]"))
        let unlinked = await session.call("search_memories", ["categories": ["work"], "unlinked_only": true])
        #expect(!unlinked.text.contains(memory))
        // 人物页列出各分区关联的记忆。
        let profile = await session.call("get_person", ["id": lin])
        #expect(profile.text.contains(memory) && profile.text.contains("work / Atlas"))
        // 一次关联多条；已经关联的不重复。
        let commitment = try memoryID(in: await session.call("create_memory", [
            "category": "social", "section": "约定", "text": "林溪答应周四之前把评测脚本发过来", "privacy_level": 1,
            "evidence": ["b:\(scene.chat[2])", "o:obs-chat"], "subject": "third_party",
        ]))
        let linked = await session.call("link_person_memory", ["person_id": lin, "memory_ids": [commitment, memory]])
        try await session.expectAccepted(linked)
        #expect(linked.text.contains("1 条") && linked.text.contains("之前已经关联"))
    }

    /// 身份不明确：没有可以"猜"的入口——关联必须给出确切的人物标识，新建必须有依据。
    @Test func nothingIsLinkedWithoutAnExplicitIdentity() async throws {
        let scene = try await Scene()
        let session = try await scene.session()
        let memory = try memoryID(in: await session.call("create_memory", [
            "category": "social", "section": "重要交流", "text": "陈晓把下周二的组会改到了三点", "privacy_level": 1,
            "evidence": ["b:\(scene.chat[0])", "o:obs-chat"], "subject": "third_party",
        ]))
        // 写了一条提到名字的记忆，库里又有两个同名的人：不会自动关联到任何一个。
        _ = try await scene.store.createPerson(PersonWrite(displayName: "陈晓", privacy: .inherited(floor: PrivacyFloor(level: .personal))), by: .agent(run: "earlier"))
        _ = try await scene.store.createPerson(PersonWrite(displayName: "陈晓", privacy: .inherited(floor: PrivacyFloor(level: .personal))), by: .agent(run: "earlier"))
        #expect(try await scene.store.personLinks(as: .owner).isEmpty)
        // 用名字当标识：找不到。
        try await session.expectRejected(await session.call("link_person_memory", ["person_id": "陈晓", "memory_ids": [memory]]), "not_found")
        // 没有依据不能新建。
        let bare = await session.call("create_person", ["name": "某位同事", "relationship": "同事", "connection": "relationship", "privacy_level": 1])
        try await session.expectRejected(bare, "missing_evidence")
        // 用记忆作依据可以（旧记忆没有证据时的唯一依据），并且同时关联。
        let fromMemory = await session.call("create_person", [
            "name": "陈晓", "relationship": "导师", "connection": "interaction", "privacy_level": 1, "memories": [memory],
            "distinct_from": try await scene.store.peopleNamed(["陈晓"], as: .owner).map(\.id),
        ])
        try await session.expectAccepted(fromMemory)
        #expect(try await scene.store.personLinks(as: .owner)[memory] == [try personID(in: fromMemory)])
    }

    /// 只在内容里出现的人不建档案；档案里不写对他人的判断。
    @Test func bystandersAndJudgementsAreRefused() async throws {
        let scene = try await Scene()
        let session = try await scene.session()
        let bystander = await session.call("create_person", [
            "name": "王某某", "relationship": "新闻里的人", "connection": "content_only", "privacy_level": 0,
            "evidence": ["b:\(scene.news[0])", "o:obs-news"],
        ])
        try await session.expectRejected(bystander, "not_a_contact")
        let judged = await session.call("create_person", scene.person("林溪", relationship: "同学，性格很固执，和用户关系不好", block: scene.chat[2]))
        try await session.expectRejected(judged, "social_inference")
        // 不在枚举里的 connection：宿主在参数校验时就拒绝，工具没有运行。
        let invalid = await session.call("create_person", scene.person("林溪", relationship: "同学", block: scene.chat[2], extra: ["connection": "friend"]))
        #expect(invalid.outcome != .ok)
        #expect(try await scene.store.derivedStatistics().people == 0)
    }

    @Test func aRunCanOnlyCreateSoManyPeople() async throws {
        let scene = try await Scene()
        var policy = MemoryPolicy()
        policy.maxNewPeoplePerRun = 2
        let session = try await scene.session(policy: policy)
        try await session.expectAccepted(await session.call("create_person", scene.person("林溪", relationship: "同学", block: scene.chat[2])))
        try await session.expectAccepted(await session.call("create_person", scene.person("周远", relationship: "同学", block: scene.mail[2], observation: "obs-mail")))
        try await session.expectRejected(await session.call("create_person", scene.person("陈晓", relationship: "导师", block: scene.chat[0])), "too_many_new_people")
    }
}

@Suite("Person tools · user decisions") struct PersonUserDecisionToolTests {
    /// 合并只能由用户确认：工具只留下建议；用户否决之后不能再提。
    @Test func mergeIsOnlyASuggestion() async throws {
        let scene = try await Scene()
        let session = try await scene.session()
        let full = try personID(in: await session.call("create_person", scene.person("Katherine Liu", relationship: "导师", block: scene.mail[0], observation: "obs-mail")))
        let short = try personID(in: await session.call("create_person", scene.person("Kate", relationship: "导师", block: scene.mail[1], observation: "obs-mail")))
        let proposed = await session.call("merge_person", ["keep": full, "merge": short, "reason": "同一封邮件里发件人是 Katherine Liu，正文称她为 Kate"])
        try await session.expectAccepted(proposed)
        #expect(proposed.text.contains("等用户确认"))
        // 两份档案原样保持独立。
        #expect(try await scene.store.derivedStatistics().people == 2)
        #expect(try await scene.store.person(id: short, as: .owner)?.status == .active)
        let pending = try await scene.store.personMerges(as: .owner)
        #expect(pending.count == 1)
        #expect(pending[0].proposedBy == "agent:\(session.runID)")
        try await session.expectRejected(await session.call("merge_person", ["keep": full, "merge": full, "reason": "同一份"]), "same_person")

        try await scene.store.rejectPersonMerge(id: pending[0].id)
        let again = await session.call("merge_person", ["keep": short, "merge": full, "reason": "还是觉得是同一个人"])
        try await session.expectRejected(again, "user_protected")
        // 用户确认合并之后，旧标识指向保留的那份，工具会指出去向。
        let other = try await scene.session()
        _ = try await scene.store.mergePeople(keeping: full, merging: short, by: .user)
        let stale = await other.call("update_person", ["id": short, "role": "教授", "privacy_level": 1, "evidence": ["b:\(scene.mail[0])"]])
        try await other.expectRejected(stale, "merged")
        #expect(stale.text.contains("[p:\(full)]"))
    }

    /// 用户改过的档案、用户解除或建立的关联、用户删除的档案：工具都不能改动。
    @Test func whatTheUserDecidedCannotBeChanged() async throws {
        let scene = try await Scene()
        let session = try await scene.session()
        let lin = try personID(in: await session.call("create_person", scene.person("林溪", relationship: "研究室同学", block: scene.chat[2])))
        let memory = try memoryID(in: await session.call("create_memory", [
            "category": "social", "section": "约定", "text": "林溪答应周四之前把评测脚本发过来", "privacy_level": 1,
            "evidence": ["b:\(scene.chat[2])", "o:obs-chat"], "subject": "third_party", "people": [lin],
        ]))
        // 用户改了档案：不能改写，仍然可以补充依据与关联记忆。
        try await scene.store.updatePerson(id: lin, PersonChange(mergeAttributes: [PersonAttribute.relationship: "同门师妹"]), by: .user)
        let rewrite = await session.call("update_person", ["id": lin, "relationship": "同事", "privacy_level": 1, "evidence": ["b:\(scene.chat[2])"]])
        try await session.expectRejected(rewrite, "user_protected")
        try await session.expectAccepted(await session.call("update_person", ["id": lin, "privacy_level": 1, "evidence": ["b:\(scene.mail[2])", "o:obs-mail"]]))
        #expect(try await scene.store.person(id: lin, as: .owner)?.attributes[PersonAttribute.relationship] == "同门师妹")

        // 用户解除了关联：不能再关联。
        try await scene.store.unlinkPersonMemory(personId: lin, memoryId: memory, by: .user)
        try await session.expectRejected(await session.call("link_person_memory", ["person_id": lin, "memory_ids": [memory]]), "user_protected")
        #expect(try await scene.store.personLinks(as: .owner)[memory] == nil)
        // 用户建立的关联：不能解除。
        try await scene.store.linkPersonMemory(personId: lin, memoryId: memory, by: .user)
        try await session.expectRejected(await session.call("unlink_person_memory", ["person_id": lin, "memory_id": memory]), "user_protected")
        try await session.expectRejected(await session.call("unlink_person_memory", ["person_id": lin, "memory_id": "m-00000000"]), "not_found")

        // 用户删除了档案：不能用同一个名字建回来；记忆还在。
        try await scene.store.deletePerson(id: lin, by: .user)
        let recreated = await session.call("create_person", scene.person("林溪", relationship: "研究室同学", block: scene.chat[2]))
        try await session.expectRejected(recreated, "user_deleted")
        #expect(try await scene.store.memory(id: memory, as: .owner) != nil)
    }

    /// Agent 自己建立的关联可以自己解除（关联错了人时）。
    @Test func agentsCanUndoTheirOwnAssociations() async throws {
        let scene = try await Scene()
        let session = try await scene.session()
        let lin = try personID(in: await session.call("create_person", scene.person("林溪", relationship: "研究室同学", block: scene.chat[2])))
        let memory = try memoryID(in: await session.call("create_memory", [
            "category": "social", "section": "重要交流", "text": "陈晓把下周二的组会改到了三点", "privacy_level": 1,
            "evidence": ["b:\(scene.chat[0])", "o:obs-chat"], "subject": "third_party", "people": [lin],
        ]))
        try await session.expectAccepted(await session.call("unlink_person_memory", ["person_id": lin, "memory_id": memory]))
        #expect(try await scene.store.personLinks(as: .owner).isEmpty)
        try await session.expectRejected(await session.call("unlink_person_memory", ["person_id": lin, "memory_id": memory]), "not_linked")
    }
}

@Suite("Person tools · access") struct PersonAccessToolTests {
    /// 云端引擎没有授权时读不到人物，也写不了；有授权时读不到用户标为"不发给云端"的档案与记忆。
    @Test func theEngineSeesOnlyWhatItMayRead() async throws {
        let scene = try await Scene()
        let denied = try await Session(scene.store, cloud: true, authorized: false)
        #expect((await denied.call("search_person")).text.contains("没有读取人物档案的授权"))
        let existing = try await scene.store.createMemory(
            MemoryWrite(category: "social", section: "关系", text: "林溪是研究室同学", privacy: .inherited(floor: PrivacyFloor(level: .personal))),
            by: .importer
        ).id
        try await denied.expectRejected(
            await denied.call("create_person", ["name": "林溪", "relationship": "同学", "connection": "interaction", "privacy_level": 1, "memories": [existing]]),
            "access_denied"
        )
        #expect(try await scene.store.derivedStatistics().people == 0)

        let session = try await scene.session(cloud: true)
        let lin = try personID(in: await session.call("create_person", scene.person("林溪", relationship: "研究室同学", block: scene.chat[2])))
        let secret = try await scene.store.createPerson(
            PersonWrite(displayName: "苏禾", privacy: .fixed(PrivacyVerdict(level: .cloudProhibited, basis: .user))), by: .user
        )
        let hidden = try await scene.store.createMemory(
            MemoryWrite(category: "social", section: "关系", text: "不发给云端的一条", privacy: .fixed(PrivacyVerdict(level: .cloudProhibited, basis: .user))),
            by: .user
        ).id
        let listing = await session.call("search_person")
        #expect(listing.text.contains(lin) && !listing.text.contains(secret.id) && !listing.text.contains("苏禾"))
        #expect((await session.call("get_person", ["id": secret.id])).outcome == .toolError)
        // 读不到的档案不能修改、不能关联；读不到的记忆不能关联到任何人。
        try await session.expectRejected(await session.call("link_person_memory", ["person_id": secret.id, "memory_ids": [hidden]]), "not_found")
        try await session.expectRejected(await session.call("link_person_memory", ["person_id": lin, "memory_ids": [hidden]]), "not_found")
        // 同名提示也不会透露读不到的档案：与 L4 档案同名的人可以直接新建。
        try await session.expectAccepted(await session.call("create_person", scene.person("苏禾", relationship: "朋友", block: scene.chat[2])))
        // 被拒绝的写入在审计表里只有代码，没有名字。
        #expect(try await session.audit().allSatisfy { ($0.rejectReason ?? "").wholeMatch(of: /[a-z0-9_]{0,48}/) != nil })
        // 档案的等级不低于依据的等级，结果里告诉模型实际生效的等级。
        try await scene.store.setBlockPrivacy(ids: [scene.mail[2]], level: .sensitive, basis: .user)
        let zhou = await session.call("create_person", scene.person("周远", relationship: "同学", block: scene.mail[2], observation: "obs-mail", extra: ["privacy_level": 0]))
        #expect(zhou.text.contains("L2"))
    }

    /// "识别人物"运行只有读记忆、读证据与读写人物的工具，并且可以新建更多的人。
    @Test func theIdentificationRunHasARestrictedToolset() async throws {
        let scene = try await Scene()
        // 脚本里调用一个这次运行没有的工具（写活动）与一个有的工具（读记忆）。
        let executor = ScriptedExecutor(principalName: "tester") { round, _ in
            round == 0
                ? .calls([
                    .init("search_memories", argumentsJSON: Fixture.json(["categories": ["social"], "unlinked_only": true])),
                    .init("upsert_activity", argumentsJSON: Fixture.json(["title": "不该写进来的活动"])),
                ])
                : .finish("done")
        }
        let task = MemoryGenerationTask(database: scene.store, executor: executor, language: .zhHans, timeZone: Fixture.utc)
        let outcome = try await task.run(GenerationRun(mode: .people, start: Fixture.at(60), end: Fixture.at(60)))
        #expect(outcome.result.status == .completed)
        #expect(outcome.result.record.toolStats["search_memories"]?.calls == 1)
        #expect(outcome.result.record.toolStats["upsert_activity"] == nil)
        let run = try #require(try await scene.store.recentAgentRuns(limit: 1, as: .owner).first)
        #expect(run.mode == "people")
        // 这次运行没有写活动：时间线上不出现占位。
        #expect(try await scene.store.derivedStatistics().activities == 0)

        let session = try await Session(scene.store, mode: .people)
        let restricted = try GenerationTools.catalog(
            GenerationToolEnvironment(
                database: scene.store, ledger: session.ledger, evidence: session.evidence, writer: session.writer,
                timeZone: Fixture.utc, language: .zhHans
            ),
            only: PersonTools.identificationToolNames
        )
        #expect(Set(restricted.tools.map(\.name)) == PersonTools.identificationToolNames)
        #expect(!restricted.tools.contains { ["create_memory", "update_memory", "retire_memory", "merge_memories", "upsert_activity"].contains($0.name) })
        #expect(GenerationPrompts.task(for: GenerationRun(mode: .people, start: Fixture.base, end: Fixture.base), timeZone: Fixture.utc).contains("人物识别运行"))
        #expect(GenerationPrompts.system(language: .zhHans).contains("名字相同不等于同一个人"))
    }
}

@Suite("Person tools · scheduler") struct PeopleIdentificationSchedulerTests {
    static func scheduler(_ store: AmaiDatabase, engine: @escaping @Sendable () async -> MemoryGenerationScheduler.Engine) -> MemoryGenerationScheduler {
        MemoryGenerationScheduler(dependencies: .init(
            database: store, language: { .zhHans }, timeZone: Fixture.utc, engine: engine,
            // "能否做重活"为否：用户发起的识别不受它限制。
            shouldRun: { false }, ingestedUntil: { Fixture.at(0) }
        ))
    }

    /// 用户发起的识别：用记忆生成的引擎跑一次，不动游标；没有引擎时不运行。
    @Test func identificationRunsOnDemand() async throws {
        let store = try AmaiDatabase.inMemory()
        let memory = try await store.createMemory(
            MemoryWrite(category: "social", section: "关系", text: "林溪是研究室同学", privacy: .inherited(floor: PrivacyFloor(level: .personal))),
            by: .importer
        ).id
        let executor = ScriptedExecutor(principalName: "tester") { round, _ in
            switch round {
            case 0: .calls([.init("search_memories", argumentsJSON: Fixture.json(["keywords": "林溪"]))])
            case 1: .calls([.init("create_person", argumentsJSON: Fixture.json([
                "name": "林溪", "relationship": "研究室同学", "connection": "relationship", "privacy_level": 1, "memories": [memory],
            ]))])
            default: .finish("done")
            }
        }
        let scheduler = Self.scheduler(store) { .agent(executor) }
        #expect(await scheduler.identifyPeople() == .finished(completed: true, status: "completed", accepted: 1, rejected: 0))
        let people = try await store.peopleOverview(as: .owner)
        #expect(people.map(\.person.displayName) == ["林溪"])
        #expect(people.first?.memoryCount == 1)
        #expect(try await store.cursor(MemoryGenerationScheduler.incrementalCursor) == nil)
        #expect(try await store.cursor(MemoryGenerationScheduler.dayCloseCursor) == nil)

        let unavailable = Self.scheduler(store) { .fallback(reason: "disabled") }
        #expect(await unavailable.identifyPeople() == .unavailable(reason: "disabled"))
    }
}

/// 记忆生成的系统提示里的隐私等级说明（分类标准 p6）：按伤害定级、公开不改变等级、身份默认 1，以及六个主题的例子。
@Suite("Generation prompt · privacy levels") struct GenerationPromptPrivacyTests {
    @Test func theSystemPromptStatesP6AndTheTopicExamples() {
        let prompt = GenerationPrompts.system(language: .zhHans)
        #expect(prompt.contains("合理可预见的伤害") && prompt.contains("信息是否公开不改变等级"))
        #expect(prompt.contains("具体的所属机构与研究室") && prompt.contains("搜索抑郁症自测"))
        #expect(!prompt.contains("公开依据"))
        #expect(!prompt.contains("他人的私人消息"))
        for name in ["综合", "工作", "目标", "社交", "健康", "财务"] {
            #expect(prompt.contains("- \(name)：0 "), "\(name)")
        }
        #expect(prompt.contains(PrivacyTopicExamples.example(topic: "finance", level: .sensitive)!.zh))
    }
}
