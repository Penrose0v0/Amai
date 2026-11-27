import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 辅助功能内容与文字识别内容同样参与派生数据的等级、证据的可见性与反向查询。
@Suite("Accessibility content in derived data")
struct AccessibilityDerivedTests {
    private func seeded() async throws -> (AmaiDatabase, ocr: Int64, ax: Int64) {
        let database = try AmaiDatabase.inMemory()
        func verdict(_ level: PrivacyLevel) -> PrivacyVerdict { PrivacyVerdict(level: level, basis: .auto(version: "test")) }
        _ = try await database.write(CaptureWrite(
            id: "c1", wallTime: Date(timeIntervalSince1970: 1_792_378_800), monoTime: 1, triggerKind: "click", origin: "test",
            observations: [ObservationWrite(
                id: "obs", scope: "window", windowId: 3,
                context: ContextWrite(appName: "Mail", bundleId: "com.apple.mail", windowTitle: "收件箱",
                                      appPrivacy: verdict(.personal), titlePrivacy: verdict(.personal), cloudCheck: "test"),
                blocks: [BlockWrite(text: "会议改到周五", privacy: verdict(.personal), cloudCheck: "test")],
                ocrState: "fresh", redactionVersion: 1,
                axBlocks: [BlockWrite(text: "工资条附件 预览", privacy: verdict(.sensitive), cloudCheck: "test")], axState: "fresh"
            )]
        ))
        let detail = try #require(try await database.observation(id: "obs", as: .owner))
        return (database, try #require(detail.blocks.first).id, try #require(detail.axBlocks.first).id)
    }

    @Test func citingTheWholeObservationTakesTheAccessibilityLevel() async throws {
        let (database, _, ax) = try await seeded()
        let id = try #require(try await database.upsertActivity(
            ActivityWrite(day: "2026-10-19", start: Date(timeIntervalSince1970: 1_792_378_700), end: Date(timeIntervalSince1970: 1_792_378_900),
                          title: "处理邮件", summary: "", category: "work", privacy: .inherited(floor: PrivacyFloor(level: .personal))),
            links: [LinkWrite(.observation("obs"))], by: .agent(run: "r1")
        ).id)
        #expect(try await database.activity(id: id, as: .owner)?.privacyLevel == .sensitive)
        // 调高辅助功能内容块的等级：传播到引用整条感知数据的活动。
        _ = try await database.setBlockPrivacy(ids: [ax], level: .restricted, basis: .user)
        #expect(try await database.activity(id: id, as: .owner)?.privacyLevel == .restricted)
    }

    @Test func referencesAndEvidenceSeeAccessibilityBlocks() async throws {
        let (database, ocr, ax) = try await seeded()
        let id = try #require(try await database.upsertActivity(
            ActivityWrite(day: "2026-10-19", start: Date(timeIntervalSince1970: 1_792_378_700), end: Date(timeIntervalSince1970: 1_792_378_900),
                          title: "处理邮件", summary: "", category: "work", privacy: .inherited(floor: PrivacyFloor(level: .personal))),
            links: [LinkWrite(.block(ax))], by: .agent(run: "r1")
        ).id)
        // 查询整条感知数据被谁引用时，指向其中辅助功能内容块的关联也算。
        let references = try await database.references(to: .observation("obs"), as: .owner)
        #expect(references.map(\.source) == [.activity(id)])
        // 下游 Agent 只有 L1 的授权：辅助功能内容块（L2）不在证据里，文字识别的那块从来没被引用。
        try await database.setGrant(principal: .external("t"), scope: .activity, maxLevel: .personal)
        try await database.setGrant(principal: .external("t"), scope: .observation, maxLevel: .personal)
        #expect(try await database.activity(id: id, as: .external("t")) == nil)
        _ = ocr
    }
}
