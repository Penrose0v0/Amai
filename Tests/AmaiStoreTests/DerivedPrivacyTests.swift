import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

// 派生数据的隐私等级（方案 §4.9、ADR-0015）：
// - 等级 = 写入方声明的等级（模型的 L0–L3 分类，存为下限）与有效关键证据里**已有等级**的最高者；两者都没有才是未分类；
// - 没有等级的证据不参与，证据之后被分类或被标成 L4 时沿来源关联逐层传播；
// - Agent 的改写只升不降，调低与 L4 只能由用户（L4 还有本地检测）来做；用户设定的不被覆盖。

/// 一屏只有一行文字的感知数据，应用是公开的：这条感知数据的等级就是那一行的等级。
private func screen(_ t: TimeInterval, _ text: String, _ level: PrivacyLevel?) -> CaptureWrite {
    capture(t, text: text, levels: [level], appLevel: .shareable)
}

@Suite struct LevelMixTests {
    private func mix(_ levels: [Int?]) -> Int? {
        var result = LevelMix()
        for level in levels { result.add(level: level) }
        return result.level
    }

    /// 合并取已有等级里最高的那个（L4 最高）；没有等级的内容不参与。
    @Test func takesTheHighestClassifiedLevelAndIgnoresUnclassified() {
        #expect(mix([0, 1]) == 1)
        #expect(mix([2, 0, 1]) == 2)
        #expect(mix([3, 4, 1]) == 4)
        // 没有等级的内容不改变结果：不会把别的内容给出的等级抹成未分类。
        #expect(mix([0, nil]) == 0)
        #expect(mix([nil, 2]) == 2)
        #expect(mix([nil, 4, nil]) == 4)
        // 一个带等级的都没有：没有依据，不给等级。
        #expect(mix([]) == nil)
        #expect(mix([nil, nil]) == nil)
        #expect(LevelMix().isEmpty)
        var onlyUnclassified = LevelMix()
        onlyUnclassified.add(level: nil)
        #expect(onlyUnclassified.isEmpty)
        // 未分类排在最低：任何明确的等级都可以替换它。
        #expect(LevelMix.rank(nil) < LevelMix.rank(0))
        #expect(LevelMix.rank(3) < LevelMix.rank(4))
    }
}

@Suite struct InheritedPrivacyTests {
    /// 等级 = 写入方声明的等级与有效关键证据里已有等级的最高者；覆盖范围的关联不参与；没有等级的证据不参与。
    @Test func levelIsTheHighestOfDeclaredLevelAndClassifiedKeyEvidence() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(screen(0, "个人的一行", .personal))
        _ = try await store.write(screen(100, "敏感的一行", .sensitive))
        _ = try await store.write(screen(200, "没分类的一行", nil))
        // 内容是公开的，但窗口标题是敏感的。
        _ = try await store.write(capture(
            300, text: "公开的一行", levels: [.shareable], title: "敏感的标题", appLevel: .shareable, titleLevel: .sensitive
        ))
        let personalBlock = try #require(try await store.blockIds("o-c-0.0").first)
        let unclassifiedBlock = try #require(try await store.blockIds("o-c-200.0").first)
        let titledBlock = try #require(try await store.blockIds("o-c-300.0").first)
        func level(_ privacy: DerivedPrivacy, _ links: [LinkWrite]) async throws -> PrivacyLevel? {
            let id = try await store.addActivity(activityWrite(privacy: privacy), links: links)
            let record = try #require(try await store.activity(id: id, as: .owner))
            #expect(record.privacyBasis == .inherited)
            return record.privacyLevel
        }
        let personal = LinkWrite(.observation("o-c-0.0"))

        let unclassified = LinkWrite(.observation("o-c-200.0"))

        #expect(try await level(inherited(.shareable), [personal]) == .personal)
        // 声明的等级高于证据：取声明的。引用更少、更低的证据不会让等级变低。
        #expect(try await level(inherited(.sensitive), [personal]) == .sensitive)
        // 覆盖范围不参与。
        #expect(try await level(inherited(), [personal, LinkWrite(.observation("o-c-100.0"), role: .coverage)]) == .personal)
        #expect(try await level(inherited(), [personal, LinkWrite(.observation("o-c-100.0"))]) == .sensitive)
        // 没有等级的证据不参与：以声明的等级与其余证据为准，不会把派生数据拖成未分类。
        #expect(try await level(inherited(.personal), [unclassified]) == .personal)
        #expect(try await level(inherited(.shareable), [unclassified, personal]) == .personal)
        // 旧设计里"读到过未分类内容"的标志不再起作用。
        #expect(try await level(.inherited(floor: PrivacyFloor(level: .personal, unclassified: true)), [personal]) == .personal)
        // 既没有声明等级、也没有带等级的关键证据：没有依据，才是未分类。
        #expect(try await level(inherited(), []) == nil)
        #expect(try await level(inherited(), [LinkWrite(.block(unclassifiedBlock))]) == nil)
        // 整条感知数据还带着"用了哪个应用"这个字段（这里是 L0）：内容没有等级时，已有等级的只有它。
        #expect(try await level(inherited(), [unclassified]) == .shareable)
        #expect(try await level(inherited(), [LinkWrite(.observation("o-c-100.0"), role: .coverage)]) == nil)
        #expect(try await level(inherited(.shareable), []) == .shareable)
        // 内容块取它自己的等级；整条感知数据还要算上应用与窗口标题。
        #expect(try await level(inherited(), [LinkWrite(.block(personalBlock))]) == .personal)
        #expect(try await level(inherited(), [LinkWrite(.block(titledBlock))]) == .shareable)
        #expect(try await level(inherited(), [LinkWrite(.observation("o-c-300.0"))]) == .sensitive)

        // 记忆：活动取它自己的等级。
        let activity = try await store.addActivity(activityWrite(privacy: inherited()), links: [LinkWrite(.observation("o-c-100.0"))])
        let memory = try await store.addMemory(
            "由活动与一行文字得出的记忆", links: [LinkWrite(.activity(activity)), LinkWrite(.block(personalBlock))], privacy: inherited()
        )
        #expect(try await store.level(ofMemory: memory) == .sensitive)
        #expect(try await store.memory(id: memory, as: .owner)?.privacyBasis == .inherited)
    }

    /// 感知内容刚入库时都没有 L0–L3 的等级：这时派生数据用的是模型声明的等级。
    /// 证据之后被分类（模型回写到内容块、用户调整）时，派生数据在同一个事务里跟着变。
    @Test func evidenceClassifiedLaterRaisesWhatWasDerivedFromIt() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "第一行\n第二行"))
        let blocks = try await store.blockIds("o-c-0.0")
        let activity = try await store.addActivity(activityWrite(privacy: inherited(.personal)), links: [LinkWrite(.observation("o-c-0.0"))])
        let memory = try await store.addMemory("由这段时间得出的记忆", links: [LinkWrite(.activity(activity))], privacy: inherited(.shareable))
        let undeclared = try await store.addMemory("没有声明等级的记忆", links: [LinkWrite(.block(blocks[1]))], privacy: inherited())
        #expect(try await store.level(ofActivity: activity) == .personal)
        #expect(try await store.level(ofMemory: memory) == .personal)
        #expect(try await store.level(ofMemory: undeclared) == nil)
        // 有了等级就可以按授权开放给下游 Agent；没有等级的那条不开放。
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        #expect(try await store.memory(id: memory, as: downstream) != nil)
        #expect(try await store.memory(id: undeclared, as: downstream) == nil)

        // 模型把第一行判为 L2：引用这条感知数据的活动、引用活动的记忆都升到 L2，下游 Agent 随即读不到。
        try await store.setBlockPrivacy(ids: [blocks[0]], level: .sensitive, basis: .model("test-model"))
        #expect(try await store.level(ofActivity: activity) == .sensitive)
        #expect(try await store.level(ofMemory: memory) == .sensitive)
        #expect(try await store.level(ofMemory: undeclared) == nil)
        #expect(try await store.memory(id: memory, as: downstream) == nil)

        // 第二行被判为 L0：只引用它的那条记忆从未分类变成 L0，可以开放了；已经更高的不受影响。
        try await store.setBlockPrivacy(ids: [blocks[1]], level: .shareable, basis: .model("test-model"))
        #expect(try await store.level(ofMemory: undeclared) == .shareable)
        #expect(try await store.memory(id: undeclared, as: downstream) != nil)
        #expect(try await store.level(ofActivity: activity) == .sensitive)
    }

    /// 关键证据被本地检测或用户标成 L4：派生的活动与记忆跟着变成 L4，只有用户本人读得到——
    /// Amai 自己的引擎（本机与云端）也读不到。同一条证据里别的内容没有等级，不影响这个结果。
    @Test func cloudProhibitedEvidenceMakesDerivedDataOwnerOnly() async throws {
        let store = try AmaiDatabase.inMemory()
        try await store.authorizeCloudEngine("claude")
        _ = try await store.write(capture(0, text: "一行口令\n没分类的一行"))
        let secret = try #require(try await store.blockIds("o-c-0.0").first)
        let activity = try await store.addActivity(activityWrite(privacy: inherited(.personal)), links: [LinkWrite(.observation("o-c-0.0"))])
        let memory = try await store.addMemory("由它得出的记忆", links: [LinkWrite(.activity(activity))], privacy: inherited(.shareable))
        let other = try await store.addMemory("不相干的记忆", privacy: inherited(.restricted))
        for engine in [local, cloudEngine] {
            #expect(try await store.activity(id: activity, as: engine) != nil)
            #expect(try await store.memory(id: memory, as: engine) != nil)
        }

        // 本地的 L4 规则升级后重新检查，认出了这一行。
        try await store.setBlockPrivacy(ids: [secret], level: .cloudProhibited, basis: .cloudCheck(version: "rules-2"))
        #expect(try await store.level(ofActivity: activity) == .cloudProhibited)
        #expect(try await store.level(ofMemory: memory) == .cloudProhibited)
        for engine in [local, cloudEngine] {
            #expect(try await store.activity(id: activity, as: engine) == nil)
            #expect(try await store.memory(id: memory, as: engine) == nil)
            #expect(try await searchMemories(store, as: engine).map(\.id) == [other])
            // L3 只限制下游 Agent：引擎照常读得到。
            #expect(try await store.memory(id: other, as: engine)?.privacyLevel == .restricted)
        }
        #expect(try await store.memory(id: memory, as: .owner) != nil)

        // 用户判断这一行其实可以发给云端，把它调回 L1：派生数据回到模型声明的等级与其余证据。
        try await store.setBlockPrivacy(ids: [secret], level: .personal, basis: .user)
        #expect(try await store.level(ofActivity: activity) == .personal)
        #expect(try await store.level(ofMemory: memory) == .personal)
        #expect(try await store.memory(id: memory, as: cloudEngine) != nil)
    }

    /// 之后补充的关键证据同样抬高等级，并继续传到引用它的记忆。
    @Test func linksAddedLaterRaiseTheLevel() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(screen(0, "敏感的一行", .sensitive))
        let activity = try await store.addActivity(activityWrite(privacy: inherited(.shareable)))
        let memory = try await store.addMemory("引用活动的记忆", links: [LinkWrite(.activity(activity))], privacy: inherited())
        #expect(try await store.level(ofMemory: memory) == .shareable)
        try await store.addLinks(from: .activity(activity), [LinkWrite(.observation("o-c-0.0"), role: .coverage)], by: agent)
        #expect(try await store.level(ofActivity: activity) == .shareable)
        try await store.addLinks(from: .activity(activity), [LinkWrite(.observation("o-c-0.0"))], by: agent)
        #expect(try await store.level(ofActivity: activity) == .sensitive)
        #expect(try await store.level(ofMemory: memory) == .sensitive)
    }

    /// 同文去重与合并并入的证据也算数。
    @Test func mergedEvidenceRaisesTheSurvivor() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(screen(0, "敏感的一行", .sensitive))
        let link = [LinkWrite(.observation("o-c-0.0"))]
        let first = try await store.createMemory(memoryWrite("同一句话", privacy: inherited(.shareable)), by: agent)
        #expect(try await store.level(ofMemory: first.id) == .shareable)
        let again = try await store.createMemory(memoryWrite("同一句话", privacy: inherited(.shareable)), links: link, by: agent)
        #expect(again.id == first.id)
        #expect(try await store.level(ofMemory: first.id) == .sensitive)

        let kept = try await store.addMemory("保留的", privacy: inherited(.shareable))
        let other = try await store.addMemory("并进来的", links: link, privacy: inherited(.shareable))
        try await store.mergeMemories(keeping: kept, merging: [other], by: agent)
        #expect(try await store.level(ofMemory: kept) == .sensitive)
    }
}

@Suite struct PrivacyPropagationTests {
    /// 内容块的等级变化 → 引用它（或引用含有它的感知数据）的活动 → 引用活动的记忆。
    @Test func changesPropagateThroughActivitiesToMemories() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(screen(0, "会被调整的一行", .personal))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        // 活动引用的是整条感知数据，不是这个内容块。
        let activity = try await store.addActivity(activityWrite(privacy: inherited(.shareable)), links: [LinkWrite(.observation("o-c-0.0"))])
        let viaActivity = try await store.addMemory("引用活动的记忆", links: [LinkWrite(.activity(activity))], privacy: inherited())
        let viaBlock = try await store.addMemory("引用内容块的记忆", links: [LinkWrite(.block(block))], privacy: inherited())
        let unrelated = try await store.addMemory("不相干的记忆", privacy: inherited(.personal))
        func levels() async throws -> [PrivacyLevel?] {
            [try await store.level(ofActivity: activity), try await store.level(ofMemory: viaActivity), try await store.level(ofMemory: viaBlock)]
        }
        #expect(try await levels() == [.personal, .personal, .personal])

        // 这里关掉设置等级时的自动传播，单独检查传播本身。
        try await store.setBlockPrivacy(ids: [block], level: .sensitive, basis: .user, propagating: false)
        #expect(try await levels() == [.personal, .personal, .personal])
        #expect(try await store.propagatePrivacy(from: [.block(block)]) == 3)
        #expect(try await levels() == [.sensitive, .sensitive, .sensitive])
        // 再传播一次没有变化。
        #expect(try await store.propagatePrivacy(from: [.block(block)]) == 0)

        // 调低：继承的等级跟着来源走，但不低于各自声明的等级。
        try await store.setBlockPrivacy(ids: [block], level: .shareable, basis: .user, propagating: false)
        #expect(try await store.propagatePrivacy(from: [.block(block)]) == 3)
        #expect(try await levels() == [.shareable, .shareable, .shareable])

        // 来源的等级被取消：它不再参与，而不是把派生数据一路拖成未分类。
        // 活动还有自己声明的 L0，引用活动的记忆跟着活动；只有既没声明等级、唯一的证据又没了等级的那条回到未分类。
        try await store.setBlockPrivacy(ids: [block], level: nil, basis: .user, propagating: false)
        #expect(try await store.propagatePrivacy(from: [.block(block)]) == 1)
        #expect(try await levels() == [.shareable, .shareable, nil])

        // 标成 L4：一路传到记忆。
        try await store.setBlockPrivacy(ids: [block], level: .cloudProhibited, basis: .user, propagating: false)
        #expect(try await store.propagatePrivacy(from: [.block(block)]) == 3)
        #expect(try await levels() == [.cloudProhibited, .cloudProhibited, .cloudProhibited])

        #expect(try await store.level(ofMemory: unrelated) == .personal)
        #expect(try await store.propagatePrivacy(from: []) == 0)
    }

    /// 下限：来源调低之后，派生数据不会低于写入方（模型）为它声明的等级。
    @Test func declaredLevelIsALowerBound() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(screen(0, "一行", .sensitive))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        let activity = try await store.addActivity(activityWrite(privacy: inherited(.personal)), links: [LinkWrite(.block(block))])
        let memory = try await store.addMemory("记忆", links: [LinkWrite(.activity(activity))], privacy: inherited(.sensitive))
        try await store.setBlockPrivacy(ids: [block], level: .shareable, basis: .user, propagating: false)
        #expect(try await store.propagatePrivacy(from: [.block(block)]) == 1)
        #expect(try await store.level(ofActivity: activity) == .personal)
        #expect(try await store.level(ofMemory: memory) == .sensitive)
    }

    /// 用户设定的等级不被传播覆盖；规则给定的初值也不随来源变化。
    @Test func userAndRuleLevelsAreNotOverwritten() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(screen(0, "一行", .personal))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        let activity = try await store.addActivity(activityWrite(privacy: inherited()), links: [LinkWrite(.block(block))])
        let link = [LinkWrite(.activity(activity))]
        let follows = try await store.addMemory("跟着来源走的记忆", links: link, privacy: inherited())
        let userSet = try await store.addMemory("用户调过等级的记忆", links: link, privacy: inherited())
        let imported = try await store.createMemory(memoryWrite("导入的记忆", privacy: fixed(.personal)), links: link, by: .importer).id
        try await store.setMemoryPrivacy(id: userSet, level: .shareable)
        #expect(try await store.memory(id: userSet, as: .owner)?.privacyBasis == .user)
        // 调整等级不算修改内容：不触发用户修改保护。
        #expect(try await store.memory(id: userSet, as: .owner)?.isUserProtected == false)

        try await store.setBlockPrivacy(ids: [block], level: .restricted, basis: .user, propagating: false)
        #expect(try await store.propagatePrivacy(from: [.block(block)]) == 2)
        #expect(try await store.level(ofActivity: activity) == .restricted)
        #expect(try await store.level(ofMemory: follows) == .restricted)
        #expect(try await store.level(ofMemory: userSet) == .shareable)
        #expect(try await store.level(ofMemory: imported) == .personal)
        #expect(try await store.memory(id: imported, as: .owner)?.privacyBasis == .rule("test"))

        // 用户设定活动的等级：引用它的记忆随之重新计算；之后活动不再跟着来源走。
        try await store.setActivityPrivacy(id: activity.lowercased(), level: .personal)
        #expect(try await store.activity(id: activity, as: .owner)?.privacyBasis == .user)
        #expect(try await store.level(ofMemory: follows) == .personal)
        #expect(try await store.level(ofMemory: userSet) == .shareable)
        try await store.setBlockPrivacy(ids: [block], level: .sensitive, basis: .user, propagating: false)
        #expect(try await store.propagatePrivacy(from: [.block(block)]) == 0)
        #expect(try await store.recalculateInheritedPrivacy() == 0)
        #expect(try await store.level(ofActivity: activity) == .personal)
        #expect(try await store.level(ofMemory: follows) == .personal)

        await #expect(throws: StoreError.notFound(kind: "memory", id: "m-missing")) {
            try await store.setMemoryPrivacy(id: "m-missing", level: .personal)
        }
        let ghost = UUID().uuidString
        await #expect(throws: StoreError.notFound(kind: "activity", id: ghost)) {
            try await store.setActivityPrivacy(id: ghost, level: .personal)
        }
    }

    /// 应用与窗口标题的等级变化：同一上下文里的所有感知数据都受影响；只引用内容块的不受影响。
    @Test func contextChangesReachEveryObservationInThatContext() async throws {
        let store = try AmaiDatabase.inMemory()
        func titled(_ t: TimeInterval, _ text: String) -> CaptureWrite {
            capture(t, text: text, levels: [.shareable], title: "同一个窗口", appLevel: .shareable, titleLevel: .shareable)
        }
        _ = try await store.write(titled(0, "第一屏"))
        _ = try await store.write(titled(100, "第二屏"))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        let first = try await store.addActivity(activityWrite(0, privacy: inherited()), links: [LinkWrite(.observation("o-c-0.0"))])
        let second = try await store.addActivity(activityWrite(1000, privacy: inherited()), links: [LinkWrite(.observation("o-c-100.0"))])
        let viaBlock = try await store.addMemory("只引用内容块的记忆", links: [LinkWrite(.block(block))], privacy: inherited())
        #expect(try await store.level(ofActivity: first) == .shareable)

        try await store.setContextPrivacy(observationId: "o-c-0.0", field: .title, level: .sensitive, basis: .user, propagating: false)
        #expect(try await store.propagatePrivacy(from: [.observationContext(observationId: "o-c-0.0")]) == 2)
        #expect(try await store.level(ofActivity: first) == .sensitive)
        #expect(try await store.level(ofActivity: second) == .sensitive)
        #expect(try await store.level(ofMemory: viaBlock) == .shareable)

        // 整条调整：内容块与上下文字段一起变。
        try await store.setObservationPrivacy(id: "o-c-0.0", level: .restricted, basis: .user, propagating: false)
        #expect(try await store.propagatePrivacy(from: [.observation("o-c-0.0")]) == 3)
        #expect(try await store.level(ofActivity: first) == .restricted)
        #expect(try await store.level(ofActivity: second) == .restricted)
        #expect(try await store.level(ofMemory: viaBlock) == .restricted)
    }

    /// 成批改动内容块的等级之后（L4 规则升级后的重新检查、模型成批回写分类）：一次把所有继承的等级重新算一遍。
    @Test func recalculationRefreshesEveryInheritedLevel() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "甲\n乙\n丙", levels: [.shareable, .shareable, .shareable], appLevel: .shareable))
        let blocks = try await store.blockIds("o-c-0.0")
        var activities: [String] = []
        for block in blocks {
            activities.append(try await store.addActivity(activityWrite(privacy: inherited()), links: [LinkWrite(.block(block))]))
        }
        let memory = try await store.addMemory("引用第一条活动的记忆", links: [LinkWrite(.activity(activities[0]))], privacy: inherited())
        let userSet = try await store.addMemory("用户调过的记忆", links: [LinkWrite(.activity(activities[0]))], privacy: inherited())
        try await store.setMemoryPrivacy(id: userSet, level: .shareable)

        try await store.setBlockPrivacy(ids: [blocks[0], blocks[1]], level: .sensitive, basis: .auto(version: "v2"), propagating: false)
        #expect(try await store.recalculateInheritedPrivacy() == 3)
        #expect(try await store.level(ofActivity: activities[0]) == .sensitive)
        #expect(try await store.level(ofActivity: activities[1]) == .sensitive)
        #expect(try await store.level(ofActivity: activities[2]) == .shareable)
        #expect(try await store.level(ofMemory: memory) == .sensitive)
        #expect(try await store.level(ofMemory: userSet) == .shareable)
        #expect(try await store.recalculateInheritedPrivacy() == 0)
    }

    /// 等级变了，可见范围跟着变：来源被调高之后，下游 Agent 读不到由它派生的记忆；引擎只在 L4 时读不到。
    @Test func visibilityFollowsPropagation() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(screen(0, "一行", .personal))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        let activity = try await store.addActivity(activityWrite(privacy: inherited()), links: [LinkWrite(.block(block))])
        let memory = try await store.addMemory("派生的记忆 derivedtoken", links: [LinkWrite(.activity(activity))], privacy: inherited())
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .personal)
        try await store.setGrant(principal: downstream, scope: .activity, maxLevel: .personal)
        #expect(try await store.memory(id: memory, as: downstream) != nil)
        #expect(try await store.activity(id: activity, as: downstream) != nil)

        try await store.setBlockPrivacy(ids: [block], level: .sensitive, basis: .user, propagating: false)
        try await store.propagatePrivacy(from: [.block(block)])
        #expect(try await store.memory(id: memory, as: downstream) == nil)
        #expect(try await store.activity(id: activity, as: downstream) == nil)
        #expect(try await searchMemories(store, as: downstream) { $0.keywords = "derivedtoken" }.isEmpty)
        try await store.authorizeCloudEngine("claude")
        let engines = [local, cloudEngine]
        for engine in engines {
            #expect(try await store.memory(id: memory, as: engine) != nil)
        }

        // 来源调到 L3：下游 Agent 授权到最高（L2）也读不到；引擎照常读得到。
        try await store.setGrant(principal: downstream, scope: .memory("work"), maxLevel: .sensitive, sensitiveConfirmed: true)
        try await store.setBlockPrivacy(ids: [block], level: .restricted, basis: .user)
        #expect(try await store.memory(id: memory, as: downstream) == nil)
        for engine in engines {
            #expect(try await store.memory(id: memory, as: engine)?.privacyLevel == .restricted)
        }

        // 来源没有等级、派生数据也没有声明等级：未分类。引擎读得到（分类正是它的工作），下游 Agent 读不到。
        try await store.setBlockPrivacy(ids: [block], level: nil, basis: .user)
        #expect(try await store.level(ofMemory: memory) == nil)
        #expect(try await store.memory(id: memory, as: downstream) == nil)
        for engine in engines {
            #expect(try await store.memory(id: memory, as: engine) != nil)
            #expect(try await searchMemories(store, as: engine) { $0.keywords = "derivedtoken" }.count == 1)
        }

        // 来源被标成 L4：引擎也读不到，检索里也不出现。
        try await store.setBlockPrivacy(ids: [block], level: .cloudProhibited, basis: .user)
        for engine in engines {
            #expect(try await store.memory(id: memory, as: engine) == nil)
            #expect(try await store.activity(id: activity, as: engine) == nil)
            #expect(try await searchMemories(store, as: engine) { $0.keywords = "derivedtoken" }.isEmpty)
        }
        #expect(try await store.memory(id: memory, as: .owner)?.privacyLevel == .cloudProhibited)
    }
}

@Suite struct PrivacyWriteRulesTests {
    private func rejected(_ body: () async throws -> Void) async -> Bool {
        do {
            try await body()
            return false
        } catch StoreError.invalidWrite {
            return true
        } catch {
            return false
        }
    }

    /// Agent 不能直接给定等级：它只能把模型的分类作为声明的等级交上来（只升不降）。"用户设定"这个依据也只有用户本人能用。
    @Test func agentsCannotFixALevel() async throws {
        let store = try AmaiDatabase.inMemory()
        #expect(await rejected { _ = try await store.upsertActivity(activityWrite(privacy: fixed(.shareable)), by: agent) })
        #expect(await rejected { _ = try await store.createMemory(memoryWrite("x", privacy: fixed(.shareable)), by: agent) })
        let asUser = DerivedPrivacy.fixed(PrivacyVerdict(level: .shareable, basis: .user))
        #expect(await rejected { _ = try await store.createMemory(memoryWrite("x", privacy: asUser), by: .importer) })
        #expect(await rejected { _ = try await store.upsertActivity(activityWrite(privacy: asUser), by: .system("rule:idle")) })
        let fakeInherited = DerivedPrivacy.fixed(PrivacyVerdict(level: .shareable, basis: .inherited))
        #expect(await rejected { _ = try await store.createMemory(memoryWrite("x", privacy: fakeInherited), by: .importer) })
        #expect(try await store.rowCount("memory") == 0)
        #expect(try await store.rowCount("activity") == 0)

        // 用户新建时可以直接给出自己选的等级。
        let id = try await store.createMemory(memoryWrite("我自己写的", privacy: asUser), by: .user).id
        let record = try #require(try await store.memory(id: id, as: .owner))
        #expect(record.privacyLevel == .shareable)
        #expect(record.privacyBasis == .user)
    }

    /// 模型声明的等级只能是 L0–L3：L4 回答的是"能不能发给云端模型"，只来自本地检测与用户，写入方声明不了。
    @Test func cloudProhibitedCannotBeDeclaredByAWriter() async throws {
        let store = try AmaiDatabase.inMemory()
        let memory = try await store.addMemory("一条记忆", privacy: inherited(.personal))
        let activity = try await store.addActivity(activityWrite(privacy: inherited(.personal)))
        for author in [agent, .importer, .system("fallback:overview"), .user] {
            #expect(await rejected { _ = try await store.upsertActivity(activityWrite(privacy: inherited(.cloudProhibited)), by: author) })
        }
        #expect(await rejected { _ = try await store.createMemory(memoryWrite("x", privacy: inherited(.cloudProhibited)), by: agent) })
        #expect(await rejected {
            _ = try await store.upsertActivity(activityWrite(id: activity, title: "改稿", privacy: inherited(.cloudProhibited)), by: agent)
        })
        #expect(await rejected {
            try await store.updateMemory(id: memory, MemoryChange(text: "改写", floor: PrivacyFloor(level: .cloudProhibited)), by: agent)
        })
        // 规则与导入也给不出 L4；本地 L4 检测的依据可以。
        let byRule = DerivedPrivacy.fixed(PrivacyVerdict(level: .cloudProhibited, basis: .rule("migration")))
        #expect(await rejected { _ = try await store.createMemory(memoryWrite("x", privacy: byRule), by: .importer) })
        #expect(await rejected { _ = try await store.upsertActivity(activityWrite(privacy: byRule), by: .system("rule:privacy")) })
        #expect(try await store.rowCount("memory") == 1)
        #expect(try await store.rowCount("activity") == 1)
        #expect(try await store.level(ofMemory: memory) == .personal)
        #expect(try await store.memory(id: memory, as: .owner)?.text == "一条记忆")
        #expect(try await store.level(ofActivity: activity) == .personal)
        let byCheck = DerivedPrivacy.fixed(PrivacyVerdict(level: .cloudProhibited, basis: .cloudCheck(version: "rules-1")))
        let checked = try await store.addActivity(activityWrite(1000, title: "规则生成的活动", privacy: byCheck), by: .system("rule:privacy"))
        #expect(try await store.level(ofActivity: checked) == .cloudProhibited)
        // 这样得到的 L4 不会被别的规则给的初值冲掉；本地检测重新检查之后可以撤掉。
        _ = try await store.upsertActivity(
            activityWrite(1000, id: checked, title: "规则重新生成的活动", privacy: fixed(.personal)), by: .system("rule:privacy")
        )
        #expect(try await store.level(ofActivity: checked) == .cloudProhibited)
        let cleared = DerivedPrivacy.fixed(PrivacyVerdict(level: nil, basis: .cloudCheck(version: "rules-2")))
        _ = try await store.upsertActivity(
            activityWrite(1000, id: checked, title: "规则重新生成的活动", privacy: cleared), by: .system("rule:privacy")
        )
        #expect(try await store.level(ofActivity: checked) == nil)

        // L0–L3 都可以声明。
        for level in [PrivacyLevel.shareable, .personal, .sensitive, .restricted] {
            let id = try await store.addMemory("声明为 L\(level.rawValue) 的记忆", privacy: inherited(level))
            #expect(try await store.level(ofMemory: id) == level)
        }
        // 用户可以把任何一条设成 L4，也可以在新建时直接选 L4。
        try await store.setMemoryPrivacy(id: memory, level: .cloudProhibited)
        try await store.setActivityPrivacy(id: activity, level: .cloudProhibited)
        #expect(try await store.level(ofMemory: memory) == .cloudProhibited)
        #expect(try await store.level(ofActivity: activity) == .cloudProhibited)
        let own = try await store.createMemory(
            memoryWrite("我自己写的、不发给云端", privacy: .fixed(PrivacyVerdict(level: .cloudProhibited, basis: .user))), by: .user
        ).id
        #expect(try await store.memory(id: own, as: local) == nil)
        #expect(try await store.memory(id: own, as: .owner)?.privacyLevel == .cloudProhibited)
    }

    /// Agent 的改写只会让等级升高：之后的运行声明更低的等级不会把它降下来。调低只能由用户来做。
    @Test func agentRewritesNeverLowerALevel() async throws {
        let store = try AmaiDatabase.inMemory()
        let memory = try await store.addMemory("模型判为敏感的记忆", privacy: inherited(.sensitive))
        try await store.updateMemory(id: memory, MemoryChange(text: "换了个说法", floor: PrivacyFloor(level: .shareable)), by: agent)
        #expect(try await store.level(ofMemory: memory) == .sensitive)
        // 不声明等级的改写也一样。
        try await store.updateMemory(id: memory, MemoryChange(text: "又换了个说法"), by: agent)
        #expect(try await store.level(ofMemory: memory) == .sensitive)
        try await store.updateMemory(id: memory, MemoryChange(text: "第三个说法", floor: PrivacyFloor(level: .restricted)), by: agent)
        #expect(try await store.level(ofMemory: memory) == .restricted)
        // 用户可以调低，而且调低是作数的：之后的改写只要声明的等级不高于用户设的，就不会把它顶回去。
        try await store.setMemoryPrivacy(id: memory, level: .personal)
        #expect(try await store.level(ofMemory: memory) == .personal)
        try await store.updateMemory(id: memory, MemoryChange(text: "第四个说法", floor: PrivacyFloor(level: .shareable)), by: agent)
        try await store.updateMemory(id: memory, MemoryChange(text: "第五个说法", floor: PrivacyFloor(level: .personal)), by: agent)
        #expect(try await store.level(ofMemory: memory) == .personal)
        #expect(try await store.memory(id: memory, as: .owner)?.privacyBasis == .user)
        // 模型把新内容判得更高时照样抬上去——抬到它这次声明的等级，不是回到用户调低之前的 L3。
        try await store.updateMemory(id: memory, MemoryChange(text: "第六个说法", floor: PrivacyFloor(level: .sensitive)), by: agent)
        #expect(try await store.level(ofMemory: memory) == .sensitive)
        #expect(try await store.memory(id: memory, as: .owner)?.privacyBasis == .inherited)

        // 活动也一样；升高之后引用它的记忆跟着升高。
        let activity = try await store.addActivity(activityWrite(title: "初稿", status: .open, privacy: inherited(.shareable)))
        let dependent = try await store.addMemory("引用活动的记忆", links: [LinkWrite(.activity(activity))], privacy: inherited())
        #expect(try await store.level(ofMemory: dependent) == .shareable)
        _ = try await store.upsertActivity(activityWrite(id: activity, title: "模型判为敏感的改稿", privacy: inherited(.sensitive)), by: agent)
        #expect(try await store.level(ofActivity: activity) == .sensitive)
        #expect(try await store.level(ofMemory: dependent) == .sensitive)
        _ = try await store.upsertActivity(activityWrite(id: activity, title: "第三稿", privacy: inherited(.shareable)), by: agent)
        #expect(try await store.level(ofActivity: activity) == .sensitive)

        // 用户自己的修改不改变等级。
        try await store.updateMemory(id: dependent, MemoryChange(text: "用户改过的说法"), by: .user)
        #expect(try await store.level(ofMemory: dependent) == .sensitive)
        _ = try await store.upsertActivity(activityWrite(id: activity, title: "用户改的标题", privacy: inherited()), by: .user)
        #expect(try await store.level(ofActivity: activity) == .sensitive)

        // 用户把另一条活动调低：之后延续它的运行只要声明的等级不高于用户设的，就不会把它顶回调低之前的等级。
        let lowered = try await store.addActivity(activityWrite(1000, title: "模型判为敏感", status: .open, privacy: inherited(.sensitive)))
        try await store.setActivityPrivacy(id: lowered, level: .shareable)
        _ = try await store.upsertActivity(activityWrite(1000, id: lowered, title: "延续", status: .open, privacy: inherited(.shareable)), by: agent)
        #expect(try await store.level(ofActivity: lowered) == .shareable)
        _ = try await store.upsertActivity(activityWrite(1000, id: lowered, title: "再延续", privacy: inherited(.personal)), by: agent)
        #expect(try await store.level(ofActivity: lowered) == .personal)
    }

    /// 明确给定等级的行被 Agent 改写：模型给新内容声明的等级（或关键证据）更高时抬高并转为继承；不更高时保持原样。
    @Test func agentRewriteRaisesGivenLevelsButNeverLowersThem() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(screen(0, "敏感的一行", .sensitive))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        func record(_ id: String) async throws -> (PrivacyLevel?, PrivacyBasis?) {
            let record = try #require(try await store.memory(id: id, as: .owner))
            return (record.privacyLevel, record.privacyBasis)
        }

        // 导入时按规则给的 L1，Agent 改写并把新内容判为 L2：L2，转为继承。
        let imported = try await store.createMemory(memoryWrite("导入的甲", privacy: fixed(.personal)), by: .importer).id
        try await store.updateMemory(id: imported, MemoryChange(text: "改写的甲", floor: PrivacyFloor(level: .sensitive)), by: agent)
        #expect(try await record(imported) == (.sensitive, .inherited))

        // 导入时给的 L2，Agent 改写时只声明 L0：保持 L2 与原来的依据。
        let importedHigh = try await store.createMemory(memoryWrite("导入的乙", privacy: fixed(.sensitive)), by: .importer).id
        try await store.updateMemory(id: importedHigh, MemoryChange(text: "改写的乙", floor: PrivacyFloor(level: .shareable)), by: agent)
        #expect(try await record(importedHigh) == (.sensitive, .rule("test")))

        // 用户调到 L0 的记忆，被 Agent 改写并判为 L2：新内容不能沿用给旧内容定的 L0。
        let userLow = try await store.addMemory("用户调低的", privacy: inherited(.personal))
        try await store.setMemoryPrivacy(id: userLow, level: .shareable)
        try await store.updateMemory(id: userLow, MemoryChange(text: "被改写的", floor: PrivacyFloor(level: .sensitive)), by: agent)
        #expect(try await record(userLow) == (.sensitive, .inherited))

        // 用户调到 L3 的记忆：Agent 的改写不会让它降下来。
        let userHigh = try await store.addMemory("用户调高的", privacy: inherited(.personal))
        try await store.setMemoryPrivacy(id: userHigh, level: .restricted)
        try await store.updateMemory(id: userHigh, MemoryChange(text: "被改写的另一条", floor: PrivacyFloor(level: .personal)), by: agent)
        #expect(try await record(userHigh) == (.restricted, .user))

        // 只补充来源、不改内容：用户设定的等级不动。
        let userKept = try await store.addMemory("用户调低、内容没变的", privacy: inherited(.personal))
        try await store.setMemoryPrivacy(id: userKept, level: .shareable)
        try await store.addLinks(from: .memory(userKept), [LinkWrite(.block(block))], by: agent)
        #expect(try await record(userKept) == (.shareable, .user))

        // 没有声明等级，但带来了 L2 的关键证据：同样抬高。之后证据被调低，也不会低于它原来的 L1。
        let evidenced = try await store.createMemory(memoryWrite("导入的丙", privacy: fixed(.personal)), by: .importer).id
        try await store.updateMemory(id: evidenced, MemoryChange(text: "改写的丙"), links: [LinkWrite(.block(block))], by: agent)
        #expect(try await record(evidenced) == (.sensitive, .inherited))
        try await store.setBlockPrivacy(ids: [block], level: .shareable, basis: .user, propagating: false)
        try await store.propagatePrivacy(from: [.block(block)])
        #expect(try await record(evidenced) == (.personal, .inherited))
    }

    /// 规则给的初值可以被规则重新给定（例如重新导入）；用户设定的不动。
    @Test func ruleLevelsCanBeReassignedByRulesOnly() async throws {
        let store = try AmaiDatabase.inMemory()
        let legacy = WriteAuthor.system("legacy:extraction")
        let id = try await store.addActivity(activityWrite(title: "旧片段", privacy: fixed(.personal)), by: legacy)
        _ = try await store.upsertActivity(activityWrite(id: id, title: "旧片段", privacy: fixed(.sensitive)), by: legacy)
        #expect(try await store.level(ofActivity: id) == .sensitive)
        try await store.setActivityPrivacy(id: id, level: .shareable)
        _ = try await store.upsertActivity(activityWrite(id: id, title: "旧片段（重新导入）", privacy: fixed(.sensitive)), by: legacy)
        let record = try #require(try await store.activity(id: id, as: .owner))
        #expect(record.privacyLevel == .shareable)
        #expect(record.privacyBasis == .user)
        #expect(record.title == "旧片段（重新导入）")

        // 继承的行不接受规则给的等级：仍然按下限与证据计算，包括这次写入带来的新证据。
        _ = try await store.write(capture(0, text: "敏感的一行", levels: [.sensitive], appLevel: .shareable))
        let inheritedId = try await store.addActivity(activityWrite(5000, title: "Agent 写的", privacy: inherited(.personal)))
        _ = try await store.upsertActivity(
            activityWrite(5000, id: inheritedId, title: "Agent 写的", privacy: fixed(.shareable)),
            links: [LinkWrite(.observation("o-c-0.0"))], by: .system("fallback:overview")
        )
        let kept = try #require(try await store.activity(id: inheritedId, as: .owner))
        #expect(kept.privacyLevel == .sensitive)
        #expect(kept.privacyBasis == .inherited)
    }
}
