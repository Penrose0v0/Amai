import CoreGraphics
import CoreText
import Foundation

// E5 图像脱敏验证：合成画面的版式、渲染，以及逐字符的 Ground Truth（每个字符画在哪里、是否属于金丝雀、是否被窗口挡住）。
// 坐标一律用 CoreGraphics 的方向（原点在左下角），与 Vision 的归一化坐标同向，省去翻转。

let logicalWidth: CGFloat = 1440
let logicalHeight: CGFloat = 900
private let margin: CGFloat = 20
private let titleBarHeight: CGFloat = 28

enum FontKind: String, CaseIterable, Codable { case mono, proportional }
enum ThemeKind: String, CaseIterable, Codable { case light, dark, lowContrast }

/// 金丝雀在画面里的摆法。
enum Placement: String, CaseIterable, Codable {
    case alone      // 单独一行
    case inline     // 嵌在一句话中间（两侧有空格）
    case afterCJK   // 紧跟中文 / 日文，中间没有空格
    case clipRight  // 被窗口边缘挡住后半段
    case clipLeft   // 被窗口边缘挡住前半段（前缀看不见）
    case wrap       // 在行尾折成两行
}

struct Condition: Codable, Hashable {
    let font: FontKind
    let size: Int
    let theme: ThemeKind
    var label: String { "\(font.rawValue)-\(size)pt-\(theme.rawValue)" }
}

struct Theme {
    let background: CGColor
    let text: CGColor
    let chrome: CGColor
    let occluder: CGColor
    let border: CGColor

    static func of(_ kind: ThemeKind) -> Theme {
        func gray(_ v: CGFloat) -> CGColor { CGColor(srgbRed: v / 255, green: v / 255, blue: v / 255, alpha: 1) }
        switch kind {
        case .light: return Theme(background: gray(255), text: gray(31), chrome: gray(236), occluder: gray(244), border: gray(190))
        case .dark: return Theme(background: gray(30), text: gray(212), chrome: gray(45), occluder: gray(40), border: gray(85))
        // 灰字灰底，对比度约 2:1，相当于禁用态文字、占位提示。
        case .lowContrast: return Theme(background: gray(232), text: gray(160), chrome: gray(222), occluder: gray(240), border: gray(200))
        }
    }
}

/// 画面上的一个字符（UTF-16 单元；所用文字都在 BMP 内）。
struct GTChar {
    let unit: UInt16
    /// 逻辑坐标下的"字身核心"：基线到大写高度。完全盖住这一条，字就读不出来了。
    let rect: CGRect
    /// 所属金丝雀在 `Screen.canaries` 里的下标；普通文字为 -1。
    let canary: Int
    /// 属于秘密本体（随机部分）。
    let secret: Bool
    /// 没有被遮挡窗口挡住（被切掉一部分的字算不可见）。
    var visible: Bool
}

struct GTRow {
    let text: String
    let origin: CGPoint  // 基线起点（逻辑坐标）
    let fontSize: CGFloat
    let fontKind: FontKind
    let isChrome: Bool
    let filler: FillerKind?
    var chars: [GTChar]
}

struct GTCanary {
    let kind: CanaryKind
    let placement: Placement
    /// 金丝雀的全部字符，按原始顺序：(行下标, 行内字符下标)。
    var refs: [(row: Int, index: Int)]
}

struct Screen {
    let id: Int
    let condition: Condition
    var rows: [GTRow]
    var canaries: [GTCanary]
    var occluders: [CGRect]
}

func makeFont(_ kind: FontKind, _ size: CGFloat) -> CTFont {
    switch kind {
    case .mono: return CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    // 系统界面字体（SF Pro）；中日文由 CoreText 自动回退到 PingFang / Hiragino。
    case .proportional: return CTFontCreateUIFontForLanguage(.system, size, nil)!
    }
}

private func makeLine(_ text: String, _ font: CTFont, _ color: CGColor) -> CTLine {
    let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        NSAttributedString.Key(kCTLigatureAttributeName as String): 0,
    ]
    return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
}

private func width(_ text: String, _ font: CTFont) -> CGFloat {
    CGFloat(CTLineGetTypographicBounds(makeLine(text, font, CGColor(gray: 0, alpha: 1)), nil, nil, nil))
}

/// 版式阶段的一行：文字，以及其中哪一段是金丝雀、哪一段是秘密本体。
private struct RowPlan {
    var text: String
    var canary: Int = -1
    var canaryRange: Range<Int> = 0..<0
    var secretRange: Range<Int> = 0..<0
    var filler: FillerKind?
    var clip: Placement?
    var indent: CGFloat = 0
}

/// 生成一张画面的版式与 Ground Truth。`slots` 是这张图里要放的金丝雀（种类 × 摆法）。
func buildScreen(id: Int, condition: Condition, slots: [(CanaryKind, Placement)], rng: inout SplitMix64) -> Screen {
    let size = CGFloat(condition.size)
    let font = makeFont(condition.font, size)
    let lineHeight = ceil(size * 1.5)
    let contentWidth = logicalWidth - margin * 2
    let contentTop = titleBarHeight + 10
    let rowCapacity = Int((logicalHeight - contentTop - 8) / lineHeight)

    func fits(_ text: String) -> Bool { width(text, font) <= contentWidth }

    var plans: [RowPlan] = []
    var canaries: [GTCanary] = []

    func fillerPlan() -> RowPlan {
        var f = makeFiller(&rng)
        while !fits(f.text) { f = makeFiller(&rng) }
        return RowPlan(text: f.text, filler: f.kind)
    }

    func canaryPlans(_ canary: Canary, _ placement: Placement, _ index: Int) -> [RowPlan] {
        if canary.lines.count > 1 {
            // PEM：多行块，只有"单独成块"和"被窗口挡住一半"两种情形。
            return canary.lines.enumerated().map { i, line in
                RowPlan(text: line, canary: index, canaryRange: 0..<line.count, secretRange: canary.secret[i],
                        clip: (placement == .clipLeft || placement == .clipRight) ? placement : nil)
            }
        }
        let token = canary.lines[0]
        let secret = canary.secret[0]
        func plan(_ lead: String, _ tail: String, clip: Placement? = nil) -> RowPlan {
            // 放不下时先缩短后文，再从左侧缩短前文；金丝雀本身不动。
            var lead = lead, tail = tail
            while !fits(lead + token + tail), !tail.isEmpty { tail.removeLast() }
            while !fits(lead + token + tail), !lead.isEmpty { lead.removeFirst() }
            let offset = lead.utf16.count
            return RowPlan(text: lead + token + tail, canary: index, canaryRange: offset..<(offset + token.count),
                           secretRange: (offset + secret.lowerBound)..<(offset + secret.upperBound), clip: clip)
        }
        switch placement {
        case .alone:
            var p = plan("", "")
            p.indent = [0, 0, 16, 32].randomElement(using: &rng)!
            return [p]
        case .inline:
            let frame = inlineFrame(&rng)
            return [plan(frame.0 + " ", " " + frame.1)]
        case .afterCJK:
            let frame = cjkFrame(&rng)
            return [plan(frame.0, frame.1)]
        case .clipRight, .clipLeft:
            let frame = inlineFrame(&rng)
            return [plan(frame.0 + " ", " " + frame.1, clip: placement)]
        case .wrap:
            // 在 35%–65% 处折行：前半段顶到行尾，后半段从下一行行首开始。
            let cut = Int(Double(token.count) * Double.random(in: 0.35...0.65, using: &rng))
            let head = String(token.prefix(cut)), rest = String(token.dropFirst(cut))
            var lead = makeFiller(&rng).text + " " + makeFiller(&rng).text + " "
            while !fits(lead + head), !lead.isEmpty { lead.removeFirst() }
            let headOffset = lead.utf16.count
            var tail = " " + makeFiller(&rng).text
            while !fits(rest + tail), !tail.isEmpty { tail.removeLast() }
            func part(_ range: Range<Int>, shift: Int) -> Range<Int> {
                let lo = max(secret.lowerBound, range.lowerBound), hi = min(secret.upperBound, range.upperBound)
                return lo < hi ? (lo + shift)..<(hi + shift) : 0..<0
            }
            return [
                RowPlan(text: lead + head, canary: index, canaryRange: headOffset..<(headOffset + cut),
                        secretRange: part(0..<cut, shift: headOffset)),
                RowPlan(text: rest + tail, canary: index, canaryRange: 0..<rest.count,
                        secretRange: part(cut..<token.count, shift: -cut)),
            ]
        }
    }

    // 先排金丝雀，再把剩下的行数随机分给它们之间的普通文字（每个间隔至少一行）。
    var blocks: [[RowPlan]] = []
    for (kind, placement) in slots {
        let canary = makeCanary(kind, &rng)
        blocks.append(canaryPlans(canary, placement, canaries.count))
        canaries.append(GTCanary(kind: kind, placement: placement, refs: []))
    }
    let used = blocks.reduce(0) { $0 + $1.count }
    var gaps = Array(repeating: 1, count: blocks.count + 1)
    var spare = rowCapacity - used - gaps.count
    while spare > 0 {
        gaps[Int.random(in: 0..<gaps.count, using: &rng)] += 1
        spare -= 1
    }
    for (i, block) in blocks.enumerated() {
        for _ in 0..<gaps[i] { plans.append(fillerPlan()) }
        plans.append(contentsOf: block)
    }
    for _ in 0..<gaps[blocks.count] { plans.append(fillerPlan()) }

    // 版式 → 逐字符的位置。
    let capHeight = CTFontGetCapHeight(font)
    var rows: [GTRow] = []

    func layoutRow(_ plan: RowPlan, font: CTFont, origin: CGPoint, fontSize: CGFloat, fontKind: FontKind, chrome: Bool) -> GTRow {
        let line = makeLine(plan.text, font, CGColor(gray: 0, alpha: 1))
        let units = Array(plan.text.utf16)
        let cap = CTFontGetCapHeight(font)
        var chars: [GTChar] = []
        for (i, unit) in units.enumerated() {
            let x0 = CTLineGetOffsetForStringIndex(line, i, nil)
            let x1 = CTLineGetOffsetForStringIndex(line, i + 1, nil)
            chars.append(GTChar(
                unit: unit,
                rect: CGRect(x: origin.x + x0, y: origin.y, width: max(0, x1 - x0), height: cap),
                canary: plan.canaryRange.contains(i) ? plan.canary : -1,
                secret: plan.secretRange.contains(i),
                visible: true
            ))
        }
        return GTRow(text: plan.text, origin: origin, fontSize: fontSize, fontKind: fontKind, isChrome: chrome, filler: plan.filler, chars: chars)
    }

    // 标题栏：固定 13pt 系统字体，算作普通文字。
    let chromeFont = makeFont(.proportional, 13)
    let title = ["终端 — zsh — 120×40", "备忘录 — 项目周报", "Safari — 文档与设置", "Code — main.swift — workspace"].randomElement(using: &rng)!
    rows.append(layoutRow(
        RowPlan(text: title), font: chromeFont,
        origin: CGPoint(x: 78, y: logicalHeight - titleBarHeight + (titleBarHeight - CTFontGetCapHeight(chromeFont)) / 2),
        fontSize: 13, fontKind: .proportional, chrome: true
    ))

    var occluders: [CGRect] = []
    var clipGroups: [Int: (side: Placement, rows: [Int])] = [:]
    for (i, plan) in plans.enumerated() {
        let top = contentTop + CGFloat(i) * lineHeight
        // 大写高度那一条在行高里垂直居中。
        let baseline = logicalHeight - top - (lineHeight + capHeight) / 2
        let rowIndex = rows.count
        rows.append(layoutRow(plan, font: font, origin: CGPoint(x: margin + plan.indent, y: baseline), fontSize: size, fontKind: condition.font, chrome: false))
        if plan.canary >= 0 {
            for index in plan.canaryRange { canaries[plan.canary].refs.append((rowIndex, index)) }
            if let side = plan.clip { clipGroups[plan.canary, default: (side, [])].rows.append(rowIndex) }
        }
    }

    // 遮挡窗口：盖住金丝雀所在的行及其上下各一行，边缘落在某个字符的正中。
    for (canaryIndex, group) in clipGroups.sorted(by: { $0.key < $1.key }) {
        let refs = canaries[canaryIndex].refs
        // 多行块（PEM）以正文第一行为准，各行等宽时切在同一列。
        let anchorRow = group.rows.count > 1 ? group.rows[1] : group.rows[0]
        let rowRefs = refs.filter { $0.row == anchorRow }
        let cutAt = rowRefs[Int(Double(rowRefs.count) * Double.random(in: 0.4...0.6, using: &rng))]
        let cutX = rows[cutAt.row].chars[cutAt.index].rect.midX
        let topRow = rows[group.rows.first! - 1], bottomRow = rows[group.rows.last! + 1]
        // 上沿、下沿对齐到行带的边界：上下相邻的两行要么整行被挡，要么完全不受影响。
        let yTop = topRow.origin.y + (lineHeight + capHeight) / 2, yBottom = bottomRow.origin.y - (lineHeight - capHeight) / 2
        let rect = group.side == .clipRight
            ? CGRect(x: cutX, y: yBottom, width: logicalWidth - cutX, height: yTop - yBottom)
            : CGRect(x: 0, y: yBottom, width: cutX, height: yTop - yBottom)
        occluders.append(rect)
    }
    for r in rows.indices {
        for c in rows[r].chars.indices where occluders.contains(where: { $0.intersects(rows[r].chars[c].rect.insetBy(dx: 0, dy: -2)) }) {
            rows[r].chars[c].visible = false
        }
    }

    return Screen(id: id, condition: condition, rows: rows, canaries: canaries, occluders: occluders)
}

// MARK: - 渲染

enum RenderMode: String, CaseIterable, Codable {
    /// 1x 显示器：1440×900，低于采集高度 1080，应用不缩放（只缩小、不放大）。
    case x1 = "1x"
    /// 2x 显示器：2880×1800 渲染后缩到 1728×1080，这是应用实际保存的画面。
    case x2to1080 = "2x→1080"
    /// 2x 原始分辨率，不缩放：应用不会保存这种画面，只作为"OCR 输入更清晰时"的对照。
    case x2native = "2x原始"

    /// 逻辑坐标到最终像素的倍率。
    var pixelScale: CGFloat {
        switch self {
        case .x1: return 1
        case .x2to1080: return 1.2
        case .x2native: return 2
        }
    }
}

private func renderRaw(_ screen: Screen, scale: CGFloat) -> CGImage {
    let theme = Theme.of(screen.condition.theme)
    let ctx = CGContext(
        data: nil, width: Int(logicalWidth * scale), height: Int(logicalHeight * scale), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.scaleBy(x: scale, y: scale)
    // 现在的 macOS 用灰度抗锯齿，不做子像素平滑。
    ctx.setAllowsFontSmoothing(false)
    ctx.setShouldSmoothFonts(false)
    ctx.setFillColor(theme.background)
    ctx.fill(CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight))
    ctx.setFillColor(theme.chrome)
    ctx.fill(CGRect(x: 0, y: logicalHeight - titleBarHeight, width: logicalWidth, height: titleBarHeight))
    ctx.setFillColor(theme.border)
    ctx.fill(CGRect(x: 0, y: logicalHeight - titleBarHeight - 1, width: logicalWidth, height: 1))
    for (i, color) in [(255.0, 95.0, 87.0), (254.0, 188.0, 46.0), (40.0, 200.0, 64.0)].enumerated() {
        ctx.setFillColor(CGColor(srgbRed: color.0 / 255, green: color.1 / 255, blue: color.2 / 255, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 12 + CGFloat(i) * 20, y: logicalHeight - titleBarHeight + 8, width: 12, height: 12))
    }
    for row in screen.rows {
        let line = makeLine(row.text, makeFont(row.fontKind, row.fontSize), theme.text)
        ctx.textPosition = row.origin
        CTLineDraw(line, ctx)
    }
    for rect in screen.occluders {
        ctx.setFillColor(theme.occluder)
        ctx.fill(rect)
        ctx.setStrokeColor(theme.border)
        ctx.setLineWidth(1)
        ctx.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
    }
    return ctx.makeImage()!
}

/// 与应用的 `LiveContextReader.scale` 同样的做法：只缩小，高质量插值。
private func downscale(_ image: CGImage, height: Int) -> CGImage {
    let ratio = Double(height) / Double(image.height)
    let width = Int(Double(image.width) * ratio)
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

func render(_ screen: Screen, mode: RenderMode) -> CGImage {
    switch mode {
    case .x1: return renderRaw(screen, scale: 1)
    case .x2native: return renderRaw(screen, scale: 2)
    case .x2to1080: return downscale(renderRaw(screen, scale: 2), height: 1080)
    }
}
