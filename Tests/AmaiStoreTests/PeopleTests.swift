import AmaiCore
import Foundation
import GRDB
import Testing
@testable import AmaiStore

// 人物档案、人物与记忆的关联、合并与撤销、访问控制、生命周期与迁移（ADR-0016）。全部是合成数据。

private func personWrite(
    _ name: String, aliases: [String] = [], attributes: [String: String] = [:], privacy: DerivedPrivacy = inherited(.personal)
) -> PersonWrite {
    PersonWrite(displayName: name, aliases: aliases, attributes: attributes, privacy: privacy)
}

extension AmaiDatabase {
    fileprivate func addPerson(
        _ name: String, aliases: [String] = [], attributes: [String: String] = [:], sources: [EvidenceTarget] = [],
        memories: [String] = [], privacy: DerivedPrivacy = inherited(.personal), by author: WriteAuthor = agent
    ) async throws -> PersonRecord {
        try await createPerson(
            personWrite(name, aliases: aliases, attributes: attributes, privacy: privacy), sources: sources, memories: memories, by: author
        )
    }

    fileprivate func memoryIds(of person: String, as principal: AccessPrincipal = .owner) async throws -> Set<String> {
        Set(try #require(try await memories(ofPerson: person, as: principal)).map(\.id))
    }
}

private func isUserProtected(_ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch StoreError.userProtected {
        return true
    } catch {
        return false
    }
}

// MARK: - 身份

@Suite("People · identity") struct PersonIdentityTests {
    /// 同名不同人：存储层不按名字去重，两份档案各有各的标识与关联。
    @Test func twoPeopleWithTheSameNameStaySeparate() async throws {
        let store = try AmaiDatabase.inMemory()
        let advisor = try await store.addPerson("陈晓", attributes: [PersonAttribute.relationship: "导师"])
        let dentist = try await store.addPerson("陈晓", attributes: [PersonAttribute.relationship: "牙医"])
        #expect(advisor.id != dentist.id)
        #expect(UUID(uuidString: advisor.id) != nil)
        let meeting = try await store.addMemory("与陈晓约定每两周讨论一次论文进度", category: "social", section: "约定")
        let checkup = try await store.addMemory("陈晓建议半年后复查", category: "health", section: "就医")
        try await store.linkPersonMemory(personId: advisor.id, memoryId: meeting, by: agent)
        try await store.linkPersonMemory(personId: dentist.id, memoryId: checkup, by: agent)
        #expect(try await store.memoryIds(of: advisor.id) == [meeting])
        #expect(try await store.memoryIds(of: dentist.id) == [checkup])
        // 按名字查，两个人都在结果里：是不是同一个人由调用方判断。
        let named = try await store.peopleNamed(["陈晓"], as: .owner)
        #expect(Set(named.map(\.id)) == [advisor.id, dentist.id])
        var query = PersonQuery()
        query.keywords = "陈晓"
        #expect(try await store.searchPeople(query, as: .owner).count == 2)
    }

    /// 同人不同称呼：别名与显示名称一样可以检索，也算"同名"的提示。
    @Test func aliasesFindTheSamePerson() async throws {
        let store = try AmaiDatabase.inMemory()
        let person = try await store.addPerson("Katherine Liu", aliases: ["Kate", "刘老师", " kate "])
        #expect(person.aliases == ["Kate", "刘老师"])
        for keyword in ["Kate", "刘老师", "Katherine"] {
            var query = PersonQuery()
            query.keywords = keyword
            #expect(try await store.searchPeople(query, as: .owner).map(\.id) == [person.id], "\(keyword)")
        }
        #expect(try await store.peopleNamed(["KATE"], as: .owner).map(\.id) == [person.id])
        #expect(try await store.peopleNamed(["Kat"], as: .owner).isEmpty)
        // 改了显示名称：旧名称留作别名。
        try await store.updatePerson(id: person.id, PersonChange(displayName: "刘凯瑟琳"), by: .user)
        let renamed = try #require(try await store.person(id: person.id, as: .owner))
        #expect(renamed.displayName == "刘凯瑟琳")
        #expect(renamed.aliases.contains("Katherine Liu"))
        #expect(try await store.personRevisions(id: person.id, as: .owner).map(\.displayName) == ["Katherine Liu"])
    }

    /// 多人共同参与的事：一条记忆关联多个人；跨分区的记忆都可以关联。
    @Test func oneMemoryCanBelongToSeveralPeopleAcrossCategories() async throws {
        let store = try AmaiDatabase.inMemory()
        let a = try await store.addPerson("林溪")
        let b = try await store.addPerson("周远")
        let dinner = try await store.addMemory("与林溪、周远约好周五聚餐", category: "social", section: "约定")
        let project = try await store.addMemory("林溪负责评测脚本", category: "work", section: "Atlas")
        let goal = try await store.addMemory("和周远一起报名半程马拉松", category: "goals", section: "计划")
        for (person, memory) in [(a, dinner), (b, dinner), (a, project), (b, goal)] {
            #expect(try await store.linkPersonMemory(personId: person.id, memoryId: memory, by: agent) == .linked)
        }
        #expect(try await store.linkPersonMemory(personId: a.id, memoryId: dinner, by: agent) == .alreadyLinked)
        #expect(try await store.memoryIds(of: a.id) == [dinner, project])
        #expect(try await store.memoryIds(of: b.id) == [dinner, goal])
        let owners = try await store.people(linkedTo: [dinner, project, goal], as: .owner)
        #expect(Set(owners[dinner]?.map(\.id) ?? []) == [a.id, b.id])
        #expect(owners[project]?.map(\.id) == [a.id])
        #expect(try await store.personLinks(as: .owner)[dinner]?.count == 2)
        let overview = try await store.peopleOverview(as: .owner)
        #expect(overview.first { $0.id == a.id }?.memoryCount == 2)
    }

    @Test func invalidProfilesAreRefused() async throws {
        let store = try AmaiDatabase.inMemory()
        await #expect(throws: StoreError.self) { _ = try await store.addPerson("   ") }
        await #expect(throws: StoreError.self) { _ = try await store.addPerson(String(repeating: "长", count: 200)) }
        // 规则写入者（不经模型的代码路径）不能建人物。
        await #expect(throws: StoreError.self) { _ = try await store.addPerson("某人", by: .system("rule:test")) }
        // Agent 不能直接给定等级，也不能声明 L4。
        await #expect(throws: StoreError.self) { _ = try await store.addPerson("某人", privacy: fixed(.personal)) }
        await #expect(throws: StoreError.self) { _ = try await store.addPerson("某人", privacy: inherited(.cloudProhibited)) }
        #expect(try await store.rowCount("person") == 0)
    }
}

// MARK: - 用户修改保护

@Suite("People · user protection") struct PersonProtectionTests {
    @Test func agentsCannotRewriteOrDeleteWhatTheUserTouched() async throws {
        let store = try AmaiDatabase.inMemory()
        let mine = try await store.addPerson("苏禾", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user)), by: .user)
        let edited = try await store.addPerson("何川")
        try await store.updatePerson(id: edited.id, PersonChange(attributes: [PersonAttribute.relationship: "室友"]), by: .user)
        for id in [mine.id, edited.id] {
            #expect(await isUserProtected { try await store.updatePerson(id: id, PersonChange(displayName: "别的名字"), by: agent) })
            #expect(await isUserProtected { try await store.deletePerson(id: id, by: agent) })
        }
        // 关联记忆与补充来源不受限。
        _ = try await store.write(capture(0, text: "苏禾：周末一起去爬山吗"))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        let memory = try await store.addMemory("苏禾约周末爬山", category: "social", section: "约定")
        #expect(try await store.linkPersonMemory(personId: mine.id, memoryId: memory, by: agent) == .linked)
        #expect(try await store.addPersonSources(id: mine.id, [.block(block)], by: agent) == 1)
        #expect(try await store.personSources(id: mine.id, as: .owner).map(\.target) == [.block(block)])
        // 没有被用户动过的档案，Agent 可以改。
        let plain = try await store.addPerson("唐宁")
        #expect(try await store.updatePerson(id: plain.id, PersonChange(aliases: ["Tang"]), by: agent))
    }

    /// 用户解除的关联，Agent 不能再建立；用户建立的关联，Agent 不能解除。
    @Test func userDecisionsAboutAssociationsStick() async throws {
        let store = try AmaiDatabase.inMemory()
        let person = try await store.addPerson("苏禾")
        let wrong = try await store.addMemory("这条其实说的是另一个人", category: "social", section: "关系")
        let right = try await store.addMemory("苏禾是大学同学", category: "social", section: "关系")
        try await store.linkPersonMemory(personId: person.id, memoryId: wrong, by: agent)
        #expect(try await store.unlinkPersonMemory(personId: person.id, memoryId: wrong, by: .user))
        #expect(try await store.memoryIds(of: person.id).isEmpty)
        #expect(await isUserProtected { try await store.linkPersonMemory(personId: person.id, memoryId: wrong, by: agent) })
        #expect(try await store.personLinks(as: .owner)[wrong] == nil)
        // 记忆本身不受影响。
        #expect(try await store.memory(id: wrong, as: .owner) != nil)
        // 用户自己可以重新关联。
        #expect(try await store.linkPersonMemory(personId: person.id, memoryId: wrong, by: .user) == .linked)

        try await store.linkPersonMemory(personId: person.id, memoryId: right, by: .user)
        #expect(await isUserProtected { try await store.unlinkPersonMemory(personId: person.id, memoryId: right, by: agent) })
        #expect(try await store.memoryIds(of: person.id) == [wrong, right])
        // Agent 建立的关联，Agent 可以解除。
        let other = try await store.addMemory("苏禾下个月搬家", category: "social", section: "重要交流")
        try await store.linkPersonMemory(personId: person.id, memoryId: other, by: agent)
        #expect(try await store.unlinkPersonMemory(personId: person.id, memoryId: other, by: agent))
        #expect(try await store.linkPersonMemory(personId: person.id, memoryId: other, by: agent) == .linked)
    }

    /// 用户删除的档案不会被 Agent 用同一个名字建回来；关联的记忆留着。
    @Test func deletedProfilesAreNotRecreatedByAgents() async throws {
        let store = try AmaiDatabase.inMemory()
        let person = try await store.addPerson("方野", aliases: ["老方"])
        let memory = try await store.addMemory("方野推荐了一本书", category: "social", section: "重要交流")
        try await store.linkPersonMemory(personId: person.id, memoryId: memory, by: agent)
        #expect(try await store.deletePerson(id: person.id, by: .user))
        #expect(try await store.person(id: person.id, as: .owner) == nil)
        #expect(try await store.memory(id: memory, as: .owner) != nil)
        #expect(try await store.rowCount("person_memory") == 0)
        #expect(await isUserProtected { _ = try await store.addPerson("方野") })
        #expect(await isUserProtected { _ = try await store.addPerson("老方") })
        // 墓碑里没有名称本身。
        let stored = try await store.writer.read { db in try String.fetchAll(db, sql: "SELECT name_key FROM person_tombstone") }
        #expect(stored.count == 2)
        #expect(stored.allSatisfy { !$0.contains("方") && $0.count == 64 })
        // 用户自己新建不受限，并且解除这条限制。
        _ = try await store.addPerson("方野", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user)), by: .user)
        _ = try await store.addPerson("方野")
    }
}

// MARK: - 合并

@Suite("People · merging") struct PersonMergeTests {
    struct Scene {
        let store: AmaiDatabase
        let kept: PersonRecord
        let merged: PersonRecord
        let keptMemory: String
        let mergedMemory: String
        let shared: String
    }

    static func scene() async throws -> Scene {
        let store = try AmaiDatabase.inMemory()
        let kept = try await store.addPerson("Katherine Liu", attributes: [PersonAttribute.relationship: "导师"])
        let merged = try await store.addPerson("Kate", aliases: ["刘老师"], attributes: [PersonAttribute.organization: "东都大学"])
        let keptMemory = try await store.addMemory("Katherine 建议把实验拆成两篇", category: "work", section: "Atlas")
        let mergedMemory = try await store.addMemory("Kate 下周二出差", category: "social", section: "重要交流")
        let shared = try await store.addMemory("与刘老师约定每两周开一次会", category: "social", section: "约定")
        try await store.linkPersonMemory(personId: kept.id, memoryId: keptMemory, by: agent)
        try await store.linkPersonMemory(personId: merged.id, memoryId: mergedMemory, by: agent)
        try await store.linkPersonMemory(personId: kept.id, memoryId: shared, by: agent)
        try await store.linkPersonMemory(personId: merged.id, memoryId: shared, by: agent)
        return Scene(store: store, kept: kept, merged: merged, keptMemory: keptMemory, mergedMemory: mergedMemory, shared: shared)
    }

    /// Agent 只能提出建议：档案不变，等用户确认。
    @Test func agentsCanOnlyProposeAMerge() async throws {
        let s = try await Self.scene()
        await #expect(throws: StoreError.self) { try await s.store.mergePeople(keeping: s.kept.id, merging: s.merged.id, by: agent) }
        let proposal = try await s.store.proposePersonMerge(keeping: s.kept.id, merging: s.merged.id, reason: "邮件签名相同", by: agent)
        #expect(proposal.status == .proposed)
        #expect(try await s.store.person(id: s.merged.id, as: .owner)?.status == .active)
        #expect(try await s.store.memoryIds(of: s.kept.id) == [s.keptMemory, s.shared])
        // 同一对再提一次（方向相反也算）不产生第二条。
        let again = try await s.store.proposePersonMerge(keeping: s.merged.id, merging: s.kept.id, reason: nil, by: agent)
        #expect(again.id == proposal.id)
        #expect(try await s.store.personMerges(as: .owner).count == 1)
        // 建议里有 Agent 写的理由：只有用户本人读得到。
        await #expect(throws: StoreError.self) { _ = try await s.store.personMerges(as: local) }
    }

    @Test func confirmingAProposalMergesTheProfiles() async throws {
        let s = try await Self.scene()
        let proposal = try await s.store.proposePersonMerge(keeping: s.kept.id, merging: s.merged.id, reason: nil, by: agent)
        let record = try await s.store.mergePeople(keeping: s.kept.id, merging: s.merged.id, by: .user, proposal: proposal.id)
        #expect(record.id == proposal.id)
        #expect(record.status == .merged)
        let person = try #require(try await s.store.person(id: s.kept.id, as: .owner))
        #expect(person.displayName == "Katherine Liu")
        #expect(person.aliases == ["Kate", "刘老师"])
        #expect(person.attributes == [PersonAttribute.relationship: "导师", PersonAttribute.organization: "东都大学"])
        #expect(person.mergedIds == [s.merged.id])
        #expect(try await s.store.memoryIds(of: s.kept.id) == [s.keptMemory, s.mergedMemory, s.shared])
        // 旧标识仍然查得到，指向保留的那份。
        #expect(try await s.store.person(id: s.merged.id, as: .owner)?.id == s.kept.id)
        // 列表与检索里只剩一份；按旧名称找得到它。
        #expect(try await s.store.peopleOverview(as: .owner).map(\.id) == [s.kept.id])
        var query = PersonQuery()
        query.keywords = "刘老师"
        #expect(try await s.store.searchPeople(query, as: .owner).map(\.id) == [s.kept.id])
        #expect(try await s.store.people(linkedTo: [s.shared], as: .owner)[s.shared]?.map(\.id) == [s.kept.id])
        // 被并入的那份不能再单独修改。
        await #expect(throws: StoreError.self) { try await s.store.updatePerson(id: s.merged.id, PersonChange(displayName: "x"), by: .user) }
    }

    /// 错误合并的撤销：两份档案各自回到合并前的样子；合并之后新建立的关联留在保留的那份上；之后不能再提出合并。
    @Test func undoingAMergeRestoresBothProfiles() async throws {
        let s = try await Self.scene()
        let record = try await s.store.mergePeople(keeping: s.kept.id, merging: s.merged.id, by: .user)
        let later = try await s.store.addMemory("合并之后才记下的一条", category: "social", section: "关系")
        try await s.store.linkPersonMemory(personId: s.kept.id, memoryId: later, by: agent)

        try await s.store.undoPersonMerge(id: record.id)
        let kept = try #require(try await s.store.person(id: s.kept.id, as: .owner))
        let restored = try #require(try await s.store.person(id: s.merged.id, as: .owner))
        #expect(restored.id == s.merged.id)
        #expect(restored.status == .active)
        #expect(restored.displayName == "Kate")
        #expect(restored.aliases == ["刘老师"])
        #expect(restored.attributes == [PersonAttribute.organization: "东都大学"])
        #expect(kept.aliases.isEmpty)
        #expect(kept.attributes == [PersonAttribute.relationship: "导师"])
        #expect(kept.mergedIds.isEmpty)
        #expect(try await s.store.memoryIds(of: s.kept.id) == [s.keptMemory, s.shared, later])
        #expect(try await s.store.memoryIds(of: s.merged.id) == [s.mergedMemory, s.shared])
        var query = PersonQuery()
        query.keywords = "刘老师"
        #expect(try await s.store.searchPeople(query, as: .owner).map(\.id) == [s.merged.id])
        // 撤销过：用户认为是不同的人。
        #expect(try await s.store.peopleMarkedDistinct(s.merged.id, s.kept.id))
        #expect(await isUserProtected { _ = try await s.store.proposePersonMerge(keeping: s.kept.id, merging: s.merged.id, reason: nil, by: agent) })
        // 不能撤销两次。
        await #expect(throws: StoreError.self) { try await s.store.undoPersonMerge(id: record.id) }
        // 用户自己仍然可以再合并。
        _ = try await s.store.mergePeople(keeping: s.kept.id, merging: s.merged.id, by: .user)
    }

    @Test func rejectedProposalsAreRemembered() async throws {
        let s = try await Self.scene()
        let proposal = try await s.store.proposePersonMerge(keeping: s.kept.id, merging: s.merged.id, reason: nil, by: agent)
        try await s.store.rejectPersonMerge(id: proposal.id)
        #expect(try await s.store.personMerges(as: .owner).isEmpty)
        #expect(try await s.store.personMerges(statuses: [.rejected], involving: s.kept.id, as: .owner).count == 1)
        #expect(await isUserProtected { _ = try await s.store.proposePersonMerge(keeping: s.merged.id, merging: s.kept.id, reason: nil, by: agent) })
        #expect(try await s.store.person(id: s.merged.id, as: .owner)?.status == .active)
    }

    /// 连续合并：先并 C → B，再并 B → A；撤销第二次时 C 跟着 B 回去。
    @Test func chainedMergesUndoInOrder() async throws {
        let store = try AmaiDatabase.inMemory()
        let a = try await store.addPerson("甲")
        let b = try await store.addPerson("乙")
        let c = try await store.addPerson("丙")
        _ = try await store.mergePeople(keeping: b.id, merging: c.id, by: .user)
        let second = try await store.mergePeople(keeping: a.id, merging: b.id, by: .user)
        #expect(try await store.person(id: c.id, as: .owner)?.id == a.id)
        #expect(Set(try #require(try await store.person(id: a.id, as: .owner)).aliases) == ["乙", "丙"])
        try await store.undoPersonMerge(id: second.id)
        #expect(try await store.person(id: c.id, as: .owner)?.id == b.id)
        #expect(try await store.person(id: a.id, as: .owner)?.aliases.isEmpty == true)
        #expect(try await store.person(id: b.id, as: .owner)?.aliases == ["丙"])
    }

    /// 合并记录要说出被并入的是谁：旧档案自己的名称、别名与属性读得出来（`person(id:)` 只给保留的那份）。
    @Test func mergedProfilesKeepTheirOwnNames() async throws {
        let s = try await Self.scene()
        #expect(try await s.store.profilesMerged(into: s.kept.id, as: .owner).isEmpty)
        let record = try await s.store.mergePeople(keeping: s.kept.id, merging: s.merged.id, by: .user)
        let old = try await s.store.profilesMerged(into: s.kept.id, as: .owner)
        #expect(old.map(\.id) == [s.merged.id])
        #expect(old.first?.displayName == "Kate")
        #expect(old.first?.aliases == ["刘老师"])
        #expect(old.first?.attributes == [PersonAttribute.organization: "东都大学"])
        #expect(old.first?.status == .merged && old.first?.mergedInto == s.kept.id)
        // 用旧标识问，答的也是保留的那份名下的旧档案。
        #expect(try await s.store.profilesMerged(into: s.merged.id, as: .owner).map(\.id) == [s.merged.id])
        // 里面有档案的内容：只有用户本人可读。
        await #expect(throws: StoreError.self) { _ = try await s.store.profilesMerged(into: s.kept.id, as: local) }
        try await s.store.undoPersonMerge(id: record.id)
        #expect(try await s.store.profilesMerged(into: s.kept.id, as: .owner).isEmpty)
        #expect(try await s.store.profilesMerged(into: "no-such-person", as: .owner).isEmpty)
    }

    /// 合并之后用户解除的关联，撤销合并也不会回来。
    @Test func associationsRemovedAfterAMergeStayRemoved() async throws {
        let s = try await Self.scene()
        let record = try await s.store.mergePeople(keeping: s.kept.id, merging: s.merged.id, by: .user)
        #expect(try await s.store.unlinkPersonMemory(personId: s.kept.id, memoryId: s.mergedMemory, by: .user))
        #expect(try await s.store.memoryIds(of: s.kept.id) == [s.keptMemory, s.shared])
        try await s.store.undoPersonMerge(id: record.id)
        #expect(try await s.store.memoryIds(of: s.merged.id) == [s.shared])
    }

    /// 合并之后在编辑器里整份保存：旧档案带来的别名与属性不会被抄进保留的那份，去掉的别名真的去掉；撤销合并后两边各归各。
    @Test func editingAMergedProfileDoesNotCopyWhatTheOldProfileBrought() async throws {
        let s = try await Self.scene()
        let record = try await s.store.mergePeople(keeping: s.kept.id, merging: s.merged.id, by: .user)
        let shown = try #require(try await s.store.person(id: s.kept.id, as: .owner))
        #expect(shown.aliases == ["Kate", "刘老师"])
        // 编辑器拿到的是合并后的样子：去掉"刘老师"，加一个"K. Liu"，改关系，机构原样保留。
        var attributes = shown.attributes
        attributes[PersonAttribute.relationship] = "论文导师"
        try await s.store.updatePerson(id: s.kept.id, PersonChange(aliases: ["Kate", "K. Liu"], attributes: attributes), by: .user)
        let edited = try #require(try await s.store.person(id: s.kept.id, as: .owner))
        #expect(edited.aliases == ["K. Liu", "Kate"])
        #expect(edited.attributes == [PersonAttribute.relationship: "论文导师", PersonAttribute.organization: "东都大学"])
        // 再原样保存一次：没有变化。
        #expect(try await s.store.updatePerson(id: s.kept.id, PersonChange(aliases: edited.aliases, attributes: edited.attributes), by: .user) == false)
        // 去掉一个旧档案带来的属性。
        try await s.store.updatePerson(id: s.kept.id, PersonChange(attributes: [PersonAttribute.relationship: "论文导师"]), by: .user)
        #expect(try await s.store.person(id: s.kept.id, as: .owner)?.attributes == [PersonAttribute.relationship: "论文导师"])

        try await s.store.undoPersonMerge(id: record.id)
        let kept = try #require(try await s.store.person(id: s.kept.id, as: .owner))
        let restored = try #require(try await s.store.person(id: s.merged.id, as: .owner))
        #expect(kept.aliases == ["K. Liu"])
        #expect(kept.attributes == [PersonAttribute.relationship: "论文导师"])
        #expect(restored.displayName == "Kate")
        #expect(restored.aliases.isEmpty)
        #expect(restored.attributes.isEmpty)
    }

    /// 被并入的那份等级更高时，保留的那份抬到同样的等级。
    @Test func mergingNeverLowersTheLevel() async throws {
        let store = try AmaiDatabase.inMemory()
        let open = try await store.addPerson("公开的称呼", privacy: inherited(.shareable))
        let sensitive = try await store.addPerson("私下的称呼", privacy: inherited(.sensitive))
        _ = try await store.mergePeople(keeping: open.id, merging: sensitive.id, by: .user)
        #expect(try await store.person(id: open.id, as: .owner)?.privacyLevel == .sensitive)
    }
}

// MARK: - 访问控制

@Suite("People · access") struct PersonAccessTests {
    @Test func downstreamAgentsNeedTheSocialGrantAndAClassifiedProfile() async throws {
        let store = try AmaiDatabase.inMemory()
        let open = try await store.addPerson("林溪", privacy: inherited(.personal))
        let sensitive = try await store.addPerson("周远", privacy: inherited(.sensitive))
        let unclassified = try await store.addPerson("唐宁", privacy: inherited())
        let hidden = try await store.addPerson("苏禾")
        try await store.setPersonPrivacy(id: hidden.id, level: .cloudProhibited)

        // 没有授权：明确拒绝。
        await #expect(throws: StoreError.self) { _ = try await store.person(id: open.id, as: downstream) }
        await #expect(throws: StoreError.self) { _ = try await store.searchPeople(PersonQuery(), as: downstream) }
        await #expect(throws: StoreError.self) { _ = try await store.peopleOverview(as: downstream) }
        // 别的分区的授权不算。
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        await #expect(throws: StoreError.self) { _ = try await store.person(id: open.id, as: downstream) }
        #expect(try await store.people(linkedTo: ["m-none"], as: downstream).isEmpty)

        try await store.setGrant(principal: downstream, scope: .memory("social"), maxLevel: .personal)
        #expect(try await store.searchPeople(PersonQuery(), as: downstream).map(\.id) == [open.id])
        #expect(try await store.person(id: sensitive.id, as: downstream) == nil)
        #expect(try await store.person(id: unclassified.id, as: downstream) == nil)
        #expect(try await store.peopleNamed(["周远", "林溪"], as: downstream).map(\.id) == [open.id])

        // Amai 自己的引擎：L4 之外的全部，包括未分类的。云端引擎要先有引擎授权。
        #expect(Set(try await store.searchPeople(PersonQuery(), as: local).map(\.id)) == [open.id, sensitive.id, unclassified.id])
        #expect(try await store.person(id: hidden.id, as: local) == nil)
        await #expect(throws: StoreError.self) { _ = try await store.searchPeople(PersonQuery(), as: cloudEngine) }
        try await store.authorizeCloudEngine("claude")
        #expect(try await store.searchPeople(PersonQuery(), as: cloudEngine).count == 3)
        // 历史、来源与关联表只有用户本人可读。
        await #expect(throws: StoreError.self) { _ = try await store.personRevisions(id: open.id, as: local) }
        await #expect(throws: StoreError.self) { _ = try await store.personSources(id: open.id, as: local) }
        await #expect(throws: StoreError.self) { _ = try await store.personLinks(as: downstream) }
    }

    /// 能读到档案不等于能读到它关联的每一条记忆：记忆仍按各自分区的授权与等级过滤。
    @Test func linkedMemoriesAreFilteredByTheirOwnCategoryAndLevel() async throws {
        let store = try AmaiDatabase.inMemory()
        let person = try await store.addPerson("林溪", privacy: inherited(.personal))
        let social = try await store.addMemory("林溪是研究室同学", category: "social", section: "关系", privacy: inherited(.personal))
        let secret = try await store.addMemory("林溪私下说的一件事", category: "social", section: "重要交流", privacy: inherited(.sensitive))
        let work = try await store.addMemory("林溪负责评测脚本", category: "work", section: "Atlas", privacy: inherited(.personal))
        let health = try await store.addMemory("和林溪一起去体检", category: "health", section: "就医", privacy: inherited(.personal))
        for memory in [social, secret, work, health] {
            try await store.linkPersonMemory(personId: person.id, memoryId: memory, by: agent)
        }
        try await store.setGrant(principal: downstream, scope: .memory("social"), maxLevel: .personal)
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        #expect(try await store.memoryIds(of: person.id, as: downstream) == [social, work])
        #expect(try await store.peopleOverview(as: downstream).first?.memoryCount == 2)
        #expect(try await store.memoryIds(of: person.id, as: local) == [social, secret, work, health])
        // 用户把一条记忆标成 L4：引擎也读不到它，档案本身不受影响。
        try await store.setMemoryPrivacy(id: work, level: .cloudProhibited)
        #expect(try await store.memoryIds(of: person.id, as: local) == [social, secret, health])
        #expect(try await store.memoryIds(of: person.id, as: .owner).count == 4)
    }

    /// 档案的等级不低于写入时来源证据的等级；Agent 的改写只升不降；用户可以调低，也可以设成 L4。
    @Test func levelsFollowEvidenceAndOnlyTheUserCanLowerThem() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "林溪的住址\n普通的一行", levels: [.sensitive, .personal]))
        let blocks = try await store.blockIds("o-c-0.0")
        let person = try await store.addPerson("林溪", sources: [.block(blocks[1])], privacy: inherited(.shareable))
        #expect(person.privacyLevel == .personal)
        try await store.addPersonSources(id: person.id, [.block(blocks[0])], by: agent)
        #expect(try await store.person(id: person.id, as: .owner)?.privacyLevel == .sensitive)
        try await store.updatePerson(id: person.id, PersonChange(aliases: ["小林"], floor: PrivacyFloor(level: .shareable)), by: agent)
        #expect(try await store.person(id: person.id, as: .owner)?.privacyLevel == .sensitive)

        // 用户调低：立即生效。之后 Agent 再改写时，内容按这次声明的等级与来源重新判断——来源更高，等级回到来源的等级。
        try await store.setPersonPrivacy(id: person.id, level: .shareable)
        #expect(try await store.person(id: person.id, as: .owner)?.privacyLevel == .shareable)
        try await store.updatePerson(id: person.id, PersonChange(aliases: ["小林", "Lin"], floor: PrivacyFloor(level: .shareable)), by: agent)
        #expect(try await store.person(id: person.id, as: .owner)?.privacyLevel == .sensitive)

        // 没有更高的来源时：不高于用户设的保持不动，更高的抬高。
        let plain = try await store.addPerson("周远")
        try await store.setPersonPrivacy(id: plain.id, level: .personal)
        try await store.updatePerson(id: plain.id, PersonChange(aliases: ["老周"], floor: PrivacyFloor(level: .shareable)), by: agent)
        #expect(try await store.person(id: plain.id, as: .owner)?.privacyLevel == .personal)
        #expect(try await store.person(id: plain.id, as: .owner)?.privacyBasis == .user)
        try await store.updatePerson(id: plain.id, PersonChange(aliases: ["老周", "Zhou"], floor: PrivacyFloor(level: .restricted)), by: agent)
        #expect(try await store.person(id: plain.id, as: .owner)?.privacyLevel == .restricted)
        // 用户可以设成 L4：之后引擎读不到这份档案。
        try await store.setPersonPrivacy(id: plain.id, level: .cloudProhibited)
        #expect(try await store.person(id: plain.id, as: local) == nil)
    }
}

// MARK: - 生命周期

@Suite("People · lifecycle") struct PersonLifecycleTests {
    @Test func deletingOrMergingMemoriesKeepsAssociationsConsistent() async throws {
        let store = try AmaiDatabase.inMemory()
        let person = try await store.addPerson("林溪")
        let gone = try await store.addMemory("会被删除的一条", category: "social", section: "关系")
        let duplicate = try await store.addMemory("林溪下周答辩", category: "social", section: "重要交流")
        let kept = try await store.addMemory("林溪的答辩定在下周三", category: "social", section: "重要交流")
        try await store.linkPersonMemory(personId: person.id, memoryId: gone, by: agent)
        try await store.linkPersonMemory(personId: person.id, memoryId: duplicate, by: agent)
        try await store.deleteMemory(id: gone, by: .user)
        #expect(try await store.memoryIds(of: person.id) == [duplicate])
        // 合并记忆：关联跟到保留的那条上。
        try await store.mergeMemories(keeping: kept, merging: [duplicate], by: agent)
        #expect(try await store.memoryIds(of: person.id) == [kept])
        #expect(try await store.personLinks(as: .owner) == [kept: [person.id]])
        // 撤下的记忆仍然关联着（界面放进历史）。
        try await store.retireMemory(id: kept, by: .user)
        #expect(try await store.memories(ofPerson: person.id, as: .owner)?.map(\.status) == [.retired])
        #expect(try await store.peopleOverview(as: .owner).first?.memoryCount == 0)
    }

    /// 用户删除一段时间：来源改成"已被删除"；只来自这段时间、名下又没有记忆的档案一并删除，其余保留。
    @Test func erasingATimeRangeInvalidatesSourcesAndRemovesUnsupportedProfiles() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "路人甲：你好"))
        _ = try await store.write(capture(10_000, text: "林溪：论文改好了"))
        let erased = try #require(try await store.blockIds("o-c-0.0").first)
        let stays = try #require(try await store.blockIds("o-c-10000.0").first)
        let passerby = try await store.addPerson("路人甲", sources: [.block(erased)])
        let both = try await store.addPerson("林溪", sources: [.block(erased), .block(stays)])
        let withMemory = try await store.addPerson("周远", sources: [.observation("o-c-0.0")])
        let memory = try await store.addMemory("周远是研究室同学", category: "social", section: "关系")
        try await store.linkPersonMemory(personId: withMemory.id, memoryId: memory, by: agent)
        let protected = try await store.addPerson("苏禾", sources: [.block(erased)])
        try await store.updatePerson(id: protected.id, PersonChange(aliases: ["小苏"]), by: .user)

        let preview = try await store.previewErase(from: at(-1), to: at(1), as: .owner)
        #expect(preview.deletedPeople.map(\.text) == ["路人甲"])
        #expect(try await store.person(id: passerby.id, as: .owner) != nil)

        let outcome = try await store.erase(from: at(-1), to: at(1))
        #expect(outcome.derived.deletedPeople == 1)
        #expect(try await store.person(id: passerby.id, as: .owner) == nil)
        #expect(try await store.personSources(id: both.id, as: .owner).map(\.state).sorted { $0.rawValue < $1.rawValue } == [.sourceDeleted, .valid])
        #expect(try await store.personSources(id: withMemory.id, as: .owner).map(\.state) == [.sourceDeleted])
        #expect(try await store.person(id: protected.id, as: .owner) != nil)
        #expect(try await store.integrityProblems().isEmpty)
    }

    /// 到期清理不删档案，只把来源标成已过期。
    @Test func expiryKeepsProfiles() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "路人甲：你好"))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        let person = try await store.addPerson("路人甲", sources: [.block(block)], privacy: inherited(.sensitive))
        try await store.purgeObservations(before: at(100))
        #expect(try await store.personSources(id: person.id, as: .owner).map(\.state) == [.sourceExpired])
        #expect(try await store.person(id: person.id, as: .owner)?.privacyLevel == .sensitive)
    }

    @Test func sourcesMustExist() async throws {
        let store = try AmaiDatabase.inMemory()
        await #expect(throws: StoreError.self) { _ = try await store.addPerson("某人", sources: [.block(999)]) }
        await #expect(throws: StoreError.self) { _ = try await store.addPerson("某人", memories: ["m-missing"]) }
        #expect(try await store.rowCount("person") == 0)
    }
}

// MARK: - 迁移

@Suite("People · migration") struct PersonMigrationTests {
    /// 从上一个版本升级：已有的记忆、活动、关联原样保留，新表可用。
    @Test func upgradingKeepsExistingDataIntact() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var memoryId = ""
        var activityId = ""
        do {
            let old = try AmaiDatabase(directory: dir, migratingUpTo: "v5-run-diagnostics")
            _ = try await old.write(capture(0, text: "与林溪讨论论文"))
            activityId = try await old.addActivity(links: [LinkWrite(.observation("o-c-0.0"))])
            memoryId = try await old.addMemory("林溪是研究室同学", category: "social", section: "关系", links: [LinkWrite(.activity(activityId))])
            try await old.updateMemory(id: memoryId, MemoryChange(text: "林溪是同一个研究室的同学"), by: .user)
            let tables = try await old.writer.read { db in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE name LIKE 'person%'") }
            #expect(tables.isEmpty)
        }
        let store = try AmaiDatabase(directory: dir)
        let memory = try #require(try await store.memory(id: memoryId, as: .owner))
        #expect(memory.text == "林溪是同一个研究室的同学")
        #expect(memory.userEditedAt != nil)
        #expect(try await store.memoryRevisions(id: memoryId, as: .owner).count == 1)
        #expect(try await store.links(of: .memory(memoryId)).map(\.target) == [.activity(activityId)])
        #expect(try await store.activity(id: activityId, as: .owner) != nil)
        #expect(try await store.observation(id: "o-c-0.0", as: .owner)?.text == "与林溪讨论论文")
        #expect(try await store.peopleOverview(as: .owner).isEmpty)
        #expect(try await store.integrityProblems().isEmpty)
        // 升级之后新功能可用，并且重新打开仍然在。
        let person = try await store.addPerson("林溪", memories: [memoryId])
        let reopened = try AmaiDatabase(directory: dir)
        #expect(try await reopened.memoryIds(of: person.id) == [memoryId])
        #expect(try await reopened.derivedStatistics().people == 1)
        #expect(try await reopened.derivedStatistics().personLinks == 1)
    }
}
