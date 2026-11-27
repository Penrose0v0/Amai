import CoreGraphics
import Foundation
import Vision

// E5 图像脱敏验证：被测的"规则式遮挡"流程本身。
// OCR → SecretRedactor → 命中范围映射回像素框 → 画纯黑矩形。

struct OCRLineObs {
    let text: String
    /// 像素坐标，原点在左下角。
    let box: CGRect
    let candidate: VNRecognizedText
    let confidence: Float
}

/// 与 `Sources/AmaiPerception/VisionTextRecognizer.swift` 相同的设置与排序；区别只在输入是 CGImage 而不是 JPEG。
func recognize(_ image: CGImage) throws -> [OCRLineObs] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = languageCorrection
    if let supported = try? request.supportedRecognitionLanguages() {
        let usable = recognitionLanguages.filter(supported.contains)
        if !usable.isEmpty { request.recognitionLanguages = usable }
    }
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try handler.perform([request])
    let observations = (request.results ?? []).sorted { a, b in
        if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.01 {
            return a.boundingBox.midY > b.boundingBox.midY
        }
        return a.boundingBox.minX < b.boundingBox.minX
    }
    return observations.compactMap { obs in
        guard let candidate = obs.topCandidates(1).first,
              !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return OCRLineObs(
            text: candidate.string,
            box: VNImageRectForNormalizedRect(obs.boundingBox, image.width, image.height),
            candidate: candidate, confidence: candidate.confidence
        )
    }
}

/// 把各行拼成应用里送进 SecretRedactor 的文本（`OCRResult.text`：用换行连接），并记下每行在其中的 UTF-16 范围。
struct JoinedText {
    let text: String
    let lineRanges: [NSRange]

    init(lines: [String]) {
        var ranges: [NSRange] = []
        var offset = 0
        for line in lines {
            let length = line.utf16.count
            ranges.append(NSRange(location: offset, length: length))
            offset += length + 1
        }
        text = lines.joined(separator: "\n")
        lineRanges = ranges
    }
}

/// `SecretRedactor.redact` 只返回替换后的文本，不返回命中位置。这里把替换后的文本与原文对齐，反推出被替换的范围：
/// 占位符之间的片段都是原文里按顺序出现的字面量，把占位符当作"至少一个任意字符"去匹配原文即可。
/// 正式实现应当让 SecretRedactor 直接返回范围（公共接口变化），这一步只是实验里的替代。
/// 返回 nil 表示对齐失败（反推出的范围重新替换后与 redact 的输出不一致）。
/// 第一轮固定用 `BaselineRedactor`（提交 4745491 时的规则，见 Round2.swift），保证第一轮的数字可复现。
func recoverHitRanges(original: String, redacted: String) -> [NSRange]? {
    if original == redacted { return [] }
    let parts = redacted.components(separatedBy: BaselineRedactor.placeholder)
    let pattern = "\\A" + parts.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "([\\s\\S]+?)") + "\\z"
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: original, range: NSRange(location: 0, length: original.utf16.count)) else { return nil }
    let ranges = (1..<match.numberOfRanges).map { match.range(at: $0) }
    let rebuilt = NSMutableString(string: original)
    for range in ranges.reversed() { rebuilt.replaceCharacters(in: range, with: BaselineRedactor.placeholder) }
    return (rebuilt as String) == redacted ? ranges : nil
}

/// 一处命中落在某一行上的部分。跨行的命中（PEM）每行一条。
struct Hit {
    let line: Int
    let rangeInLine: NSRange
    let lineBox: CGRect
    /// `VNRecognizedText.boundingBox(for:)` 给出的子串框；取不到时为 nil，遮挡时退回整行。
    let subBox: CGRect?
}

func mapHits(_ ranges: [NSRange], joined: JoinedText, lines: [OCRLineObs], imageWidth: Int, imageHeight: Int) -> [Hit] {
    var hits: [Hit] = []
    for range in ranges {
        for (i, lineRange) in joined.lineRanges.enumerated() {
            let common = NSIntersectionRange(range, lineRange)
            guard common.length > 0 else { continue }
            let local = NSRange(location: common.location - lineRange.location, length: common.length)
            var subBox: CGRect?
            if let r = Range(local, in: lines[i].text), let observation = try? lines[i].candidate.boundingBox(for: r) {
                subBox = VNImageRectForNormalizedRect(observation.boundingBox, imageWidth, imageHeight)
            }
            hits.append(Hit(line: i, rangeInLine: local, lineBox: lines[i].box, subBox: subBox))
        }
    }
    return hits
}

/// 遮挡粒度。
enum Variant: Int, CaseIterable {
    case line0, line2, line4, sub0, sub2, sub4

    var label: String {
        switch self {
        case .line0: return "整行"
        case .line2: return "整行+2px"
        case .line4: return "整行+4px"
        case .sub0: return "子串+0px"
        case .sub2: return "子串+2px"
        case .sub4: return "子串+4px"
        }
    }

    var pad: CGFloat { [0, 2, 4, 0, 2, 4][rawValue] }
    var wholeLine: Bool { rawValue < 3 }
    /// 做"遮挡后再 OCR"的粒度；其余只算几何覆盖（不需要再跑 OCR）。
    static let reOCR: [Variant] = [.line0, .sub0, .sub2, .sub4]
}

func redactionRects(_ hits: [Hit], variant: Variant, imageWidth: Int, imageHeight: Int) -> [CGRect] {
    let bounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
    var rects: [CGRect] = []
    var seenLines = Set<Int>()
    for hit in hits {
        let base: CGRect
        if variant.wholeLine {
            guard seenLines.insert(hit.line).inserted else { continue }
            base = hit.lineBox
        } else {
            base = hit.subBox ?? hit.lineBox
        }
        // 向外取整：宁可多盖一个像素。
        rects.append(base.insetBy(dx: -variant.pad, dy: -variant.pad).integral.intersection(bounds))
    }
    return rects
}

/// 画纯黑实心矩形（不是模糊：模糊可逆）。
func blackout(_ image: CGImage, rects: [CGRect]) -> CGImage {
    let ctx = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.interpolationQuality = .none
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
    ctx.fill(rects)
    return ctx.makeImage()!
}

// MARK: - 评测用的工具

/// 近似子串匹配（Sellers）：在 `text` 里找与 `pattern` 编辑距离最小的一段，并回溯出逐字符的对应关系。
/// 用来回答"OCR 把这个金丝雀读成了什么"。
struct Alignment {
    /// pattern 的每个字符对应 text 里的下标；被 OCR 漏掉的为 nil。
    var map: [Int?]
    var distance: Int
    var substitutions: [(at: Int, truth: UInt16, read: UInt16)] = []
    var deletions: [(at: Int, truth: UInt16)] = []
    /// OCR 多读出来的字符，`at` 是它前一个 pattern 字符的下标。
    var insertions: [(at: Int, read: UInt16)] = []
}

func align(_ pattern: [UInt16], in text: [UInt16]) -> Alignment {
    let m = pattern.count, n = text.count
    guard m > 0, n > 0 else { return Alignment(map: Array(repeating: nil, count: m), distance: m) }
    let w = n + 1
    var d = [Int32](repeating: 0, count: (m + 1) * w)
    for i in 1...m {
        d[i * w] = Int32(i)
        for j in 1...n {
            let cost: Int32 = pattern[i - 1] == text[j - 1] ? 0 : 1
            d[i * w + j] = min(d[(i - 1) * w + j - 1] + cost, d[(i - 1) * w + j] + 1, d[i * w + j - 1] + 1)
        }
    }
    var end = 0
    for j in 0...n where d[m * w + j] < d[m * w + end] { end = j }
    var result = Alignment(map: Array(repeating: nil, count: m), distance: Int(d[m * w + end]))
    var i = m, j = end
    while i > 0 {
        let here = d[i * w + j]
        if j > 0, here == d[(i - 1) * w + j - 1] + (pattern[i - 1] == text[j - 1] ? 0 : 1) {
            result.map[i - 1] = j - 1
            if pattern[i - 1] != text[j - 1] { result.substitutions.append((i - 1, pattern[i - 1], text[j - 1])) }
            i -= 1
            j -= 1
        } else if here == d[(i - 1) * w + j] + 1 {
            result.deletions.append((i - 1, pattern[i - 1]))
            i -= 1
        } else {
            result.insertions.append((i - 1, text[j - 1]))
            j -= 1
        }
    }
    return result
}

/// 矩形被一组遮挡框盖住的比例（4×4 采样）。
func coverage(of rect: CGRect, by rects: [CGRect]) -> Double {
    let candidates = rects.filter { $0.intersects(rect) }
    guard !candidates.isEmpty, rect.width > 0, rect.height > 0 else { return 0 }
    var covered = 0
    for ix in 0..<4 {
        for iy in 0..<4 {
            let p = CGPoint(x: rect.minX + rect.width * (CGFloat(ix) + 0.5) / 4, y: rect.minY + rect.height * (CGFloat(iy) + 0.5) / 4)
            if candidates.contains(where: { $0.contains(p) }) { covered += 1 }
        }
    }
    return Double(covered) / 16
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

/// 进程生命周期内的物理内存峰值（字节）。
func peakFootprint() -> UInt64 {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return status == 0 ? info.ri_lifetime_max_phys_footprint : 0
}
