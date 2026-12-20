import AmaiCore
import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
@testable import AmaiPerception

/// 按画面内容"识别"的假识别器：画面里还看得到"秘密"色块就报出秘密文字。
/// 用它断言：被排除窗口的画面只要进了任何一条出口（屏幕文字、最近状态），文字里就会出现 `secretText`。
final class SecretSpottingRecognizer: TextRecognizer, @unchecked Sendable {
    static let secretText = "SECRET-CONTENT"
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var calls: Int { count.withLock { $0 } }

    func recognize(jpeg: Data) async throws -> OCRResult {
        count.withLock { $0 += 1 }
        var lines = [OCRLine(text: "public text", confidence: 0.9)]
        if LiveWindowScene.showsSecret(jpeg) { lines.append(OCRLine(text: Self.secretText, confidence: 0.9)) }
        return OCRResult(lines: lines)
    }
}

/// 合成的一屏：主屏 1000×800，左边是前台应用的窗口，右边是另一个应用的窗口。截图与显示器一比一。
enum LiveWindowScene {
    typealias Color = WindowCanvas.Color

    static let frontFrame = CGRect(x: 0, y: 0, width: 600, height: 800)
    static let otherFrame = CGRect(x: 650, y: 100, width: 300, height: 300)
    static let frontId: UInt32 = 21
    static let otherId: UInt32 = 22
    /// 系统里不存在的进程号：测试里的"应用"不会碰到真实进程。
    static let frontPid: pid_t = 4_000_001
    static let otherPid: pid_t = 4_000_002

    static func front(bundle: String = "com.example.editor", name: String = "Editor", title: String?, ownerKnown: Bool = true) -> RawWindow {
        RawWindow(
            windowId: frontId, pid: frontPid, isOwnerKnown: ownerKnown, bundleId: bundle, appName: name, title: title,
            frame: frontFrame
        )
    }

    static func other(bundle: String = "com.example.vault", name: String = "Vault", title: String? = "Vault", frame: CGRect = otherFrame) -> RawWindow {
        RawWindow(windowId: otherId, pid: otherPid, bundleId: bundle, appName: name, title: title, frame: frame)
    }

    /// 整屏画面：两个窗口各一种颜色。`.secret` 表示这个窗口里是不该被读到的内容。
    static func screen(front: Color, other: Color? = nil, otherFrame: CGRect = otherFrame) -> CGImage {
        var fills = [(frontFrame, front)]
        if let other { fills.append((otherFrame, other)) }
        return WindowCanvas.image(width: 1000, height: 800, fills: fills)
    }

    /// 单独截下来的一个窗口。
    static func window(_ color: Color) -> CGImage {
        WindowCanvas.image(width: 600, height: 800, fills: [(CGRect(x: 0, y: 0, width: 600, height: 800), color)])
    }

    static func decode(_ jpeg: Data) -> CGImage {
        CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(jpeg as CFData, nil)!, 0, nil)!
    }

    /// JPEG 有损：按范围比较而不是逐值相等。
    static func isSecret(_ c: Color) -> Bool { c.r > 200 && c.g > 190 && c.b < 100 }
    static func isBlack(_ c: Color) -> Bool { c.r < 40 && c.g < 40 && c.b < 40 }
    static func isRed(_ c: Color) -> Bool { c.r > 170 && c.g < 90 && c.b < 90 }

    static func showsSecret(_ jpeg: Data) -> Bool {
        let image = decode(jpeg)
        let pixels = WindowCanvas.pixels(image)
        for y in stride(from: 5, to: image.height, by: 10) {
            for x in stride(from: 5, to: image.width, by: 10) where isSecret(WindowCanvas.color(pixels, width: image.width, x, y)) {
                return true
            }
        }
        return false
    }

    /// `rect`（屏幕坐标，与像素一比一）内部的采样点是否全部满足 `predicate`。
    static func all(_ jpeg: Data, in rect: CGRect, _ predicate: (Color) -> Bool) -> Bool {
        let image = decode(jpeg)
        let pixels = WindowCanvas.pixels(image)
        let inner = rect.insetBy(dx: 12, dy: 12)
        for y in stride(from: Int(inner.minY), to: Int(inner.maxY), by: 16) {
            for x in stride(from: Int(inner.minX), to: Int(inner.maxX), by: 16)
            where !predicate(WindowCanvas.color(pixels, width: image.width, x, y)) {
                return false
            }
        }
        return true
    }
}

@Suite("Live context reader: window-level exclusion")
struct LiveContextWindowPrivacyTests {
    typealias Scene = LiveWindowScene

    struct Harness {
        let reader: LiveContextReader
        let screens: FakeScreenSource
        let windows = FakeWindowSource()
        let frontmost = FakeFrontmost()
        let secure = FakeSecureInput()
        let ocr = SecretSpottingRecognizer()
        let focus = FakeFocus()
        let copier = FakeCopier()
        let clock = FakeClock()
        let list: ScriptedWindowList
        let app: FrontmostApp

        /// - Parameters:
        ///   - onScreen: 窗口清单，从前到后；第一个是前台应用的窗口。
        ///   - screen: 整屏截图源返回的画面（未涂黑，相当于系统给的原图）。
        ///   - window: 单独截前台窗口时截图源返回的画面。
        init(
            onScreen: [RawWindow], privacy: WindowPrivacyPolicy, screen: CGImage, window: CGImage,
            exclusions: ExclusionListPolicy = ExclusionListPolicy(excludedBundleIds: [])
        ) {
            let front = onScreen[0]
            app = FrontmostApp(name: front.appName, bundleId: front.bundleId, pid: front.pid)
            frontmost.app = app
            focus.title = front.title
            focus.selected = TextSelection(text: "selected in the front window", pid: front.pid)
            screens = FakeScreenSource(image: screen)
            windows.image = window
            list = ScriptedWindowList(onScreen)
            reader = LiveContextReader(dependencies: .init(
                screens: screens, windows: windows, target: frontmost, secureInput: secure,
                policy: exclusions, windowList: list, windowPrivacy: privacy,
                ocr: ocr, focus: focus, copier: copier, clock: clock
            ))
        }

        /// 应用切换后的那次记录（`recordAfterSwitch`，等画面稳定 1.5 秒后现截整屏）写进最近状态。
        func recentStatesAfterSwitch() async -> [RecentTextState] {
            await reader.setBackgroundActive(true)
            await reader.appDidActivate(app)
            for _ in 0..<80 {
                try? await Task.sleep(for: .milliseconds(100))
                let states = await reader.recentStates()
                if !states.isEmpty { return states }
            }
            return []
        }
    }

    /// 前台窗口被排除时，四条出口都不出现它的内容；窗口截图源、整屏截图源、识别器都没有被调用（没有退回整屏）。
    private func expectFrontWindowBlocked(_ h: Harness, reason: String = "excludedWindow") async {
        await #expect(throws: LiveContextError.blocked(reason: reason)) {
            try await h.reader.screen(.focusedWindow, maxAge: 2, maxHeight: 1080)
        }
        await #expect(throws: LiveContextError.blocked(reason: reason)) {
            try await h.reader.screenText(.focusedWindow, maxAge: 2)
        }
        #expect(h.windows.calls == 0, "the excluded window must not be captured")
        #expect(h.screens.calls == 0, "no fallback to a display capture")
        #expect(h.ocr.calls == 0)

        // 标题与选区：被排除窗口的一概不返回；打开聊天面板前的菜单复制也不做。
        let focus = await h.reader.focus()
        #expect(focus.windowTitle == nil && focus.selectedText == nil && focus.appName == nil)
        h.focus.read = .unknown
        let opening = await h.reader.focusForChatOpening()
        #expect(opening.windowTitle == nil && opening.selectedText == nil)
        #expect(h.copier.calls.isEmpty)
        h.focus.read = nil
    }

    // MARK: - (a) 无痕窗口

    @Test("(a) a private-browsing front window: no image, text, title or recent state leaves the reader")
    func privateBrowsingFrontWindow() async throws {
        let title = "Bank statement — Private Browsing"
        let h = Harness(
            onScreen: [Scene.front(bundle: "com.apple.Safari", name: "Safari", title: title)],
            privacy: WindowPrivacyPolicy(excludedBundleIds: []),
            screen: Scene.screen(front: .secret), window: Scene.window(.secret)
        )
        await expectFrontWindowBlocked(h)

        // 整屏读取：这个窗口在画面上是黑的，文字里没有它。
        let desktop = try await h.reader.screen(.desktop, maxAge: 0, maxHeight: 1080)
        #expect(Scene.all(desktop.jpeg, in: Scene.frontFrame, Scene.isBlack))
        #expect(!Scene.showsSecret(desktop.jpeg))
        let text = try await h.reader.screenText(.desktop, maxAge: 0)
        #expect(!text.contains(SecretSpottingRecognizer.secretText) && text.contains("public text"))

        // 最近状态：切换应用后的记录是涂黑之后的画面，不带窗口标题。
        let states = await h.recentStatesAfterSwitch()
        #expect(states.count == 1)
        #expect(states.allSatisfy { !$0.text.contains(SecretSpottingRecognizer.secretText) && $0.windowTitle == nil })
    }

    // MARK: - (b) 标题规则

    @Test("(b) a front window matching a title rule: blocked, and its title never reaches focus or recent states")
    func titleRuleFrontWindow() async throws {
        let h = Harness(
            onScreen: [Scene.front(title: "Payroll 2026.xlsx")],
            privacy: WindowPrivacyPolicy(
                excludedBundleIds: [], rules: [WindowPrivacyRule(bundleId: "com.example.editor", titleContains: "payroll")]
            ),
            screen: Scene.screen(front: .secret), window: Scene.window(.secret)
        )
        await expectFrontWindowBlocked(h)

        // 后台采集交来的画面（已涂黑）进最近状态时，标题同样过判定。
        await h.reader.setBackgroundActive(true)
        await h.reader.didCapture(
            ScreenCapture(frames: [CapturedFrame(image: Scene.screen(front: .black), displayId: 1)], focusDisplayId: 1),
            fingerprints: [:], frontmost: h.app, at: h.clock.now()
        )
        let states = await h.reader.recentStates()
        #expect(states.count == 1 && states[0].windowTitle == nil)
        #expect(!states[0].text.contains(SecretSpottingRecognizer.secretText))
    }

    @Test("a front window whose owner cannot be resolved is blocked (fail-closed)")
    func undeterminedFrontWindow() async {
        let h = Harness(
            onScreen: [Scene.front(title: "Notes", ownerKnown: false)],
            privacy: WindowPrivacyPolicy(excludedBundleIds: []),
            screen: Scene.screen(front: .secret), window: Scene.window(.secret)
        )
        await expectFrontWindowBlocked(h)
    }

    // MARK: - (c) 被排除应用的非前台窗口

    @Test("(c) a background window of an excluded app is blacked out in display reads, the cached frame and recent states")
    func excludedAppWindowBehind() async throws {
        // 按应用名排除：截图源只认 bundle id，抠不掉它，只能靠窗口清单涂黑。
        let exclusions = ExclusionListPolicy(excludedBundleIds: [], excludedAppNames: ["Vault"])
        let h = Harness(
            onScreen: [Scene.front(title: "Report.md"), Scene.other()],
            privacy: WindowPrivacyPolicy(exclusions: exclusions),
            screen: Scene.screen(front: .red, other: .secret), window: Scene.window(.red),
            exclusions: exclusions
        )

        let fresh = try await h.reader.screen(.desktop, maxAge: 2, maxHeight: 1080)
        #expect(!fresh.reusedBackgroundFrame && h.screens.calls == 1)
        #expect(Scene.all(fresh.jpeg, in: Scene.otherFrame, Scene.isBlack))
        #expect(Scene.all(fresh.jpeg, in: Scene.frontFrame, Scene.isRed), "the allowed window is untouched")

        // 现截的那一帧留在内存里被复用：复用的也是涂黑之后的。
        let reused = try await h.reader.screen(.desktop, maxAge: 2, maxHeight: 1080)
        #expect(reused.reusedBackgroundFrame && h.screens.calls == 1)
        #expect(Scene.all(reused.jpeg, in: Scene.otherFrame, Scene.isBlack))

        let text = try await h.reader.screenText(.desktop, maxAge: 2)
        #expect(h.ocr.calls == 1 && !text.contains(SecretSpottingRecognizer.secretText))

        // 前台窗口没有被排除：照常单独截它，标题照常返回。
        let window = try await h.reader.screen(.focusedWindow, maxAge: 2, maxHeight: 1080)
        #expect(window.scope == .focusedWindow && h.windows.lastWindowId == Scene.frontId)
        let focus = await h.reader.focus()
        #expect(focus.windowTitle == "Report.md" && focus.selectedText == "selected in the front window")

        let states = await h.recentStatesAfterSwitch()
        #expect(states.count == 1 && states[0].windowTitle == "Report.md")
        #expect(!states[0].text.contains(SecretSpottingRecognizer.secretText))
    }

    @Test("an excluded window that appears or moves while the screenshot is taken is blacked out too")
    func excludedWindowAppearsDuringCapture() async throws {
        let exclusions = ExclusionListPolicy(excludedBundleIds: [], excludedAppNames: ["Vault"])
        let h = Harness(
            onScreen: [Scene.front(title: "Report.md")],
            privacy: WindowPrivacyPolicy(exclusions: exclusions),
            screen: Scene.screen(front: .red, other: .secret), window: Scene.window(.red),
            exclusions: exclusions
        )
        // 截图之前的清单里没有它，截图之后的清单里有。
        let before = WindowListSnapshot(windows: [Scene.front(title: "Report.md")], displays: [WindowFixtures.main])
        let after = WindowListSnapshot(
            windows: [Scene.front(title: "Report.md"), Scene.other()], displays: [WindowFixtures.main]
        )
        h.list.queue([.success(before), .success(after)])
        let image = try await h.reader.screen(.desktop, maxAge: 0, maxHeight: 1080)
        #expect(Scene.all(image.jpeg, in: Scene.otherFrame, Scene.isBlack))
    }

    @Test("a front window that becomes excluded while it is being captured is not returned")
    func frontWindowBecomesExcludedDuringCapture() async {
        let h = Harness(
            onScreen: [Scene.front(title: "Report.md")],
            privacy: WindowPrivacyPolicy(
                excludedBundleIds: [], rules: [WindowPrivacyRule(bundleId: nil, titleContains: "payroll")]
            ),
            screen: Scene.screen(front: .secret), window: Scene.window(.secret)
        )
        let list = h.list
        h.windows.duringCapture = { list.set([Scene.front(title: "Payroll 2026.xlsx")]) }
        await #expect(throws: LiveContextError.blocked(reason: "excludedWindow")) {
            try await h.reader.screenText(.focusedWindow, maxAge: 2)
        }
        #expect(h.windows.calls == 1 && h.screens.calls == 0 && h.ocr.calls == 0)
    }

    // MARK: - (d) 窗口清单读不到

    @Test("(d) fail-closed: without a window list nothing is captured and no image, text or title is returned")
    func windowListUnavailable() async throws {
        let h = Harness(
            onScreen: [Scene.front(title: "Report.md"), Scene.other()],
            privacy: WindowPrivacyPolicy(excludedBundleIds: []),
            screen: Scene.screen(front: .secret, other: .secret), window: Scene.window(.secret)
        )
        h.list.fail()
        for scope in [ScreenScope.desktop, .focusedWindow] {
            await #expect(throws: LiveContextError.blocked(reason: "policyUnavailable")) {
                try await h.reader.screen(scope, maxAge: 2, maxHeight: 1080)
            }
            await #expect(throws: LiveContextError.blocked(reason: "policyUnavailable")) {
                try await h.reader.screenText(scope, maxAge: 2)
            }
        }
        #expect(h.screens.calls == 0 && h.windows.calls == 0 && h.ocr.calls == 0)

        let focus = await h.reader.focus()
        #expect(focus.windowTitle == nil && focus.selectedText == nil)

        // 最近状态：后台交来的画面照常记录，但标题判定不了，不带。
        await h.reader.setBackgroundActive(true)
        await h.reader.didCapture(
            ScreenCapture(frames: [CapturedFrame(image: Scene.screen(front: .red), displayId: 1)], focusDisplayId: 1),
            fingerprints: [:], frontmost: h.app, at: h.clock.now()
        )
        #expect(await h.reader.recentStates().map(\.windowTitle) == [nil])
        await h.reader.forget()

        // 截图之后那一次读不到：截到的画面丢弃，也不留在内存里给下一次复用。
        let ok = WindowListSnapshot(
            windows: [Scene.front(title: "Report.md"), Scene.other()], displays: [WindowFixtures.main]
        )
        h.list.set(ok.windows)
        h.list.queue([.success(ok), .failure(.unavailable)])
        await #expect(throws: LiveContextError.blocked(reason: "policyUnavailable")) {
            try await h.reader.screen(.desktop, maxAge: 10, maxHeight: 1080)
        }
        #expect(h.screens.calls == 1)
        _ = try await h.reader.screen(.desktop, maxAge: 10, maxHeight: 1080)
        #expect(h.screens.calls == 2, "the discarded frame was not cached")

        // 单独截窗口的路径同样：截图之后读不到清单就不返回，也不退回整屏。
        h.list.queue([.success(ok), .failure(.unavailable)])
        await #expect(throws: LiveContextError.blocked(reason: "policyUnavailable")) {
            try await h.reader.screen(.focusedWindow, maxAge: 0, maxHeight: 1080)
        }
        #expect(h.windows.calls == 1 && h.screens.calls == 2)
    }

    @Test("fail-closed: a display the window list does not cover cannot be confirmed masked, so nothing is returned")
    func displayMissingFromWindowList() async {
        let exclusions = ExclusionListPolicy(excludedBundleIds: [], excludedAppNames: ["Vault"])
        let h = Harness(
            onScreen: [Scene.front(title: "Report.md"), Scene.other()],
            privacy: WindowPrivacyPolicy(exclusions: exclusions),
            screen: Scene.screen(front: .red, other: .secret), window: Scene.window(.red),
            exclusions: exclusions
        )
        // 截图源给的是显示器 7，窗口清单里只有显示器 1。
        h.screens.set(displays: [7: Scene.screen(front: .red, other: .secret)], focus: 7)
        await #expect(throws: LiveContextError.unavailable("redaction")) {
            try await h.reader.screenText(.desktop, maxAge: 0)
        }
        #expect(h.ocr.calls == 0)
    }

    @Test("changing the window rules drops the cached frame and recent states captured under the old rules")
    func rulesChange() async throws {
        let h = Harness(
            onScreen: [Scene.front(title: "Report.md"), Scene.other()],
            privacy: WindowPrivacyPolicy(excludedBundleIds: []),
            screen: Scene.screen(front: .red, other: .secret), window: Scene.window(.red)
        )
        await h.reader.setBackgroundActive(true)
        await h.reader.didCapture(
            ScreenCapture(frames: [CapturedFrame(image: Scene.screen(front: .red, other: .secret), displayId: 1)], focusDisplayId: 1),
            fingerprints: [:], frontmost: h.app, at: h.clock.now()
        )
        await h.reader.updateWindowPrivacy(WindowPrivacyPolicy(
            excludedBundleIds: [], rules: [WindowPrivacyRule(bundleId: "com.example.vault", titleContains: "")]
        ))
        #expect(await h.reader.recentStates().isEmpty)
        let image = try await h.reader.screen(.desktop, maxAge: 10, maxHeight: 1080)
        #expect(!image.reusedBackgroundFrame && h.screens.calls == 1)
        #expect(Scene.all(image.jpeg, in: Scene.otherFrame, Scene.isBlack))
    }

    // MARK: - 回归：没有规则命中

    @Test("regression: with no rule matching, reads return the same image, text, title and recent states as before")
    func nothingExcluded() async throws {
        let raw = Scene.screen(front: .red, other: .secret)
        let h = Harness(
            onScreen: [Scene.front(title: "Report.md"), Scene.other()],
            // 有规则，但都不命中屏幕上的窗口。
            privacy: WindowPrivacyPolicy(
                excludedBundleIds: ["com.1password.1password"],
                rules: [WindowPrivacyRule(bundleId: "com.example.editor", titleContains: "payroll")]
            ),
            screen: raw, window: Scene.window(.red)
        )

        // 整屏：画面原样（与直接编码原图逐字节相同），两个窗口都在。
        let desktop = try await h.reader.screen(.desktop, maxAge: 2, maxHeight: 1080)
        #expect(desktop.jpeg == (try JPEGEncoder.encode(raw, quality: 0.8)))
        #expect(desktop.scope == .desktop && !desktop.reusedBackgroundFrame && h.screens.calls == 1)
        #expect(h.screens.lastPid == Scene.frontPid && h.screens.lastExcluded.isEmpty)
        #expect(h.list.calls == 2, "a display capture reads the window list before and after the screenshot")
        let reused = try await h.reader.screen(.desktop, maxAge: 2, maxHeight: 1080)
        #expect(reused.reusedBackgroundFrame && reused.jpeg == desktop.jpeg && h.screens.calls == 1)
        #expect(h.list.calls == 2, "reusing the cached frame reads no window list")
        let text = try await h.reader.screenText(.desktop, maxAge: 2)
        #expect(text.contains(SecretSpottingRecognizer.secretText), "nothing is masked when nothing is excluded")

        // 前台窗口：单独截，截的是清单里前台应用最靠前的那个窗口。
        let window = try await h.reader.screen(.focusedWindow, maxAge: 2, maxHeight: 1080)
        #expect(window.scope == .focusedWindow && h.windows.calls == 1 && h.windows.lastWindowId == Scene.frontId)
        #expect(window.jpeg == (try JPEGEncoder.encode(Scene.window(.red), quality: 0.8)))
        #expect(h.list.calls == 4, "a window capture reads the window list before and after the screenshot")

        // 前台应用没有可以单独截的窗口时退回整屏（原有行为）。
        h.windows.image = nil
        let fallback = try await h.reader.screen(.focusedWindow, maxAge: 2, maxHeight: 1080)
        #expect(fallback.scope == .desktop && fallback.reusedBackgroundFrame)

        // 焦点：应用、标题、选区。
        let calls = h.list.calls
        let focus = await h.reader.focus()
        #expect(focus.appName == "Editor" && focus.windowTitle == "Report.md")
        #expect(focus.selectedText == "selected in the front window")
        #expect(h.list.calls == calls + 1, "a focus read reads the window list once")

        // 最近状态：带标题，文字来自未涂黑的画面。
        await h.reader.forget()
        let states = await h.recentStatesAfterSwitch()
        #expect(states.count == 1 && states[0].appName == "Editor" && states[0].windowTitle == "Report.md")
        #expect(states[0].text.contains(SecretSpottingRecognizer.secretText))
    }
}
