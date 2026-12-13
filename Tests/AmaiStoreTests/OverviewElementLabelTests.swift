import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

// 摘录用识别行所在界面元素的辅助功能文字（标签）代替这一行（`ElementLabels`）：聊天消息带上发言人。
// 规则只看几何与文字的包含关系，不针对任何应用。数据全部是合成的。

private func line(_ id: Int64, _ text: String, y: Double, x: Double = 0.5, width: Double = 0.2) -> ObservationBlock {
    ObservationBlock(
        id: id, kind: "ocr_line", text: text, box: OCRBox(x: x, y: y, width: width, height: 0.02),
        confidence: nil, privacyLevel: .personal, privacyBasis: nil
    )
}

private func element(_ id: Int64, _ text: String, role: String = "AXCell", y: Double, height: Double = 0.06, x: Double = 0.3, width: Double = 0.65) -> ObservationBlock {
    ObservationBlock(
        id: id, kind: "ax_node", text: text, box: OCRBox(x: x, y: y, width: width, height: height),
        confidence: nil, privacyLevel: .personal, privacyBasis: nil, role: role
    )
}

/// 一次聊天窗口的采集：每条消息一行识别文字，加上它所在那一格的辅助功能文字（带发言人）。
private func chatCapture(
    _ t: TimeInterval, messages: [(speaker: String, text: String)], axLevel: PrivacyLevel? = .personal, withAccessibility: Bool = true
) -> CaptureWrite {
    let rows = messages.enumerated().map { index, message in
        (y: 0.1 + 0.08 * Double(index), message: message)
    }
    return CaptureWrite(
        id: "c-\(Int(t))", wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, triggerKind: "click", idleSeconds: 2, origin: "test",
        observations: [ObservationWrite(
            id: "chat-\(Int(t))", scope: "window", displayId: 1,
            context: ContextWrite(
                appName: "Chat", bundleId: "com.example.chat", windowTitle: "聊天",
                appPrivacy: verdict(.personal), titlePrivacy: verdict(.personal), cloudCheck: "test"
            ),
            isFocused: true,
            blocks: rows.map { row in
                BlockWrite(text: row.message.text, box: OCRBox(x: 0.5, y: row.y + 0.02, width: 0.3, height: 0.02),
                           privacy: verdict(.personal), cloudCheck: "test")
            },
            ocrState: "fresh", redactionVersion: 1,
            axBlocks: withAccessibility ? [
                // 整个消息列表：包含每一行的中心，但它是容器，不是哪一行的标签。
                BlockWrite(kind: "ax_node", text: "消息", box: OCRBox(x: 0.3, y: 0, width: 0.7, height: 0.9),
                           privacy: verdict(axLevel), cloudCheck: "test", role: "AXTable"),
            ] + rows.map { row in
                BlockWrite(kind: "ax_node", text: "\(row.message.speaker)说:\(row.message.text)",
                           box: OCRBox(x: 0.3, y: row.y, width: 0.7, height: 0.06),
                           privacy: verdict(axLevel), cloudCheck: "test", role: "AXCell")
            } : nil,
            axState: withAccessibility ? "fresh" : "none"
        )]
    )
}

private let conversation: [(speaker: String, text: String)] = [
    ("小林", "周五晚上六点在车站东口见，可以吗"),
    ("我", "可以的，我订好位子之后把地址发给你"),
    ("小林", "好，那我下班直接过去，大概五点五十到"),
]

private func overview(
    _ store: AmaiDatabase, budget: OverviewBudget = .characters(1500),
    parameters: OverviewParameters = OverviewParameters(), as principal: AccessPrincipal = .owner
) async throws -> PerceptionOverview {
    try await store.perceptionOverview(from: at(0), to: at(120), budget: budget, as: principal, parameters: parameters).overview
}

@Suite struct OverviewElementLabelTests {
    // MARK: 规则

    @Test func theSmallestElementThatContainsTheLineIsItsLabel() {
        let lines = [line(1, "周五晚上六点见", y: 0.30)]
        let found = ElementLabels.labels(for: lines, among: [
            element(10, "消息", role: "AXTable", y: 0, height: 0.9),
            element(11, "小林说:周五晚上六点见", y: 0.28),
            element(12, "别的一格", y: 0.36),
        ])
        #expect(found[1]?.id == 11)
    }

    @Test func containersLongTextsInputsAndUnrelatedElementsAreNotLabels() {
        let target = [line(1, "周五晚上六点见", y: 0.30)]
        // 高出这一行太多的元素（整个列表、网页、窗口），即使文字对得上。
        #expect(ElementLabels.labels(for: target, among: [element(10, "小林说:周五晚上六点见", y: 0, height: 0.9)]).isEmpty)
        // 多出的文字太长：是另一段更长的内容，不是这一行的标签。
        #expect(ElementLabels.labels(for: target, among: [
            element(11, "小林说:周五晚上六点见，另外上次说的那份材料我已经整理好了，等见面的时候一并带给你，你看一下有没有要补充的地方", y: 0.28),
        ]).isEmpty)
        // 输入框里的是草稿，由 DraftGeometry 处理。
        #expect(ElementLabels.labels(for: target, among: [element(12, "回复：周五晚上六点见", role: "AXTextArea", y: 0.28)]).isEmpty)
        // 文字对不上、与这一行完全相同（没有多出任何上下文）、不在这一行的位置上。
        #expect(ElementLabels.labels(for: target, among: [element(13, "小林说:周六中午见", y: 0.28)]).isEmpty)
        #expect(ElementLabels.labels(for: target, among: [element(14, "周五晚上六点见", y: 0.28)]).isEmpty)
        #expect(ElementLabels.labels(for: target, among: [element(15, "小林说:周五晚上六点见", y: 0.60)]).isEmpty)
        // 很短的一行碰巧出现在长得多的文字里（日历格里的数字）：多出的部分超过这一行的两倍，不算；短消息带上发言人仍然算。
        #expect(ElementLabels.labels(for: [line(3, "29", y: 0.30)], among: [element(17, "星期日,十一月 29,2026 not selected", y: 0.28)]).isEmpty)
        #expect(ElementLabels.labels(for: [line(4, "回家了", y: 0.30)], among: [element(18, "小林说:回家了", y: 0.28)])[4]?.id == 18)
        // 没有位置的行与元素对不上。
        let unplaced = ObservationBlock(id: 2, kind: "ocr_line", text: "周五晚上六点见", box: nil, confidence: nil, privacyLevel: nil, privacyBasis: nil)
        #expect(ElementLabels.labels(for: [unplaced], among: [element(16, "小林说:周五晚上六点见", y: 0.28)]).isEmpty)
    }

    @Test func comparisonIgnoresWhitespaceCaseAndWidthAndTiesAreDeterministic() {
        let lines = [line(1, "ＯＫ 明天见", y: 0.30)]
        // 同一格常常同时是单元格和按钮，文字与范围都一样：取标识小的。
        let found = ElementLabels.labels(for: lines, among: [
            element(21, "Lin , ok明天见 , 18:30", role: "AXButton", y: 0.28),
            element(20, "Lin , ok明天见 , 18:30", role: "AXGroup", y: 0.28),
        ])
        #expect(found[1]?.id == 20)
        // 范围更小的优先。
        let nested = ElementLabels.labels(for: lines, among: [
            element(30, "Lin , ok明天见 , 18:30", y: 0.26, height: 0.10),
            element(31, "Lin: ok明天见", y: 0.29, height: 0.04),
        ])
        #expect(nested[1]?.id == 31)
        #expect(ElementLabels.labels(for: lines, among: [element(40, "Lin , ok明天见 , 18:30", y: 0.28)], maxExtraScalars: 0).isEmpty)
    }

    // MARK: 概览

    /// 有辅助功能文字时摘录带发言人，引用的是那个辅助功能内容块；切分与新增内容的计数不变。
    @Test func excerptsCarryTheSpeakerWhenTheElementSaysSo() async throws {
        let store = try AmaiDatabase.inMemory()
        for step in 0..<6 {
            _ = try await store.write(chatCapture(Double(step) * 10, messages: Array(conversation.prefix(1 + step / 2))))
        }
        let labelled = try await overview(store)
        let texts = labelled.segments.flatMap(\.excerpts).map(\.text)
        #expect(texts.contains("小林说:周五晚上六点在车站东口见，可以吗"))
        #expect(texts.contains("我说:可以的，我订好位子之后把地址发给你"))
        #expect(!texts.contains("周五晚上六点在车站东口见，可以吗"))
        // 摘录引用的是带发言人的那个块：模型据此引用证据、读取它所在的感知数据。
        let excerpt = try #require(labelled.segments.flatMap(\.excerpts).first { $0.text.hasPrefix("小林说:周五") })
        let detail = try #require(try await store.observation(id: excerpt.observationId, as: .owner))
        #expect(detail.axBlocks.contains { $0.id == excerpt.blockId && $0.role == "AXCell" })

        var off = OverviewParameters()
        off.labelExtraScalars = 0
        let plain = try await overview(store, parameters: off)
        #expect(plain.segments.flatMap(\.excerpts).map(\.text).contains("周五晚上六点在车站东口见，可以吗"))
        #expect(plain.segments.count == labelled.segments.count)
        #expect(plain.segments.map(\.newBlockCount) == labelled.segments.map(\.newBlockCount))
        #expect(plain.segments.map(\.observationIds) == labelled.segments.map(\.observationIds))
    }

    /// 没有读到辅助功能内容的窗口，概览与之前完全相同。
    @Test func windowsWithoutAccessibilityTextAreUnchanged() async throws {
        let store = try AmaiDatabase.inMemory()
        for step in 0..<6 {
            _ = try await store.write(chatCapture(Double(step) * 10, messages: Array(conversation.prefix(1 + step / 2)), withAccessibility: false))
        }
        var off = OverviewParameters()
        off.labelExtraScalars = 0
        #expect(try await overview(store) == overview(store, parameters: off))
    }

    /// 标签受它自己的隐私等级约束：看不到那个辅助功能块的主体，得到的是它看得到的识别行，不是标签。
    @Test func aLabelTheReaderCannotSeeIsNotShown() async throws {
        let store = try AmaiDatabase.inMemory()
        let principal = AccessPrincipal.external("claude")
        try await store.setGrant(principal: principal, scope: .observation, maxLevel: .personal)
        for step in 0..<6 {
            _ = try await store.write(chatCapture(Double(step) * 10, messages: Array(conversation.prefix(1 + step / 2)), axLevel: .sensitive))
        }
        let owner = try await overview(store)
        #expect(owner.rendered().contains("小林说:"))
        let external = try await overview(store, as: principal)
        #expect(!external.rendered().contains("小林说:"))
        #expect(external.segments.flatMap(\.excerpts).map(\.text).contains("周五晚上六点在车站东口见，可以吗"))
    }

    /// 标签比识别行长，开销按标签算：任何预算下都不超。
    @Test func labelsAreChargedToTheBudget() async throws {
        let store = try AmaiDatabase.inMemory()
        var t = 0.0
        while t < 120 {
            let messages = (0..<8).map { index in
                (speaker: "项目组的小林", text: "第 \(Int(t)) 轮第 \(index) 条：明天下午 3 点前把评审意见发到群里")
            }
            _ = try await store.write(chatCapture(t, messages: messages))
            t += 10
        }
        for budget in [OverviewBudget.characters(800), .characters(1500), .characters(6000), .tokens(400), .tokens(1500)] {
            let result = try await overview(store, budget: budget)
            #expect(budget.cost(of: result.rendered()) <= budget.limit, "\(budget)")
            #expect(result.segments.flatMap(\.excerpts).contains { $0.text.hasPrefix("项目组的小林说:") }, "\(budget)")
        }
    }
}
