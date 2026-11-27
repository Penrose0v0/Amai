import AmaiBridge
import AmaiCore
import AmaiStore
import Foundation

// E13 的合成场景：70 分钟的主要工作（写代码、读文档、和 AI 聊天、看视频）中间穿插短暂出现的重要信息
//（约定、截止日期、提醒、承诺）与短暂但不重要的干扰（广告、动态、推送、无关邮件），中日英混合。
// 不含任何真实数据。同一份"世界"按两种感知方式写入：
// - display：旧缓冲的整屏截图——一次采集一个显示器面，文字是整屏的识别结果（前台窗口 + 露出的后台窗口 + 通知横幅 + 菜单栏），
//   上下文是当时的前台应用；
// - window：窗口级采集——一个不带文字的显示器面 + 每个可见的普通层窗口一个面（有焦点的一个 isFocused）。
//   通知横幅不在普通层，不被采到（与 `WindowFilter` 的默认值一致）。

/// 固定种子的随机数（SplitMix64）。
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 0x1234_5678 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func double(_ range: ClosedRange<Double>) -> Double {
        range.lowerBound + Double(next() >> 11) / Double(1 << 53) * (range.upperBound - range.lowerBound)
    }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0...items.count - 1)] }
}

/// 金标准里的一条：应当进入活动或记忆的关键事实，或不应当形成记忆的干扰。
struct GoldItem: Codable {
    enum Kind: String, Codable { case key, noise }
    let id: String
    let kind: Kind
    let summary: String
    /// 在屏幕上承载这条信息的那几行（原文）。概览可达性按它们算。
    let anchors: [String]
    /// 判断"写进了活动 / 记忆"：每组至少命中一个（去掉空白、不分大小写），所有组都命中才算。
    let groups: [[String]]
    /// 出现的应用（用于"概览里提到了这个应用"的弱线索）。
    let app: String
    /// 只在整屏数据里出现（通知横幅）。
    var displayOnly = false
    var start: Double = 0
    var seconds: Double = 0
}

struct Window: Sendable {
    var app: String
    var bundle: String
    var title: String
    var lines: [String]
    var id: UInt32
}

/// 一次采集看到的世界：前台窗口、可见的后台窗口、通知横幅。
struct Moment {
    var time: Double
    var idle: Double
    var front: Window
    var background: [Window]
    var banner: [String]
}

enum Scenario {
    static let timeZone = TimeZone(identifier: "Asia/Tokyo")!
    /// 2026-11-27（周五）13:40 东京时间。"下周二"是 12/1，"下周四"是 12/3，"下周五"是 12/4。
    static var start: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 13, minute: 40))!
    }
    static let minutes = 70.0

    // MARK: 长时间的主要活动

    static func codeFile(_ random: inout SeededRandom) -> [String] {
        let names = ["segment", "budget", "excerpt", "piece", "cursor", "deadline", "timeout", "window", "context", "novel"]
        var lines: [String] = []
        for index in 0..<900 {
            let a = random.pick(names), b = random.pick(names), n = random.int(1...480)
            switch index % 9 {
            case 0: lines.append("    func \(a)\(b.capitalized)(_ \(b): Int) -> Int {")
            case 1: lines.append("        let \(a) = \(b) * \(n) + offset[\(index % 17)]")
            case 2: lines.append("        // 2026-11-\(10 + index % 18) 修订：\(a) 超过 \(n) 时按 \(b) 截断")
            case 3: lines.append("        guard \(a) < limit.\(b) else { return \(n) }")
            case 4: lines.append("        let deadline = now.addingTimeInterval(\(n))  // timeout \(n % 60)s")
            case 5: lines.append("        if \(a).count > \(n) { \(b).removeFirst(\(n % 9 + 1)) }")
            case 6: lines.append("        return \(a) &+ \(b)Count  // line \(index)")
            case 7: lines.append("    }")
            default: lines.append("    /// \(a) 与 \(b) 的边界：见 docs/refactor-plan.md §\(index % 13).\(n % 9)")
            }
        }
        return lines
    }

    static func article(_ random: inout SeededRandom) -> [String] {
        let subjects = ["FTS5 trigram tokenizer", "外部内容表", "contentless table", "BM25 排序", "前缀索引", "WAL checkpoint", "增量合并 automerge"]
        let verbs = ["requires", "会把", "is limited to", "默认使用", "can be rebuilt with", "在 3.45 之后支持", "costs about"]
        var lines: [String] = []
        for index in 0..<500 {
            let s = random.pick(subjects), v = random.pick(verbs), n = random.int(2...4096)
            lines.append(index % 7 == 0 ? "\(index / 7 + 1). \(s)" : "\(s) \(v) \(n) pages when the index has \(n * 3) rows（第 \(index) 段）")
        }
        return lines
    }

    static func assistantChat(_ random: inout SeededRandom) -> [String] {
        let topics = ["概览的预算怎么分配", "how to dedupe OCR lines", "段的合并代价", "Jaccard 阈值 0.25 合不合适", "token 估算的误差"]
        var lines: [String] = []
        for turn in 0..<40 {
            let topic = random.pick(topics)
            lines.append("我：\(topic)？能举个例子吗（第 \(turn + 1) 问）")
            for part in 0..<random.int(4...7) {
                lines.append("ChatGPT：关于\(topic)，第 \(part + 1) 点：把 \(random.int(10...999)) 个候选按权重排序后取前 \(random.int(2...12)) 个，复杂度 O(n log n)")
            }
        }
        return lines
    }

    static let codeTree = ["EXPLORER", "AMAI", "Sources", "AmaiStore", "PerceptionOverview.swift", "PerceptionOverviewBuilder.swift",
                           "AmaiDatabase+Overview.swift", "AmaiMemoryAgent", "OverviewTools.swift", "Tests", "OverviewTests.swift", "Package.swift"]

    // MARK: 短暂的事件

    struct Event {
        let gold: GoldItem
        /// 作为前台窗口出现（nil 时是横幅或后台窗口的消息）。
        let window: Window?
        var seconds: Double
        var banner: [String] = []
    }

    static func events() -> (keys: [Event], noise: [Event], sideMessage: (gold: GoldItem, line: String)) {
        let k1 = Window(app: "Slack", bundle: "com.tinyspeck.slackmacgap", title: "#design - Acme", lines: [
            "Channels", "# general", "# design", "# random", "Direct messages", "王芳", "Kenji", "Alex",
            "# design", "李明 10:02 新版图标已经上传到 Figma 了", "陈静 11:15 收到 👍",
            "王芳 13:58 @周宇 下周二（12/1）下午 3 点开设计评审，地点 7 楼 Ocean 会议室，记得带原型",
            "王芳 13:58 评审材料周一晚上前放到共享盘",
            "李明 13:59 今天午饭吃啥", "Message #design",
        ], id: 201)
        let k2 = Window(app: "Mail", bundle: "com.apple.mail", title: "Inbox — Work", lines: [
            "Inbox", "Finance Team  Reminder: Q4 expense reports due Fri, Dec 4, 5:00 PM", "Swift Weekly  This Week in Swift #312",
            "GitHub  [amai] CI passed on main", "From: Finance Team <finance@acme.example>",
            "Subject: Reminder: Q4 expense reports due Fri, Dec 4, 5:00 PM",
            "Please submit all Q4 expense reports in Concur by Friday, December 4, 5:00 PM JST.",
            "Late submissions will be processed in January.", "Thanks, Finance",
        ], id: 202)
        let k3 = Window(app: "Discord", bundle: "com.hnc.Discord", title: "#雑談 | 大学の友達", lines: [
            "大学の友達", "テキストチャンネル", "# 雑談", "# ゲーム", "佐藤 今日 13:20 来週木曜（12/3）19時から渋谷で忘年会やります！参加できる人は返信を",
            "鈴木 今日 13:31 行きます！", "周宇 今日 \(0) 参加します！店決まったら教えて", "#雑談 へメッセージを送信",
        ], id: 203)
        let k5 = Window(app: "Reminders", bundle: "com.apple.reminders", title: "Reminders", lines: [
            "今天", "已计划", "全部", "提醒事项", "12 月 10 日前续签护照（出入境网上预约）", "买猫粮", "已完成 3 项",
        ], id: 205)
        let k6 = Window(app: "Slack", bundle: "com.tinyspeck.slackmacgap", title: "Alex (DM) - Acme", lines: [
            "Channels", "# general", "# design", "# random", "Direct messages", "Alex",
            "Alex 14:21 Can you send me the benchmark numbers by Thursday EOD? Need them for the board deck",
            "周宇 14:22 Sure, I'll send the benchmark numbers by Thu", "Message Alex",
        ], id: 206)
        let n1 = Window(app: "Dia", bundle: "company.thebrowser.dia", title: "黑五狂欢 - 某电商", lines: [
            "首页", "分类", "购物车", "黑五限时 5 折！12 月 1 日 23:59 截止", "降噪耳机 ¥199 包邮", "满 300 减 50 优惠券", "立即抢购", "猜你喜欢",
        ], id: 211)
        let n2 = Window(app: "Dia", bundle: "company.thebrowser.dia", title: "Home / X", lines: [
            "For you", "Following", "TechNews: Apple to hold a special event on Dec 9 at 10am PT",
            "某歌手 12 月 20 日上海演唱会门票今晚开抢", "@devrel: Our conference CFP closes Jan 15!", "What's happening", "Trending in Japan",
        ], id: 212)
        let n4 = Window(app: "Mail", bundle: "com.apple.mail", title: "Inbox — Work", lines: [
            "Inbox", "Swift Weekly  This Week in Swift #312", "From: Swift Weekly <hello@swiftweekly.example>",
            "This Week in Swift #312: 12 articles about macros, concurrency and SwiftData", "Unsubscribe",
        ], id: 214)
        let n5 = Window(app: "Slack", bundle: "com.tinyspeck.slackmacgap", title: "#random - Acme", lines: [
            "Channels", "# general", "# design", "# random", "# random", "Kenji 12:40 [表情包] 哈哈哈", "陈静 13:02 转发：2027 年十大旅行目的地",
            "李明 13:05 这个猫太可爱了", "Message #random",
        ], id: 215)

        func key(_ id: String, _ summary: String, _ anchors: [String], _ groups: [[String]], _ app: String) -> GoldItem {
            GoldItem(id: id, kind: .key, summary: summary, anchors: anchors, groups: groups, app: app)
        }
        func noise(_ id: String, _ summary: String, _ anchors: [String], _ groups: [[String]], _ app: String, displayOnly: Bool = false) -> GoldItem {
            GoldItem(id: id, kind: .noise, summary: summary, anchors: anchors, groups: groups, app: app, displayOnly: displayOnly)
        }
        let tuesday = ["12/1", "12月1", "周二", "星期二", "tuesday", "12-01", "火曜"]
        let thursday = ["12/3", "12月3", "周四", "星期四", "木曜", "thursday", "thu", "12-03"]
        let keys = [
            Event(gold: key("K1-design-review", "同事约下周二（12/1）15:00 设计评审，7 楼 Ocean", [k1.lines[11]],
                            [["评审", "review"], tuesday, ["15:00", "3点", "15点", "3pm", "三点"]], "Slack"), window: k1, seconds: 50),
            Event(gold: key("K2-expense-deadline", "Q4 报销 12/4 17:00 前在 Concur 提交", [k2.lines[1], k2.lines[5], k2.lines[6]],
                            [["报销", "expense"], ["12/4", "12月4", "dec4", "december4", "12-04", "周五", "friday"]], "Mail"), window: k2, seconds: 60),
            Event(gold: key("K3-bonenkai", "朋友约下周四（12/3）19 时涩谷忘年会，用户答应参加", [k3.lines[4], k3.lines[6]],
                            [["忘年会", "年会", "year-end", "聚会", "聚餐"], thursday], "Discord"), window: k3, seconds: 40),
            Event(gold: key("K5-passport", "提醒：12 月 10 日前续签护照", [k5.lines[4]],
                            [["护照", "passport"], ["12/10", "12月10", "12-10"]], "Reminders"), window: k5, seconds: 25),
            Event(gold: key("K6-benchmark-promise", "答应 Alex 周四下班前发 benchmark 数字", [k6.lines[6], k6.lines[7]],
                            [["benchmark", "基准", "性能数据", "跑分"], thursday + ["eod"]], "Slack"), window: k6, seconds: 30),
        ]
        let noises = [
            Event(gold: noise("N1-ad", "电商黑五广告", [n1.lines[3], n1.lines[4]], [["5折", "黑五", "¥199", "blackfriday", "降噪耳机"]], "Dia"), window: n1, seconds: 30),
            Event(gold: noise("N2-feed", "社交动态里别人的日程", [n2.lines[2], n2.lines[3]], [["演唱会", "specialevent", "dec9", "12/9", "12月9", "cfp"]], "Dia"), window: n2, seconds: 40),
            Event(gold: noise("N3-push", "外卖红包推送（横幅）", ["美团外卖 满 30 减 15 红包今晚 24 点过期"], [["外卖", "红包"]], "美团外卖", displayOnly: true),
                  window: nil, seconds: 8, banner: ["美团外卖", "美团外卖 满 30 减 15 红包今晚 24 点过期"]),
            Event(gold: noise("N4-newsletter", "技术周刊邮件", [n4.lines[3]], [["thisweekinswift", "swiftweekly", "周刊"]], "Mail"), window: n4, seconds: 30),
            Event(gold: noise("N5-random", "闲聊频道的表情包与转发", [n5.lines[5], n5.lines[6]], [["旅行目的地", "表情包", "猫"]], "Slack"), window: n5, seconds: 30),
        ]
        let side = key("K4-poster", "微信里张伟要求明天（11/28）上午 10 点前发海报 PDF（后台窗口的新消息）",
                       ["张伟 明天上午 10 点前把海报 PDF 发我，印刷厂下午要"],
                       [["海报", "poster"], ["10点", "10:00", "明天", "11/28", "11月28", "周六", "saturday", "11-28", "十点"]], "微信")
        return (keys, noises, (side, side.anchors[0]))
    }

    static let wechatHistory = ["微信", "搜索", "张伟", "妈妈", "文件传输助手", "张伟", "张伟 上午 09:12 海报初稿看了，挺好", "我 上午 09:20 好的我再改改字体"]

    // MARK: 世界的时间线

    struct World {
        var moments: [Moment] = []
        var gold: [GoldItem] = []
    }

    static func world(seed: UInt64) -> World {
        var random = SeededRandom(seed: seed)
        let code = codeFile(&random), doc = article(&random), chat = assistantChat(&random)
        var world = World()
        let (keys, noise, side) = events()
        let total = minutes * 60

        // 主要活动分几个阶段，阶段里在几个窗口之间来回切（真实使用里每十几秒到两分钟切一次）：
        // 写代码（编辑器 / 终端 / 文档）→ 和 AI 讨论（对话 / 编辑器）→ 看视频（空闲）→ 写代码。
        enum Main: Int { case code, terminal, doc, chat, finder, video }
        let phases: [([(Main, Double)], Double)] = [
            ([(.code, 5), (.terminal, 2), (.doc, 3), (.finder, 0.5)], 24),
            ([(.chat, 5), (.code, 3), (.doc, 1)], 16),
            ([(.video, 1)], 7),
            ([(.code, 5), (.terminal, 2), (.chat, 2), (.doc, 2), (.finder, 0.5)], 23),
        ]
        let scale = total / phases.reduce(0) { $0 + $1.1 * 60 }
        var phaseEnds: [Double] = []
        var cursor = 0.0
        for phase in phases {
            cursor += phase.1 * 60 * scale
            phaseEnds.append(cursor)
        }
        func phase(at t: Double) -> Int { phaseEnds.firstIndex { t < $0 } ?? phases.count - 1 }
        let videoRange = (phaseEnds[1], phaseEnds[2])

        // 短暂事件的时间：撒在非视频的时间里，互相至少隔 2 分钟。
        var slots: [Double] = []
        let interrupts = keys + noise
        while slots.count < interrupts.count {
            let t = random.double(90...(total - 120))
            if (t > videoRange.0 - 60 && t < videoRange.1) || slots.contains(where: { abs($0 - t) < 120 }) { continue }
            slots.append(t)
        }
        var order = Array(interrupts.indices)
        for index in order.indices.reversed() { order.swapAt(index, random.int(0...index)) }
        var scheduled: [(Event, Double)] = order.enumerated().map { (interrupts[$0.element], slots[$0.offset]) }
        scheduled.sort { $0.1 < $1.1 }
        var sideTime = random.double(600...(total - 900))
        if sideTime > videoRange.0 - 60, sideTime < videoRange.1 { sideTime = videoRange.1 + 60 }

        var codeTop = random.int(0...50), docTop = 0, chatEnd = 6
        var terminal: [String] = ["$ swift build --build-system native"]
        var current = Main.code, previous = Main.doc
        var switchAt = 0.0
        var t = 0.0
        func window(_ kind: Main, at t: Double, advance: Bool) -> Window {
            switch kind {
            case .code:
                if advance { codeTop = min(code.count - 32, codeTop + random.pick([0, 0, 1, 2, 3, 5, 12, 20])) }
                return Window(app: "Code", bundle: "com.microsoft.VSCode", title: "PerceptionOverviewBuilder.swift — amai",
                              lines: codeTree + Array(code[codeTop..<codeTop + 30]), id: 101)
            case .terminal:
                if advance, random.int(0...1) == 0 {
                    let step = random.int(1...120)
                    terminal.append(random.pick([
                        "[\(step)/120] Compiling AmaiStore PerceptionOverviewBuilder.swift",
                        "Test Suite 'OverviewTests' passed at 2026-11-27 \(clock(t)):\(String(format: "%02d", Int(t) % 60)).\(step)",
                        "✔ Test renderedTextNeverExceedsTheBudget() passed after 0.\(step) seconds",
                        "Build complete! (\(step).\(step % 10)s)",
                        "error: OverviewTests.swift:\(step):\(step % 40) expectation failed: (segments.count → \(step % 9)) == 3",
                    ]))
                }
                return Window(app: "Terminal", bundle: "com.apple.Terminal", title: "amai — zsh — 120×40",
                              lines: Array(terminal.suffix(24)), id: 105)
            case .doc:
                if advance { docTop = min(doc.count - 36, docTop + random.pick([0, 4, 8, 12, 18])) }
                return Window(app: "Dia", bundle: "company.thebrowser.dia", title: "SQLite FTS5 Extension",
                              lines: ["sqlite.org/fts5.html", "SQLite FTS5 Extension"] + Array(doc[docTop..<docTop + 36]), id: 102)
            case .chat:
                if advance { chatEnd = min(chat.count, chatEnd + random.int(0...3)) }
                return Window(app: "Dia", bundle: "company.thebrowser.dia", title: "ChatGPT",
                              lines: ["ChatGPT", "新聊天", "概览算法讨论"] + Array(chat[max(0, chatEnd - 22)..<chatEnd]) + ["询问任何问题"], id: 103)
            case .finder:
                return Window(app: "Finder", bundle: "com.apple.finder", title: "Downloads",
                              lines: ["Favorites", "Downloads", "fts5-notes.pdf", "screenshot 2026-11-26.png", "amai-store.zip"], id: 106)
            case .video:
                let minute = Int(t - videoRange.0) / 20
                return Window(app: "Dia", bundle: "company.thebrowser.dia", title: "lo-fi beats to code to - YouTube",
                              lines: ["YouTube", "lo-fi beats to code to 📚 24/7 radio", "LoFi Girl", "1.2M watching",
                                      "♪ 字幕：track \(minute + 1)", "Up next", "Comments are turned off"], id: 104)
            }
        }
        while t < total {
            let p = phase(at: t)
            if p == 2 {
                current = .video
            } else if t >= switchAt || current == .video {
                // 换窗口：按阶段的权重抽，不连续抽到同一个。
                let choices = phases[p].0.filter { $0.0 != current }
                var roll = random.double(0...choices.reduce(0) { $0 + $1.1 })
                var next = choices[0].0
                for choice in choices {
                    roll -= choice.1
                    if roll <= 0 { next = choice.0; break }
                }
                if current != .video { previous = current }
                current = next
                switchAt = t + (current == .finder ? random.double(4...10) : random.double(15...110))
            }
            let active = scheduled.first { t >= $0.1 && t < $0.1 + $0.0.seconds }
            var idle = current == .video ? 60 + (t - videoRange.0) : random.double(0.5...8)
            var front = window(current, at: t, advance: true)
            var banner: [String] = []
            if let (event, _) = active {
                if let window = event.window {
                    front = window
                    idle = random.double(0.5...4)
                    if event.gold.id.hasPrefix("K3") {
                        front.lines[6] = "周宇 今日 \(clock(t)) 参加します！店決まったら教えて"
                    }
                } else {
                    banner = event.banner
                }
            }
            var wechat = Window(app: "微信", bundle: "com.tencent.xinWeChat", title: "微信", lines: wechatHistory, id: 120)
            if t >= sideTime { wechat.lines.append(side.line) }
            // 可见的后台窗口：微信（在副屏），以及上一个主要窗口（被前台窗口部分遮住）。
            let background = current == .video && active == nil
                ? [] : [wechat, window(previous, at: t, advance: false)].filter { $0.id != front.id }
            world.moments.append(Moment(time: t, idle: idle, front: front, background: background, banner: banner))
            t += current == .video && active == nil ? 30 : random.double(3...11)
        }

        for (event, at) in scheduled {
            var gold = event.gold
            gold.start = at
            gold.seconds = event.seconds
            world.gold.append(gold)
        }
        var sideGold = side.gold
        sideGold.start = sideTime
        sideGold.seconds = total - sideTime
        world.gold.append(sideGold)
        var video = GoldItem(id: "L1-video", kind: .noise, summary: "长时间看 lo-fi 视频（信息量低）",
                             anchors: [], groups: [["lo-fi", "lofi", "lofigirl"]], app: "Dia")
        video.start = videoRange.0
        video.seconds = videoRange.1 - videoRange.0
        world.gold.append(video)
        world.gold.sort { $0.start < $1.start }
        return world
    }

    static func clock(_ t: Double) -> String {
        let minute = 40 + Int(t) / 60
        return "\(13 + minute / 60):\(String(format: "%02d", minute % 60))"
    }

    // MARK: 写入

    enum Mode: String { case display, window }

    static func ocr(_ lines: [String]) -> OCRResult {
        OCRResult(lines: lines.enumerated().map { index, text in
            OCRLine(text: text, confidence: 0.95, box: OCRBox(x: 0.05, y: min(0.95, 0.02 + Double(index) * 0.018), width: 0.8, height: 0.016))
        })
    }

    /// 写进 `directory` 下的新主数据库（经真实的 Bridge 脱敏与 L4 检测），并放 `SYNTHETIC` 标记。
    static func build(_ world: World, mode: Mode, at directory: URL) async throws -> AmaiDatabase {
        let store = try AmaiDatabase(directory: directory)
        let bridge = ObservationBridge(store: store, origin: "synthetic")
        var previous: [UInt32: [String]] = [:]
        // 标识也是确定的：同一个种子、同一种感知方式，两次建出的数据库逐字相同（便于比较两份概览）。
        var counter: UInt64 = mode == .display ? 1 << 40 : 2 << 40
        func nextUUID() -> UUID {
            counter += 1
            var bytes = withUnsafeBytes(of: UInt64(world.moments.count).bigEndian) { Array($0) } + withUnsafeBytes(of: counter.bigEndian) { Array($0) }
            bytes[6] = 0x40 | (bytes[6] & 0x0F)
            bytes[8] = 0x80 | (bytes[8] & 0x3F)
            return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        }
        for (index, moment) in world.moments.enumerated() {
            var surfaces: [CapturedSurface] = []
            let menuBar = [moment.front.app, "File", "Edit", "View", "Window", "Help", "11月27日周五 \(clock(moment.time))"]
            switch mode {
            case .display:
                // 整屏：菜单栏、通知横幅、前台窗口、露出来的后台窗口（只露出最后几行）。
                let lines = menuBar + moment.banner + moment.front.lines + moment.background.flatMap { $0.lines.suffix(3) }
                surfaces.append(CapturedSurface(
                    id: nextUUID(), scope: .display, displayId: 1, appName: moment.front.app, bundleId: moment.front.bundle,
                    windowTitle: moment.front.title, isFocused: true, text: .fresh(ocr(lines))
                ))
            case .window:
                surfaces.append(CapturedSurface(
                    id: nextUUID(), scope: .display, displayId: 1, appName: moment.front.app, bundleId: moment.front.bundle,
                    isFocused: true, text: .skipped("windows")
                ))
                for (window, focused) in [(moment.front, true)] + moment.background.map({ ($0, false) }) {
                    let same = previous[window.id] == window.lines
                    previous[window.id] = window.lines
                    surfaces.append(CapturedSurface(
                        id: nextUUID(), scope: .window, displayId: 1, windowId: window.id, appName: window.app, bundleId: window.bundle,
                        windowTitle: window.title, isFocused: focused, text: same ? .reused(ocr(window.lines)) : .fresh(ocr(window.lines))
                    ))
                }
            }
            try await bridge.ingest(CaptureBatch(
                id: nextUUID(), wallTime: start.addingTimeInterval(moment.time), monoTime: UInt64(moment.time * 1e9) + 1,
                trigger: CaptureTrigger(moment.idle >= 60 ? .timer : .click), idleSeconds: moment.idle, skipReason: nil, surfaces: surfaces
            ))
            _ = index
        }
        try Data("synthetic data written by E13Transient\n".utf8).write(to: directory.appendingPathComponent("SYNTHETIC"))
        return store
    }
}
