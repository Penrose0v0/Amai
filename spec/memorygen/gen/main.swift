// spec/memorygen 的参照输出生成器：对一批确定的输入，输出现有 Swift 实现（AmaiMemoryAgent 里不碰数据库的部分）的结果。
// 用 swiftc 直接编译源码的副本，不改动也不链接正式包。裁剪了什么见 build.sh。
//
// 输入全部在这个文件里（手写用例 + 固定种子的随机拼接），所以重新运行得到同样的向量。
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: memorygenref <输出目录>\n".data(using: .utf8)!)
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
}

func orNull(_ value: Any?) -> Any { value ?? NSNull() }

func utcCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

/// UTC 的某个时刻（Unix 秒）。
func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Double {
    let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    return utcCalendar().date(from: components)!.timeIntervalSince1970
}

let zoneNames = [
    "UTC", "Asia/Tokyo", "America/New_York", "Europe/London", "America/Havana", "Asia/Beirut", "America/Santiago",
    "Africa/Cairo", "Australia/Lord_Howe", "Asia/Kolkata", "Asia/Shanghai",
]
let zones = zoneNames.map { TimeZone(identifier: $0)! }

/// 一个时区在 [from, to) 里的夏令时切换时刻。
func transitions(_ zone: TimeZone, from: Double, to: Double) -> [Double] {
    var result: [Double] = []
    var cursor = Date(timeIntervalSince1970: from)
    while let next = zone.nextDaylightSavingTimeTransition(after: cursor), next.timeIntervalSince1970 < to {
        result.append(next.timeIntervalSince1970)
        cursor = next
    }
    return result
}

let transitionsByZone: [[Double]] = zones.map { transitions($0, from: utc(2024, 1, 1), to: utc(2027, 1, 1)) }

func calendar(_ zone: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    return calendar
}

// MARK: - a. 提示词

var promptLines: [String] = []
promptLines.append(json([
    "kind": "constants",
    "version": GenerationPrompts.version,
    "levelMeaning": ToolText.levelMeaning,
    "levelExamples": ToolText.levelExamples,
    "manualClassificationRule": GenerationPrompts.manualClassificationRule,
    "autoClassificationRule": GenerationPrompts.autoClassificationRule,
    "timeFormatHint": ToolText.timeFormatHint,
    "timeDescription": ObservationTools.timeDescription,
    "privacyLevelProperty": ToolText.privacyLevelProperty,
    "evidenceProperty": ToolText.evidenceProperty("内容块 b:…"),
] as [String: Any]))
for language in MemoryLanguage.allCases {
    for auto in [false, true] {
        let text = GenerationPrompts.system(language: language, autoClassifiesReads: auto)
        let request = AgentRunRequest(
            systemPrompt: text, task: "", tools: try! ToolCatalog([]),
            budgets: AgentBudgets(maxSteps: 1, maxTokens: 1, maxWallClock: .seconds(1))
        )
        promptLines.append(json([
            "kind": "system", "language": language.rawValue, "auto": auto, "text": text,
            "effectiveLength": request.effectiveSystemPrompt.utf8.count,
            "promptDigest": TaskDigest.digest(request.effectiveSystemPrompt),
        ] as [String: Any]))
    }
}
for (index, zone) in zones.enumerated() {
    var ranges: [(Double, Double)] = [
        (utc(2026, 10, 19, 3, 0, 0), utc(2026, 10, 19, 3, 57, 0)),
        (utc(2026, 12, 31, 14, 30, 0), utc(2026, 12, 31, 16, 30, 0)),
        (utc(2025, 2, 28, 23, 59, 59), utc(2025, 3, 1, 0, 0, 1)),
        (utc(2001, 1, 1), utc(2001, 1, 2)),
    ]
    for transition in transitionsByZone[index] where transition >= utc(2026, 1, 1) {
        ranges.append((transition - 1800, transition + 1800))
        let dayStart = calendar(zone).startOfDay(for: Date(timeIntervalSince1970: transition))
        let dayEnd = calendar(zone).date(byAdding: .day, value: 1, to: dayStart)!
        ranges.append((dayStart.timeIntervalSince1970, dayEnd.timeIntervalSince1970))
    }
    for (start, end) in ranges {
        for mode in GenerationMode.allCases {
            let run = GenerationRun(mode: mode, start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end))
            promptLines.append(json([
                "kind": "task", "mode": mode.rawValue, "start": start, "end": end, "timeZone": zone.identifier,
                "text": GenerationPrompts.task(for: run, timeZone: zone),
            ] as [String: Any]))
        }
    }
}
write("prompts.jsonl", promptLines)

// MARK: - b. 工具目录

var catalogLines: [String] = []
catalogLines.append(json([
    "kind": "identificationToolNames", "names": PersonTools.identificationToolNames.sorted(),
] as [String: Any]))
for language in MemoryLanguage.allCases {
    let environment = GenerationToolEnvironment(
        database: AmaiDatabase(), ledger: RunReadLedger(), evidence: RunEvidenceIndex(), writer: MemoryWriter(),
        timeZone: TimeZone(identifier: "UTC")!, language: language
    )
    for (label, only) in [("all", nil), ("identification", PersonTools.identificationToolNames)] as [(String, Set<String>?)] {
        let catalog = try! GenerationTools.catalog(environment, only: only)
        catalogLines.append(json([
            "kind": "catalog", "language": language.rawValue, "only": label, "digest": catalog.digest,
            "tools": catalog.tools.map { tool in
                ["name": tool.name, "access": tool.access.rawValue, "description": tool.description, "parametersJSON": tool.parametersJSON]
            },
        ] as [String: Any]))
    }
    catalogLines.append(json([
        "kind": "sectionGuide", "language": language.rawValue, "text": MemoryTools.sectionGuide(language),
    ] as [String: Any]))
}
write("catalog.jsonl", catalogLines)

// MARK: - c. MemoryPolicy / MemorySections 的取值

func reflect(_ value: Any) -> [String: Any] {
    var result: [String: Any] = [:]
    for child in Mirror(reflecting: value).children {
        guard let label = child.label else { continue }
        if let range = child.value as? ClosedRange<Int> {
            result[label] = [range.lowerBound, range.upperBound]
        } else {
            result[label] = child.value
        }
    }
    return result
}

let sectionCategories = MemorySections.categories
var sectionTable: [String: Any] = [:]
for category in sectionCategories {
    guard let list = MemorySections.list(for: category) else {
        sectionTable[category] = NSNull()
        continue
    }
    sectionTable[category] = list.map { section in
        [
            "key": section.key,
            "names": Dictionary(uniqueKeysWithValues: MemoryLanguage.allCases.map { ($0.rawValue, section.name($0)) }),
            "allNames": section.allNames,
        ] as [String: Any]
    }
}
var namesTable: [String: Any] = [:]
for category in sectionCategories + ["unknown", ""] {
    var perLanguage: [String: Any] = [:]
    for language in MemoryLanguage.allCases {
        perLanguage[language.rawValue] = orNull(MemorySections.names(for: category, language: language))
    }
    namesTable[category] = perLanguage
}
write("policy.json", [json([
    "policy": reflect(MemoryPolicy()),
    "planner": reflect(GenerationPlanner.Configuration()),
    "categories": MemorySections.categories,
    "topicalCategories": MemorySections.topicalCategories.sorted(),
    "historyNames": MemorySections.historyNames.sorted(),
    "sections": sectionTable,
    "names": namesTable,
    "verbatimSourceBudget": MemoryText.verbatimSourceBudget,
    "maxObservationIdLength": EvidenceRef.maxObservationIdLength,
    "socialJudgements": MemoryText.SocialJudgement.allCases.map(\.rawValue),
    "modes": GenerationMode.allCases.map(\.rawValue),
    "languages": MemoryLanguage.allCases.map(\.rawValue),
    "defaultCharacters": OverviewTools.defaultCharacters,
    "evidencePageSize": MemoryTools.evidencePageSize,
] as [String: Any])])

// MARK: - c. MemoryText：输入

let englishWords = [
    "personality", "temperament", "introvert", "introverted", "extroverted", "selfish", "arrogant", "stubborn", "lazy",
    "manipulative", "narcissist", "narcissistic", "passive-aggressive", "passive aggressive", "controlling", "two-faced",
    "two faced", "insecure", "ulterior motive", "motives", "on purpose", "deliberately", "secretly", "just wants to",
    "just want to", "is trying to impress", "is trying to use", "angry", "upset", "annoyed", "jealous", "resentful",
    "disappointed", "frustrated", "furious", "irritated", "unhappy", "anxious", "depressed", "bitter", "gets along",
    "get along", "getting along", "on good terms", "on bad terms", "dislikes", "hates", "resents", "distrusts",
    "has a crush", "fell out", "falling out", "tension between", "strained relationship", "diagnosed", "suffers from",
    "suffer from", "has a disease", "has an disorder", "has syndrome", "has a", "the user said", "the user said that",
    "The User Says", "the user mentioned that", "the user reports", "according to the user", "the user", "user", "the",
    "said", "that", "yen", "dollars", "dollar", "euro", "pounds", "JPY", "usd", "CNY", "k", "m", "selfishly", "unselfish",
    "motivated", "use", "hat", "hate", "Bob", "Alice", "meeting", "report", "deadline", "Friday",
]
let chineseWords = [
    "性格", "脾气", "人品", "为人", "为人民", "为人民服务", "他为人", "内向", "外向", "自私", "固执", "难相处", "情商", "控制欲",
    "动机", "别有用心", "故意", "存心", "其实是为了", "其实是想", "其实是", "无非是想", "想利用", "在利用", "生气", "不满", "失望",
    "很开心", "心情不好", "心情", "情绪低落", "情绪", "不耐烦", "记恨", "关系很好", "关系不太融洽", "关系一般", "关系", "合不来",
    "不和", "有矛盾", "讨厌", "暗恋", "好感", "不信任", "确诊", "诊断为", "被诊断", "患有", "罹患", "得了", "病", "症", "炎", "癌",
    "得了很重的胃病", "用户", "用户本人", "用户本人表示", "用户自述", "用户提到", "用户称", "用户说", "据用户", "自述", "表示",
    "万", "千", "亿", "億", "元", "日元", "美元", "人民币", "块", "年", "月", "日", "中旬", "上旬", "下旬", "那一周", "那周", "当天",
    "他", "她", "很", "的人", "张三", "李四", "周五", "开会", "项目", "报告", "截止", "同事", "朋友", "说", "对", "在", "和",
]
let japaneseWords = [
    "人柄", "内向的", "外向的", "わがまま", "頑固", "傲慢", "自己中心", "動機", "わざと", "下心", "魂胆", "怒って", "怒り", "不機嫌",
    "嫉妬", "落ち込", "落ち込んで", "がっかり", "イライラ", "仲が良", "仲がいい", "仲が悪", "仲が", "不仲", "嫌って", "嫌い", "険悪",
    "好意", "気まずい", "診断され", "と診断", "を患", "にかかって", "ユーザー", "ユーザー本人", "ユーザー本人によると", "ユーザーは",
    "ユーザーは述べた", "ユーザーが言った", "ユーザーによると話した", "述べた", "円", "ドル", "ユーロ", "ポンド", "田中さん", "会議", "です",
]
let numberPieces = [
    "2026-10-19", "2026年10月19日", "2026 年 10 月", "2026/1/5", "2026.01", "2024-05", "２０２６-１０-１９", "2026 - 10 - 19 日",
    "2026-10-19当天", "2026年10月中旬", "2026-10-19 那一周", "1999/12/31日下旬", "12345-6", "2026-1", "2026-", "026-10-19",
    "1,234", "3,000", "１２", "12.5", "3", "５千", "٣", "৩", "३", "1e5", "0x1A", ".5", "5.", "+1", "-2", "inf", "nan", "1_000",
    "1，234", "100", "0", "007", "9", "42",
]
let currencyPieces = ["¥", "￥", "$", "€", "£", "$5", "￥ ３", "¥\u{3000}9", "€\t7", "$\n5", "£x", "₩5", "5元", "5 元", "5\u{00A0}円", "3万元", "3 k yen", "2M USD", "1,000.50 dollars", "１２円", "٣ドル"]
let quotePieces = ["“", "”", "\"", "「", "」", "『", "』", "‘", "’", "«", "»", "＂"]
let whitespacePieces = [
    " ", "  ", "\t", "\n", "\r\n", "\r", "\u{00A0}", "\u{3000}", "\u{200B}", "\u{2028}", "\u{2029}", "\u{0085}", "\u{000B}",
    "\u{000C}", "\u{1680}", "\u{2003}", "\u{202F}", "\u{205F}", "\u{180E}",
]
let controlPieces = [
    "\u{0000}", "\u{0001}", "\u{001F}", "\u{007F}", "\u{0080}", "\u{009F}", "\u{202A}", "\u{202E}", "\u{2066}", "\u{2069}",
    "\u{200E}", "\u{200F}", "\u{FEFF}", "\u{00AD}", "\u{200C}", "\u{200D}", "\u{061C}", "\u{2060}", "\u{FFF9}", "\u{E0001}",
]
let punctuationPieces = ["- ", "-", "#", "##", " # ", "_", "—", "…", "·", "，", "。", "：", ":", ",", ".", "/", "|", "[", "]", "(", ")", "‿", "＿", "'", "!", "?"]
let combiningPieces = ["\u{0301}", "\u{0308}", "\u{20DD}", "\u{3099}", "\u{FE0F}", "\u{1F3FD}", "\u{0903}", "\u{094D}", "\u{0E31}", "\u{1160}", "\u{0483}", "\u{0488}", "\u{E0020}"]
let emojiPieces = ["👨‍👩‍👧", "👍🏽", "🇯🇵", "🇨🇳🇺🇸", "🇯", "❤️", "1️⃣", "🏳️‍🌈", "😀", "👩🏿‍💻", "🧑‍🤝‍🧑", "©️", "#️⃣"]
let scriptPieces = ["क्षि", "हिन्दी", "বাংলা", "தமிழ்", "ക്ഷ", "ไทย", "한국어", "각", "ᄀ", "ᅡ", "עברית", "العربية", "Ελληνικά", "русский", "ΣΑΣ", "ὈΔΥΣΣΕΎΣ"]
let letterPieces = [
    "ﬁ", "ﬀ", "ﬆ", "ﬅ", "ﬃ", "ß", "ẞ", "ſ", "\u{212A}", "İ", "ı", "I", "Σ", "ς", "σ", "Ǆ", "ǅ", "ǆ", "É", "é", "e\u{0301}", "E\u{0301}",
    "Å", "\u{212B}", "Ⅳ", "ⅳ", "①", "Ⓐ", "ⓐ", "½", "²", "三", "〇", "十", "㈱", "Ａ", "ｚ", "ｶﾞ", "ガ", "ｦ", "ʼn", "ǰ", "ΐ", "ᾈ", "Ω",
    "\u{2126}", "µ", "\u{0345}", "ª", "º", "ˀ", "〆", "々", "ー", "゛", "ゝ", "𝐀", "𝟙", "𐐀", "Ꭰ", "ꭰ", "ᲀ", "Ა",
]
let foldedWords = [
    "selﬁsh", "SELFISH", "Selﬁsh", "SELﬁSH", "suﬀers from", "SUFFERS FROM", "paßive-aggressive", "PASSIVE-AGGRESSIVE",
    "ſelfish", "selfiſh", "ſelﬁſh", "jealouſ", "diſlikes", "İnsecure", "ınsecure", "insecure\u{0307}", "i\u{0307}nsecure",
    "INSECURE", "fruﬆrated", "the user ﬆated", "the user ﬅated that", "THE USER SAID", "The User Said That",
    "ACCORDING TO THE USER", "depreßed", "DEPRESSED", "depreẞed", "narcißist", "narcissiß", "narcissisﬁ", "STUBBORN",
    "ﬆubborn", "diﬆruﬆs", "Lazy", "LAZY", "dıslıkes", "DISLIKES", "DİSLİKES", "DIſLIKES", "uSD", "ＵＳＤ", "Yen", "ＹＥＮ",
    "5\u{212A}元", "5 \u{212A} yen", "5 K yen", "9 M 円", "DIAGNOSED", "Diagnosed", "dıagnosed", "diagnoſed", "HAS A DISEASE",
    "haſ a disease", "has a diſeaſe", "ｓｅｌｆｉｓｈ", "sеlfish", "MOTIVES", "motiveſ", "motiveß", "geß along", "getſ along",
    "paſſive aggreſſive", "two-ﬀaced", "ﬀell out", "ﬁrst", "oﬃce", "ﬂat", "STRAINED RELATIONSHIP", "ﬆrained relationship",
    "JUST WANTS TO", "juﬆ wants to", "On Purpose", "ΔΙΑΓΝΩΣΗ",
]
let boundaryCases = [
    "他很selfish", "selfish的人", "他很 selfish 的人", "他很selfish。", "1selfish", "selfish1", "_selfish", "selfish_", "-selfish-",
    "selfish\u{0301}", "\u{0301}selfish", "x\u{0301}selfish", "。\u{0301}selfish", "selfish\u{200B}", "\u{200B}selfish",
    "a\u{200B}selfish", "selfish\u{200B}a", "selfish\u{200C}", "\u{200C}selfish", "selfish\u{200D}", "\u{200D}selfish",
    "a\u{200D}selfish", "selfish\u{FEFF}", "\u{FEFF}selfish", "a\u{FEFF}selfish", "selfish\u{FEFF}a", "selfish\u{00AD}",
    "\u{00AD}selfish", "a\u{00AD}selfish", "selfish\u{00AD}a", "self\u{00AD}ish", "self\u{200B}ish", "selfish👍", "👍selfish",
    "selfish\u{1F3FD}", "\u{1F3FD}selfish", "👍🏽selfish", "selfish🏽a", "selfish\u{FE0F}", "\u{FE0F}selfish", "a\u{FE0F}selfish",
    "selfish\u{20DD}", "a\u{20DD}selfish", "①selfish", "selfish①", "Ⅳselfish", "selfishⅣ", "三selfish", "selfish三",
    "ｶselfish", "selfishｶ", "ー selfish", "selfishー", "’selfish’", "'selfish'", "selfish's", "selfish‿", "‿selfish",
    "selfish٣", "٣selfish", "selfish\u{0903}", "\u{0903}selfish", "क\u{0903}selfish", "selfish\u{0E31}", "selfish\u{E0020}",
    "\u{E0020}selfish", "a\u{E0020}selfish", "selfish\u{1160}", "a\u{2060}selfish", "selfish\u{2060}a", "a\u{202E}selfish",
    "selfish\n", "\nselfish", "selfish\u{2028}lazy", "é selfish", "éselfish", "selfishé", "ß selfish", "ßselfish",
    "the user said", "athe user said", "the user saida", "他the user said", "the user said他", "the user said that", "the user said thatx",
    "the user said that 用户表示", "用户表示the user said", "the 2024-05 user said", "the 2024-05-01user said that it", "2026-10-19the user said",
    "2026-10-19 the user said that", "the user said2026-10-19", "the user said 2026-10-19", "according to the user the user said",
    "the user saidthe user said", "the user said the user said", "the user said\u{0301}", "the user said\u{200B}x", "the user said\u{00AD}x",
    "\u{00AD}the user said", "x\u{00AD}the user said", "x\u{0301}the user said", "the\u{00A0}user said", "the  user said",
    "the user  said", "the user\tsaid", "THE USER SAID THAT", "The User Mentions", "the user stated that the user states",
    "用户用户", "用户本人自述自述", "据用户自述", "据用户", "用户本人", "用户本", "用户表示提到", "ユーザーユーザー", "ユーザー本人は述べた言った",
    "ユーザーが", "ユーザーによると", "ユーザー本人によるとは", "2026-10-19", "2026-10-19 当天", "2026年10月19日那一周", "2026年10月",
    "2026年10", "2026年", "2026-1-5", "2026-01-05-06", "12026-10-19", "2026-10-190", "2026.10.19中旬上旬", "2026/10/19 日",
    "2026-10-\n19", "2026\n-10-19", "2026\u{3000}年\u{00A0}10\u{2003}月", "２０２６年１０月１９日", "٢٠٢٦-١٠-١٩", "2026-10月", "2026-10/19",
    "2026 10 19", "20261019", "2026-10-19T03:00:00", "2026-10-19 2026-10-20", "2026-10-192026-10-20", "2026年10月19日当天那一周",
    "2026-10 5日", "2026-10 55日", "2026-10-5 5", "2026-105", "2026-10-19 日 中旬",
    "为人", "为人民", "为人民服务", "他为人不错", "为人\n民", "为人 民", "为人", "为人民为人", "为人民为人民", "为人\u{200B}民", "为人民\u{0301}",
    "他说“我很生气”", "他说“我很生气", "他说我很生气”", "他说\"我很生气\"", "他说\"我很生气", "「わがまま」と言った", "「わがまま", "『頑固』",
    "『頑固", "“selfish”", "\"selfish\"", "“selfish\"", "\"selfish”", "“a”selfish“b”", "\"a\"selfish\"b\"", "“生气”生气", "“”生气",
    "“多\n行生气”", "「生气』", "『生气」", "“「生气」”", "「“生气”」生气", "\"\"\"生气\"", "'生气'", "‘生气’", "«生气»", "＂生气＂",
    "“selfish”lazy", "lazy“x”selfish", "a“x”b selfish", "selfish“”lazy", "pass“x”ive", "passive“x”aggressive", "two“x”faced",
    "得了病", "得了很重的胃病", "得了一二三四五六病", "得了一二三四五六七病", "得了\n病", "得了\r病", "得了\u{2028}症", "得了\u{0085}炎",
    "得了\u{000B}癌", "得了\u{000C}癌", "得了👨‍👩‍👧👨‍👩‍👧癌", "得了👨‍👩‍👧👨‍👩‍👧👨‍👩‍👧癌", "得了e\u{0301}e\u{0301}e\u{0301}病", "得了𝐀𝐀𝐀𝐀𝐀𝐀病", "得了𝐀𝐀𝐀𝐀𝐀𝐀𝐀病",
    "has a disease", "has an disease", "has disease", "has  a disease", "hasa disease", "xhas a disease", "has a diseases", "has a\u{00A0}disease",
    "suffers from", "suffer from", "sufferss from", "xsuffers from", "suffers fromx", "suffers  from", "diagnosed", "undiagnosed", "misdiagnosedly",
    "花了 3,000 日元", "$5", "三千", "5元", "5 万 元", "5k元", "5 k 元", "5km", "5 m", "5 mm元", "5\n元", "5\t\n 元", "5，000.00元", "5.元", "5,元",
    "元5", "¥5", "¥ 5", "¥\n5", "￥５", "$٣", "€x5", "£", "5 JPY", "5jpy", "5 Usd", "5EURO", "5 euros", "5 pounds", "5 pound", "5 dollar", "5 dollarss",
    "5 yens", "５円", "٣円", "३元", "Ⅳ元", "①元", "½元", "5 k", "k元", "5万", "5 億 円", "5亿美元", "5 人民币", "5块", "5 块钱", "5ドル", "5 ユーロ",
    "1.2.3元", "1,,2元", "0元", "5\u{3000}元", "5\u{00A0}k\u{2003}元", "5\u{200B}元", "5\u{FEFF}元", "5𝟙元", "𝟙元",
]
let amountCases = [
    "1e5", "1E5", "1e+5", "1e-5", "1e", "e5", "0x1p3", "0x1P3", "0x1A", "0X1A", "0x", "0x1.8p1", "0x.8", "0x1p", "0xg", ".5", "5.", ".",
    "+1", "-1", "++1", "+-1", "+", "-", "+.5", "-.5", "inf", "+inf", "-inf", "INF", "Inf", "infinity", "Infinity", "-infinity", "nan", "NaN",
    "NAN", "-nan", "nan(0x1)", "nan(1)", "snan", "1_000", "_1", "1_", "１２", "１２.５", "٣", " 1", "1 ", " 1 ", "\t1\t", "\n1", "1\n",
    "\u{00A0}1\u{00A0}", "\u{3000}1\u{3000}", "\u{200B}1", "1,234.5", "1,234,567", ",1", "1,", ",", "，", "1，234", "1，，2", "1 234", "1.2.3",
    "1e5.5", "1e400", "-1e400", "1e-400", "0", "-0", "00", "0123", "1.0e0", "1.e5", ".e5", "1e 5", "1 e5", "0b101", "0o17", "1f", "1d", "1L",
    "$5", "5元", "12abc", "abc", "", " ", "1e309", "1.7976931348623157e308", "1.7976931348623159e308", "4.9e-324", "1e-999", "0x1p1024",
    "0x1p-1080", "0x1.fffffffffffffp1023", "0x1.0p", "0x1e5", "0x1e+5", "0xe", "0x.p1", "0x1.p1", "1,2,3", "12,34", "  12,345.67  ", "+1,000",
    "−1", "1٫5", "1·5", "١٢٣", "1e٣", "0x１", "+0x1p3", "-0X1.8P-1", "Nan", "nAn", "iNf", "InFiNiTy", "infinit", "infinityy", "in", "na",
]
let dateCases = [
    "2026-01-01", "2026-01-01\n", "2026-01-01\r\n", "2026-01-01\r", "2026-01-01\n\n", "\n2026-01-01", "2026-01-01\u{2028}", "2026-01-01\u{2029}",
    "2026-01-01\u{0085}", "2026-01-01\u{000B}", "2026-01-01\u{000C}", "2026-01-01 ", " 2026-01-01", "2026-01-01\t", "2026-1-1", "2026-01-1",
    "26-01-01", "12026-01-01", "2026-01-011", "2026/01/01", "2026-13-45", "0000-00-00", "9999-99-99", "２０２６-０１-０１", "٢٠٢٦-٠١-٠١",
    "2026‐01‐01", "2026－01－01", "2026-01-01T00:00:00", "２０２６-01-01", "2026-0１-01", "২০২৬-০১-০১", "𝟚𝟘𝟚𝟞-𝟘𝟙-𝟘𝟙", "2026-01-0①", "2026-01-0Ⅳ",
    "2026-01-0½", "2026-01-0\u{0301}1", "2026-01-01\u{0301}", "2026-01-01\u{200B}", "2026-01-01\n\r", "2026-01-01\r\n\r\n", "", "-", "--",
    "2026--01", "abcd-ef-gh", "2026-01-01\u{0000}", "2026\n-01-01",
]
let currencyCases = ["JPY", "jpy", "JPy", "ＪＰＹ", "US$", "USDT", "US", "A\r\nB", "\r\nAB", "ABC", "AB", "ABCD", "ÉÉÉ", "A1C", "A C", "ΑΒΓ", "AB\u{0301}", "A\u{0301}BC", "ABC\u{200B}", "", "A\nB", "IJK", "İİİ", "AB\u{00C7}", "🇯🇵🇯🇵🇯🇵", "ABＣ"]
let keyCases = ["amount", "date_type", "Date", "a_b", "a-b", "a1", "_", "__", "é", "a\u{0301}", "a b", "", "currency", "ａ", "a\r\nb", "\r\n", "ß", "ı", "abc_", "_abc", "aB", "a.b", "a\u{200B}"]
let flattenCases = [
    "- 第一行\n\t第二行  ", "- \u{0301}x", "-  x", "- - x", " - x", "-\tx", "- ", "-", "－ x", "-\nx", "-\r\nx", "\n- x", "- x\n- y", "  \n  ", "",
    " ", "\t", "a\r\nb", "a\rb", "a\n\n\nb", "a \n b", "a\u{00A0}\nb", "\u{00A0}a\u{00A0}", "\u{3000}a\u{3000}", "\u{200B}a\u{200B}", "\u{2028}a\u{2028}",
    "\u{0085}a\u{0085}", "\u{000B}a\u{000B}", "\u{000C}a", "a\u{000C}", "\u{1680}a", "\u{180E}a", "\u{2003}a\u{2003}", "\u{202F}a", "\u{205F}a", "\u{FEFF}a\u{FEFF}",
    "- \u{00A0}x", "-\u{00A0}x", "- \u{200D}x", "- \u{FE0F}x", "- \u{1F3FD}x", "- 👍", "-\u{0301} x", "\u{0301}- x", " \u{0301}", "\u{0301} ", "a \u{0301}",
    "a\t\u{0301}b", "a\n\u{0301}b", "x\n- y", "- \t- x", "-  - x", "- -", "- a -", "a\u{0000}b", "a\u{001F}\nb", "\ta\t", " a b ", "a  b", "a\t\tb",
    "#\n# a", "## 标题\n正文", "- [ ] todo", "-\u{3000}x", "- \u{3000}x", "- \u{2028}x", "- \u{0085}x", "\u{00A0}- x", "\u{3000}- x", "\t- x", "\r\n- x\r\n",
]
let sectionCases = [
    "基本信息", "Basic information", "BASIC INFORMATION", "basic information", " ## 基本情報 ", "basics", "BASICS", "Basics", "#basics#", "# 其他 #",
    "Long-term goals", "long-term", "LONG-TERM", "long‐term", "decisions", "Decisions", "決定", "决策", "财务决策", "Financial decisions", "お金の決定",
    "变更记录", "Change history", "変更履歴", "İncome", "income", "INCOME", "ıncome", "INCOME\u{0307}", "Exercise and diet", "exercise-diet",
    "exercise and  diet", "运动与饮食", "運動と食事", "\n关系\n", "\u{3000}关系\u{3000}", "\u{200B}关系", "关系\u{200B}", "\u{FEFF}关系", "关系#", "#", "##", " # ",
    "", " ", "relationships", "Relationships", "Key relationships", "KEY RELATIONSHIPS", "重要关系", "人間関係", "大切な人間関係", "約束", "约定", "Commitments",
    "commitments ", "\tcommitments\r\n", "\u{0085}plans\u{0085}", "\u{2028}plans\u{2029}", "\u{000B}plans\u{000C}", "\u{00A0}plans", "\u{1680}plans",
    "\u{180E}plans", "plans\u{2060}", "p lans", "Plans", "PLANS", "計画", "计划", "#计划", "# #计划# #", "a#b", "#\u{0301}", "ΣΑΣ", "Other", "OTHER", "その他",
    "ＯＴＨＥＲ", "work", "Work overview", "仕事の概要", "health", "finance", "goals", "status", "done", "Completed", "達成済み", "已完成", "metrics", "Assets",
]
let secretCases = [
    "password: hunter2abc", "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx", "Sk–ant–api03–AbCdEfGhIjKlMnOpQrSt", "4111 1111 1111 1111", "4111111111111111",
    "卡号4111-1111-1111-1111", "AKIAIOSFODNN7EXAMPLE", "ghp_abcdefghijklmnopqrstuvwxyz012345", "postgres://user:s3cret@db.example.com/app",
    "数据库postgres://user:s3cret@db.example.com", "created_at=1748463265139 status=ok", "sk-proj-abcdefghij1234567890abcdefghij", "desk-ant-something-long-word",
    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijklmnop", "xoxb-123456789012-abcdefghijkl", "普通的一句话，没有凭据", "aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAabcdefgh\n-----END RSA PRIVATE KEY-----", "电话 090-1234-5678", "订单号 1234567890123456", "hf_abcdefghijklmnopqrstuvwxyzABCDEF",
]

var handwritten: [String] = []
handwritten += boundaryCases + amountCases + dateCases + currencyCases + keyCases + flattenCases + sectionCases + secretCases
handwritten += englishWords + chineseWords + japaneseWords + numberPieces + currencyPieces + quotePieces + whitespacePieces
handwritten += controlPieces + punctuationPieces + combiningPieces + emojiPieces + scriptPieces + letterPieces + foldedWords
// 每个词在各种邻居之间：词边界与不分大小写的匹配主要靠这一组。
let neighbours = ["", " ", "他", "的", "1", "_", "-", "。", "\u{0301}", "\u{200B}", "\u{200D}", "\u{00AD}", "\u{FEFF}", "👍", "\u{1F3FD}", "é", "ー", "①", "\n", "\u{3000}"]
for word in ["selfish", "motives", "the user said", "suffers from", "has a disease", "5 yen", "为人"] {
    for before in neighbours {
        for after in neighbours where !(before.isEmpty && after.isEmpty) {
            handwritten.append(before + word + after)
            if before == "他" || after == "1" { handwritten.append("x" + before + word + after + "y") }
        }
    }
}
// 长度上限的边界。
let lengthUnits = ["a", "中", "👨‍👩‍👧", "e\u{0301}", "क्षि", "🇯🇵", "\r\n", "ab ", "ｶﾞ", "한"]
for unit in lengthUnits {
    for count in [1, 2, 7, 8, 9, 11, 12, 13, 39, 40, 41, 79, 80, 81, 159, 160, 161, 599, 600, 601] {
        handwritten.append(String(repeating: unit, count: count))
    }
}
handwritten.append(String(repeating: "很长的一段文字 with some English words, 数字 12345。", count: 120))
handwritten.append(String(repeating: "selfish ", count: 500) + "的")
handwritten.append(String(repeating: "\u{0301}", count: 300))
handwritten.append(String(repeating: "🇯", count: 301))
handwritten.append("क" + String(repeating: "\u{094D}क", count: 200))

// 随机拼接。
let allPieces: [[String]] = [
    englishWords, chineseWords, japaneseWords, numberPieces, currencyPieces, quotePieces, whitespacePieces, controlPieces,
    punctuationPieces, combiningPieces, emojiPieces, scriptPieces, letterPieces, foldedWords, boundaryCases, amountCases,
    dateCases, sectionCases, currencyCases, keyCases,
]
// 各类片段的权重：词表多，空白与符号次之，控制字符少。
let pieceWeights = [16, 14, 8, 8, 5, 6, 6, 1, 5, 3, 2, 2, 4, 8, 5, 2, 2, 2, 1, 1]
let weightTotal = pieceWeights.reduce(0, +)
let joiners = ["", "", "", "", " ", " ", " ", "\u{3000}", "\u{00A0}", "\t", "_", "1", "的", "\u{200B}", "\u{0301}", "-", "\n", "，", "。"]
let foldSwaps: [(String, String)] = [
    ("ss", "ß"), ("fi", "ﬁ"), ("ff", "ﬀ"), ("st", "ﬆ"), ("st", "ﬅ"), ("s", "ſ"), ("k", "\u{212A}"), ("i", "İ"), ("i", "ı"), ("I", "ı"),
    ("ffi", "ﬃ"), ("fl", "ﬂ"), ("SS", "ẞ"), ("e", "é"), ("a", "а"), ("s", "S"), ("u", "U"),
]
let insertions = ["\u{200B}", "\u{00AD}", "\u{0301}", "\u{200D}", "\u{200C}", "\u{FEFF}", "\u{FE0F}", " ", "\n", "-"]

func randomPiece(_ rng: inout RNG) -> String {
    var roll = rng.below(weightTotal)
    var group = 0
    while roll >= pieceWeights[group] {
        roll -= pieceWeights[group]
        group += 1
    }
    var piece = rng.pick(allPieces[group])
    // 对拉丁词做一点变形：大小写、连字与特殊字母、插入看不见的字符。
    if piece.unicodeScalars.contains(where: { $0.isASCII && $0.properties.isAlphabetic }) {
        switch rng.below(12) {
        case 0: piece = piece.uppercased()
        case 1: piece = piece.capitalized
        case 2, 3:
            let swap = rng.pick(foldSwaps)
            if let range = piece.range(of: swap.0) { piece.replaceSubrange(range, with: swap.1) }
        case 4:
            let swap = rng.pick(foldSwaps)
            piece = piece.replacingOccurrences(of: swap.0, with: swap.1)
        case 5:
            let scalars = Array(piece.unicodeScalars)
            let at = rng.below(scalars.count + 1)
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars[..<at])
            view.append(contentsOf: rng.pick(insertions).unicodeScalars)
            view.append(contentsOf: scalars[at...])
            piece = String(view)
        default: break
        }
    }
    return piece
}

func randomText(_ rng: inout RNG, maxPieces: Int = 7) -> String {
    var text = ""
    let count = 1 + rng.below(maxPieces)
    for index in 0..<count {
        if index > 0 { text += rng.pick(joiners) }
        text += randomPiece(&rng)
    }
    return text
}

var textRNG = RNG(state: 0x5EED_0001)
var randomTexts: [String] = []
for _ in 0..<5000 { randomTexts.append(randomText(&textRNG)) }
// 标量的抽样：每 521 个码位取 1 个，夹在两个拉丁词之间（词边界、字母 / 数字 / 空白的判断、小写映射）。
var scalarSamples: [String] = []
var sampled = 0
for value in stride(from: UInt32(0x80), through: 0x10FFFF, by: 521) {
    guard let scalar = Unicode.Scalar(value) else { continue }
    let character = String(scalar)
    switch sampled % 4 {
    case 0: scalarSamples.append("lazy" + character + "selfish")
    case 1: scalarSamples.append(character + "angry " + character)
    case 2: scalarSamples.append("A" + character + "b 5" + character + "元")
    default: scalarSamples.append(" " + character + "the user said" + character + " x")
    }
    sampled += 1
}

// MARK: - c. MemoryText：逐条求值

let cutPoints = [1, 2, 3, 5, 8, 12, 40, 80, 159, 160, 161, 200, 600]
let allSections: [(String, MemorySections.Section)] = MemorySections.categories.flatMap { category in
    (MemorySections.list(for: category) ?? []).map { (category, $0) }
}

func textRecord(_ text: String) -> String {
    var out: [String: Any] = [:]
    // 与输入相同时省略这几项（文件大小）；测试里缺省按"与输入相同"。
    // Swift 的字符串比较按规范等价；这里要逐标量相同才省略。
    func put(_ key: String, _ value: String) { if !value.unicodeScalars.elementsEqual(text.unicodeScalars) { out[key] = value } }
    put("flatten", MemoryText.flatten(text))
    put("framed", text.replacingOccurrences(of: MemoryText.framingPattern, with: "", options: .regularExpression))
    put("lower", text.lowercased())
    put("clean", MemorySections.clean(text))
    out["compact"] = String(text.lowercased().filter { !$0.isWhitespace })
    out["normalize"] = MemoryText.normalize(text)
    out["units"] = MemoryText.units(text)
    var flags: [String] = []
    if MemoryText.hasForbiddenCharacters(text) { flags.append("forbidden") }
    if MemoryText.containsSecret(text) { flags.append("secret") }
    if MemoryText.matches(MemoryText.diagnosisPattern, text) { flags.append("diagnosis") }
    if MemoryText.matches(MemoryText.moneyPattern, text) { flags.append("money") }
    if MemoryText.isCurrency(text) { flags.append("currency") }
    if MemoryText.isDate(text) { flags.append("date") }
    if MemoryText.isAttributeKey(text) { flags.append("key") }
    out["flags"] = flags
    out["amount"] = orNull(MemoryText.amount(text))
    out["social"] = MemoryText.socialJudgements(in: text).map(\.rawValue)
    out["sections"] = allSections.filter { $0.1.matches(text) }.map { "\($0.0)/\($0.1.key)" }
    let count = text.count
    out["count"] = count
    out["cuts"] = cutPoints.filter { $0 < count }.map { [$0, text.prefix($0).utf8.count] }
    out["excerpt"] = ToolText.excerpt(text, limit: 8)
    return json(["in": text, "out": out] as [String: Any])
}

var textLines: [String] = []
var seenTexts = Set<[UInt32]>()
for text in handwritten + scalarSamples + randomTexts {
    guard seenTexts.insert(text.unicodeScalars.map(\.value)).inserted else { continue }
    textLines.append(textRecord(text))
}
write("text.jsonl", textLines)

// MARK: - c. 两段文字之间的度量

func mutate(_ text: String, _ rng: inout RNG) -> String {
    switch rng.below(9) {
    case 0: return text.uppercased()
    case 1: return text + rng.pick(joiners) + randomPiece(&rng)
    case 2: return randomPiece(&rng) + rng.pick(joiners) + text
    case 3:
        let characters = Array(text)
        guard characters.count > 2 else { return text }
        let from = rng.below(characters.count - 1)
        let to = from + 1 + rng.below(characters.count - from - 1)
        return String(characters[from..<to])
    case 4: return text.replacingOccurrences(of: " ", with: rng.pick(["", "\n", "\u{3000}", "  ", "\t"]))
    case 5: return "用户表示" + text
    case 6: return "2026-10-19 " + text + " the user said that"
    case 7:
        var characters = Array(text)
        guard characters.count > 1 else { return text }
        characters.remove(at: rng.below(characters.count))
        return String(characters)
    default: return String(text.reversed())
    }
}

func pairRecord(_ a: String, _ b: String) -> String {
    json([
        "a": a, "b": b,
        "coverage": [MemoryText.coverage(of: a, in: b), MemoryText.coverage(of: b, in: a)],
        "nearlySame": [MemoryText.nearlySame(a, b, threshold: 0.8), MemoryText.nearlySame(a, b, threshold: 0.5), MemoryText.nearlySame(a, b, threshold: 1)],
        "verbatim": [
            MemoryText.verbatimFraction(of: a, in: [b], runLength: 12), MemoryText.verbatimFraction(of: a, in: [b], runLength: 3),
            MemoryText.verbatimFraction(of: b, in: [a], runLength: 1), MemoryText.verbatimFraction(of: a, in: [b], runLength: 0),
        ],
    ] as [String: Any])
}

var pairLines: [String] = []
let handPairs: [(String, String)] = [
    ("", ""), ("a", ""), ("", "a"), ("a", "a"), ("a", "A"), ("a b", "b a"), ("周五交报告", "周五交报告"), ("周五交报告", "周五要交报告"),
    ("用户表示周五交报告", "周五交报告"), ("the user said that the report is due Friday", "report is due friday"),
    ("2026-10-19 当天开会", "开会"), ("Amai 的重构方案", "amai 的 重构 方案"), ("Amai", "amai amai"), ("Amai", "xamai"),
    ("重构", "重"), ("重", "重构"), ("abc 重", "重 abc"), ("ａｂｃ", "abc"), ("İstanbul", "i̇stanbul"), ("İstanbul", "istanbul"),
    ("ΣΑΣ", "σας"), ("ΣΑΣ", "σασ"), ("straße", "STRASSE"), ("e\u{0301}", "é"), ("é", "e"), ("ガ", "ｶﾞ"), ("①②", "12"), ("Ⅳ", "iv"),
    ("👨‍👩‍👧 家人", "家人 👨‍👩‍👧"), ("a\u{0301}b", "ab"), ("क्षि क्षि", "क्षि"), ("12 34", "1234"), ("12中34", "12 中 34"),
    ("用户", "用户"), ("用户表示", ""), ("the user said", "the user said"), ("据用户自述，每天跑步五公里", "每天跑步五公里"),
    ("ユーザーによると毎日走る", "毎日走る"), ("第一行文字第二行文字第三行文字", "第一行文字\n第二行文字\n第三行文字"),
    ("The Quick Brown Fox Jumps", "the quick  brown\tfox jumps over"), ("abcdefghijkl", "abcdefghijkl"), ("abcdefghijk", "abcdefghijk"),
    ("abcdefghijklm", "xabcdefghijklx"), ("一二三四五六七八九十一二", "一二三四五六七八九十一二三"), ("a b c d e f g h i j k l", "abcdefghijkl"),
    ("A\u{00A0}B\u{3000}C\u{2028}D\u{200B}E", "abcde"), ("A\u{00A0}B\u{3000}C\u{2028}D\u{200B}E", "abcd\u{200B}e"), ("\r\n\r\n", "\r\n"),
    ("x\r\ny", "xy"), ("İİİİİİİİİİİİ", "i̇i̇i̇i̇i̇i̇i̇i̇i̇i̇i̇i̇"), ("ﬁﬁﬁﬁﬁﬁﬁﬁﬁﬁﬁﬁ", "fififififififififififififi"),
]
for (a, b) in handPairs { pairLines.append(pairRecord(a, b)) }
var pairRNG = RNG(state: 0x5EED_0002)
for _ in 0..<3000 {
    let a = randomText(&pairRNG, maxPieces: 10)
    var b: String
    switch pairRNG.below(5) {
    case 0: b = randomText(&pairRNG, maxPieces: 10)
    case 1: b = a
    default:
        b = mutate(a, &pairRNG)
        if pairRNG.chance(40) { b = mutate(b, &pairRNG) }
    }
    if pairRNG.chance(30) { b = mutate(b, &pairRNG) }
    pairLines.append(pairRecord(a, b))
}
// 多段证据原文与总量上限：原文用"片段 × 次数"表示，测试里展开。
func repeated(_ parts: [(String, Int)]) -> String { parts.map { String(repeating: $0.0, count: $0.1) }.joined() }
let verbatimCases: [(text: [(String, Int)], sources: [[(String, Int)]], run: Int)] = [
    ([("第一行文字第二行文字第三行文字第四行文字", 1)], [[("第一行文字", 1)], [("第二行文字", 1)], [("第三行文字", 1)], [("第四行文字", 1)]], 5),
    ([("第一行文字第二行文字第三行文字第四行文字", 1)], [[("第一行文字", 1)], [("第二行文字", 1)], [("第三行文字", 1)], [("第四行文字", 1)]], 6),
    ([("abcdefghijklmnopqrstuvwxyz", 1)], [[("x", 199_990)], [("abcdefghijklmnopqrstuvwxyz", 1)]], 5),
    ([("abcdefghijklmnopqrstuvwxyz", 1)], [[("x", 199_990)], [("abcdefghijklmnopqrstuvwxyz", 1)]], 12),
    ([("abcdefghijklmnopqrstuvwxyz", 1)], [[("x", 200_000)], [("abcdefghijklmnopqrstuvwxyz", 1)]], 5),
    ([("abcdefghijklmnopqrstuvwxyz", 1)], [[("x ", 100_000)], [("abcdefghijklmnopqrstuvwxyz", 1)]], 5),
    ([("abcdefghijklmnopqrstuvwxyz", 1)], [[("x ", 99_990)], [("abcdefghijklmnopqrstuvwxyz", 1)]], 5),
    ([("abcdefghijklmnopqrstuvwxyz", 1)], [[(" ", 250_000)], [("abcdefghijklmnopqrstuvwxyz", 1)]], 5),
    ([("abcdefghijklmnopqrstuvwxyz", 1)], [[("x", 199_995), ("abcdefghijklmnopqrstuvwxyz", 1)]], 5),
    ([("abcdefghijklmnopqrstuvwxyz", 1)], [[("👨‍👩‍👧", 199_995), ("abcdefghijklmnopqrstuvwxyz", 1)]], 5),
    ([("ab", 30)], [[("ab", 6)]], 12), ([("ab", 30)], [[("ab", 5), ("a", 1)]], 12), ([("ab", 30)], [], 12), ([("ab", 3)], [[("ab", 30)]], 12),
    ([("中文English混排 Mixed 文本，照抄判定", 2)], [[("中文english混排", 1)], [("mixed文本，照抄判定中文", 1)]], 12),
    ([("中文English混排 Mixed 文本，照抄判定", 2)], [[("中文english混排", 1)], [("mixed文本，照抄判定中文", 1)]], 8),
    ([("A\u{00A0}B\u{3000}C\u{2028}D\u{200B}E", 4)], [[("abcd\u{200B}e", 4)]], 4), ([("İstanbul", 3)], [[("i̇stanbul", 3)]], 6),
    ([("e\u{0301}clair ", 5)], [[("éclair", 5)]], 6), ([("🇯🇵🇨🇳", 8)], [[("🇯🇵🇨🇳", 3)]], 4), ([("x", 11)], [[("x", 40)]], 12),
    ([("x", 12)], [[("x", 12)]], 12), ([("x", 12)], [[("x", 11)], [("x", 11)]], 12), ([("x", 13)], [[("x", 12)]], 12),
]
for item in verbatimCases {
    let text = repeated(item.text)
    let sources = item.sources.map(repeated)
    pairLines.append(json([
        "text": item.text.map { [$0.0, $0.1] as [Any] }, "sources": item.sources.map { $0.map { [$0.0, $0.1] as [Any] } },
        "runLength": item.run, "out": MemoryText.verbatimFraction(of: text, in: sources, runLength: item.run),
    ] as [String: Any]))
}
write("pairs.jsonl", pairLines)

// MARK: - ToolText.page

var pageLines: [String] = []
var pageRNG = RNG(state: 0x5EED_0003)
for index in 0..<400 {
    let count = pageRNG.below(8)
    var entries: [String] = []
    for _ in 0..<count {
        var entry = randomText(&pageRNG, maxPieces: 4)
        if pageRNG.chance(30) { entry = String(repeating: entry, count: 1 + pageRNG.below(12)) }
        entries.append(entry)
    }
    let offset = pageRNG.pick([0, 0, 20, 7])
    let limit = index % 5 == 0 ? count : pageRNG.pick([20, 50, 1, 3])
    let budget = pageRNG.pick([0, 100, 120, 121, 130, 150, 200, 400, 1000, 6000])
    let page = ToolText.page(entries, offset: offset, limit: limit, budget: budget)
    pageLines.append(json(["entries": entries, "offset": offset, "limit": limit, "budget": budget, "text": page.text, "shown": page.shown] as [String: Any]))
}
write("page.jsonl", pageLines)

// MARK: - d. GenerationPlanner.nextRun

struct PlannerCase {
    var zone: Int
    var now: Double
    var incremental: Double?
    var dayClose: Double?
    var ingested: Double
    var nextIncremental: Double?
    var nextDayClose: Double?
}

func plannerRecord(_ item: PlannerCase) -> String {
    func date(_ value: Double?) -> Date? { value.map { Date(timeIntervalSince1970: $0) } }
    let planner = GenerationPlanner(calendar: calendar(zones[item.zone]))
    let run = planner.nextRun(
        now: date(item.now)!, incrementalCursor: date(item.incremental), dayCloseCursor: date(item.dayClose),
        ingestedUntil: date(item.ingested)!, nextAfterIncremental: date(item.nextIncremental), nextAfterDayClose: date(item.nextDayClose)
    )
    return json([
        "tz": zoneNames[item.zone], "now": item.now, "inc": orNull(item.incremental), "dc": orNull(item.dayClose),
        "ingested": item.ingested, "nextInc": orNull(item.nextIncremental), "nextDc": orNull(item.nextDayClose),
        "out": orNull(run.map { ["mode": $0.mode.rawValue, "start": $0.start.timeIntervalSince1970, "end": $0.end.timeIntervalSince1970] as [String: Any] }),
    ] as [String: Any])
}

var plannerCases: [PlannerCase] = []
/// 一个时区里值得围着转的"日界"：普通的几天，加上每次夏令时切换所在那一天的开始、结束与切换时刻本身。
func anchors(_ zone: Int) -> [Double] {
    var result: [Double] = []
    let calendar = calendar(zones[zone])
    for base in [utc(2026, 10, 19, 12), utc(2026, 1, 1, 12), utc(2024, 2, 29, 12), utc(2025, 12, 31, 12)] {
        let dayStart = calendar.startOfDay(for: Date(timeIntervalSince1970: base))
        result.append(dayStart.timeIntervalSince1970)
        result.append(calendar.date(byAdding: .day, value: 1, to: dayStart)!.timeIntervalSince1970)
    }
    for transition in transitionsByZone[zone] {
        let dayStart = calendar.startOfDay(for: Date(timeIntervalSince1970: transition))
        result.append(dayStart.timeIntervalSince1970)
        result.append(calendar.date(byAdding: .day, value: 1, to: dayStart)!.timeIntervalSince1970)
        result.append(transition)
        // 切换前一刻所在的那一天（切换正好在午夜时，它是前一天）。
        let before = calendar.startOfDay(for: Date(timeIntervalSince1970: transition - 1))
        result.append(before.timeIntervalSince1970)
    }
    return result
}
let anchorsByZone = zones.indices.map(anchors)

// 手写的组合：围绕每个日界，把各个条件逐一推到边界的两侧。
let graces: [Double] = [1800 - 1, 1800, 1800 + 1]
for zone in zones.indices {
    for anchor in anchorsByZone[zone] {
        // anchor 当作"某一天的结束"：数据在它之前的那一天里。
        let dayData = anchor - 6 * 3600
        for grace in graces {
            for ingestedDelta in [-1.0, 0, 1] {
                // 增量已经过了这一天 / 正好到这一天结束 / 差一秒 / 从未运行。
                for cursor in [anchor + 60, anchor, anchor - 1, nil] as [Double?] {
                    for nextIncremental in [nil, anchor - 1, anchor, anchor + 1, anchor + 3600] as [Double?] {
                        plannerCases.append(PlannerCase(
                            zone: zone, now: anchor + grace, incremental: cursor, dayClose: nil, ingested: anchor + ingestedDelta,
                            nextIncremental: nextIncremental, nextDayClose: dayData
                        ))
                    }
                }
            }
        }
        // 增量：从日界前不同的位置开始，看跨日界、单次上限、间隔与水位。
        for startDelta in ([-3 * 3600.0, -7200 - 1, -7200, -7200 + 1, -1200 - 1, -1200, -1200 + 1, -600, -1, 0, 1, 600] as [Double]) {
            let cursor = anchor + startDelta
            for nowDelta in ([180.0, 180 + 1199, 180 + 1200, 180 + 1201, 180 + 7199, 180 + 7200, 180 + 7201, 6 * 3600, 30 * 3600] as [Double]) {
                let now = cursor + nowDelta
                for nextDelta in ([0.0, 1, 1199, 1200, 1201, 5000, 90_000] as [Double]) {
                    plannerCases.append(PlannerCase(
                        zone: zone, now: now, incremental: cursor, dayClose: nil, ingested: now, nextIncremental: cursor + nextDelta, nextDayClose: nil
                    ))
                }
                plannerCases.append(PlannerCase(
                    zone: zone, now: now, incremental: nil, dayClose: nil, ingested: now - 600, nextIncremental: cursor, nextDayClose: cursor
                ))
                plannerCases.append(PlannerCase(
                    zone: zone, now: now, incremental: cursor, dayClose: anchor, ingested: cursor + 1500, nextIncremental: cursor + 30, nextDayClose: cursor + 30
                ))
            }
        }
    }
}
// 随机。
var plannerRNG = RNG(state: 0x5EED_0004)
func jitter(_ rng: inout RNG, _ span: Int) -> Double {
    // 多数是整秒，少数带半秒 / 四分之一秒（都是二进制里精确的小数）。
    let whole = Double(rng.below(2 * span + 1) - span)
    return rng.chance(10) ? whole + rng.pick([0.5, 0.25, 0.75]) : whole
}
for _ in 0..<6000 {
    let zone = plannerRNG.below(zones.count)
    let anchor = plannerRNG.chance(70)
        ? plannerRNG.pick(anchorsByZone[zone])
        : utc(2024, 1, 1) + Double(plannerRNG.below(3 * 365 * 86_400))
    let now = anchor + plannerRNG.pick([0, 1800, -1800, 3600, 86_400, 7200]) + jitter(&plannerRNG, plannerRNG.pick([2, 600, 7200, 86_400, 200_000]))
    let incremental: Double? = plannerRNG.chance(12) ? nil : now - Double(plannerRNG.below(plannerRNG.pick([600, 7200, 20_000, 200_000]))) + jitter(&plannerRNG, 2)
    let ingested = plannerRNG.chance(40) ? now : now - Double(plannerRNG.below(plannerRNG.pick([200, 3600, 30_000]))) + jitter(&plannerRNG, 300)
    var nextIncremental: Double?
    if !plannerRNG.chance(12) {
        let base = incremental ?? (now - Double(plannerRNG.below(100_000)))
        nextIncremental = base + Double(plannerRNG.below(plannerRNG.pick([2, 1300, 9000, 100_000]))) + (plannerRNG.chance(10) ? jitter(&plannerRNG, 1300) : 0)
    }
    var nextDayClose: Double?
    if !plannerRNG.chance(15) {
        nextDayClose = plannerRNG.chance(50)
            ? anchor + jitter(&plannerRNG, plannerRNG.pick([1, 3600, 90_000]))
            : now - Double(plannerRNG.below(plannerRNG.pick([3600, 90_000, 400_000])))
    }
    let dayClose: Double? = plannerRNG.chance(50) ? nil : anchor - Double(plannerRNG.below(200_000))
    plannerCases.append(PlannerCase(
        zone: zone, now: now, incremental: incremental, dayClose: dayClose, ingested: ingested, nextIncremental: nextIncremental, nextDayClose: nextDayClose
    ))
}
// 手写组合很多而结果的种类很少：全部求值，随机的全留，手写的按结果分类后每类每 40 条留 1 条（各时区的日界都还在）。
var plannerLines: [String] = []
let handCount = plannerCases.count - 6000
var plannerKept: [String: Int] = [:]
for (index, item) in plannerCases.enumerated() {
    let line = plannerRecord(item)
    if index < handCount {
        let kind = "\(item.zone)|" + (line.contains("\"out\":null") ? "nil" : line.contains("day_close") ? "day" : "inc")
        plannerKept[kind, default: 0] += 1
        if plannerKept[kind]! % 40 != 1 { continue }
    }
    plannerLines.append(line)
}
write("planner.jsonl", plannerLines)

// MARK: - e. 时间的解析与格式

func naive(_ seconds: Double, _ pattern: String = "yyyy-MM-dd HH:mm:ss") -> String {
    let formatter = DateFormatter()
    formatter.calendar = utcCalendar()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")!
    formatter.dateFormat = pattern
    return formatter.string(from: Date(timeIntervalSince1970: seconds))
}

var timeTexts: [String] = [
    // ISO 8601
    "2026-10-19T03:04:05Z", "2026-10-19T03:04:05+09:00", "2026-10-19T03:04:05-04:00", "2026-10-19T03:04:05+0900", "2026-10-19T03:04:05+09",
    "2026-10-19T03:04:05z", "2026-10-19t03:04:05Z", "2026-10-19t03:04:05z", "2026-10-19 03:04:05Z", "2026-10-19 03:04:05+09:00",
    "2026-10-19T03:04:05.123Z", "2026-10-19T03:04:05.1Z", "2026-10-19T03:04:05,123Z", "2026-10-19T03:04:05.123456789+09:00", "2026-10-19T03:04Z",
    "2026-10-19T03Z", "2026-10-19Z", "2026-10-19T03:04:05", "20261019T030405Z", "2026-10-19T030405Z", "20261019T03:04:05Z", "2026-10-19T24:00:00Z",
    "2026-10-19T23:59:60Z", "2026-13-01T00:00:00Z", "2026-02-30T00:00:00Z", "2026-00-10T00:00:00Z", "2026-10-00T00:00:00Z", "2026-10-32T00:00:00Z",
    "2026-10-19T25:00:00Z", "2026-10-19T03:60:00Z", "2026-10-19T03:04:61Z", "2026-10-19T03:04:05+25:00", "2026-10-19T03:04:05+09:60", "2026-10-19T03:04:05 Z",
    " 2026-10-19T03:04:05Z", "2026-10-19T03:04:05Z ", "2026-10-19T03:04:05Zx", "2026-10-19T03:04:05ZZ", "2026-10-19T03:04:05+00:00", "2026-10-19T03:04:05-00:00",
    "2026-10-19T03:04:05+00", "2026-10-19T03:04:05GMT", "2026-10-19T03:04:05 +09:00", "2026-10-19T03:04:05+9:00", "2026-10-19T3:04:05Z", "2026-10-19T03:4:05Z",
    "2026-1-19T03:04:05Z", "026-10-19T03:04:05Z", "12026-10-19T03:04:05Z", "2026-10-19T03:04:05+09:00:00", "2026-10-19T03:04:05−09:00", "2026-10-19T03:04:05UTC",
    "2026-10-19T03:04:05Z\n", "2026-W43-1T03:04:05Z", "2026-292T03:04:05Z", "2026-10-19T03:04:05+0930", "2026-10-19T03:04:05-0330", "2024-02-29T12:00:00Z",
    "2026-02-29T12:00:00Z", "1970-01-01T00:00:00Z", "0001-01-01T00:00:00Z", "9999-12-31T23:59:59Z", "2026-10-19T03:04:05.Z", "２０２６-10-19T03:04:05Z",
    "2026-10-19T03:04:05+09:0", "2026-10-19T03:04:05+", "2026-10-19T03:04:05-", "2026-10-19T", "2026-10-19T03:04:05+0", "2026-10-19T03:04:05+090",
    "2026-10-19T03:04:05+09000", "2026-10-19T03:04:05+09:000", "2026/10/19T03:04:05Z", "2026-10-19T03.04.05Z", "2026-10-19T03:04:05.123", "2026-10-19 03:04:05.123Z",
    // 本地格式
    "2026-10-19 03:04:05", "2026-10-19T03:04:05", "2026-10-19 03:04", "2026-10-19", "2026-10-19 00:00:00", "2026-10-19 23:59:59", "2026-10-19 24:00:00",
    "2026-10-19 24:00", "2026-10-19 25:00:00", "2026-10-19 12:60:00", "2026-10-19 12:00:60", "2026-10-19 12:00:61", "2026-10-19 12:59:59", "2026-13-01 00:00:00",
    "2026-00-01 00:00:00", "2026-01-00 00:00:00", "2026-01-32 00:00:00", "2026-02-29 00:00:00", "2026-02-30", "2024-02-29", "2024-02-30", "2026-04-31", "2026-13-01",
    "2026-00-01", "2026-01-00", "2026-1-5 3:04:05", "2026-01-05 3:4:5", "2026-1-5", "2026-1-5 3:04", "2026-01-05 03:4", "2026-001-005 003:004:005", "2026-001-005",
    "02026-01-05", "02026-01-05 03:04:05", "26-01-05 03:04:05", "26-01-05", "226-01-05", "1-01-05", "0-01-05", "0000-01-05", "0001-01-05", "9999-12-31", "10000-01-01",
    "99999-01-01 00:00:00", "2026-01-05  03:04:05", "2026-01-05   03:04", " 2026-01-05 03:04:05", "2026-01-05 03:04:05 ", "  2026-01-05  ", "2026-01-05 ", " 2026-01-05",
    "2026-01-05\t03:04:05", "2026-01-05\u{00A0}03:04:05", "2026-01-05\u{3000}03:04:05", "2026-01-05\n03:04:05", "2026-01-05 03:04:05\n", "2026-01-05\n",
    "2026-01-05 03:04:05 PM", "2026-01-05 03:04 PM", "2026-01-05 3pm", "2026-01-05 03:04:05Z", "2026-01-05 03:04:05.5", "2026-01-05 03:04:05,5", "2026-01-05 03:04:05x",
    "2026-01-05 03:04x", "2026-01-05x", "2026-01-05 abc", "2026-01-05T", "2026-01-05T03", "2026-01-05 03", "2026-01-05T03:04", "2026-01-05t03:04:05", "2026-01-05T03:04:05 ",
    "2026-01-05 T 03:04:05", "2026-01-05T 03:04:05", "2026-01-05 03:04:05 JST", "2026-01-05 03:04:05 +0900", "2026-01-05 03:04:05+09:00", "-2026-01-05", "+2026-01-05",
    "2026--01-05", "2026-+01-05", "2026-01--05", "2026-01-05 -3:04:05", "2026-01-05 +3:04:05", "2026-01-05 03:-4:05", "2026-01-05 03:04:-5", "２０２６-01-05",
    "２０２６-０１-０５ ０３:０４:０５", "2026-０１-05", "٢٠٢٦-٠١-٠٥", "٢٠٢٦-٠١-٠٥ ٠٣:٠٤:٠٥", "2026/01/05", "2026/01/05 03:04:05", "2026.01.05", "2026年1月5日", "20260105",
    "20260105 030405", "2026-0105", "202601-05", "2026-01-05 0304", "2026-01-05 03:0405", "2026-01-05 030405", "2026 01 05", "2026 - 01 - 05", "2026- 01-05", "2026 -01-05",
    "2026-01 -05", "2026-01- 05", "2026-01-05 03 :04:05", "2026-01-05 03: 04:05", "2026-01-05 03:04 :05", "2026-01-05 03:04: 05", "2026-01-05 03：04：05", "2026‐01‐05",
    "2026-01-05 3:04 AM", "2026-01-05 15:04:05", "2026-01-05 15:04", "2026-1-05", "2026-01-5", "2026-012-05", "2026-01-055", "2026-01-05 003:04:05", "2026-01-05 03:004:05",
    "2026-01-05 03:04:005", "2026-01-05 03:04:0005", "2026-01-05 0:0:0", "2026-01-05 0:0", "2026-1-1 1:1:1", "2026-12-31 23:59:59", "2026-12-31 23:59", "2026-12-31",
    "", " ", "today", "now", "yesterday", "2026", "2026-01", "2026-01-", "01-05", "03:04:05", "03:04", "2026-01-05 :04:05", "2026-01-05 03::05", "2026-01-05 03:04:",
    "2026-01-05 03:", "2026-01-05 03:04:05:06", "2026-01-05-06", "2026-01-05 03:04:05 2026-01-06", "１", "一月五日", "2026-Jan-05", "Jan 5, 2026", "2026-01-05 noon",
    "2026-01-05 12:00:00.000", "2026-1-5T3:4:5", "2026-01-05T3:04:05", "1970-01-01 00:00:00", "1970-01-01", "2038-01-19 03:14:08", "2100-02-28 12:00", "2100-02-29",
    "2000-02-29", "1900-02-29", "2026-01-05 12:5", "2026-01-05 1:05", "2026-01-05 01:5:5", "+2026-01-05 03:04:05", "2026-01-05 03:04:05 ", "\t2026-01-05", "2026-01-05\t",
    "\u{3000}2026-01-05", "2026-01-05\u{3000}", "\u{00A0}2026-01-05", "2026-01-05\u{00A0}", "\u{200B}2026-01-05", "2026-01-05\u{200B}", "\n2026-01-05", "2026-01-05 03:04\n",
    "2026-01-05\u{2028}", "[2026-01-05]", "\"2026-01-05\"", "2026-01-05.", "2026-01-05,", "2026-01-05 03:04:05.", "2026-01-05 03.04.05", "2026-01-05 03-04-05",
    "2026-01-05_03:04:05", "2026-01-05 3", "2026-01-05 03:04:5", "2026-01-05 03:4:05", "2026-01-05 3:04:5",
]
var timeLines: [String] = []
func parseRecord(_ text: String, _ zone: TimeZone) {
    for endOfDay in [false, true] {
        let parsed = ObservationTools.parse(text, timeZone: zone, endOfDay: endOfDay)
        timeLines.append(json([
            "op": "parse", "text": text, "tz": zone.identifier, "endOfDay": endOfDay, "out": orNull(parsed?.timeIntervalSince1970),
        ] as [String: Any]))
    }
}
for text in timeTexts {
    // 手写的写法在四个时区里各解析一遍（带偏移的 ISO 写法不该随时区变，其余的要变）。
    for index in [0, 1, 2, 4] { parseRecord(text, zones[index]) }
}
for (index, zone) in zones.enumerated() where !transitionsByZone[index].isEmpty {
    // 每个时区的夏令时切换前后：墙上时间（切换前、切换后两种偏移各算一遍，空档与重叠里的时间都在其中）与只有日期的写法。
    var own = Set<String>()
    for transition in transitionsByZone[index] {
        let before = Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: transition - 1)))
        let after = Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: transition)))
        for offset in [before, after] {
            for step in stride(from: -4.0, through: 4.0, by: 1) {
                own.insert(naive(transition + offset + step * 1800))
                own.insert(naive(transition + offset + step * 1800 + 1799, "yyyy-MM-dd HH:mm"))
            }
            for delta in [-1.0, 0, 1] {
                own.insert(naive(transition + offset + delta))
                own.insert(naive(transition + offset + delta, "yyyy-MM-dd'T'HH:mm:ss"))
            }
            for day in [-1.0, 0, 1] { own.insert(naive(transition + offset + day * 86_400, "yyyy-MM-dd")) }
        }
    }
    for text in own.sorted() { parseRecord(text, zone) }
}
// 格式：切换前后与随机时刻。
var formatRNG = RNG(state: 0x5EED_0005)
func formatRecord(_ seconds: Double, _ zone: TimeZone) {
    timeLines.append(json([
        "op": "format", "t": seconds, "tz": zone.identifier, "out": ObservationTools.format(Date(timeIntervalSince1970: seconds), timeZone: zone),
    ] as [String: Any]))
}
for (index, zone) in zones.enumerated() {
    for transition in transitionsByZone[index] {
        for delta in [-3600.0, -1, 0, 1, 1800, 3600] { formatRecord(transition + delta, zone) }
    }
    for seconds in [0.0, 1, 86_399, 86_400, utc(2026, 10, 19, 3, 4, 5), utc(2026, 12, 31, 23, 59, 59), utc(2027, 1, 1), utc(2024, 2, 29, 12), utc(2038, 1, 19, 3, 14, 8)] {
        formatRecord(seconds, zone)
        // 小数秒：DateFormatter 不四舍五入到下一秒。
        formatRecord(seconds + 0.5, zone)
        formatRecord(seconds + 0.999, zone)
    }
    for _ in 0..<150 {
        // 1990–2037 年之间的随机时刻。
        formatRecord(utc(1990, 1, 1) + Double(formatRNG.below(48 * 365 * 86_400)), zone)
    }
}
write("time.jsonl", timeLines)

// MARK: - f. EvidenceRef(parsing:)

let uuidSample = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
var evidenceInputs: [String] = [
    "b:123", "[b:123]", " [B： 123] ", "b：123", "B:123", "b: 123", "b:  123", "b:\t123", "b :123", "b123", "B123", "b 123", "[b123]", "[ b:123 ]", "[[b:123]]",
    "[b:123", "b:123]", "b:0", "b:00", "b:-1", "b:+12", "b:１２", "b:12.0", "b:1e3", "b:0x10", "b:007", "b:0000000000000000007", "b:000000000000000007",
    "b:999999999999999999", "b:9223372036854775807", "b:9223372036854775808", "b:1234567890123456789", "b:123456789012345678", "b:12a", "b:", "b", "", " ", "[]",
    "[ ]", "b:1 2", "b:1\n", "b:1\u{00A0}", "b:\u{00A0}1", "b:\u{3000}1", "b:\u{200B}1", "b:٣", "b0", "b00", "b007", "b-1", "b+1", "b１２", "b1２", "b:1\u{0301}",
    "b\u{0301}:1", "b:\u{0301}1", "ｂ:1", "Ｂ:1", "ｂ１", "b::1", "b：：1", "b:：1", "：b:1", "b：1：", "bb:1", "B:b:1", "x:1", "p:1", "m-1", "1", "123", ":123", "：123",
    "o:abc", "O:abc", "o：abc", "o: abc", "oabc", "o:ABC-def_0.9", "o:" + uuidSample, "[o:" + uuidSample + "]", "o:" + uuidSample.lowercased(),
    "o:a/b", "o:../x", "o:a b", "o:a\"b", "o:a'b", "o:a\nb", "o:a\tb", "o:é", "o:中", "o:a%20b", "o:a;b", "o:a\u{0000}b", "o:a\u{200B}b", "o:.", "o:-", "o:_",
    "o:" + String(repeating: "a", count: 63), "o:" + String(repeating: "a", count: 64), "o:" + String(repeating: "a", count: 65), "o: " + String(repeating: "a", count: 64),
    "[o:" + String(repeating: "a", count: 64) + "]", "[o:" + String(repeating: "a", count: 65) + "]", "o:" + String(repeating: "a", count: 64) + " ", "o:1", "o:0", "o",
    "o:", "o: ", "O", "[o:]", "o:[abc]", "o:abc]", "[o:abc", "o:ａｂｃ", "o:a\u{0301}",
    "a:" + uuidSample, "A:" + uuidSample, "a：" + uuidSample, "a: " + uuidSample, "[a:" + uuidSample + "]", "a:" + uuidSample.lowercased(),
    "a:e621E1f8-c36c-495A-93fc-0C247a3e6e5F", "a:" + uuidSample.replacingOccurrences(of: "-", with: ""), "a:{" + uuidSample + "}", "a:" + uuidSample + "x",
    "a:" + uuidSample + "-", "a:" + uuidSample + "0", "a:" + uuidSample + " ", "a:x" + uuidSample, "a:" + String(uuidSample.dropLast()), "a:" + String(uuidSample.dropFirst()),
    "a:G621E1F8-C36C-495A-93FC-0C247A3E6E5F", "a:E621E1F8_C36C_495A_93FC_0C247A3E6E5F", "a:E621E1F8-C36C-495A-93FC0C247A3E6E5F-", "a:E621E1F-8C36C-495A-93FC-0C247A3E6E5F",
    "a:E621E1F8-C36C-495A-93FC-0C247A3E6E5", "a:Ｅ621E1F8-C36C-495A-93FC-0C247A3E6E5F", "a:E621E1F8‐C36C‐495A‐93FC‐0C247A3E6E5F", "a:00000000-0000-0000-0000-000000000000",
    "a:ffffffff-ffff-ffff-ffff-ffffffffffff", "a:FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", "a:urn:uuid:" + uuidSample, "a:" + uuidSample + uuidSample.prefix(27),
    "a:" + uuidSample + uuidSample.prefix(28), "a:" + uuidSample + uuidSample.prefix(29), "a:E621E1F8-C36C-495A-93FC-0C247A3E6E5F\n", "a:E621E1F8 C36C 495A 93FC 0C247A3E6E5F",
    "a:E621E1F8-C36C-495A-93FC-0C247A3E6E 5F", "a:e621e1f8-c36c-495a-93fc-0c247a3e6e5g", "a:0x21E1F8-C36C-495A-93FC-0C247A3E6E5F", "a:+621E1F8-C36C-495A-93FC-0C247A3E6E5F",
    "a:-621E1F8-C36C-495A-93FC-0C247A3E6E5F", "a:E621E1F8-C36C-495A-93FC-0C247A3E6E5F\u{0301}", "a:", "a", "a:1", "a:abc", "a123", uuidSample, "a" + uuidSample,
    "[A： " + uuidSample.lowercased() + " ]", "\ta:" + uuidSample + "\t", "\u{3000}a:" + uuidSample, "\na:" + uuidSample, "a:\n" + uuidSample,
    "b:123 ", " b:123", "\tb:123", "\u{00A0}b:123\u{00A0}", "\u{3000}b:123\u{3000}", "\u{200B}b:123", "b:123\u{200B}", "\nb:123", "b:123\n", "\u{FEFF}b:123",
    "[b:123]\n", "[b:123] ", " [b:123]", "[ b: 123 ]", "[b：123]", "［b:123］", "【b:123】", "(b:123)", "<b:123>", "\"b:123\"", "'b:123'", "`b:123`", "b:123,", "b:123。",
    "b:123, b:124", "b:123 b:124", "[b:123][b:124]", "[b:123, b:124]", "b:123-124", "b:#123", "#123", "b#123", "b=123", "b.123", "b/123", "b_123",
    "[", "]", "][", "[b", "b]", "[b]", "[b:]", "[:1]", "[b:1]]", "[[b:1]", "\u{0301}", "b\u{0301}1", "B\u{0301}:1", "🇯🇵:1", "b:🇯🇵", "b:1️⃣",
]
var evidenceRNG = RNG(state: 0x5EED_0006)
let evidencePrefixes = ["b:", "B:", "b：", "b: ", "b", "[b:", "o:", "O:", "o：", "o: ", "[o:", "a:", "A:", "a：", "a: ", "[a:", "x:", "p:", "", " ", "[", "b :", "ｂ:", "b:\u{00A0}", "b\u{0301}:"]
let evidenceBodies = [
    "1", "12", "123", "0", "007", "+12", "-3", "１２", "12a", "999999999999999999", "1000000000000000000", "9223372036854775807", " 12", "12 ", "1 2", "٣",
    uuidSample, uuidSample.lowercased(), String(uuidSample.dropLast()), uuidSample + "0", uuidSample.replacingOccurrences(of: "-", with: ""), "abc", "A-b_c.9",
    "a/b", "a b", "é", "中", "", String(repeating: "z", count: 64), String(repeating: "z", count: 65), String(repeating: "9", count: 18), String(repeating: "9", count: 19),
    String(repeating: "0", count: 64) + "1", "b:1", "：1", ":1", "\u{0301}", "1\u{0301}", "\u{200B}7",
]
let evidenceSuffixes = ["", "", "", "]", " ", "\n", " ]", "] ", "\u{3000}", "\u{00A0}", "\t", "\u{200B}", ":", "：", "x"]
for _ in 0..<4000 {
    var text = evidenceRNG.pick(["", "", "", " ", "\t", "\u{3000}", "[", "[ "])
    text += evidenceRNG.pick(evidencePrefixes) + evidenceRNG.pick(evidenceBodies) + evidenceRNG.pick(evidenceSuffixes)
    evidenceInputs.append(text)
}
var evidenceLines: [String] = []
var seenEvidence = Set<[UInt32]>()
for raw in evidenceInputs {
    guard seenEvidence.insert(raw.unicodeScalars.map(\.value)).inserted else { continue }
    evidenceLines.append(json(["in": raw, "out": orNull(EvidenceRef(parsing: raw)?.label)] as [String: Any]))
}
write("evidence.jsonl", evidenceLines)

// MARK: - 字符类别（全部码位）

func ranges(_ member: (Unicode.Scalar) -> Bool) -> [[Int]] {
    var result: [[Int]] = []
    var start: Int?
    var previous = -1
    for value in 0...0x10FFFF {
        guard let scalar = Unicode.Scalar(UInt32(value)), member(scalar) else { continue }
        if start != nil, value == previous + 1 {
            previous = value
            continue
        }
        if let open = start { result.append([open, previous]) }
        start = value
        previous = value
    }
    if let open = start { result.append([open, previous]) }
    return result
}

/// 一个 ICU 字符类在全部码位上的成员：把所有码位排成一个字符串，逐个匹配。
func regexRanges(_ pattern: String, options: NSRegularExpression.Options = []) -> [[Int]] {
    let regex = try! NSRegularExpression(pattern: pattern, options: options)
    var members = Set<UInt32>()
    // 分块：每块 4096 个码位，各自成一个字符串。
    var block: [Unicode.Scalar] = []
    func flush() {
        guard !block.isEmpty else { return }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: block)
        let text = String(view) as NSString
        // UTF-16 偏移 → 标量。
        var offsets: [Int: Unicode.Scalar] = [:]
        var offset = 0
        for scalar in block {
            offsets[offset] = scalar
            offset += scalar.value > 0xFFFF ? 2 : 1
        }
        for match in regex.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            if let scalar = offsets[match.range.location] { members.insert(scalar.value) }
        }
        block.removeAll(keepingCapacity: true)
    }
    for value in 0...0x10FFFF {
        guard let scalar = Unicode.Scalar(UInt32(value)) else { continue }
        block.append(scalar)
        if block.count == 4096 { flush() }
    }
    flush()
    return ranges { members.contains($0.value) }
}

// ICU 判断 `\b` 时跳过的字符（见 README）：夹在"非词字符 + X + 词"里仍是边界，夹在"词 + X + 词"里不是边界。
let boundaryProbe = try! NSRegularExpression(pattern: #"\ba"#)
func probe(_ text: String) -> Bool { boundaryProbe.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
let skipRanges = ranges { scalar in
    let character = String(scalar)
    return probe("." + character + "a") && !probe("b" + character + "a")
}

var lowerMap: [[Any]] = []
for value in 0...0x10FFFF {
    guard let scalar = Unicode.Scalar(UInt32(value)) else { continue }
    let lowered = String(scalar).lowercased()
    if lowered.unicodeScalars.count != 1 || lowered.unicodeScalars.first! != scalar {
        lowerMap.append([value, lowered.unicodeScalars.map { Int($0.value) }])
    }
}

write("charclasses.json", [json([
    "letter": ranges { Character($0).isLetter },
    "number": ranges { Character($0).isNumber },
    "whitespace": ranges { Character($0).isWhitespace },
    "uppercase": ranges { Character($0).isUppercase },
    "lowercase": ranges { Character($0).isLowercase },
    "control": ranges { $0.properties.generalCategory == .control },
    "trimWhitespaces": ranges { CharacterSet.whitespaces.contains($0) },
    "trimWhitespacesAndNewlines": ranges { CharacterSet.whitespacesAndNewlines.contains($0) },
    "icuWord": regexRanges(#"\w"#),
    "icuDigit": regexRanges(#"\d"#),
    "icuSpace": regexRanges(#"\s"#),
    "icuDot": regexRanges("."),
    "icuBoundarySkip": skipRanges,
    "icuFoldsToASCIILetter": regexRanges("[a-z]", options: [.caseInsensitive]),
    "lowercased": lowerMap,
] as [String: Any])])
