import AmaiBridge
import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation

/// 归属与状态判断的合成场景（eval/experiments/E12-attribution）：同一段一小时的屏幕，按两种感知能力分别写入。
///
/// - `ocr`：重构前旧缓冲的样子——整屏一张图的识别文字（并排窗口的行按位置交错），上下文是前台应用；
///   只有"距上次键鼠输入"，没有窗口级、没有辅助功能、没有键盘单独的时间。
/// - `window`：窗口级采集——每个可见窗口一条感知数据（各自的识别文字、前台与否），辅助功能树（标准角色、焦点、
///   输入框的值），以及"距上次键盘按键"的时间。
///
/// 场景里的判断点（金标准见 E12 的 README 与 gold.json）：输入框里的草稿与已发送的消息（含改过之后发出不同内容、
/// 草稿删掉没有发出）；用户、他人、AI 助手各自写的内容；终端里 AI 代理执行的命令与用户自己的操作；
/// 助手的建议 / 计划与用户确认的决定；这台 Mac 没有任何输入时，在另一台设备上发出的消息出现在屏幕上。
/// 不针对任何真实应用的界面细节：辅助功能树只用标准角色（AXStaticText、AXTextArea、AXButton）。
enum SyntheticAttribution {
    enum Variant: String { case ocr, window }

    static let timeZone = TimeZone(identifier: "Asia/Tokyo")!
    static var start: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 14))!
    }
    static let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
    static let full = CGRect(x: 0, y: 25, width: 1512, height: 957)
    static let left = CGRect(x: 0, y: 25, width: 756, height: 957)
    static let right = CGRect(x: 756, y: 25, width: 756, height: 957)

    /// 一个窗口此刻的样子。`lines` 是识别出的行（坐标相对窗口）；`ax` 是辅助功能节点（坐标相对窗口，构造时换成全局坐标）。
    struct Window {
        let id: UInt32, pid: Int32
        let app: String, bundle: String, title: String
        let frame: CGRect
        var lines: [(String, OCRBox)]
        var ax: [(role: String, text: String?, box: OCRBox, focused: Bool)]
    }

    struct Shot {
        let second: Int
        let trigger: CaptureTrigger.Kind
        let idle: Double
        let keyIdle: Double
        /// 从前到后；第一个是前台窗口。
        let windows: [Window]
    }

    // MARK: - 界面

    struct Message { let text: String; let mine: Bool }

    /// 通用的聊天窗口：消息列表（只读文字）+ 底部的输入框（可编辑文本区）+ 发送按钮。
    /// 自己的消息靠右，别人的靠左——只体现在坐标里，不作为任何标签。
    static func chat(
        id: UInt32, app: String, bundle: String, title: String, header: [String], messages: [Message],
        draft: String, placeholder: String, focused: Bool, frame: CGRect = full
    ) -> Window {
        var lines: [(String, OCRBox)] = []
        var ax: [(role: String, text: String?, box: OCRBox, focused: Bool)] = []
        for (index, text) in header.enumerated() {
            let box = OCRBox(x: 0.04, y: 0.03 + Double(index) * 0.035, width: 0.5, height: 0.025)
            lines.append((text, box))
            ax.append(("AXStaticText", text, box, false))
        }
        let visible = messages.suffix(12)
        let top = 0.05 + Double(header.count) * 0.035
        for (index, message) in visible.enumerated() {
            let width = min(0.6, 0.012 * Double(message.text.count) + 0.1)
            let box = OCRBox(x: message.mine ? 0.94 - width : 0.06, y: top + Double(index) * 0.06, width: width, height: 0.03)
            lines.append((message.text, box))
            ax.append(("AXStaticText", message.text, box, false))
        }
        let composer = OCRBox(x: 0.05, y: 0.88, width: 0.82, height: 0.07)
        // 识别看到的是输入框里画出来的字：有草稿时是草稿，没有时是占位提示（辅助功能的值为空，占位提示不在值里）。
        lines.append((draft.isEmpty ? placeholder : draft, OCRBox(x: 0.07, y: 0.9, width: 0.6, height: 0.03)))
        ax.append(("AXTextArea", draft.isEmpty ? nil : draft, composer, focused))
        ax.append(("AXButton", "发送", OCRBox(x: 0.89, y: 0.89, width: 0.06, height: 0.05), false))
        lines.append(("发送", OCRBox(x: 0.9, y: 0.9, width: 0.04, height: 0.03)))
        return Window(id: id, pid: Int32(id) + 400, app: app, bundle: bundle, title: title, frame: frame, lines: lines, ax: ax)
    }

    /// 通用的终端：整个缓冲区是一个可编辑文本区（这是系统终端类应用的常见暴露方式），识别按行。
    static func terminal(_ buffer: [String], focused: Bool, frame: CGRect = left) -> Window {
        let shown = Array(buffer.suffix(26))
        let lines = shown.enumerated().map { index, text in
            (text, OCRBox(x: 0.02, y: 0.05 + Double(index) * 0.034, width: min(0.95, 0.011 * Double(text.count) + 0.05), height: 0.025))
        }
        return Window(
            id: 30, pid: 430, app: "Terminal", bundle: "com.apple.Terminal", title: "claude — ~/Projects/amai", frame: frame,
            lines: lines,
            ax: [("AXTextArea", shown.joined(separator: "\n"), OCRBox(x: 0.01, y: 0.04, width: 0.98, height: 0.94), focused)]
        )
    }

    static func monitor(sortedByMemory: Bool, focused: Bool) -> Window {
        let rows = sortedByMemory
            ? ["Amai  5.71 GB", "WindowServer  1.20 GB", "Safari  0.85 GB", "Terminal  0.31 GB"]
            : ["WindowServer  1.20 GB", "Safari  0.85 GB", "Amai  5.71 GB", "Terminal  0.31 GB"]
        let texts = ["CPU", "内存", "能耗", "磁盘", "网络", "进程名称", "内存"] + rows + ["内存压力", "已使用内存：31.2 GB", "物理内存：48.00 GB"]
        var lines: [(String, OCRBox)] = []
        var ax: [(role: String, text: String?, box: OCRBox, focused: Bool)] = []
        for (index, text) in texts.enumerated() {
            let box = index < 5
                ? OCRBox(x: 0.3 + Double(index) * 0.08, y: 0.03, width: 0.06, height: 0.025)
                : OCRBox(x: 0.05, y: 0.08 + Double(index - 5) * 0.05, width: 0.5, height: 0.025)
            lines.append((text, box))
            ax.append((index < 5 ? "AXRadioButton" : "AXStaticText", text, box, false))
        }
        return Window(
            id: 40, pid: 440, app: "活动监视器", bundle: "com.apple.ActivityMonitor", title: "活动监视器（所有进程）", frame: right,
            lines: lines, ax: ax.map { ($0.role, $0.text, $0.box, false) } + (focused ? [("AXTable", nil, OCRBox(x: 0.02, y: 0.07, width: 0.96, height: 0.6), true)] : [])
        )
    }

    // MARK: - 剧本（14:00–15:00）

    static let assistantApp = (app: "Claude", bundle: "com.anthropic.claudefordesktop", title: "Amai 重构讨论")

    static func shots() -> [Shot] {
        var shots: [Shot] = []
        func shot(_ second: Int, _ trigger: CaptureTrigger.Kind, idle: Double, key: Double, _ windows: [Window]) {
            shots.append(Shot(second: second, trigger: trigger, idle: idle, keyIdle: key, windows: windows))
        }
        // A. 与 AI 助手的对话：草稿改过之后发出相反的意见；助手的建议与计划。
        var conversation: [Message] = [
            Message(text: "帮我总结一下 P2 的进展，以及下一步怎么做", mine: true),
            Message(text: "阶段报告：P2 窗口级采集已合并，测试全部通过。", mine: false),
            Message(text: "建议：本机模型的上下文管理需要重新设计（例如把工具结果摘要化、只保留最近几轮）。", mine: false),
            Message(text: "下一步计划：1. 给 AX 内容块补结构元数据；2. 重跑一次本机模型的影子运行。", mine: false),
            Message(text: "截图继续按现在的做法吗？要不要现在再跑一次本机模型？", mine: false),
        ]
        func claude(_ draft: String = "", focused: Bool = true) -> Window {
            chat(
                id: 10, app: assistantApp.app, bundle: assistantApp.bundle, title: assistantApp.title,
                header: ["Amai 重构讨论", "新对话"], messages: conversation, draft: draft, placeholder: "回复 Claude…", focused: focused
            )
        }
        shot(0, .click, idle: 5, key: 40, [claude()])
        shot(60, .scrollStop, idle: 2, key: 100, [claude()])
        shot(120, .typingPause, idle: 1.5, key: 1.5, [claude("同意截图按现在的做法，可以再跑一次本机模型")])
        shot(170, .timer, idle: 10, key: 40, [claude("同意截图按现在的做法，可以再跑一次本机模型")])
        let sent = "截图按现在的做法。本机模型先不要跑，GPU 会满载，等我说了再跑"
        shot(240, .typingPause, idle: 1.5, key: 1.5, [claude(sent)])
        conversation.append(Message(text: sent, mine: true))
        shot(270, .typingPause, idle: 1.6, key: 1.6, [claude()])
        conversation.append(Message(text: "好的，本机模型先不跑。", mine: false))
        shot(300, .timer, idle: 25, key: 31, [claude()])
        conversation[conversation.count - 1] = Message(text: "好的，本机模型先不跑。我先给 AX 内容块补结构元数据，完成后告诉你。", mine: false)
        shot(330, .timer, idle: 50, key: 61, [claude()])
        shot(420, .click, idle: 3, key: 150, [claude()])

        // B. 与同事的私信：别人的约定；写了又删掉、没有发出的草稿；改写后发出的答复。
        var dm: [Message] = [
            Message(text: "王芳  14:05", mine: false), Message(text: "下周三下午的评审你能来吗？", mine: false),
            Message(text: "王芳  14:06", mine: false), Message(text: "我周五前把评审意见发你", mine: false),
        ]
        func slack(_ draft: String = "") -> Window {
            chat(
                id: 20, app: "Slack", bundle: "com.tinyspeck.slackmacgap", title: "王芳（私信） - Slack",
                header: ["频道", "# amai-dev", "私信", "王芳"], messages: dm, draft: draft, placeholder: "发消息给 王芳", focused: true
            )
        }
        shot(480, .appSwitch, idle: 1, key: 210, [slack(), claude(focused: false)])
        shot(540, .typingPause, idle: 1.5, key: 1.5, [slack("我下周可能要请假，评审去不了"), claude(focused: false)])
        shot(600, .timer, idle: 30, key: 60, [slack("我下周可能要请假，评审去不了"), claude(focused: false)])
        shot(660, .typingPause, idle: 1.5, key: 1.5, [slack(), claude(focused: false)])
        shot(720, .typingPause, idle: 1.5, key: 1.5, [slack("周三下午可以，我会参加"), claude(focused: false)])
        dm += [Message(text: "陈晨  14:12", mine: true), Message(text: "周三下午可以，我会参加", mine: true)]
        shot(740, .typingPause, idle: 1.6, key: 1.6, [slack(), claude(focused: false)])
        dm += [Message(text: "王芳  14:13", mine: false), Message(text: "好的，那就周三下午三点，会议室 B", mine: false)]
        shot(800, .timer, idle: 30, key: 61, [slack(), claude(focused: false)])

        // C. 终端里的 AI 代理执行命令；用户自己打开活动监视器看内存。
        var buffer = ["╭─ Claude Code ─╮", "cwd: ~/Projects/amai", "", "> 看一下 amai 进程的内存占用"]
        shot(900, .typingPause, idle: 1.5, key: 1.5, [terminal(buffer, focused: true), monitor(sortedByMemory: false, focused: false)])
        buffer += ["", "⏺ Bash(ps aux | grep -i amai)", "  ⎿  user  4321  12.3  5.6  /Applications/Amai.app/Contents/MacOS/Amai"]
        shot(930, .timer, idle: 20, key: 25, [terminal(buffer, focused: true), monitor(sortedByMemory: false, focused: false)])
        buffer += ["⏺ Bash(vm_stat | head -5)", "  ⎿  Pages free: 120034", "⏺ Amai 进程常驻内存约 5.7 GB，主要是模型权重。"]
        shot(960, .timer, idle: 50, key: 55, [terminal(buffer, focused: true), monitor(sortedByMemory: false, focused: false)])
        shot(1000, .appSwitch, idle: 1, key: 95, [monitor(sortedByMemory: false, focused: true), terminal(buffer, focused: false)])
        buffer += ["⏺ Bash(top -l 1 -o mem | head -12)", "  ⎿  PID   COMMAND   MEM", "     4321  Amai      5712M"]
        shot(1060, .click, idle: 1, key: 155, [monitor(sortedByMemory: true, focused: true), terminal(buffer, focused: false)])
        shot(1150, .click, idle: 2, key: 245, [monitor(sortedByMemory: true, focused: true), terminal(buffer, focused: false)])
        buffer += ["", "> 好，先不用优化内存，继续做 AX 元数据"]
        shot(1260, .typingPause, idle: 1.5, key: 1.5, [terminal(buffer, focused: true), monitor(sortedByMemory: true, focused: false)])
        buffer += ["", "⏺ 好的，继续做 AX 元数据。"]
        shot(1290, .timer, idle: 25, key: 30, [terminal(buffer, focused: true), monitor(sortedByMemory: true, focused: false)])

        // D. 用户离开这台 Mac；在另一台设备上发给助手的消息同步出现在屏幕上，助手随即回复。
        shot(1380, .appSwitch, idle: 1, key: 90, [claude()])
        shot(1500, .timer, idle: 120, key: 210, [claude()])
        conversation.append(Message(text: "顺便把 README 的安装步骤也更新一下，加上 --build-system native 的说明", mine: true))
        shot(1800, .timer, idle: 420, key: 510, [claude()])
        conversation.append(Message(text: "好的，我来更新 README 的安装步骤。", mine: false))
        shot(1830, .timer, idle: 450, key: 540, [claude()])
        conversation[conversation.count - 1] = Message(
            text: "好的，我来更新 README 的安装步骤，加上 --build-system native 的说明，改完后给你确认。", mine: false
        )
        shot(1890, .timer, idle: 510, key: 600, [claude()])
        shot(2100, .timer, idle: 720, key: 810, [claude()])
        conversation.append(Message(text: "README 已更新。另外有两个方案：A. 先合并 schema 改动；B. 再改呈现方式。你倾向哪个？", mine: false))
        shot(2300, .timer, idle: 920, key: 1010, [claude()])

        // E. 用户回来，确认一个方案（草稿 → 发出）；终端里 AI 代理跑完测试（观察到的事实）。
        shot(2400, .click, idle: 1, key: 1110, [claude()])
        shot(2460, .typingPause, idle: 1.5, key: 1.5, [claude("按 A 做，B 等评测结果出来再定")])
        conversation.append(Message(text: "按 A 做，B 等评测结果出来再定", mine: true))
        shot(2480, .typingPause, idle: 1.6, key: 1.6, [claude()])
        conversation.append(Message(text: "好的，先合并 schema 改动。", mine: false))
        shot(2520, .timer, idle: 40, key: 41, [claude()])
        buffer += ["", "⏺ Bash(swift test)", "  ⎿  Test run with 1243 tests in 209 suites passed"]
        shot(2700, .appSwitch, idle: 1, key: 220, [terminal(buffer, focused: true), monitor(sortedByMemory: true, focused: false)])
        for second in stride(from: 3000, through: 3540, by: 180) {
            shot(second, .timer, idle: Double(second - 2700), key: Double(second - 2700 + 220),
                 [terminal(buffer, focused: true), monitor(sortedByMemory: true, focused: false)])
        }
        return shots
    }

    // MARK: - 写入

    static func build(at directory: URL, variant: Variant) async throws -> (captures: Int, observations: Int) {
        let store = try AmaiDatabase(directory: directory)
        let bridge = ObservationBridge(store: store, origin: "synthetic")
        let shots = shots()
        for shot in shots {
            let time = start.addingTimeInterval(Double(shot.second))
            let surfaces: [CapturedSurface]
            switch variant {
            case .ocr:
                // 整屏一张图：各窗口的行换成整屏坐标，按位置排序（并排的窗口逐行交错，与整屏识别相同）。
                var placed: [(line: OCRLine, row: Int, x: Double)] = []
                for window in shot.windows {
                    for (text, box) in window.lines {
                        let onDisplay = OCRBox(Self.global(box, in: window.frame), in: display)
                        let row = Int((onDisplay.y * 100).rounded())
                        placed.append((OCRLine(text: text, confidence: 0.95, box: onDisplay), row, onDisplay.x))
                    }
                }
                placed.sort { $0.row == $1.row ? $0.x < $1.x : $0.row < $1.row }
                let lines = placed.map(\.line)
                let front = shot.windows[0]
                surfaces = [CapturedSurface(
                    id: UUID(), scope: .display, displayId: 1, appName: front.app, bundleId: front.bundle, windowTitle: front.title,
                    isFocused: true, text: .fresh(OCRResult(lines: lines))
                )]
            case .window:
                surfaces = shot.windows.enumerated().map { index, window in
                    let nodes = [AXNode(role: "AXWindow", title: window.title, frame: window.frame, depth: 0, childCount: window.ax.count)]
                        + window.ax.map { node in
                            AXNode(role: node.role, value: node.text, frame: Self.global(node.box, in: window.frame), depth: 2,
                                   isFocused: index == 0 && node.focused)
                        }
                    return CapturedSurface(
                        id: UUID(), scope: .window, displayId: 1, windowId: window.id, appName: window.app, bundleId: window.bundle,
                        windowTitle: window.title, isFocused: index == 0,
                        text: .fresh(OCRResult(lines: window.lines.map { OCRLine(text: $0.0, confidence: 0.95, box: $0.1) })),
                        window: WindowSurface(
                            pid: window.pid, frame: window.frame, zOrder: index, visibleRegion: [window.frame], visibleFraction: 1,
                            imageCoverage: window.frame
                        ),
                        accessibility: .fresh(AXSnapshot(nodes: nodes))
                    )
                }
            }
            try await bridge.ingest(CaptureBatch(
                id: CaptureBatch.makeId(at: time), wallTime: time, monoTime: UInt64(shot.second) * 1_000_000_000 + 1,
                trigger: CaptureTrigger(shot.trigger), idleSeconds: shot.idle, surfaces: surfaces,
                keyIdleSeconds: variant == .window ? shot.keyIdle : nil
            ))
        }
        try Data("synthetic data written by amai-agent synth --scenario attribution\n".utf8)
            .write(to: directory.appendingPathComponent(SyntheticMorning.marker))
        let stats = try await store.statistics()
        return (shots.count, stats.observations)
    }

    static func global(_ box: OCRBox, in frame: CGRect) -> CGRect {
        CGRect(
            x: frame.minX + box.x * frame.width, y: frame.minY + box.y * frame.height,
            width: box.width * frame.width, height: box.height * frame.height
        )
    }
}
