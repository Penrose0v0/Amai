import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 模型给出的等级只能是首次分类或升级（2026-11-27 确认），由存储层执行，不依赖调用方。
@Suite("Model classification only fills or raises")
struct ModelClassificationTests {
    static let model = PrivacyBasis.model("test-model")

    private func seeded() async throws -> (AmaiDatabase, [Int64]) {
        let database = try AmaiDatabase.inMemory()
        _ = try await database.write(CaptureWrite(
            id: "c1", wallTime: Date(timeIntervalSince1970: 1_792_378_800), monoTime: 1, triggerKind: "click", origin: "test",
            observations: [ObservationWrite(
                id: "obs", scope: "window",
                context: ContextWrite(appName: "Notes", bundleId: "com.apple.Notes", windowTitle: "plan", cloudCheck: "test"),
                blocks: ["one", "two", "three", "four"].map { BlockWrite(text: $0, cloudCheck: "test") },
                ocrState: "fresh", redactionVersion: 1
            )]
        ))
        let ids = try #require(try await database.observation(id: "obs", as: .owner)).blocks.map(\.id)
        return (database, ids)
    }

    private func level(_ database: AmaiDatabase, _ id: Int64) async throws -> PrivacyLevel? {
        try await database.observation(id: "obs", as: .owner)?.blocks.first { $0.id == id }?.privacyLevel
    }

    @Test func aModelFillsAndRaisesButNeverLowers() async throws {
        let (database, ids) = try await seeded()
        // 首次分类。
        #expect(try await database.setBlockPrivacy(ids: [ids[0]], level: .sensitive, basis: Self.model) == 1)
        // 调低、相同：不改。
        #expect(try await database.setBlockPrivacy(ids: [ids[0]], level: .shareable, basis: Self.model) == 0)
        #expect(try await database.setBlockPrivacy(ids: [ids[0]], level: .sensitive, basis: .model("another")) == 0)
        #expect(try await level(database, ids[0]) == .sensitive)
        // 调高。
        #expect(try await database.setBlockPrivacy(ids: [ids[0]], level: .restricted, basis: Self.model) == 1)
        #expect(try await level(database, ids[0]) == .restricted)
        // 用户可以调低；之后模型也不能覆盖用户的选择（哪怕是调高）。
        #expect(try await database.setBlockPrivacy(ids: [ids[0]], level: .shareable, basis: .user) == 1)
        #expect(try await database.setBlockPrivacy(ids: [ids[0]], level: .sensitive, basis: Self.model) == 0)
        #expect(try await level(database, ids[0]) == .shareable)
    }

    @Test func aModelNeverTouchesL4OrClearsALevel() async throws {
        let (database, ids) = try await seeded()
        _ = try await database.setBlockPrivacy(ids: [ids[1]], level: .cloudProhibited, basis: .cloudCheck(version: "rules-2"))
        #expect(try await database.setBlockPrivacy(ids: [ids[1]], level: .restricted, basis: Self.model) == 0)
        #expect(try await level(database, ids[1]) == .cloudProhibited)
        // 模型不能给 L4，也不能清空等级。
        await #expect(throws: StoreError.self) { try await database.setBlockPrivacy(ids: [ids[2]], level: .cloudProhibited, basis: Self.model) }
        await #expect(throws: StoreError.self) { try await database.setBlockPrivacy(ids: [ids[2]], level: nil, basis: Self.model) }
        // 其他依据（规则、旧版自动分类）不受这条限制：它们由各自的流程管理。
        _ = try await database.setBlockPrivacy(ids: [ids[3]], level: .sensitive, basis: .rule("migration"))
        #expect(try await database.setBlockPrivacy(ids: [ids[3]], level: .personal, basis: .rule("migration")) == 1)
    }

    @Test func theSameRuleHoldsForAppAndTitle() async throws {
        let (database, _) = try await seeded()
        #expect(try await database.setContextPrivacy(observationId: "obs", field: .title, level: .sensitive, basis: Self.model))
        #expect(try await database.setContextPrivacy(observationId: "obs", field: .title, level: .personal, basis: Self.model) == false)
        #expect(try await database.setContextPrivacy(observationId: "obs", field: .app, level: .personal, basis: Self.model))
        let detail = try #require(try await database.observation(id: "obs", as: .owner))
        #expect(detail.titlePrivacyLevel == .sensitive && detail.appPrivacyLevel == .personal)
    }
}
