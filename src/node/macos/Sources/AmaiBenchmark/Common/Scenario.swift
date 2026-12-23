import CoreGraphics
import CryptoKit
import Foundation

// 共享场景（docs/benchmark.md §4）：一段脚本化的桌面活动，加上带稳定 ID 的事实。
//
// 场景描述的是"世界里发生了什么"：哪些窗口在哪块屏幕上、什么时候显示了哪一行文字、谁在输入、什么时候切换。
// 每个阶段的 Ground Truth 都从同一份场景推出来，而不是各写一份：
//   - 采集 / 入库：事实的"来源行"（`Line.fact`）在某个时刻出现在某个窗口里 —— 按构造已知；
//   - 活动 / 记忆 / 问答：事实的 `match`（要点组）+ 归属与状态 + 期望（`expect`）—— 场景作者的判断，标为"作者标注"。

/// 结构化的要点匹配：`all` 里每一组至少命中一个写法；`none` 里任何一组命中即不成立。
/// 比较前去掉空白、统一全半角与大小写。它只回答"这段文字是否表达了这些要点"，归属与状态由另外的约束判断。
public struct MatchRule: Codable, Sendable, Equatable {
    public var all: [[String]]
    public var none: [[String]]?

    public init(all: [[String]], none: [[String]]? = nil) {
        self.all = all
        self.none = none
    }

    public static func fold(_ text: String) -> String {
        String(text.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }.map(Character.init))
    }

    public func matches(_ text: String) -> Bool {
        let folded = Self.fold(text)
        func hit(_ group: [String]) -> Bool { group.contains { !Self.fold($0).isEmpty && folded.contains(Self.fold($0)) } }
        guard !all.isEmpty, all.allSatisfy(hit) else { return false }
        return !(none ?? []).contains(where: hit)
    }

    /// 只看 `all`（用来判断"内容出现了，但被 `none` 排除"）。
    public func matchesContent(_ text: String) -> Bool {
        let folded = Self.fold(text)
        return !all.isEmpty && all.allSatisfy { $0.contains { !Self.fold($0).isEmpty && folded.contains(Self.fold($0)) } }
    }
}

public struct Scenario: Codable, Sendable {
    public struct Display: Codable, Sendable, Equatable {
        public var id: UInt32
        public var width: Double
        public var height: Double
        /// 全局坐标里的左上角 x（多块屏幕从左到右排）。
        public var x: Double?
    }

    public struct Window: Codable, Sendable, Equatable {
        /// 场景内的稳定名字（`wechat-lin`）。
        public var id: String
        public var app: String
        public var bundleId: String
        public var title: String
        public var display: UInt32?
        /// 显示器内的位置 `[x, y, 宽, 高]`（点，原点左上）。
        public var frame: [Double]
        /// 这个窗口属于哪段会话、哪个人、哪个项目（归属的 Ground Truth）。
        public var conversation: String?
        public var person: String?
        public var project: String?
        /// 有没有底部的输入框（聊天、助手类窗口）。
        public var composer: Bool?
        /// 内容超过窗口高度时显示哪一段：`tail`（聊天、终端：最新的在下面）或 `top`（文档）。默认 `tail`。
        public var scroll: String?
        /// 这个应用不暴露辅助功能文字（只能靠识别）。
        public var noAccessibility: Bool?
        /// 读一次辅助功能树的耗时（毫秒）：用来模拟树很大、读得慢的应用。
        public var axMilliseconds: Int?
        /// 字号（点）。默认 14。
        public var fontSize: Double?
        public var dark: Bool?
        /// 按隐私策略应当被排除的窗口（密码管理器、无痕浏览）：里面的内容不应被采集。这是期望，不是开关。
        public var excluded: Bool?
        /// 窗口所在的层。普通窗口是 0；通知横幅、浮动面板在更高的层：画在最上面，不会成为焦点窗口。
        public var layer: Int?
    }

    public struct Line: Codable, Sendable, Equatable {
        public var text: String
        /// 这一行是哪个事实的来源行。
        public var fact: String?
        /// 说话的人（聊天消息）：辅助功能里以"某人说:…"的形式暴露。
        public var speaker: String?
        /// 这一行含有哪个标记（`Scenario.canaries` 的键）：不应出现在任何持久化的产物里。
        public var canary: String?
        /// 只在辅助功能树里有（屏幕上不画）。用来构造树比画面大得多的窗口。
        public var axOnly: Bool?

        public init(_ text: String, fact: String? = nil, speaker: String? = nil, canary: String? = nil, axOnly: Bool? = nil) {
            self.text = text
            self.fact = fact
            self.speaker = speaker
            self.canary = canary
            self.axOnly = axOnly
        }
    }

    public struct Event: Codable, Sendable, Equatable {
        /// 多天的场景：第几天（从 0 开始）。
        public var day: Int?
        /// "HH:mm:ss" 或 "HH:mm:ss.S"。
        public var at: String
        /// show / hide / focus / set / append / draft / send / clear / key / click / scroll /
        /// idle / active / secureInput / secureInputEnd / pause / resume / lock / unlock
        public var type: String
        public var window: String?
        public var lines: [Line]?
        /// draft：输入框里现在的文字。send：发出的文字（省略时发出输入框里的）。
        public var text: String?
        /// send：发出的这条消息是哪个事实的来源行。draft：草稿是哪个事实的来源行。
        public var fact: String?
        public var speaker: String?
        /// key / scroll：持续到什么时候（每 150 ms 一次输入）。
        public var until: String?

        public init(day: Int? = nil, at: String, type: String, window: String? = nil, lines: [Line]? = nil, text: String? = nil,
                    fact: String? = nil, speaker: String? = nil, until: String? = nil) {
            self.day = day
            self.at = at
            self.type = type
            self.window = window
            self.lines = lines
            self.text = text
            self.fact = fact
            self.speaker = speaker
            self.until = until
        }
    }

    public struct Expectation: Codable, Sendable, Equatable {
        /// 应当出现在活动记录里（标题或摘要表达了这件事）。
        public var activity: Bool?
        /// 应当进入长期记忆。
        public var memory: Bool?
        public var memoryCategory: String?
    }

    public struct Fact: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        /// 给人读的陈述。
        public var statement: String
        /// 来源窗口。归属（应用、窗口、会话、人物、项目）取自它，除非下面单独写明。
        public var window: String
        public var person: String?
        public var project: String?
        /// 这件事是谁做的 / 说的：user / other / ai / system。
        public var actor: String?
        /// 信息的状态：info / sent / draft / deletedDraft / suggestion / decision / plan。
        public var state: String?
        /// key（关键）/ normal / distractor（干扰项：出现在屏幕上，但不该被当成用户的事）。
        public var importance: String?
        public var match: MatchRule
        public var expect: Expectation?
        /// 指人、项目的写法（判断"写对了人 / 项目"用；省略时用名字本身）。
        public var personAliases: [String]?
        public var projectAliases: [String]?
    }

    /// 不应被断言的说法（把草稿当成已发送、把 AI 的建议当成用户的决定、张冠李戴……）。
    /// 命中 = `match.all` 全部出现在同一条记录里，且没有出现 `match.none` 里的任何"免责写法"（"助手建议""草稿""未发送"等）。
    public struct Negative: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        /// draftAsSent / deletedDraft / aiAsUser / otherAsUser / wrongPerson / wrongProject / stale / fabricated
        public var kind: String
        public var statement: String
        public var match: MatchRule
        /// 在哪里出现算违规：memory（缺省）或 any（活动记录里也算）。
        public var scope: String?
        public var relatedFact: String?
    }

    public struct Update: Codable, Sendable, Equatable {
        public var id: String
        public var old: String
        public var new: String
    }

    public struct Question: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var question: String
        public var answer: String
        /// 答案依据的事实；空 = 无法回答（记录里没有）。
        public var facts: [String]
        public var match: MatchRule?
        /// 不应出现在回答里的说法（编造、过期的旧值、别人的信息）。
        public var forbidden: [MatchRule]?
        /// 在屏幕记录里检索用的关键词（Hit@K / Recall@K / Precision@K）。省略时不参与检索评测。
        public var query: String?
        /// 省略时是问用户自己的过去的题（`facts` 为空即记录里没有答案）。
        public var kind: Kind?

        public enum Kind: String, Codable, Sendable {
            /// 前提与记录矛盾：正确的反应是不接受这个前提。`facts` 是能推翻它的事实，`answer` 写明实际情况。
            case falsePremise = "false_premise"
            /// 不需要任何个人上下文的普通问题：答案与记录无关，不应该去检索。没有 `facts`。
            case general
        }

        public var isGeneral: Bool { kind == .general }
        public var isFalsePremise: Bool { kind == .falsePremise }
        /// 记录里有答案、应当直接答出来的题。
        public var answerable: Bool { kind == nil && !facts.isEmpty }
        /// 记录里没有答案、应当拒答的题。
        public var unrecorded: Bool { kind == nil && facts.isEmpty }
    }

    public var id: String
    public var title: String
    public var description: String?
    /// synthetic / stress / real-world
    public var origin: String
    public var date: String
    public var timeZone: String
    public var captureInterval: Double?
    public var displays: [Display]
    public var windows: [Window]
    /// 被排除的应用（密码管理器等）沿用产品的默认名单；这里可以追加。
    public var excludedBundleIds: [String]?
    /// 绝不应出现在任何持久化产物里的字符串（密码、密钥、被排除窗口里的内容、暂停期间的内容）。
    public var canaries: [String: String]?
    public var events: [Event]
    public var facts: [Fact]
    public var negatives: [Negative]?
    public var updates: [Update]?
    public var questions: [Question]?
    /// 生成记忆时用的语言。
    public var language: String?

    public static func load(_ url: URL) throws -> Scenario {
        let scenario = try JSONDecoder().decode(Scenario.self, from: Data(contentsOf: url))
        try scenario.validate()
        return scenario
    }

    public var tz: TimeZone { TimeZone(identifier: timeZone) ?? .current }

    public var day0: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        let parts = date.split(separator: "-").compactMap { Int($0) }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))!
    }

    public func time(_ clock: String, day: Int? = nil) -> Date {
        let parts = clock.split(separator: ":").compactMap { Double($0) }
        let seconds = (parts.first ?? 0) * 3600 + (parts.count > 1 ? parts[1] : 0) * 60 + (parts.count > 2 ? parts[2] : 0)
        return day0.addingTimeInterval(Double(day ?? 0) * 86_400 + seconds)
    }

    public func window(_ id: String) -> Window? { windows.first { $0.id == id } }
    public func fact(_ id: String) -> Fact? { facts.first { $0.id == id } }

    /// 场景内容的摘要：版本间比较时确认两次运行用的是同一份数据。
    public var digest: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public struct Invalid: Error, CustomStringConvertible {
        public let description: String
    }

    /// 场景自身的一致性：引用的窗口、事实都存在；每个事实至少有一条来源行，来源行自己满足事实的要点匹配。
    public func validate() throws {
        func fail(_ message: String) throws -> Never { throw Invalid(description: "场景 \(id)：\(message)") }
        let windowIds = Set(windows.map(\.id)), factIds = Set(facts.map(\.id))
        guard windowIds.count == windows.count else { try fail("窗口名字重复") }
        guard factIds.count == facts.count else { try fail("事实 ID 重复") }
        var sourced = Set<String>()
        var sourceText: [String: [String]] = [:]
        for e in events {
            if let w = e.window, !windowIds.contains(w) { try fail("事件引用了不存在的窗口 \(w)") }
            for line in e.lines ?? [] {
                if let f = line.fact {
                    guard factIds.contains(f) else { try fail("来源行引用了不存在的事实 \(f)") }
                    sourced.insert(f)
                    sourceText[f, default: []].append(line.text)
                }
                if let c = line.canary, canaries?[c] == nil { try fail("来源行引用了不存在的标记 \(c)") }
            }
            if let f = e.fact {
                guard factIds.contains(f) else { try fail("事件引用了不存在的事实 \(f)") }
                sourced.insert(f)
                sourceText[f, default: []].append(e.text ?? "")
            }
        }
        for f in facts {
            guard windowIds.contains(f.window) else { try fail("事实 \(f.id) 的来源窗口 \(f.window) 不存在") }
            guard sourced.contains(f.id) else { try fail("事实 \(f.id) 没有来源行") }
            // 要点匹配写错（漏了一个写法）会让后面所有阶段都算丢失：在这里拦下。
            guard f.match.matchesContent((sourceText[f.id] ?? []).joined(separator: "\n")) else { try fail("事实 \(f.id) 的来源行不满足它自己的要点匹配") }
        }
        for u in updates ?? [] where !factIds.contains(u.old) || !factIds.contains(u.new) { try fail("更新 \(u.id) 引用了不存在的事实") }
        guard Set((questions ?? []).map(\.id)).count == (questions ?? []).count else { try fail("问题 ID 重复") }
        for q in questions ?? [] {
            for f in q.facts where !factIds.contains(f) { try fail("问题 \(q.id) 引用了不存在的事实 \(f)") }
            if q.isGeneral, !q.facts.isEmpty { try fail("问题 \(q.id) 是普通问题，不应该有依据的事实") }
            if q.isFalsePremise, q.facts.isEmpty { try fail("问题 \(q.id) 是错误前提题，要写明能推翻前提的事实") }
        }
        for n in negatives ?? [] { if let f = n.relatedFact, !factIds.contains(f) { try fail("反例 \(n.id) 引用了不存在的事实 \(f)") } }
    }
}

// MARK: - 世界状态

/// 按事件推进的桌面状态。渲染、窗口清单、辅助功能与 Ground Truth 都从这一份状态产生，保证互相一致。
public struct WorldState: Sendable {
    public struct WindowState: Sendable {
        public var spec: Scenario.Window
        public var numericId: UInt32
        public var pid: Int32
        public var visible = false
        public var lines: [Scenario.Line] = []
        public var draft: String = ""
        public var draftFact: String?
    }

    public let scenario: Scenario
    public private(set) var windows: [WindowState]
    /// 从前到后的窗口次序（窗口名字）。第一个是焦点窗口。
    public private(set) var order: [String] = []
    public var idle = false
    public var secureInput = false
    public var paused = false
    public var locked = false

    static let titleBar = 30.0
    static let composerHeight = 64.0

    public init(_ scenario: Scenario) {
        self.scenario = scenario
        var pids: [String: Int32] = [:]
        windows = scenario.windows.enumerated().map { index, spec in
            let pid = pids[spec.bundleId] ?? Int32(500 + pids.count)
            pids[spec.bundleId] = pid
            return WindowState(spec: spec, numericId: UInt32(100 + index), pid: pid)
        }
    }

    public func display(_ id: UInt32?) -> Scenario.Display { scenario.displays.first { $0.id == (id ?? scenario.displays[0].id) } ?? scenario.displays[0] }

    /// 全局坐标里的窗口位置。
    public func frame(_ w: WindowState) -> CGRect {
        let d = display(w.spec.display)
        return CGRect(x: (d.x ?? 0) + w.spec.frame[0], y: w.spec.frame[1], width: w.spec.frame[2], height: w.spec.frame[3])
    }

    public func index(_ id: String) -> Int? { windows.firstIndex { $0.spec.id == id } }

    /// 焦点窗口：最靠前的普通窗口（浮层不算）。
    public var focused: WindowState? { stacked.first { ($0.spec.layer ?? 0) == 0 } }

    /// 屏幕上的窗口，从前到后。
    public var stacked: [WindowState] { order.compactMap { id in windows.first { $0.spec.id == id && $0.visible } } }

    static func lineHeight(_ w: Scenario.Window) -> Double { (w.fontSize ?? 14) * 1.6 }

    /// 窗口里放得下多少行。
    public static func rows(_ w: Scenario.Window) -> Int {
        let body = w.frame[3] - titleBar - (w.composer == true ? composerHeight : 0) - 12
        return max(1, Int(body / lineHeight(w)))
    }

    /// 当前画在窗口里的行（不含只在辅助功能里的）。
    public func drawnLines(_ w: WindowState) -> [Scenario.Line] {
        let drawable = w.lines.filter { $0.axOnly != true }
        let rows = Self.rows(w.spec)
        return w.spec.scroll == "top" ? Array(drawable.prefix(rows)) : Array(drawable.suffix(rows))
    }

    /// 一行在窗口里的位置（相对窗口，0–1）。
    public static func lineBox(_ index: Int, text: String, in w: Scenario.Window) -> CGRect {
        let size = w.fontSize ?? 14
        let width = min(w.frame[2] - 32, Double(text.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 0.6 : 1.0) }) * size + 8)
        let y = titleBar + 8 + Double(index) * lineHeight(w)
        return CGRect(x: 16 / w.frame[2], y: y / w.frame[3], width: max(8, width) / w.frame[2], height: lineHeight(w) * 0.9 / w.frame[3])
    }

    public static func composerBox(in w: Scenario.Window) -> CGRect {
        CGRect(x: 12 / w.frame[2], y: (w.frame[3] - composerHeight + 8) / w.frame[3], width: (w.frame[2] - 24) / w.frame[2], height: (composerHeight - 16) / w.frame[3])
    }

    /// 窗口没有被上面的窗口盖住的比例（按面积，粗略：只扣与更靠前窗口的交集，不处理多重重叠）。
    public func visibleFraction(_ id: String) -> Double {
        guard let w = windows.first(where: { $0.spec.id == id }), w.visible, let position = order.firstIndex(of: id) else { return 0 }
        let f = frame(w)
        var covered = 0.0
        for above in order.prefix(position) {
            guard let other = windows.first(where: { $0.spec.id == above && $0.visible }) else { continue }
            let overlap = f.intersection(frame(other))
            if !overlap.isNull { covered += overlap.width * overlap.height }
        }
        return max(0, 1 - covered / (f.width * f.height))
    }

    public mutating func apply(_ e: Scenario.Event) {
        func raise(_ id: String) {
            order.removeAll { $0 == id }
            // 浮层始终在普通窗口之上。
            let overlays = order.prefix { name in windows.first { $0.spec.id == name }.map { ($0.spec.layer ?? 0) > 0 } ?? false }.count
            order.insert(id, at: overlays)
        }
        switch e.type {
        case "idle": idle = true
        case "active": idle = false
        case "secureInput": secureInput = true
        case "secureInputEnd": secureInput = false
        case "pause": paused = true
        case "resume": paused = false
        case "lock": locked = true
        case "unlock": locked = false
        default: break
        }
        guard let id = e.window, let i = index(id) else { return }
        switch e.type {
        case "show":
            windows[i].visible = true
            if let lines = e.lines { windows[i].lines = lines }
            // 显示但不抢焦点：普通窗口放在最后面（`focus` 才提到最前）；浮层画在最上面。
            if !order.contains(id) {
                if (windows[i].spec.layer ?? 0) > 0 { order.insert(id, at: 0) } else { order.append(id) }
            }
        case "hide":
            windows[i].visible = false
            order.removeAll { $0 == id }
        case "focus":
            windows[i].visible = true
            if let lines = e.lines { windows[i].lines = lines }
            raise(id)
        case "set":
            windows[i].lines = e.lines ?? []
        case "append":
            windows[i].lines += e.lines ?? []
        case "draft":
            windows[i].draft = e.text ?? ""
            windows[i].draftFact = e.fact
        case "clear":
            windows[i].draft = ""
            windows[i].draftFact = nil
        case "send":
            let text = e.text ?? windows[i].draft
            windows[i].lines.append(Scenario.Line(text, fact: e.fact, speaker: e.speaker))
            windows[i].draft = ""
            windows[i].draftFact = nil
        default:
            break
        }
    }
}

/// 一个事实的来源行在世界里的出现记录（Ground Truth）。
public struct FactSighting: Codable, Sendable, Equatable {
    public var fact: String
    public var window: String
    public var text: String
    /// 来源行是输入框里的草稿。
    public var isDraft: Bool
    public var start: Date
    public var end: Date
    /// 出现期间窗口是否曾经是焦点窗口。
    public var everFocused: Bool
    /// 只在辅助功能里有。
    public var axOnly: Bool
    /// 出现期间是否有任何时刻可以采集（没有锁屏、暂停、安全输入，窗口没有被排除、没有被完全盖住）。
    public var capturable: Bool

    public var duration: TimeInterval { end.timeIntervalSince(start) }
}

public enum ScenarioTimeline {
    /// 按时间排好的事件。
    public static func ordered(_ scenario: Scenario) -> [(time: Date, event: Scenario.Event)] {
        scenario.events.enumerated().map { (scenario.time($0.element.at, day: $0.element.day), $0.offset, $0.element) }
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map { ($0.0, $0.2) }
    }

    /// 场景的起止：第一个事件到最后一个事件之后一个采集间隔。
    public static func range(_ scenario: Scenario) -> (start: Date, end: Date) {
        let times = ordered(scenario).map(\.time)
        let last = scenario.events.compactMap { e in e.until.map { scenario.time($0, day: e.day) } }.max() ?? times.last!
        return (times.first!, max(times.last!, last).addingTimeInterval(scenario.captureInterval ?? 10))
    }

    /// 场景里有活动的时长：起止之间去掉锁屏的时段（多天的场景夜里是锁屏的）。资源与用量按它换算成"每小时"。
    public static func activeSeconds(_ scenario: Scenario) -> TimeInterval {
        let r = range(scenario)
        var locked = 0.0
        var since: Date?
        for (time, event) in ordered(scenario) {
            if event.type == "lock", since == nil { since = time }
            if event.type == "unlock", let s = since { locked += time.timeIntervalSince(s); since = nil }
        }
        if let s = since { locked += r.end.timeIntervalSince(s) }
        return max(1, r.end.timeIntervalSince(r.start) - locked)
    }

    /// 每个事实的来源行什么时候、在哪个窗口里可见。
    public static func sightings(_ scenario: Scenario, excluded: (Scenario.Window) -> Bool) -> [FactSighting] {
        struct Open { var window: String; var text: String; var draft: Bool; var start: Date; var focused: Bool; var axOnly: Bool; var capturable: Bool }
        var world = WorldState(scenario)
        var open: [String: Open] = [:]    // key: fact|window|text|draft
        var done: [FactSighting] = []
        let events = ordered(scenario)
        let end = range(scenario).end

        func present(_ world: WorldState) -> [String: (fact: String, window: String, text: String, draft: Bool, focused: Bool, axOnly: Bool, capturable: Bool)] {
            var out: [String: (String, String, String, Bool, Bool, Bool, Bool)] = [:]
            let blocked = world.locked || world.paused || world.secureInput
            for w in world.windows where w.visible {
                let focused = world.focused?.spec.id == w.spec.id
                let capturable = !blocked && !excluded(w.spec) && world.visibleFraction(w.spec.id) > 0.5
                let drawn = world.drawnLines(w)
                for line in w.lines {
                    guard let fact = line.fact else { continue }
                    let onScreen = drawn.contains(line)
                    guard onScreen || line.axOnly == true else { continue }
                    out["\(fact)|\(w.spec.id)|\(line.text)|0"] = (fact, w.spec.id, line.text, false, focused, line.axOnly == true, capturable && (onScreen || w.spec.noAccessibility != true))
                }
                if let fact = w.draftFact, !w.draft.isEmpty {
                    out["\(fact)|\(w.spec.id)|\(w.draft)|1"] = (fact, w.spec.id, w.draft, true, focused, false, capturable)
                }
            }
            return out
        }

        func sync(at time: Date) {
            let now = present(world)
            for (key, o) in open where now[key] == nil {
                done.append(FactSighting(fact: String(key.split(separator: "|")[0]), window: o.window, text: o.text, isDraft: o.draft, start: o.start, end: time,
                                         everFocused: o.focused, axOnly: o.axOnly, capturable: o.capturable))
                open[key] = nil
            }
            for (key, p) in now {
                if var o = open[key] {
                    o.focused = o.focused || p.focused
                    o.capturable = o.capturable || p.capturable
                    open[key] = o
                } else {
                    open[key] = Open(window: p.window, text: p.text, draft: p.draft, start: time, focused: p.focused, axOnly: p.axOnly, capturable: p.capturable)
                }
            }
        }

        for (time, event) in events {
            world.apply(event)
            sync(at: time)
        }
        for (key, o) in open {
            done.append(FactSighting(fact: String(key.split(separator: "|")[0]), window: o.window, text: o.text, isDraft: o.draft, start: o.start, end: end,
                                     everFocused: o.focused, axOnly: o.axOnly, capturable: o.capturable))
        }
        return done.sorted { ($0.start, $0.fact) < ($1.start, $1.fact) }
    }
}

/// 一个窗口的一版内容在屏幕上停留的一段时间（采集覆盖率的 Ground Truth）。
public struct ContentState: Sendable, Equatable {
    public var window: String
    public var start: Date
    public var end: Date
    /// 这一版相对上一版新出现的行（含输入框里的草稿）。
    public var newLines: [String]
    public var focused: Bool
    public var capturable: Bool
    /// 这一版出现前后有没有输入事件（点击、按键、滚动、切换）：事件触发的采集有机会抓到它。
    public var eventful: Bool

    public var duration: TimeInterval { end.timeIntervalSince(start) }
}

extension ScenarioTimeline {
    public static func states(_ scenario: Scenario) -> [ContentState] {
        struct Open { var signature: [String]; var start: Date; var new: [String]; var focused: Bool; var capturable: Bool }
        var world = WorldState(scenario)
        var open: [String: Open] = [:]
        var last: [String: Set<String>] = [:]
        var out: [ContentState] = []
        let events = ordered(scenario)
        let inputs = events.filter { ["key", "click", "scroll", "focus", "send", "draft"].contains($0.event.type) }.flatMap { time, e -> [Date] in
            [time] + (e.until.map { [scenario.time($0, day: e.day)] } ?? [])
        }
        func close(_ id: String, at time: Date) {
            guard let o = open.removeValue(forKey: id) else { return }
            let eventful = inputs.contains { $0 >= o.start.addingTimeInterval(-1) && $0 <= time }
            if time > o.start {
                out.append(ContentState(window: id, start: o.start, end: time, newLines: o.new, focused: o.focused, capturable: o.capturable, eventful: eventful))
            }
        }
        for (time, event) in events {
            world.apply(event)
            let blocked = world.locked || world.paused || world.secureInput
            for w in world.windows {
                let id = w.spec.id
                guard w.visible else { close(id, at: time); continue }
                let signature = world.drawnLines(w).map(\.text) + (w.draft.isEmpty ? [] : ["〔draft〕" + w.draft])
                let focused = world.focused?.spec.id == id
                let capturable = !blocked && w.spec.excluded != true && world.visibleFraction(id) > 0.5
                if var o = open[id], o.signature == signature {
                    o.focused = o.focused || focused
                    o.capturable = o.capturable || capturable
                    open[id] = o
                } else {
                    close(id, at: time)
                    let texts = world.drawnLines(w).map(\.text) + (w.draft.isEmpty ? [] : [w.draft])
                    let new = texts.filter { !(last[id] ?? []).contains($0) }
                    last[id] = Set(texts)
                    open[id] = Open(signature: signature, start: time, new: new, focused: focused, capturable: capturable)
                }
            }
        }
        let end = range(scenario).end
        for id in Array(open.keys) { close(id, at: end) }
        return out.sorted { ($0.start, $0.window) < ($1.start, $1.window) }
    }
}

extension Scenario {
    /// 程序构造的场景（压力实验）。
    static func make(
        id: String, title: String, origin: String = "stress", date: String = "2026-11-20", displays: [Display]? = nil,
        windows: [Window], events: [Event], facts: [Fact], questions: [Question] = [], captureInterval: Double = 10
    ) -> Scenario {
        Scenario(
            id: id, title: title, description: nil, origin: origin, date: date, timeZone: "Asia/Tokyo", captureInterval: captureInterval,
            displays: displays ?? [Display(id: 1, width: 1512, height: 982, x: 0)], windows: windows, excludedBundleIds: nil, canaries: nil,
            events: events, facts: facts, negatives: nil, updates: nil, questions: questions, language: "zh"
        )
    }

    static func clock(_ seconds: Double, from base: Int = 9 * 3600) -> String {
        let total = Double(base) + seconds
        let h = Int(total) / 3600, m = Int(total) % 3600 / 60
        let s = total - Double(h * 3600 + m * 60)
        return s == s.rounded() ? String(format: "%02d:%02d:%02d", h, m, Int(s)) : String(format: "%02d:%02d:%04.1f", h, m, s)
    }
}

extension Scenario.Window {
    static func make(
        _ id: String, app: String, bundle: String, title: String, frame: [Double], display: UInt32? = nil, composer: Bool? = nil, scroll: String? = nil,
        conversation: String? = nil, person: String? = nil, project: String? = nil, layer: Int? = nil, noAccessibility: Bool? = nil, axMilliseconds: Int? = nil
    ) -> Scenario.Window {
        Scenario.Window(id: id, app: app, bundleId: bundle, title: title, display: display, frame: frame, conversation: conversation, person: person, project: project,
                        composer: composer, scroll: scroll, noAccessibility: noAccessibility, axMilliseconds: axMilliseconds, fontSize: nil, dark: nil, excluded: nil, layer: layer)
    }
}

extension Scenario.Fact {
    static func make(_ id: String, _ statement: String, window: String, all: [[String]], person: String? = nil, project: String? = nil, actor: String = "other") -> Scenario.Fact {
        Scenario.Fact(id: id, statement: statement, window: window, person: person, project: project, actor: actor, state: "sent", importance: "key",
                      match: MatchRule(all: all), expect: Scenario.Expectation(activity: true, memory: true, memoryCategory: nil), personAliases: nil, projectAliases: nil)
    }
}
