import AmaiBridge
import AmaiCore
import AmaiStore
import Foundation

/// 合成的一段专注工作（2026-10-20 14:00–16:00，东京时间）：同一个项目连续两小时，换了六件具体的事，用多个应用。
///
/// 用来检查时间线的粒度（2026-11-28：真实数据上一个项目的一下午只写成一两条活动）。
/// 现有的合成上午每一段都是不同的应用、不同的事，粒度粗细在那里看不出来。
/// 期望的切分是 `gold`：六段，每段是一件有明确对象的事；中间看一眼聊天（两分钟）不单独成段。全部是虚构内容。
enum SyntheticSession {
    static let timeZone = TimeZone(identifier: "Asia/Tokyo")!

    static var start: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 14))!
    }

    struct Scene: Sendable {
        let from: Int, to: Int
        let app: String, bundle: String, title: String
        let lines: @Sendable (Int) -> [String]
    }

    /// 期望的活动（分钟，相对 14:00）。
    static let gold: [(from: Int, to: Int, what: String)] = [
        (0, 30, "实现 billing.ts 的按比例计费"),
        (30, 45, "跑测试、修复按比例计费的失败用例"),
        (45, 60, "阅读 Stripe 按比例计费的 API 文档"),
        (60, 85, "写计费设计文档的按比例计费规则一节"),
        (85, 100, "审阅 PR #482（货币取整）"),
        (100, 120, "Orbit 周会"),
    ]

    static let scenes: [Scene] = [
        Scene(from: 0, to: 28, app: "Code", bundle: "com.microsoft.VSCode", title: "billing.ts — orbit") { minute in
            [
                "export function prorate(plan: Plan, from: Date, to: Date): Money {",
                "  const days = daysBetween(from, to)",
                "  // 按天计费：月中升级时只收剩余天数的差价",
                minute > 14 ? "  return plan.monthly.times(days).dividedBy(daysInMonth(from))" : "  // TODO: 处理跨月的情况",
                "src/billing/billing.ts  Ln \(40 + minute)",
            ]
        },
        Scene(from: 28, to: 30, app: "Slack", bundle: "com.tinyspeck.slackmacgap", title: "#orbit-dev") { _ in
            ["王芳：午饭有人一起吗", "陈晨：今天的构建有点慢"]
        },
        Scene(from: 30, to: 45, app: "Terminal", bundle: "com.apple.Terminal", title: "npm test — orbit") { minute in
            minute < 38
                ? ["$ npm test -- billing", "FAIL src/billing/billing.test.ts", "✕ prorates an upgrade in the middle of a month", "Expected: 1450  Received: 1500"]
                : ["$ npm test -- billing", "PASS src/billing/billing.test.ts", "Tests: 24 passed, 24 total", "✓ prorates an upgrade in the middle of a month"]
        },
        Scene(from: 45, to: 60, app: "Google Chrome", bundle: "com.google.Chrome", title: "Prorations | Stripe API Reference") { minute in
            ["Prorations", "Stripe calculates the prorated amount based on the time remaining in the billing period", "proration_behavior: create_prorations | none | always_invoice", "第 \(minute - 44) 节：proration_date 参数"]
        },
        Scene(from: 60, to: 85, app: "Code", bundle: "com.microsoft.VSCode", title: "billing-design.md — orbit") { minute in
            ["# Orbit 计费设计", "## 按比例计费规则", "- 升级立即生效，按剩余天数收差价", minute > 72 ? "- 降级在下个计费周期生效，不退款" : "- 降级：待定", "docs/billing-design.md"]
        },
        Scene(from: 85, to: 100, app: "Google Chrome", bundle: "com.google.Chrome", title: "Add currency rounding by liwei · Pull Request #482 · orbit/web") { _ in
            ["Add currency rounding #482", "liwei wants to merge 3 commits into main", "Files changed 4", "Review: 日元没有小数位，roundToMinorUnit 需要按币种处理"]
        },
        Scene(from: 100, to: 120, app: "Notes", bundle: "com.apple.Notes", title: "Orbit 周会 10/20") { minute in
            ["Orbit 周会 10/20", "参加：王芳、陈晨、李伟", "决定：计费改版 12 月 5 日上线", minute > 110 ? "待办：我负责在 11 月 15 日前写完计费设计文档" : "议题：按比例计费、货币取整"]
        },
    ]

    static func build(at directory: URL) async throws -> (captures: Int, observations: Int) {
        let store = try AmaiDatabase(directory: directory)
        let bridge = ObservationBridge(store: store, origin: "synthetic")
        var captures = 0
        for (index, scene) in scenes.enumerated() {
            for minute in scene.from..<scene.to {
                let lines = scene.lines(minute).enumerated().map { line, text in
                    OCRLine(text: text, confidence: 0.95, box: OCRBox(x: 0.05, y: 0.08 + Double(line) * 0.06, width: 0.8, height: 0.04))
                }
                let surface = CapturedSurface(
                    id: UUID(), scope: .window, displayId: 1, windowId: UInt32(index + 10),
                    appName: scene.app, bundleId: scene.bundle, windowTitle: scene.title, isFocused: true,
                    text: .fresh(OCRResult(lines: lines))
                )
                try await bridge.ingest(CaptureBatch(
                    id: UUID(), wallTime: start.addingTimeInterval(Double(minute) * 60), monoTime: UInt64(minute) * 60_000_000_000 + 1,
                    trigger: CaptureTrigger(.click), idleSeconds: 3, skipReason: nil, surfaces: [surface]
                ))
                captures += 1
            }
        }
        try Data("synthetic data written by amai-agent synth\n".utf8).write(to: directory.appendingPathComponent(SyntheticMorning.marker))
        return (captures, try await store.statistics().observations)
    }
}
