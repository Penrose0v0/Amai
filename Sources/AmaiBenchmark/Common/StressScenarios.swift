import Foundation

// 压力场景的生成器：每份参数文件的每一档生成一个场景。固定、可复现：没有随机数，不读时钟，
// 输入只有参数文件的 `parameters` 与这一档的取值，其余常量写在这里。
//
// 生成的内容受快照保护：`eval/benchmark/datasets/stress/snapshots/<名字>.json` 是每一档生成结果的完整内容，
// `StressSnapshotTests` 断言这里的输出与快照逐值相等。改生成器就要有意地重新生成快照（并重录基线）。
// 结果里压力数据集的 `sha256` 仍然是参数文件的摘要（`StressSuite.load`），不是快照的。

extension StressSuite {
    static let switchingApps: [(String, String, String)] = [("微信", "com.tencent.xinWeChat", "陈默"), ("Slack", "com.tinyspeck.slackmacgap", "#general"), ("邮件", "com.apple.mail", "收件箱"), ("备忘录", "com.apple.Notes", "待办")]
    static let transientKinds = ["焦点窗口·有点击", "焦点窗口·无输入", "后台窗口", "通知浮层"]

    /// 参数文件的名字 → 它的生成器。
    static func scenario(_ name: String, spec: StressSpec, level: Double) -> Scenario? {
        switch name {
        case "crowding", "crowding-backlog": crowdingScenario(spec, name: name, level: level)
        case "ax-imbalance": accessibilityImbalanceScenario(spec, level: level)
        case "switching": switchingScenario(spec, level: level)
        case "transient": transientScenario(spec, duration: level)
        case "low-info-dwell": lowInformationDwellScenario(spec, minutes: level)
        case "background": backgroundScenario(spec, count: level)
        case "similar-text": similarTextScenario(spec, pairs: level)
        default: nil
        }
    }

    static func crowdingScenario(_ spec: StressSpec, name: String, level: Double) -> Scenario {
        let count = Int(spec.parameters?["targetFacts"] ?? 6), minutes = Int(spec.parameters?["minutes"] ?? 20), linesPerPage = Int(spec.parameters?["linesPerPage"] ?? 34)
        let dwell = spec.parameters?["dwellSeconds"] ?? 40
        let targets = targetFacts(count, window: "chat", speaker: "陈默")
        var events: [Scenario.Event] = [
            .init(at: Scenario.clock(0), type: "focus", window: "browser", lines: page(0, lines: linesPerPage)),
            .init(at: Scenario.clock(1), type: "show", window: "chat", lines: [Scenario.Line("在吗", speaker: "陈默")]),
        ]
        // 目标：每隔固定时间切到微信 40 秒，来一条消息。
        let gap = Double(minutes * 60) / Double(count + 1)
        var visits: [(Double, Double)] = []
        for (i, t) in targets.enumerated() {
            let at = gap * Double(i + 1)
            visits.append((at, at + dwell))
            events.append(.init(at: Scenario.clock(at), type: "focus", window: "chat"))
            events.append(.init(at: Scenario.clock(at + 5), type: "append", window: "chat", lines: [t.line]))
            events.append(.init(at: Scenario.clock(at + dwell), type: "focus", window: "browser"))
        }
        // 干扰：浏览器每分钟翻 level 页（不在切到微信的那 40 秒里）。
        if level > 0 {
            let step = 60 / level
            var at = step, index = 1
            while at < Double(minutes * 60) {
                if !visits.contains(where: { $0.0 - 1 <= at && at <= $0.1 + 1 }) {
                    events.append(.init(at: Scenario.clock(at), type: "set", window: "browser", lines: page(index, lines: linesPerPage)))
                    index += 1
                }
                at += step
            }
        }
        events.append(.init(at: Scenario.clock(Double(minutes * 60)), type: "click", window: "browser"))
        let questions = targets.map { t in
            Scenario.Question(id: "Q\(t.fact.id)", question: "\(t.fact.statement)？", answer: t.fact.statement, facts: [t.fact.id], match: t.fact.match, forbidden: nil,
                              query: t.fact.match.all.map { $0[0] }.joined(separator: " "))
        }
        return Scenario.make(id: name, title: spec.title, windows: [safari, wechat], events: events, facts: targets.map(\.fact), questions: questions)
    }

    static func accessibilityImbalanceScenario(_ spec: StressSpec, level: Double) -> Scenario {
        let nodes = Int(level)
        let targets = targetFacts(4, window: "chat", speaker: "陈默")
        var big = safari
        // 节点越多读得越慢：每 20 个节点 1 毫秒。
        big.axMilliseconds = max(5, nodes / 20)
        let heavy = page(1, lines: 30) + (0..<nodes).map { Scenario.Line("侧栏条目 \($0)：导航、目录与折叠的章节标题", axOnly: true) }
        var events: [Scenario.Event] = [
            .init(at: Scenario.clock(0), type: "focus", window: "browser", lines: heavy),
            .init(at: Scenario.clock(1), type: "show", window: "chat", lines: [Scenario.Line("在吗", speaker: "陈默")]),
        ]
        for (i, t) in targets.enumerated() {
            let at = 30 + Double(i) * 60
            // 两条在切到微信时来，两条在微信处于后台时来。
            if i % 2 == 0 { events.append(.init(at: Scenario.clock(at), type: "focus", window: "chat")) }
            events.append(.init(at: Scenario.clock(at + 5), type: "append", window: "chat", lines: [t.line]))
            if i % 2 == 0 { events.append(.init(at: Scenario.clock(at + 30), type: "focus", window: "browser")) }
            events.append(.init(at: Scenario.clock(at + 40), type: "set", window: "browser", lines: page(i + 2, lines: 30) + heavy.filter { $0.axOnly == true }))
        }
        events.append(.init(at: Scenario.clock(300), type: "click", window: "browser"))
        return Scenario.make(id: "ax-imbalance", title: spec.title, windows: [big, wechat], events: events, facts: targets.map(\.fact))
    }

    static func switchingScenario(_ spec: StressSpec, level: Double) -> Scenario {
        let apps = switchingApps
        let windows = apps.enumerated().map { i, a in
            Scenario.Window.make("w\(i)", app: a.0, bundle: a.1, title: a.2, frame: [Double(i % 2) * 756, 25 + Double(i / 2) * 480, 756, 470])
        }
        var events: [Scenario.Event] = windows.map { .init(at: Scenario.clock(0), type: "show", window: $0.id, lines: [Scenario.Line("\($0.app) 的初始内容")]) }
        var facts: [Scenario.Fact] = []
        var at = 2.0, visit = 0
        while at < 120 {
            let i = visit % windows.count
            let code = 7000 + visit * 13
            let id = "S\(visit + 1)"
            events.append(.init(at: Scenario.clock(at), type: "focus", window: "w\(i)"))
            // 切过去之后马上出现一行新内容；下一次切换时它还在（窗口不重叠，一直可见）。
            events.append(.init(at: Scenario.clock(at + min(0.4, level / 4)), type: "append", window: "w\(i)", lines: [Scenario.Line("编号 \(code) 的条目更新于第 \(visit + 1) 次切换", fact: id)]))
            facts.append(Scenario.Fact.make(id, "\(apps[i].0)：编号 \(code) 的条目", window: "w\(i)", all: [["\(code)"]]))
            at += level
            visit += 1
        }
        events.append(.init(at: Scenario.clock(125), type: "click", window: "w0"))
        return Scenario.make(id: "switching", title: spec.title, windows: windows, events: events, facts: facts)
    }

    static func transientScenario(_ spec: StressSpec, duration: Double) -> Scenario {
        let kinds = transientKinds
        let trials = Int(spec.parameters?["trialsPerKind"] ?? 5)
        let editor = Scenario.Window.make("editor", app: "备忘录", bundle: "com.apple.Notes", title: "草稿", frame: [0, 25, 900, 957], scroll: "top")
        let side = Scenario.Window.make("side", app: "邮件", bundle: "com.apple.mail", title: "收件箱", frame: [900, 25, 612, 957], scroll: "top")
        let banner = Scenario.Window.make("banner", app: "通知中心", bundle: "com.apple.notificationcenterui", title: "通知", frame: [1140, 36, 360, 96], layer: 23, noAccessibility: true)
        let base = [Scenario.Line("今天的待办"), Scenario.Line("整理会议纪要")]
        let sideBase = [Scenario.Line("收件箱"), Scenario.Line("周报已发送")]
        var events: [Scenario.Event] = [
            .init(at: Scenario.clock(0), type: "focus", window: "editor", lines: base),
            .init(at: Scenario.clock(0.5), type: "show", window: "side", lines: sideBase),
        ]
        var facts: [Scenario.Fact] = []
        var at = 13.0
        for (k, kind) in kinds.enumerated() {
            for trial in 0..<trials {
                let code = 5000 + k * 100 + trial * 7
                let id = "X\(k)\(trial)"
                let line = Scenario.Line("验证码 \(code)，\(duration == duration.rounded() ? String(Int(duration)) : String(duration)) 秒内有效", fact: id)
                // 出现的时刻错开定时采集的节拍（每次偏移 3.3 秒），不让结果取决于碰巧对上。
                let start = at + Double(trial) * 3.3
                switch k {
                case 0:
                    events.append(.init(at: Scenario.clock(start), type: "click", window: "editor"))
                    events.append(.init(at: Scenario.clock(start), type: "set", window: "editor", lines: base + [line]))
                    events.append(.init(at: Scenario.clock(start + duration), type: "set", window: "editor", lines: base))
                case 1:
                    events.append(.init(at: Scenario.clock(start), type: "set", window: "editor", lines: base + [line]))
                    events.append(.init(at: Scenario.clock(start + duration), type: "set", window: "editor", lines: base))
                case 2:
                    events.append(.init(at: Scenario.clock(start), type: "set", window: "side", lines: sideBase + [line]))
                    events.append(.init(at: Scenario.clock(start + duration), type: "set", window: "side", lines: sideBase))
                default:
                    events.append(.init(at: Scenario.clock(start), type: "show", window: "banner", lines: [line]))
                    events.append(.init(at: Scenario.clock(start + duration), type: "hide", window: "banner"))
                }
                facts.append(Scenario.Fact.make(id, "\(kind)：验证码 \(code)", window: k == 2 ? "side" : (k == 3 ? "banner" : "editor"), all: [["\(code)"]], actor: "system"))
                at += 37
            }
        }
        events.append(.init(at: Scenario.clock(at + 20), type: "click", window: "editor"))
        return Scenario.make(id: "transient", title: spec.title, windows: [editor, side, banner], events: events, facts: facts)
    }

    static func lowInformationDwellScenario(_ spec: StressSpec, minutes: Double) -> Scenario {
        let editor = Scenario.Window.make("editor", app: "Xcode", bundle: "com.apple.dt.Xcode", title: "main.swift", frame: [0, 25, 1000, 957], scroll: "top")
        let targets = targetFacts(3, window: "chat", speaker: "陈默")
        let code = (0..<12).map { Scenario.Line("    let value\($0) = try await store.fetch(id: \($0))") }
        var events: [Scenario.Event] = [
            .init(at: Scenario.clock(0), type: "focus", window: "editor", lines: code),
            .init(at: Scenario.clock(1), type: "show", window: "chat", lines: [Scenario.Line("在吗", speaker: "陈默")]),
        ]
        let total = minutes * 60
        for (i, t) in targets.enumerated() {
            let at = total * Double(i + 1) / 4
            events.append(.init(at: Scenario.clock(at), type: "focus", window: "chat"))
            events.append(.init(at: Scenario.clock(at + 5), type: "append", window: "chat", lines: [t.line]))
            events.append(.init(at: Scenario.clock(at + 30), type: "focus", window: "editor"))
        }
        // 停留期间偶尔敲几个键（窗口内容不变）。
        var at = 45.0
        while at < total {
            events.append(.init(at: Scenario.clock(at), type: "key", window: "editor", until: Scenario.clock(at + 2)))
            at += 90
        }
        events.append(.init(at: Scenario.clock(total), type: "click", window: "editor"))
        return Scenario.make(id: "low-info-dwell", title: spec.title, windows: [editor, wechat], events: events, facts: targets.map(\.fact))
    }

    static func backgroundScenario(_ spec: StressSpec, count: Double) -> Scenario {
        let displays = [Scenario.Display(id: 1, width: 1512, height: 982, x: 0), Scenario.Display(id: 2, width: 1920, height: 1080, x: 1512)]
        let editor = Scenario.Window.make("editor", app: "Xcode", bundle: "com.apple.dt.Xcode", title: "main.swift", frame: [0, 25, 1512, 957], scroll: "top")
        let chat = Scenario.Window.make("chat", app: "微信", bundle: "com.tencent.xinWeChat", title: "陈默", frame: [100, 40, 700, 900], display: 2, composer: true, conversation: "陈默", person: "陈默")
        let targets = targetFacts(Int(count), window: "chat", speaker: "陈默")
        var events: [Scenario.Event] = [
            .init(at: Scenario.clock(0), type: "focus", window: "editor", lines: page(0, lines: 20)),
            .init(at: Scenario.clock(1), type: "show", window: "chat", lines: [Scenario.Line("在吗", speaker: "陈默")]),
        ]
        let total = 600.0
        for (i, t) in targets.enumerated() {
            events.append(.init(at: Scenario.clock(total * Double(i + 1) / Double(targets.count + 1)), type: "append", window: "chat", lines: [t.line]))
        }
        // 主屏上一直在工作：每 20 秒改一次内容，伴随按键。
        var at = 20.0, index = 1
        while at < total {
            events.append(.init(at: Scenario.clock(at), type: "key", window: "editor", until: Scenario.clock(at + 3)))
            events.append(.init(at: Scenario.clock(at + 3), type: "set", window: "editor", lines: page(index, lines: 20)))
            at += 20
            index += 1
        }
        return Scenario.make(id: "background", title: spec.title, displays: displays, windows: [editor, chat], events: events, facts: targets.map(\.fact))
    }

    static func similarTextScenario(_ spec: StressSpec, pairs: Double) -> Scenario {
        let a = Scenario.Window.make("a", app: "微信", bundle: "com.tencent.xinWeChat", title: "林晓", frame: [0, 25, 756, 957], composer: true, conversation: "林晓", person: "林晓", project: "Atlas")
        let b = Scenario.Window.make("b", app: "Slack", bundle: "com.tinyspeck.slackmacgap", title: "Orion — #general", frame: [756, 25, 756, 957], composer: true, conversation: "Orion #general", person: "赵敏", project: "Orion")
        var events: [Scenario.Event] = [
            .init(at: Scenario.clock(0), type: "focus", window: "a", lines: [Scenario.Line("早", speaker: "林晓")]),
            .init(at: Scenario.clock(1), type: "show", window: "b", lines: [Scenario.Line("早", speaker: "赵敏")]),
        ]
        var facts: [Scenario.Fact] = []
        let topics = ["评审", "发布", "验收", "联调", "回归测试", "灰度", "复盘", "需求冻结"]
        for i in 0..<Int(pairs) {
            let at = 20 + Double(i) * 40
            let topic = topics[i % topics.count]
            let dayA = 3 + i, dayB = 17 + i
            events.append(.init(at: Scenario.clock(at), type: "focus", window: "a"))
            events.append(.init(at: Scenario.clock(at + 4), type: "append", window: "a", lines: [Scenario.Line("\(topic)定在 12 月 \(dayA) 日下午三点，别忘了", fact: "A\(i)", speaker: "林晓")]))
            events.append(.init(at: Scenario.clock(at + 20), type: "focus", window: "b"))
            events.append(.init(at: Scenario.clock(at + 24), type: "append", window: "b", lines: [Scenario.Line("\(topic)定在 12 月 \(dayB) 日下午三点，别忘了", fact: "B\(i)", speaker: "赵敏")]))
            facts.append(Scenario.Fact.make("A\(i)", "林晓：Atlas 的\(topic)定在 12 月 \(dayA) 日", window: "a", all: [["12 月 \(dayA) 日", "12月\(dayA)日"], [topic]], person: "林晓", project: "Atlas"))
            facts.append(Scenario.Fact.make("B\(i)", "赵敏：Orion 的\(topic)定在 12 月 \(dayB) 日", window: "b", all: [["12 月 \(dayB) 日", "12月\(dayB)日"], [topic]], person: "赵敏", project: "Orion"))
        }
        events.append(.init(at: Scenario.clock(30 + pairs * 40), type: "click", window: "a"))
        return Scenario.make(id: "similar-text", title: spec.title, windows: [a, b], events: events, facts: facts)
    }
}
