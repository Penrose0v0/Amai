import AmaiCore
import AmaiModels
import AmaiPreviewStore
import AppKit
import Foundation
import os
import SwiftUI
import Testing
@testable import AmaiMemoryUI

// 人物（ADR-0016）在记忆页上的状态、操作与呈现。全部是合成数据。

/// 在 `MemoryUIScene` 之上加入几个人与他们关联的记忆：
/// - 陈晓（导师；用户补过一条备注）：社交的关系、重要交流（小节名是英文写法）、约定（日文写法）、一个自定义小节，
///   工作 M1、财务 M3、已撤下的目标 M4；档案有两条来源证据；
/// - 陈晓（牙医）：同名的另一个人，没有关联任何记忆；
/// - Katherine Liu 与 Kate：两份档案，Amai 建议合并（带理由）；Kate 关联"约定"那条（它同时关联导师），Katherine 关联综合 M2；
/// - 社交里还有一条没有关联任何人的记忆。
struct PeopleScene: Sendable {
    let base: MemoryUIScene
    let relation: String
    let talk: String
    let promise: String
    let custom: String
    let loose: String
    let advisor: PersonRecord
    let dentist: PersonRecord
    let katherine: PersonRecord
    let kate: PersonRecord
    let proposal: PersonMergeRecord

    var store: PreviewFixture { base.store }

    static let run = MemoryUIScene.run

    static func make() async throws -> PeopleScene {
        let base = try await MemoryUIScene.make()
        let personal = DerivedPrivacy.inherited(floor: PrivacyFloor(level: .personal))
        let (a1, blockId, m1, m2, m3, m4) = (base.a1, base.blockId, base.m1, base.m2, base.m3, base.m4)
        let seeded = try await base.store.write { data in
            func memory(_ section: String, _ text: String, at offset: TimeInterval) throws -> String {
                try data.createMemory(
                    MemoryWrite(category: "social", section: section, text: text, privacy: personal), by: run, now: MemoryUIScene.time(offset)
                ).id
            }
            func person(
                _ name: String, aliases: [String] = [], _ attributes: [String: String] = [:], sources: [EvidenceTarget] = [],
                memories: [String] = [], at offset: TimeInterval
            ) throws -> PersonRecord {
                try data.createPerson(
                    PersonWrite(displayName: name, aliases: aliases, attributes: attributes, privacy: personal),
                    sources: sources, memories: memories, by: run, now: MemoryUIScene.time(offset)
                )
            }
            let relation = try memory("关系", "陈晓是论文导师，每两周面谈一次", at: -9000)
            let talk = try memory("Key conversations", "陈晓建议把实验拆成两篇", at: -600)
            let promise = try memory("約束", "答应周五前把初稿发给陈晓和 Kate", at: -8000)
            let custom = try memory("饭局", "和陈晓约了下个月聚餐", at: -7000)
            let loose = try memory("关系", "小周是合租的室友", at: -6000)

            let advisor = try person(
                "陈晓", aliases: ["陈老师"], [PersonAttribute.relationship: "导师", PersonAttribute.organization: "东都大学"],
                sources: [.activity(a1), .block(blockId)],
                memories: [relation, talk, promise, custom, m1, m3, m4], at: -9000
            )
            try data.updatePerson(
                id: advisor.id, PersonChange(attributes: advisor.attributes.merging(["note": "邮件比电话快", "office": "3 号馆"]) { _, new in new }),
                by: .user, now: MemoryUIScene.time(-500)
            )
            let dentist = try person("陈晓", [PersonAttribute.relationship: "牙医"], at: -40_000)
            let katherine = try person("Katherine Liu", [PersonAttribute.relationship: "合作者"], memories: [m2], at: -30_000)
            let kate = try person("Kate", aliases: ["刘老师"], [PersonAttribute.organization: "Lumen Lab"], memories: [promise], at: -20_000)
            let proposal = try data.proposePersonMerge(
                keeping: katherine.id, merging: kate.id, reason: "两份档案的邮件署名相同", by: run, now: MemoryUIScene.time(-400)
            )
            return PeopleScene(
                base: base, relation: relation, talk: talk, promise: promise, custom: custom, loose: loose,
                advisor: try #require(data.personRecord(resolving: advisor.id)), dentist: dentist, katherine: katherine, kate: kate,
                proposal: proposal
            )
        }
        return seeded
    }

    func person(_ id: String) async -> PersonRecord? {
        await store.read { $0.personRecord(resolving: id) }
    }

    /// 这两份档案之间是否有过被用户否决的建议或被撤销的合并（用户认为是不同的人）。
    func markedDistinct(_ a: String, _ b: String) async -> Bool {
        await store.read { $0.personMerges(statuses: [.rejected, .undone], involving: a) }
            .contains { Set([$0.keptId, $0.mergedId]) == Set([a, b]) }
    }

    /// `identify`：注入"识别人物"的替身；nil 表示 App 没有接上。
    @MainActor
    func model(isPreview: Bool = false, identify: (@Sendable () async -> String?)? = nil) -> MemoryPageModel {
        var env = base.environment(isPreview: isPreview)
        env.people?.identify = identify
        return MemoryPageModel(env: env)
    }
}

@Suite("People · list, person page and search")
@MainActor
struct PeopleBrowsingTests {
    @Test("the social category lists people by most recent activity and keeps every unlinked memory")
    func listAndUnlinked() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.show(category: "social")
        #expect(model.peopleAvailable && model.showsPeople)
        // 最近有关联记忆变化的在前；没有关联记忆的按档案自己的修改时间。同名的两个人是两行。
        #expect(model.people.overview.map(\.id) == [scene.advisor.id, scene.katherine.id, scene.kate.id, scene.dentist.id])
        #expect(model.people.overview.map(\.memoryCount) == [6, 1, 1, 0])
        #expect(model.people.overview.filter { $0.person.displayName == "陈晓" }.count == 2)
        // 社交分类的全部有效记忆都还在这一页；没有关联任何人的单独分出来，一条不少。
        #expect(Set(model.memories.map(\.id)) == [scene.relation, scene.talk, scene.promise, scene.custom, scene.loose])
        #expect(model.unlinkedSocial.map(\.id) == [scene.loose])
        #expect(model.people.suggestions.map(\.id) == [scene.proposal.id])
        #expect(model.people.suggestions.first?.merge.reason == "两份档案的邮件署名相同")
        // App 没有接上识别时不提供入口。
        #expect(!model.canIdentifyPeople)

        // 别的分类不按人物显示，但详情里仍然要用到人物。
        await model.show(category: "work")
        #expect(!model.showsPeople && model.unlinkedSocial.isEmpty)
        #expect(model.people.overview.count == 4 && model.people.suggestions.isEmpty)
    }

    @Test("without the people closures the social category falls back to sections")
    func legacyEnvironment() async throws {
        let scene = try await PeopleScene.make()
        var env = scene.base.environment()
        env.people = nil
        let model = MemoryPageModel(env: env)
        await model.show(category: "social")
        #expect(!model.peopleAvailable && !model.showsPeople)
        #expect(model.memories.count == 5 && model.people.overview.isEmpty)
        await model.showPerson(id: scene.advisor.id)
        #expect(model.people.selectedId == nil)
    }

    @Test("the person page gathers linked memories from every category into its sections")
    func personPage() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.show(category: "work")
        await model.select(scene.base.m1)
        #expect(model.people.linked.map(\.id) == [scene.advisor.id])

        // 从别的分类的记忆详情过来：切到社交、收起详情。
        await model.showPerson(id: scene.advisor.id)
        #expect(model.category == "social" && model.selection == nil)
        let page = try #require(model.personPage)
        #expect(page.person.id == scene.advisor.id && page.person.isUserProtected)
        let sections = PersonOrganizer.sections(page.memories)
        // 三个小节按推荐小节的三种语言写法认，不靠某一种语言的字面。
        #expect(sections.relationships.map(\.id) == [scene.relation])
        #expect(sections.conversations.map(\.id) == [scene.talk])
        #expect(sections.commitments.map(\.id) == [scene.promise])
        #expect(sections.projects.map(\.title) == ["Amai"])
        #expect(sections.projects.first?.memories.map(\.id) == [scene.base.m1])
        // 其他分类的，以及社交里不属于那三个小节的。
        #expect(Set(sections.other.map(\.id)) == [scene.base.m3, scene.custom])
        #expect(sections.history.map(\.id) == [scene.base.m4])
        #expect(PersonOrganizer.attributeRows(page.person.attributes).map(\.label) == ["关系", "机构", "备注", "office"])
        #expect(page.evidence.count == 2 && page.evidence.allSatisfy { $0.description != nil })
        #expect(page.revisions.count == 1 && page.revisions.first?.changedBy == WriteAuthor.user.storageValue)
        #expect(page.revisions.first?.attributes["note"] == nil)
        #expect(page.merges.isEmpty)

        // 人物页上的记忆照常打开详情；重新读取之后人物页还在。
        await model.select(scene.talk)
        #expect(model.selectedMemory?.id == scene.talk && model.people.linked.map(\.id) == [scene.advisor.id])
        await model.load()
        #expect(model.personPage?.person.id == scene.advisor.id)
        // 换分类：人物页与详情都收起。
        await model.show(category: "work")
        #expect(model.people.selectedId == nil && model.personPage == nil && model.selection == nil)
    }

    @Test("an id that no longer exists returns to the list with an explanation")
    func missingPerson() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.showPerson(id: UUID().uuidString)
        #expect(model.people.selectedId == nil && model.actionError == .notFound)
        #expect(model.category == "social" && model.people.overview.count == 4)
    }

    @Test("searching finds people first, then memories, in whichever category it starts")
    func search() async throws {
        let scene = try await PeopleScene.make()
        let main = MainWindowModel(
            activity: scene.base.activityModel(), memory: scene.model(), screen: ObservationUIFixture.model(scene.store)
        )
        #expect(main.searchPrompt == "搜索人物与记忆")
        await main.showPerson(id: scene.advisor.id)
        #expect(main.page == .memory && main.memory.personPage?.person.id == scene.advisor.id)
        #expect(main.searchPrompt == "搜索人物与记忆")

        // 在人物页上提交关键词：回到列表看结果。别名与属性里的词都算。
        main.searchText = "刘老师"
        await main.submitSearch()
        #expect(main.memory.people.selectedId == nil && main.memory.isSearchResult)
        #expect(main.memory.people.matches.map(\.id) == [scene.kate.id])
        #expect(main.memory.memories.isEmpty && main.memory.unlinkedSocial.isEmpty)

        main.searchText = "陈晓"
        await main.submitSearch()
        #expect(Set(main.memory.people.matches.map(\.id)) == [scene.advisor.id, scene.dentist.id])
        // 记忆不限分类：社交里的四条都在。
        #expect(Set(main.memory.memories.map(\.id)).isSuperset(of: [scene.relation, scene.talk, scene.promise, scene.custom]))
        // 检索结果里的人带着关联记忆的数量。
        #expect(main.memory.people.matches.first { $0.id == scene.advisor.id }?.memoryCount == 6)

        // 换到别的分类，检索的范围不变：人物照样找得到。
        await main.memory.show(category: "work")
        #expect(Set(main.memory.people.matches.map(\.id)) == [scene.advisor.id, scene.dentist.id])
        await main.memory.clearSearch()
        await main.showMemory(category: "social")
        #expect(!main.memory.isSearchResult && main.memory.unlinkedSocial.map(\.id) == [scene.loose])
    }
}

@Suite("People · editing, links, merges and deletion")
@MainActor
struct PeopleEditingTests {
    @Test("creating and editing a profile writes as the user and shows what the store refuses")
    func editor() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.show(category: "social")

        model.beginCreatePerson()
        await model.savePersonEditor()
        #expect(model.people.editor?.error == .personNameEmpty)
        // 同名只是提醒，不拦着：同名可以是另一个人。
        model.people.editor?.name = " 陈晓 "
        #expect(model.personEditorNameIsTaken)
        model.people.editor?.name = "周 然"
        #expect(!model.personEditorNameIsTaken)
        model.addPersonAlias()
        model.people.editor?.aliases[0].text = "小周"
        model.people.editor?.recommended[PersonAttribute.relationship] = "室友"
        model.addPersonField()
        model.people.editor?.custom[0].key = "Relationship"
        model.people.editor?.custom[0].value = "x"
        await model.savePersonEditor()
        #expect(model.people.editor?.error == .duplicateField)
        model.people.editor?.custom[0].key = "Birthday"
        model.people.editor?.custom[0].value = "3 月"
        await model.savePersonEditor()
        #expect(model.people.editor == nil)
        let created = try #require(model.personPage?.person)
        #expect(created.displayName == "周 然" && created.aliases == ["小周"])
        #expect(created.attributes == [PersonAttribute.relationship: "室友", "birthday": "3 月"])
        #expect(created.origin == WriteAuthor.user.storageValue && created.isUserProtected && created.privacyBasis == .user)
        #expect(model.people.overview.contains { $0.id == created.id })

        // 编辑：只写改动过的部分；存储层拒绝时原因留在草稿上。
        model.beginEditPerson()
        await model.savePersonEditor()
        #expect(model.personPage?.revisions.isEmpty == true)
        model.beginEditPerson()
        model.people.editor?.name = String(repeating: "长", count: 200)
        await model.savePersonEditor()
        #expect(model.people.editor?.error == .personNameTooLong && model.people.editor?.isSaving == false)
        model.people.editor?.name = "周然"
        model.removePersonAlias(try #require(model.people.editor?.aliases.first?.id))
        model.people.editor?.recommended[PersonAttribute.relationship] = ""
        await model.savePersonEditor()
        let edited = try #require(model.personPage)
        #expect(edited.person.displayName == "周然" && edited.person.aliases.isEmpty)
        #expect(edited.person.attributes == ["birthday": "3 月"])
        #expect(edited.revisions.map(\.displayName) == ["周 然"])

        await model.setPersonLevel(.cloudProhibited)
        #expect(model.personPage?.person.privacyLevel == .cloudProhibited && model.personPage?.person.privacyBasis == .user)
    }

    @Test("an association the user removes lands under unlinked memories and stays removed; the inspector links it back")
    func unlinkAndLink() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.showPerson(id: scene.advisor.id)
        let relation = try #require(model.personPage?.memories.first { $0.id == scene.relation })
        await model.select(relation.id)

        // 没有确认就什么都不做。
        await model.confirmPersonPrompt()
        #expect(model.personPage?.memories.contains { $0.id == scene.relation } == true)
        model.requestUnlink(person: scene.advisor, memory: relation)
        #expect(model.people.prompt == .unlink(person: scene.advisor, memory: relation))
        model.cancelPersonPrompt()
        #expect(model.people.prompt == nil)

        model.requestUnlink(person: scene.advisor, memory: relation)
        await model.confirmPersonPrompt()
        #expect(model.personPage?.memories.contains { $0.id == scene.relation } == false)
        #expect(model.selection == nil)
        await model.closePerson()
        #expect(Set(model.unlinkedSocial.map(\.id)) == [scene.relation, scene.loose])
        // 记忆本身还在；Amai 不能自己再关联回去。
        #expect(try await scene.base.memory(scene.relation)?.status == .active)
        let (advisor, relationId) = (scene.advisor.id, scene.relation)
        await #expect(throws: StoreError.self) {
            try await scene.store.write { try $0.linkPersonMemory(personId: advisor, memoryId: relationId, by: PeopleScene.run) }
        }

        // 从记忆的详情里关联：已有的人，或者新建一个并关联。
        await model.select(scene.relation)
        #expect(model.people.linked.isEmpty)
        #expect(Set(model.linkablePeople.map(\.id)) == Set(model.people.overview.map(\.id)))
        await model.linkSelectedMemory(to: scene.advisor.id)
        #expect(model.people.linked.map(\.id) == [scene.advisor.id])
        #expect(!model.linkablePeople.contains { $0.id == scene.advisor.id })
        #expect(model.unlinkedSocial.map(\.id) == [scene.loose])

        await model.select(scene.loose)
        model.beginCreatePerson(linking: scene.loose)
        model.people.editor?.name = "小周"
        await model.savePersonEditor()
        #expect(model.people.linked.map(\.displayName) == ["小周"])
        // 留在原地：没有跳到新建的人物页，详情也还开着。
        #expect(model.people.selectedId == nil && model.selection == scene.loose)
        #expect(model.unlinkedSocial.isEmpty)
    }

    @Test("a merge suggestion can be confirmed with either name, followed by its old id, and undone")
    func mergeAndUndo() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.show(category: "social")
        let suggestion = try #require(model.people.suggestions.first)
        #expect(suggestion.kept.id == scene.katherine.id && suggestion.merged.id == scene.kate.id)

        // 用户可以改成保留另一份的名称。
        model.requestMerge(suggestion)
        #expect(model.people.prompt == .merge(suggestion))
        await model.confirmPersonPrompt(keeping: scene.kate.id)
        #expect(model.actionError == nil && model.people.suggestions.isEmpty)
        #expect(model.people.overview.map(\.id).contains(scene.kate.id) && !model.people.overview.map(\.id).contains(scene.katherine.id))

        // 被并入的旧标识打开的是保留的那份；合并记录里写着被并入的名称。
        await model.showPerson(id: scene.katherine.id)
        let page = try #require(model.personPage)
        #expect(model.people.selectedId == scene.kate.id && page.person.id == scene.kate.id)
        #expect(page.person.aliases == ["刘老师", "Katherine Liu"])
        #expect(Set(page.memories.map(\.id)) == [scene.promise, scene.base.m2])
        #expect(page.merges.map(\.name) == ["Katherine Liu"])
        #expect(page.merges.first?.merge.id == scene.proposal.id)

        let entry = try #require(page.merges.first)
        model.requestUndoMerge(entry)
        #expect(model.people.prompt == .undoMerge(entry, person: page.person))
        await model.confirmPersonPrompt()
        #expect(model.personPage?.merges.isEmpty == true && model.personPage?.person.aliases == ["刘老师"])
        #expect(Set(model.people.overview.map(\.id)).isSuperset(of: [scene.kate.id, scene.katherine.id]))
        // 撤销过：这条建议不会再出现。
        #expect(model.people.suggestions.isEmpty)
        #expect(await scene.markedDistinct(scene.kate.id, scene.katherine.id))
    }

    @Test("rejecting a suggestion keeps both profiles; merging from the person page follows the kept profile")
    func rejectAndManualMerge() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.show(category: "social")
        await model.rejectMerge(try #require(model.people.suggestions.first))
        #expect(model.people.suggestions.isEmpty && model.people.overview.count == 4)
        #expect(await scene.markedDistinct(scene.kate.id, scene.katherine.id))

        // 人物页上的"合并其他人物…"：筛选、选一份、决定用哪个名称。
        await model.showPerson(id: scene.dentist.id)
        model.beginMergePicker()
        #expect(model.mergeCandidates.count == 3 && !model.mergeCandidates.contains { $0.id == scene.dentist.id })
        model.people.mergePicker?.query = "导师"
        #expect(model.mergeCandidates.map(\.id) == [scene.advisor.id])
        model.people.mergePicker?.query = "没有这个人"
        #expect(model.mergeCandidates.isEmpty)
        model.chooseMergeTarget(scene.advisor.id)
        #expect(model.people.mergePicker?.target?.id == scene.advisor.id && model.people.mergePicker?.keepsCurrentName == true)
        model.chooseMergeTarget(nil)
        #expect(model.people.mergePicker?.target == nil)
        model.chooseMergeTarget(scene.advisor.id)
        model.people.mergePicker?.keepsCurrentName = false
        await model.confirmMergePicker()
        #expect(model.people.mergePicker == nil)
        // 保留的是导师那份；页面跟过去。
        #expect(model.personPage?.person.id == scene.advisor.id)
        #expect(model.personPage?.merges.map(\.name) == ["陈晓"])
        #expect(model.people.overview.count == 3)
    }

    @Test("deleting a person keeps every linked memory and Amai does not recreate the profile")
    func delete() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.showPerson(id: scene.advisor.id)
        let linked = try #require(model.personPage?.memories.map(\.id))
        #expect(linked.count == 7)
        model.requestDeletePerson()
        #expect(model.people.prompt == .delete(scene.advisor, memoryCount: 7))
        await model.confirmPersonPrompt()
        #expect(model.actionError == nil && model.people.selectedId == nil && model.people.prompt == nil)
        #expect(!model.people.overview.contains { $0.id == scene.advisor.id })
        for id in linked { #expect(try await scene.base.memory(id) != nil) }
        // 这个人名下的社交记忆回到"尚未关联人物"（"约定"那条还关联着 Kate）。
        #expect(Set(model.unlinkedSocial.map(\.id)) == [scene.relation, scene.talk, scene.custom, scene.loose])
        await #expect(throws: StoreError.self) {
            _ = try await scene.store.write {
                try $0.createPerson(
                    PersonWrite(displayName: "陈老师", privacy: .inherited(floor: PrivacyFloor(level: .personal))), by: PeopleScene.run
                )
            }
        }
    }

    @Test("identifying people asks first, reports progress, the result and failures; it is not offered without the closure")
    func identify() async throws {
        let scene = try await PeopleScene.make()
        let store = scene.store
        let loose = scene.loose, dentist = scene.dentist.id
        // 替身：像 Agent 的一次运行那样把那条没有关联的记忆关联到一个人。界面自己不调用模型。
        let model = scene.model(identify: {
            _ = try? await store.write { try $0.linkPersonMemory(personId: dentist, memoryId: loose, by: PeopleScene.run) }
            return nil
        })
        await model.show(category: "social")
        #expect(model.canIdentifyPeople && model.people.identification == .idle)
        model.requestIdentifyPeople()
        #expect(model.people.prompt == .identify(count: 1))
        await model.confirmPersonPrompt()
        #expect(model.people.identification == .finished("已经为 1 条社交记忆关联了人物。"))
        #expect(model.unlinkedSocial.isEmpty)
        // 都关联上了：不再要求识别，但结果还留着；离开社交分类之后清掉。
        model.requestIdentifyPeople()
        #expect(model.people.prompt == nil)
        await model.show(category: "work")
        #expect(model.people.identification == .idle)

        let failing = scene.model(identify: { "模型不可用" })
        await failing.show(category: "social")
        _ = try await store.write { try $0.unlinkPersonMemory(personId: dentist, memoryId: loose, by: PeopleScene.run) }
        await failing.load()
        failing.requestIdentifyPeople()
        await failing.confirmPersonPrompt()
        #expect(failing.people.identification == .failed("模型不可用"))
        #expect(failing.canIdentifyPeople && failing.unlinkedSocial.map(\.id) == [loose])

        // 只读预览里不提供，也不执行。
        let preview = scene.model(isPreview: true, identify: { nil })
        await preview.show(category: "social")
        #expect(!preview.canIdentifyPeople)
        preview.requestIdentifyPeople()
        #expect(preview.people.prompt == nil)
    }

    @Test("the read-only preview shows people but refuses every change")
    func readOnly() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model(isPreview: true)
        await model.showPerson(id: scene.advisor.id)
        let page = try #require(model.personPage)
        model.beginEditPerson()
        model.beginMergePicker()
        model.requestDeletePerson()
        model.requestUnlink(person: page.person, memory: try #require(page.memories.first))
        #expect(model.people.editor == nil && model.people.mergePicker == nil && model.people.prompt == nil)
        #expect(model.actionError == .readOnly)
        await model.setPersonLevel(.restricted)
        #expect(await scene.person(scene.advisor.id)?.privacyLevel == page.person.privacyLevel)
        await model.closePerson()
        model.beginCreatePerson()
        #expect(model.people.editor == nil)
    }
}

@Suite("People · rendering", .serialized)
@MainActor
struct PeopleRenderingTests {
    static let page = CGSize(width: 1100, height: 1400)
    static let inspector = CGSize(width: 400, height: 1400)
    /// 界面上不应出现的内部说法。
    static let internalTerms = ["主数据库", "person_id", "实体", "档案标识", "记忆条目"]

    @Test("the social category shows merge suggestions, people and unlinked memories")
    func list() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model(identify: { nil })
        await model.show(category: "social")
        let texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("「Katherine Liu」和「Kate」可能是同一个人"))
        #expect(texts.shows("两份档案的邮件署名相同"))
        #expect(texts.shows("合并…") && texts.shows("不是同一个人"))
        #expect(texts.shows("人物"))
        // 一行里：名称、别名、关系与机构、关联了多少条记忆。
        #expect(texts.shows("陈晓") && texts.shows("陈老师") && texts.shows("导师 · 东都大学"))
        #expect(texts.shows("6 条记忆 · 最近 ") && texts.shows("1 条记忆 · 最近 "))
        #expect(texts.shows("牙医") && texts.shows("还没有关联的记忆"))
        #expect(texts.shows("受你的保护"))
        #expect(texts.shows("尚未关联人物"))
        #expect(texts.shows("有 1 条社交记忆还没有关联到人物") && texts.shows("识别人物…"))
        #expect(texts.shows("小周是合租的室友"))
        // 已经关联到人物的记忆不在列表页上重复。
        #expect(!texts.shows("陈晓建议把实验拆成两篇"))
        for term in Self.internalTerms { #expect(!texts.shows(term)) }

        // 进行中与没有完成。
        model.people.identification = .running
        var line = ObservationUIRender.texts(of: IdentifyPeopleLine(model: model, count: 1), size: CGSize(width: 700, height: 80))
        #expect(line.shows("正在从已有的记忆里识别人物"))
        model.people.identification = .failed("模型不可用")
        line = ObservationUIRender.texts(of: IdentifyPeopleLine(model: model, count: 1), size: CGSize(width: 700, height: 80))
        #expect(line.shows("识别没有完成：模型不可用") && line.shows("重试…"))
    }

    @Test("the person page shows the profile, memories by section and category, evidence, revisions and merges")
    func personPage() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.show(category: "social")
        model.requestMerge(try #require(model.people.suggestions.first))
        await model.confirmPersonPrompt()
        await model.showPerson(id: scene.advisor.id)
        model.people.showsRevisions = true
        model.people.showsHistory = true
        model.people.showsEvidence = true
        var texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("陈晓") && texts.shows("又名 陈老师"))
        #expect(texts.shows("回到人物列表") || texts.shows("人物"))
        // "更多"与等级是菜单，离屏渲染里读不到菜单的标题：只检查按钮。
        #expect(texts.shows("编辑"))
        #expect(texts.shows("受你的保护（你改过）"))
        #expect(texts.shows("基本信息") && texts.shows("关系") && texts.shows("导师") && texts.shows("机构") && texts.shows("东都大学"))
        #expect(texts.shows("备注") && texts.shows("邮件比电话快") && texts.shows("office") && texts.shows("3 号馆"))
        #expect(texts.shows("与你的关系") && texts.shows("陈晓是论文导师，每两周面谈一次"))
        #expect(texts.shows("重要交流") && texts.shows("陈晓建议把实验拆成两篇"))
        #expect(texts.shows("约定") && texts.shows("答应周五前把初稿发给陈晓和 Kate"))
        #expect(texts.shows("相关项目") && texts.shows("Amai") && texts.shows("正在开发 Amai 的截图采集"))
        #expect(texts.shows("其他关联记忆") && texts.shows("财务 · 收入") && texts.shows("社交 · 饭局"))
        #expect(texts.shows("历史 · 已撤下 1 条") && texts.shows("每天跑步 5 公里"))
        #expect(texts.shows("档案记录") && texts.shows("来源证据 · ") && texts.shows("每条记忆另有自己的证据") && texts.shows("实现截图采集"))
        #expect(texts.shows("档案的修改记录 · 1 次") && texts.shows("你修改之前"))
        // 列表页的内容被人物页盖住，不再读得到。
        #expect(!texts.shows("尚未关联人物"))
        for term in Self.internalTerms { #expect(!texts.shows(term)) }

        // 合并过的那一位：合并记录与撤销。
        await model.showPerson(id: scene.kate.id)
        texts = ObservationUIRender.texts(of: PersonPageView(model: model), size: Self.page)
        #expect(texts.shows("Katherine Liu") && texts.shows("又名 Kate、刘老师"))
        #expect(texts.shows("合并记录") && texts.shows("已并入：Kate") && texts.shows("撤销合并…"))
        // 没有的节不出现。
        #expect(!texts.shows("相关项目") && !texts.shows("来源证据") && !texts.shows("档案的修改记录") && !texts.shows("历史 · 已撤下"))

        // 没有关联任何记忆的人。
        await model.showPerson(id: scene.dentist.id)
        texts = ObservationUIRender.texts(of: PersonPageView(model: model), size: Self.page)
        #expect(texts.shows("牙医") && texts.shows("还没有关联的记忆"))
        #expect(!texts.shows("与你的关系") && !texts.shows("又名"))
    }

    @Test("a memory's inspector lists related people in any category")
    func inspector() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.show(category: "work")
        await model.select(scene.base.m1)
        var texts = ObservationUIRender.texts(of: MemoryInspector(model: model), size: Self.inspector)
        #expect(texts.shows("相关人物") && texts.shows("陈晓") && texts.shows("导师 · 东都大学"))
        // "添加人物"是菜单，离屏渲染里读不到它的标题。
        #expect(texts.shows("解除关联…"))

        await model.show(category: "general")
        await model.select(scene.base.m2)
        texts = ObservationUIRender.texts(of: MemoryInspector(model: model), size: Self.inspector)
        #expect(texts.shows("相关人物") && texts.shows("Katherine Liu"))

        await model.show(category: "social")
        await model.select(scene.loose)
        texts = ObservationUIRender.texts(of: MemoryInspector(model: model), size: Self.inspector)
        #expect(texts.shows("这条记忆还没有关联到人物"))

        // 只读预览里只列出，不能增减。
        let preview = scene.model(isPreview: true)
        await preview.show(category: "work")
        await preview.select(scene.base.m1)
        texts = ObservationUIRender.texts(of: MemoryInspector(model: preview), size: Self.inspector)
        #expect(texts.shows("相关人物") && texts.shows("陈晓"))
        #expect(!texts.shows("解除关联…"))
    }

    @Test("the editor, the merge picker and every confirmation say what will happen")
    func sheetsAndPrompts() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.showPerson(id: scene.advisor.id)
        model.beginEditPerson()
        var texts = ObservationUIRender.texts(of: PersonEditorView(model: model), size: CGSize(width: 560, height: 900))
        #expect(texts.shows("编辑人物") && texts.shows("别名") && texts.shows("添加别名"))
        for label in ["关系", "机构", "职务", "所在地", "联系方式", "备注"] { #expect(texts.shows(label)) }
        #expect(texts.shows("其他信息") && texts.shows("添加一项"))
        #expect(texts.shows("这份档案受你的保护"))
        model.people.editor?.name = ""
        await model.savePersonEditor()
        texts = ObservationUIRender.texts(of: PersonEditorView(model: model), size: CGSize(width: 560, height: 900))
        #expect(texts.shows("名称不能为空"))
        model.cancelPersonEditor()

        model.beginCreatePerson()
        model.people.editor?.name = "陈晓"
        texts = ObservationUIRender.texts(of: PersonEditorView(model: model), size: CGSize(width: 560, height: 900))
        #expect(texts.shows("新建人物") && texts.shows("隐私等级"))
        #expect(texts.shows("同名不代表是同一个人"))
        model.cancelPersonEditor()

        model.beginMergePicker()
        texts = ObservationUIRender.texts(of: PersonMergePickerView(model: model), size: CGSize(width: 520, height: 520))
        #expect(texts.shows("合并其他人物") && texts.shows("Katherine Liu") && texts.shows("牙医"))
        model.chooseMergeTarget(scene.dentist.id)
        texts = ObservationUIRender.texts(of: PersonMergePickerView(model: model), size: CGSize(width: 520, height: 520))
        #expect(texts.shows("合并之后的名称") && texts.shows("陈晓（导师 · 东都大学）") && texts.shows("陈晓（牙医）"))
        #expect(texts.shows("合并可以撤销") && texts.shows("重新选择"))
        model.cancelMergePicker()

        // 确认的说明：合并可以撤销；解除关联与删除之后 Amai 不会自己改回来；识别可能用到云端模型。
        let page = try #require(model.personPage)
        let suggestion = PersonMergeSuggestion(merge: scene.proposal, kept: scene.katherine, merged: scene.kate)
        #expect(PersonPromptText.title(.merge(suggestion)) == "把「Katherine Liu」和「Kate」合并为一个人？")
        #expect(PersonPromptText.message(.merge(suggestion)).contains("合并可以撤销"))
        let entry = PersonMergeEntry(merge: scene.proposal, name: "Kate")
        #expect(PersonPromptText.title(.undoMerge(entry, person: scene.katherine)) == "撤销与「Kate」的合并？")
        #expect(PersonPromptText.message(.undoMerge(entry, person: scene.katherine)).contains("恢复成一份独立的档案"))
        let unlink = PersonPrompt.unlink(person: page.person, memory: try #require(page.memories.first))
        #expect(PersonPromptText.message(unlink).contains("记忆本身会保留") && PersonPromptText.message(unlink).contains("不会自己再把它关联回去"))
        let delete = PersonPromptText.message(.delete(page.person, memoryCount: 7))
        #expect(delete.contains("关联的 7 条记忆会保留") && delete.contains("不会自己再用这个名称建立档案"))
        #expect(PersonPromptText.message(.delete(scene.dentist, memoryCount: 0)).contains("记忆不受影响"))
        let identify = PersonPromptText.message(.identify(count: 3))
        #expect(identify.contains("记忆生成") && identify.contains("云端模型") && identify.contains("记忆的文字会发送给它"))
        // 同名的两个人：靠关系与机构分清。
        #expect(PersonText.menuTitle(scene.dentist) == "陈晓（牙医）")
        #expect(MergeSuggestionList.detail(PersonMergeSuggestion(merge: scene.proposal, kept: scene.advisor, merged: scene.dentist))
            == "陈晓（导师 · 东都大学） / 陈晓（牙医）")
    }

    @Test("empty states: nothing at all, memories without people, and no search results")
    func emptyStates() async throws {
        let scene = try await MemoryUIScene.make()
        let model = scene.memoryModel()
        await model.show(category: "social")
        var texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("还没有人物，也没有社交记忆"))
        #expect(texts.shows("新建人物") && texts.shows("新建记忆"))
        #expect(!texts.shows("无法读取记忆"))

        _ = try await scene.store.write {
            try $0.createMemory(
                MemoryWrite(category: "social", section: "关系", text: "小周是合租的室友", privacy: .inherited(floor: PrivacyFloor(level: .personal))),
                by: MemoryUIScene.run
            )
        }
        await model.load()
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("还没有人物档案"))
        #expect(texts.shows("尚未关联人物") && texts.shows("小周是合租的室友"))
        #expect(texts.shows("可以在详情里为它关联人物"))
        #expect(!texts.shows("识别人物…"))

        model.keywords = "没有这个词"
        await model.submitSearch()
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("没有找到符合条件的人物或记忆"))
    }

    @Test("search results put matching people above matching memories")
    func searchResults() async throws {
        let scene = try await PeopleScene.make()
        let model = scene.model()
        await model.show(category: "social")
        model.keywords = "陈晓"
        await model.submitSearch()
        let texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: Self.page)
        #expect(texts.shows("找到 2 位人物") && texts.shows("牙医") && texts.shows("导师 · 东都大学"))
        #expect(texts.shows("条记忆") && texts.shows("社交") && texts.shows("陈晓建议把实验拆成两篇"))
        #expect(!texts.shows("尚未关联人物"))
    }

    @Test("very long names, aliases and attribute values lay out at the minimum width in all three languages", arguments: ["zh-Hans", "en", "ja"])
    func longContent(locale: String) async throws {
        let scene = try await PeopleScene.make()
        let long = String(repeating: "Maximilian-Alexander von Hohenzollern-Sigmaringen ", count: 2).trimmingCharacters(in: .whitespaces)
        let relation = scene.relation
        let person = try await scene.store.write {
            try $0.createPerson(
                PersonWrite(
                    displayName: long, aliases: (1...8).map { "とても長い別名その\($0)・ロングエイリアス" },
                    attributes: [PersonAttribute.note: String(repeating: "这是一段很长的备注。", count: 30), "a-very-long-custom-attribute-key": "value"],
                    privacy: .inherited(floor: PrivacyFloor(level: .personal))
                ),
                memories: [relation], by: .user
            )
        }
        let model = scene.model()
        await model.showPerson(id: person.id)
        let narrow = CGSize(width: 420, height: 1400)
        var texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: narrow, locale: locale)
        #expect(texts.shows(long) && texts.shows("とても長い別名その8"))
        #expect(texts.shows("a-very-long-custom-attribute-key"))
        await model.closePerson()
        texts = ObservationUIRender.texts(of: MemoryPageView(model: model), size: narrow, locale: locale)
        #expect(texts.shows(long))
    }

    @Test("the erase sheet lists people whose only sources are being deleted")
    func eraseSheet() async throws {
        var env = ObservationUIFixture.environment(try await ObservationUIFixture.seeded())
        env.derivedImpact = { _, _ in ObservationEraseImpact(removed: ["调试截图功能"], retained: [], removedPeople: ["路人甲"]) }
        let model = ObservationBrowserModel(env: env, calendar: ObservationUIFixture.calendar)
        await model.beginErase()
        let texts = ObservationUIRender.texts(of: ObservationEraseSheet(model: model), size: CGSize(width: 520, height: 560))
        #expect(texts.shows("将一并删除的人物档案（1）") && texts.shows("路人甲"))
    }
}
