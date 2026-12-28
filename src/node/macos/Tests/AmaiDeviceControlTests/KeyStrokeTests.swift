@testable import AmaiDeviceControl
import Testing

@Suite("keys and typing")
struct KeyStrokeTests {
    @Test("combinations are understood", arguments: [
        ("return", KeyStroke.Key.code(36), 0), ("Cmd+S", .character("s"), 1), ("cmd + shift + 4", .character("4"), 2), ("shift+tab", .code(48), 1),
        ("ctrl+alt+Page_Down", .code(121), 2), ("command++", .character("+"), 1), ("+", .character("+"), 0), ("-", .character("-"), 0),
        ("option+arrow-left", .code(123), 1), ("meta+/", .character("/"), 1), ("F5", .code(96), 0),
    ])
    func parsing(_ text: String, key: KeyStroke.Key, modifiers: Int) throws {
        let stroke = try #require(KeyStroke(text))
        #expect(stroke.key == key)
        #expect(KeyStroke.modifierKeys.filter { stroke.modifiers.contains($0.flag) }.count == modifiers)
    }

    @Test("what is not a key is refused", arguments: ["", "cmd+", "cmd", "hyper+a", "cmd+save", "a+b", "++a", "cmd+s+shift"])
    func refused(_ text: String) {
        #expect(KeyStroke(text) == nil)
    }

    @Test("typing is split into short pieces; line breaks and tabs are keys")
    func typing() {
        #expect(TypingStep.steps(for: "") == [])
        #expect(TypingStep.steps(for: "a\tb\r\nc\n") == [.text("a"), .key(48), .text("b"), .key(36), .text("c"), .key(36)])
        #expect(TypingStep.steps(for: String(repeating: "x", count: 45)) == [
            .text(String(repeating: "x", count: 20)), .text(String(repeating: "x", count: 20)), .text(String(repeating: "x", count: 5)),
        ])
        // 一个表情有 11 个 UTF-16 单元：不拆开。
        let family = "👨‍👩‍👧‍👦"
        #expect(TypingStep.steps(for: family + family) == [.text(family), .text(family)])
    }

    @Test("characters are found on the keyboard, with shift when needed")
    @MainActor func layout() throws {
        // 用正在使用的 ASCII 布局：字母与数字在每种布局上都有，具体位置不作要求。
        let letter = try #require(InputSource.key(for: "a"))
        #expect(!letter.needsShift)
        let capital = try #require(InputSource.key(for: "A"))
        #expect(capital.needsShift && capital.code == letter.code)
        #expect(InputSource.key(for: "你") == nil)
    }
}
