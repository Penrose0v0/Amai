import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation
import Testing
@testable import AmaiMemoryAgent

/// `get_observation` 里与归属有关的标记：输入框（草稿）、编辑区、焦点、前台窗口、最近输入的时间（E12）。
@Suite struct AttributionMarksTests {
    static func verdict(_ level: PrivacyLevel?) -> PrivacyVerdict? { level.map { PrivacyVerdict(level: $0, basis: .auto(version: "test")) } }

    static func block(_ text: String, _ box: OCRBox, role: String? = nil, level: PrivacyLevel? = .personal) -> BlockWrite {
        BlockWrite(kind: role == nil ? "ocr_line" : "ax_node", text: text, box: box, privacy: verdict(level), cloudCheck: "test", role: role)
    }

    static let composer = OCRBox(x: 0.05, y: 0.88, width: 0.82, height: 0.07)

    /// 一个聊天窗口：一条消息、输入框里的草稿（焦点）、发送按钮。
    static func seed(
        _ store: AmaiDatabase, id: String, focused: Bool = true, keyIdle: Double? = 1.5, draftLevel: PrivacyLevel? = .personal,
        draftBox: OCRBox = composer, ax: Bool = true
    ) async throws {
        let ocr = [
            block("王芳：下周三能来吗？", OCRBox(x: 0.06, y: 0.2, width: 0.3, height: 0.03)),
            block("我下周可能要请假", OCRBox(x: 0.07, y: 0.9, width: 0.3, height: 0.03)),
        ]
        let axBlocks = [
            block("王芳：下周三能来吗？", OCRBox(x: 0.06, y: 0.2, width: 0.3, height: 0.03), role: "AXStaticText"),
            block("我下周可能要请假", draftBox, role: "AXTextArea", level: draftLevel),
            block("发送", OCRBox(x: 0.89, y: 0.89, width: 0.06, height: 0.05), role: "AXButton"),
        ]
        _ = try await store.write(CaptureWrite(
            id: "c-\(id)", wallTime: Fixture.at(10), monoTime: 1, triggerKind: "typingPause", idleSeconds: 1.5, origin: "test",
            observations: [ObservationWrite(
                id: id, scope: "window", displayId: 1, windowId: 3,
                context: ContextWrite(appName: "Chat", bundleId: "example.chat", windowTitle: "王芳",
                                      appPrivacy: verdict(.personal), titlePrivacy: verdict(.personal), cloudCheck: "test"),
                isFocused: focused, blocks: ocr, ocrState: "fresh", redactionVersion: 1,
                axBlocks: ax ? axBlocks : nil, axState: ax ? "fresh" : "none",
                axFocus: ax ? AXFocusWrite(role: "AXTextArea", blockOrdinal: 1) : nil
            )],
            keyIdleSeconds: keyIdle
        ))
    }

    @Test func draftsInInputBoxesAreMarkedAndTheFocusIsNamed() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Self.seed(store, id: "o1")
        let session = try await Session(store, cloud: true)
        let text = await session.call("get_observation", ["id": "o1"]).text
        let detail = try #require(try await store.observation(id: "o1", as: .owner))
        let draft = try #require(detail.axBlocks.first { $0.role == "AXTextArea" })
        #expect(text.contains("窗口：王芳（前台窗口）"))
        #expect(text.contains("最近输入：键盘 1 秒前，键鼠 1 秒前"))
        #expect(text.contains("焦点：输入框 [b:\(draft.id)]"))
        #expect(text.contains("[b:\(draft.id)] 〔AX·输入框·焦点〕我下周可能要请假"))
        // 识别出的同一段字落在输入框里：同样标出来；输入框外的行不标。
        #expect(text.contains("〔输入框〕我下周可能要请假"))
        #expect(text.contains("〕王芳：下周三能来吗？") && !text.contains("〔输入框〕王芳"))
        #expect(text.contains("〔AX〕发送"))
        #expect(text.contains("草稿"))
    }

    /// 概览与 `get_observation` 用同一份规则（`DraftGeometry`）：输入框里的草稿在概览里也标 〔输入框〕，输入框外的行不标。
    @Test func overviewMarksTheSameDraftsAsGetObservation() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Self.seed(store, id: "o1")
        let overview = try await store.perceptionOverview(
            from: Fixture.at(0), to: Fixture.at(30), budget: .characters(6000), as: .owner
        )
        let excerpts = overview.segments.flatMap(\.allExcerpts)
        #expect(!excerpts.isEmpty)
        for excerpt in excerpts {
            #expect(excerpt.isDraft == excerpt.text.contains("我下周可能要请假"), "\(excerpt.text)")
        }
        let rendered = overview.rendered(timeZone: Fixture.utc)
        #expect(!rendered.contains("〔输入框〕王芳"))
    }

    @Test func largeEditableAreasAreNotInputBoxes() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Self.seed(store, id: "t1", draftBox: OCRBox(x: 0.01, y: 0.04, width: 0.98, height: 0.94))
        let session = try await Session(store, cloud: true)
        let text = await session.call("get_observation", ["id": "t1"]).text
        #expect(text.contains("〔AX·编辑区·焦点〕我下周可能要请假"))
        #expect(text.contains("焦点：编辑区"))
        // 编辑区（终端缓冲区、文档）里识别出的行不标成输入框。
        #expect(!text.contains("〔输入框〕我下周"))
    }

    @Test func backgroundWindowsHaveNoFocusAndHiddenDraftsAreNotPointedAt() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Self.seed(store, id: "bg", focused: false, keyIdle: 600)
        let session = try await Session(store, cloud: true)
        let background = await session.call("get_observation", ["id": "bg"]).text
        #expect(background.contains("（后台窗口）") && !background.contains("焦点："))
        #expect(!background.contains("输入框·焦点〕"))
        #expect(background.contains("最近输入：键盘 10 分钟前"))
        // 内容块按上下文去重：另开一个库，让输入框里的那一块是 L4。
        let other = try AmaiDatabase.inMemory()
        try await Self.seed(other, id: "l4", draftLevel: .cloudProhibited)
        let hidden = await (try await Session(other, cloud: true)).call("get_observation", ["id": "l4"]).text
        #expect(hidden.contains("焦点：输入框") && !hidden.contains("焦点：输入框 [b:") && !hidden.contains("（空）"))
        #expect(!hidden.contains("〔AX·输入框"))
    }

    @Test func recognitionOnlyDataGetsNoStructureMarks() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Self.seed(store, id: "ocr", keyIdle: nil, ax: false)
        let session = try await Session(store, cloud: true)
        let text = await session.call("get_observation", ["id": "ocr"]).text
        #expect(text.contains("最近输入：键鼠 1 秒前") && !text.contains("键盘"))
        #expect(!text.contains("〔") && !text.contains("焦点") && !text.contains("草稿"))
    }

    @Test func longTermMemoriesCannotCiteDrafts() async throws {
        let store = try AmaiDatabase.inMemory()
        try await Self.seed(store, id: "o1")
        try await Self.seed(store, id: "big", draftBox: OCRBox(x: 0.01, y: 0.04, width: 0.98, height: 0.94))
        let session = try await Session(store, cloud: true)
        _ = await session.call("get_observation", ["id": "o1"])
        let detail = try #require(try await store.observation(id: "o1", as: .owner))
        let axDraft = try #require(detail.axBlocks.first { $0.role == "AXTextArea" }).id
        let ocrDraft = try #require(detail.blocks.first { $0.text == "我下周可能要请假" }).id
        let message = try #require(detail.blocks.first { $0.text.hasPrefix("王芳") }).id
        for draft in [axDraft, ocrDraft] {
            // 草稿之外再引用别的内容（这里是对方的提问）也不行：别的证据只是上下文。
            try await session.expectRejected(await session.call("create_memory", [
                "category": "goals", "section": "计划", "text": "用户下周要请假", "privacy_level": 1, "evidence": ["b:\(message)", "b:\(draft)"],
            ]), "evidence_draft")
        }
        // 活动记录可以提到草稿。
        try await session.expectAccepted(await session.call("upsert_activity", [
            "start": Fixture.time(9), "end": Fixture.time(11), "title": "回复王芳的评审邀请（写了草稿，没有发出）", "category": "communication",
            "privacy_level": 1, "evidence": ["b:\(axDraft)"],
        ]))
        try await session.expectAccepted(await session.call("create_memory", [
            "category": "social", "section": "约定", "text": "王芳邀请用户参加下周三的评审", "privacy_level": 1, "evidence": ["b:\(message)"],
        ]))
        // 大块编辑区（文档、终端）不是草稿：引用不受限制。
        _ = await session.call("get_observation", ["id": "big"])
        let document = try #require(try await store.observation(id: "big", as: .owner)?.axBlocks.first { $0.role == "AXTextArea" }).id
        try await session.expectAccepted(await session.call("create_memory", [
            "category": "goals", "section": "计划", "text": "用户在文档里写下了下周请假的打算", "privacy_level": 1, "evidence": ["b:\(document)"],
        ]))
    }
}

