import AmaiCore
import Foundation

/// 写入校验用到的文字度量与措辞模式。纯函数，不读数据库。
///
/// 度量与 Health / Finance 的两个模式原样取自旧记忆层，逐条注明出处；Social 的措辞模式与照抄判定是新定的（初值，待评测）。
enum MemoryText {
    // MARK: - 清理

    /// 把模型给的文字变成单行：换行与制表符变成空格，去掉首尾空白与开头的列表符号。
    /// 出处：`CategoryUpdater.clean`、`MemoryItems.sanitize`。旧实现还会去掉 `<!--` 与 `-->`（条目写在 Markdown 注释旁边）；
    /// 现在 Markdown 只是导出，转义是导出一侧的事，这里不改动文字的内容。
    static func flatten(_ raw: String) -> String {
        var text = ""
        text.unicodeScalars.reserveCapacity(raw.unicodeScalars.count)
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            // 连续的空白合成一个空格。
            if scalar == "\n" || scalar == "\r" || scalar == "\t" || scalar == " " {
                pendingSpace = true
                continue
            }
            if pendingSpace, !text.isEmpty { text.unicodeScalars.append(" ") }
            pendingSpace = false
            text.unicodeScalars.append(scalar)
        }
        if text.hasPrefix("- ") { text.removeFirst(2) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// 文字里有没有不该出现在一条记录里的字符：控制字符（换行与制表符已在 `flatten` 里变成空格）、
    /// 行分隔符与段分隔符、改变文字显示方向的控制符（可以让界面上显示的内容与实际保存的不一致）。
    static func hasForbiddenCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x202A...0x202E, 0x2066...0x2069, 0x2028, 0x2029: true
            default: scalar.properties.generalCategory == .control
            }
        }
    }

    /// 含有密码、令牌、卡号等形态明确的凭据。出处：docs/memory.md §4.2 第 6 条（写入前的二次检查）。
    /// 旧实现把命中的部分换成占位符后照常写入；这里拒绝：带着占位符的记忆没有用，模型应当去掉这部分重写。
    static func containsSecret(_ text: String) -> Bool {
        SecretRedactor.redact(text).count > 0
    }

    // MARK: - 相似度（沿用）

    /// 比较用的规范化：只留字母与数字，转小写。出处：`MemoryItems.normalize`。
    static func normalize(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 日期与"用户表示"这类转述框架不构成新的说法，计算覆盖率前去掉。出处：`EvidenceLedger.framingPattern`。
    static let framingPattern = #"\d{4}\s*[-年./]\s*\d{1,2}\s*(月|[-./])?\s*(\d{1,2}\s*日?)?(中旬|上旬|下旬)?(那一周|那周|当天)?|用户(本人)?(自述|表示|提到|称|说)?|自述|据用户|(?i:\bthe user (said|says|stated|states|mentioned|mentions|reported|reports)( that)?\b|\baccording to the user\b)|ユーザー(本人)?(によると|は|が)?(述べた|言った|話した)?"#

    /// 计算覆盖率的单位：连续的拉丁字母 / 数字算一个单位（整个词），其他文字逐字。
    /// 否则一个共同的英文专名会贡献多个字符二元组，把加了推测的条目带过门槛。出处：`EvidenceLedger.units`。
    static func units(_ text: String) -> [String] {
        var result: [String] = []
        var word = ""
        for character in normalize(text) {
            if character.isASCII {
                word.append(character)
            } else {
                if !word.isEmpty {
                    result.append(word)
                    word = ""
                }
                result.append(String(character))
            }
        }
        if !word.isEmpty { result.append(word) }
        return result
    }

    /// `text` 的相邻单位二元组里，有多大比例出现在 `source` 里。出处：`EvidenceLedger.coverage`。
    static func coverage(of text: String, in source: String) -> Double {
        let framed = text.replacingOccurrences(of: framingPattern, with: "", options: .regularExpression)
        let a = units(framed)
        let b = units(source)
        guard a.count >= 2 else { return a.isEmpty ? 0 : (b.contains(a[0]) ? 1 : 0) }
        var sourceGrams = Set<String>()
        if b.count >= 2 {
            for index in 0..<(b.count - 1) { sourceGrams.insert(b[index] + "|" + b[index + 1]) }
        }
        var hit = 0
        for index in 0..<(a.count - 1) where sourceGrams.contains(a[index] + "|" + a[index + 1]) { hit += 1 }
        return Double(hit) / Double(a.count - 1)
    }

    /// 两段文字是否"几乎是同一句话"：互相覆盖都达到阈值。出处：`CategoryUpdater.duplicateElsewhere`。
    static func nearlySame(_ a: String, _ b: String, threshold: Double) -> Bool {
        coverage(of: a, in: b) >= threshold && coverage(of: b, in: a) >= threshold
    }

    // MARK: - 照抄判定（新定）

    /// 参与照抄判定的证据原文总量上限（字符）：一条感知数据可能有上千个内容块，这里的开销必须有界。
    static let verbatimSourceBudget = 200_000

    /// `text` 里有多大比例落在"与某段证据原文逐字相同、连续不少于 `runLength` 个字符"的片段里。
    ///
    /// 比较前去掉空白并转小写（OCR 的行与模型的转述常常只差空格与大小写）。所有证据原文一起算：
    /// 把五行屏幕文字首尾相接抄进摘要，按单个内容块看每块只占两成，合起来是全文照抄。
    static func verbatimFraction(of text: String, in sources: [String], runLength: Int) -> Double {
        func compact(_ value: String) -> [Character] { Array(value.lowercased().filter { !$0.isWhitespace }) }
        let target = compact(text)
        guard runLength > 0, target.count >= runLength else { return 0 }
        var grams = Set<String>()
        var budget = verbatimSourceBudget
        for source in sources {
            guard budget > 0 else { break }
            let characters = compact(String(source.prefix(budget)))
            budget -= characters.count
            guard characters.count >= runLength else { continue }
            for start in 0...(characters.count - runLength) {
                grams.insert(String(characters[start..<(start + runLength)]))
            }
        }
        guard !grams.isEmpty else { return 0 }
        var covered = [Bool](repeating: false, count: target.count)
        for start in 0...(target.count - runLength) where grams.contains(String(target[start..<(start + runLength)])) {
            for index in start..<(start + runLength) { covered[index] = true }
        }
        return Double(covered.count { $0 }) / Double(target.count)
    }

    // MARK: - Health / Finance（沿用）

    /// 诊断性措辞。出处：`CategoryUpdater.diagnosisPattern`。只能出现在 Health 的"医学诊断"小节。
    static let diagnosisPattern = try! NSRegularExpression(
        pattern: #"确诊|诊断为|诊断出|被诊断|患有|罹患|得了.{0,6}(病|症|炎|癌)|diagnosed|\bsuffers? from\b|\bhas (a |an )?(disease|disorder|syndrome)|診断され|と診断|を患|罹患|にかかって"#,
        options: [.caseInsensitive]
    )

    /// 文字里提到了金额。出处：`CategoryUpdater.moneyPattern`。
    static let moneyPattern = try! NSRegularExpression(
        pattern: #"\d[\d,，.]*\s*(万|千|亿|億|k|m)?\s*(元|円|日元|美元|人民币|欧元|英镑|块|ドル|ユーロ|ポンド|yen|dollars?|euros?|pounds?|JPY|CNY|USD|EUR|GBP)|[¥￥$€£]\s*\d"#,
        options: [.caseInsensitive]
    )

    static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// 金额的数值：去掉千位分隔符后必须是一个数。出处：`CategoryUpdater.amount`。
    static func amount(_ raw: String) -> String? {
        let cleaned = raw.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "，", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, let value = Double(cleaned), value.isFinite else { return nil }
        return cleaned
    }

    /// ISO 货币代码的形状：三个大写拉丁字母。出处：`CategoryUpdater.isCurrency`。
    static func isCurrency(_ code: String) -> Bool {
        code.count == 3 && code.allSatisfy { $0.isASCII && $0.isUppercase }
    }

    /// YYYY-MM-DD。出处：`MemoryItems.isDate`。
    static func isDate(_ text: String) -> Bool {
        text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    /// 结构化字段的键：小写拉丁字母与下划线。出处：`MemoryItems.isKey`。
    /// 现在的写入工具不接受模型给出的任意字段（只有财务的金额、币种、日期，键由代码决定），这条规则用来保证代码自己写的键合规。
    static func isAttributeKey(_ key: String) -> Bool {
        !key.isEmpty && key.allSatisfy { $0.isASCII && ($0.isLowercase || $0 == "_") }
    }

    // MARK: - Social（新定，初值，待评测）

    /// Social 分区不接受的四类判断（方案 §7 D9）。
    enum SocialJudgement: String, CaseIterable {
        case personality = "性格"
        case motive = "动机"
        case emotion = "情绪"
        case rapport = "关系好坏"
    }

    /// 措辞模式只能认出**直接说出来**的判断（"他性格固执""两人关系紧张"）。换一种说法、用事实暗示、
    /// 或者词表里没有的词都认不出来；反过来，一句有明确依据的转述（"客户在邮件里说对延期不满"）也会命中。
    /// 所以它只是兜底：主要靠提示词，效果要靠评测量。引号里的内容视为引述，不参与匹配。
    private static let socialSources: [(SocialJudgement, String)] = [
        (.personality, #"性格|脾气|人品|为人(?!民)|内向|外向|自私|小气|固执|虚伪|傲慢|强势|难相处|好相处|情商|不靠谱|靠不住|斤斤计较|控制欲|\b(personality|temperament|introvert(ed)?|extrovert(ed)?|selfish|arrogant|stubborn|lazy|manipulative|narcissis\w+|passive[- ]aggressive|controlling|two[- ]faced|insecure)\b|人柄|内向的|外向的|わがまま|頑固|傲慢|自己中心"#),
        (.motive, #"动机|别有用心|居心|故意|存心|其实是(为了|想)|无非是(为了|想)|想讨好|想利用|在利用|\b(ulterior motives?|motives?|on purpose|deliberately|secretly|just wants? to|is trying to (impress|manipulate|use))\b|動機|わざと|下心|魂胆"#),
        (.emotion, #"生气|愤怒|恼火|不高兴|不开心|不满|失望|嫉妒|吃醋|焦虑|沮丧|难过|伤心|很开心|心情(不好|很好|低落)|情绪(低落|激动|不稳定)|不耐烦|有怨气|记恨|\b(angry|upset|annoyed|jealous|resentful|disappointed|frustrated|furious|irritated|unhappy|anxious|depressed|bitter)\b|怒って|怒り|不機嫌|嫉妬|落ち込|がっかり|イライラ"#),
        (.rapport, #"关系(很|非常|比较|不太|不)?(好|差|紧张|亲密|疏远|融洽|恶化|僵|一般)|合不来|不和|有矛盾|闹翻|闹僵|讨厌|看不惯|看不起|不喜欢|喜欢上|暗恋|好感|反感|敌意|不信任|\b(gets? along|getting along|on (good|bad) terms|dislikes?|hates?|resents?|distrusts?|has a crush|fell out|falling out|tension between|strained relationship)\b|仲が(良|いい|悪)|不仲|嫌って|嫌い|険悪|好意|気まずい"#),
    ]
    private static let socialPatterns: [(SocialJudgement, NSRegularExpression)] = socialSources.map {
        ($0.0, try! NSRegularExpression(pattern: $0.1, options: [.caseInsensitive]))
    }

    private static let quotedPattern = try! NSRegularExpression(pattern: #"“[^”]*”|"[^"]*"|「[^」]*」|『[^』]*』"#)

    /// 文字里直接说出的、Social 分区不接受的判断；没有时为空。
    static func socialJudgements(in text: String) -> [SocialJudgement] {
        let unquoted = quotedPattern.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " "
        )
        return socialPatterns.filter { matches($0.1, unquoted) }.map(\.0)
    }
}
