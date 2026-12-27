import AmaiCore
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// 把点击、滚动与按键交给系统。真实实现是 `SystemInput`，测试用假的。
protocol InputPosting: Sendable {
    func click(at point: CGPoint, right: Bool, count: Int) async
    /// 单位是行，正数向下、向右。
    func scroll(at point: CGPoint, x: Int32, y: Int32) async
    /// 输入文字。每一步之前问一次 `mayContinue`，不能继续时停下并返回 false。
    func type(_ steps: [TypingStep], while mayContinue: @Sendable () async -> Bool) async -> Bool
    /// 键盘上没有这个键时返回 false。
    func press(_ stroke: KeyStroke) async -> Bool
}

/// 合成输入事件（需要辅助功能权限）。
///
/// 事件来自自己的状态源并写明修饰键：用户这时按着的键不会混进去。
struct SystemInput: InputPosting {
    /// 指针移到位置之后、按下之前，留给应用反应的时间（悬停效果、窗口归属）。
    private static let hover: Duration = .milliseconds(40)
    private static let hold: Duration = .milliseconds(25)
    private static let between: Duration = .milliseconds(60)
    /// 两段文字之间的间隔。再快，有的应用会丢字。
    private static let typing: Duration = .milliseconds(12)

    func click(at point: CGPoint, right: Bool, count: Int) async {
        await move(to: point)
        let (button, down, up): (CGMouseButton, CGEventType, CGEventType) =
            right ? (.right, .rightMouseDown, .rightMouseUp) : (.left, .leftMouseDown, .leftMouseUp)
        for number in 1...max(1, count) {
            for type in [down, up] {
                let event = CGEvent(mouseEventSource: Self.source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(number))
                event?.flags = []
                event?.post(tap: .cghidEventTap)
                await Self.pause(type == down ? Self.hold : Self.between)
            }
        }
    }

    func scroll(at point: CGPoint, x: Int32, y: Int32) async {
        await move(to: point)
        // 系统的正数是向上、向左。
        let event = CGEvent(scrollWheelEvent2Source: Self.source, units: .line, wheelCount: 2, wheel1: -y, wheel2: -x, wheel3: 0)
        event?.location = point
        event?.flags = []
        event?.post(tap: .cghidEventTap)
        await Self.pause(Self.between)
    }

    private func move(to point: CGPoint) async {
        CGEvent(mouseEventSource: Self.source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        await Self.pause(Self.hover)
    }

    func type(_ steps: [TypingStep], while mayContinue: @Sendable () async -> Bool) async -> Bool {
        let previous = await InputSource.useASCII()
        var finished = true
        for step in steps {
            guard await mayContinue() else {
                finished = false
                break
            }
            switch step {
            case .text(let text): Self.post(text)
            case .key(let code): Self.key(code, flags: [])
            }
            await Self.pause(Self.typing)
        }
        await InputSource.restore(previous)
        return finished
    }

    func press(_ stroke: KeyStroke) async -> Bool {
        var modifiers = stroke.modifiers
        let code: UInt16
        switch stroke.key {
        case .code(let fixed): code = fixed
        case .character(let character):
            guard let found = await InputSource.key(for: character) else { return false }
            code = found.code
            if found.needsShift { modifiers.insert(.maskShift) }
        }
        let previous = await InputSource.useASCII()
        // 修饰键本身也要有按下与松开：⌘Tab 这类快捷键看的是它们。
        var held: CGEventFlags = []
        for (flag, key) in KeyStroke.modifierKeys where modifiers.contains(flag) {
            held.insert(flag)
            Self.key(key, flags: held, only: true)
        }
        Self.key(code, flags: held)
        for (flag, key) in KeyStroke.modifierKeys.reversed() where modifiers.contains(flag) {
            held.remove(flag)
            Self.key(key, flags: held, only: false)
        }
        await InputSource.restore(previous)
        return true
    }

    // MARK: 事件

    private static var source: CGEventSource? { CGEventSource(stateID: .privateState) }

    /// 按下并松开一个键；`only` 只发其中一个（true 是按下）。
    private static func key(_ code: UInt16, flags: CGEventFlags, only down: Bool? = nil) {
        for isDown in [true, false] where down == nil || down == isDown {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
            // 方向键、功能键自带的标志由系统按键码填好，这里只加不减。
            event?.flags.formUnion(flags)
            event?.post(tap: .cghidEventTap)
        }
    }

    private static func post(_ text: String) {
        let units = Array(text.utf16)
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
            event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event?.flags = []
            event?.post(tap: .cghidEventTap)
        }
    }

    private static func pause(_ duration: Duration) async {
        // 取消也照样等完：按下之后必须松开，间隔很短。
        await Task.detached { _ = try? await Deadline.sleep(for: duration) }.value
    }
}

/// 输入法：合成的按键会先经过当前的输入法，中文、日文输入法会把它们当作拼写。输入期间换成 ASCII 键盘，之后换回来。
@MainActor
enum InputSource {
    /// 应用按顺序处理事件，换回来太早，最后几个字会落进输入法。
    private static let settle: Duration = .milliseconds(150)
    private static var replaced: TISInputSource?

    /// 当前是输入法时换成 ASCII 键盘。返回有没有换。
    static func useASCII() async -> Bool {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), !isPlainLayout(current),
              let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              TISSelectInputSource(ascii) == noErr
        else { return false }
        replaced = current
        _ = try? await Deadline.sleep(for: settle)
        return true
    }

    static func restore(_ switched: Bool) async {
        guard switched, let previous = replaced else { return }
        _ = try? await Deadline.sleep(for: settle)
        TISSelectInputSource(previous)
        replaced = nil
    }

    private static func isPlainLayout(_ source: TISInputSource) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return false }
        return CFEqual(Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue(), kTISTypeKeyboardLayout)
    }

    /// 一个字符在 ASCII 键盘布局的哪个键上，要不要按着 Shift。
    static func key(for character: Character) -> (code: UInt16, needsShift: Bool)? {
        guard let layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let wanted = String(character)
        for needsShift in [false, true] {
            let state = needsShift ? UInt32(shiftKey >> 8) & 0xFF : 0
            for code in UInt16(0)..<128 where translate(code, state: state, layout: data) == wanted { return (code, needsShift) }
        }
        return nil
    }

    private static func translate(_ code: UInt16, state: UInt32, layout: Data) -> String? {
        layout.withUnsafeBytes { bytes -> String? in
            guard let keyboard = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var dead: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                keyboard, code, UInt16(kUCKeyActionDown), state, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &dead, characters.count, &length, &characters
            )
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }
}
