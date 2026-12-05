import AmaiCore
import Foundation
import GRDB
import Testing
@testable import AmaiStore

// 活动记录、长期记忆、笔记与来源关联的读写语义。访问控制、生命周期与隐私等级在各自的文件里。
// 公共的时间与感知数据构造（`at`、`capture`、`verdict`、`temporaryDirectory`）在 StoreTests.swift。

/// 下游 Agent（MCP 客户端等）：按范围授权，只读得到已分类、不超过上限的内容。
let downstream = AccessPrincipal.external("claude")
/// Amai 自己的引擎：本机的，与用户选定的云端模型。两者都读得到 L4 之外的全部；云端的要先有引擎授权。
let local = AccessPrincipal.onDevice("gemma")
let cloudEngine = AccessPrincipal.cloudEngine("claude")
let agent = WriteAuthor.agent(run: "run-1")

/// 规则给定的等级（导入、兜底时间线）：不随来源变化。Agent 的写入不能用它；L4 也不能这样给。
func fixed(_ level: PrivacyLevel?) -> DerivedPrivacy {
    .fixed(PrivacyVerdict(level: level, basis: .rule("test")))
}

/// 写入方（模型）声明的等级，L0–L3；不传表示没有声明。实际的等级还要与关键证据里已有的等级取高。
func inherited(_ level: PrivacyLevel? = nil) -> DerivedPrivacy {
    .inherited(floor: PrivacyFloor(level: level))
}

func activityWrite(
    _ start: TimeInterval = 0, duration: TimeInterval = 600, id: String? = nil,
    title: String = "编写存储层", summary: String = "实现 activity 与 memory 的表结构", category: String = "work",
    apps: [String] = ["com.apple.dt.Xcode"], status: ActivityStatus = .closed, privacy: DerivedPrivacy = inherited(.personal)
) -> ActivityWrite {
    ActivityWrite(
        id: id, day: "2026-10-19", start: at(start), end: at(start + duration), title: title, summary: summary,
        category: category, apps: apps, confidence: 0.8, status: status, privacy: privacy
    )
}

func memoryWrite(
    _ text: String, category: String = "work", section: String? = nil, attributes: [String: String] = [:],
    sourceDays: [String] = [], privacy: DerivedPrivacy = inherited(.personal)
) -> MemoryWrite {
    MemoryWrite(category: category, section: section, text: text, attributes: attributes, sourceDays: sourceDays, privacy: privacy)
}

extension AmaiDatabase {
    /// 新建一条活动并返回标识。
    func addActivity(
        _ write: ActivityWrite = activityWrite(), links: [LinkWrite] = [], by author: WriteAuthor = agent
    ) async throws -> String {
        let outcome = try await upsertActivity(write, links: links, by: author)
        return try #require(outcome.id)
    }

    func addMemory(
        _ text: String, category: String = "work", section: String? = nil, links: [LinkWrite] = [],
        privacy: DerivedPrivacy = inherited(.personal), by author: WriteAuthor = agent
    ) async throws -> String {
        try await createMemory(memoryWrite(text, category: category, section: section, privacy: privacy), links: links, by: author).id
    }

    func blockIds(_ observationId: String) async throws -> [Int64] {
        try #require(try await observation(id: observationId, as: .owner)).blocks.map(\.id)
    }

    func links(of source: DerivedRef) async throws -> [EvidenceLink] {
        try #require(try await evidence(of: source, as: .owner)).links
    }

    /// 直接数表里的行，用来确认失败的写入没有留下半截数据。
    func rowCount(_ table: String) async throws -> Int {
        try await writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0 }
    }
}

func searchMemories(
    _ store: AmaiDatabase, as principal: AccessPrincipal = .owner, _ configure: (inout MemoryQuery) -> Void = { _ in }
) async throws -> [MemoryRecord] {
    var query = MemoryQuery()
    configure(&query)
    return try await store.searchMemories(query, as: principal)
}

func searchActivities(
    _ store: AmaiDatabase, as principal: AccessPrincipal = .owner, _ configure: (inout ActivityQuery) -> Void = { _ in }
) async throws -> [ActivityRecord] {
    var query = ActivityQuery()
    configure(&query)
    return try await store.searchActivities(query, as: principal)
}

/// 断言一次写入因为用户修改保护被拒绝，并返回原因。
func expectProtected(_ id: String, _ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async -> String {
    do {
        try await body()
        Issue.record("expected the write to be refused", sourceLocation: sourceLocation)
        return ""
    } catch StoreError.userProtected(let protected, let reason) {
        #expect(protected == id, sourceLocation: sourceLocation)
        return reason
    } catch {
        Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
        return ""
    }
}

// MARK: - 活动记录

@Suite struct ActivityTests {
    @Test func createsReadsAndSearches() async throws {
        let store = try AmaiDatabase.inMemory()
        let first = try await store.upsertActivity(activityWrite(0), by: agent)
        guard case .created(let id) = first else {
            Issue.record("expected a new activity, got \(first)")
            return
        }
        #expect(UUID(uuidString: id) != nil)
        _ = try await store.addActivity(activityWrite(
            3600, title: "阅读 refactor plan", summary: "读了 SQLite 主存储的决策记录", category: "reading", apps: ["com.apple.Safari"]
        ))

        let record = try #require(try await store.activity(id: id, as: .owner))
        #expect(record.title == "编写存储层")
        #expect(record.day == "2026-10-19")
        #expect(record.start == at(0))
        #expect(record.end == at(600))
        #expect(record.apps == ["com.apple.dt.Xcode"])
        #expect(record.origin == "agent:run-1")
        #expect(record.status == .closed)
        #expect(record.userEditedAt == nil)
        #expect(record.privacyLevel == .personal)
        #expect(record.privacyBasis == .inherited)
        // 标识的大小写不同写法是同一条。
        #expect(try await store.activity(id: id.lowercased(), as: .owner)?.id == id)
        #expect(try await store.activity(id: "not-a-uuid", as: .owner) == nil)
        #expect(try await store.activity(id: UUID().uuidString, as: .owner) == nil)

        // 结果从新到旧。
        #expect(try await searchActivities(store).map(\.title) == ["阅读 refactor plan", "编写存储层"])
        // 时间范围按重叠计算。
        #expect(try await searchActivities(store) { $0.from = at(300); $0.to = at(900) }.map(\.id) == [id])
        #expect(try await searchActivities(store) { $0.from = at(601); $0.to = at(3599) }.isEmpty)
        #expect(try await searchActivities(store) { $0.day = "2026-10-19" }.count == 2)
        #expect(try await searchActivities(store) { $0.day = "2026-10-20" }.isEmpty)
        #expect(try await searchActivities(store) { $0.categories = ["reading"] }.map(\.title) == ["阅读 refactor plan"])
        // 关键词命中标题或摘要；中英文同一套分词。
        #expect(try await searchActivities(store) { $0.keywords = "存储层" }.map(\.id) == [id])
        #expect(try await searchActivities(store) { $0.keywords = "sqlite" }.map(\.title) == ["阅读 refactor plan"])
        #expect(try await searchActivities(store) { $0.keywords = "表结构" }.map(\.id) == [id])
        #expect(try await searchActivities(store) { $0.keywords = "存储层 sqlite" }.isEmpty)
        #expect(try await searchActivities(store) { $0.keywords = "存储层 sqlite"; $0.match = .any }.count == 2)
        #expect(try await searchActivities(store) { $0.keywords = "存储层"; $0.categories = ["reading"] }.isEmpty)
        #expect(try await searchActivities(store) { $0.limit = 1 }.count == 1)
        #expect(try await searchActivities(store) { $0.limit = 1; $0.offset = 1 }.map(\.id) == [id])
    }

    /// 标题与摘要分别分词：一段连续的汉字不会跨过两者的边界命中。
    @Test func phrasesDoNotSpanTitleAndSummary() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.addActivity(activityWrite(title: "整理报销", summary: "单据已经提交"))
        #expect(try await searchActivities(store) { $0.keywords = "报销" }.count == 1)
        #expect(try await searchActivities(store) { $0.keywords = "报销 单据" }.count == 1)
        #expect(try await searchActivities(store) { $0.keywords = "报销单据" }.isEmpty)
    }

    @Test func keywordsWithNothingSearchableReturnNothing() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.addActivity()
        #expect(try await searchActivities(store) { $0.keywords = "the of ?!" }.isEmpty)
        #expect(try await searchActivities(store) { $0.keywords = "\" OR NEAR( *" }.isEmpty)
        #expect(try await searchActivities(store) { $0.limit = 0 }.isEmpty)
    }

    /// 重复写入同样的内容不产生新行，也不改动任何东西；open 的记录由后续运行延续，标识不变。
    @Test func upsertIsIdempotentAndContinuesOpenActivities() async throws {
        let store = try AmaiDatabase.inMemory()
        let write = activityWrite(0, status: .open)
        let id = try await store.addActivity(write)
        var same = write
        same.id = id
        #expect(try await store.upsertActivity(same, by: agent, now: at(5000)) == .unchanged(id: id))
        let untouched = try #require(try await store.activity(id: id, as: .owner))
        #expect(untouched.updatedAt != at(5000))

        var continued = activityWrite(0, duration: 1800, id: id.lowercased(), title: "编写存储层与测试", status: .closed)
        continued.summary = "补上了生命周期的测试"
        #expect(try await store.upsertActivity(continued, by: .agent(run: "run-2"), now: at(6000)) == .updated(id: id))
        let record = try #require(try await store.activity(id: id, as: .owner))
        #expect(record.title == "编写存储层与测试")
        #expect(record.end == at(1800))
        #expect(record.status == .closed)
        #expect(record.updatedAt == at(6000))
        // 来源记的是创建它的那次运行。
        #expect(record.origin == "agent:run-1")
        #expect(try await store.rowCount("activity") == 1)
        // 全文索引跟着更新：旧标题里没有的词能搜到，被改掉的摘要搜不到。
        #expect(try await searchActivities(store) { $0.keywords = "生命周期" }.count == 1)
        #expect(try await searchActivities(store) { $0.keywords = "表结构" }.isEmpty)
    }

    /// 导入旧片段时沿用原来的 UUID。
    @Test func importedSegmentsKeepTheirUUID() async throws {
        let store = try AmaiDatabase.inMemory()
        let legacy = "3F2504E0-4F89-41D3-9A0C-0305E82C3301"
        let outcome = try await store.upsertActivity(activityWrite(id: legacy), by: .system("legacy:extraction"))
        #expect(outcome == .created(id: legacy))
        #expect(try await store.activity(id: legacy, as: .owner)?.origin == "legacy:extraction")
        // 再导入一次是同一条。
        #expect(try await store.upsertActivity(activityWrite(id: legacy), by: .system("legacy:extraction")) == .unchanged(id: legacy))
    }

    /// 用户改过的活动：Agent 只能延长时间范围、补充来源，标题与摘要保持用户的版本。
    @Test func userEditedActivityCanOnlyBeExtendedByAnAgent() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let id = try await store.addActivity(activityWrite(100, duration: 500))
        var edit = activityWrite(100, duration: 500, id: id, title: "我改过的标题")
        edit.summary = "我写的摘要"
        #expect(try await store.upsertActivity(edit, by: .user, now: at(1000)) == .updated(id: id))
        #expect(try await store.activity(id: id, as: .owner)?.userEditedAt == at(1000))

        // 标题不同、时间更长、带一条新的来源。
        let attempt = activityWrite(50, duration: 900, id: id, title: "Agent 想改的标题")
        let outcome = try await store.upsertActivity(attempt, links: [LinkWrite(.observation("o-c-0.0"))], by: agent)
        guard case .userEditKept(let kept, let reason) = outcome else {
            Issue.record("expected the user's version to be kept, got \(outcome)")
            return
        }
        #expect(kept == id)
        #expect(reason.contains("edited by the user"))
        var record = try #require(try await store.activity(id: id, as: .owner))
        #expect(record.title == "我改过的标题")
        #expect(record.summary == "我写的摘要")
        #expect(record.start == at(50))
        #expect(record.end == at(950))
        #expect(try await store.links(of: .activity(id)).map(\.target) == [.observation("o-c-0.0")])

        // 更短的范围不会让它缩短。
        _ = try await store.upsertActivity(activityWrite(200, duration: 100, id: id, title: "又一个标题"), by: agent)
        record = try #require(try await store.activity(id: id, as: .owner))
        #expect(record.start == at(50))
        #expect(record.end == at(950))
        #expect(record.title == "我改过的标题")

        // 内容与用户的版本相同、只是延长：不算被拒绝。
        var extend = edit
        extend.end = at(2000)
        #expect(try await store.upsertActivity(extend, by: agent) == .updated(id: id))
        #expect(try await store.upsertActivity(extend, by: agent) == .unchanged(id: id))

        // 也不能由 Agent 或导入删除。
        let refusal = await expectProtected(id) { _ = try await store.deleteActivity(id: id, by: agent) }
        #expect(refusal.contains("edited by the user"))
        _ = await expectProtected(id) { _ = try await store.deleteActivity(id: id, by: .importer) }
        #expect(try await store.deleteActivity(id: id, by: .user))
        #expect(try await store.activity(id: id, as: .owner) == nil)
    }

    /// 用户自己创建的活动同样受保护。
    @Test func userCreatedActivityIsProtected() async throws {
        let store = try AmaiDatabase.inMemory()
        let id = try await store.addActivity(activityWrite(title: "我手动记的一段"), by: .user)
        let outcome = try await store.upsertActivity(activityWrite(id: id, title: "改写"), by: agent)
        guard case .userEditKept = outcome else {
            Issue.record("expected the user's version to be kept, got \(outcome)")
            return
        }
        #expect(try await store.activity(id: id, as: .owner)?.title == "我手动记的一段")
        let refusal = await expectProtected(id) { _ = try await store.deleteActivity(id: id, by: agent) }
        #expect(refusal.contains("created by the user"))
    }

    @Test func invalidActivitiesAreRejected() async throws {
        let store = try AmaiDatabase.inMemory()
        func rejected(_ write: ActivityWrite, by author: WriteAuthor = agent) async -> Bool {
            do {
                _ = try await store.upsertActivity(write, by: author)
                return false
            } catch StoreError.invalidWrite {
                return true
            } catch {
                return false
            }
        }
        #expect(await rejected(activityWrite(id: "seg-1")))
        var badDay = activityWrite()
        badDay.day = "2026/10/19"
        #expect(await rejected(badDay))
        var backwards = activityWrite()
        backwards.end = at(-1)
        #expect(await rejected(backwards))
        // SQLite 的文本在 NUL 处截断：不接受会被悄悄截短的文字。
        #expect(await rejected(activityWrite(title: "前半\0后半")))
        #expect(await rejected(activityWrite(category: "")))
        #expect(await rejected(activityWrite(), by: .agent(run: "")))
        #expect(await rejected(activityWrite(), by: .system("agent:fake")))
        #expect(try await store.rowCount("activity") == 0)
    }

    /// 删除活动：它发出的关联一并删除；引用它的记忆保留，那条关联标为来源已删除。
    @Test func deletingAnActivityMarksLinksThatPointAtIt() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let activity = try await store.addActivity(links: [LinkWrite(.observation("o-c-0.0"))])
        let memory = try await store.addMemory("这周在做存储层", links: [LinkWrite(.activity(activity))])
        #expect(try await store.deleteActivity(id: activity, by: agent))
        #expect(try await store.deleteActivity(id: activity, by: agent) == false)
        #expect(try await store.activity(id: activity, as: .owner) == nil)
        #expect(try await searchActivities(store) { $0.keywords = "存储层" }.isEmpty)
        #expect(try await store.references(to: .observation("o-c-0.0"), as: .owner).isEmpty)
        let remaining = try await store.links(of: .memory(memory))
        #expect(remaining.map(\.state) == [.sourceDeleted])
        #expect(try await store.memory(id: memory, as: .owner) != nil)
    }
}

// MARK: - 长期记忆

@Suite struct MemoryTests {
    @Test func createsWithAStableIdAndKeepsEveryField() async throws {
        let store = try AmaiDatabase.inMemory()
        let created = try await store.createMemory(
            MemoryWrite(
                category: "finance", section: "固定支出", text: "11 月房租 85000 日元",
                attributes: ["amount": "85000", "cur": "JPY", "txn": "2026-10-20"], sourceDays: ["2026-10-20"],
                privacy: fixed(.sensitive)
            ),
            by: .importer, now: at(10)
        )
        #expect(created.alreadyExisted == false)
        #expect(created.id.hasPrefix("m-"))
        #expect(created.id.count == 10)
        let record = try #require(try await store.memory(id: created.id, as: .owner))
        #expect(record.category == "finance")
        #expect(record.section == "固定支出")
        #expect(record.text == "11 月房租 85000 日元")
        #expect(record.attributes == ["amount": "85000", "cur": "JPY", "txn": "2026-10-20"])
        #expect(record.sourceDays == ["2026-10-20"])
        #expect(record.status == .active)
        #expect(record.origin == "import")
        #expect(record.privacyLevel == .sensitive)
        #expect(record.createdAt == at(10))
        #expect(record.isUserProtected == false)
        #expect(try await store.memory(id: "m-00000000", as: .owner) == nil)
    }

    /// 新的条目排在所在小节的末尾；可以调整顺序。
    @Test func positionsFollowCreationOrderAndCanBeRearranged() async throws {
        let store = try AmaiDatabase.inMemory()
        let a = try await store.addMemory("甲", section: "Amai")
        let b = try await store.addMemory("乙", section: "Amai")
        let c = try await store.addMemory("丙", section: "Amai")
        let other = try await store.addMemory("别的项目", section: "MAWS-Eval")
        #expect(try await searchMemories(store) { $0.section = "Amai" }.map(\.id) == [a, b, c])
        #expect(try await store.memory(id: other, as: .owner)?.position == 0)

        try await store.reorderMemories(category: "work", section: "Amai", orderedIds: [c, a], by: .user)
        #expect(try await searchMemories(store) { $0.section = "Amai" }.map(\.id) == [c, a, b])
        await #expect(throws: StoreError.self) {
            try await store.reorderMemories(category: "work", section: "Amai", orderedIds: [other], by: .user)
        }
        await #expect(throws: StoreError.self) {
            try await store.reorderMemories(category: "work", section: "Amai", orderedIds: [a, a], by: .user)
        }
        // 移到另一个小节：排在那里的末尾。
        try await store.updateMemory(id: a, MemoryChange(section: .moved(to: "MAWS-Eval")), by: .user)
        #expect(try await searchMemories(store) { $0.section = "MAWS-Eval" }.map(\.id) == [other, a])
    }

    /// 同一分区里文字完全相同的有效记忆不重复创建：返回已有的，并把新的来源并入。
    @Test func identicalTextInTheSameCategoryIsNotDuplicated() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        _ = try await store.write(capture(100, text: "另一个画面"))
        let first = try await store.createMemory(
            memoryWrite("主存储选用 SQLite", sourceDays: ["2026-10-19"]), links: [LinkWrite(.observation("o-c-0.0"))], by: agent
        )
        let second = try await store.createMemory(
            memoryWrite("主存储选用 SQLite", section: "别的小节", sourceDays: ["2026-10-20", "2026-10-19"]),
            links: [LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-c-100.0"), role: .coverage)],
            by: .agent(run: "run-2")
        )
        #expect(second == MemoryCreation(id: first.id, alreadyExisted: true))
        #expect(try await store.rowCount("memory") == 1)
        let record = try #require(try await store.memory(id: first.id, as: .owner))
        #expect(record.sourceDays == ["2026-10-19", "2026-10-20"])
        #expect(record.section == nil)
        #expect(try await store.links(of: .memory(first.id)).map(\.target) == [.observation("o-c-0.0"), .observation("o-c-100.0")])

        // 另一个分区、差一个字、已经撤下的：都是新的一条。
        #expect(try await store.createMemory(memoryWrite("主存储选用 SQLite", category: "goals"), by: agent).alreadyExisted == false)
        #expect(try await store.createMemory(memoryWrite("主存储选用 SQLite。"), by: agent).alreadyExisted == false)
        try await store.retireMemory(id: first.id, by: agent)
        let again = try await store.createMemory(memoryWrite("主存储选用 SQLite"), by: agent)
        #expect(again.alreadyExisted == false)
        #expect(again.id != first.id)
    }

    /// "完全相同"是逐字节的：只差 Unicode 规范化形式的两段文字是两条。
    @Test func deduplicationComparesBytes() async throws {
        let store = try AmaiDatabase.inMemory()
        let composed = "caf\u{00E9} 的地址"
        let decomposed = "cafe\u{0301} 的地址"
        #expect(composed == decomposed)
        let a = try await store.createMemory(memoryWrite(composed), by: agent)
        let b = try await store.createMemory(memoryWrite(decomposed), by: agent)
        #expect(a.id != b.id)
        // 修改也按字节判断有没有变化。
        #expect(try await store.updateMemory(id: a.id, MemoryChange(text: composed), by: agent) == false)
    }

    @Test func everyChangeKeepsThePreviousVersion() async throws {
        let store = try AmaiDatabase.inMemory()
        let id = try await store.createMemory(
            memoryWrite("计划十一月完成 P4", section: "计划", attributes: ["due": "2026-11-30"]), by: agent, now: at(0)
        ).id
        #expect(try await store.updateMemory(id: id, MemoryChange(text: "计划十二月完成 P4"), by: .agent(run: "run-2"), now: at(10)))
        #expect(try await store.updateMemory(
            id: id, MemoryChange(section: .moved(to: nil), attributes: ["due": "2026-12-31"]), by: .user, now: at(20)
        ))
        // 没有变化的修改不留版本。
        #expect(try await store.updateMemory(id: id, MemoryChange(text: "计划十二月完成 P4"), by: .user, now: at(30)) == false)
        #expect(try await store.retireMemory(id: id, by: .user, now: at(40)))
        #expect(try await store.retireMemory(id: id, by: .user, now: at(50)) == false)

        let record = try #require(try await store.memory(id: id, as: .owner))
        #expect(record.text == "计划十二月完成 P4")
        #expect(record.section == nil)
        #expect(record.attributes == ["due": "2026-12-31"])
        #expect(record.status == .retired)
        #expect(record.userEditedAt == at(40))
        #expect(record.updatedAt == at(40))

        let revisions = try await store.memoryRevisions(id: id, as: .owner)
        #expect(revisions.map(\.text) == ["计划十一月完成 P4", "计划十二月完成 P4", "计划十二月完成 P4"])
        #expect(revisions.map(\.section) == ["计划", "计划", nil])
        #expect(revisions.map(\.attributes) == [["due": "2026-11-30"], ["due": "2026-11-30"], ["due": "2026-12-31"]])
        #expect(revisions.map(\.status) == [.active, .active, .active])
        #expect(revisions.map(\.changedBy) == ["agent:run-2", "user", "user"])
        #expect(revisions.map(\.changedAt) == [at(10), at(20), at(40)])

        // 全文索引跟着文字走。
        #expect(try await searchMemories(store) { $0.keywords = "十二月"; $0.statuses = [.retired] }.count == 1)
        #expect(try await searchMemories(store) { $0.keywords = "十一月"; $0.statuses = [.retired] }.isEmpty)
    }

    /// 撤下的记忆保留行，默认的检索不返回它。
    @Test func retiredMemoriesAreKeptButNotReturnedByDefault() async throws {
        let store = try AmaiDatabase.inMemory()
        let kept = try await store.addMemory("仍然有效的一条")
        let retired = try await store.addMemory("已经过时的一条")
        try await store.retireMemory(id: retired, by: agent)
        #expect(try await searchMemories(store).map(\.id) == [kept])
        #expect(try await searchMemories(store) { $0.statuses = [.retired] }.map(\.id) == [retired])
        #expect(try await searchMemories(store) { $0.statuses = [.active, .retired] }.count == 2)
        #expect(try await searchMemories(store) { $0.statuses = [] }.isEmpty)
        #expect(try await store.memory(id: retired, as: .owner)?.status == .retired)
    }

    @Test func searchesByKeywordCategorySectionAndStatus() async throws {
        let store = try AmaiDatabase.inMemory()
        let plan = try await store.addMemory("重构计划分六个阶段，P4 做记忆入库", section: "Amai")
        let eval = try await store.addMemory("The benchmark reports recall and precision", section: "MAWS-Eval")
        let dentist = try await store.addMemory("来週は歯医者に行く", category: "health")
        let goal = try await store.addMemory("年内发布 Amai 的第一个公开版本", category: "goals")

        #expect(try await searchMemories(store) { $0.keywords = "记忆入库" }.map(\.id) == [plan])
        #expect(try await searchMemories(store) { $0.keywords = "benchmark" }.map(\.id) == [eval])
        #expect(try await searchMemories(store) { $0.keywords = "歯医者" }.map(\.id) == [dentist])
        // 汉字按相邻两字索引：查询是连续的一段时要求原文里连续出现。
        #expect(try await searchMemories(store) { $0.keywords = "重构阶段" }.isEmpty)
        #expect(try await searchMemories(store) { $0.keywords = "重构 阶段" }.map(\.id) == [plan])
        // 小节名也能搜到它下面的条目。
        #expect(Set(try await searchMemories(store) { $0.keywords = "amai" }.map(\.id)) == [plan, goal])
        #expect(try await searchMemories(store) { $0.keywords = "amai"; $0.categories = ["work"] }.map(\.id) == [plan])
        #expect(try await searchMemories(store) { $0.keywords = "recall 记忆入库"; $0.match = .any }.count == 2)
        #expect(try await searchMemories(store) { $0.keywords = "recall 记忆入库" }.isEmpty)
        #expect(try await searchMemories(store) { $0.keywords = "the of ?!" }.isEmpty)

        #expect(try await searchMemories(store) { $0.categories = ["health", "goals"] }.map(\.id) == [goal, dentist])
        #expect(try await searchMemories(store) { $0.section = "MAWS-Eval" }.map(\.id) == [eval])
        #expect(try await searchMemories(store).count == 4)
        #expect(try await searchMemories(store) { $0.limit = 2; $0.offset = 3 }.count == 1)
    }

    /// 界面上"最近的变化"：按最近一次内容变化的时间，新的在前；带关键词时仍按相关度。
    @Test func canBeOrderedByMostRecentChange() async throws {
        let store = try AmaiDatabase.inMemory()
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        func add(_ text: String, category: String, at offset: TimeInterval) async throws -> String {
            try await store.createMemory(
                MemoryWrite(category: category, section: "s", text: text, privacy: .inherited(floor: PrivacyFloor(level: .personal))),
                by: agent, now: base.addingTimeInterval(offset)
            ).id
        }
        let first = try await add("最早写下的一条", category: "work", at: 0)
        let second = try await add("第二条", category: "general", at: 10)
        let third = try await add("第三条", category: "work", at: 20)
        // 默认仍是分区、小节与小节内的顺序。
        #expect(try await searchMemories(store).map(\.id) == [second, first, third])
        #expect(try await searchMemories(store) { $0.order = .recentlyUpdated }.map(\.id) == [third, second, first])

        // 改写与撤下都算变化；确认不算。
        try await store.updateMemory(id: first, MemoryChange(text: "最早写下的一条，后来改过"), by: agent, now: base.addingTimeInterval(30))
        try await store.confirmMemory(id: second, now: base.addingTimeInterval(40))
        try await store.retireMemory(id: second, by: .user, now: base.addingTimeInterval(50))
        #expect(try await searchMemories(store) { $0.order = .recentlyUpdated }.map(\.id) == [first, third])
        #expect(try await searchMemories(store) { $0.order = .recentlyUpdated; $0.statuses = [.active, .retired] }.map(\.id)
            == [second, first, third])
        #expect(try await searchMemories(store) { $0.order = .recentlyUpdated; $0.limit = 1; $0.offset = 1 }.map(\.id) == [third])
        #expect(try await searchMemories(store) { $0.order = .recentlyUpdated; $0.keywords = "第三条" }.map(\.id) == [third])
    }

    @Test func invalidMemoriesAreRejected() async throws {
        let store = try AmaiDatabase.inMemory()
        func rejected(_ write: MemoryWrite, by author: WriteAuthor = agent) async -> Bool {
            do {
                _ = try await store.createMemory(write, by: author)
                return false
            } catch StoreError.invalidWrite {
                return true
            } catch {
                return false
            }
        }
        #expect(await rejected(memoryWrite("内容", category: "daily")))
        #expect(await rejected(memoryWrite("   \n")))
        #expect(await rejected(memoryWrite("前半\0后半")))
        #expect(await rejected(memoryWrite("内容", section: "")))
        // 长期记忆的来源只有用户、Agent 与导入。
        #expect(await rejected(memoryWrite("内容"), by: .system("rule:idle")))
        #expect(try await store.rowCount("memory") == 0)

        let a = try await store.addMemory("第一条")
        let b = try await store.addMemory("第二条")
        // 把文字改成与另一条有效记忆完全相同：应当合并，不允许出现两条同文。
        await #expect(throws: StoreError.invalidWrite("memory \(a) in the same category already has exactly this text; merge the two instead")) {
            try await store.updateMemory(id: b, MemoryChange(text: "第一条"), by: agent)
        }
        await #expect(throws: StoreError.notFound(kind: "memory", id: "m-missing")) {
            try await store.updateMemory(id: "m-missing", MemoryChange(text: "x"), by: agent)
        }
        #expect(try await store.rowCount("memory_revision") == 0)
    }

    /// 删除记忆：历史版本与它发出的关联一起删除。
    @Test func deletingAMemoryRemovesItsHistoryAndLinks() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let id = try await store.addMemory("要删除的一条", links: [LinkWrite(.observation("o-c-0.0"))])
        try await store.updateMemory(id: id, MemoryChange(text: "改过一次"), by: agent)
        let other = try await store.addMemory("留下的一条", links: [LinkWrite(.observation("o-c-0.0"))])
        #expect(try await store.deleteMemory(id: id, by: agent))
        #expect(try await store.deleteMemory(id: id, by: agent) == false)
        #expect(try await store.memory(id: id, as: .owner) == nil)
        #expect(try await store.memoryRevisions(id: id, as: .owner).isEmpty)
        #expect(try await store.rowCount("memory_revision") == 0)
        #expect(try await searchMemories(store) { $0.keywords = "改过" }.isEmpty)
        #expect(try await store.references(to: .observation("o-c-0.0"), as: .owner).map(\.source) == [.memory(other)])
    }
}

// MARK: - 用户修改保护

@Suite struct UserProtectionTests {
    enum Condition: String, CaseIterable {
        case createdByUser, editedByUser, confirmedByUser

        var reason: String {
            switch self {
            case .createdByUser: "created by the user"
            case .editedByUser: "edited by the user"
            case .confirmedByUser: "confirmed by the user"
            }
        }
    }

    /// 造一条满足某个保护条件的记忆。
    static func protected(_ condition: Condition, text: String, in store: AmaiDatabase) async throws -> String {
        switch condition {
        case .createdByUser:
            return try await store.addMemory(text, by: .user)
        case .editedByUser:
            let id = try await store.addMemory("\(text)（Agent 写的初稿）")
            try await store.updateMemory(id: id, MemoryChange(text: text), by: .user)
            return id
        case .confirmedByUser:
            let id = try await store.addMemory(text)
            try await store.confirmMemory(id: id, now: at(5))
            return id
        }
    }

    /// 每一种保护条件 × 每一种入口（改写、撤下、删除、作为被合并的一方、作为保留的一方）。
    @Test(arguments: Condition.allCases)
    func agentCannotChangeAProtectedMemory(_ condition: Condition) async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let id = try await Self.protected(condition, text: "用户认可的说法", in: store)
        let plain = try await store.addMemory("Agent 自己写的一条")
        let before = try #require(try await store.memory(id: id, as: .owner))
        #expect(before.isUserProtected)
        let revisions = try await store.rowCount("memory_revision")

        var reasons: [String] = []
        reasons.append(await expectProtected(id) { try await store.updateMemory(id: id, MemoryChange(text: "Agent 的改写"), by: agent) })
        reasons.append(await expectProtected(id) { try await store.updateMemory(id: id, MemoryChange(section: .moved(to: "别处")), by: agent) })
        reasons.append(await expectProtected(id) { try await store.updateMemory(id: id, MemoryChange(attributes: ["k": "v"]), by: agent) })
        reasons.append(await expectProtected(id) { try await store.retireMemory(id: id, by: agent) })
        reasons.append(await expectProtected(id) { try await store.deleteMemory(id: id, by: agent) })
        reasons.append(await expectProtected(id) { try await store.mergeMemories(keeping: plain, merging: [id], by: agent) })
        reasons.append(await expectProtected(id) { try await store.mergeMemories(keeping: id, merging: [plain], by: agent) })
        // 导入同样不是用户本人。
        reasons.append(await expectProtected(id) { try await store.updateMemory(id: id, MemoryChange(text: "导入的版本"), by: .importer) })
        for reason in reasons {
            #expect(reason.contains(id))
            #expect(reason.contains(condition.reason), "\(reason)")
        }
        #expect(reasons[0].hasSuffix("cannot be rewritten"))
        #expect(reasons[3].hasSuffix("cannot be retired"))
        #expect(reasons[4].hasSuffix("cannot be deleted"))
        #expect(reasons[5].hasSuffix("cannot be merged"))

        // 什么都没有变：文字、状态、历史版本，另一条也没有被合并掉。
        #expect(try await store.memory(id: id, as: .owner) == before)
        #expect(try await store.memory(id: plain, as: .owner)?.status == .active)
        #expect(try await store.rowCount("memory_revision") == revisions)

        // Agent 可以给它补充来源关联——单独补，或在不带任何内容修改的更新里补。
        #expect(try await store.addLinks(from: .memory(id), [LinkWrite(.observation("o-c-0.0"))], by: agent) == 1)
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        #expect(try await store.updateMemory(id: id, MemoryChange(), links: [LinkWrite(.block(block))], by: agent) == false)
        #expect(try await store.links(of: .memory(id)).count == 2)
        #expect(try await store.memory(id: id, as: .owner)?.text == "用户认可的说法")
    }

    /// 用户本人不受限。
    @Test(arguments: Condition.allCases)
    func userCanStillChangeAProtectedMemory(_ condition: Condition) async throws {
        let store = try AmaiDatabase.inMemory()
        let id = try await Self.protected(condition, text: "用户认可的说法", in: store)
        let other = try await Self.protected(condition, text: "另一条受保护的", in: store)
        #expect(try await store.updateMemory(id: id, MemoryChange(text: "用户自己又改了"), by: .user))
        try await store.mergeMemories(keeping: id, merging: [other], by: .user)
        #expect(try await store.memory(id: other, as: .owner)?.id == id)
        #expect(try await store.retireMemory(id: id, by: .user))
        #expect(try await store.deleteMemory(id: id, by: .user))
        #expect(try await store.rowCount("memory") == 0)
    }

    /// 没有被用户碰过的记忆，Agent 可以自由处理。
    @Test func unprotectedMemoriesAreOpenToAgents() async throws {
        let store = try AmaiDatabase.inMemory()
        let a = try await store.addMemory("甲")
        let b = try await store.addMemory("乙")
        #expect(try await store.updateMemory(id: a, MemoryChange(text: "甲（改）"), by: .agent(run: "run-2")))
        try await store.mergeMemories(keeping: a, merging: [b], by: .agent(run: "run-2"))
        #expect(try await store.retireMemory(id: a, by: .agent(run: "run-2")))
        #expect(try await store.deleteMemory(id: a, by: .agent(run: "run-2")))
    }
}

// MARK: - 合并

@Suite struct MemoryMergeTests {
    @Test func mergeMovesLinksWithoutDuplicatesAndRedirectsOldIds() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "第一屏"))
        _ = try await store.write(capture(100, text: "第二屏"))
        _ = try await store.write(capture(200, text: "第三屏"))
        let activity = try await store.addActivity()
        let kept = try await store.createMemory(
            memoryWrite("主存储是 SQLite", sourceDays: ["2026-10-19"]),
            links: [LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-c-100.0"), role: .coverage)], by: agent
        ).id
        let duplicate = try await store.createMemory(
            memoryWrite("三层数据都存进 SQLite", sourceDays: ["2026-10-20", "2026-10-19"]),
            links: [
                LinkWrite(.observation("o-c-0.0"), role: .coverage),   // 保留的那条已有，且是关键证据：不变
                LinkWrite(.observation("o-c-100.0")),                   // 保留的那条只有覆盖：升为关键证据
                LinkWrite(.observation("o-c-200.0")),                   // 新的
                LinkWrite(.activity(activity)),                         // 新的
            ],
            by: agent
        ).id

        try await store.mergeMemories(keeping: kept, merging: [duplicate], by: .agent(run: "run-2"), now: at(900))

        let links = try await store.links(of: .memory(kept))
        #expect(Set(links.map(\.target)) == [.observation("o-c-0.0"), .observation("o-c-100.0"), .observation("o-c-200.0"), .activity(activity)])
        #expect(links.count == 4)
        #expect(links.allSatisfy { $0.role == .key })
        #expect(try await store.rowCount("link") == 4)
        #expect(try await store.references(to: .activity(activity), as: .owner).map(\.source) == [.memory(kept)])

        // 按旧标识读取：得到保留的那条。
        let survivor = try #require(try await store.memory(id: duplicate, as: .owner))
        #expect(survivor.id == kept)
        #expect(survivor.text == "主存储是 SQLite")
        #expect(survivor.sourceDays == ["2026-10-19", "2026-10-20"])
        #expect(survivor.updatedAt == at(900))
        // 旧标识的证据查询也落到保留的那条上。
        #expect(try await store.evidence(of: .memory(duplicate), as: .owner)?.links.count == 4)

        // 被合并的行还在，标着去向；默认的检索不返回它。
        #expect(try await searchMemories(store).map(\.id) == [kept])
        let merged = try #require(try await searchMemories(store) { $0.statuses = [.merged] }.first)
        #expect(merged.id == duplicate)
        #expect(merged.mergedInto == kept)
        #expect(merged.text == "三层数据都存进 SQLite")
        let revisions = try await store.memoryRevisions(id: duplicate, as: .owner)
        #expect(revisions.map(\.status) == [.active])
        #expect(revisions.map(\.changedBy) == ["agent:run-2"])

        // 对旧标识的写入被拒绝，并说明去向。
        await #expect(throws: StoreError.invalidWrite("memory \(duplicate) was merged into \(kept)")) {
            try await store.updateMemory(id: duplicate, MemoryChange(text: "改写"), by: agent)
        }
        await #expect(throws: StoreError.invalidWrite("memory \(duplicate) was merged into \(kept)")) {
            try await store.addLinks(from: .memory(duplicate), [LinkWrite(.observation("o-c-0.0"))], by: agent)
        }
        await #expect(throws: StoreError.self) { try await store.retireMemory(id: duplicate, by: agent) }
        await #expect(throws: StoreError.self) { try await store.confirmMemory(id: duplicate) }
    }

    /// 连续合并：最早被合并的也直接指向最后保留的那条。
    @Test func mergeChainsAreFlattened() async throws {
        let store = try AmaiDatabase.inMemory()
        let a = try await store.addMemory("甲")
        let b = try await store.addMemory("乙")
        let c = try await store.addMemory("丙")
        try await store.mergeMemories(keeping: b, merging: [a], by: agent)
        try await store.mergeMemories(keeping: c, merging: [b], by: agent)
        #expect(try await store.memory(id: a, as: .owner)?.id == c)
        let merged = try await searchMemories(store) { $0.statuses = [.merged] }
        #expect(merged.count == 2)
        #expect(merged.allSatisfy { $0.mergedInto == c })
        // 删除保留的那条：并进它的旧版本一起删除。
        #expect(try await store.deleteMemory(id: c, by: agent))
        #expect(try await store.rowCount("memory") == 0)
        #expect(try await store.rowCount("memory_revision") == 0)
    }

    /// 合并要么全部完成，要么什么都不变。
    @Test func failedMergeChangesNothing() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let kept = try await store.addMemory("保留的")
        let first = try await store.addMemory("第一条", links: [LinkWrite(.observation("o-c-0.0"))])
        await #expect(throws: StoreError.notFound(kind: "memory", id: "m-missing")) {
            try await store.mergeMemories(keeping: kept, merging: [first, "m-missing"], by: agent)
        }
        #expect(try await store.memory(id: first, as: .owner)?.status == .active)
        #expect(try await store.links(of: .memory(first)).count == 1)
        #expect(try await store.links(of: .memory(kept)).isEmpty)
        #expect(try await store.rowCount("memory_revision") == 0)

        // 不合法的参数。
        await #expect(throws: StoreError.self) { try await store.mergeMemories(keeping: kept, merging: [], by: agent) }
        await #expect(throws: StoreError.self) { try await store.mergeMemories(keeping: kept, merging: [kept], by: agent) }
        await #expect(throws: StoreError.self) { try await store.mergeMemories(keeping: kept, merging: [first, first], by: agent) }
        // 撤下的记忆不能作为保留的一方。
        try await store.retireMemory(id: kept, by: agent)
        await #expect(throws: StoreError.self) { try await store.mergeMemories(keeping: kept, merging: [first], by: agent) }
    }

    /// 用户发起的合并之后，保留的那条算作用户修改过。
    @Test func userMergeProtectsTheSurvivor() async throws {
        let store = try AmaiDatabase.inMemory()
        let kept = try await store.addMemory("保留的")
        let other = try await store.addMemory("并进来的")
        try await store.mergeMemories(keeping: kept, merging: [other], by: .user, now: at(77))
        #expect(try await store.memory(id: kept, as: .owner)?.userEditedAt == at(77))
        _ = await expectProtected(kept) { try await store.retireMemory(id: kept, by: agent) }
    }
}

// MARK: - 笔记

@Suite struct NoteTests {
    /// 用户手写的内容逐字节保存：换行方式、行尾空白、未规范化的字符、BOM、甚至 NUL，都原样读回。
    @Test func bodyIsStoredByteForByte() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = "\u{FEFF}# 我的笔记\r\n\r\n- 行尾有空格   \r\n\t缩进用的是 tab\n"
            + "cafe\u{0301} ｆｕｌｌｗｉｄｔｈ ㌀ 👩‍👩‍👧‍👦\n"
            + "<!-- src:2026-10-19 -->\n前半\0后半\n\n\n"
        let id: String
        do {
            let store = try AmaiDatabase(directory: dir)
            id = try await store.createNote(scope: .category("work"), body: body, by: .importer)
        }
        let reopened = try AmaiDatabase(directory: dir)
        let note = try #require(try await reopened.notes(scope: .category("work"), as: .owner).first)
        #expect(note.id == id)
        #expect(Array(note.body.utf8) == Array(body.utf8))
        #expect(note.origin == "import")

        // 修改同样逐字节。
        let edited = body + "  \r"
        try await reopened.updateNote(id: id, body: edited, by: .user)
        #expect(Array(try #require(try await reopened.notes(scope: .category("work"), as: .owner).first).body.utf8) == Array(edited.utf8))
        // 空的正文也是合法的原文。
        try await reopened.updateNote(id: id, body: "", by: .user)
        #expect(try await reopened.notes(scope: .category("work"), as: .owner).first?.body == "")
    }

    @Test func notesAreKeptPerScopeInOrder() async throws {
        let store = try AmaiDatabase.inMemory()
        let first = try await store.createNote(scope: .category("work"), body: "第一段", by: .user, now: at(1))
        let second = try await store.createNote(scope: .category("work"), body: "第二段", by: .user, now: at(2))
        let daily = try await store.createNote(scope: .day("2026-10-19"), body: "今天的随笔", by: .user)
        #expect(first.hasPrefix("n-"))
        #expect(try await store.notes(scope: .category("work"), as: .owner).map(\.id) == [first, second])
        #expect(try await store.notes(scope: .day("2026-10-19"), as: .owner).map(\.id) == [daily])
        #expect(try await store.notes(scope: .day("2026-10-20"), as: .owner).isEmpty)
        #expect(try await store.notes(scope: .category("goals"), as: .owner).isEmpty)
        #expect(try await store.notes(scope: .day("2026-10-19"), as: .owner).first?.scope == .day("2026-10-19"))

        try await store.updateNote(id: first, body: "第一段（改）", by: .user, now: at(9))
        let updated = try #require(try await store.notes(scope: .category("work"), as: .owner).first)
        #expect(updated.body == "第一段（改）")
        #expect(updated.updatedAt == at(9))
        #expect(updated.createdAt == at(1))

        #expect(try await store.deleteNote(id: first, by: .user))
        #expect(try await store.deleteNote(id: first, by: .user) == false)
        #expect(try await store.notes(scope: .category("work"), as: .owner).map(\.id) == [second])
        await #expect(throws: StoreError.notFound(kind: "note", id: first)) {
            try await store.updateNote(id: first, body: "x", by: .user)
        }
    }

    @Test func invalidNoteScopesAreRejected() async throws {
        let store = try AmaiDatabase.inMemory()
        await #expect(throws: StoreError.self) { _ = try await store.createNote(scope: .category("daily"), body: "x", by: .user) }
        await #expect(throws: StoreError.self) { _ = try await store.createNote(scope: .day("yesterday"), body: "x", by: .user) }
        // 导入不能冒用"用户设定"的等级依据。
        await #expect(throws: StoreError.self) {
            _ = try await store.createNote(
                scope: .category("work"), body: "x", privacy: PrivacyVerdict(level: .shareable, basis: .user), by: .importer
            )
        }
        #expect(try await store.rowCount("note") == 0)
    }
}

// MARK: - 来源关联

@Suite struct LinkTests {
    /// 允许的方向只有 记忆 → 活动、记忆 → 感知数据 / 内容块、活动 → 感知数据 / 内容块。
    @Test func onlyAllowedDirectionsAreAccepted() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let block = try #require(try await store.blockIds("o-c-0.0").first)
        let a = try await store.addActivity(activityWrite(0))
        let b = try await store.addActivity(activityWrite(1000))
        let memory = try await store.addMemory("一条记忆")

        #expect(try await store.addLinks(from: .activity(a), [LinkWrite(.observation("o-c-0.0")), LinkWrite(.block(block))], by: agent) == 2)
        #expect(try await store.addLinks(
            from: .memory(memory), [LinkWrite(.activity(a)), LinkWrite(.observation("o-c-0.0")), LinkWrite(.block(block))], by: agent
        ) == 3)
        do {
            try await store.addLinks(from: .activity(a), [LinkWrite(.activity(b))], by: agent)
            Issue.record("an activity must not cite another activity")
        } catch StoreError.invalidWrite(let message) {
            #expect(message.contains("activity cannot cite another activity"))
        }
        #expect(try await store.rowCount("link") == 5)
        // 表上的 CHECK 是第二道防线：绕过接口直接写也写不进去。
        await #expect(throws: (any Error).self) {
            try await store.writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at)
                        VALUES ('activity', ?, 'activity', ?, 'key', 'valid', 'test', 0)
                        """,
                    arguments: [a, b]
                )
            }
        }
        await #expect(throws: (any Error).self) {
            try await store.writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at)
                        VALUES ('observation', 'o-c-0.0', 'memory', ?, 'key', 'valid', 'test', 0)
                        """,
                    arguments: [memory]
                )
            }
        }
    }

    /// 指向不存在的东西时拒绝，并说明是哪一个；同一批里的其他关联也不写。
    @Test func missingTargetsAreNamedAndNothingIsWritten() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let activity = try await store.addActivity()
        let memory = try await store.addMemory("一条记忆")
        let ghost = UUID().uuidString

        await #expect(throws: StoreError.linkTargetMissing(kind: "observation", id: "o-missing")) {
            try await store.addLinks(from: .activity(activity), [LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-missing"))], by: agent)
        }
        await #expect(throws: StoreError.linkTargetMissing(kind: "block", id: "987654")) {
            try await store.addLinks(from: .memory(memory), [LinkWrite(.block(987_654))], by: agent)
        }
        await #expect(throws: StoreError.linkTargetMissing(kind: "activity", id: ghost)) {
            try await store.addLinks(from: .memory(memory), [LinkWrite(.observation("o-c-0.0")), LinkWrite(.activity(ghost))], by: agent)
        }
        await #expect(throws: StoreError.notFound(kind: "activity", id: ghost)) {
            try await store.addLinks(from: .activity(ghost), [LinkWrite(.observation("o-c-0.0"))], by: agent)
        }
        await #expect(throws: StoreError.notFound(kind: "memory", id: "m-missing")) {
            try await store.addLinks(from: .memory("m-missing"), [LinkWrite(.observation("o-c-0.0"))], by: agent)
        }
        #expect(try await store.rowCount("link") == 0)
    }

    /// 带着不合法关联的创建与更新：整个写入不发生，不留下没有来源的半截数据。
    @Test func writesWithABadLinkLeaveNothingBehind() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let bad = [LinkWrite(.observation("o-c-0.0")), LinkWrite(.observation("o-missing"))]

        await #expect(throws: StoreError.linkTargetMissing(kind: "observation", id: "o-missing")) {
            _ = try await store.createMemory(memoryWrite("不应该出现的记忆"), links: bad, by: agent)
        }
        await #expect(throws: StoreError.linkTargetMissing(kind: "observation", id: "o-missing")) {
            _ = try await store.upsertActivity(activityWrite(title: "不应该出现的活动"), links: bad, by: agent)
        }
        for table in ["memory", "activity", "link"] {
            #expect(try await store.rowCount(table) == 0, "\(table)")
        }
        #expect(try await searchMemories(store) { $0.keywords = "不应该出现" }.isEmpty)
        #expect(try await searchActivities(store) { $0.keywords = "不应该出现" }.isEmpty)

        // 更新也一样：文字、历史版本、已有的关联都保持原样。
        let memory = try await store.addMemory("原来的文字", links: [LinkWrite(.observation("o-c-0.0"))])
        let activity = try await store.addActivity(activityWrite(title: "原来的标题"))
        await #expect(throws: StoreError.self) {
            try await store.updateMemory(id: memory, MemoryChange(text: "新的文字"), links: bad, by: agent)
        }
        await #expect(throws: StoreError.self) {
            _ = try await store.upsertActivity(activityWrite(id: activity, title: "新的标题"), links: bad, by: agent)
        }
        #expect(try await store.memory(id: memory, as: .owner)?.text == "原来的文字")
        #expect(try await store.rowCount("memory_revision") == 0)
        #expect(try await store.activity(id: activity, as: .owner)?.title == "原来的标题")
        #expect(try await searchActivities(store) { $0.keywords = "原来" }.count == 1)
        #expect(try await store.rowCount("link") == 1)
    }

    /// 同一对起点与终点只有一行；覆盖范围可以升为关键证据，反过来不会降。
    @Test func linksAreIdempotentAndOnlyUpgrade() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0))
        let activity = try await store.addActivity()
        let target = [LinkWrite(.observation("o-c-0.0"), role: .coverage)]
        #expect(try await store.addLinks(from: .activity(activity), target, by: .system("fallback:overview"), now: at(1)) == 1)
        #expect(try await store.addLinks(from: .activity(activity), target, by: agent, now: at(2)) == 0)
        #expect(try await store.addLinks(from: .activity(activity), [LinkWrite(.observation("o-c-0.0"), role: .key)], by: agent, now: at(3)) == 1)
        #expect(try await store.addLinks(from: .activity(activity), target, by: agent, now: at(4)) == 0)
        let links = try await store.links(of: .activity(activity))
        #expect(links.count == 1)
        #expect(links[0].role == .key)
        #expect(links[0].state == .valid)
        // 记的是第一次写入它的人与时间。
        #expect(links[0].createdBy == "fallback:overview")
        #expect(links[0].createdAt == at(1))
        #expect(try await store.addLinks(from: .activity(activity), [], by: agent) == 0)
    }

    /// 反向查询：一条感知数据、一个内容块、一条活动各被谁引用。
    @Test func reverseLookupFindsEverySource() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(capture(0, text: "第一行\n第二行"))
        _ = try await store.write(capture(100, text: "别的画面"))
        let blocks = try await store.blockIds("o-c-0.0")
        let activity = try await store.addActivity(links: [LinkWrite(.observation("o-c-0.0"), role: .coverage)])
        let viaActivity = try await store.addMemory("引用活动的记忆", links: [LinkWrite(.activity(activity))])
        let viaBlock = try await store.addMemory("引用某一行的记忆", links: [LinkWrite(.block(blocks[1]))])

        let onObservation = try await store.references(to: .observation("o-c-0.0"), as: .owner)
        // 指向这条感知数据的，以及指向它某个内容块的，都算。
        #expect(onObservation == [
            DerivedReference(source: .activity(activity), target: .observation("o-c-0.0"), role: .coverage, state: .valid),
            DerivedReference(source: .memory(viaBlock), target: .block(blocks[1]), role: .key, state: .valid),
        ])
        #expect(try await store.references(to: .block(blocks[1]), as: .owner).map(\.source) == [.memory(viaBlock)])
        #expect(try await store.references(to: .block(blocks[0]), as: .owner).isEmpty)
        #expect(try await store.references(to: .activity(activity.lowercased()), as: .owner).map(\.source) == [.memory(viaActivity)])
        #expect(try await store.references(to: .observation("o-c-100.0"), as: .owner).isEmpty)
    }
}
