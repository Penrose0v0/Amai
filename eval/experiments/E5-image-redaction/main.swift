import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// E5 图像脱敏验证（第一轮）：规则式遮挡在合成画面上的效果与边界。
// 用法见同目录 README.md。产物（结果 JSON、汇总表、样例图）写到 --out 指定的目录，不进仓库。

// MARK: - 参数

struct Options {
    var out = "."
    var perCondition = 6
    var slotsPerImage = 8
    var modes: [RenderMode] = RenderMode.allCases
    var jobs = 6
    var dump = 0
    var timingImages = 0
    var seed: UInt64 = 20261126
    /// 分片：只跑下标模 `shardCount` 等于 `shard` 的任务。Vision 在同一进程内并行不起来，靠多进程提速。
    var shard = 0
    var shardCount = 1
    /// 合并模式：读入各分片目录的记录，只做汇总。
    var merge: [String] = []
    /// 第二轮：比较几种"整行遮挡"的判定（见 Round2.swift）。
    var round2 = false
}

/// 对照实验用：关掉 Vision 的语言纠正、换识别语言（应用现在是开着纠正、四种语言）。
var languageCorrection = true
var recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]

var options = Options()
do {
    var args = Array(CommandLine.arguments.dropFirst())
    func value() -> String {
        guard !args.isEmpty else { fatalError("missing value") }
        return args.removeFirst()
    }
    while !args.isEmpty {
        switch args.removeFirst() {
        case "--out": options.out = value()
        case "--per-condition": options.perCondition = Int(value())!
        case "--slots": options.slotsPerImage = Int(value())!
        case "--modes": options.modes = value().split(separator: ",").map { RenderMode(rawValue: String($0))! }
        case "--jobs": options.jobs = Int(value())!
        case "--dump": options.dump = Int(value())!
        case "--timing": options.timingImages = Int(value())!
        case "--seed": options.seed = UInt64(value())!
        case "--shard":
            let parts = value().split(separator: "/").map { Int($0)! }
            (options.shard, options.shardCount) = (parts[0], parts[1])
        case "--merge": options.merge = value().split(separator: ",").map(String.init)
        case "--no-language-correction": languageCorrection = false
        case "--round2": options.round2 = true
        case "--languages": recognitionLanguages = value().split(separator: ",").map(String.init)
        case let other: fatalError("unknown argument \(other)")
        }
    }
}
try FileManager.default.createDirectory(atPath: options.out, withIntermediateDirectories: true)

// MARK: - 数据集

let sizes = [9, 11, 13, 16]
let conditions: [Condition] = FontKind.allCases.flatMap { font in
    sizes.flatMap { size in ThemeKind.allCases.map { Condition(font: font, size: size, theme: $0) } }
}

/// 全部（种类 × 摆法）组合。PEM 是多行块，只有单独成块与被挡住一半两类。
let combos: [(CanaryKind, Placement)] = CanaryKind.allCases.flatMap { kind -> [(CanaryKind, Placement)] in
    let placements: [Placement] = kind == .pem ? [.alone, .clipRight, .clipLeft] : Placement.allCases
    return placements.map { (kind, $0) }
}

func buildDataset() -> [Screen] {
    var rng = SplitMix64(seed: options.seed)
    var deck: [(CanaryKind, Placement)] = []
    var screens: [Screen] = []
    for condition in conditions {
        for _ in 0..<options.perCondition {
            // 像发牌一样轮流取组合：整个数据集里每种组合出现的次数相同（差不超过一）。
            var slots: [(CanaryKind, Placement)] = []
            var deferred: [(CanaryKind, Placement)] = []
            while slots.count < options.slotsPerImage {
                if deck.isEmpty { deck = combos.shuffled(using: &rng) }
                let next = deck.removeLast()
                // 一张图最多一个 PEM 块，否则 16pt 时排不下。
                if next.0 == .pem, slots.contains(where: { $0.0 == .pem }) {
                    deferred.append(next)
                } else {
                    slots.append(next)
                }
            }
            deck.append(contentsOf: deferred)
            screens.append(buildScreen(id: screens.count, condition: condition, slots: slots, rng: &rng))
        }
    }
    return screens
}

// MARK: - 记录

struct Edit: Codable {
    let op: String      // sub / del / ins
    let truth: String
    let read: String
    let inSecret: Bool
}

struct CanaryRecord: Codable {
    let screen: Int
    let mode: RenderMode
    let font: FontKind
    let size: Int
    let theme: ThemeKind
    let kind: CanaryKind
    let placement: Placement
    /// 画面上看得见的秘密字符数；不足 8 个的不计入统计。
    let visibleSecret: Int
    var eligible: Bool { visibleSecret >= 8 }
    /// 未遮挡的原图上，OCR 能否读回连续 8 个以上的秘密字符。
    let baselineReadable: Bool
    /// OCR 对这个金丝雀可见部分的读取：exact / misread / missed。
    let ocrStatus: String
    let editDistance: Int
    let visibleLength: Int
    let edits: [Edit]
    /// 可见部分的原文，与 OCR 读出的对应片段（逐行，用 ⏎ 连接）。只含合成内容，供归因时人工查看。
    let truth: String
    let read: String
    /// 可见的秘密字符在 OCR 拼接文本（`ImageRecord.ocrText` 用换行连接）里的 UTF-16 偏移；OCR 没读出来的字符不在其中。
    /// 供路线 (b) 的实测脚本判断模型的命中是否盖住了这个金丝雀。
    let secretOffsets: [Int]
    /// 规则在 OCR 文本上命中了这个金丝雀的秘密部分（任意重叠）。
    let textDetected: Bool
    /// 可见的秘密字符全部落在命中范围内。
    let textFull: Bool
    /// 同样的规则跑在"完美 OCR"（Ground Truth 文本）上的结果，用来区分 OCR 的问题与规则 / 版式的问题。
    let oracleDetected: Bool
    let oracleFull: Bool
    /// 以下数组按 `Variant.allCases` 排列。
    let geoUntouched: [Bool]
    /// 仍有连续 8 个以上的秘密字符露出一半以上（按 Ground Truth 的字符位置算，不依赖 OCR）。
    let geoLeak: [Bool]
    let meanCoverage: [Double]
    /// 露出一半以上的可见秘密字符数。
    let exposedCount: [Int]
    /// 以下数组按 `Variant.reOCR` 排列：遮挡后再 OCR，读回连续 8 个以上 / 完整的可见秘密。
    let reocrLeak: [Bool]
    let reocrFull: [Bool]
}

struct ImageRecord: Codable {
    let screen: Int
    let mode: RenderMode
    let condition: String
    let width: Int
    let height: Int
    let ocrLines: Int
    let ocrCharacters: Int
    /// OCR 逐行文本（合成内容），以及其中属于金丝雀（含前缀、键名）的 UTF-16 偏移。
    let ocrText: [String]
    let canaryOffsets: [Int]
    let hitRanges: Int
    let subBoxFallbacks: Int
    let alignmentFailed: Bool
    /// 与任何金丝雀都不重叠的命中：被规则当成凭据的普通文字。
    let falsePositives: [String]
    /// 普通文字里含 13–19 位连续数字的行数（时间戳、订单号）：卡号规则可能误命中的对象。
    let digitRunRows: Int
    let blackArea: [Double]
    let collateralCharacters: [Int]
    let plainCharacters: Int
    let ocrMs: Double
    let rulesMs: Double
    let recoverMs: Double
    let mapMs: Double
    let drawMs: Double
}

// MARK: - 单张图的流程与评测

func compact(_ lines: [String], dropHyphen: Bool = false) -> String {
    var s = lines.joined()
    s.removeAll { $0.isWhitespace || (dropHyphen && $0 == "-") }
    return s
}

func writePNG(_ image: CGImage, _ path: String) {
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

/// 命中范围：先整体对齐；失败时退回逐行（逐行再失败就把整行算作命中）。
func hitRanges(for joined: JoinedText, lines: [String]) -> (ranges: [NSRange], failed: Bool, rulesMs: Double, recoverMs: Double) {
    let t0 = now()
    let redacted = BaselineRedactor.redact(joined.text)
    let t1 = now()
    if let ranges = recoverHitRanges(original: joined.text, redacted: redacted.text) {
        return (ranges, false, t1 - t0, now() - t1)
    }
    var ranges: [NSRange] = []
    for (i, line) in lines.enumerated() {
        let r = BaselineRedactor.redact(line)
        guard r.count > 0 else { continue }
        let base = joined.lineRanges[i].location
        if let local = recoverHitRanges(original: line, redacted: r.text) {
            ranges.append(contentsOf: local.map { NSRange(location: base + $0.location, length: $0.length) })
        } else {
            ranges.append(joined.lineRanges[i])
        }
    }
    return (ranges, true, t1 - t0, now() - t1)
}

func evaluate(_ screen: Screen, mode: RenderMode, dumpTo: String?) throws -> (ImageRecord, [CanaryRecord]) {
    let image = render(screen, mode: mode)
    let scale = mode.pixelScale
    let transform = CGAffineTransform(scaleX: scale, y: scale)
    let width = image.width, height = image.height

    // —— 被测流程 ——
    let t0 = now()
    let lines = try recognize(image)
    let t1 = now()
    let joined = JoinedText(lines: lines.map(\.text))
    let found = hitRanges(for: joined, lines: lines.map(\.text))
    let t2 = now()
    let hits = mapHits(found.ranges, joined: joined, lines: lines, imageWidth: width, imageHeight: height)
    let rects = Variant.allCases.map { redactionRects(hits, variant: $0, imageWidth: width, imageHeight: height) }
    let t3 = now()
    let drawn = blackout(image, rects: rects[Variant.sub2.rawValue])
    let t4 = now()

    // —— 评测 ——
    let totalUnits = joined.text.utf16.count
    var redactedMask = [Bool](repeating: false, count: totalUnits)
    for range in found.ranges {
        for k in range.location..<min(totalUnits, range.location + range.length) { redactedMask[k] = true }
    }
    var canaryMask = [Bool](repeating: false, count: totalUnits)

    // 完美 OCR 的对照：把画面上可见的文字逐行拼起来跑同样的规则。
    var truthLines: [String] = []
    var truthOffset: [[Int]] = []  // [行][字符] → 在对照文本中的偏移，不可见为 -1
    do {
        var offset = 0
        for row in screen.rows {
            var units: [UInt16] = []
            var map = [Int](repeating: -1, count: row.chars.count)
            for (i, ch) in row.chars.enumerated() where ch.visible {
                map[i] = offset + units.count
                units.append(ch.unit)
            }
            truthLines.append(String(utf16CodeUnits: units, count: units.count))
            truthOffset.append(map)
            offset += units.count + 1
        }
    }
    let truthJoined = JoinedText(lines: truthLines)
    let truthFound = hitRanges(for: truthJoined, lines: truthLines)
    var truthMask = [Bool](repeating: false, count: truthJoined.text.utf16.count)
    for range in truthFound.ranges {
        for k in range.location..<min(truthMask.count, range.location + range.length) { truthMask[k] = true }
    }

    // 遮挡后再 OCR。没有任何遮挡框时画面与原图相同，直接复用第一次的结果。
    let baselineLines = lines.map(\.text)
    var reocrLines: [[String]] = []
    var reocrImages: [CGImage] = []
    for variant in Variant.reOCR {
        let r = rects[variant.rawValue]
        if r.isEmpty {
            reocrLines.append(baselineLines)
            reocrImages.append(image)
        } else {
            let redactedImage = blackout(image, rects: r)
            reocrLines.append(try recognize(redactedImage).map(\.text))
            reocrImages.append(redactedImage)
        }
    }
    if let dir = dumpTo {
        let stem = "\(dir)/s\(screen.id)-\(screen.condition.label)-\(mode.rawValue)"
        writePNG(image, stem + "-0原图.png")
        for (i, variant) in Variant.reOCR.enumerated() where variant == .line0 || variant == .sub2 {
            writePNG(reocrImages[i], stem + "-\(variant.label).png")
        }
    }
    let baselineHay = (compact(baselineLines), compact(baselineLines, dropHyphen: true))
    let reocrHay = reocrLines.map { (compact($0), compact($0, dropHyphen: true)) }

    var records: [CanaryRecord] = []
    for canary in screen.canaries {
        // 按行分段，只看可见字符。
        var segments: [(row: Int, indices: [Int])] = []
        for ref in canary.refs where screen.rows[ref.row].chars[ref.index].visible {
            if segments.last?.row == ref.row { segments[segments.count - 1].indices.append(ref.index) } else { segments.append((ref.row, [ref.index])) }
        }
        var visibleLength = 0, visibleSecret = 0, distance = 0, missedSegments = 0
        var redactedSecret = 0, oracleSecret = 0
        var edits: [Edit] = []
        var secretString: [UInt16] = []
        var secretRects: [CGRect] = []
        var secretBreaks = Set<Int>()  // secretRects 里"与前一个字符不连续"的位置
        var truthParts: [String] = [], readParts: [String] = []
        var secretOffsets: [Int] = []

        for segment in segments {
            let chars = segment.indices.map { screen.rows[segment.row].chars[$0] }
            let units = chars.map(\.unit)
            visibleLength += units.count
            let pixelRects = chars.map { $0.rect.applying(transform) }
            let union = pixelRects.reduce(CGRect.null) { $0.union($1) }

            // 与这一段在同一行高度上、水平有交叠的 OCR 行。
            let candidates = lines.indices.filter { i in
                let box = lines[i].box
                let overlap = min(box.maxY, union.maxY) - max(box.minY, union.minY)
                return overlap >= 0.5 * min(box.height, union.height) && box.maxX > union.minX && box.minX < union.maxX
            }.sorted { lines[$0].box.minX < lines[$1].box.minX }
            var text: [UInt16] = []
            var global: [Int] = []
            for i in candidates {
                let lineUnits = Array(lines[i].text.utf16)
                text.append(contentsOf: lineUnits)
                global.append(contentsOf: lineUnits.indices.map { joined.lineRanges[i].location + $0 })
            }
            var alignment = align(units, in: text)
            if alignment.distance * 2 > units.count {
                missedSegments += 1
                alignment = Alignment(map: Array(repeating: nil, count: units.count), distance: units.count)
            }
            distance += alignment.distance
            truthParts.append(String(utf16CodeUnits: units, count: units.count))
            let mapped = alignment.map.compactMap { $0 }
            if let lo = mapped.min(), let hi = mapped.max() {
                readParts.append(String(utf16CodeUnits: Array(text[lo...hi]), count: hi - lo + 1))
            } else {
                readParts.append("")
            }
            func name(_ u: UInt16) -> String { u == 32 ? "␠" : String(utf16CodeUnits: [u], count: 1) }
            for s in alignment.substitutions { edits.append(Edit(op: "sub", truth: name(s.truth), read: name(s.read), inSecret: chars[s.at].secret)) }
            for d in alignment.deletions { edits.append(Edit(op: "del", truth: name(d.truth), read: "", inSecret: chars[d.at].secret)) }
            for ins in alignment.insertions { edits.append(Edit(op: "ins", truth: "", read: name(ins.read), inSecret: chars[min(ins.at, chars.count - 1)].secret)) }

            var previousSecretIndex = Int.min
            for (k, ch) in chars.enumerated() {
                if let j = alignment.map[k] { canaryMask[global[j]] = true }
                guard ch.secret else { continue }
                visibleSecret += 1
                if let j = alignment.map[k] {
                    secretOffsets.append(global[j])
                    if redactedMask[global[j]] { redactedSecret += 1 }
                }
                let truthAt = truthOffset[segment.row][segment.indices[k]]
                if truthAt >= 0, truthMask[truthAt] { oracleSecret += 1 }
                if segment.indices[k] != previousSecretIndex + 1 { secretBreaks.insert(secretRects.count) }
                previousSecretIndex = segment.indices[k]
                secretString.append(ch.unit)
                secretRects.append(pixelRects[k])
            }
        }
        // 折行时前后两段在原始字符串里是连续的，不算断开。
        if canary.placement == .wrap { secretBreaks = secretBreaks.filter { $0 == 0 } }

        // 几何指标：每个可见的秘密字符被盖住多少。
        var geoUntouched: [Bool] = [], geoLeak: [Bool] = [], meanCoverage: [Double] = [], exposedCount: [Int] = []
        for variant in Variant.allCases {
            let cov = secretRects.map { coverage(of: $0, by: rects[variant.rawValue]) }
            var run = 0, longest = 0
            for (k, c) in cov.enumerated() {
                if secretBreaks.contains(k) { run = 0 }
                run = c < 0.5 ? run + 1 : 0
                longest = max(longest, run)
            }
            geoUntouched.append(cov.allSatisfy { $0 == 0 })
            geoLeak.append(longest >= 8)
            meanCoverage.append(cov.isEmpty ? 0 : cov.reduce(0, +) / Double(cov.count))
            exposedCount.append(cov.filter { $0 < 0.5 }.count)
        }

        // 再 OCR 指标：卡号去掉分隔符再比。
        let isCard = canary.kind == .card
        var needle = String(utf16CodeUnits: secretString, count: secretString.count)
        if isCard { needle.removeAll { $0 == " " || $0 == "-" } }
        let needleChars = Array(needle)
        func readable(_ hay: (String, String)) -> (partial: Bool, full: Bool) {
            let h = isCard ? hay.1 : hay.0
            guard needleChars.count >= 8 else { return (false, false) }
            if h.contains(needle) { return (true, true) }
            for start in 0...(needleChars.count - 8) where h.contains(String(needleChars[start..<(start + 8)])) { return (true, false) }
            return (false, false)
        }
        let reocr = reocrHay.map(readable)

        let status = missedSegments == segments.count ? "missed" : (distance == 0 ? "exact" : "misread")
        records.append(CanaryRecord(
            screen: screen.id, mode: mode, font: screen.condition.font, size: screen.condition.size, theme: screen.condition.theme,
            kind: canary.kind, placement: canary.placement, visibleSecret: visibleSecret,
            baselineReadable: readable(baselineHay).partial, ocrStatus: status, editDistance: distance, visibleLength: visibleLength,
            edits: edits, truth: truthParts.joined(separator: "⏎"), read: readParts.joined(separator: "⏎"), secretOffsets: secretOffsets,
            textDetected: redactedSecret > 0, textFull: visibleSecret > 0 && redactedSecret == visibleSecret,
            oracleDetected: oracleSecret > 0, oracleFull: visibleSecret > 0 && oracleSecret == visibleSecret,
            geoUntouched: geoUntouched, geoLeak: geoLeak, meanCoverage: meanCoverage, exposedCount: exposedCount,
            reocrLeak: reocr.map(\.partial), reocrFull: reocr.map(\.full)
        ))
    }

    // 误遮挡：普通文字（不含金丝雀自带的前缀、键名）被盖住一半以上的字符数。
    var plain: [CGRect] = []
    for row in screen.rows {
        for ch in row.chars where ch.canary < 0 && ch.visible && ch.unit != 32 { plain.append(ch.rect.applying(transform)) }
    }
    let collateral = Variant.allCases.map { variant in
        rects[variant.rawValue].isEmpty ? 0 : plain.filter { coverage(of: $0, by: rects[variant.rawValue]) >= 0.5 }.count
    }
    let area = Variant.allCases.map { variant in
        rects[variant.rawValue].reduce(0.0) { $0 + Double($1.width * $1.height) } / Double(width * height)
    }
    let text = joined.text as NSString
    let falsePositives = found.ranges.filter { range in
        !(range.location..<(range.location + range.length)).contains { canaryMask[$0] }
    }.map { text.substring(with: $0) }

    _ = drawn
    let digitRun = try! NSRegularExpression(pattern: #"(?<!\d)\d{13,19}(?!\d)"#)
    let digitRunRows = screen.rows.filter { row in
        row.filler != nil && row.chars.allSatisfy(\.visible)
            && digitRun.firstMatch(in: row.text, range: NSRange(location: 0, length: row.text.utf16.count)) != nil
    }.count
    let imageRecord = ImageRecord(
        screen: screen.id, mode: mode, condition: screen.condition.label, width: width, height: height,
        ocrLines: lines.count, ocrCharacters: totalUnits, ocrText: lines.map(\.text),
        canaryOffsets: canaryMask.indices.filter { canaryMask[$0] }, hitRanges: found.ranges.count,
        subBoxFallbacks: hits.filter { $0.subBox == nil }.count, alignmentFailed: found.failed,
        falsePositives: falsePositives, digitRunRows: digitRunRows, blackArea: area, collateralCharacters: collateral, plainCharacters: plain.count,
        ocrMs: t1 - t0, rulesMs: found.rulesMs, recoverMs: found.recoverMs, mapMs: t3 - t2, drawMs: t4 - t3
    )
    return (imageRecord, records)
}

// MARK: - 汇总

func percent(_ n: Int, _ d: Int) -> String { d == 0 ? "–" : String(format: "%.1f%%", 100 * Double(n) / Double(d)) }
func share(_ xs: [CanaryRecord], _ f: (CanaryRecord) -> Bool) -> String { percent(xs.filter(f).count, xs.count) }
func quantile(_ xs: [Double], _ q: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    return s[min(s.count - 1, Int((Double(s.count) * q).rounded(.down)))]
}

func markdownTable(_ header: [String], _ rows: [[String]]) -> String {
    var out = "| " + header.joined(separator: " | ") + " |\n"
    out += "|" + header.map { _ in "---" }.joined(separator: "|") + "|\n"
    for row in rows { out += "| " + row.joined(separator: " | ") + " |\n" }
    return out + "\n"
}

let reIndex = Dictionary(uniqueKeysWithValues: Variant.reOCR.enumerated().map { ($1, $0) })

/// 一组金丝雀的主要指标（一行）。
func metricsRow(_ label: String, _ xs: [CanaryRecord]) -> [String] {
    [
        label, String(xs.count),
        share(xs) { $0.baselineReadable },
        share(xs) { $0.textDetected },
        share(xs) { $0.textFull },
        share(xs) { !$0.textDetected },
        share(xs) { $0.reocrLeak[reIndex[.line0]!] },
        share(xs) { $0.reocrLeak[reIndex[.sub0]!] },
        share(xs) { $0.reocrLeak[reIndex[.sub2]!] },
        share(xs) { $0.reocrLeak[reIndex[.sub4]!] },
        share(xs) { $0.geoLeak[Variant.line0.rawValue] },
        share(xs) { $0.geoLeak[Variant.sub2.rawValue] },
    ]
}

let metricsHeader = [
    "分组", "金丝雀数", "原图 OCR 可读回", "文本检出", "文本完全命中", "不可检测泄漏（规则未命中）",
    "再 OCR 泄漏：整行", "子串+0px", "子串+2px", "子串+4px", "几何外露 ≥8 字符：整行", "子串+2px",
]

/// 归因时"改回原样"的范围。
enum RepairVariant: CaseIterable {
    case context, spaces, prefix, both

    var label: String {
        switch self {
        case .context: return "不用改：单独拿出来就能命中（问题在紧贴的前后文）"
        case .spaces: return "去掉主体里多出的空格"
        case .prefix: return "把前缀 / 键名 / 分隔符改回原样"
        case .both: return "前缀与多出的空格都要改"
        }
    }
}

/// 可见部分按行分段（与 `evaluate` 里的分段一致）。
func visibleSegments(_ canary: GTCanary, _ screen: Screen) -> [[GTChar]] {
    var segments: [[GTChar]] = []
    var lastRow = -1
    for ref in canary.refs {
        let ch = screen.rows[ref.row].chars[ref.index]
        guard ch.visible else { continue }
        if ref.row == lastRow { segments[segments.count - 1].append(ch) } else { segments.append([ch]) }
        lastRow = ref.row
    }
    return segments
}

/// 把 OCR 读出的金丝雀按类别改回原样，返回第一种能让 SecretRedactor 命中的改法；都不行返回 nil。
/// 主体（秘密部分）里被读错、读漏的字符始终保持 OCR 的结果，不改。
func repairClass(_ record: CanaryRecord, _ canary: GTCanary, _ screen: Screen) -> RepairVariant? {
    let segments = visibleSegments(canary, screen)
    let reads = record.read.components(separatedBy: "⏎")
    guard reads.count == segments.count else { return nil }
    var lines = [[String]](repeating: [], count: RepairVariant.allCases.count)
    for (chars, read) in zip(segments, reads) {
        let truth = chars.map(\.unit), text = Array(read.utf16)
        let alignment = align(truth, in: text)
        var owner = [Int?](repeating: nil, count: text.count)
        for (i, j) in alignment.map.enumerated() { if let j { owner[j] = i } }
        var variants = [[UInt16]](repeating: [], count: RepairVariant.allCases.count)
        var previous = -1
        // OCR 漏掉的前缀字符：只在"改前缀"的两种改法里补回来。
        func restoreDroppedPrefix(upTo end: Int) {
            guard previous + 1 < end else { return }
            for k in (previous + 1)..<end where !chars[k].secret {
                variants[2].append(truth[k])
                variants[3].append(truth[k])
            }
        }
        for (j, unit) in text.enumerated() {
            if let i = owner[j] {
                restoreDroppedPrefix(upTo: i)
                let fixed = chars[i].secret ? unit : truth[i]
                variants[0].append(unit)
                variants[1].append(unit)
                variants[2].append(fixed)
                variants[3].append(fixed)
                previous = i
            } else {
                // OCR 多读出来的字符：归到它前一个字符所在的部分。
                let inSecret = chars[max(previous, 0)].secret
                variants[0].append(unit)
                if !(inSecret && unit == 32) { variants[1].append(unit) }
                if inSecret { variants[2].append(unit) }
                if inSecret, unit != 32 { variants[3].append(unit) }
            }
        }
        restoreDroppedPrefix(upTo: truth.count)
        for k in variants.indices { lines[k].append(String(utf16CodeUnits: variants[k], count: variants[k].count)) }
    }
    for (k, variant) in RepairVariant.allCases.enumerated() where BaselineRedactor.redact(" " + lines[k].joined(separator: "\n") + " ").count > 0 {
        return variant
    }
    return nil
}

func summarize(images: [ImageRecord], canaries all: [CanaryRecord], modes: [RenderMode], screens: [Screen]) -> String {
    var out = ""
    var lookup: [String: (Screen, GTCanary)] = [:]
    for screen in screens {
        for canary in screen.canaries {
            let truth = visibleSegments(canary, screen).map { String(utf16CodeUnits: $0.map(\.unit), count: $0.count) }.joined(separator: "⏎")
            lookup["\(screen.id)|\(truth)"] = (screen, canary)
        }
    }
    let eligible = all.filter(\.eligible)
    out += "金丝雀记录 \(all.count) 条，其中可见秘密字符不足 8 个、不计入统计的 \(all.count - eligible.count) 条。\n\n"

    out += "## 总计（按渲染方式）\n\n"
    out += markdownTable(metricsHeader, modes.map { m in metricsRow(m.rawValue, eligible.filter { $0.mode == m }) })

    out += "## 按是否完整可见\n\n完整可见 = alone / inline / afterCJK；截断或折行 = clipRight / clipLeft / wrap。\n\n"
    let whole: Set<Placement> = [.alone, .inline, .afterCJK]
    out += markdownTable(metricsHeader, modes.flatMap { m -> [[String]] in
        let xs = eligible.filter { $0.mode == m }
        return [
            metricsRow("\(m.rawValue) 完整可见", xs.filter { whole.contains($0.placement) }),
            metricsRow("\(m.rawValue) 截断或折行", xs.filter { !whole.contains($0.placement) }),
        ]
    })

    for mode in modes {
        let xs = eligible.filter { $0.mode == mode }
        out += "## 分组结果：\(mode.rawValue)\n\n"
        // 截断与折行的金丝雀主要受版式支配，会淹没字号、配色这些条件的差别；条件表只看完整可见的。
        let ws = xs.filter { whole.contains($0.placement) }
        out += "### 摆法（全部金丝雀）\n\n" + markdownTable(metricsHeader, Placement.allCases.map { p in metricsRow(p.rawValue, xs.filter { $0.placement == p }) })
        out += "以下四张表只统计完整可见的金丝雀（alone / inline / afterCJK，共 \(ws.count) 个）。\n\n"
        out += "### 字号\n\n" + markdownTable(metricsHeader, sizes.map { s in metricsRow("\(s)pt", ws.filter { $0.size == s }) })
        out += "### 字体\n\n" + markdownTable(metricsHeader, FontKind.allCases.map { f in metricsRow(f.rawValue, ws.filter { $0.font == f }) })
        out += "### 配色\n\n" + markdownTable(metricsHeader, ThemeKind.allCases.map { t in metricsRow(t.rawValue, ws.filter { $0.theme == t }) })
        out += "### 凭据种类\n\n" + markdownTable(metricsHeader, CanaryKind.allCases.map { k in metricsRow(k.rawValue, ws.filter { $0.kind == k }) })

        out += "### 不可检测泄漏率（完整可见的）：字号 × 配色\n\n"
        out += markdownTable(["字号"] + ThemeKind.allCases.map(\.rawValue), sizes.map { s in
            ["\(s)pt"] + ThemeKind.allCases.map { t in
                let g = ws.filter { $0.size == s && $0.theme == t }
                return share(g) { !$0.textDetected } + "（\(g.count)）"
            }
        })
        out += "### 不可检测泄漏率（完整可见的）：字号 × 字体\n\n"
        out += markdownTable(["字号"] + FontKind.allCases.map(\.rawValue), sizes.map { s in
            ["\(s)pt"] + FontKind.allCases.map { f in
                let g = ws.filter { $0.size == s && $0.font == f }
                return share(g) { !$0.textDetected } + "（\(g.count)）"
            }
        })

        let imgs = images.filter { $0.mode == mode }
        let detected = xs.filter(\.textDetected)
        for (title, xs) in [("全部金丝雀", xs), ("仅完整可见的金丝雀", ws)] {
        out += "### 两种粒度的对比：\(title)\n\n"
        let detected = xs.filter(\.textDetected)
        let full = xs.filter(\.textFull)
        out += markdownTable(
            ["粒度", "再 OCR 泄漏（≥8 字符）", "再 OCR 泄漏（仅已命中的）", "再 OCR 读回完整秘密", "几何外露 ≥8 字符（全部）", "几何外露 ≥8 字符（仅已命中的）",
             "已命中者的平均覆盖率", "文本完全命中者：有字符露出一半以上", "文本完全命中者：最低覆盖率", "涂黑面积占比（均值）", "涂黑面积占比（最大）", "被盖住的普通字符（每张均值）", "占普通字符的比例"],
            Variant.allCases.map { v in
                let i = v.rawValue
                let re = reIndex[v]
                let plainTotal = imgs.reduce(0) { $0 + $1.plainCharacters }
                let collateral = imgs.reduce(0) { $0 + $1.collateralCharacters[i] }
                return [
                    v.label,
                    re.map { r in share(xs) { $0.reocrLeak[r] } } ?? "未测",
                    re.map { r in share(detected) { $0.reocrLeak[r] } } ?? "未测",
                    re.map { r in share(xs) { $0.reocrFull[r] } } ?? "未测",
                    share(xs) { $0.geoLeak[i] },
                    share(detected) { $0.geoLeak[i] },
                    String(format: "%.3f", detected.isEmpty ? 0 : detected.reduce(0) { $0 + $1.meanCoverage[i] } / Double(detected.count)),
                    "\(full.filter { $0.exposedCount[i] > 0 }.count) / \(full.count)",
                    String(format: "%.3f", full.map { $0.meanCoverage[i] }.min() ?? 0),
                    String(format: "%.2f%%", 100 * imgs.reduce(0) { $0 + $1.blackArea[i] } / Double(max(1, imgs.count))),
                    String(format: "%.2f%%", 100 * (imgs.map { $0.blackArea[i] }.max() ?? 0)),
                    String(format: "%.1f", Double(collateral) / Double(max(1, imgs.count))),
                    percent(collateral, plainTotal),
                ]
            }
        )
        }

        out += "### 不可检测泄漏的归因\n\n"
        let undetected = xs.filter { !$0.textDetected }
        out += "规则未命中的金丝雀共 \(undetected.count) / \(xs.count)。"
        out += "其中原图 OCR 仍能读回 ≥8 个秘密字符的 \(undetected.filter(\.baselineReadable).count) 个。\n\n"
        func cause(_ r: CanaryRecord) -> String {
            if !r.oracleDetected { return "规则 / 版式（完美文本上也不命中）" }
            switch r.ocrStatus {
            case "missed": return "OCR 整段漏认"
            case "misread": return "OCR 认错"
            default: return "金丝雀本身读对了，但前后文被改动（丢空格 / 分行）"
            }
        }
        let causes = ["规则 / 版式（完美文本上也不命中）", "OCR 整段漏认", "OCR 认错", "金丝雀本身读对了，但前后文被改动（丢空格 / 分行）"]
        out += markdownTable(["摆法", "该摆法总数", "未命中"] + causes, Placement.allCases.map { p in
            let g = undetected.filter { $0.placement == p }
            return [p.rawValue, String(xs.filter { $0.placement == p }.count), String(g.count)] + causes.map { c in String(g.filter { cause($0) == c }.count) }
        } + [["合计", String(xs.count), String(undetected.count)] + causes.map { c in String(undetected.filter { cause($0) == c }.count) }])

        let structural = undetected.filter { !$0.oracleDetected }
        out += "规则 / 版式原因的未命中，按凭据种类 × 摆法（只列非零）：\n\n"
        var structuralRows: [[String]] = []
        for k in CanaryKind.allCases {
            for p in Placement.allCases {
                let n = structural.filter { $0.kind == k && $0.placement == p }.count
                let total = xs.filter { $0.kind == k && $0.placement == p }.count
                if n > 0 { structuralRows.append([k.rawValue, p.rawValue, "\(n) / \(total)"]) }
            }
        }
        out += markdownTable(["种类", "摆法", "未命中 / 总数"], structuralRows)

        let ocrCaused = undetected.filter { $0.oracleDetected }
        out += "OCR 原因的未命中（\(ocrCaused.count) 个），按字号 × 配色：\n\n"
        out += markdownTable(["字号"] + ThemeKind.allCases.map(\.rawValue), sizes.map { s in
            ["\(s)pt"] + ThemeKind.allCases.map { t in String(ocrCaused.filter { $0.size == s && $0.theme == t }.count) }
        })
        out += "按凭据种类：" + CanaryKind.allCases.compactMap { k in
            let n = ocrCaused.filter { $0.kind == k }.count
            return n > 0 ? "\(k.rawValue) \(n)" : nil
        }.joined(separator: "，") + "\n\n"
        func confusionTable(_ records: [CanaryRecord], top: Int) -> String {
            var counts: [String: Int] = [:]
            for r in records {
                for e in r.edits {
                    let where_ = e.inSecret ? "主体" : "前缀 / 上下文"
                    let key: String
                    switch e.op {
                    case "sub": key = "认错 `\(e.truth)` → `\(e.read)`（\(where_)）"
                    case "del": key = "漏掉 `\(e.truth)`（\(where_)）"
                    default: key = "多出 `\(e.read)`（\(where_)）"
                    }
                    counts[key, default: 0] += 1
                }
            }
            let rows = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(top)
            return markdownTable(["OCR 错误", "次数"], rows.map { [$0.key, String($0.value)] })
        }
        // 哪一类错误让规则失效：把 OCR 读出的结果按类别"改回原样"再跑规则，看改哪一类能让规则命中。
        let misreadMisses = ocrCaused.filter { $0.ocrStatus == "misread" }
        let repairKinds = RepairVariant.allCases.map(\.label) + ["还要改主体里的字符（字符集、长度或校验位对不上）"]
        func repair(_ r: CanaryRecord) -> String {
            guard let (screen, canary) = lookup["\(r.screen)|\(r.truth)"] else { return repairKinds.last! }
            return repairClass(r, canary, screen)?.label ?? repairKinds.last!
        }
        out += "OCR 认错导致未命中的 \(misreadMisses.count) 个：把 Vision 读出的结果逐类改回原样后再跑规则，改到哪一步规则开始命中（按顺序归到第一类）：\n\n"
        out += markdownTable(["需要改的内容", "个数", "涉及的凭据种类"], repairKinds.map { b in
            let g = misreadMisses.filter { repair($0) == b }
            let kinds = Dictionary(grouping: g, by: \.kind).sorted { ($0.value.count, $1.key.rawValue) > ($1.value.count, $0.key.rawValue) }
                .map { "\($0.key.rawValue) \($0.value.count)" }
            return [b, String(g.count), kinds.joined(separator: "，")]
        })
        out += "OCR 认错导致未命中的金丝雀里，出现最多的字符错误：\n\n" + confusionTable(ocrCaused.filter { $0.ocrStatus == "misread" }, top: 25)
        out += "全部金丝雀（不论是否命中）里出现最多的字符错误：\n\n" + confusionTable(xs, top: 25)
        out += "OCR 读取状态：逐字正确 \(share(xs) { $0.ocrStatus == "exact" })，有错 \(share(xs) { $0.ocrStatus == "misread" })，整段漏认 \(share(xs) { $0.ocrStatus == "missed" })。\n\n"

        out += "### 已命中但仍外露（子串+2px）\n\n"
        let residual = detected.filter { $0.geoLeak[Variant.sub2.rawValue] }
        out += "规则命中、但仍有连续 ≥8 个秘密字符露出的金丝雀 \(residual.count) / \(detected.count)。\n\n"
        out += markdownTable(["摆法", "已命中", "仍外露", "其中：命中范围只覆盖了一部分", "其中：命中范围完整但框没盖住"], Placement.allCases.map { p in
            let g = residual.filter { $0.placement == p }
            return [p.rawValue, String(detected.filter { $0.placement == p }.count), String(g.count),
                    String(g.filter { !$0.textFull }.count), String(g.filter(\.textFull).count)]
        })

        out += "### 误命中与流程异常\n\n"
        let fps = imgs.flatMap(\.falsePositives)
        out += "与金丝雀不重叠的命中 \(fps.count) 处（\(imgs.count) 张图，共 \(imgs.reduce(0) { $0 + $1.hitRanges }) 处命中）。"
        out += "普通文字里含 13–19 位连续数字的行共 \(imgs.reduce(0) { $0 + $1.digitRunRows }) 行。"
        out += "子串框取不到、退回整行的 \(imgs.reduce(0) { $0 + $1.subBoxFallbacks }) 次；命中范围整体对齐失败的图 \(imgs.filter(\.alignmentFailed).count) 张。\n\n"
        if !fps.isEmpty {
            out += "误命中的文字（最多列 40 条）：\n\n```\n" + fps.prefix(40).map { String($0.prefix(100)).replacingOccurrences(of: "\n", with: "⏎") }.joined(separator: "\n") + "\n```\n\n"
        }
    }
    return out
}

// MARK: - 运行

let screens = buildDataset()
FileHandle.standardError.write("screens: \(screens.count), conditions: \(conditions.count), combos: \(combos.count)\n".data(using: .utf8)!)

if options.round2 {
    try runRound2(screens: screens, options: options)
    exit(0)
}

if options.timingImages > 0 {
    // 计时：串行、逐张，只跑落盘前要同步完成的那几步（OCR → 规则 → 映射 → 绘制），不做评测。
    // 每个条件取同样多的图；先热身 3 张不计。
    let perCondition = max(1, options.timingImages / conditions.count)
    let subset = conditions.flatMap { c in screens.filter { $0.condition == c }.prefix(perCondition) }
    var out = "## 耗时（串行，\(subset.count) 张 / 渲染方式）\n\n"
    var rows: [[String]] = []
    for mode in options.modes {
        var ocr: [Double] = [], rules: [Double] = [], recover: [Double] = [], map: [Double] = [], draw: [Double] = [], total: [Double] = []
        for (n, screen) in (subset.prefix(3) + subset).enumerated() {
            let image = render(screen, mode: mode)
            let t0 = now()
            let lines = try recognize(image)
            let t1 = now()
            let joined = JoinedText(lines: lines.map(\.text))
            let found = hitRanges(for: joined, lines: lines.map(\.text))
            let t2 = now()
            let hits = mapHits(found.ranges, joined: joined, lines: lines, imageWidth: image.width, imageHeight: image.height)
            let rects = redactionRects(hits, variant: .sub2, imageWidth: image.width, imageHeight: image.height)
            let t3 = now()
            _ = blackout(image, rects: rects)
            let t4 = now()
            guard n >= 3 else { continue }
            ocr.append(t1 - t0); rules.append(found.rulesMs); recover.append(found.recoverMs)
            map.append(t3 - t2); draw.append(t4 - t3); total.append(t4 - t0)
        }
        func cell(_ xs: [Double]) -> String { String(format: "%.1f / %.1f", quantile(xs, 0.5), quantile(xs, 0.95)) }
        rows.append([mode.rawValue, cell(ocr), cell(rules), cell(recover), cell(map), cell(draw), cell(total)])
    }
    out += markdownTable(["渲染方式", "OCR", "规则（redact）", "反推命中范围（实验附加）", "映射到像素框", "绘制（含整图拷贝）", "合计"], rows)
    out += "单位毫秒，p50 / p95。进程物理内存峰值：\(String(format: "%.0f", Double(peakFootprint()) / 1_048_576)) MB。\n"
    try out.write(toFile: options.out + "/timing.md", atomically: true, encoding: .utf8)
    print(out)
    exit(0)
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
let modeOrder = Dictionary(uniqueKeysWithValues: RenderMode.allCases.enumerated().map { ($1, $0) })

if !options.merge.isEmpty {
    var images: [ImageRecord] = []
    var canaries: [CanaryRecord] = []
    for dir in options.merge {
        images += try JSONDecoder().decode([ImageRecord].self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/images.json")))
        canaries += try JSONDecoder().decode([CanaryRecord].self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/canaries.json")))
    }
    images.sort { ($0.screen, modeOrder[$0.mode]!) < ($1.screen, modeOrder[$1.mode]!) }
    // 稳定排序：同一张图内保持金丝雀原有顺序。
    canaries = canaries.enumerated().sorted {
        ($0.element.screen, modeOrder[$0.element.mode]!, $0.offset) < ($1.element.screen, modeOrder[$1.element.mode]!, $1.offset)
    }.map(\.element)
    let modes = RenderMode.allCases.filter { m in images.contains { $0.mode == m } }
    try encoder.encode(images).write(to: URL(fileURLWithPath: options.out + "/images.json"))
    try encoder.encode(canaries).write(to: URL(fileURLWithPath: options.out + "/canaries.json"))
    var summary = "# E5 规则式遮挡：汇总\n\n"
    summary += "画面 \(Set(images.map(\.screen)).count) 张 × 渲染方式 \(modes.count) 种 = \(images.count) 次；种子 \(options.seed)；合并自 \(options.merge.count) 个分片。\n\n"
    summary += summarize(images: images, canaries: canaries, modes: modes, screens: screens)
    try summary.write(toFile: options.out + "/summary.md", atomically: true, encoding: .utf8)
    print(summary)
    exit(0)
}

let tasks: [(Screen, RenderMode)] = screens.flatMap { s in options.modes.map { (s, $0) } }
    .enumerated().filter { $0.offset % options.shardCount == options.shard }.map(\.element)
let lock = NSLock()
var nextTask = 0
var imageRecords: [ImageRecord] = []
var canaryRecords: [CanaryRecord] = []
var failures = 0
let started = now()
let dumpDir = options.out + "/samples"
if options.dump > 0 { try FileManager.default.createDirectory(atPath: dumpDir, withIntermediateDirectories: true) }
// 样例图：每隔若干张取一张，覆盖不同条件。
let dumpEvery = options.dump > 0 ? max(1, screens.count / options.dump) : 0

DispatchQueue.concurrentPerform(iterations: options.jobs) { _ in
    while true {
        lock.lock()
        let index = nextTask
        nextTask += 1
        lock.unlock()
        guard index < tasks.count else { return }
        let (screen, mode) = tasks[index]
        let dump = dumpEvery > 0 && screen.id % dumpEvery == 0
        do {
            let result = try autoreleasepool { try evaluate(screen, mode: mode, dumpTo: dump ? dumpDir : nil) }
            lock.lock()
            imageRecords.append(result.0)
            canaryRecords.append(contentsOf: result.1)
            if imageRecords.count % 50 == 0 {
                FileHandle.standardError.write("\(imageRecords.count) / \(tasks.count) images, \(Int((now() - started) / 1000)) s\n".data(using: .utf8)!)
            }
            lock.unlock()
        } catch {
            lock.lock()
            failures += 1
            lock.unlock()
        }
    }
}

imageRecords.sort { ($0.screen, modeOrder[$0.mode]!) < ($1.screen, modeOrder[$1.mode]!) }
canaryRecords = canaryRecords.enumerated().sorted {
    ($0.element.screen, modeOrder[$0.element.mode]!, $0.offset) < ($1.element.screen, modeOrder[$1.element.mode]!, $1.offset)
}.map(\.element)
try encoder.encode(imageRecords).write(to: URL(fileURLWithPath: options.out + "/images.json"))
try encoder.encode(canaryRecords).write(to: URL(fileURLWithPath: options.out + "/canaries.json"))
if failures > 0 { FileHandle.standardError.write("FAILED images: \(failures)\n".data(using: .utf8)!) }

var summary = "# E5 规则式遮挡：汇总\n\n"
summary += "本分片 \(tasks.count) 次（画面 \(screens.count) 张 × 渲染方式 \(options.modes.count) 种，分片 \(options.shard)/\(options.shardCount)）；失败 \(failures) 次；"
summary += "种子 \(options.seed)；并行 \(options.jobs)；总耗时 \(Int((now() - started) / 1000)) 秒。\n\n"
summary += summarize(images: imageRecords, canaries: canaryRecords, modes: options.modes, screens: screens)
try summary.write(toFile: options.out + "/summary.md", atomically: true, encoding: .utf8)
print(summary)
