import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryMigration

// 人物档案在 JSON 导出里（ADR-0016）。合成数据。

@Suite("JSON export · people") struct PeopleExportTests {
    @Test func peopleAreExportedWithTheirAssociations() async throws {
        let store = try AmaiDatabase.inMemory()
        let personal = DerivedPrivacy.inherited(floor: PrivacyFloor(level: .personal))
        let kept = try await store.createMemory(
            MemoryWrite(category: "social", section: "关系", text: "林溪是研究室同学", privacy: personal), by: .importer
        ).id
        let retired = try await store.createMemory(
            MemoryWrite(category: "social", section: "约定", text: "已经过期的约定", privacy: personal), by: .importer
        ).id
        let lin = try await store.createPerson(
            PersonWrite(displayName: "林溪", aliases: ["小林"], attributes: [PersonAttribute.relationship: "研究室同学"], privacy: personal),
            memories: [kept, retired], by: .agent(run: "run-1")
        )
        let old = try await store.createPerson(PersonWrite(displayName: "Lin Xi", privacy: personal), by: .agent(run: "run-1"))
        _ = try await store.mergePeople(keeping: lin.id, merging: old.id, by: .user)
        try await store.retireMemory(id: retired, by: .user)

        let data = try await MemoryJSONExporter(database: store).render(now: Date(timeIntervalSince1970: 1_800_000_000))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let people = try #require(root["people"] as? [[String: Any]])
        #expect(people.count == 1)
        let person = try #require(people.first)
        #expect(person["id"] as? String == lin.id)
        #expect(person["name"] as? String == "林溪")
        #expect(person["aliases"] as? [String] == ["小林", "Lin Xi"])
        #expect(person["attributes"] as? [String: String] == [PersonAttribute.relationship: "研究室同学"])
        #expect(person["mergedIds"] as? [String] == [old.id])
        #expect(person["origin"] as? String == "agent:run-1")
        // 只列有效的记忆：导出里的 memories 也只有有效的。
        #expect(person["memories"] as? [String] == [kept])
        #expect((person["privacy"] as? [String: Any])?["level"] as? Int == 1)
        // 没有人物时是空数组，不是缺这个键。
        let empty = try await MemoryJSONExporter(database: try AmaiDatabase.inMemory()).render()
        let emptyRoot = try #require(try JSONSerialization.jsonObject(with: empty) as? [String: Any])
        #expect((emptyRoot["people"] as? [Any])?.isEmpty == true)
    }
}
