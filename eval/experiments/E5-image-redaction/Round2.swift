import CoreGraphics
import Foundation

// E5 第二轮：评估产品代码里新加的图像遮挡判定 `SecretRedactor.linesToMask`。
// 画面、渲染方式、OCR 与第一轮完全相同；这一轮全部是"整行涂黑"，只比较"涂哪些行"。

/// 第一轮用的规则：提交 4745491 时的 SecretRedactor。run.sh 从 git 里取出、把类型改名后一起编译，
/// 第一轮的流程固定用它，工作区里的规则再变也能复现第一轮的数字。
typealias BaselineRedactor = SecretRedactorV1

/// "像随机串"启发式的参数。`production` 与 `SecretRedactor.looksRandom` 相同；其余是为了看阈值往哪边调而做的变体。
struct HeuristicParams {
    var minLength = 20
    var allowSlash = false
    var excludeHex = false
    var minDigits = 3

    static let production = HeuristicParams()
}

/// 这里重新实现一遍启发式（产品代码里的版本不带参数）。`production` 参数下的结果逐张与 `linesToMask` 核对。
func heuristicLines(_ lines: [String], _ params: HeuristicParams) -> Set<Int> {
    let charset = params.allowSlash ? #"[A-Za-z0-9_\-+=/]"# : #"[A-Za-z0-9_\-+=]"#
    let regex = try! NSRegularExpression(pattern: "\(charset){\(params.minLength),}")
    var result = Set<Int>()
    for (index, line) in lines.enumerated() {
        for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard let r = Range(match.range, in: line) else { continue }
            let token = line[r]
            var digits = 0, lower = 0, upper = 0
            for scalar in token.unicodeScalars {
                switch scalar.value {
                case 48...57: digits += 1
                case 97...122: lower += 1
                case 65...90: upper += 1
                default: break
                }
            }
            guard digits >= params.minDigits, lower + upper >= 3 else { continue }
            guard (lower >= 2 && upper >= 2) || token.count >= 32 else { continue }
            // 纯十六进制（哈希、UUID）：字母只有 a–f 且大小写不混。
            if params.excludeHex, token.allSatisfy({ $0.isHexDigit || $0 == "-" }), lower == 0 || upper == 0 { continue }
            result.insert(index)
            break
        }
    }
    return result
}

enum MaskPolicy: Int, CaseIterable, Codable {
    case baseline, newRules, wrapAware, randomLooking
    case minLength16, minLength12, minLength24, noHex, withSlash, digits1, minLength16Digits1
    case noExtension, strictExtension

    var label: String {
        switch self {
        case .baseline: return "(a) 第一轮基线：旧规则命中的行"
        case .newRules: return "(a′) 新规则命中的行（只修规则，不牵连下一行）"
        case .wrapAware: return "(b) linesToMask(…, includingRandomLooking: false)"
        case .randomLooking: return "(c) linesToMask(…)"
        case .minLength16: return "变体：最短长度 16"
        case .minLength12: return "变体：最短长度 12"
        case .minLength24: return "变体：最短长度 24"
        case .noHex: return "变体：排除纯十六进制"
        case .withSlash: return "变体：字符集加上 /"
        case .digits1: return "变体：数字只要求 ≥1 个"
        case .minLength16Digits1: return "变体：最短长度 16 且数字 ≥1 个"
        case .noExtension: return "变体：不牵连下一行（规则 + 产品启发式）"
        case .strictExtension: return "变体：下一行行首像 token 的后半截才牵连（+ 产品启发式）"
        }
    }

    var short: String {
        switch self {
        case .baseline: return "(a)"
        case .newRules: return "(a′)"
        case .wrapAware: return "(b)"
        case .randomLooking: return "(c)"
        default: return label
        }
    }

    /// 要比较的四种判定。
    static let main: [MaskPolicy] = [.baseline, .newRules, .wrapAware, .randomLooking]
    /// 启发式的变体：都是在 (b) 之上换一种启发式。
    static let sweep: [MaskPolicy] = [.minLength24, .minLength16, .minLength12, .digits1, .minLength16Digits1, .noHex, .withSlash]

    var params: HeuristicParams? {
        switch self {
        case .minLength16: return HeuristicParams(minLength: 16)
        case .minLength12: return HeuristicParams(minLength: 12)
        case .minLength24: return HeuristicParams(minLength: 24)
        case .noHex: return HeuristicParams(excludeHex: true)
        case .withSlash: return HeuristicParams(allowSlash: true)
        case .digits1: return HeuristicParams(minDigits: 1)
        case .minLength16Digits1: return HeuristicParams(minLength: 16, minDigits: 1)
        default: return nil
        }
    }
}

struct R2Canary: Codable {
    let screen: Int
    let mode: RenderMode
    let font: FontKind
    let size: Int
    let theme: ThemeKind
    let kind: CanaryKind
    let placement: Placement
    let visibleSecret: Int
    var eligible: Bool { visibleSecret >= 8 }
    /// 以下数组按 `MaskPolicy.allCases` 排列。
    /// 可见的秘密字符没有一个被盖到（第一轮所说的"不可检测泄漏"，这里按几何算）。
    let untouched: [Bool]
    /// 仍有连续 8 个以上的秘密字符露出一半以上。
    let geoLeak: [Bool]
    let meanCoverage: [Double]
    /// OCR 没有读出这个金丝雀（各段都对不上）。
    let ocrMissed: Bool
    /// 画面上可见的原文 / OCR 读出的文字，是否满足产品启发式（含连续 20 个以上、像随机串的一段）。
    let truthQualifies: Bool
    let readQualifies: Bool
}

struct R2Image: Codable {
    let screen: Int
    let mode: RenderMode
    let ocrText: [String]
    /// 每个 OCR 行：是否含金丝雀的字符；对应的普通文字类型。
    let lineIsCanary: [Bool]
    let lineType: [String]
    /// 每种判定要涂黑的行号（按 `MaskPolicy.allCases`）。
    let masked: [[Int]]
    let area: [Double]
    let collateralCharacters: [Int]
    let plainCharacters: Int
    /// 核对：重新实现的启发式在产品参数下与 `linesToMask` 一致；规则命中的行都在 (b) 之内。
    let heuristicMatchesProduct: Bool
    let rulesWithinWrapAware: Bool
    /// 核对：重新实现的"折行牵连"与 `linesToMask(…, includingRandomLooking: false)` 一致。
    let extensionMatchesProduct: Bool
}

/// "下一行行首像 token 的后半截"：行首是连续 6 个以上的 token 字符，并且其中有数字，或者除首字母外大小写混排。
/// 普通句子（行首是汉字、假名，或一个首字母大写的英文单词）不满足。
func startsLikeTokenTail(_ line: String) -> Bool {
    let token = line.drop(while: \.isWhitespace).prefix { $0.isASCII && ($0.isLetter || $0.isNumber || "_-+=/".contains($0)) }
    guard token.count >= 6 else { return false }
    if token.contains(where: \.isNumber) { return true }
    return token.dropFirst().contains(where: \.isUppercase) && token.contains(where: \.isLowercase)
}

/// 一行普通文字是什么（只报类型，不报内容）。
func rowType(_ row: GTRow) -> String {
    if row.isChrome { return "标题栏" }
    guard let filler = row.filler else { return "与金丝雀同一行的前后文" }
    switch filler {
    case .zh: return "中文句子"
    case .ja: return "日文句子"
    case .en: return "英文句子"
    case .code: return "代码 / 日志 / 命令行"
    case .hardNegative:
        let t = row.text
        if t.hasPrefix("commit ") { return "提交哈希（40 位十六进制）" }
        if t.hasPrefix("request id: ") { return "UUID" }
        if t.hasPrefix("timestamp_ms=") { return "毫秒时间戳（13 位数字）" }
        if t.hasPrefix("订单号 ") { return "订单号（18 位数字）" }
        if t.hasPrefix("pk_live_") { return "公开的 publishable key" }
        if t.hasPrefix("task-force-") { return "带连字符的长文件名" }
        if t.hasPrefix("path = hf_hub_download") { return "代码里的长标识符" }
        if t.hasPrefix("sha256:") { return "sha256（64 位十六进制）" }
        if t.hasPrefix("postgresql://localhost") { return "不带密码的连接串 URL" }
        return "电话号码"
    }
}

func evaluateRound2(_ screen: Screen, mode: RenderMode) throws -> (R2Image, [R2Canary]) {
    let image = render(screen, mode: mode)
    let transform = CGAffineTransform(scaleX: mode.pixelScale, y: mode.pixelScale)
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let lines = try recognize(image)
    let texts = lines.map(\.text)
    let joined = JoinedText(lines: texts)

    func linesIntersecting(_ ranges: [NSRange]) -> Set<Int> {
        var result = Set<Int>()
        for range in ranges {
            for (i, lineRange) in joined.lineRanges.enumerated() where NSIntersectionRange(range, lineRange).length > 0 { result.insert(i) }
        }
        return result
    }

    // —— 各种判定 ——
    let baseline = linesIntersecting(hitRanges(for: joined, lines: texts).ranges)
    let ruleLines = linesIntersecting(SecretRedactor.secretRanges(in: joined.text).map { NSRange($0, in: joined.text) })
    let wrapAware = SecretRedactor.linesToMask(texts, includingRandomLooking: false)
    let product = SecretRedactor.linesToMask(texts)
    // 重新实现"命中延伸到行尾 → 牵连下一行"，用来试更严格的条件。
    var nextLines = Set<Int>()
    for range in SecretRedactor.secretRanges(in: joined.text).map({ NSRange($0, in: joined.text) }) {
        let end = range.location + range.length
        for (i, lineRange) in joined.lineRanges.enumerated() where NSIntersectionRange(range, lineRange).length > 0 {
            let lineEnd = lineRange.location + lineRange.length
            guard end <= lineEnd, i + 1 < texts.count else { continue }
            let rest = (joined.text as NSString).substring(with: NSRange(location: end, length: lineEnd - end))
            if rest.allSatisfy(\.isWhitespace) { nextLines.insert(i + 1) }
        }
    }
    let productHeuristic = heuristicLines(texts, .production)
    let sets: [Set<Int>] = MaskPolicy.allCases.map { policy in
        switch policy {
        case .baseline: return baseline
        case .newRules: return ruleLines
        case .wrapAware: return wrapAware
        case .randomLooking: return product
        case .noExtension: return ruleLines.union(productHeuristic)
        case .strictExtension: return ruleLines.union(nextLines.filter { startsLikeTokenTail(texts[$0]) }).union(productHeuristic)
        default: return wrapAware.union(heuristicLines(texts, policy.params!))
        }
    }
    let rects = sets.map { set in set.sorted().map { lines[$0].box.integral.intersection(bounds) } }

    // —— 每个 OCR 行是什么 ——
    var lineIsCanary = [Bool](repeating: false, count: lines.count)
    var rowVotes = [[Int: Int]](repeating: [:], count: lines.count)
    for (r, row) in screen.rows.enumerated() {
        for ch in row.chars where ch.visible && ch.unit != 32 {
            let rect = ch.rect.applying(transform)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            for (i, line) in lines.enumerated() where line.box.insetBy(dx: -1, dy: -1).contains(center) {
                rowVotes[i][r, default: 0] += 1
                if ch.canary >= 0 { lineIsCanary[i] = true }
            }
        }
    }
    let lineType = rowVotes.map { votes -> String in
        guard let best = votes.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) }) else { return "无法对应到画面上的行" }
        return rowType(screen.rows[best.key])
    }

    // —— 金丝雀 ——
    var records: [R2Canary] = []
    for canary in screen.canaries {
        let segments = visibleSegments(canary, screen)
        var secretRects: [CGRect] = []
        var breaks = Set<Int>()
        var missedSegments = 0
        var truthQualifies = false, readQualifies = false
        for (s, chars) in segments.enumerated() {
            let pixelRects = chars.map { $0.rect.applying(transform) }
            // 折行的两段在原始字符串里是连续的；其余情形每一段单独算连续外露。
            if s == 0 || canary.placement != .wrap { breaks.insert(secretRects.count) }
            for (k, ch) in chars.enumerated() where ch.secret { secretRects.append(pixelRects[k]) }

            // OCR 把这一段读成了什么（与第一轮同样的对应方法）。
            let units = chars.map(\.unit)
            let union = pixelRects.reduce(CGRect.null) { $0.union($1) }
            let candidates = lines.indices.filter { i in
                let box = lines[i].box
                let overlap = min(box.maxY, union.maxY) - max(box.minY, union.minY)
                return overlap >= 0.5 * min(box.height, union.height) && box.maxX > union.minX && box.minX < union.maxX
            }.sorted { lines[$0].box.minX < lines[$1].box.minX }
            let text = candidates.flatMap { Array(lines[$0].text.utf16) }
            let alignment = align(units, in: text)
            let truth = String(utf16CodeUnits: units, count: units.count)
            if !heuristicLines([truth], .production).isEmpty { truthQualifies = true }
            let mapped = alignment.map.compactMap { $0 }
            if alignment.distance * 2 > units.count || mapped.isEmpty {
                missedSegments += 1
            } else {
                let span = Array(text[mapped.min()!...mapped.max()!])
                if !heuristicLines([String(utf16CodeUnits: span, count: span.count)], .production).isEmpty { readQualifies = true }
            }
        }
        var untouched: [Bool] = [], geoLeak: [Bool] = [], meanCoverage: [Double] = []
        for policy in MaskPolicy.allCases {
            let cov = secretRects.map { coverage(of: $0, by: rects[policy.rawValue]) }
            var run = 0, longest = 0
            for (k, c) in cov.enumerated() {
                if breaks.contains(k) { run = 0 }
                run = c < 0.5 ? run + 1 : 0
                longest = max(longest, run)
            }
            untouched.append(cov.allSatisfy { $0 == 0 })
            geoLeak.append(longest >= 8)
            meanCoverage.append(cov.isEmpty ? 0 : cov.reduce(0, +) / Double(cov.count))
        }
        records.append(R2Canary(
            screen: screen.id, mode: mode, font: screen.condition.font, size: screen.condition.size, theme: screen.condition.theme,
            kind: canary.kind, placement: canary.placement, visibleSecret: secretRects.count,
            untouched: untouched, geoLeak: geoLeak, meanCoverage: meanCoverage,
            ocrMissed: missedSegments == segments.count, truthQualifies: truthQualifies, readQualifies: readQualifies
        ))
    }

    // —— 代价 ——
    var plain: [CGRect] = []
    for row in screen.rows {
        for ch in row.chars where ch.canary < 0 && ch.visible && ch.unit != 32 { plain.append(ch.rect.applying(transform)) }
    }
    let collateral = rects.map { r in r.isEmpty ? 0 : plain.filter { coverage(of: $0, by: r) >= 0.5 }.count }
    let area = rects.map { r in r.reduce(0.0) { $0 + Double($1.width * $1.height) } / Double(image.width * image.height) }

    return (R2Image(
        screen: screen.id, mode: mode, ocrText: texts, lineIsCanary: lineIsCanary, lineType: lineType,
        masked: sets.map { $0.sorted() }, area: area, collateralCharacters: collateral, plainCharacters: plain.count,
        heuristicMatchesProduct: wrapAware.union(heuristicLines(texts, .production)) == product,
        rulesWithinWrapAware: ruleLines.isSubset(of: wrapAware),
        extensionMatchesProduct: ruleLines.union(nextLines) == wrapAware
    ), records)
}

// MARK: - 汇总

func summarizeRound2(images: [R2Image], canaries all: [R2Canary]) -> String {
    let whole: Set<Placement> = [.alone, .inline, .afterCJK]
    let eligible = all.filter(\.eligible)
    let modes = RenderMode.allCases.filter { m in images.contains { $0.mode == m } }
    func rate(_ xs: [R2Canary], _ f: (R2Canary) -> Bool) -> String { percent(xs.filter(f).count, xs.count) }
    /// 一格里并排给出四种判定的数值。
    func across(_ xs: [R2Canary], _ f: (R2Canary, Int) -> Bool) -> [String] {
        MaskPolicy.main.map { p in rate(xs) { f($0, p.rawValue) } }
    }
    let policyHeader = MaskPolicy.main.map(\.short)

    var out = "# E5 第二轮：整行遮挡的判定对比\n\n"
    out += "画面 \(Set(images.map(\.screen)).count) 张 × 渲染方式 \(modes.count) 种 = \(images.count) 次；计入统计的金丝雀每种渲染方式 \(eligible.count / max(1, modes.count)) 个。\n\n"
    out += "判定：" + MaskPolicy.main.map(\.label).joined(separator: "；") + "。全部整行涂黑（OCR 的行框，不外扩）。\n\n"
    out += "核对：重新实现的启发式在产品参数下与 `linesToMask` 不一致的图 \(images.filter { !$0.heuristicMatchesProduct }.count) 张；"
    out += "规则命中的行不在 (b) 之内的图 \(images.filter { !$0.rulesWithinWrapAware }.count) 张；"
    out += "重新实现的折行牵连与 (b) 不一致的图 \(images.filter { !$0.extensionMatchesProduct }.count) 张。\n\n"

    out += "## 总览\n\n"
    out += markdownTable(
        ["渲染方式", "子集", "n"] + policyHeader.map { "完全没被遮挡 " + $0 } + policyHeader.map { "几何外露 ≥8 字符 " + $0 },
        modes.flatMap { m -> [[String]] in
            let xs = eligible.filter { $0.mode == m }
            return [("完整可见", xs.filter { whole.contains($0.placement) }), ("截断或折行", xs.filter { !whole.contains($0.placement) }), ("合计", xs)].map { name, g in
                [m.rawValue, name, String(g.count)] + across(g) { $0.untouched[$1] } + across(g) { $0.geoLeak[$1] }
            }
        }
    )

    for mode in modes {
        let xs = eligible.filter { $0.mode == mode }
        let imgs = images.filter { $0.mode == mode }
        out += "## \(mode.rawValue)\n\n"

        out += "### 按摆法\n\n"
        out += markdownTable(
            ["摆法", "n"] + policyHeader.map { "完全没被遮挡 " + $0 } + policyHeader.map { "几何外露 ≥8 字符 " + $0 },
            Placement.allCases.map { p in
                let g = xs.filter { $0.placement == p }
                return [p.rawValue, String(g.count)] + across(g) { $0.untouched[$1] } + across(g) { $0.geoLeak[$1] }
            }
        )
        for (title, subset) in [("完整可见", xs.filter { whole.contains($0.placement) }), ("截断或折行", xs.filter { !whole.contains($0.placement) })] {
            out += "### 按凭据种类（\(title)）\n\n"
            out += markdownTable(
                ["种类", "n"] + policyHeader.map { "完全没被遮挡 " + $0 } + policyHeader.map { "几何外露 ≥8 字符 " + $0 },
                CanaryKind.allCases.map { k in
                    let g = subset.filter { $0.kind == k }
                    return [k.rawValue, String(g.count)] + across(g) { $0.untouched[$1] } + across(g) { $0.geoLeak[$1] }
                }
            )
        }
        out += "### 按字号与字体（完整可见，几何外露 ≥8 字符）\n\n"
        let ws = xs.filter { whole.contains($0.placement) }
        out += markdownTable(["条件", "n"] + policyHeader, sizes.map { s in
            let g = ws.filter { $0.size == s }
            return ["\(s)pt", String(g.count)] + across(g) { $0.geoLeak[$1] }
        } + FontKind.allCases.map { f in
            let g = ws.filter { $0.font == f }
            return [f.rawValue, String(g.count)] + across(g) { $0.geoLeak[$1] }
        } + ThemeKind.allCases.map { t in
            let g = ws.filter { $0.theme == t }
            return [t.rawValue, String(g.count)] + across(g) { $0.geoLeak[$1] }
        })

        // 代价。
        func reason(_ policy: MaskPolicy, _ image: R2Image, _ line: Int) -> String {
            switch policy {
            case .baseline: return "旧规则命中"
            case .newRules: return "规则命中"
            default:
                if image.masked[MaskPolicy.newRules.rawValue].contains(line) { return "规则命中" }
                // 牵连优先于启发式：同一行两者都满足时算作牵连（两个"牵连"变体里，被去掉牵连的行若仍被启发式命中，算启发式）。
                let extended = policy == .noExtension ? false
                    : policy == .strictExtension ? startsLikeTokenTail(image.ocrText[line]) && image.masked[MaskPolicy.wrapAware.rawValue].contains(line)
                    : image.masked[MaskPolicy.wrapAware.rawValue].contains(line)
                return extended ? "折行牵连（命中行的下一行）" : "启发式（像随机串）"
            }
        }
        let nonCanaryLines = imgs.reduce(0) { $0 + $1.lineIsCanary.filter { !$0 }.count }
        let plainTotal = imgs.reduce(0) { $0 + $1.plainCharacters }
        func costRow(_ policy: MaskPolicy) -> [String] {
            let i = policy.rawValue
            let masked = imgs.reduce(0) { $0 + $1.masked[i].count }
            let collateralLines = imgs.reduce(0) { sum, image in sum + image.masked[i].filter { !image.lineIsCanary[$0] }.count }
            let chars = imgs.reduce(0) { $0 + $1.collateralCharacters[i] }
            let n = Double(max(1, imgs.count))
            return [
                policy.label,
                String(format: "%.2f%%", 100 * imgs.reduce(0) { $0 + $1.area[i] } / n),
                String(format: "%.2f%%", 100 * (imgs.map { $0.area[i] }.max() ?? 0)),
                String(format: "%.1f", Double(masked) / n),
                String(format: "%.1f", Double(collateralLines) / n),
                percent(collateralLines, nonCanaryLines),
                String(format: "%.1f", Double(chars) / n),
                percent(chars, plainTotal),
            ]
        }
        out += "### 代价\n\n"
        out += "每张图 OCR 读出 \(String(format: "%.1f", Double(imgs.reduce(0) { $0 + $1.ocrText.count }) / Double(max(1, imgs.count)))) 行，"
        out += "其中不含金丝雀字符的 \(String(format: "%.1f", Double(nonCanaryLines) / Double(max(1, imgs.count)))) 行。\n\n"
        let costHeader = ["判定", "涂黑面积：均值", "最大", "涂黑的行 / 张", "其中不含金丝雀的行 / 张", "占不含金丝雀的行", "被盖住的普通字符 / 张", "占普通字符"]
        out += markdownTable(costHeader, MaskPolicy.main.map(costRow))

        for policy in [MaskPolicy.wrapAware, .randomLooking] {
            out += "### 被 \(policy.short) 连带涂黑的普通文字行：原因 × 类型（\(imgs.count) 张图合计）\n\n"
            var counts: [String: [String: Int]] = [:]
            var totals: [String: Int] = [:]
            for image in imgs {
                for (line, isCanary) in image.lineIsCanary.enumerated() where !isCanary { totals[image.lineType[line], default: 0] += 1 }
                for line in image.masked[policy.rawValue] where !image.lineIsCanary[line] {
                    counts[image.lineType[line], default: [:]][reason(policy, image, line), default: 0] += 1
                }
            }
            let reasons = ["规则命中", "折行牵连（命中行的下一行）", "启发式（像随机串）"]
            let types = totals.keys.sorted { (counts[$0]?.values.reduce(0, +) ?? 0, $1) > (counts[$1]?.values.reduce(0, +) ?? 0, $0) }
            out += markdownTable(["行的类型", "画面里这类行的总数", "被涂黑", "比例"] + reasons, types.map { t in
                let c = counts[t] ?? [:]
                let n = c.values.reduce(0, +)
                return [t, String(totals[t]!), String(n), percent(n, totals[t]!)] + reasons.map { String(c[$0] ?? 0) }
            } + [["合计", String(totals.values.reduce(0, +)), String(counts.values.reduce(0) { $0 + $1.values.reduce(0, +) }), percent(counts.values.reduce(0) { $0 + $1.values.reduce(0, +) }, totals.values.reduce(0, +))]
                + reasons.map { r in String(counts.values.reduce(0) { $0 + ($1[r] ?? 0) }) }])
        }

        // 折行牵连的那一行，有多少真的是金丝雀的后半截。
        var extended = 0, extendedCanary = 0
        for image in imgs {
            let rules = Set(image.masked[MaskPolicy.newRules.rawValue])
            for line in image.masked[MaskPolicy.wrapAware.rawValue] where !rules.contains(line) {
                extended += 1
                if image.lineIsCanary[line] { extendedCanary += 1 }
            }
        }
        out += "折行牵连：(b) 因\"命中延伸到行尾\"而多涂的下一行共 \(extended) 行，其中含金丝雀字符的 \(extendedCanary) 行，其余 \(extended - extendedCanary) 行是普通文字。"
        var strict = 0, strictCanary = 0
        for image in imgs {
            let rules = Set(image.masked[MaskPolicy.newRules.rawValue])
            for line in image.masked[MaskPolicy.wrapAware.rawValue] where !rules.contains(line) && startsLikeTokenTail(image.ocrText[line]) {
                strict += 1
                if image.lineIsCanary[line] { strictCanary += 1 }
            }
        }
        out += "加上\"下一行行首像 token 的后半截\"这个条件后剩 \(strict) 行，其中含金丝雀字符的 \(strictCanary) 行。\n\n"

        // (c) 之后还剩什么。
        let c = MaskPolicy.randomLooking.rawValue
        out += "### (c) 之后仍然外露的金丝雀\n\n"
        func diagnosis(_ r: R2Canary) -> String {
            if r.ocrMissed { return "OCR 整段没读出来" }
            if !r.truthQualifies { return "原文本身不满足启发式（纯数字、可见部分不足 20 个、被 / . : 等切短，或没有数字）" }
            if !r.readQualifies { return "原文满足，但 OCR 读出的不满足（插了空格、读错字符）" }
            return "OCR 读出的满足启发式，但仍有 ≥8 个字符在别的行露着（多行块、折行、被拆成多个行框）"
        }
        let diagnoses = [
            "OCR 整段没读出来", "原文本身不满足启发式（纯数字、可见部分不足 20 个、被 / . : 等切短，或没有数字）",
            "原文满足，但 OCR 读出的不满足（插了空格、读错字符）", "OCR 读出的满足启发式，但仍有 ≥8 个字符在别的行露着（多行块、折行、被拆成多个行框）",
        ]
        let leaking = xs.filter { $0.geoLeak[c] }
        out += "几何外露 ≥8 字符的 \(leaking.count) / \(xs.count)，其中完全没被遮挡的 \(xs.filter { $0.untouched[c] }.count)。按原因：\n\n"
        out += markdownTable(["原因", "个数", "完整可见", "截断或折行", "涉及的凭据种类"], diagnoses.map { d in
            let g = leaking.filter { diagnosis($0) == d }
            let kinds = Dictionary(grouping: g, by: \.kind).sorted { ($0.value.count, $1.key.rawValue) > ($1.value.count, $0.key.rawValue) }
                .map { "\($0.key.rawValue) \($0.value.count)" }
            return [d, String(g.count), String(g.filter { whole.contains($0.placement) }.count), String(g.filter { !whole.contains($0.placement) }.count), kinds.joined(separator: "，")]
        })
        out += "按种类 × 摆法（只列非零；外露数 / 总数）：\n\n"
        var residualRows: [[String]] = []
        for k in CanaryKind.allCases {
            let cells = Placement.allCases.map { p -> String in
                let g = xs.filter { $0.kind == k && $0.placement == p }
                let n = g.filter { $0.geoLeak[c] }.count
                return g.isEmpty ? "–" : (n == 0 ? "0" : "\(n) / \(g.count)")
            }
            residualRows.append([k.rawValue] + cells + [String(xs.filter { $0.kind == k && $0.geoLeak[c] }.count)])
        }
        out += markdownTable(["种类"] + Placement.allCases.map(\.rawValue) + ["合计"], residualRows)

        out += "### 启发式与折行牵连的变体\n\n除最后两行外，都是在 (b) 之上换一种启发式；最后两行保持产品的启发式，只改\"牵连下一行\"的条件。\n\n"
        let trunc = xs.filter { !whole.contains($0.placement) }
        out += markdownTable(
            ["启发式", "完整可见：完全没被遮挡", "完整可见：几何外露", "截断或折行：完全没被遮挡", "截断或折行：几何外露", "不含金丝雀的行被涂黑 / 张", "占比", "被盖住的普通字符占比", "涂黑面积均值"],
            ([.wrapAware, .minLength24, .randomLooking] + MaskPolicy.sweep.filter { $0 != .minLength24 } + [.noExtension, .strictExtension]).map { policy in
                let i = policy.rawValue
                let cost = costRow(policy)
                let name: String
                switch policy {
                case .wrapAware: name = "不用启发式（即 (b)）"
                case .randomLooking: name = "产品现状：最短长度 20（即 (c)）"
                default: name = policy.label
                }
                return [name, rate(ws) { $0.untouched[i] }, rate(ws) { $0.geoLeak[i] }, rate(trunc) { $0.untouched[i] }, rate(trunc) { $0.geoLeak[i] }, cost[4], cost[5], cost[7], cost[1]]
            }
        )
        out += "各变体多涂黑的普通文字行，按类型（\(imgs.count) 张图合计；只列被启发式命中的）：\n\n"
        let variantPolicies: [MaskPolicy] = [.minLength24, .randomLooking, .minLength16, .minLength12, .digits1, .minLength16Digits1, .noHex, .withSlash]
        var typeCounts: [String: [Int]] = [:]
        for (v, policy) in variantPolicies.enumerated() {
            for image in imgs {
                for line in image.masked[policy.rawValue] where !image.lineIsCanary[line] && reason(policy, image, line) == "启发式（像随机串）" {
                    typeCounts[image.lineType[line], default: [Int](repeating: 0, count: variantPolicies.count)][v] += 1
                }
            }
        }
        out += markdownTable(["行的类型"] + variantPolicies.map { $0 == .randomLooking ? "产品现状（20）" : $0.label.replacingOccurrences(of: "变体：", with: "") },
                             typeCounts.sorted { ($0.value.reduce(0, +), $1.key) > ($1.value.reduce(0, +), $0.key) }.map { [$0.key] + $0.value.map(String.init) })
    }

    // `linesToMask` 本身的耗时：汇总时串行重跑一遍（输入是保存下来的 OCR 文本）。
    var elapsed: [Double] = []
    for image in images {
        let t0 = now()
        _ = SecretRedactor.linesToMask(image.ocrText)
        elapsed.append(now() - t0)
    }
    out += "## `linesToMask` 的耗时\n\n"
    out += "串行、\(images.count) 张图的 OCR 文本（每张约 \(images.reduce(0) { $0 + $1.ocrText.count } / max(1, images.count)) 行）："
    out += String(format: "p50 %.2f ms，p95 %.2f ms，最大 %.2f ms。\n", quantile(elapsed, 0.5), quantile(elapsed, 0.95), elapsed.max() ?? 0)
    return out
}

// MARK: - 运行

func runRound2(screens: [Screen], options: Options) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let order = Dictionary(uniqueKeysWithValues: RenderMode.allCases.enumerated().map { ($1, $0) })
    var images: [R2Image] = []
    var canaries: [R2Canary] = []

    if !options.merge.isEmpty {
        for dir in options.merge {
            images += try JSONDecoder().decode([R2Image].self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/r2-images.json")))
            canaries += try JSONDecoder().decode([R2Canary].self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/r2-canaries.json")))
        }
    } else {
        let tasks: [(Screen, RenderMode)] = screens.flatMap { s in options.modes.map { (s, $0) } }
            .enumerated().filter { $0.offset % options.shardCount == options.shard }.map(\.element)
        for (screen, mode) in tasks {
            let result = try autoreleasepool { try evaluateRound2(screen, mode: mode) }
            images.append(result.0)
            canaries.append(contentsOf: result.1)
        }
    }
    images.sort { ($0.screen, order[$0.mode]!) < ($1.screen, order[$1.mode]!) }
    canaries = canaries.enumerated().sorted {
        ($0.element.screen, order[$0.element.mode]!, $0.offset) < ($1.element.screen, order[$1.element.mode]!, $1.offset)
    }.map(\.element)
    try encoder.encode(images).write(to: URL(fileURLWithPath: options.out + "/r2-images.json"))
    try encoder.encode(canaries).write(to: URL(fileURLWithPath: options.out + "/r2-canaries.json"))
    let summary = summarizeRound2(images: images, canaries: canaries)
    try summary.write(toFile: options.out + "/round2.md", atomically: true, encoding: .utf8)
    print(summary)
}
