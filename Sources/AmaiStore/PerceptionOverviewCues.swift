import Foundation

/// 一行文字里"像是安排或请求"的通用线索，供概览挑摘录时参考。不针对任何应用，不理解语义，只看字面：
///
/// - **时间**：`12/1`、`12 月 1 日`、`15:00`、`下午 3 点`、`19時`、`3pm`、`周二`、`来週木曜`、`tomorrow`、`Dec 4` 之类；
/// - **请求与约定**：`截止`、`之前`、`10 点前`、`记得`、`请`、`deadline`、`due`、`by`、`can you`、`まで`、`お願い`、句末的问号之类。
///
/// 两类各算一分（0–2）。只有时间、没有别的文字的行（菜单栏的时钟、表格里的日期列）不算：
/// 去掉数字、标点与时间词之后至少还要有 `minimumOtherScalars` 个字母或汉字。
///
/// 这只是排序时的加分，不决定一行是否重要：广告、构建日志里同样有日期与"截止"。
/// 误判的代价是同一段里换了一行摘录，不会让内容凭空出现或消失。
enum OverviewCues {
    static let minimumOtherScalars = 4

    /// 读取时每个内容块算一次，所以只做一遍扫描：小写只处理 ASCII，关键词按首字符分桶比较，不经过 Foundation 的字符串查找。
    static func count(in text: String) -> Int {
        var s: [Unicode.Scalar] = []
        s.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            s.append(scalar.value >= 0x41 && scalar.value <= 0x5A ? Unicode.Scalar(scalar.value + 0x20)! : scalar)
        }
        var covered = [Bool](repeating: false, count: s.count)
        var when = hasNumericTime(s)
        var ask = endsWithQuestion(s) || hasDeadlineSuffix(s)
        for index in s.indices {
            guard let candidates = buckets[s[index]] else { continue }
            for (word, isTime) in candidates where matches(word, in: s, at: index) {
                if isTime {
                    when = true
                    for offset in 0..<word.count { covered[index + offset] = true }
                } else {
                    ask = true
                }
            }
        }
        if !when { when = hasMonthAbbreviation(s) }
        guard when || ask else { return 0 }
        var others = 0
        for (index, scalar) in s.enumerated() where !covered[index] && scalar.properties.isAlphabetic && !units.contains(scalar) {
            others += 1
        }
        guard others >= minimumOtherScalars else { return 0 }
        return (when ? 1 : 0) + (ask ? 1 : 0)
    }

    private static let units: Set<Unicode.Scalar> = ["周", "曜", "年", "月", "日", "号", "时", "時", "点"]

    /// 关键词按首字符分桶：(关键词的标量, 是否时间词)。
    private static let buckets: [Unicode.Scalar: [([Unicode.Scalar], Bool)]] = {
        var result: [Unicode.Scalar: [([Unicode.Scalar], Bool)]] = [:]
        for (words, isTime) in [(timeWords, true), (askWords, false)] {
            for word in words {
                let scalars = Array(word.unicodeScalars)
                result[scalars[0], default: []].append((scalars, isTime))
            }
        }
        return result
    }()

    private static func matches(_ word: [Unicode.Scalar], in s: [Unicode.Scalar], at index: Int) -> Bool {
        guard index + word.count <= s.count else { return false }
        for offset in 1..<max(word.count, 1) where s[index + offset] != word[offset] { return false }
        return true
    }

    private static let timeWords: [String] = [
        "周一", "周二", "周三", "周四", "周五", "周六", "周日", "星期", "礼拜", "明天", "后天", "今晚", "明早", "下周", "下个月", "月底", "上午", "下午", "晚上",
        "月曜", "火曜", "水曜", "木曜", "金曜", "土曜", "日曜", "来週", "明日", "明後日", "今夜", "午前", "午後",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "tomorrow", "tonight", "next week",
        "january", "february", "march", "april", "june", "july", "august", "september", "october", "november", "december",
    ]

    private static let askWords: [String] = [
        "截止", "之前", "以前", "记得", "别忘", "请", "麻烦", "能不能", "可以吗", "提醒", "约好", "答应", "务必",
        "まで", "締め切り", "締切", "お願い", "忘れず", "リマインド", "参加",
        "deadline", "due ", "due:", " by ", "eod", "please", "remind", "can you", "could you", "don't forget", "i'll", "will send", "rsvp",
    ]

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    private static func isDigit(_ s: Unicode.Scalar) -> Bool { s.value >= 0x30 && s.value <= 0x39 }

    /// `12/1`、`15:00`、`12 月`、`1 日`、`3 点`、`19時`、`3pm`：一到两位数字，后面（可隔一个空格）跟着分隔符或时间单位。
    /// 三位以上的数字、前面是"第"的（"第 5 点"）不算。
    private static func hasNumericTime(_ s: [Unicode.Scalar]) -> Bool {
        var index = 0
        while index < s.count {
            guard isDigit(s[index]) else { index += 1; continue }
            let begin = index
            while index < s.count, isDigit(s[index]) { index += 1 }
            let length = index - begin
            guard length <= 2 else { continue }
            if begin > 0, s[begin - 1] == "第" || (begin > 1 && s[begin - 1] == " " && s[begin - 2] == "第") { continue }
            // 前面紧挨着字母或小数点的数字是标识或版本号（`b12`、`0.33`）。
            if begin > 0, s[begin - 1].properties.isAlphabetic && s[begin - 1].value < 0x80 || s[begin - 1] == "." { continue }
            var next = index
            if next < s.count, s[next] == " " { next += 1 }
            guard next < s.count else { continue }
            let unit = s[next]
            if unit == "月" || unit == "日" || unit == "号" || unit == "時" || unit == "时" || unit == "点" { return true }
            if (unit == "/" || unit == ":") && next == index, next + 1 < s.count, isDigit(s[next + 1]) {
                // `12/1`、`15:00`；三段以上的 `a/b/c` 是路径或分数，也照样算——代价只是排序上的偏差。
                return true
            }
            if next + 1 < s.count, (unit == "a" || unit == "p"), s[next + 1] == "m",
               next + 2 >= s.count || !s[next + 2].properties.isAlphabetic {
                return true
            }
        }
        return false
    }

    private static let monthScalars = months.map { Array($0.unicodeScalars) }

    /// `dec 4`、`dec. 4`：英文月份缩写后跟数字（前面不是字母）。
    private static func hasMonthAbbreviation(_ s: [Unicode.Scalar]) -> Bool {
        for index in s.indices where s[index].value >= 0x61 && s[index].value <= 0x7A {
            if index > 0, s[index - 1].properties.isAlphabetic { continue }
            for month in monthScalars where matches(month, in: s, at: index) && s[index] == month[0] {
                var next = index + 3
                if next < s.count, s[next] == "." { next += 1 }
                if next < s.count, s[next] == " " { next += 1 }
                if next < s.count, isDigit(s[next]) { return true }
            }
        }
        return false
    }

    /// 中文的"时间 + 前"：`10 点前`、`12 月 4 日前`、`周三前`、`月底前`。`三天前`、`两周前`（"……以前"的意思）不算。
    private static func hasDeadlineSuffix(_ s: [Unicode.Scalar]) -> Bool {
        let before: Set<Unicode.Scalar> = ["点", "时", "時", "日", "号", "一", "二", "三", "四", "五", "六", "末", "底"]
        for index in s.indices where s[index] == "前" && index > 0 {
            var previous = index - 1
            if s[previous] == " ", previous > 0 { previous -= 1 }
            let scalar = s[previous]
            if isDigit(scalar) { return true }
            guard before.contains(scalar) else { continue }
            // 周一……周六（星期几）之后才算；单独的"三前"之类不算。
            if "一二三四五六".unicodeScalars.contains(scalar) {
                if previous > 0, s[previous - 1] == "周" || s[previous - 1] == "期" { return true }
                continue
            }
            return true
        }
        return false
    }

    private static func endsWithQuestion(_ s: [Unicode.Scalar]) -> Bool {
        // 句中的问号也算（"……可以吗？我们……"），但代码里的 `?.`、`??`、`?)`、`a ? b : c` 不算。
        for (index, scalar) in s.enumerated() where scalar == "？" || scalar == "?" {
            if scalar == "？" { return true }
            let next = index + 1 < s.count ? s[index + 1] : " "
            let previous = index > 0 ? s[index - 1] : " "
            if previous != "?", previous != " ", next == " " || next.value >= 0x2E80 { return true }
        }
        return false
    }
}
