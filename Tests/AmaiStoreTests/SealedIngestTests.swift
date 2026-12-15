import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 存储接收已封装的批次（host-client §8.3 的 1.5）：换形状不改值；没有声明经过 L4 判定的内容按 L4 保存（存储层的复检）。
@Suite struct SealedIngestTests {
    static func batch(l4RulesVersion: String?, blocks: [SealedTextBlock], title: String? = "标题") -> SealedBatch {
        SealedBatch(
            id: UUID(), wallTime: Date(timeIntervalSince1970: 1_792_378_800), monoTime: 1, trigger: CaptureTrigger(.timer),
            surfaces: [SealedSurface(
                id: UUID(), scope: .window, displayId: 1, windowId: 2, appName: "Editor", bundleId: "com.example.editor",
                windowTitle: title, titleL4: false, isFocused: true,
                text: SealedText(state: .fresh, blocks: blocks), accessibility: SealedAccessibility(state: .skipped, reason: "none")
            )],
            redactionVersion: 2, l4RulesVersion: l4RulesVersion
        )
    }

    @Test("confidence sealed as a percentage is stored as the same percentage for every value")
    func confidencePercentages() async throws {
        let store = try AmaiDatabase.inMemory()
        let blocks = (0...100).map { SealedTextBlock(text: "行 \($0)", box: OCRBox(x: 0, y: Double($0) / 101, width: 1, height: 0.009), confidence: $0) }
        let batch = Self.batch(l4RulesVersion: "rules-2", blocks: blocks)
        #expect(try await store.write(batch, origin: "test") == .written(observations: 1, newBlocks: 101))
        let detail = try #require(try await store.observation(id: batch.surfaces[0].id.uuidString, as: .owner))
        // 存储读回的是百分数除以 100；乘回去取整必须是封装时的那个整数。
        #expect(detail.blocks.map { Int((($0.confidence ?? -1) * 100).rounded()) } == Array(0...100))
    }

    @Test("a batch that does not declare an L4 rules version is stored as L4, title included")
    func uncheckedIsStoredAsL4() async throws {
        let store = try AmaiDatabase.inMemory()
        let unchecked = Self.batch(l4RulesVersion: nil, blocks: [SealedTextBlock(text: "普通的一行", l4: false)])
        _ = try await store.write(unchecked, origin: "test")
        let id = unchecked.surfaces[0].id.uuidString
        let owner = try #require(try await store.observation(id: id, as: .owner))
        #expect(owner.blocks.allSatisfy { $0.privacyLevel == .cloudProhibited } && owner.titlePrivacyLevel == .cloudProhibited)
        // 引擎读不到其中任何内容。
        #expect(try await store.observation(id: id, as: .onDevice("memory"))?.blocks.isEmpty ?? true)

        let checked = Self.batch(l4RulesVersion: "rules-2", blocks: [SealedTextBlock(text: "另一行", l4: false)], title: "另一个标题")
        _ = try await store.write(checked, origin: "test")
        let open = try #require(try await store.observation(id: checked.surfaces[0].id.uuidString, as: .owner))
        #expect(open.blocks.allSatisfy { $0.privacyLevel == nil } && open.titlePrivacyLevel == nil)
    }
}
