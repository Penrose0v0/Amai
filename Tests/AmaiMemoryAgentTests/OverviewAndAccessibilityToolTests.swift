import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

/// 感知概览工具，以及辅助功能内容块在读取与引用中的处理。
@Suite struct OverviewAndAccessibilityToolTests {
    private func seeded() async throws -> AmaiDatabase {
        let store = try AmaiDatabase.inMemory()
        func verdict(_ level: PrivacyLevel?) -> PrivacyVerdict? { level.map { PrivacyVerdict(level: $0, basis: .auto(version: "test")) } }
        for (index, minute) in [10.0, 11, 12].enumerated() {
            _ = try await store.write(CaptureWrite(
                id: "c-\(index)", wallTime: Fixture.at(minute), monoTime: UInt64(minute * 60 * 1e9) + 1, triggerKind: "click", idleSeconds: 1, origin: "test",
                observations: [ObservationWrite(
                    id: "obs-\(index)", scope: "window", displayId: 1, windowId: 9,
                    context: ContextWrite(appName: "Xcode", bundleId: "com.apple.dt.Xcode", windowTitle: "Plan.md",
                                          appPrivacy: verdict(.personal), titlePrivacy: verdict(.personal), cloudCheck: "test"),
                    isFocused: true,
                    blocks: [BlockWrite(text: "重构方案 第 \(index + 1) 节 数据迁移", box: OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.03),
                                        confidence: 0.9, privacy: verdict(.personal), cloudCheck: "test")],
                    ocrState: "fresh", redactionVersion: 1,
                    axBlocks: index == 0 ? [
                        BlockWrite(text: "侧栏：迁移检查清单", privacy: verdict(.personal), cloudCheck: "test"),
                        BlockWrite(text: "密码 不应外发的节点", privacy: verdict(.cloudProhibited), cloudCheck: "test"),
                    ] : nil,
                    axState: index == 0 ? "fresh" : "none"
                )]
            ))
        }
        return store
    }

    @Test func theOverviewComesFirstAndItsBlocksCanBeCitedDirectly() async throws {
        let store = try await seeded()
        let session = try await Session(store)
        #expect(session.catalog.names.first == "get_perception_overview")
        let overview = await session.call("get_perception_overview", ["from": Fixture.time(0), "to": Fixture.time(30)])
        #expect(overview.outcome == .ok)
        #expect(overview.text.contains("Xcode") && overview.text.contains("重构方案"))
        let match = try #require(overview.text.firstMatch(of: #/b(\d+) /#))
        let block = String(match.output.1)
        // 概览给出的内容块不需要再给出它所在的感知数据。
        try await session.expectAccepted(await session.call("upsert_activity", [
            "start": Fixture.time(9), "end": Fixture.time(13), "title": "修改重构方案的数据迁移一节", "category": "work",
            "privacy_level": 1, "evidence": ["b:\(block)"],
        ]))
        // 参数校验。
        #expect(await session.call("get_perception_overview", ["from": Fixture.time(30), "to": Fixture.time(0)]).outcome == .toolError)
        #expect(await session.call("get_perception_overview", ["from": "2026-10-01", "to": "2026-10-19"]).outcome == .toolError)
        #expect(await session.call("get_perception_overview", ["from": "上周"]).outcome == .invalidArguments)
    }

    @Test func accessibilityBlocksAreReadAndCitedLikeRecognizedText() async throws {
        let store = try await seeded()
        let session = try await Session(store, cloud: true)
        let read = await session.call("get_observation", ["id": "obs-0"])
        #expect(read.text.contains("〔AX〕侧栏：迁移检查清单"))
        // L4 的辅助功能节点引擎读不到。
        #expect(!read.text.contains("不应外发"))
        let detail = try #require(try await store.observation(id: "obs-0", as: .owner))
        let axVisible = try #require(detail.axBlocks.first { $0.privacyLevel == .personal }).id
        let axHidden = try #require(detail.axBlocks.first { $0.privacyLevel == .cloudProhibited }).id
        try await session.expectAccepted(await session.call("create_memory", [
            "category": "work", "section": "Amai", "text": "重构方案里有一份数据迁移的检查清单", "privacy_level": 1,
            "evidence": ["b:\(axVisible)"],
        ]))
        try await session.expectRejected(await session.call("upsert_activity", [
            "start": Fixture.time(9), "end": Fixture.time(13), "title": "查看检查清单", "category": "work",
            "privacy_level": 1, "evidence": ["o:obs-0", "b:\(axHidden)"],
        ]), "evidence_unverified")
    }
}
