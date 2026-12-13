import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

/// 感知数据的短标识（完整标识的最短唯一前缀，至少 8 个字符）：概览、检索、证据列表写同一个短标识，
/// 读取与引用时与完整标识等价，写下的来源关联是完整标识。数据全部是合成的。
@Suite struct ShortObservationIdTests {
    // 两条共享 8 个字符前缀的、一条单独的。
    static let twinA = "0A1B2C3D-1111-4000-8000-000000000001"
    static let twinB = "0A1B2C3D-2222-4000-8000-000000000002"
    static let single = "9F8E7D6C-3333-4000-8000-000000000003"

    static func seeded() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        try await Fixture.observe(store, minute: 1, id: twinA, lines: [("迁移方案第一节：数据表的拆分顺序", .personal)])
        try await Fixture.observe(store, minute: 2, id: twinB, lines: [("迁移方案第二节：回滚的演练步骤", .personal)])
        try await Fixture.observe(store, minute: 3, id: single, lines: [("迁移方案第三节：切换当天的检查清单", .personal)])
        return store
    }

    @Test func theShortestUniquePrefixIsUsedAndResolves() async throws {
        let store = try await Self.seeded()
        let labels = try await store.shortObservationIds([Self.twinA, Self.twinB, Self.single, "not-a-row"])
        #expect(labels[Self.single] == "9F8E7D6C")
        #expect(labels[Self.twinA] == "0A1B2C3D-1")
        #expect(labels[Self.twinB] == "0A1B2C3D-2")
        #expect(labels["not-a-row"] == "not-a-row")

        // 短标识、小写、完整标识都读到同一条；不唯一的前缀与太短的前缀读不到。
        for raw in ["9F8E7D6C", "9f8e7d6c", Self.single] {
            #expect(try await store.observation(id: raw, as: .owner)?.id == Self.single, "\(raw)")
        }
        #expect(try await store.observation(id: "0A1B2C3D-1", as: .owner)?.id == Self.twinA)
        #expect(try await store.observation(id: "0A1B2C3D", as: .owner) == nil)
        #expect(try await store.observation(id: "9F8E7D", as: .owner) == nil)
    }

    /// 各个工具写同一个短标识；拿短标识读取、引用都可以，写下的来源关联是完整标识。
    @Test func toolsAgreeOnTheShortFormAndAcceptIt() async throws {
        let store = try await Self.seeded()
        let session = try await Session(store)
        let overview = await session.call("get_perception_overview", ["from": Fixture.time(0), "to": Fixture.time(10)])
        let search = await session.call("search_observations", ["keywords": "迁移方案"])
        #expect(overview.text.contains("观测 o:0A1B2C3D-1\n") && overview.text.contains("观测 o:0A1B2C3D-2\n"), "\(overview.text)")
        for label in ["9F8E7D6C", "0A1B2C3D-1", "0A1B2C3D-2"] {
            #expect(search.text.contains("[o:\(label)]"), "\(search.text)")
        }
        for text in [overview.text, search.text] {
            #expect(!text.contains(Self.single) && !text.contains(Self.twinA) && !text.contains(Self.twinB), "\(text)")
        }

        let read = await session.call("get_observation", ["id": "o:9f8e7d6c"])
        #expect(read.outcome == .ok && read.text.contains("切换当天的检查清单"), "\(read.text)")

        func activity(_ evidence: [String]) -> [String: Any] {
            ["start": Fixture.time(3), "end": Fixture.time(8), "title": "整理迁移方案的切换清单", "privacy_level": 1, "evidence": evidence]
        }
        try await session.expectRejected(await session.call("upsert_activity", activity(["o:0A1B2C3D"])), "evidence_not_found")
        let written = await session.call("upsert_activity", activity(["o:9F8E7D6C"]))
        try await session.expectAccepted(written)
        let list = try #require(try await store.evidence(of: .activity(try activityID(in: written)), as: .owner))
        #expect(list.links.map(\.target) == [.observation(Self.single)])
        let evidence = await session.call("get_memory_evidence", ["id": "a:" + (try activityID(in: written))])
        #expect(evidence.text.contains("[o:9F8E7D6C]"), "\(evidence.text)")
    }
}
