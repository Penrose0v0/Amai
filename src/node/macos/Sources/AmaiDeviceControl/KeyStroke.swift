import CoreGraphics
import Foundation

/// 一次按键或组合键，如 "cmd+s"、"return"、"shift+tab"。
struct KeyStroke: Equatable, Sendable {
    enum Key: Equatable, Sendable {
        /// 位置固定的键（方向键、回车等）的虚拟键码。
        case code(UInt16)
        /// 字符键：在哪个键上由键盘布局决定。
        case character(Character)
    }

    var modifiers: CGEventFlags
    var key: Key

    /// 看不懂时为 nil。
    init?(_ text: String) {
        var parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        // "cmd++"、"+"：最后一个键就是加号。
        if parts.suffix(2) == ["", ""] {
            parts.removeLast(2)
            parts.append("+")
        }
        guard let last = parts.popLast(), !last.isEmpty else { return nil }
        var modifiers: CGEventFlags = []
        for part in parts {
            guard let modifier = Self.modifiers[part] else { return nil }
            modifiers.insert(modifier)
        }
        self.modifiers = modifiers
        if let code = Self.named[last.filter { $0 != "_" && $0 != "-" && $0 != " " }] {
            key = .code(code)
        } else if last.count == 1, let character = last.first {
            key = .character(character)
        } else {
            return nil
        }
    }

    private static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "meta": .maskCommand, "super": .maskCommand,
        "ctrl": .maskControl, "control": .maskControl,
        "alt": .maskAlternate, "option": .maskAlternate, "opt": .maskAlternate,
        "shift": .maskShift,
    ]

    static let returnKey: UInt16 = 36
    static let tabKey: UInt16 = 48

    private static let named: [String: UInt16] = [
        "return": returnKey, "enter": returnKey, "tab": tabKey, "space": 49, "escape": 53, "esc": 53,
        "delete": 51, "backspace": 51, "forwarddelete": 117, "del": 117,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "arrowleft": 123, "arrowright": 124, "arrowdown": 125, "arrowup": 126,
        "leftarrow": 123, "rightarrow": 124, "downarrow": 125, "uparrow": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    /// 修饰键自己的键码，按按下的次序。
    static let modifierKeys: [(flag: CGEventFlags, code: UInt16)] = [
        (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55),
    ]
}

/// 要输入的文字拆成的一步：一段文字，或一个键（换行与制表）。
enum TypingStep: Equatable, Sendable {
    case text(String)
    case key(UInt16)

    /// 一个事件里最多放这么多 UTF-16 单元，再长的会被系统截断。
    static let chunk = 20

    static func steps(for text: String) -> [TypingStep] {
        var steps: [TypingStep] = []
        var current = ""
        func flush() {
            if !current.isEmpty { steps.append(.text(current)) }
            current = ""
        }
        for character in text {
            switch character {
            case "\n", "\r\n", "\r": flush(); steps.append(.key(KeyStroke.returnKey))
            case "\t": flush(); steps.append(.key(KeyStroke.tabKey))
            default:
                // 不把一个字符（表情、带声调的字母）拆到两个事件里。
                if !current.isEmpty, current.utf16.count + character.utf16.count > chunk { flush() }
                current.append(character)
            }
        }
        flush()
        return steps
    }
}
