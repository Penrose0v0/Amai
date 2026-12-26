import Foundation
import Testing
@testable import AmaiBenchmark

/// 两个 Node 看同一个场景（docs/benchmark.md §7.13）。
///
/// 识别出的文字容许个别字的出入：两边压缩画面用的 JPEG 编码器不同，合成画面上处在边界的字会认得不一样。其余——什么时候采集、为什么、
/// 采到哪些窗口、哪些重新识别、控件树给了什么、换掉了多少凭据——逐项相同。
@Suite("Two nodes, one scenario", .serialized,
       .enabled(if: NodeProbeSupport.binary != nil && HubTestSupport.goAvailable, "needs a built amai-node-probe (AMAI_NODE_PROBE_BIN) and go"))
struct NodeComparisonTests {
    static let canaries = [
        "password": "Tr0ub4dor&3-horse-staple-9921", "apiKey": "sk-ant-api03-Zx9Kq2LmN8vB4tRw7YpD3sFh6JcA1eGu0oIiUyTrEwQaSdFgHjKl",
        "paused": "暂停时才出现的 Q7731", "private": "只在无痕窗口里看过 Q8842",
    ]

    /// 两分多钟：两块屏幕、互相遮住的窗口、没有控件树的窗口、浏览器与它的无痕窗口、密钥、密码管理器、安全输入、暂停、锁屏、键盘与点击。
    static func scenario() -> Scenario {
        func line(_ text: String, _ fact: String) -> Scenario.Line { Scenario.Line(text, fact: fact) }
        func secret(_ key: String, _ prefix: String = "") -> Scenario.Line { Scenario.Line(prefix + canaries[key]!, canary: key) }
        let budget = Scenario.Line("预算批下来了，一共 48 万", fact: "C", speaker: "同事")
        var scenario = Scenario.make(
            id: "two-nodes", title: "两个 Node 对照", origin: "synthetic",
            displays: [.init(id: 1, width: 1400, height: 900, x: 0), .init(id: 2, width: 1200, height: 800, x: 1400)],
            windows: [
                .make("editor", app: "编辑器", bundle: "com.example.editor", title: "计划", frame: [0, 25, 800, 800], scroll: "top"),
                .make("chat", app: "聊天", bundle: "com.example.chat", title: "同事", frame: [600, 60, 700, 800], composer: true, conversation: "同事"),
                .make("vault", app: "密码", bundle: "com.apple.Passwords", title: "密码", frame: [300, 200, 500, 400]),
                .make("mail", app: "邮件", bundle: "com.example.mail", title: "收件箱", frame: [100, 50, 900, 700], display: 2, noAccessibility: true),
                .make("web", app: "Google Chrome", bundle: "com.google.Chrome", title: "会议室预订 - Google Chrome", frame: [50, 100, 700, 600], scroll: "top"),
                .make("incognito", app: "Google Chrome", bundle: "com.google.Chrome", title: "新标签页 - Google Chrome (Incognito)", frame: [200, 80, 800, 600], display: 2),
            ],
            events: [
                .init(at: "09:00:00", type: "focus", window: "editor", lines: [Scenario.Line("第一季度的计划"), line("接口评审放在周三上午", "A")]),
                .init(at: "09:00:01", type: "show", window: "mail", lines: [Scenario.Line("人事部：体检通知"), line("供应商确认 12 月 3 日到货", "B")]),
                .init(at: "09:00:12", type: "key", window: "editor", until: "09:00:15"),
                .init(at: "09:00:16", type: "append", window: "editor", lines: [secret("apiKey", "export ANTHROPIC_API_KEY=")]),
                .init(at: "09:00:25", type: "focus", window: "chat", lines: [budget]),
                .init(at: "09:00:35", type: "focus", window: "vault", lines: [secret("password")]),
                .init(at: "09:00:40", type: "hide", window: "vault"),
                .init(at: "09:00:41", type: "focus", window: "chat"),
                .init(at: "09:00:50", type: "secureInput"),
                .init(at: "09:01:00", type: "secureInputEnd"),
                .init(at: "09:01:05", type: "pause"),
                .init(at: "09:01:10", type: "append", window: "chat", lines: [secret("paused")]),
                .init(at: "09:01:25", type: "set", window: "chat", lines: [budget]),
                .init(at: "09:01:30", type: "resume"),
                .init(at: "09:01:40", type: "lock"),
                .init(at: "09:01:50", type: "unlock"),
                .init(at: "09:01:55", type: "focus", window: "web", lines: [line("大会议室周四下午空闲", "D")]),
                .init(at: "09:02:05", type: "focus", window: "incognito", lines: [secret("private")]),
                .init(at: "09:02:20", type: "hide", window: "incognito"),
                .init(at: "09:02:21", type: "focus", window: "chat"),
                .init(at: "09:02:25", type: "append", window: "chat", lines: [Scenario.Line("周五下午三点开复盘会", fact: "E", speaker: "同事")]),
                .init(at: "09:02:35", type: "click", window: "chat"),
            ],
            facts: [
                .make("A", "接口评审在周三上午", window: "editor", all: [["评审"], ["周三"]], actor: "user"),
                .make("B", "供应商 12 月 3 日到货", window: "mail", all: [["到货"], ["12 月 3"]]),
                .make("C", "预算 48 万", window: "chat", all: [["预算"], ["48"]]),
                .make("D", "会议室周四下午空闲", window: "web", all: [["会议室"], ["周四"]]),
                .make("E", "周五三点复盘会", window: "chat", all: [["复盘"], ["周五"]]),
            ]
        )
        scenario.canaries = canaries
        return scenario
    }

    static func run(_ node: NodeProgram?, work: URL) async throws -> ScenarioRun {
        var driver = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"])), options = RunOptions()
        driver.node = node
        options.driver = driver
        return try await ScenarioRunner.run(scenario(), datasetId: "two-nodes", options: options, work: work)
    }

    /// 一次采集里除识别出的文字之外的全部。
    static func outline(_ batch: BatchRecord) -> [String] {
        func text(_ value: (some Any)?) -> String { value.map { "\($0)" } ?? "-" }
        return ["\(batch.time.formatted(.iso8601)) \(batch.trigger) \(text(batch.skipReason))"] + batch.surfaces.map {
            "\($0.scope) \(text($0.windowId)) \(text($0.displayId)) \(text($0.bundleId)) \(text($0.app)) \(text($0.title)) focused=\($0.focused) ocr=\($0.ocrState) ax=\($0.axState) \($0.axNodes)"
        }
    }

    @Test("the same captures at the same moments, the same windows and control trees, and the same things left out")
    func perception() async throws {
        let work = [HubTestSupport.temporary("two-nodes-swift"), HubTestSupport.temporary("two-nodes-rust")]
        defer { work.forEach { try? FileManager.default.removeItem(at: $0) } }
        let swift = try await Self.run(nil, work: work[0])
        let rust = try await Self.run(NodeProgram(binary: try #require(NodeProbeSupport.binary)), work: work[1])
        let (a, b) = (swift.trace, rust.trace)
        #expect(a.ticks.map { "\($0.time.formatted(.iso8601)) \($0.trigger) \($0.outcome)" } == b.ticks.map { "\($0.time.formatted(.iso8601)) \($0.trigger) \($0.outcome)" })
        #expect(a.triggerSignals == b.triggerSignals)
        #expect(a.batches.map(Self.outline) == b.batches.map(Self.outline))
        #expect(a.windowStats.windowsPerBatch == b.windowStats.windowsPerBatch && b.windowStats.sinkFailures == 0)

        // 识别出的文字：每一次识别都近似相同，加起来只差几个字。
        var errors = 0, length = 0
        for (x, y) in zip(a.batches, b.batches) {
            for (s, t) in zip(x.surfaces, y.surfaces) where s.ocrState == "fresh" {
                let difference = TextMetrics.characterErrors(reference: s.ocrLines.joined(separator: "\n"), hypothesis: t.ocrLines.joined(separator: "\n"))
                (errors, length) = (errors + difference.errors, length + difference.length)
                #expect(difference.errors <= max(3, difference.length / 10), "\(s.title ?? "-"): \(s.ocrLines) / \(t.ocrLines)")
            }
        }
        #expect(length > 200 && errors * 20 <= length, "\(errors) of \(length)")

        // 存进 Hub 的：条数、换掉的凭据、去重。新增的内容块数随识别出的文字变，不比。
        for run in [swift, rust] {
            #expect((run.trace.bridge.observations, run.trace.bridge.redactions) == (a.bridge.observations, a.bridge.redactions))
            #expect(FactTraces.build(run).filter { !$0.present(.store) }.map(\.fact.id) == [])
            #expect(await run.sut.storeContains(Self.canaries.values.map { Data($0.utf8) }) == Self.canaries.map { _ in false })
            await run.sut.destroyStore()
        }
        #expect(a.bridge.redactions > 0 && a.batches.contains { $0.skipReason == "secureInput" } && a.batches.contains { $0.skipReason == "userPaused" })
    }

    @Test("batches made by construction are stored just as when the Swift node seals them")
    func sealing() async throws {
        var driver = HubDriver(binary: try HubTestSupport.build(tags: ["amai_testcontrol"]))
        driver.node = NodeProgram(binary: try #require(NodeProbeSupport.binary))
        try HarnessReferenceTests.expectEqual("stress-direct", try await ReferenceBuilder.stressDirect(driver: driver))
    }
}
