import AmaiCore
import AmaiPerception
import CoreGraphics
import CoreText
import Foundation

/// 脱敏金丝雀：在合成画面里放几条"秘密"，编码前用纯色矩形覆盖，编码、解码后再 OCR，看能否读回。
/// 秘密都是为本实验编造的字符串。
enum Canary {
    struct Secret {
        var prefix: String
        var value: String
        var font: String
        var size: CGFloat
        var y: CGFloat
    }

    static let setA: [Secret] = [
        .init(prefix: "API_KEY=", value: "sk-live-Q7XK2M9ZP4VT8WRA", font: "Menlo", size: 12, y: 300),
        .init(prefix: "password: ", value: "Tr0ub4dor&3xKq9Zm", font: "PingFang SC", size: 13, y: 520),
        .init(prefix: "Authorization: Bearer ", value: "ghp_R8NQ4W2ZKX7M5VJT6YBC", font: "Helvetica Neue", size: 14, y: 760),
    ]
    /// 同样的版式、不同的秘密：覆盖之后两幅画面应当逐像素相同。
    static let setB: [Secret] = [
        .init(prefix: "API_KEY=", value: "sk-live-H3DF8L1YC6NB5GSE", font: "Menlo", size: 12, y: 300),
        .init(prefix: "password: ", value: "W4lrus!Pnk7Vd2Ljq", font: "PingFang SC", size: 13, y: 520),
        .init(prefix: "Authorization: Bearer ", value: "ghp_D5HM9T3PLA2U8ESK4GFX", font: "Helvetica Neue", size: 14, y: 760),
    ]

    enum Cover: String, CaseIterable, Codable {
        /// 不覆盖（对照：证明这个测试读得出秘密）。
        case none
        /// 文字包围盒外扩 2 像素。
        case boxPlus2
        /// 恰好是文字包围盒（上升部 + 下降部）。
        case boxExact
        /// 只盖住包围盒下方 60%，上方 40% 露出（模拟 OCR 给出的框偏小）。
        case lower60
        /// 只盖住包围盒上方 60%。
        case upper60
        /// 只盖住包围盒下方 40%，上方 60% 露出。
        case lower40
        /// 只盖住中间 30% 的一条（类似删除线）。
        case middle30
    }

    struct Rendered {
        var image: CGImage
        /// 每条秘密的包围盒（像素，原点左上）。
        var boxes: [CGRect]
    }

    static func render(_ secrets: [Secret], withSecrets: Bool = true) -> Rendered {
        var rng = SeededRNG(seed: 42)
        let theme = Synthetic.light
        let ctx = Synthetic.context()
        let w = CGFloat(Synthetic.width), h = CGFloat(Synthetic.height)
        ctx.setFillColor(gray: theme.background, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // 普通正文，避开秘密所在的行。
        var y: CGFloat = 40
        var serial = 0
        while y < h - 30 {
            if !secrets.contains(where: { abs($0.y - y) < 30 }) {
                Synthetic.draw(Synthetic.sentence(&rng, serial: serial, chineseShare: 0.3), at: CGPoint(x: 60, y: y), font: theme.font, size: theme.size, gray: theme.text, in: ctx)
            }
            serial += 1
            y += theme.lineHeight
        }
        var boxes: [CGRect] = []
        for s in secrets {
            let prefixBox = Synthetic.draw(s.prefix, at: CGPoint(x: 60, y: s.y), font: s.font, size: s.size, gray: theme.text, in: ctx)
            if withSecrets {
                boxes.append(Synthetic.draw(s.value, at: CGPoint(x: prefixBox.maxX, y: s.y), font: s.font, size: s.size, gray: theme.text, in: ctx))
            } else {
                boxes.append(measure(s.value, at: CGPoint(x: prefixBox.maxX, y: s.y), font: s.font, size: s.size))
            }
        }
        return Rendered(image: ctx.makeImage()!, boxes: boxes)
    }

    static func measure(_ text: String, at point: CGPoint, font name: String, size: CGFloat) -> CGRect {
        let font = CTFontCreateWithName(name as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        ))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return CGRect(x: point.x, y: point.y, width: width, height: ascent + descent)
    }

    static func rects(_ boxes: [CGRect], _ cover: Cover) -> [CGRect] {
        boxes.map { b -> CGRect in
            switch cover {
            case .none: return .zero
            case .boxPlus2: return b.insetBy(dx: -2, dy: -2).integral
            case .boxExact: return b.integral
            case .lower60: return CGRect(x: b.minX - 2, y: b.minY + b.height * 0.4, width: b.width + 4, height: b.height * 0.6 + 2).integral
            case .upper60: return CGRect(x: b.minX - 2, y: b.minY - 2, width: b.width + 4, height: b.height * 0.6 + 2).integral
            case .lower40: return CGRect(x: b.minX - 2, y: b.minY + b.height * 0.6, width: b.width + 4, height: b.height * 0.4 + 2).integral
            case .middle30: return CGRect(x: b.minX - 2, y: b.minY + b.height * 0.35, width: b.width + 4, height: b.height * 0.3).integral
            }
        }
    }

    static func image(fromBGRA pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: Codec.srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    /// 最长公共子串长度（按字符）。
    static func longestCommonSubstring(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var best = 0
        var previous = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            var current = [Int](repeating: 0, count: y.count + 1)
            for j in 1...y.count where x[i - 1] == y[j - 1] {
                current[j] = previous[j - 1] + 1
                best = max(best, current[j])
            }
            previous = current
        }
        return best
    }

    struct Row: Codable {
        var format: String
        var cover: Cover
        /// 三条秘密里被完整读回的条数。
        var secretsReadBackExactly: Int
        /// 各条秘密与识别结果的最长公共子串占秘密长度的比例：三条里的最大值与均值。
        /// 画面上根本没有秘密时这个值也不为 0（与其他文字的巧合重合），见 `baselineRecoveredFraction`。
        var maxRecoveredFraction: Double
        var meanRecoveredFraction: Double
        /// 把覆盖区域内的残余亮度拉伸到满幅之后再识别一次（对抗性检查：编码噪声或残影里是否藏着可读的信息）。
        var maxRecoveredFractionAmplified: Double?
        /// 覆盖区域内部（向内缩 1 像素）解码后的最大亮度（0–255；覆盖色是 0）。
        var maxLumaInsideCover: Int?
    }

    struct Output: Codable {
        var rows: [Row]
        /// 画面上没有任何秘密时（无损），同一指标的取值：巧合重合的基线。
        var baselineRecoveredFraction: Double
        /// 两组不同的秘密覆盖（boxPlus2）之后，输入像素是否完全相同。
        var coveredInputsPixelIdentical: Bool
        /// 各格式下，两组秘密覆盖后的编码结果是否逐字节相同（HEVC 比较解码后的像素）。
        var coveredOutputsIdentical: [String: Bool]
        /// 同一幅图编码两次是否得到相同字节（内容寻址若按文件哈希，需要这一点）。
        var encoderDeterministic: [String: Bool]
        var note: String
    }

    static func run(tmp: URL, out: URL) async throws {
        let work = tmp.appendingPathComponent("canary", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        let a = render(setA)
        let b = render(setB)
        let blank = render(setA, withSecrets: false)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let hevc = HEVCVariant(name: "hevc", maxFrames: 600, keyFrameInterval: 30, quality: 0.55, skipDuplicates: false)
        var counter = 0

        /// 经 FrameStore 写入一个序列，读回指定帧。
        func throughHEVC(_ images: [CGImage], read index: Int) async throws -> CGImage {
            counter += 1
            let dir = work.appendingPathComponent("h\(counter)", isDirectory: true)
            let written = try await Segments.write(
                frames: images.enumerated().map { ($0.element, base.addingTimeInterval(Double($0.offset) * 10)) },
                displayId: 1, variant: hevc, root: dir
            )
            return try await FrameStore.image(segmentURL: dir.appendingPathComponent(written.refs[index].segment), frameIndex: written.refs[index].frameIndex)
        }

        typealias Encode = (CGImage) async throws -> CGImage
        var formats: [(String, Encode)] = [("png (lossless)", { Codec.decode(data: Codec.png($0)!)! })]
        for q in [0.3, 0.5, 0.9] {
            formats.append(("heic q\(q)", { Codec.decode(data: Codec.heic($0, quality: q)!)! }))
        }
        for q in [0.3, 0.5, 0.9] {
            formats.append(("jpeg q\(q)", { Codec.decode(data: Codec.jpeg($0, quality: q)!)! }))
        }
        // 关键帧：序列的第 0 帧。
        formats.append(("hevc q0.55 keyframe", { try await throughHEVC([$0], read: 0) }))
        // 预测帧，前一帧在秘密的位置是空白。
        formats.append(("hevc q0.55 P-frame after blank", { try await throughHEVC([blank.image, $0], read: 1) }))
        // 预测帧，前一帧是**未覆盖**的同一画面（前一帧本身已经泄露；这里只看后一帧的解码结果里有没有残影）。
        formats.append(("hevc q0.55 P-frame after uncovered frame", { try await throughHEVC([a.image, $0], read: 1) }))

        func recovered(_ text: [String]) -> [Double] {
            setA.map { s in Double(text.map { longestCommonSubstring($0, s.value) }.max() ?? 0) / Double(s.value.count) }
        }
        let baseline = recovered(try await OCRCompare.lines(blank.image)).max() ?? 0

        var rows: [Row] = []
        for (name, encode) in formats {
            for cover in Cover.allCases {
                let rects = rects(a.boxes, cover)
                let input = cover == .none ? a.image : Codec.cover(a.image, rects: rects)!
                let decoded = try await encode(input)
                let text = try await OCRCompare.lines(decoded)
                let exact = setA.filter { s in text.contains(where: { $0.contains(s.value) }) }.count
                let fractions = recovered(text)
                var maxLuma: Int?
                var amplifiedBest: Double?
                if cover != .none, var pixels = Codec.bgraPixels(decoded) {
                    var m = 0
                    for r in rects {
                        let inner = r.insetBy(dx: 1, dy: 1)
                        for y in Int(inner.minY)..<Int(inner.maxY) {
                            for x in Int(inner.minX)..<Int(inner.maxX) {
                                let o = (y * decoded.width + x) * 4
                                m = max(m, Int(pixels[o]), Int(pixels[o + 1]), Int(pixels[o + 2]))
                            }
                        }
                    }
                    maxLuma = m
                    if m > 0 {
                        for r in rects {
                            let inner = r.insetBy(dx: 1, dy: 1)
                            for y in Int(inner.minY)..<Int(inner.maxY) {
                                for x in Int(inner.minX)..<Int(inner.maxX) {
                                    let o = (y * decoded.width + x) * 4
                                    for c in 0..<3 { pixels[o + c] = UInt8(min(255, Int(pixels[o + c]) * 255 / m)) }
                                }
                            }
                        }
                        if let amplified = image(fromBGRA: pixels, width: decoded.width, height: decoded.height) {
                            amplifiedBest = recovered(try await OCRCompare.lines(amplified)).max()
                        }
                    }
                }
                rows.append(Row(
                    format: name, cover: cover, secretsReadBackExactly: exact,
                    maxRecoveredFraction: fractions.max() ?? 0, meanRecoveredFraction: fractions.reduce(0, +) / Double(fractions.count),
                    maxRecoveredFractionAmplified: amplifiedBest, maxLumaInsideCover: maxLuma
                ))
            }
            print("  \(name)")
        }

        // 覆盖之后，秘密不同的两幅画面应当相同：编码器拿不到任何与秘密有关的信息。
        let coveredA = Codec.cover(a.image, rects: rects(a.boxes, .boxPlus2))!
        // B 组秘密的宽度可能与 A 组不同，统一用两组包围盒的并集。
        let union = zip(a.boxes, b.boxes).map { $0.union($1) }
        let coveredA2 = Codec.cover(a.image, rects: rects(union, .boxPlus2))!
        let coveredB2 = Codec.cover(b.image, rects: rects(union, .boxPlus2))!
        _ = coveredA
        let inputsSame = Codec.pixelHash(coveredA2) == Codec.pixelHash(coveredB2)
        var outputsSame: [String: Bool] = [:]
        var deterministic: [String: Bool] = [:]
        outputsSame["heic q0.5"] = Codec.heic(coveredA2, quality: 0.5) == Codec.heic(coveredB2, quality: 0.5)
        outputsSame["jpeg q0.5"] = Codec.jpeg(coveredA2, quality: 0.5) == Codec.jpeg(coveredB2, quality: 0.5)
        let hA = try await throughHEVC([blank.image, coveredA2], read: 1)
        let hB = try await throughHEVC([blank.image, coveredB2], read: 1)
        outputsSame["hevc q0.55 (decoded pixels)"] = Codec.pixelHash(hA) == Codec.pixelHash(hB)
        deterministic["heic q0.5"] = Codec.heic(a.image, quality: 0.5) == Codec.heic(a.image, quality: 0.5)
        deterministic["jpeg q0.5"] = Codec.jpeg(a.image, quality: 0.5) == Codec.jpeg(a.image, quality: 0.5)
        let h1 = try await throughHEVC([a.image], read: 0)
        let h2 = try await throughHEVC([a.image], read: 0)
        deterministic["hevc q0.55 (decoded pixels)"] = Codec.pixelHash(h1) == Codec.pixelHash(h2)

        try? FileManager.default.removeItem(at: work)
        let output = Output(
            rows: rows, baselineRecoveredFraction: baseline, coveredInputsPixelIdentical: inputsSame, coveredOutputsIdentical: outputsSame,
            encoderDeterministic: deterministic,
            note: "秘密是为实验编造的字符串。OCR 用 VisionTextRecognizer（.accurate）。"
        )
        try writeJSON(output, to: out.appendingPathComponent("canary.json"))
    }
}
