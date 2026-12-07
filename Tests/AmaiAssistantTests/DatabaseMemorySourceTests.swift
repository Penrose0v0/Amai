import AmaiBridge
import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation
import Testing
@testable import AmaiAssistant

/// 助手从主数据库检索（`DatabaseMemorySource`）：混合检索、隐私等级、来源关联、时间线、屏幕文字与权限。全部是合成数据。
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

        func source(principal: AccessPrincipal = .onDevice("assistant"), categories: Set<MemoryCategory> = Set(MemoryCategory.allCases)) throws -> DatabaseMemorySource {
            DatabaseMemorySource(
                database: database, principal: principal, categories: categories,
                index: MemoryIndex(root: FileManager.default.temporaryDirectory, database: try MemoryIndexDatabase.inMemory()),
                embedder: Concepts(), timeZone: DatabaseMemorySourceTests.utc
            )
        }
    }

    @Test func keywordHitsCarryPrivacyLevelAndEvidence() async throws {
        let fixture = try await Fixture()
        let source = try fixture.source()
        let hits = try await source.searchForRecall("CloudKit", limit: 10, now: Self.at(2000), days: nil)
        let memory = try #require(hits.first { $0.id == fixture.memory })
        #expect(memory.kind == .memory && memory.category == .work && memory.file == "work.md" && memory.section == "Lumen")
        #expect(memory.privacyLevel == .personal)
        #expect(memory.evidence == ["2026-10-19 09:00–10:00 实现 Lumen 的离线同步"])
        #expect(hits.contains { $0.id == fixture.activity && $0.kind == .activity && $0.date == Self.day })
    }

    @Test func semanticSearchFindsMemoriesWithoutSharedWords() async throws {
        let fixture = try await Fixture()
        let source = try fixture.source()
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
        let source = try fixture.source()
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
        let source = try fixture.source(categories: [.work])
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
        let granted = try await fixture.source(categories: [.work, .social]).searchForRecall("王芳 评审", limit: 10, now: Self.at(2000), days: nil)
        let hit = try #require(granted.first { $0.id == social })
        #expect(hit.category == .social && hit.file == "social.md" && hit.section == "王芳")
        let withheld = try await fixture.source(categories: [.work]).searchForRecall("王芳 评审", limit: 10, now: Self.at(2000), days: nil)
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

    /// 云端助手没有引擎授权时，存储层拒绝，什么都读不到；有授权后可以读。
    @Test func aCloudAssistantNeedsAnEngineGrant() async throws {
        let fixture = try await Fixture()
        let cloud = try fixture.source(principal: .cloudEngine("fake-cloud"))
        #expect(try await cloud.searchForRecall("CloudKit", limit: 10, now: Self.at(2000), days: nil).isEmpty)
        try await fixture.database.authorizeCloudEngine("fake-cloud")
        let granted = try fixture.source(principal: .cloudEngine("fake-cloud"))
        #expect(!(try await granted.searchForRecall("CloudKit", limit: 10, now: Self.at(2000), days: nil)).isEmpty)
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
        let seen = await (try fixture.source()).observations(matching: "Stripe 的 prorations 是怎么算的", days: nil, limit: 3)
        #expect(seen.count == 1 && seen.first?.windowTitle == "Stripe Docs")
        // 召回结果里作为最后一节。
        let recalled = try #require(await MemoryRecall(source: try fixture.source(), timeZone: Self.utc).recall(question: "Stripe 的 prorations 是怎么算的", now: Self.at(2000)))
        #expect(recalled.text.contains(MemoryRecall.screenHeader) && recalled.text.contains("Stripe prorations guide"))
    }

    @Test func recallFromTheDatabaseIncludesEvidence() async throws {
        let fixture = try await Fixture()
        let recalled = try #require(await MemoryRecall(source: try fixture.source(), timeZone: Self.utc).recall(question: "为什么放弃 CloudKit？", now: Self.at(2000)))
        #expect(recalled.text.contains("Lumen 放弃 CloudKit") && recalled.text.contains("based on: 2026-10-19 09:00–10:00"))
        #expect(recalled.sources.contains { $0.file == "work.md" })
    }
}
