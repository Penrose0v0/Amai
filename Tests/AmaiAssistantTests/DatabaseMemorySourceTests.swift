import AmaiBridge
import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation
import Testing
@testable import AmaiAssistant

/// 助手从主数据库检索（`DatabaseMemorySource`）：混合检索、隐私等级、来源关联、时间线、屏幕文字、权限（下游主体 `assistant` 的授权与上限）与按需分类。全部是合成数据。
@Suite("Assistant memory from the main database")
struct DatabaseMemorySourceTests {
    static let utc = TimeZone(identifier: "UTC")!
    static let day = "2026-10-19"
    static func at(_ minutes: Double) -> Date { Date(timeIntervalSince1970: 1_792_368_000 + minutes * 60) }  // 2026-10-19 00:00 UTC

    /// 按"概念"给向量的假模型：同一概念的不同说法向量相同，用来检验语义检索。
    final class Concepts: TextEmbedder, @unchecked Sendable {
        static let concepts: [[String]] = [["锻炼", "跑步", "健身"], ["同步", "sync"], ["安卓", "android"]]
        let identifier = "fake:concepts"
        let similarityRange: ClosedRange<Float> = 0.1...0.9
        let isAvailable = true
        func embed(_ texts: [String], kind: TextEmbeddingKind) async throws -> [[Float]] {
            texts.map { text in
                var vector = Self.concepts.map { words in words.contains { text.lowercased().contains($0) } ? Float(1) : 0 }
                vector.append(vector.allSatisfy { $0 == 0 } ? 1 : 0)
                let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
                return vector.map { $0 / norm }
            }
        }
    }

    struct Fixture {
        let database: AmaiDatabase
        let activity: String
        let memory: String
        let sensitive: String

        init() async throws {
            database = try AmaiDatabase.inMemory()
            let personal = DerivedPrivacy.fixed(PrivacyVerdict(level: .personal, basis: .rule("test")))
            let sensitiveLevel = DerivedPrivacy.fixed(PrivacyVerdict(level: .sensitive, basis: .rule("test")))
            activity = try #require(try await database.upsertActivity(
                ActivityWrite(day: DatabaseMemorySourceTests.day, start: DatabaseMemorySourceTests.at(540), end: DatabaseMemorySourceTests.at(600),
                              title: "实现 Lumen 的离线同步", summary: "决定放弃 CloudKit，改用自建同步服务", category: "work", privacy: personal),
                by: .importer
            ).id)
            memory = try await database.createMemory(
                MemoryWrite(category: "work", section: "Lumen", text: "Lumen 放弃 CloudKit，因为要支持安卓", sourceDays: [DatabaseMemorySourceTests.day], privacy: personal),
                links: [LinkWrite(.activity(activity))], by: .importer
            ).id
            sensitive = try await database.createMemory(
                MemoryWrite(category: "health", text: "每周跑步三次，膝盖有旧伤", privacy: sensitiveLevel), by: .importer
            ).id
        }

        /// 助手是下游主体 `assistant`：授权写进授权表（与 App 相同），由存储层执行。默认全部范围开放到 L2。
        func source(
            access: AssistantAccess = Fixture.everything, principal: AccessPrincipal = .assistant,
            classification: AssistantClassification? = nil
        ) async throws -> DatabaseMemorySource {
            try await database.syncAssistantGrants(access)
            var categories = Set(access.memoryCategories.compactMap(MemoryCategory.init(rawValue:)))
            if access.grantsActivity { categories.insert(.daily) }
            return DatabaseMemorySource(
                database: database, principal: principal, categories: categories, screenHistory: access.ceiling(.observation) != nil,
                index: MemoryIndex(root: FileManager.default.temporaryDirectory, database: try MemoryIndexDatabase.inMemory()),
                embedder: Concepts(), classification: classification, timeZone: DatabaseMemorySourceTests.utc
            )
        }

        static let everything = AssistantAccess(Dictionary(uniqueKeysWithValues: AssistantAccess.scopes.map { ($0, PrivacyLevel.sensitive) }))
    }

    @Test func keywordHitsCarryPrivacyLevelAndEvidence() async throws {
        let fixture = try await Fixture()
        let source = try await fixture.source()
        let hits = try await source.searchForRecall("CloudKit", limit: 10, now: Self.at(2000), days: nil)
        let memory = try #require(hits.first { $0.id == fixture.memory })
        #expect(memory.kind == .memory && memory.category == .work && memory.file == "work.md" && memory.section == "Lumen")
        #expect(memory.privacyLevel == .personal)
        #expect(memory.evidence == ["2026-10-19 09:00–10:00 实现 Lumen 的离线同步"])
        #expect(hits.contains { $0.id == fixture.activity && $0.kind == .activity && $0.date == Self.day })
    }

    @Test func semanticSearchFindsMemoriesWithoutSharedWords() async throws {
        let fixture = try await Fixture()
        let source = try await fixture.source()
        #expect(try await source.embedPending() > 0)
        let hits = try await source.searchForRecall("我的锻炼习惯", limit: 10, now: Self.at(2000), days: nil)
        let hit = try #require(hits.first { $0.id == fixture.sensitive })
        #expect(hit.privacyLevel == .sensitive)
        // 格式里注明敏感。
        #expect(MemoryRecall.format(hit).contains("health, sensitive"))
    }

    /// 索引只是缓存：改了、撤下的记忆立即按数据库为准。
    @Test func editsAndRetirementsTakeEffect() async throws {
        let fixture = try await Fixture()
        let source = try await fixture.source()
        _ = try await source.searchForRecall("CloudKit", limit: 10, now: Self.at(2000), days: nil)
        #expect(try await fixture.database.updateMemory(id: fixture.memory, MemoryChange(text: "Lumen 改用 iCloud Drive 做同步"), by: .user))
        try await source.sync(force: true)
        let updated = try await source.searchForRecall("iCloud", limit: 10, now: Self.at(2000), days: nil)
        #expect(updated.first { $0.id == fixture.memory }?.content == "Lumen 改用 iCloud Drive 做同步")
        #expect(try await fixture.database.retireMemory(id: fixture.sensitive, by: .user))
        try await source.sync(force: true)
        #expect(try await source.searchForRecall("膝盖", limit: 10, now: Self.at(2000), days: nil).isEmpty)
    }

    @Test func categoriesFromTheSettingsAreRespected() async throws {
        let fixture = try await Fixture()
        let source = try await fixture.source(access: AssistantAccess([.memory("work"): .sensitive]))
        let hits = try await source.searchForRecall("膝盖 CloudKit", limit: 10, now: Self.at(2000), days: nil)
        #expect(hits.allSatisfy { $0.category == .work })
        await #expect(throws: (any Error).self) { try await source.timeline(on: Self.day) }
    }

    /// 社交是主数据库的分区之一（v0.2 的 Markdown 布局里没有）：勾选时能检索到，不勾时读不到。
    @Test func socialMemoriesFollowTheSetting() async throws {
        let fixture = try await Fixture()
        let social = try await fixture.database.createMemory(
            MemoryWrite(category: "social", section: "王芳", text: "王芳是 Lumen 的设计师，每周二一起评审",
                        privacy: DerivedPrivacy.fixed(PrivacyVerdict(level: .personal, basis: .rule("test")))),
            by: .importer
        ).id
        let granted = try await fixture.source(access: AssistantAccess([.memory("work"): .sensitive, .memory("social"): .sensitive])).searchForRecall("王芳 评审", limit: 10, now: Self.at(2000), days: nil)
        let hit = try #require(granted.first { $0.id == social })
        #expect(hit.category == .social && hit.file == "social.md" && hit.section == "王芳")
        let withheld = try await fixture.source(access: AssistantAccess([.memory("work"): .sensitive])).searchForRecall("王芳 评审", limit: 10, now: Self.at(2000), days: nil)
        #expect(!withheld.contains { $0.id == social })
    }

    /// 助手的可读分区要覆盖主数据库的全部分区，否则设置里勾不到、检索时被丢掉。v0.2 的布局（升级迁移用）不变。
    @Test func everyDatabaseCategoryCanBeGrantedToTheAssistant() {
        for name in AmaiDatabase.memoryCategories {
            let category = MemoryCategory(rawValue: name)
            #expect(category != nil && category?.file == "\(name).md", "\(name)")
        }
        #expect(MemoryCategory(file: "social.md") == .social)
        #expect(!MemoryCategory.documents.contains(.social))
    }

    @Test func timelineComesFromActivities() async throws {
        let fixture = try await Fixture()
        let timeline = try await fixture.source().timeline(on: Self.day)
        #expect(timeline.exists && timeline.entries.count == 1)
        #expect(timeline.entries.first?.start == "09:00" && timeline.entries.first?.title == "实现 Lumen 的离线同步")
        #expect(try await fixture.source().timeline(on: "2026-10-20").exists == false)
    }

    /// 助手按自己的授权读取，不借用引擎授权：没有授权时存储层拒绝，什么都读不到；给了云端引擎授权也一样。
    @Test func theAssistantReadsOnlyWithItsOwnGrants() async throws {
        let fixture = try await Fixture()
        try await fixture.database.authorizeCloudEngine("fake-cloud")
        let none = try await fixture.source(access: AssistantAccess())
        #expect(try await none.searchForRecall("CloudKit", limit: 10, now: Self.at(2000), days: nil).isEmpty)
        let granted = try await fixture.source(access: AssistantAccess([.memory("work"): .personal]))
        #expect(try await granted.searchForRecall("CloudKit", limit: 10, now: Self.at(2000), days: nil).contains { $0.id == fixture.memory })
    }

    /// 上限由存储层执行：L2 的健康记忆在上限 L1 时读不到，开放到 L2 才读得到；L3 无论如何都读不到。
    @Test func theCeilingIsEnforcedAndL3IsNeverReadable() async throws {
        let fixture = try await Fixture()
        let restricted = try await fixture.database.createMemory(
            MemoryWrite(category: "health", text: "膝盖旧伤在做心理咨询相关的康复", privacy: DerivedPrivacy.fixed(PrivacyVerdict(level: .restricted, basis: .rule("test")))),
            by: .importer
        ).id
        let personal = try await fixture.source(access: AssistantAccess([.memory("health"): .personal]))
        #expect(try await personal.searchForRecall("膝盖", limit: 10, now: Self.at(2000), days: nil).isEmpty)
        let sensitive = try await fixture.source(access: AssistantAccess([.memory("health"): .sensitive]))
        let hits = try await sensitive.searchForRecall("膝盖", limit: 10, now: Self.at(2000), days: nil)
        #expect(hits.contains { $0.id == fixture.sensitive })
        #expect(!hits.contains { $0.id == restricted })
    }

    /// 还没有等级的记忆：没有分类器时读不到；有分类器时命中后先分类、写回，再按助手的上限交付（分高了照旧读不到）。
    @Test func unclassifiedMemoriesAreClassifiedOnDemandBeforeDelivery() async throws {
        let fixture = try await Fixture()
        let pending = try await fixture.database.createMemory(MemoryWrite(category: "work", text: "Orbit 的标注工具改用 JSONL", privacy: Self.migrated), by: .importer).id
        let secret = try await fixture.database.createMemory(MemoryWrite(category: "work", text: "Orbit 的合同报价", privacy: Self.migrated), by: .importer).id
        let access = AssistantAccess([.memory("work"): .personal])
        let withoutClassifier = try await fixture.source(access: access)
        #expect(try await withoutClassifier.searchForRecall("Orbit", limit: 10, now: Self.at(2000), days: nil).isEmpty)

        let requested = Requests()
        let database = fixture.database
        let classification = AssistantClassification(
            isAvailable: { true },
            derived: { targets in
                await requested.add(targets.map { $0.key })
                var levels: [DerivedClassificationTarget: PrivacyLevel] = [:]
                for target in targets { levels[target] = target == .memory(secret) ? .sensitive : .personal }
                _ = try? await database.applyDerivedClassification(levels, basis: .model("fake"))
            },
            blocks: { _ in }
        )
        let source = try await fixture.source(access: access, classification: classification)
        let hits = try await source.searchForRecall("Orbit", limit: 10, now: Self.at(2000), days: nil)
        #expect(hits.map(\.id) == [pending])
        #expect(Set(await requested.keys).isSuperset(of: ["memory:\(pending)", "memory:\(secret)"]))
        #expect(try await fixture.database.memory(id: pending, as: .owner)?.privacyLevel == .personal)
    }

    /// 时间线：当天还没有等级的活动先分类，再按活动记录的授权交付。
    @Test func theTimelineClassifiesUnclassifiedActivitiesFirst() async throws {
        let fixture = try await Fixture()
        _ = try await fixture.database.upsertActivity(
            ActivityWrite(day: Self.day, start: Self.at(700), end: Self.at(720), title: "整理 Orbit 的批次", summary: "", category: "work", privacy: Self.migrated), by: .importer
        )
        let access = AssistantAccess([.activity: .personal])
        #expect(try await fixture.source(access: access).timeline(on: Self.day).entries.count == 1)
        let database = fixture.database
        let classification = AssistantClassification(
            isAvailable: { true },
            derived: { targets in
                _ = try? await database.applyDerivedClassification(Dictionary(uniqueKeysWithValues: targets.map { ($0, PrivacyLevel.personal) }), basis: .model("fake"))
            },
            blocks: { _ in }
        )
        let timeline = try await fixture.source(access: access, classification: classification).timeline(on: Self.day)
        #expect(timeline.entries.map(\.title) == ["实现 Lumen 的离线同步", "整理 Orbit 的批次"])
    }

    /// 旧版迁移进来的记录：没有等级（`rule:migration`）。
    static let migrated = DerivedPrivacy.fixed(PrivacyVerdict(level: nil, basis: .rule("migration")))

    actor Requests {
        var keys: [String] = []
        func add(_ new: [String]) { keys += new }
    }

    @Test func screenTextMatchingTheQuestionIsRecalled() async throws {
        let fixture = try await Fixture()
        let bridge = ObservationBridge(store: fixture.database, origin: "test")
        func ingest(_ title: String, _ lines: [String], at minutes: Double) async throws {
            let ocr = OCRResult(lines: lines.enumerated().map { OCRLine(text: $1, confidence: 0.9, box: OCRBox(x: 0.1, y: 0.05 * Double($0), width: 0.5, height: 0.03)) })
            try await bridge.ingest(CaptureBatch(
                id: CaptureBatch.makeId(at: Self.at(minutes)), wallTime: Self.at(minutes), monoTime: UInt64(minutes * 60e9) + 1, trigger: CaptureTrigger(.click),
                surfaces: [CapturedSurface(id: UUID(), scope: .window, windowId: 1, appName: "Safari", bundleId: "com.apple.Safari", windowTitle: title, isFocused: true, text: .fresh(ocr))]
            ))
        }
        try await ingest("Stripe Docs", ["Stripe prorations guide", "proration_behavior create_prorations"], at: 700)
        try await ingest("News", ["Weather today is sunny"], at: 710)
        // 屏幕文字刚入库时没有等级：没有分类器时助手读不到。
        #expect(await (try await fixture.source()).observations(matching: "Stripe 的 prorations 是怎么算的", days: nil, limit: 3).isEmpty)
        // 有分类器时，命中检索词的块先分类（这里的假分类器把命中的感知数据整条定为 L1），再按助手的授权检索。
        let database = fixture.database
        let requested = Requests()
        let classification = AssistantClassification(
            isAvailable: { true }, derived: { _ in },
            blocks: { ids in
                await requested.add(ids.map(String.init))
                for hit in (try? await database.searchObservations(ObservationQuery(), as: .owner)) ?? [] {
                    try? await database.setObservationPrivacy(id: hit.id, level: .personal, basis: .model("fake"))
                }
            }
        )
        let source = try await fixture.source(classification: classification)
        let seen = await source.observations(matching: "Stripe 的 prorations 是怎么算的", days: nil, limit: 3)
        #expect(seen.count == 1 && seen.first?.windowTitle == "Stripe Docs")
        #expect(!(await requested.keys).isEmpty)
        // 召回结果里作为最后一节。
        let recalled = try #require(await MemoryRecall(source: source, timeZone: Self.utc).recall(question: "Stripe 的 prorations 是怎么算的", now: Self.at(2000)))
        #expect(recalled.text.contains(MemoryRecall.screenHeader) && recalled.text.contains("Stripe prorations guide"))
    }

    /// 只开放了屏幕历史、没有开放任何记忆主题与活动记录：检索照常进行，只交付屏幕文字。
    @Test func screenHistoryAloneStillRecalls() async throws {
        let fixture = try await Fixture()
        let bridge = ObservationBridge(store: fixture.database, origin: "test")
        let ocr = OCRResult(lines: [OCRLine(text: "Stripe prorations guide", confidence: 0.9, box: OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.03))])
        try await bridge.ingest(CaptureBatch(
            id: CaptureBatch.makeId(at: Self.at(700)), wallTime: Self.at(700), monoTime: UInt64(700 * 60e9) + 1, trigger: CaptureTrigger(.click),
            surfaces: [CapturedSurface(id: UUID(), scope: .window, windowId: 1, appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Stripe Docs", isFocused: true, text: .fresh(ocr))]
        ))
        for hit in try await fixture.database.searchObservations(ObservationQuery(), as: .owner) {
            try await fixture.database.setObservationPrivacy(id: hit.id, level: .personal, basis: .model("fake"))
        }
        let source = try await fixture.source(access: AssistantAccess([.observation: .personal]))
        #expect(source.categories.isEmpty && source.readsScreenHistory)
        let recall = MemoryRecall(source: source, timeZone: Self.utc)
        #expect(recall.isEnabled)
        let recalled = try #require(await recall.recall(question: "Stripe 的 prorations 是怎么算的", now: Self.at(2000)))
        #expect(recalled.text.contains("Stripe prorations guide"))
        #expect(!recalled.text.contains("CloudKit"))
        // 什么都没开放时不检索。
        #expect(!MemoryRecall(source: try await fixture.source(access: AssistantAccess()), timeZone: Self.utc).isEnabled)
    }

    @Test func recallFromTheDatabaseIncludesEvidence() async throws {
        let fixture = try await Fixture()
        let recalled = try #require(await MemoryRecall(source: try await fixture.source(), timeZone: Self.utc).recall(question: "为什么放弃 CloudKit？", now: Self.at(2000)))
        #expect(recalled.text.contains("Lumen 放弃 CloudKit") && recalled.text.contains("based on: 2026-10-19 09:00–10:00"))
        #expect(recalled.sources.contains { $0.file == "work.md" })
    }
}
