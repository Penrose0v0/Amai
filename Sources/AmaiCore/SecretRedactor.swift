import Foundation

/// 高风险字符串的脱敏（AGENTS.md §5）。用于 OCR 文本、模型输出落盘前，
/// 记忆层写入前也会复用。只覆盖形态明确的凭据，避免把普通内容误伤。
///
/// 输入多半来自 OCR，规则要容忍常见的识别错误，否则一个字符认错就整段漏出去：
/// - 大小写：行首或单词首字母常被认成大写（`sk-ant-` → `Sk-ant-`）。
/// - 连字符：被认成 en dash、em dash、减号等（`sk–ant–`）。
/// - 形近字符：`I` / `l` / `1` / `|`（`AKIA`、`AIza`），`s` / `5`（`sk-ant-`）。
/// - 末尾几个字符丢失：主体长度下限留有余量。
/// 容忍范围只放在前缀这类形态固定的部分，主体仍要求足够长的连续字符，普通文字不会因此被替换。
public enum SecretRedactor {
    public static let placeholder = "[已脱敏]"

    /// OCR 会把 `-` 认成的各种横线。
    private static let dash = #"[\-\u2010-\u2015\u2212]"#
    /// 凭据主体允许的字符（含被认错的横线）。
    private static let body = #"[A-Za-z0-9_\-\u2010-\u2015\u2212]"#
    /// `sk-` 规则在主体里找数字的范围（字符数）。已知最长的 `sk-` 密钥（`sk-proj-`、`sk-svcacct-`）主体约 160 个字符，
    /// 整条密钥都在范围内，检出不受影响；同时让每个起点的检查有界，整体耗时保持线性。
    static let skDigitWindow = 256
    /// `body` 去掉数字：`sk-` 规则用它跳到主体里的第一个数字。
    private static let bodyNonDigit = #"[A-Za-z_\-\u2010-\u2015\u2212]"#
    /// 连接串规则允许的 scheme 最大长度（字符数）。
    static let schemeMaxLength = 32
    /// 前面不能紧贴字母或数字：`desk-...`、`task-...` 里的 `sk-` 不是密钥前缀。
    private static let start = #"(?<![A-Za-z0-9])"#

    /// 一条规则：匹配到的部分换成 `template`。默认整段换成占位符；
    /// 需要保留上下文（键名、连接串的用户名与主机）的规则用捕获组只替换秘密本身。
    private struct Rule {
        let regex: NSRegularExpression
        let template: String
    }

    private static let placeholderTemplate = NSRegularExpression.escapedTemplate(for: placeholder)

    private static let rules: [Rule] = [
        // PEM 私钥：开始行、随后的头部行（Proc-Type 等）与 base64 正文，以及结束行。正文才是秘密，不能只换掉开始行。
        // 屏幕上常常只露出一部分（滚动、窗口裁切），没有结束行时到 base64 行结束为止。
        (#"-----BEGIN [A-Z ]*PRIVATE KEY-----(?:\s*?\n[ \t]*(?:[A-Za-z0-9+/=]{16,}|[A-Za-z][A-Za-z\-]*:[^\n]*))*(?:\s*?\n[ \t]*-----END [A-Z ]*PRIVATE KEY-----)?"#, true, nil),
        // Anthropic：前缀很特殊，大小写与横线都放宽。
        (#"\#(start)[sS5][kK]\#(dash)[aA@][nN][tT]\#(dash)\#(body){16,}"#, false, nil),
        // OpenAI 等 `sk-` 开头的密钥：只放宽首字母大小写，并要求主体里有数字，避免把长的连字符单词当成密钥。
        // 数字只在主体的前 `skDigitWindow` 个字符里找，且用占有量词跳过非数字、不回溯：不设上界时每个起点都会扫到
        // 连续字符的末尾，`sk-` 大量重复的文本耗时随长度平方增长（48 KB 约 3 秒）。检出条件：主体里第一个数字出现在
        // 前 `skDigitWindow` 个字符之内（原写法不限位置，但真实密钥远短于这个范围）。
        (#"\#(start)[sS]k\#(dash)(?:proj\#(dash))?(?=\#(bodyNonDigit){0,\#(skDigitWindow)}+[0-9])\#(body){20,}"#, false, nil),
        // Stripe 的 secret / restricted key（publishable key `pk_` 本来就公开，不处理）。
        (#"\#(start)[sSrR]k_(?:live|test)_[A-Za-z0-9]{16,}"#, false, nil),
        (#"\#(start)[gG]h[pousr]_[A-Za-z0-9]{20,}"#, false, nil),
        (#"\#(start)github_pat_[A-Za-z0-9_]{20,}"#, true, nil),
        (#"\#(start)glpat-[A-Za-z0-9_\-]{20,}"#, false, nil),
        // Hugging Face：主体不含下划线，`hf_hub_download` 之类的标识符不会被当成 token。
        (#"\#(start)hf_[A-Za-z0-9]{30,}"#, false, nil),
        (#"\#(start)npm_[A-Za-z0-9]{36}(?![A-Za-z0-9])"#, false, nil),
        (#"\#(start)AK[I1l|]A[0-9A-Z]{16}"#, false, nil),
        // AWS Secret Access Key 没有固定前缀，单独出现时与普通的 40 位 base64 无法区分，只在跟着键名时替换值。
        (#"((?:aws_?)?secret_?access_?key|aws_?secret_?key)(["']?\s*[:=]\s*["']?)[A-Za-z0-9/+]{40}(?![A-Za-z0-9/+])"#, true, "$1$2" + placeholderTemplate),
        (#"\#(start)[xX]ox[abprs]\#(dash)[A-Za-z0-9\-\u2010-\u2015\u2212]{10,}"#, false, nil),
        // Slack Incoming Webhook：URL 本身就是凭据。
        (#"hooks\.slack\.com/services/T[A-Za-z0-9]+/B[A-Za-z0-9]+/[A-Za-z0-9]{16,}"#, false, nil),
        (#"\#(start)A[I1l|]za[0-9A-Za-z_\-]{35}"#, false, nil),
        (#"\#(start)[eE]y[Jj][A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"#, false, nil),
        // 连接串里的密码 `scheme://user:password@host`：只换密码，用户名与主机保留（判断连的是哪里仍有用）。
        // scheme 最长 `schemeMaxLength` 个字符（postgresql、mongodb+srv 等都很短）：不设上界时每个单词开头都会扫到
        // 连续字符的末尾去找 `://`，长的连字符文本耗时随长度平方增长。
        // 开头不用 `\b`：汉字、假名也算单词字符，紧跟在中日文后面的连接串（"数据库：postgres://…" 去掉冒号的写法）
        // 与前一个字之间没有单词边界，会整条漏掉。改成"前面不是 ASCII 字母数字"。
        (#"(\#(start)[A-Za-z][A-Za-z0-9+.\-]{0,\#(schemeMaxLength - 1)}://[^\s:/@]+:)[^\s/@]+(@)"#, false, "$1" + placeholderTemplate + "$2"),
    ].compactMap { (pattern: String, caseInsensitive: Bool, template: String?) -> Rule? in
        guard let regex = try? NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : []) else {
            assertionFailure("invalid redaction pattern: \(pattern)")
            return nil
        }
        return Rule(regex: regex, template: template ?? placeholderTemplate)
    }

    /// 两端不用 `\b`，理由同连接串规则：卡号紧跟中日文（"卡号6222…"）时没有单词边界。
    private static let cardCandidate = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])(?:\d[ \-]?){12,18}\d(?![A-Za-z0-9])"#)

    /// 返回脱敏后的文本与替换次数。
    public static func redact(_ text: String) -> (text: String, count: Int) {
        var result = text
        var count = 0
        for rule in rules {
            let range = NSRange(result.startIndex..., in: result)
            let matches = rule.regex.numberOfMatches(in: result, range: range)
            if matches > 0 {
                result = rule.regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
                count += matches
            }
        }
        // 银行卡号：13–19 位数字且通过 Luhn 校验才替换。
        let range = NSRange(result.startIndex..., in: result)
        for match in cardCandidate.matches(in: result, range: range).reversed() {
            guard let r = Range(match.range, in: result) else { continue }
            let digits = result[r].filter(\.isNumber)
            if digits.count >= 13, luhnValid(digits) {
                result.replaceSubrange(r, with: placeholder)
                count += 1
            }
        }
        return (result, count)
    }

    // MARK: - 图像遮挡用的定位

    /// 原文里会被 `redact` 替换掉的范围（秘密本身；规则保留的键名、用户名、主机不在其中）。
    /// 每条规则都在原文上独立匹配，重叠的范围合并。用于把文本规则的命中映射回图像上的位置。
    public static func secretRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        let whole = NSRange(text.startIndex..., in: text)
        for rule in rules {
            let keepsGroups = rule.template != placeholderTemplate
            for match in rule.regex.matches(in: text, range: whole) {
                guard keepsGroups else {
                    if let r = Range(match.range, in: text) { ranges.append(r) }
                    continue
                }
                // 模板保留了捕获组（键名、连接串的用户名与主机）：秘密是整段匹配里捕获组之外的部分。
                var cursor = match.range.location
                let end = match.range.location + match.range.length
                for group in 1..<match.numberOfRanges {
                    let kept = match.range(at: group)
                    guard kept.location != NSNotFound else { continue }
                    if kept.location > cursor, let r = Range(NSRange(location: cursor, length: kept.location - cursor), in: text) {
                        ranges.append(r)
                    }
                    cursor = max(cursor, kept.location + kept.length)
                }
                if end > cursor, let r = Range(NSRange(location: cursor, length: end - cursor), in: text) { ranges.append(r) }
            }
        }
        for match in cardCandidate.matches(in: text, range: whole) {
            guard let r = Range(match.range, in: text) else { continue }
            let digits = text[r].filter(\.isNumber)
            if digits.count >= 13, luhnValid(digits) { ranges.append(r) }
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// 像是随机生成的长串：连续 20 个以上的字母数字（含 `_ - + =`），字母与数字都不少于 3 个，
    /// 并且大小写混排或长度达到 32。密钥被 OCR 读错前缀、漏了规则时，主体通常仍是这个样子。
    /// 哈希、UUID、Base64 片段也会命中——只用于决定图像上要不要遮，不用于改写文字。
    private static let randomLooking = try! NSRegularExpression(pattern: #"[A-Za-z0-9_\-+=]{20,}"#)

    static func looksRandom(_ token: Substring) -> Bool {
        var digits = 0, lower = 0, upper = 0
        for scalar in token.unicodeScalars {
            switch scalar.value {
            case 48...57: digits += 1
            case 97...122: lower += 1
            case 65...90: upper += 1
            default: break
            }
        }
        guard digits >= 3, lower + upper >= 3 else { return false }
        return (lower >= 2 && upper >= 2) || token.count >= 32
    }

    /// 这一行的开头像是上一行密钥折下来的后半截：连续 6 个以上的密钥字符，并且含数字或大小写混排。
    static func looksLikeContinuation(_ line: String) -> Bool {
        let head = line.drop(while: \.isWhitespace).prefix { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || "_-+=/.".contains(ch))
        }
        guard head.count >= 6 else { return false }
        let hasDigit = head.contains(where: \.isNumber)
        let hasLower = head.contains(where: \.isLowercase), hasUpper = head.contains(where: \.isUppercase)
        return hasDigit || (hasLower && hasUpper)
    }

    /// 图像永久脱敏时需要**整行涂黑**的行（下标对应 `lines`）。比文本脱敏更宽：
    /// - 规则命中的行（跨行的密钥涉及的每一行）；
    /// - 命中一直延伸到行尾时，连同下一行（窗口里折行的密钥，后半截在下一行）；
    /// - `includingRandomLooking` 时，含有"像随机串"的行：OCR 把密钥的前缀读错后规则认不出来，但图像里它仍然完整可读。
    /// 整行而不是只遮命中的那一段：OCR 在密钥中间插入空格或读错字符时，只遮一段会把另一半留在外面（E5）。
    public static func linesToMask(_ lines: [String], includingRandomLooking: Bool = true) -> Set<Int> {
        guard !lines.isEmpty else { return [] }
        // 逐行拼接并记下每一行在拼接文本里的位置（按 UTF-16 偏移）。不用字符数去推算：
        // 行尾的 `\r` 会与分隔的 `\n` 合成一个字符，之后的位置就全错了。行内的换行符换成空格，保证一行不被拆开。
        var joinedText = ""
        var offsets: [(start: Int, end: Int)] = []
        for (index, line) in lines.enumerated() {
            if index > 0 { joinedText += "\n" }
            let clean = line.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            let start = joinedText.utf16.count
            joinedText += clean
            offsets.append((start, joinedText.utf16.count))
        }
        let joined = joinedText
        let bounds: [Range<String.Index>] = offsets.map { offset in
            String.Index(utf16Offset: offset.start, in: joined)..<String.Index(utf16Offset: offset.end, in: joined)
        }
        var result = Set<Int>()
        for range in secretRanges(in: joined) {
            for (index, line) in bounds.enumerated() where range.lowerBound < line.upperBound && range.upperBound > line.lowerBound {
                result.insert(index)
                // 命中在这一行结束，而且后面只剩空白：密钥可能折到了下一行。只在下一行的开头确实像密钥的后半截时才牵连它
                //（E5 第二轮：不加这个条件时，被牵连的 235 行里只有 45 行真的含密钥；加上之后漏遮的数量不变，误遮的普通句子从 190 行降到 18 行）。
                if range.upperBound <= line.upperBound, index + 1 < lines.count,
                   joined[range.upperBound..<line.upperBound].allSatisfy(\.isWhitespace),
                   looksLikeContinuation(lines[index + 1]) {
                    result.insert(index + 1)
                }
            }
        }
        if includingRandomLooking {
            for (index, line) in lines.enumerated() where !result.contains(index) {
                let whole = NSRange(line.startIndex..., in: line)
                for match in randomLooking.matches(in: line, range: whole) {
                    if let r = Range(match.range, in: line), looksRandom(line[r]) {
                        result.insert(index)
                        break
                    }
                }
            }
        }
        return result
    }

    static func luhnValid<S: StringProtocol>(_ digits: S) -> Bool {
        var sum = 0
        for (i, ch) in digits.reversed().enumerated() {
            guard var d = ch.wholeNumberValue else { return false }
            if i % 2 == 1 {
                d *= 2
                if d > 9 { d -= 9 }
            }
            sum += d
        }
        return sum % 10 == 0
    }
}
