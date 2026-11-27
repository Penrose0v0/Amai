import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiBridge

/// 辅助功能内容块的结构信息（角色、焦点）与采集时的键盘时间：脱敏路径、存储、按访问主体读取（E12）。
@Suite struct AccessibilityStructureTests {
    static let window = CGRect(x: 100, y: 100, width: 800, height: 600)

    static func node(_ role: String, _ value: String?, y: CGFloat, h: CGFloat = 30, focused: Bool = false) -> AXNode {
        AXNode(role: role, value: value, frame: CGRect(x: 120, y: 100 + y, width: 600, height: h), depth: 2, isFocused: focused)
    }

    static func surface(_ nodes: [AXNode], title: String = "对话") -> CapturedSurface {
        CapturedSurface(
            id: UUID(), scope: .window, displayId: 1, windowId: 7, appName: "Chat", bundleId: "example.chat", windowTitle: title,
            isFocused: true, text: .fresh(OCRResult(lines: [OCRLine(text: "可见的一行", confidence: 0.9, box: OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.03))])),
            window: WindowSurface(pid: 9, frame: window, visibleRegion: [window], visibleFraction: 1, imageCoverage: window),
            accessibility: .fresh(AXSnapshot(nodes: [AXNode(role: "AXWindow", title: title, frame: window, depth: 0)] + nodes))
        )
    }

    @Test("roles go onto the blocks and the focused node is located by its block position")
    func rolesAndFocus() throws {
        let redacted = try #require(ObservationBridge.redact(AXSnapshot(nodes: [
            Self.node("AXStaticText", "王芳：下周三能来吗？", y: 50),
            Self.node("AXGroup", nil, y: 90),
            Self.node("AXTextArea", "周三下午可以", y: 520, focused: true),
        ]), windowFrame: Self.window, with: RuleTextRedactor()))
        #expect(redacted.blocks.map(\.role) == ["AXStaticText", "AXTextArea"])
        #expect(redacted.focus == AXFocusWrite(role: "AXTextArea", blockOrdinal: 1))

        // 焦点在一个没有文字的输入框上（刚发出、已清空）：只有角色。
        let empty = try #require(ObservationBridge.redact(AXSnapshot(nodes: [
            Self.node("AXStaticText", "周三下午可以", y: 50),
            Self.node("AXTextArea", nil, y: 520, focused: true),
        ]), windowFrame: Self.window, with: RuleTextRedactor()))
        #expect(empty.focus == AXFocusWrite(role: "AXTextArea", blockOrdinal: nil))

        // 只有在整段里才认得出的密钥：块与节点对不上，块不带位置与角色，焦点只留角色。
        let body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj"
        let split = try #require(ObservationBridge.redact(AXSnapshot(nodes: [
            Self.node("AXStaticText", "-----BEGIN RSA PRIVATE KEY-----", y: 10),
            Self.node("AXStaticText", body, y: 40),
            Self.node("AXStaticText", "-----END RSA PRIVATE KEY-----", y: 70),
            Self.node("AXTextArea", "草稿", y: 520, focused: true),
        ]), windowFrame: Self.window, with: RuleTextRedactor()))
        #expect(split.blocks.allSatisfy { $0.role == nil && $0.box == nil })
        #expect(split.focus == AXFocusWrite(role: "AXTextArea", blockOrdinal: nil))
    }

    @Test("a focused block cut off by the storage limit is not pointed at")
    func focusBeyondTheLimit() throws {
        let filler = (0..<ObservationBridge.maxAXBlocks).map { Self.node("AXStaticText", "行 \($0)", y: CGFloat($0 % 500)) }
        let redacted = try #require(ObservationBridge.redact(
            AXSnapshot(nodes: filler + [Self.node("AXTextArea", "草稿", y: 520, focused: true)]),
            windowFrame: Self.window, with: RuleTextRedactor()
        ))
        #expect(redacted.truncated)
        #expect(redacted.focus == AXFocusWrite(role: "AXTextArea", blockOrdinal: nil))
    }

    @Test("structure, focus and keyboard time are stored and read back; focus never points at hidden content")
    func storedAndRead() async throws {
        let store = try AmaiDatabase.inMemory()
        let bridge = ObservationBridge(store: store, origin: "test")
        let time = Date(timeIntervalSince1970: 1_792_378_800)
        let surface = Self.surface([
            Self.node("AXStaticText", "王芳：下周三能来吗？", y: 50),
            Self.node("AXTextArea", "我下周可能要请假", y: 520, focused: true),
        ])
        try await bridge.ingest(CaptureBatch(
            id: CaptureBatch.makeId(at: time), wallTime: time, monoTime: 1, trigger: CaptureTrigger(.typingPause),
            idleSeconds: 1.5, surfaces: [surface], keyIdleSeconds: 1.5
        ))
        let detail = try #require(try await store.observation(id: surface.id.uuidString, as: .onDevice("test")))
        #expect(detail.keyIdleSeconds == 1.5 && detail.idleSeconds == 1.5)
        #expect(detail.axBlocks.map(\.role) == ["AXWindow", "AXStaticText", "AXTextArea"])
        #expect(detail.axBlocks.map(\.isEditable) == [false, false, true])
        #expect(detail.blocks.allSatisfy { $0.role == nil })
        let draft = try #require(detail.axBlocks.last)
        #expect(detail.axFocus == ObservationFocus(role: "AXTextArea", blockId: draft.id, isEmpty: false))

        // 同一段文字、同一个位置，换了角色是另一个块（角色对引用这个块的每一条感知数据都成立）。
        let later = time.addingTimeInterval(60)
        let sent = Self.surface([
            Self.node("AXStaticText", "王芳：下周三能来吗？", y: 50),
            Self.node("AXStaticText", "我下周可能要请假", y: 520),
            Self.node("AXTextArea", nil, y: 520, focused: true),
        ])
        try await bridge.ingest(CaptureBatch(
            id: CaptureBatch.makeId(at: later), wallTime: later, monoTime: 2, trigger: CaptureTrigger(.timer), surfaces: [sent]
        ))
        let after = try #require(try await store.observation(id: sent.id.uuidString, as: .owner))
        let moved = try #require(after.axBlocks.last)
        #expect(moved.role == "AXStaticText" && moved.id != draft.id && moved.text == draft.text)
        #expect(after.axFocus == ObservationFocus(role: "AXTextArea", blockId: nil, isEmpty: true))
        #expect(after.keyIdleSeconds == nil)

        // 焦点所在的块对这个主体不可见：给出角色（不含内容），不给标识，也不说它是空的。
        try await store.setBlockPrivacy(ids: [draft.id], level: .cloudProhibited, basis: .user)
        let hidden = try #require(try await store.observation(id: surface.id.uuidString, as: .onDevice("test")))
        #expect(!hidden.axBlocks.contains { $0.id == draft.id })
        #expect(hidden.axFocus == ObservationFocus(role: "AXTextArea", blockId: nil, isEmpty: false))
    }
}
