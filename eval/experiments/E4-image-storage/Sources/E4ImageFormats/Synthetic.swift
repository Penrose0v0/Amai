import CoreGraphics
import CoreText
import Foundation

/// 合成画面：用 CoreGraphics / CoreText 渲染的"类桌面"画面序列，可公开复现。
/// 尺寸取真实数据里最常见的帧尺寸（1662×1080），字号取缩放后屏幕文字的常见大小（11–14 px）。
/// 每帧带有可见文字的真值，供 OCR 可读性比较。
struct SyntheticFrame {
    let image: CGImage
    /// 画面上的全部文字行（真值）。
    let lines: [String]
}

enum SyntheticKind: String, CaseIterable, Codable {
    /// 完全静止：每帧像素相同。
    case staticExact
    /// 静止，但光标闪烁、菜单栏时钟每分钟跳一次（近似重复，像素不同）。
    case staticCursor
    /// 终端式逐行追加文字。
    case appendLines
    /// 长文档滚动，每帧 3 行。
    case scroll
    /// 四个不同的窗口之间切换，每次停留 3–15 帧。
    case windowSwitch
}

enum Synthetic {
    static let width = 1662
    static let height = 1080

    struct Theme {
        var background: CGFloat
        var panel: CGFloat
        var text: CGFloat
        var dim: CGFloat
        var font: String
        var size: CGFloat
        var lineHeight: CGFloat
    }

    static let light = Theme(background: 1.0, panel: 0.94, text: 0.10, dim: 0.45, font: "PingFang SC", size: 13, lineHeight: 19)
    static let dark = Theme(background: 0.11, panel: 0.16, text: 0.86, dim: 0.55, font: "Menlo", size: 12, lineHeight: 17)
    static let paper = Theme(background: 0.97, panel: 0.90, text: 0.15, dim: 0.50, font: "Helvetica Neue", size: 14, lineHeight: 21)
    static let slate = Theme(background: 0.20, panel: 0.26, text: 0.92, dim: 0.65, font: "PingFang SC", size: 12, lineHeight: 18)

    // MARK: 文字

    static let words = [
        "storage", "segment", "frame", "index", "retention", "privacy", "window", "capture", "encode", "decode",
        "budget", "review", "meeting", "draft", "update", "release", "schedule", "invoice", "report", "summary",
        "latency", "throughput", "cache", "queue", "buffer", "timeout", "retry", "status", "config", "version",
        "Tuesday", "March", "quarter", "margin", "account", "balance", "project", "design", "feature", "module",
    ]
    static let chinese = [
        "存储方案", "精确删除", "保留期限", "隐私等级", "内容去重", "随机读取", "画面指纹", "时间范围", "访问主体", "权限遮挡",
        "会议纪要", "项目进度", "下周计划", "预算调整", "版本发布", "问题排查", "数据迁移", "性能测量", "设计评审", "用户反馈",
    ]
    static let code = [
        "let total = items.reduce(0, +)", "func append(_ image: CGImage) async throws", "if count > limit { rotate() }",
        "return frames.filter { $0.isKey }", "guard let url = payloadURL else { return nil }", "for (i, row) in rows.enumerated() {",
        "SELECT id, hash FROM blob WHERE expires_at < ?", "git commit -m \"fix: handle empty segment\"", "error: timeout after 30s (attempt 3/5)",
        "INFO  wrote 59 frames, 478441 bytes", "WARN  queue depth 128 exceeds soft limit 100", "$ swift build -c release",
    ]

    static func sentence(_ rng: inout SeededRNG, serial: Int, chineseShare: Double) -> String {
        var parts: [String] = []
        let count = Int.random(in: 6...11, using: &rng)
        for _ in 0..<count {
            if Double.random(in: 0..<1, using: &rng) < chineseShare {
                parts.append(chinese.randomElement(using: &rng)!)
            } else {
                parts.append(words.randomElement(using: &rng)!)
            }
        }
        // 行内带一个数字，保证每行都不相同（去重与 OCR 比较时可区分）。
        parts.insert(String(1000 + serial), at: min(2, parts.count))
        return parts.joined(separator: " ")
    }

    static func codeLine(_ rng: inout SeededRNG, serial: Int) -> String {
        "\(String(format: "%04d", serial))  \(code.randomElement(using: &rng)!)"
    }

    // MARK: 绘制

    struct Screen {
        var theme: Theme
        var title: String
        var sidebar: [String]
        var body: [String]
        var clock: String = "10:42"
        var cursorOn: Bool = false
    }

    static func context() -> CGContext {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: Codec.srgb,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        )!
        // 原点改到左上。
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        return ctx
    }

    /// 在左上原点的坐标系里画一行文字，返回这行文字的包围盒（像素，原点左上）。
    @discardableResult
    static func draw(_ text: String, at point: CGPoint, font name: String, size: CGFloat, gray: CGFloat, in ctx: CGContext) -> CGRect {
        let font = CTFontCreateWithName(name as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: gray, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        ctx.saveGState()
        // 文字需要正向的 y 轴：在基线处翻回去。
        ctx.translateBy(x: point.x, y: point.y + ascent)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        return CGRect(x: point.x, y: point.y, width: lineWidth, height: ascent + descent)
    }

    static func render(_ screen: Screen) -> SyntheticFrame {
        let ctx = context()
        let t = screen.theme
        let w = CGFloat(width), h = CGFloat(height)
        ctx.setFillColor(gray: t.background, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // 菜单栏、标题栏、侧栏。
        ctx.setFillColor(gray: t.panel, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: 24))
        ctx.fill(CGRect(x: 0, y: 24, width: w, height: 36))
        ctx.fill(CGRect(x: 0, y: 60, width: 240, height: h - 60))
        ctx.setFillColor(gray: t.dim, alpha: 0.5)
        ctx.fill(CGRect(x: 240, y: 60, width: 1, height: h - 60))
        var lines: [String] = []
        draw(screen.clock, at: CGPoint(x: w - 70, y: 4), font: "Helvetica Neue", size: 13, gray: t.text, in: ctx)
        lines.append(screen.clock)
        draw(screen.title, at: CGPoint(x: 260, y: 33), font: t.font, size: 14, gray: t.text, in: ctx)
        lines.append(screen.title)
        var y: CGFloat = 76
        for item in screen.sidebar where y < h - 24 {
            draw(item, at: CGPoint(x: 18, y: y), font: t.font, size: 12, gray: t.dim, in: ctx)
            lines.append(item)
            y += 26
        }
        y = 76
        var lastBox = CGRect.zero
        for line in screen.body where y < h - t.lineHeight {
            lastBox = draw(line, at: CGPoint(x: 264, y: y), font: t.font, size: t.size, gray: t.text, in: ctx)
            lines.append(line)
            y += t.lineHeight
        }
        if screen.cursorOn {
            ctx.setFillColor(gray: t.text, alpha: 1)
            ctx.fill(CGRect(x: lastBox.maxX + 2, y: lastBox.minY, width: 2, height: lastBox.height))
        }
        return SyntheticFrame(image: ctx.makeImage()!, lines: lines)
    }

    static func bodyCapacity(_ theme: Theme) -> Int { Int((CGFloat(height) - 76 - theme.lineHeight) / theme.lineHeight) }

    static func sidebarItems(_ rng: inout SeededRNG, chineseShare: Double) -> [String] {
        (0..<22).map { i in
            Double.random(in: 0..<1, using: &rng) < chineseShare
                ? "\(chinese.randomElement(using: &rng)!) \(i + 1)"
                : "\(words.randomElement(using: &rng)!.capitalized) \(i + 1)"
        }
    }

    // MARK: 序列

    static func sequence(_ kind: SyntheticKind, frames count: Int, seed: UInt64 = 20261127) -> [SyntheticFrame] {
        var rng = SeededRNG(seed: seed &+ UInt64(abs(kind.rawValue.hashValue % 1000)) &* 0)
        switch kind {
        case .staticExact:
            let screen = documentScreen(&rng, theme: light, serialBase: 0)
            let frame = render(screen)
            return Array(repeating: frame, count: count)

        case .staticCursor:
            var screen = documentScreen(&rng, theme: light, serialBase: 0)
            // 最后一行短一些，给光标留位置。
            screen.body = Array(screen.body.prefix(30))
            var cache: [String: SyntheticFrame] = [:]
            return (0..<count).map { i in
                screen.cursorOn = i % 2 == 0
                screen.clock = String(format: "10:%02d", 10 + i / 6)
                let key = "\(screen.cursorOn)-\(screen.clock)"
                if let f = cache[key] { return f }
                let f = render(screen)
                cache[key] = f
                return f
            }

        case .appendLines:
            let capacity = bodyCapacity(dark)
            let sidebar = sidebarItems(&rng, chineseShare: 0)
            var log: [String] = (0..<8).map { codeLine(&rng, serial: $0) }
            return (0..<count).map { i in
                log.append(codeLine(&rng, serial: 8 + i))
                let screen = Screen(theme: dark, title: "build — zsh — 148×52", sidebar: sidebar, body: Array(log.suffix(capacity)))
                return render(screen)
            }

        case .scroll:
            let capacity = bodyCapacity(paper)
            let sidebar = sidebarItems(&rng, chineseShare: 0.3)
            let document: [String] = (0..<(capacity + count * 3 + 4)).map { sentence(&rng, serial: $0, chineseShare: 0.35) }
            return (0..<count).map { i in
                let screen = Screen(theme: paper, title: "E4 notes — Draft 3", sidebar: sidebar, body: Array(document[(i * 3)..<(i * 3 + capacity)]))
                return render(screen)
            }

        case .windowSwitch:
            let screens: [Screen] = [
                documentScreen(&rng, theme: light, serialBase: 0),
                Screen(theme: dark, title: "server.log — tail", sidebar: sidebarItems(&rng, chineseShare: 0),
                       body: (0..<bodyCapacity(dark)).map { codeLine(&rng, serial: 500 + $0) }),
                documentScreen(&rng, theme: paper, serialBase: 1000),
                documentScreen(&rng, theme: slate, serialBase: 2000),
            ]
            let rendered = screens.map(render)
            var result: [SyntheticFrame] = []
            var current = 0
            while result.count < count {
                let dwell = Int.random(in: 3...15, using: &rng)
                for _ in 0..<dwell where result.count < count { result.append(rendered[current]) }
                current = (current + Int.random(in: 1...3, using: &rng)) % rendered.count
            }
            return result
        }
    }

    static func documentScreen(_ rng: inout SeededRNG, theme: Theme, serialBase: Int) -> Screen {
        let share = theme.font == "PingFang SC" ? 0.5 : 0.2
        return Screen(
            theme: theme, title: "Quarterly planning — 存储方案评估 \(serialBase)",
            sidebar: sidebarItems(&rng, chineseShare: share),
            body: (0..<bodyCapacity(theme)).map { sentence(&rng, serial: serialBase + $0, chineseShare: share) }
        )
    }
}
