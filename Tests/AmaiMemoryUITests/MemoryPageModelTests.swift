import AmaiCore
import AmaiModels
import Foundation
import Testing
@testable import AmaiMemoryUI

private typealias Scene = MemoryUIScene

@Suite("Memory page · browsing, detail and evidence")
@MainActor
struct MemoryPageBrowsingTests {
    @Test("the page opens on All with recent changes; a category lists its active memories, retired ones and notes apart")
    func browse() async throws {
        let scene = try await Scene.make()
        _ = try await scene.database.createNote(
            scope: .category("goals"), body: "我自己写的目标笔记\n", privacy: PrivacyVerdict(level: .personal, basis: .user), by: .user
        )
        let model = scene.memoryModel()
        #expect(model.phase == .idle)
        await model.refreshIfNeeded()
        #expect(model.phase == .loaded)
        // 默认是"综合"：没有"全部"这个分类。
        #expect(model.category == "general")
        #expect(model.memories.map(\.id) == [scene.m2])
        #expect(model.retired.isEmpty && model.notes.isEmpty)
        #expect(MemoryOrganizer.categories == ["general", "work", "social", "goals", "health", "finance"])

        await model.show(category: "work")
        #expect(model.memories.map(\.id) == [scene.m1])

        // 分类页：有效的记忆、已撤下的记忆与手写的笔记分开。
        await model.show(category: "goals")
        #expect(model.memories.isEmpty)
        #expect(model.retired.map(\.id) == [scene.m4])
        #expect(model.notes.map(\.body) == ["我自己写的目标笔记\n"])

        // 检索只看有效的记忆，不带历史与笔记。
        model.keywords = "跑步"
        await model.load()
        #expect(model.memories.isEmpty && model.retired.isEmpty && model.notes.isEmpty)
        #expect(model.isSearchResult)
        await model.clearSearch()
        #expect(!model.isSearchResult && model.retired.count == 1)
    }

    @Test("switching the category closes the detail and collapses what was expanded")
    func switchingCategory() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "finance")
        await model.select(scene.m3)
        model.beginEdit()
        model.editor?.text = "11 月工资 31000 元"
        await model.saveEditor()
        #expect(model.selection == scene.m3)
        model.toggleExpanded("retired")
        #expect(model.isExpanded("retired"))

        // 重新读取同一个分类：展开的状态留着。
        await model.show(category: "finance")
        #expect(model.selection == scene.m3 && model.isExpanded("retired"))

        await model.show(category: "work")
        #expect(model.selection == nil)
        #expect(model.expanded.isEmpty)
        #expect(model.memories.map(\.id) == [scene.m1])
    }

    @Test("keyword search finds memories in every category, whichever category is shown")
    func keywords() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        // 在综合里搜，找到的是工作里的那条。
        model.keywords = "  截图采集 "
        await model.load()
        #expect(model.category == "general" && model.isSearchResult)
        #expect(model.memories.map(\.id) == [scene.m1])
        #expect(model.submittedKeywords == "截图采集")

        model.keywords = "工资"
        await model.load()
        #expect(model.memories.map(\.id) == [scene.m3])

        model.keywords = "不存在的词语"
        await model.load()
        #expect(model.memories.isEmpty && model.phase == .loaded)

        // 清掉关键词回到当前分类。
        await model.clearSearch()
        #expect(!model.isSearchResult && model.memories.map(\.id) == [scene.m2])

        // 结果按分类分组：当前分类在最前面，其余按页面上的顺序。
        var records: [MemoryRecord] = []
        for id in [scene.m3, scene.m1, scene.m2] { records.append(try #require(try await scene.memory(id))) }
        #expect(MemoryOrganizer.searchGroups(records, current: "work").map(\.id) == ["work", "general", "finance"])
        #expect(MemoryOrganizer.searchGroups(records, current: "social").map(\.id) == ["general", "work", "finance"])
    }

    @Test("the detail shows source days, fields, level, basis, protection and the evidence with dead links marked")
    func detailAndEvidence() async throws {
        let scene = try await Scene.make()
        let probe = EvidenceProbe()
        let model = scene.memoryModel(opened: probe)
        await model.show(category: "finance")

        await model.select(scene.m3)
        let m3 = try #require(model.selectedMemory)
        #expect(m3.attributes == ["amount": "30000", "currency": "CNY"])
        #expect(m3.privacyLevel == .sensitive && m3.privacyBasis == .user)
        #expect(m3.isUserProtected)
        #expect(MemoryLabels.protectionReasons(m3) == ["你写的"])

        await model.select(scene.m2)
        let m2 = try #require(model.selectedMemory)
        #expect(m2.sourceDays == ["2026-10-17"])
        #expect(MemoryLabels.privacyBasis(m2.privacyBasis, level: m2.privacyLevel) == "迁移时的初值")
        #expect(MemoryLabels.origin(m2.origin) == "从 Markdown 记忆导入")
        #expect(!m2.isUserProtected)
        #expect(model.evidence == .loaded([], hidden: 0))

        await model.select(scene.m1)
        let m1 = try #require(model.selectedMemory)
        #expect(MemoryLabels.privacyBasis(m1.privacyBasis, level: m1.privacyLevel) == "继承自来源")
        #expect(MemoryLabels.origin(m1.origin) == "Amai 整理生成")
        guard case .loaded(let items, let hidden) = model.evidence else { throw ObservationUITestFailure() }
        #expect(hidden == 0)
        #expect(items.count == 3)
        let activity = try #require(items.first { $0.link.target == .activity(scene.a1) })
        guard case .activity(let record)? = activity.description else { throw ObservationUITestFailure() }
        #expect(record.title == "实现截图采集")
        #expect(activity.destination == .activity(id: scene.a1, day: Scene.today))

        let block = try #require(items.first { $0.link.target == .block(scene.blockId) })
        guard case .block(let evidence)? = block.description else { throw ObservationUITestFailure() }
        #expect(evidence.text == "func captureFrame() 实现截图")
        #expect(evidence.appName == "Xcode")
        // 内容块跳到它最近出现的那条感知数据。
        guard case .observation(let observationId, _)? = block.destination else { throw ObservationUITestFailure() }
        #expect(["xcode-1", "xcode-2", "xcode-3"].contains(observationId))

        let dead = try #require(items.first { $0.link.target == .observation("safari-1") })
        #expect(dead.link.state == .sourceDeleted)
        #expect(dead.description == nil && dead.destination == nil)
        #expect(MemoryLabels.linkState(dead.link.state) == "来源已删除")

        // 跳转交给 App 的闭包；失效的关联不跳。
        model.open(activity)
        model.open(dead)
        #expect(probe.destinations == [.activity(id: scene.a1, day: Scene.today)])
        #expect(model.canOpenEvidence)
    }

    @Test("revisions are listed oldest first and only after asking; merged and retired rows count as history")
    func revisions() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "work")
        await model.select(scene.m1)
        #expect(model.revisions == .hidden)
        await model.showRevisions()
        #expect(model.revisions == .loaded([]))

        model.beginEdit()
        model.editor?.text = "正在开发 Amai 的窗口级截图采集"
        await model.saveEditor()
        #expect(model.editor == nil)
        await model.showRevisions()
        guard case .loaded(let revisions) = model.revisions else { throw ObservationUITestFailure() }
        #expect(revisions.map(\.text) == ["正在开发 Amai 的截图采集"])
        #expect(revisions.first?.changedBy == "user")
        model.hideRevisions()
        #expect(model.revisions == .hidden)
    }
}

@Suite("Memory page · writing")
@MainActor
struct MemoryPageWritingTests {
    @Test("a new memory is written by the user with the level the user chose (L1 by default)")
    func create() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "health")
        model.beginCreate()
        #expect(model.editor?.mode == .create)
        #expect(model.editor?.category == "health")
        #expect(model.editor?.level == .personal)
        model.editor?.section = " 运动 "
        model.editor?.text = "  膝盖不适，暂停跑步  "
        model.addEditorField()
        let field = try #require(model.editor?.fields.first)
        model.editor?.fields[0].key = "since"
        model.editor?.fields[0].value = "2026-10"
        model.addEditorField()
        model.removeEditorField(try #require(model.editor?.fields.last?.id))
        #expect(model.editor?.fields.map(\.id) == [field.id])
        await model.saveEditor()

        #expect(model.editor == nil)
        let created = try #require(model.selectedMemory)
        #expect(created.text == "膝盖不适，暂停跑步")
        #expect(created.section == "运动")
        #expect(created.category == "health")
        #expect(created.attributes == ["since": "2026-10"])
        #expect(created.origin == "user")
        #expect(created.privacyLevel == .personal && created.privacyBasis == .user)
        #expect(created.isUserProtected)
        #expect(model.memories.map(\.id) == [created.id])

        // L4（绝不发给云端模型）只有用户能设：用户新建时可以直接选。
        model.beginCreate()
        model.editor?.text = "银行卡密码提示问题的答案"
        model.editor?.level = .cloudProhibited
        await model.saveEditor()
        #expect(model.selectedMemory?.privacyLevel == .cloudProhibited)
        #expect(model.selectedMemory?.privacyBasis == .user)
    }

    @Test("creating a memory that already exists selects the existing one and says so")
    func createDuplicate() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.load()
        model.beginCreate()
        model.editor?.text = "喜欢在早上写代码"
        await model.saveEditor()
        #expect(model.selectedMemory?.id == scene.m2)
        #expect(model.notice?.contains("没有新建") == true)
    }

    @Test("editing writes only what changed, marks the memory as edited by the user and keeps the old version")
    func edit() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "general")
        await model.select(scene.m2)
        model.beginEdit()
        #expect(model.editor?.mode == .edit(id: scene.m2))
        #expect(model.editor?.section == "个人偏好")
        // 没有改动：不写入，不产生历史版本，也不算用户改过。
        await model.saveEditor()
        #expect(try await scene.database.memoryRevisions(id: scene.m2, as: .owner).isEmpty)
        #expect(try await scene.memory(scene.m2)?.userEditedAt == nil)

        model.beginEdit()
        model.editor?.section = "作息"
        model.addEditorField()
        model.editor?.fields[0].key = "time"
        model.editor?.fields[0].value = "早上"
        await model.saveEditor()
        let edited = try #require(try await scene.memory(scene.m2))
        #expect(edited.text == "喜欢在早上写代码")
        #expect(edited.section == "作息")
        #expect(edited.attributes == ["time": "早上"])
        #expect(edited.userEditedAt != nil && edited.isUserProtected)
        #expect(MemoryLabels.protectionReasons(edited) == ["你改过"])
        #expect(try await scene.database.memoryRevisions(id: scene.m2, as: .owner).map(\.section) == ["个人偏好"])
        #expect(model.memories.map(\.section) == ["作息"])
    }

    @Test("editor validation: empty text, duplicate field names and duplicate memories keep the draft open")
    func editValidation() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "work")
        await model.select(scene.m1)

        model.beginEdit()
        model.editor?.text = "   \n"
        await model.saveEditor()
        #expect(model.editor?.error == .emptyText)

        model.editor?.text = "改过的文字"
        model.addEditorField()
        model.addEditorField()
        model.editor?.fields[0].key = "k"
        model.editor?.fields[1].key = " k "
        await model.saveEditor()
        #expect(model.editor?.error == .duplicateField)

        model.cancelEditor()
        _ = try await scene.database.createMemory(
            MemoryWrite(category: "work", text: "另一条工作记忆", privacy: .fixed(PrivacyVerdict(level: .personal, basis: .user))), by: .user
        )
        model.beginEdit()
        model.editor?.text = "另一条工作记忆"
        await model.saveEditor()
        #expect(model.editor?.error == .duplicateText)
        #expect(model.editor?.isSaving == false)
        #expect(try await scene.memory(scene.m1)?.text == "正在开发 Amai 的截图采集")
        #expect(model.editor?.error?.message == "同一分类里已经有一条文字完全相同的记忆。")
    }

    @Test("confirming protects the memory from automatic rewrites")
    func confirm() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "work")
        await model.select(scene.m1)
        await model.confirmSelected()
        #expect(model.actionError == nil)
        let confirmed = try #require(model.selectedMemory)
        #expect(confirmed.confirmedAt != nil && confirmed.isUserProtected)
        #expect(MemoryLabels.protectionReasons(confirmed) == ["你确认过"])
        await #expect(throws: StoreError.self) {
            try await scene.database.updateMemory(id: scene.m1, MemoryChange(text: "Agent 改写"), by: Scene.run)
        }
    }

    @Test("retiring takes the memory out of the list but keeps the row and its history")
    func retire() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "general")
        await model.select(scene.m2)
        await model.retireSelected()
        #expect(model.memories.isEmpty)
        #expect(model.retired.map(\.id) == [scene.m2])
        #expect(model.selectedMemory?.status == .retired)
        #expect(try await scene.database.memoryRevisions(id: scene.m2, as: .owner).map(\.status) == [.active])
        // 撤下之后不能再编辑、确认或撤下。
        model.beginEdit()
        #expect(model.editor == nil)
    }

    @Test("deleting asks first, explains what goes with it, and removes merged rows and history")
    func delete() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "work")
        await model.select(scene.m1)

        // 没有经过确认的删除什么都不做。
        await model.confirmDeletion()
        #expect(try await scene.memory(scene.m1) != nil)

        await model.requestDeleteSelected()
        let prompt = try #require(model.pendingDeletion)
        #expect(prompt.id == scene.m1)
        #expect(prompt.mergedCount == 1)
        // M5 被合并时留下了一个历史版本，它随 M1 一起删除。
        #expect(prompt.revisionCount == 1)
        #expect(prompt.message.contains("被合并进它的 1 条旧条目和 1 个历史版本"))
        #expect(prompt.message.contains("历史版本"))
        model.cancelDeletion()
        #expect(model.pendingDeletion == nil)
        #expect(try await scene.memory(scene.m1) != nil)

        await model.requestDeleteSelected()
        await model.confirmDeletion()
        #expect(model.actionError == nil)
        #expect(model.selection == nil && model.detail == .none)
        #expect(model.memories.isEmpty)
        // 被合并进它的旧条目（按旧标识查找会落到保留的那条）与历史版本一并删除。
        #expect(try await scene.memory(scene.m1) == nil)
        #expect(try await scene.memory(scene.m5) == nil)
        #expect(try await scene.database.memoryRevisions(id: scene.m5, as: .owner).isEmpty)
    }

    @Test("the user can lower a level, raise it, and set L4; the basis becomes the user's")
    func levels() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel()
        await model.show(category: "finance")
        await model.select(scene.m3)
        await model.setLevel(.shareable)
        #expect(model.selectedMemory?.privacyLevel == .shareable)
        await model.select(scene.m3)
        await model.show(category: "work")
        await model.select(scene.m1)
        await model.setLevel(.cloudProhibited)
        #expect(model.selectedMemory?.privacyLevel == .cloudProhibited)
        #expect(model.selectedMemory?.privacyBasis == .user)
        #expect(model.memories.first?.privacyLevel == .cloudProhibited)
        await model.setLevel(.personal)
        #expect(model.selectedMemory?.privacyLevel == .personal)
    }
}

@Suite("Memory page · preview mode and errors")
@MainActor
struct MemoryPageGuardTests {
    @Test("before the switch every editing operation is refused and nothing is written")
    func readOnly() async throws {
        let scene = try await Scene.make()
        let model = scene.memoryModel(isPreview: true)
        #expect(model.isReadOnly)
        await model.show(category: "work")
        #expect(model.memories.count == 1)
        await model.select(scene.m1)
        // 浏览、证据与历史版本照常可用。
        guard case .loaded(let items, _) = model.evidence else { throw ObservationUITestFailure() }
        #expect(items.count == 3)
        await model.showRevisions()
        #expect(model.revisions == .loaded([]))

        model.beginCreate()
        #expect(model.editor == nil && model.actionError == .readOnly)
        model.beginEdit()
        #expect(model.editor == nil)
        await model.confirmSelected()
        await model.retireSelected()
        await model.setLevel(.cloudProhibited)
        await model.requestDeleteSelected()
        #expect(model.pendingDeletion == nil)
        #expect(model.actionError == .readOnly)

        // 草稿即使被塞进来也写不进去。
        model.editor = MemoryEditor(creatingIn: "work")
        model.editor?.text = "预览里写的"
        await model.saveEditor()
        #expect(model.editor?.error == .readOnly)

        let m1 = try #require(try await scene.memory(scene.m1))
        #expect(m1.confirmedAt == nil && m1.status == .active && m1.privacyBasis == .inherited)
        #expect(try await scene.database.searchMemories(MemoryQuery(), as: .owner).count == 3)
        #expect(MemoryUIError.readOnly.message == "切换之前只能预览，不能修改。")
    }

    @Test("an unusable store shows an error instead of an empty list")
    func unavailable() async throws {
        let model = MemoryPageModel(env: .unavailable(.unusable, isPreview: false))
        await model.load()
        #expect(model.phase == .failed(.storeUnusable))
        #expect(model.memories.isEmpty)
        let disabled = MemoryPageModel(env: .unavailable(.disabled, isPreview: true))
        await disabled.load()
        #expect(disabled.phase == .failed(.storeDisabled))
    }

    @Test("a failing write shows an explanation and leaves the page usable")
    func failingWrites() async throws {
        let scene = try await Scene.make()
        var env = scene.environment()
        env.deleteMemory = { _ in throw StoreError.unusable("disk") }
        env.setMemoryPrivacy = { _, _ in throw ObservationUITestFailure() }
        env.confirmMemory = { id in throw StoreError.notFound(kind: "memory", id: id) }
        env.memoryRevisions = { _ in throw StoreError.unusable("disk") }
        env.evidence = { _ in throw StoreError.unusable("disk") }
        let model = MemoryPageModel(env: env)
        await model.show(category: "work")
        await model.select(scene.m1)
        #expect(model.evidence == .failed(.storeUnusable))

        await model.setLevel(.restricted)
        #expect(model.actionError == .failed("ObservationUITestFailure"))
        await model.confirmSelected()
        #expect(model.actionError == .notFound)

        await model.requestDeleteSelected()
        // 读不出历史版本的数量时仍然可以确认，说明里不给数字。
        let prompt = try #require(model.pendingDeletion)
        #expect(prompt.revisionCount == nil)
        #expect(!prompt.message.contains("0 个"))
        await model.confirmDeletion()
        #expect(model.actionError == .storeUnusable)
        #expect(model.selectedMemory?.id == scene.m1)
        #expect(try await scene.memory(scene.m1) != nil)

        await model.showRevisions()
        #expect(model.revisions == .failed(.storeUnusable))
        #expect(model.phase == .loaded)
    }

    @Test("store errors map to messages without internal details")
    func errorMapping() {
        #expect(MemoryUIError(StoreError.invalidWrite("memory m-1 in the same category already has exactly this text; merge the two instead")) == .duplicateText)
        #expect(MemoryUIError(StoreError.invalidWrite("memory text is empty")) == .emptyText)
        #expect(MemoryUIError(StoreError.invalidWrite("memory m-1 was merged into m-2")) == .merged)
        #expect(MemoryUIError(StoreError.invalidWrite("activity ends before it starts")) == .invalidRange)
        #expect(MemoryUIError(StoreError.invalidWrite("something else")) == .rejected)
        #expect(MemoryUIError(StoreError.userProtected(id: "m-1", reason: "x")) == .userProtected)
        #expect(MemoryUIError(StoreError.accessDenied(principal: "p", scope: "s")) == .accessDenied)
        #expect(!MemoryUIError.rejected.message.contains("something"))
    }
}
