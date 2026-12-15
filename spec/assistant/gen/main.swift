// spec/assistant 的参照输出生成器：对一批确定的输入，输出现有 Swift 实现（AmaiCore + 助手里不碰数据库的部分）的结果。
// 用 swiftc 直接编译源码的副本，不改动也不链接正式包。见 build.sh。
//
// 输入全部在这个文件里（手写用例 + 固定种子的随机拼接），所以重新运行得到同样的向量。
// 浮点数一律写成 IEEE 754 的位模式（十进制字符串），比较时不经过十进制换算。
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: assistantref <输出目录>\n".data(using: .utf8)!)
    exit(2)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])

func json(_ any: Any) -> String {
    let data = try! JSONSerialization.data(withJSONObject: any, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    return String(decoding: data, as: UTF8.self)
}

func write(_ name: String, _ lines: [String]) {
    let text = lines.joined(separator: "\n") + "\n"
    try! text.write(to: outDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    print("\(name): \(lines.count)")
}

/// SplitMix64：固定种子，跨次运行结果相同。
struct RNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
    mutating func unit() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
}

func bits(_ d: Double) -> String { String(d.bitPattern) }
func fbits(_ f: Float) -> String { String(f.bitPattern) }
func null(_ value: Any?) -> Any { value ?? NSNull() }
func tz(_ id: String) -> TimeZone { TimeZone(identifier: id)! }
func iso(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
let utc = tz("UTC")
let zones = ["UTC", "Asia/Tokyo", "America/New_York", "Asia/Shanghai"]

// MARK: - strings.json

do {
    var system: [String: Any] = [:]
    for language in ["Chinese", "English", "Japanese"] {
        let builder = ContextBuilder(language: language, timeZone: utc)
        system[language] = ["memory": builder.systemPrompt(hasMemory: true), "noMemory": builder.systemPrompt(hasMemory: false)]
    }
    let configuration = AssistantSession.Configuration()
    let options = MemorySearchOptions()
    write("strings.json", [json([
        "systemPrompt": system,
        "screenHeader": MemoryRecall.screenHeader,
        "screenshotBlocked": ScreenLook.describe(.blocked(reason: "excludedApp")),
        "screenshotDenied": ScreenLook.describe(.screenRecordingDenied),
        "screenshotUnavailable": ScreenLook.describe(.unavailable("capture failed")),
        "withheldLine": EgressGate.withheldLine,
        "sameDayWords": MemoryRecall.sameDayWords,
        "defaultTokenBudget": MemoryRecall.defaultTokenBudget,
        "searchLimit": MemoryRecall.searchLimit,
        "relativeFloor": bits(MemoryRecall.relativeFloor),
        "rangeDayCharacters": MemoryRecall.rangeDayCharacters,
        "observationLimit": MemoryRecall.observationLimit,
        "selectionLimit": ContextBuilder.selectionLimit,
        "screenTextLimit": ContextBuilder.screenTextLimit,
        "recentTextLimit": ContextBuilder.recentTextLimit,
        "maxRecentStates": ContextBuilder.maxRecentStates,
        "sameScreenThreshold": bits(ScreenTextSimilarity.sameScreenThreshold),
        "maxDays": DateMentions.maxDays,
        "maxRangeDays": DateMentions.maxRangeDays,
        "session": [
            "maxTokens": configuration.maxTokens, "temperature": fbits(configuration.temperature),
            "maxHistoryCharacters": configuration.maxHistoryCharacters,
            "preparedContextMaxAge": bits(configuration.preparedContextMaxAge),
            "memoryTokenBudget": configuration.memoryTokenBudget,
            "transientRetryDelay": bits(configuration.transientRetryDelay), "maxRetryAfter": bits(configuration.maxRetryAfter),
        ] as [String: Any],
        "search": [
            "maxResults": options.maxResults, "minScore": bits(options.minScore), "vectorWeight": bits(options.vectorWeight),
            "textWeight": bits(options.textWeight), "candidateMultiplier": options.candidateMultiplier,
            "mmrLambda": bits(options.mmrLambda), "halfLifeDays": bits(options.halfLifeDays), "decayFloor": bits(options.decayFloor),
            "vectorMinZ": bits(options.vectorMinZ), "embeddingTimeout": bits(options.embeddingTimeout),
        ] as [String: Any],
    ] as [String: Any])])
}

// MARK: - text.jsonl

let textSamples: [String] = [
    "", " ", "hello", "Hello, World! 123", "我的论文投到哪里了？", "  前后空白\n第二行  ", "第一行\r\n第二行", "a\u{2028}b",
    "ＡＢＣ１２３ ｶﾀｶﾅ", "e\u{301}cole café", "👨‍👩‍👧‍👦 family 👍🏽", "🇯🇵🇺🇸 flags", "क्षत्रिय नमस्ते", "ﾐｰﾃｨﾝｸﾞ",
    "Ⅻ ½ ² ٣ ໓", "İstanbul ß ẞ", "\t\ttab\u{000B}vt", String(repeating: "长", count: 80), String(repeating: "a", count: 59) + "👍🏽x",
    String(repeating: "x", count: 60), String(repeating: "y", count: 61), "line1\n\nline3", "\n\nleading newlines\nx", "x\u{200B}\u{200B}",
    "\u{0085}next line", "\r\nCRLF first\r\n", "a\rb\nc", "mixed 中文 English 日本語テキスト 123", "😀😃😄😁😆😅😂🤣🥲☺️😊",
    "x\u{0308}\u{0301}y", "\u{FEFF}bom", "Hangul 한국어 ᄀ\u{1161}\u{11A8}", "Lumen 放弃 CloudKit，因为要支持安卓", "- 09:00–12:10 标题 — 摘要",
]

do {
    var rng = RNG(state: 0xA55E_0001)
    var samples = textSamples
    for _ in 0..<120 {
        var s = ""
        for _ in 0..<(1 + rng.below(5)) {
            s += rng.pick(textSamples)
            s += rng.pick(["", " ", "\n", "\r\n", "\u{2028}", "，", "\t"])
        }
        samples.append(s)
    }
    var lines: [String] = []
    for s in samples {
        lines.append(json([
            "kind": "text", "text": s, "count": s.count, "tokens": MemoryRecall.tokens(s), "normalize": MemoryHybridText.normalize(s),
            "title": ChatSessionStore.title(from: s), "clip5": ContextBuilder.clip(s, 5), "clip60": ContextBuilder.clip(s, 60),
            "replaceNewline": s.replacingOccurrences(of: "\n", with: " "), "replaceArrow": s.replacingOccurrences(of: "\n", with: " ⏎ "),
            "trimmed": s.trimmingCharacters(in: .whitespacesAndNewlines),
        ] as [String: Any]))
    }
    let screens = [
        "", "a", "func runTurn\nlet checkpoint\nthrow error", "func runTurn\nlet checkpoint\nthrow error\nx", "func  runTurn\nlet\tcheckpoint\nthrow error",
        "完全不同的一屏\n另一个文件", "only one line", "only one line\r\nsecond", "a\nb\nc", "line one\nline two\nline three\nline four\nline five\nline six\nline seven\nline eight\nline nine\nline ten",
        "line one\nline two\nline three\nline four\nline five\nline six\nline seven\nline eight\nline nine\nline 10",
        "只读 MCP Server\n授权分区", "只读 MCP Server\n授权分区\n第三行", "x\u{2028}yy\u{2028}zz", "👍🏽\n👍🏽👍🏽\ne\u{301}e\u{301}",
    ]
    for (i, a) in screens.enumerated() {
        for b in screens[i...] {
            lines.append(json([
                "kind": "similarity", "a": a, "b": b, "similarity": bits(ScreenTextSimilarity.similarity(a, b)),
                "same": ContextBuilder.isSameScreenText(a, b), "same07": ContextBuilder.isSameScreenText(a, b, threshold: 0.7),
            ] as [String: Any]))
        }
    }
    write("text.jsonl", lines)
}

// MARK: - dates.jsonl

let handwrittenQuestions: [String] = [
    "我在 2026-11-06 那天主要做了什么？", "11月6日和11月7号做了什么", "2026年11月6日的会议", "昨天和今天分别做了什么", "大前天做了什么",
    "what did I do yesterday?", "昨日は何をした？", "周一做了什么", "上周五做了什么", "12月25日做了什么", "6 天前我在忙什么", "3天之前做了什么",
    "What did I do 10 days ago?", "5日前に何をした？", "What was I doing on the afternoon of November 11th?", "what happened on Nov 6, 2026",
    "the 6th of November", "先週の金曜日に何をした？", "今週の月曜は？", "金曜日の午後", "What did I do last Friday?", "this Monday", "on Wednesday",
    "这周三做了什么", "may I ask about 3 services", "用了 3 天才做完", "这周做了哪些事", "what did I work on last week", "过去 3 天的进展",
    "Lumen 的同步方案是什么？用了 3 个服务", "1/2 的概率是多少", "２０２６年１１月６日", "１１月６日", "１０ days ago", "ſep 5", "Sep 5", "SEPTEMBER 5TH, 2025",
    "sept. 5", "novſ 5", "nov 31", "feb 29", "Feb 29, 2027", "Feb 29, 2028", "2026/2/30", "2026.11.6", "2026 - 11 - 06", "11 月 6 号", "11 月 6", "年11月6日",
    "2025年12月31日", "x11月6日", "1211月6日", "the 3rd of may", "may 3rd", "May the 4th", "in march 3 2025", "monday tuesday", "Mondays", "lastmonday",
    "last  friday", "on sunday", "this sunday", "先々週の水曜", "今週の日曜日", "日曜", "上上周三", "上周日", "这周天", "本周六", "星期天", "礼拜三", "周日和周六",
    "前天", "大前天和前天", "一昨日", "おととい", "day before yesterday", "last night", "tonight", "this morning", "今早", "今晚", "昨晚", "今日は",
    "the day before yesterday and yesterday", "最近7天", "近 30 天", "前3天", "这3天", "过去0天", "past 3 days", "last 20 days", "この3日間", "過去 10 日間",
    "这几天", "最近几天", "前几天", "past few days", "last few days", "ここ数日", "这个星期", "上个星期", "this week", "last week and this week", "今週", "先週",
    "上周的周五", "this week on friday", "3 days ago and 2 days ago and yesterday and today", "11/6", "6 Nov", "06 november 2025", "Nov 6th 2025", "nov6",
    "november", "12天前", "99 days ago", "0 天前", "100天前", "3 days agoX", "Yesterday!", "YESTERDAY", "TODAY", "日本の金曜日", "金曜", "火曜日と水曜日",
    "上周五和上周四和上周三和上周二", "1月1日", "2月29日", "12月31日", "13月1日", "0月5日", "11月0日", "11月32日", "１１月6日", "١١ days ago", "the 1st",
    "1st of jan", "jan 1st, 2027", "dec 31st", "Dec. 25", "decimal 5", "mayday 5", "may 5 is ok", "in 2026-13-01", "2026-02-29", "2028-02-29", "ſunday",
    "laſt friday", "laſt week", "thiſ week", "\u{212A}", "Ｎｏｖ 6", "nov 6th, ２０２５", "nov 6, 2025年", "日曜日と月曜日と火曜日と水曜日", "昨天前天大前天今天",
    "这周和上周", "上周和这周", "11月6日到11月8日", "从 11 月 1 号开始", "on friday last week", "last friday this friday", "fridays", "friday's meeting",
    "monday-tuesday", "monday_tuesday", "Nov_6", "Nov-6", "6-nov", "café nov 6", "señor nov 6", "über friday", "née monday", "10.11.6", "2026年11月6号",
    "2026 年 11 月 6 日", "26年11月6日", "02026-11-06", "11月 6日 下午", "11 月 6 日和 2026-11-07 和昨天", "today today today", "今天今天", "今日今日",
    "上周三的事和这周三的事", "最近几天和这周", "前几天 last week", "过去五天", "past 3 days and last week", "這週", "上週五", "周八", "星期", "礼拜",
    "", "   ", "😀 yesterday 😀", "yesterday\nand\ntoday", "e\u{301} yesterday", "\u{0130}stanbul yesterday",
]

let dateNows: [Date] = [
    iso("2026-11-11T12:00:00Z"), iso("2026-11-09T00:30:00Z"), iso("2026-11-15T23:30:00Z"), iso("2027-01-01T03:00:00Z"),
    iso("2028-02-29T12:00:00Z"), iso("2028-03-01T01:00:00Z"),
]

func dateLine(_ text: String, _ now: Date, _ zone: String) -> String {
    let timeZone = tz(zone)
    let result = DateMentions.parse(text, now: now, timeZone: timeZone)
    func name(_ d: Date) -> String { MemoryDirectory.dayName(for: d, timeZone: timeZone) }
    return json([
        "text": text, "now": now.timeIntervalSince1970, "tz": zone, "days": result.days.map(name),
        "range": null(result.range.map { [name($0.lowerBound), name($0.upperBound)] }),
    ] as [String: Any])
}

do {
    var lines: [String] = []
    for text in handwrittenQuestions {
        for now in dateNows {
            for zone in zones { lines.append(dateLine(text, now, zone)) }
        }
    }
    let fragments = [
        "昨天", "今天", "前天", "大前天", "11月6日", "2026-11-06", "上周五", "周三", "这周", "上周", "过去 3 天", "3 天前", "yesterday", "today",
        "last friday", "this monday", "on sunday", "Nov 6", "6th of november", "10 days ago", "先週の金曜日", "今週の月曜", "昨日", "一昨日", "5日前",
        "この3日間", "这几天", "past few days", "last week", "this week", "那天", "做了什么", "and", "和", " ", "，", "？", "论文", "Lumen", "3", "12月",
        "25日", "may", "sept", "the", "of", "ſ", "Ｎ", "１", "\n", "😀",
    ]
    var rng = RNG(state: 0xDA7E_0002)
    for _ in 0..<800 {
        var text = ""
        for _ in 0..<(1 + rng.below(6)) { text += rng.pick(fragments) + rng.pick(["", " ", " ", "的"]) }
        lines.append(dateLine(text, rng.pick(dateNows).addingTimeInterval(Double(rng.below(86_400))), rng.pick(zones)))
    }
    write("dates.jsonl", lines)
}

// MARK: - hybrid.jsonl

do {
    var rng = RNG(state: 0x4B1D_0003)
    var lines: [String] = []
    let words = ["同步", "冲突", "论文", "跑步", "邮件", "lumen", "orbit", "会议", "显示", "旅馆", "cloudkit", "安卓", "4k", "3200"]
    let now = iso("2026-11-11T12:00:00Z")
    func terms(_ count: Int) -> String { (0..<count).map { _ in rng.pick(words) }.joined(separator: " ") }
    func score(_ allowOne: Bool) -> Double {
        switch rng.below(10) {
        case 0: return allowOne ? 1 : 0.999
        case 1: return Double(rng.below(11)) / 10
        case 2: return 0
        default: return rng.unit()
        }
    }
    // select：融合、门槛、衰减、排序、MMR。
    for round in 0..<400 {
        let count = 1 + rng.below(round < 40 ? 4 : 45)
        var merged: [Int64: MemoryIndex.Candidate] = [:]
        var candidates: [[String: Any]] = []
        let vectorUsed = rng.chance(60)
        for i in 0..<count {
            let id = Int64(i * 3 + rng.below(3))
            if merged[id] != nil { continue }
            let day: Date? = rng.chance(50) ? now.addingTimeInterval(-86_400 * Double(rng.below(200)) - Double(rng.below(3) * 3600)) : nil
            let keyword: Double? = rng.chance(70) ? score(true) : nil
            let vector: Double? = vectorUsed && rng.chance(80) ? score(true) : nil
            let row = MemoryIndex.ChunkRow(id: id, heading: "", day: day, terms: terms(1 + rng.below(5)))
            merged[id] = MemoryIndex.Candidate(row: row, keyword: keyword, vector: vector)
            candidates.append([
                "id": id, "terms": row.terms, "day": null(day?.timeIntervalSince1970), "keyword": null(keyword.map(bits)),
                "vector": null(vector.map(bits)),
            ])
        }
        var options = MemorySearchOptions()
        options.now = now
        options.maxResults = rng.pick([1, 3, 6, 10, 50])
        if rng.chance(20) { options.mmrLambda = rng.pick([0.0, 0.5, 1.0]) }
        let selected = MemoryIndex.select(merged, vectorUsed: vectorUsed, options: options)
        lines.append(json([
            "kind": "select", "candidates": candidates, "vectorUsed": vectorUsed, "now": now.timeIntervalSince1970,
            "maxResults": options.maxResults, "mmrLambda": bits(options.mmrLambda),
            "selected": selected.map { ["id": $0.candidate.row.id, "score": bits($0.score), "ranking": bits($0.ranking)] as [String: Any] },
        ] as [String: Any]))
    }
    // keywordScore。
    let headings = ["", "Lumen", "论文", "Lumen 的同步功能", "2026-11-10", "Orbit 会议", "ＡＢＣ"]
    for _ in 0..<200 {
        let rank: Double = rng.pick([-rng.unit() * 20, rng.unit() * 5, 0, .infinity, -.infinity, -1e-9])
        let query = (0..<(1 + rng.below(5))).map { _ in rng.pick(words) }
        let row = MemoryIndex.ChunkRow(id: 1, heading: rng.pick(headings), day: nil, terms: terms(rng.below(8)))
        lines.append(json([
            "kind": "keywordScore", "rank": bits(rank), "terms": query, "chunkTerms": row.terms, "heading": row.heading,
            "score": bits(MemoryIndex.keywordScore(rank: rank, terms: query, chunk: row)),
        ] as [String: Any]))
    }
    // calibrate。
    let ranges: [ClosedRange<Float>] = [0.30...0.62, 0.1...0.9, 0.5...0.5, 0.2...0.205]
    for _ in 0..<150 {
        let count = rng.pick([0, 1, 5, 29, 30, 31, 60, 120])
        let scored = (0..<count).map { (Int64($0), rng.unit() * 1.2 - 0.2) }
        let range = rng.pick(ranges)
        var options = MemorySearchOptions()
        options.vectorMinZ = rng.pick([1.5, 0, 3])
        lines.append(json([
            "kind": "calibrate", "scored": scored.map { ["id": $0.0, "cosine": bits($0.1)] as [String: Any] },
            "low": fbits(range.lowerBound), "high": fbits(range.upperBound), "minZ": bits(options.vectorMinZ),
            "result": MemoryIndex.calibrate(scored, range: range, options: options).map { ["id": $0.0, "score": bits($0.1)] as [String: Any] },
        ] as [String: Any]))
    }
    // decay、bm25、linear。
    for _ in 0..<150 {
        var options = MemorySearchOptions()
        options.now = now
        if rng.chance(20) { options.halfLifeDays = rng.pick([0, 1, 7, 365]) }
        let day: Date? = rng.chance(90) ? now.addingTimeInterval(rng.unit() * -86_400 * 1000 + 86_400) : nil
        lines.append(json([
            "kind": "decay", "day": null(day?.timeIntervalSince1970), "now": now.timeIntervalSince1970,
            "halfLifeDays": bits(options.halfLifeDays), "value": bits(MemoryIndex.decay(day: day, options: options)),
        ] as [String: Any]))
    }
    for rank in [-3.0, 0, .infinity, -.infinity, -9, -1, 0.5, 2, -1e-12, 1e10, -1e10, .nan] {
        lines.append(json(["kind": "bm25", "rank": bits(rank), "value": bits(MemoryIndex.score(bm25: rank))] as [String: Any]))
    }
    for _ in 0..<60 {
        let cosine = rng.unit() * 1.4 - 0.2
        let range = rng.pick(ranges)
        lines.append(json([
            "kind": "linear", "cosine": bits(cosine), "low": fbits(range.lowerBound), "high": fbits(range.upperBound),
            "value": bits(MemoryIndex.linear(cosine, range: range)),
        ] as [String: Any]))
    }
    // diversify。
    for _ in 0..<150 {
        let count = rng.below(60)
        var ranking = 0.0
        let items = (0..<count).map { i -> (candidate: MemoryIndex.Candidate, score: Double, ranking: Double) in
            ranking = rng.chance(30) ? ranking : rng.unit()
            let row = MemoryIndex.ChunkRow(id: Int64(i), heading: "", day: nil, terms: terms(rng.below(5)))
            return (MemoryIndex.Candidate(row: row, keyword: nil, vector: nil), ranking, ranking)
        }
        let lambda = rng.pick([0.7, 0.0, 1.0, 0.5])
        let limit = rng.pick([0, 1, 6, 50])
        lines.append(json([
            "kind": "diversify", "items": items.map { ["id": $0.candidate.row.id, "terms": $0.candidate.row.terms, "ranking": bits($0.ranking)] as [String: Any] },
            "lambda": bits(lambda), "limit": limit,
            "selected": MemoryIndex.diversify(items, lambda: lambda, limit: limit).map(\.candidate.row.id),
        ] as [String: Any]))
    }
    write("hybrid.jsonl", lines)
}

// MARK: - context.jsonl

let credential = "sk-ant-api03-abcdefghijklmnopqrstuv"
func makeFocus(_ app: String?, _ bundle: String?, _ title: String?, _ selection: String?) -> FocusSnapshot {
    FocusSnapshot(appName: app, bundleId: bundle, pid: 1, windowTitle: title, selectedText: selection, accessibilityGranted: true)
}

func encodeFocus(_ f: FocusSnapshot?) -> Any {
    guard let f else { return NSNull() }
    return ["app": null(f.appName), "bundle": null(f.bundleId), "title": null(f.windowTitle), "selection": null(f.selectedText)]
}

func encodeState(_ s: RecentTextState) -> [String: Any] {
    ["firstSeen": s.firstSeen.timeIntervalSince1970, "lastSeen": s.lastSeen.timeIntervalSince1970, "app": null(s.appName), "title": null(s.windowTitle), "text": s.text]
}

do {
    var rng = RNG(state: 0xC0DE_0004)
    let t0 = Date(timeIntervalSince1970: 1_792_378_800)
    let screens: [String?] = [
        nil, "", "func runTurn\nlet checkpoint\nthrow error", "周五的会议改到三点\n密码：hunter2\n记得带电脑", "token \(credential) here\r\nnext line",
        "e\u{301}\u{2028}second", "GitHub\nalice@example.com",
    ]
    let longScreens = [String(repeating: "很长的屏幕文字。", count: 400), String(repeating: "👍🏽", count: 3001)]
    let selections: [String?] = [nil, "", "let x = 1", "export ANTHROPIC_API_KEY=\(credential)", "密码：hunter2", "a\r\nb\nc"]
    let longSelection = String(repeating: "选", count: 4001) + "尾"
    let titles: [String?] = [nil, "", "AgentSession.swift", "dashboard?token=\(credential) — Safari", "Personal vault", "标题 \"引号\""]
    let apps: [(String?, String?)] = [
        (nil, nil), ("Xcode", "com.apple.dt.Xcode"), ("1Password", "com.1password.1password"), ("Terminal", "com.apple.Terminal"), ("Notes", nil),
    ]
    let recentTexts = ["只读 MCP Server\n授权分区", "page text", "密码：hunter2", String(repeating: "近", count: 501), "a\r\nb\nc", "token \(credential)"]
    var lines: [String] = []
    for round in 0..<260 {
        var context = ContextBuilder.LiveContext(time: t0.addingTimeInterval(Double(rng.below(86_400 * 30))))
        if round % 9 != 0 {
            let (app, bundle) = rng.pick(apps)
            context.focus = makeFocus(app, bundle, rng.pick(titles), rng.chance(5) ? longSelection : rng.pick(selections))
        }
        context.screenText = rng.chance(5) ? rng.pick(longScreens) : rng.pick(screens)
        context.screenUnchanged = rng.chance(15)
        if rng.chance(15) { context.blockedReason = rng.pick(["excludedApp", "secureInput"]) }
        for i in 0..<(rng.chance(50) ? rng.below(7) : 0) {
            let seen = context.time.addingTimeInterval(-Double(600 - i * 60))
            context.recent.append(RecentTextState(
                firstSeen: seen, lastSeen: seen, appName: rng.chance(80) ? rng.pick(["Safari", "微信", "Mail"]) : nil,
                windowTitle: rng.pick(titles), text: rng.pick(recentTexts), source: .ocr
            ))
        }
        let zone = zones[round % zones.count]
        let language = rng.pick(["Chinese", "English"])
        let screens = rng.chance(70)
        let builder = ContextBuilder(language: language, timeZone: tz(zone), screensUserInput: screens)
        let block = builder.contextBlock(context)
        var messages: [[String: Any]] = []
        for _ in 0..<3 {
            let memory: String? = rng.pick([nil, "", "- 正在准备学会发表\n- 银行卡验证码 482913", "Entries found:\n- [work › Lumen, 2026-11-06] 放弃 CloudKit \(credential)", "a\r\nb"])
            let note: String? = rng.pick([nil, "", ScreenLook.describe(.screenRecordingDenied)])
            let question = rng.pick([
                "这段代码做什么？", "帮我看看这个配置\napi_key = abc123\n为什么连不上 \(credential)", "How should I store passwords safely?",
                "What makes a password strong?", "密码：hunter2", "  ", "a\r\nb",
            ])
            messages.append([
                "memory": null(memory), "screenNote": null(note), "question": question,
                "output": builder.userMessage(contextBlock: block, memory: memory, screenNote: note, question: question),
                "screenedQuestion": builder.screenedQuestion(question),
            ])
        }
        lines.append(json([
            "context": [
                "time": context.time.timeIntervalSince1970, "focus": encodeFocus(context.focus), "screenText": null(context.screenText),
                "screenUnchanged": context.screenUnchanged, "blockedReason": null(context.blockedReason), "recent": context.recent.map(encodeState),
            ] as [String: Any],
            "tz": zone, "language": language, "screensUserInput": screens, "block": block, "messages": messages,
        ] as [String: Any]))
    }
    write("context.jsonl", lines)
}

// MARK: - 假的记忆来源

struct SourceError: Error {}

final class FakeSource: AssistantMemorySource, @unchecked Sendable {
    let categories: Set<MemoryCategory>
    let readsScreenHistory: Bool
    let timeZone: TimeZone
    var hits: [RecallHit] = []
    var dayHits: [String: [RecallHit]] = [:]
    var timelines: [String: DayTimeline] = [:]
    var seen: [RecalledObservation] = []

    init(categories: Set<MemoryCategory>, screen: Bool, timeZone: TimeZone) {
        self.categories = categories
        readsScreenHistory = screen
        self.timeZone = timeZone
    }

    func prepare() async {}

    func searchForRecall(_ query: String, limit: Int, now: Date, days: ClosedRange<Date>?) async throws -> [RecallHit] {
        if let days { return dayHits[MemoryDirectory.dayName(for: days.lowerBound, timeZone: timeZone)] ?? [] }
        return hits
    }

    func timeline(on date: String) async throws -> DayTimeline {
        guard let timeline = timelines[date] else { throw SourceError() }
        return timeline
    }

    func observations(matching query: String, days: ClosedRange<Date>?, limit: Int) async -> [RecalledObservation] {
        Array(seen.prefix(limit))
    }

    func encode() -> [String: Any] {
        [
            "categories": categories.map(\.rawValue).sorted(), "readsScreenHistory": readsScreenHistory,
            "hits": hits.map(encodeHit), "dayHits": dayHits.mapValues { $0.map(encodeHit) },
            "timelines": timelines.mapValues { t in
                [
                    "date": t.date, "exists": t.exists, "summary": null(t.summary), "userNotes": t.userNotes,
                    "entries": t.entries.map { e in
                        ["start": e.start, "end": e.end, "title": e.title, "summary": e.summary, "confidence": null(e.confidence.map(bits)), "lowConfidence": e.lowConfidence] as [String: Any]
                    },
                ] as [String: Any]
            },
            "observations": seen.map { o in
                ["id": o.id, "firstSeen": o.firstSeen.timeIntervalSince1970, "lastSeen": o.lastSeen.timeIntervalSince1970, "app": null(o.app), "title": null(o.windowTitle), "excerpt": o.excerpt] as [String: Any]
            },
        ]
    }
}

func encodeHit(_ h: RecallHit) -> [String: Any] {
    [
        "kind": h.kind.rawValue, "id": null(h.id), "category": h.category.rawValue, "file": h.file, "section": h.section, "content": h.content,
        "date": null(h.date), "sources": h.sources, "score": bits(h.score), "privacyLevel": null(h.privacyLevel?.rawValue), "evidence": h.evidence,
    ]
}

func encodeSource(_ s: MemorySource) -> [String: Any] {
    ["category": s.category.rawValue, "file": s.file, "section": null(s.section), "date": null(s.date)]
}

/// 合成的记忆库：几天的时间线、几条长期记忆、几条屏幕文字。
func makeSource(_ rng: inout RNG, categories: Set<MemoryCategory>, screen: Bool, timeZone: TimeZone, reference: Date) -> FakeSource {
    let source = FakeSource(categories: categories, screen: screen, timeZone: timeZone)
    let titles = ["提交 CHI 论文", "回复邮件", "调试 Lumen 的同步冲突", "给妈妈订了抹茶生日蛋糕", "整理 Orbit 标注数据", "Stripe prorations 调研", "午饭", "写周报"]
    let summaries = ["", "在投稿系统里上传了终稿。", "决定放弃 CloudKit", "多行\n摘要", "含 \r\n 的摘要"]
    var dayNames: [String] = []
    for back in 0..<12 {
        let day = reference.addingTimeInterval(-86_400 * Double(back))
        let name = MemoryDirectory.dayName(for: day, timeZone: timeZone)
        dayNames.append(name)
        if rng.chance(15) { continue }  // 读不到：timeline 抛错
        if rng.chance(10) {
            source.timelines[name] = DayTimeline(date: name, exists: false, entries: [], summary: nil, userNotes: "")
            continue
        }
        let count = rng.pick([0, 1, 2, 3, 8, 8, 40])
        var entries: [TimelineEntry] = []
        for i in 0..<count {
            let h = 6 + i * 16 / max(count, 1)
            let start = String(format: "%02d:%02d", h, (i * 7) % 60)
            let end = String(format: "%02d:%02d", h, (i * 7 + 5) % 60)
            let confidence: Double? = rng.chance(80) ? rng.pick([0.9, 0.4, 0.5]) : nil
            entries.append(TimelineEntry(
                start: start, end: end, title: rng.pick(titles) + (rng.chance(50) ? " 第 \(i) 批" : ""), summary: rng.pick(summaries),
                confidence: confidence, lowConfidence: confidence.map { $0 < 0.5 } ?? false
            ))
        }
        let summary: String? = rng.chance(40) ? rng.pick(["这一天主要在写论文。", "", String(repeating: "很长的日终摘要。", count: 46), "两行\n摘要"]) : nil
        let notes = rng.chance(30) ? rng.pick(["记得买牛奶", "手写\n两行"]) : ""
        source.timelines[name] = DayTimeline(date: name, exists: !entries.isEmpty || summary != nil || !notes.isEmpty, entries: entries, summary: summary, userNotes: notes)
        // 这一天里按问题排出的片段：内容与某些片段对得上。
        var hits: [RecallHit] = []
        for entry in entries where rng.chance(30) {
            hits.append(RecallHit(
                kind: .activity, id: "a-\(name)-\(entry.start)", category: .daily, file: "daily/\(name).md", section: "",
                content: "\(entry.start)–\(entry.end) \(entry.title)" + (entry.summary.isEmpty ? "" : " — \(entry.summary)"),
                date: name, sources: [name], score: rng.unit()
            ))
        }
        if rng.chance(20) {
            hits.append(RecallHit(kind: .activity, id: "a-x-\(name)", category: .daily, file: "daily/\(name).md", section: "", content: "不匹配任何片段", date: name, sources: [name], score: 0.9))
        }
        source.dayHits[name] = hits.sorted { $0.score > $1.score }
    }
    // 混合检索的结果。
    let memoryTexts = [
        ("work", "Lumen", "Lumen 放弃 CloudKit，因为要支持安卓"), ("work", "论文", "论文投到了 CHI 2027"), ("health", "", "每周跑步三次，膝盖有旧伤"),
        ("health", "基本指标", "身高 175 cm"), ("finance", "", "买显示器花了 3200 元"), ("social", "王芳", "王芳是 Lumen 的设计师\n每周二一起评审"),
        ("goals", "", "Lumen, 放弃 CloudKit：因为要支持安卓！"), ("general", "", "喜欢喝抹茶"),
    ]
    let hitCount = rng.pick([0, 1, 3, 6, 12])
    var hits: [RecallHit] = []
    for i in 0..<hitCount {
        if rng.chance(35) {
            let name = rng.pick(dayNames)
            let title = rng.pick(titles)
            hits.append(RecallHit(
                kind: .activity, id: rng.chance(90) ? "act-\(i)" : nil, category: .daily, file: "daily/\(name).md", section: "",
                content: "09:00–10:00 \(title)", date: rng.chance(90) ? name : nil, sources: rng.chance(80) ? [name] : [], score: rng.unit(),
                privacyLevel: rng.pick([nil, .personal, .sensitive])
            ))
        } else {
            let (category, section, text) = rng.pick(memoryTexts)
            let sourceDays = rng.chance(60) ? [rng.pick(dayNames), rng.pick(dayNames)] : []
            hits.append(RecallHit(
                kind: .memory, id: rng.chance(85) ? "mem-\(i)" : nil, category: MemoryCategory(rawValue: category)!, file: "\(category).md",
                section: section, content: text, date: sourceDays.max(), sources: sourceDays, score: rng.unit(),
                privacyLevel: rng.pick([nil, .shareable, .personal, .sensitive, .restricted]),
                evidence: rng.chance(40) ? ["\(rng.pick(dayNames)) 09:00–10:00 \(rng.pick(titles))", "\(rng.pick(dayNames)) 11:00–12:00 午饭"].prefix(1 + rng.below(2)).map { $0 } : []
            ))
        }
    }
    source.hits = rng.chance(85) ? hits.sorted { $0.score > $1.score } : hits
    if screen {
        for i in 0..<rng.pick([0, 1, 3]) {
            let first = reference.addingTimeInterval(-Double(rng.below(86_400 * 5)))
            source.seen.append(RecalledObservation(
                id: "obs-\(i)", firstSeen: first, lastSeen: first.addingTimeInterval(rng.pick([0, 59, 60, 900])),
                app: rng.pick([nil, "Safari", ""]), windowTitle: rng.pick([nil, "Stripe Docs", ""]),
                excerpt: rng.pick(["Stripe prorations guide", "两行\n摘录", "proration_behavior create_prorations"])
            ))
        }
    }
    return source
}

func runSync<T>(_ body: @escaping () async -> T) -> T {
    let box = UnsafeMutablePointer<T?>.allocate(capacity: 1)
    box.initialize(to: nil)
    let done = DispatchSemaphore(value: 0)
    Task {
        box.pointee = await body()
        done.signal()
    }
    done.wait()
    let value = box.pointee!
    box.deallocate()
    return value
}

// MARK: - recall.jsonl

let recallQuestions: [String] = [
    "我昨天做了什么？", "11 月 9 日晚上我订了什么？", "那天还做了什么？", "这周做了哪些事", "过去 3 天的进展", "论文投到哪里了", "上周五和昨天都做了什么",
    "what did I do on Nov 6", "Stripe 的 prorations 是怎么算的", "今天", "前天做了什么", "我最近锻炼了吗", "那后来呢？", "last week", "这几天在忙什么",
    "大前天、前天、昨天", "the same day?", "11月10日", "上周", "为什么放弃 CloudKit？",
]

do {
    var rng = RNG(state: 0x2EC0_0005)
    var lines: [String] = []
    let allCategories: [Set<MemoryCategory>] = [
        Set(MemoryCategory.allCases), [.work, .daily], [.work], [.daily], [], [.health, .social, .daily],
    ]
    let nows = [iso("2026-11-11T12:00:00Z"), iso("2026-11-15T23:30:00Z"), iso("2026-11-09T00:30:00Z")]
    for round in 0..<300 {
        let zone = zones[round % zones.count]
        let timeZone = tz(zone)
        let now = rng.pick(nows)
        let categories = rng.pick(allCategories)
        let screen = rng.chance(50)
        let source = makeSource(&rng, categories: categories, screen: screen, timeZone: timeZone, reference: now)
        let budget = rng.pick([4096, 4096, 600, 300, 120, 60, 30, 0])
        let recall = MemoryRecall(source: source, timeZone: timeZone, tokenBudget: budget)
        let question = rng.pick(recallQuestions)
        let previousQuestion: String? = rng.chance(40) ? rng.pick(recallQuestions) : nil
        let previousDays: [String] = rng.chance(40) ? (0..<(1 + rng.below(2))).map { _ in MemoryDirectory.dayName(for: now.addingTimeInterval(-86_400 * Double(1 + rng.below(5))), timeZone: timeZone) } : []
        // shown：先不带 shown 检索一次，取它放进去的一部分（外加几条手写的 day: 键）。
        let first = runSync { await recall.recall(question: question, previousQuestion: previousQuestion, previousDays: previousDays, now: now) }
        var shown = Set<String>()
        if rng.chance(50) {
            for key in (first?.keys ?? []).sorted() where rng.chance(50) { shown.insert(key) }
            if rng.chance(30), let day = previousDays.first ?? first?.days.first {
                shown.insert("day:\(day)#09:00–09:05 某个片段")
                shown.insert("day:\(day)#summary")
            }
        }
        let result = shown.isEmpty ? first : runSync { await recall.recall(question: question, previousQuestion: previousQuestion, previousDays: previousDays, shown: shown, now: now) }
        lines.append(json([
            "source": source.encode(), "tz": zone, "now": now.timeIntervalSince1970, "budget": budget, "question": question,
            "previousQuestion": null(previousQuestion), "previousDays": previousDays, "shown": shown.sorted(), "enabled": recall.isEnabled,
            "result": null(result.map { r in
                ["text": r.text, "sources": r.sources.map(encodeSource), "keys": r.keys.sorted(), "days": r.days] as [String: Any]
            }),
        ] as [String: Any]))
    }
    // 格式化单条结果（RecallHit / RecalledObservation / TimelineEntry / brief）。
    write("recall.jsonl", lines)
}

// MARK: - session.jsonl

final class MutableClock: AmaiClock, @unchecked Sendable {
    var date: Date
    init(_ date: Date) { self.date = date }
    func now() -> Date { date }
    func monotonicNanoseconds() -> UInt64 { 0 }
}

final class ScriptModel: ChatModel, @unchecked Sendable {
    let identifier = "test:scripted-model"
    let sendsDataOffDevice = false
    let supportsImages: Bool
    let supportsTools = true
    var script: [[String]] = []
    var requests: [ChatRequest] = []
    var prepared: [ChatRequest] = []
    let lock = NSLock()

    init(images: Bool) { supportsImages = images }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        lock.lock()
        requests.append(request)
        let texts = script.isEmpty ? ["ok"] : script.removeFirst()
        lock.unlock()
        return AsyncThrowingStream { continuation in
            for text in texts { continuation.yield(.text(text)) }
            continuation.yield(.finished(ChatUsage()))
            continuation.finish()
        }
    }

    func prepare(_ request: ChatRequest) async { record(prepared: request) }

    func record(prepared request: ChatRequest) {
        lock.lock()
        prepared.append(request)
        lock.unlock()
    }
}

enum ScreenshotOutcome { case image, blocked, denied, unavailable }

final class Live: LiveContextReading, @unchecked Sendable {
    var snapshot = makeFocus("Xcode", "com.apple.dt.Xcode", "AgentSession.swift", "let x = 1")
    var text: String? = "func runTurn\nlet checkpoint\nthrow error"
    var textError: LiveContextError?
    var blocked: String?
    var screenshot = ScreenshotOutcome.image
    var states: [RecentTextState] = []

    func focus() async -> FocusSnapshot { blocked == nil ? snapshot : FocusSnapshot() }

    func screen(_ scope: ScreenScope, maxAge: TimeInterval, maxHeight: Int) async throws -> ScreenImage {
        if let blocked { throw LiveContextError.blocked(reason: blocked) }
        switch screenshot {
        case .image: return ScreenImage(jpeg: Data([0xFF, 0xD8, 0xFF]), perceptualHash: 42, scope: scope, capturedAt: Date(), reusedBackgroundFrame: false)
        case .blocked: throw LiveContextError.blocked(reason: "secureInput")
        case .denied: throw LiveContextError.screenRecordingDenied
        case .unavailable: throw LiveContextError.unavailable("capture failed")
        }
    }

    func screenText(_ scope: ScreenScope, maxAge: TimeInterval) async throws -> String {
        if let blocked { throw LiveContextError.blocked(reason: blocked) }
        if let textError { throw textError }
        return text ?? ""
    }

    func recentStates() async -> [RecentTextState] { states }

    func encode() -> [String: Any] {
        let error: Any
        switch textError {
        case nil: error = NSNull()
        case .screenRecordingDenied?: error = "denied"
        default: error = "unavailable"
        }
        let shot: String
        switch screenshot {
        case .image: shot = "image"
        case .blocked: shot = "blocked"
        case .denied: shot = "denied"
        case .unavailable: shot = "unavailable"
        }
        return [
            "focus": encodeFocus(snapshot), "text": null(text), "textError": error, "blocked": null(blocked), "screenshot": shot,
            "states": states.map(encodeState),
        ]
    }
}

func encodeRequest(_ r: ChatRequest) -> [String: Any] {
    [
        "system": r.system, "maxTokens": r.maxTokens, "temperature": fbits(r.temperature),
        "messages": r.messages.map { ["role": $0.role.rawValue, "text": $0.text, "images": $0.images.count] as [String: Any] },
    ]
}

func encodeSummary(_ s: TurnContextSummary) -> [String: Any] {
    [
        "appName": null(s.appName), "windowTitle": null(s.windowTitle), "hasSelection": s.hasSelection, "includesScreenText": s.includesScreenText,
        "includesScreenshot": s.includesScreenshot, "recentStateCount": s.recentStateCount, "memorySourceCount": s.memorySourceCount,
        "usedPreparedContext": s.usedPreparedContext, "blockedReason": null(s.blockedReason),
    ]
}

/// 一段会话的脚本：每一步先改屏幕与时钟，再做一个动作，记下这一步里模型收到的请求与会话给出的事件。
struct Step {
    enum Action {
        case prepare(focus: FocusSnapshot?)
        case send(String, AssistantSession.TurnOptions, reply: [String])
        case restore([DisplayMessage])
        case reset
    }
    var at: Date
    var change: (Live) -> Void = { _ in }
    var action: Action
}

struct Scenario {
    var name: String
    var zone = "UTC"
    var language = "Chinese"
    var screensUserInput = true
    var maxHistoryCharacters = 80_000
    var images = true
    var live = true
    var source: FakeSource?
    var steps: [Step]
}

func runScenario(_ scenario: Scenario) -> String {
    let timeZone = tz(scenario.zone)
    let model = ScriptModel(images: scenario.images)
    let live = Live()
    let clock = MutableClock(scenario.steps.first?.at ?? Date(timeIntervalSince1970: 0))
    var configuration = AssistantSession.Configuration()
    configuration.maxHistoryCharacters = scenario.maxHistoryCharacters
    let session = AssistantSession(
        model: model, memorySource: scenario.source, live: scenario.live ? live : nil,
        builder: ContextBuilder(language: scenario.language, timeZone: timeZone, screensUserInput: scenario.screensUserInput),
        configuration: configuration, clock: clock
    )
    var steps: [[String: Any]] = []
    for step in scenario.steps {
        clock.date = step.at
        step.change(live)
        let requestsBefore = model.requests.count
        let preparedBefore = model.prepared.count
        var record: [String: Any] = ["at": step.at.timeIntervalSince1970, "live": live.encode()]
        switch step.action {
        case .prepare(let focus):
            record["op"] = "prepare"
            record["focus"] = encodeFocus(focus)
            let summary = runSync { await session.prepare(focus: focus) }
            record["summary"] = null(summary.map(encodeSummary))
        case .send(let text, let options, let reply):
            record["op"] = "send"
            record["text"] = text
            record["options"] = [
                "includeLiveContext": options.includeLiveContext, "includeMemory": options.includeMemory,
                "attachScreen": options.attachScreen != nil, "focus": encodeFocus(options.focus),
            ] as [String: Any]
            record["reply"] = reply
            model.lock.lock()
            model.script.append(reply)
            model.lock.unlock()
            let (events, error) = runSync { () -> ([[String: Any]], String?) in
                var events: [[String: Any]] = []
                do {
                    for try await event in session.send(text, options: options) {
                        switch event {
                        case .context(let summary): events.append(["type": "context", "summary": encodeSummary(summary)])
                        case .text(let delta): events.append(["type": "text", "text": delta])
                        case .finished(let text, let sources): events.append(["type": "finished", "text": text, "sources": sources.map(encodeSource)])
                        }
                    }
                    return (events, nil)
                } catch AssistantError.emptyMessage {
                    return (events, "emptyMessage")
                } catch {
                    return (events, "\(error)")
                }
            }
            // 没有被消耗的回复（出错的一轮）不留到下一轮。
            model.lock.lock()
            if error != nil, !model.script.isEmpty { model.script.removeLast() }
            model.lock.unlock()
            record["events"] = events
            record["error"] = null(error)
        case .restore(let messages):
            record["op"] = "restore"
            record["messages"] = messages.map { ["role": $0.role.rawValue, "text": $0.text] }
            runSync { await session.restore(messages) }
        case .reset:
            record["op"] = "reset"
            runSync { await session.reset() }
        }
        record["requests"] = model.requests[requestsBefore...].map(encodeRequest)
        record["prepared"] = model.prepared[preparedBefore...].map(encodeRequest)
        steps.append(record)
    }
    return json([
        "name": scenario.name, "tz": scenario.zone, "language": scenario.language, "screensUserInput": scenario.screensUserInput,
        "maxHistoryCharacters": scenario.maxHistoryCharacters, "images": scenario.images, "live": scenario.live,
        "source": null(scenario.source?.encode()), "steps": steps,
    ] as [String: Any])
}

do {
    var rng = RNG(state: 0x5E55_0006)
    let t = iso("2026-11-11T12:00:00Z")
    func at(_ minutes: Double) -> Date { t.addingTimeInterval(minutes * 60) }
    func source(_ categories: Set<MemoryCategory>, screen: Bool = true, zone: String = "UTC") -> FakeSource {
        makeSource(&rng, categories: categories, screen: screen, timeZone: tz(zone), reference: t)
    }
    let opts = AssistantSession.TurnOptions()
    var scenarios: [Scenario] = []
    scenarios.append(Scenario(name: "memory-basic", live: false, source: source([.work, .daily]), steps: [
        Step(at: at(0), action: .send("我的论文投到哪里了？", opts, reply: ["投到了 CHI 2027", "（2026-11-10）。"])),
        Step(at: at(1), action: .send("那天还做了什么决定？", opts, reply: ["没有记录到决定。"])),
        Step(at: at(2), action: .send("我昨天做了什么？", opts, reply: ["  提交了论文。\n"])),
        Step(at: at(3), action: .send("那后来呢？", opts, reply: [])),
    ]))
    scenarios.append(Scenario(name: "context-dedup", source: nil, steps: [
        Step(at: at(0), change: { live in
            live.states = [RecentTextState(firstSeen: at(-5), lastSeen: at(-5), appName: "Safari", windowTitle: "ADR-0008", text: "只读 MCP Server\n授权分区", source: .ocr)]
        }, action: .send("这段代码做什么？", opts, reply: ["一"])),
        Step(at: at(1), action: .send("那下一行呢？", opts, reply: ["二"])),
        Step(at: at(2), change: { live in
            live.states.append(RecentTextState(firstSeen: at(1.5), lastSeen: at(1.5), appName: nil, windowTitle: nil, text: "新的一屏\n内容", source: .ocr))
            live.states.append(RecentTextState(firstSeen: at(1.6), lastSeen: at(1.6), appName: "Xcode", windowTitle: "x", text: "func runTurn\nlet checkpoint\nthrow error", source: .ocr))
        }, action: .send("再看看", opts, reply: ["三"])),
    ]))
    scenarios.append(Scenario(name: "prepare-then-send", source: source([.work]), steps: [
        Step(at: at(0), action: .prepare(focus: nil)),
        Step(at: at(0.5), action: .send("论文投到哪里了？", opts, reply: ["好"])),
        Step(at: at(1), action: .prepare(focus: nil)),
        Step(at: at(1.5), change: { live in live.text = "完全不同的一屏\n另一个文件" }, action: .send("现在呢？", opts, reply: ["好"])),
        Step(at: at(2), action: .prepare(focus: makeFocus("Safari", "com.apple.Safari", "Docs", "选中的"))),
        Step(at: at(2.5), action: .send("这个呢？", AssistantSession.TurnOptions(focus: makeFocus("Safari", "com.apple.Safari", "Docs", "选中的")), reply: ["好"])),
        Step(at: at(3), action: .prepare(focus: nil)),
        Step(at: at(14), action: .send("过了很久", opts, reply: ["好"])),
    ]))
    scenarios.append(Scenario(name: "blocked", source: nil, steps: [
        Step(at: at(0), change: { live in live.blocked = "excludedApp" }, action: .send("屏幕上是什么？", opts, reply: ["好"])),
        Step(at: at(1), change: { live in live.blocked = nil }, action: .send("现在呢？", opts, reply: ["好"])),
    ]))
    scenarios.append(Scenario(name: "screenshots", source: nil, steps: [
        Step(at: at(0), action: .send("看看屏幕", AssistantSession.TurnOptions(attachScreen: .focusedWindow), reply: ["看到了"])),
        Step(at: at(1), action: .send("继续", opts, reply: ["好"])),
        Step(at: at(2), change: { live in live.screenshot = .blocked }, action: .send("再看", AssistantSession.TurnOptions(attachScreen: .desktop), reply: ["好"])),
        Step(at: at(3), change: { live in live.screenshot = .denied }, action: .send("再看", AssistantSession.TurnOptions(attachScreen: .desktop), reply: ["好"])),
        Step(at: at(4), change: { live in live.screenshot = .unavailable }, action: .send("再看", AssistantSession.TurnOptions(attachScreen: .desktop), reply: ["好"])),
        Step(at: at(5), change: { live in live.screenshot = .image; live.blocked = "secureInput" }, action: .send("再看", AssistantSession.TurnOptions(attachScreen: .desktop), reply: ["好"])),
    ]))
    scenarios.append(Scenario(name: "screenshots-blind", images: false, source: nil, steps: [
        Step(at: at(0), action: .send("屏幕上是什么？", AssistantSession.TurnOptions(attachScreen: .desktop), reply: ["明白"])),
        Step(at: at(1), change: { live in live.screenshot = .denied }, action: .send("再看", AssistantSession.TurnOptions(attachScreen: .desktop), reply: ["好"])),
    ]))
    scenarios.append(Scenario(name: "no-live-context", source: source(Set(MemoryCategory.allCases)), steps: [
        Step(at: at(0), action: .send("翻译这段", AssistantSession.TurnOptions(includeLiveContext: false, focus: makeFocus("微信", "com.tencent.xinWeChat", "聊天", "你好世界"), includeMemory: false), reply: ["Hello world"])),
        Step(at: at(1), action: .send("润色", AssistantSession.TurnOptions(includeLiveContext: false), reply: ["好"])),
        Step(at: at(2), action: .send("我昨天做了什么？", AssistantSession.TurnOptions(includeMemory: false), reply: ["好"])),
        Step(at: at(3), action: .send("我昨天做了什么？", opts, reply: ["好"])),
    ]))
    scenarios.append(Scenario(name: "restore-reset", source: source([.daily]), steps: [
        Step(at: at(0), action: .restore([DisplayMessage(role: .user, text: "11 月 9 日做了什么"), DisplayMessage(role: .assistant, text: "写论文。")])),
        Step(at: at(1), action: .send("那天还做了什么？", opts, reply: ["接着说"])),
        Step(at: at(2), action: .reset),
        Step(at: at(3), action: .send("继续", opts, reply: ["好"])),
        Step(at: at(4), action: .send("   ", opts, reply: [])),
    ]))
    scenarios.append(Scenario(name: "trimming", maxHistoryCharacters: 400, live: false, source: nil, steps: [
        Step(at: at(0), action: .send("一", opts, reply: [String(repeating: "很长的回答。", count: 40)])),
        Step(at: at(1), action: .send("二", opts, reply: [String(repeating: "很长的回答。", count: 40)])),
        Step(at: at(2), action: .send("三", opts, reply: ["短"])),
    ]))
    scenarios.append(Scenario(name: "trimming-memory", maxHistoryCharacters: 1200, live: false, source: source([.work, .daily, .health]), steps: [
        Step(at: at(0), action: .send("我昨天做了什么？", opts, reply: [String(repeating: "回答。", count: 200)])),
        Step(at: at(1), action: .send("那天呢", opts, reply: [String(repeating: "回答。", count: 200)])),
        Step(at: at(2), action: .send("我昨天做了什么？", opts, reply: ["短"])),
    ]))
    scenarios.append(Scenario(name: "text-errors", source: nil, steps: [
        Step(at: at(0), change: { live in live.textError = .unavailable("capture failed") }, action: .send("屏幕上是什么？", opts, reply: ["好"])),
        Step(at: at(1), change: { live in live.textError = .screenRecordingDenied }, action: .send("现在呢？", opts, reply: ["好"])),
        Step(at: at(2), change: { live in live.textError = nil; live.text = "" }, action: .send("空屏幕", opts, reply: ["好"])),
        Step(at: at(3), change: { live in live.text = "x" }, action: .send("单字符", opts, reply: ["好"])),
    ]))
    scenarios.append(Scenario(name: "privacy-english-tokyo", zone: "Asia/Tokyo", language: "English", screensUserInput: false, source: source([.work, .daily], zone: "Asia/Tokyo"), steps: [
        Step(at: at(0), change: { live in
            live.snapshot = makeFocus("1Password", "com.1password.1password", "Personal vault", "secret")
            live.text = "GitHub\nalice@example.com"
        }, action: .send("api_key = abc123 \(credential)\n密码：hunter2", opts, reply: ["ok"])),
        Step(at: at(1), change: { live in
            live.snapshot = makeFocus("Terminal", "com.apple.Terminal", "dashboard?token=\(credential) — Safari", "export ANTHROPIC_API_KEY=\(credential)")
            live.text = "周五的会议改到三点\n密码：hunter2\n记得带电脑"
        }, action: .send("what did I do yesterday?", opts, reply: ["ok"])),
    ]))
    // 随机的会话。
    let questions = recallQuestions + ["这段代码做什么？", "  继续  ", "看看屏幕", ""]
    let texts: [String?] = [nil, "", "func runTurn\nlet checkpoint\nthrow error", "完全不同的一屏\n另一个文件", "func runTurn\nlet checkpoint\nthrow error\nmore", "周五\n密码：hunter2"]
    for round in 0..<40 {
        let zone = zones[round % zones.count]
        let hasSource = rng.chance(70)
        let src: FakeSource? = hasSource ? makeSource(&rng, categories: rng.pick([Set(MemoryCategory.allCases), [.work, .daily], [.daily], []]), screen: rng.chance(50), timeZone: tz(zone), reference: t) : nil
        var steps: [Step] = []
        var minute = 0.0
        for _ in 0..<(2 + rng.below(6)) {
            minute += rng.pick([0.2, 1, 5, 11])
            let text = rng.pick(texts)
            let blocked: String? = rng.chance(10) ? "excludedApp" : nil
            let error: LiveContextError? = rng.chance(10) ? .unavailable("x") : nil
            let stateCount = rng.below(6)
            let base = at(minute)
            let states = (0..<stateCount).map { i in
                RecentTextState(firstSeen: base.addingTimeInterval(-Double(300 - i * 40)), lastSeen: base.addingTimeInterval(-Double(300 - i * 40 - rng.below(30))),
                                appName: rng.pick([nil, "Safari", "Mail"]), windowTitle: rng.pick([nil, "", "Docs"]), text: rng.pick(texts.compactMap { $0 }), source: .ocr)
            }
            let focusChoice = rng.pick([makeFocus("Xcode", "com.apple.dt.Xcode", "AgentSession.swift", "let x = 1"), makeFocus("Safari", "com.apple.Safari", nil, nil), makeFocus(nil, nil, nil, nil)])
            let change: (Live) -> Void = { live in
                live.text = text
                live.blocked = blocked
                live.textError = error
                live.states = states
                live.snapshot = focusChoice
            }
            switch rng.below(10) {
            case 0, 1, 2:
                steps.append(Step(at: at(minute), change: change, action: .prepare(focus: nil)))
            case 3:
                steps.append(Step(at: at(minute), change: change, action: .restore([DisplayMessage(role: .user, text: rng.pick(questions)), DisplayMessage(role: .assistant, text: "好。")])))
            default:
                var options = AssistantSession.TurnOptions()
                options.includeLiveContext = rng.chance(85)
                options.includeMemory = rng.chance(85)
                if rng.chance(20) { options.attachScreen = .focusedWindow }
                if rng.chance(20) { options.focus = makeFocus("微信", "com.tencent.xinWeChat", nil, "复制来的选区") }
                steps.append(Step(at: at(minute), change: change, action: .send(rng.pick(questions), options, reply: [rng.pick(["好", "  ok  ", "多段", ""]), rng.pick(["", "回答"])])))
            }
        }
        scenarios.append(Scenario(name: "random-\(round)", zone: zone, language: rng.pick(["Chinese", "Japanese"]), screensUserInput: rng.chance(70),
                                  maxHistoryCharacters: rng.pick([80_000, 600]), images: rng.chance(70), live: rng.chance(85), source: src, steps: steps))
    }
    write("session.jsonl", scenarios.map(runScenario))
}
