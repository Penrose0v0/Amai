import AmaiCore
@testable import AmaiDeviceControl
import AmaiPerception
import AmaiProtocol
import CoreGraphics
import Foundation
import os
import Testing

/// 假的屏幕：一台 2000×1000 点的显示器，几个窗口。测试里改 `state` 就等于屏幕变了。
final class FakeScreen: @unchecked Sendable, LiveContextReading, WindowListSource, TextRecognizer, SecureInputDetector, InputPosting {
    struct State {
        var windows: [RawWindow]
        var displays = [DisplayGeometry(displayId: 7, bounds: CGRect(x: -2000, y: 100, width: 2000, height: 1000))]
        var front: FrontmostApp? = FrontmostApp(name: "Notes", bundleId: "com.apple.Notes", pid: 10)
        var focus = FocusSnapshot(appName: "Notes", bundleId: "com.apple.Notes", pid: 10, windowTitle: "Plan", accessibilityGranted: true)
        var lines: [String] = []
        var blocked: LiveContextError?
        var secureInput = false
        var locked = false
        var keyboardYields = true
        var privacy = WindowPrivacyPolicy(excludedBundleIds: ["com.secret.app"])
        /// 打字打到第几步时前台换掉。
        var switchesAfterSteps: Int?
        var posted: [String] = []
        var keyExists = true
    }

    static let own: pid_t = 99
    static func window(_ id: UInt32, _ pid: pid_t, _ bundle: String?, _ frame: CGRect, layer: Int = 0, alpha: Double = 1, title: String = "") -> RawWindow {
        RawWindow(windowId: id, pid: pid, isOwnerKnown: bundle != nil, bundleId: bundle, appName: bundle, title: title, frame: frame, layer: layer, alpha: alpha)
    }

    private let lock: OSAllocatedUnfairLock<State>
    let width: Int
    let height: Int

    init(width: Int = 2000, height: Int = 1000) {
        (self.width, self.height) = (width, height)
        lock = OSAllocatedUnfairLock(uncheckedState: State(windows: [
            // Amai 自己的面板在最上面，盖着 Notes 的一部分。
            Self.window(1, Self.own, "com.amai.app", CGRect(x: -1900, y: 200, width: 300, height: 300), layer: 3),
            Self.window(2, 10, "com.apple.Notes", CGRect(x: -2000, y: 130, width: 1000, height: 900)),
            Self.window(3, 11, "com.apple.Safari", CGRect(x: -1500, y: 130, width: 1500, height: 900)),
            Self.window(4, 12, "com.apple.Terminal", CGRect(x: -300, y: 1030, width: 200, height: 60)),
        ]))
    }

    var state: State {
        get { lock.withLockUnchecked { $0 } }
        set { lock.withLockUnchecked { $0 = newValue } }
    }

    func change(_ body: (inout State) -> Void) { lock.withLockUnchecked { body(&$0) } }

    // LiveContextReading
    func focus() async -> FocusSnapshot { state.focus }
    func screen(_ scope: ScreenScope, maxAge: TimeInterval, maxHeight: Int) async throws -> ScreenImage {
        if let blocked = state.blocked { throw blocked }
        #expect(scope == .desktop && maxAge == 0)
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(gray: 0.9, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ScreenImage(
            jpeg: ImageCodec.jpeg(context.makeImage()!)!, perceptualHash: 0, scope: scope, capturedAt: Date(), reusedBackgroundFrame: false,
            displayId: state.displays.first?.displayId
        )
    }
    func screenText(_ scope: ScreenScope, maxAge: TimeInterval) async throws -> String { "" }
    func recentStates() async -> [RecentTextState] { [] }

    func snapshot() throws -> WindowListSnapshot {
        let state = state
        guard !state.displays.isEmpty else { throw WindowListError.noDisplay }
        return WindowListSnapshot(windows: state.windows, displays: state.displays)
    }

    func recognize(jpeg: Data) async throws -> OCRResult {
        OCRResult(lines: state.lines.map { OCRLine(text: $0, confidence: 1, box: OCRBox(x: 0.1, y: 0.1, width: 0.2, height: 0.1)) })
    }

    func isSecureInputActive() -> Bool { state.secureInput }

    // InputPosting
    func click(at point: CGPoint, right: Bool, count: Int) async { change { $0.posted.append("\(right ? "right" : "left")×\(count) at \(Int(point.x)),\(Int(point.y))") } }
    func scroll(at point: CGPoint, x: Int32, y: Int32) async { change { $0.posted.append("scroll \(x),\(y) at \(Int(point.x)),\(Int(point.y))") } }
    func type(_ steps: [TypingStep], while mayContinue: @Sendable () async -> Bool) async -> Bool {
        for (index, step) in steps.enumerated() {
            if state.switchesAfterSteps == index { change { $0.front = FrontmostApp(name: "Safari", bundleId: "com.apple.Safari", pid: 11) } }
            guard await mayContinue() else { return false }
            change { $0.posted.append("\(step)") }
        }
        return true
    }
    func press(_ stroke: KeyStroke) async -> Bool {
        guard state.keyExists else { return false }
        change { $0.posted.append("press \(stroke.key)") }
        return true
    }
}

@MainActor
final class FakeOwnWindows: OwnWindowsYielding {
    let screen: FakeScreen
    init(_ screen: FakeScreen) { self.screen = screen }
    func setMouseTransparent(_ transparent: Bool) { screen.change { $0.posted.append(transparent ? "make way" : "come back") } }
    func yieldKeyboard() async -> Bool { screen.state.keyboardYields }
}

@Suite("the desktop: screenshots and input")
struct DesktopTests {
    let screen = FakeScreen()
    let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)

    private func desktop() async -> Desktop {
        let (screen, clock) = (screen, clock)
        return Desktop(.init(
            live: screen, privacy: { screen.state.privacy }, windows: screen, recognizer: screen, secureInput: screen, input: screen,
            ownWindows: await FakeOwnWindows(screen), front: { screen.state.front }, isLocked: { screen.state.locked }, ownPid: FakeScreen.own,
            settle: .zero, now: { clock.withLock { $0 } }
        ))
    }

    private func input(_ screenshot: String, _ make: (inout Amai_V1_InputAction) -> Void) -> Amai_V1_InputAction {
        var out = Amai_V1_InputAction()
        out.screenshotID = screenshot
        make(&out)
        return out
    }

    private func click(_ screenshot: String, _ x: Int32, _ y: Int32, count: Int32 = 1, right: Bool = false) -> Amai_V1_InputAction {
        input(screenshot) { action in
            action.click = .with { $0.x = x; $0.y = y; $0.count = count; $0.button = right ? .right : .left }
        }
    }

    private func type(_ screenshot: String, _ text: String) -> Amai_V1_InputAction { input(screenshot) { $0.type = .with { $0.text = text } } }
    private func key(_ screenshot: String, _ keys: String) -> Amai_V1_InputAction { input(screenshot) { $0.key = .with { $0.keys = keys } } }

    /// 期待它被拒绝，而且什么都没有输入。
    private func refused(
        _ desktop: Desktop, _ action: Amai_V1_InputAction, _ reason: Amai_V1_DeviceFailureReason, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let before = screen.state.posted
        do {
            _ = try await desktop.perform(action)
            Issue.record("it was not refused", sourceLocation: sourceLocation)
        } catch {
            #expect((error as? OperationFailure)?.reason == reason, "\(error)", sourceLocation: sourceLocation)
        }
        #expect(screen.state.posted == before, sourceLocation: sourceLocation)
    }

    @Test("a screenshot is scaled to what models see, and positions map back to the screen")
    func mapping() async throws {
        let desktop = await desktop()
        let shot = try await desktop.screenshot()
        #expect(shot.width == 1516 && shot.height == 758 && !shot.id.isEmpty && shot.appName == "Notes" && shot.windowTitle == "Plan")
        let image = try #require(ImageCodec.decode(shot.jpeg))
        #expect(image.width == 1516 && image.height == 758)

        // 显示器在主屏的左边，坐标是负的；Notes 在这个位置，Amai 的面板虽然盖着它，但会让开。
        let after = try await desktop.perform(click(shot.id, 0, 100))
        _ = try await desktop.perform(click(after.id, 758, 379, count: 2))
        _ = try await desktop.perform(click(after.id, 758, 379, count: 9, right: true))
        _ = try await desktop.perform(input(after.id) { $0.scroll = .with { $0.x = 1515; $0.y = 757; $0.deltaY = 5; $0.deltaX = -2 } })
        #expect(screen.state.posted == [
            "make way", "left×1 at -1999,232", "come back", "make way", "left×2 at -999,600", "come back",
            "make way", "right×3 at -999,600", "come back", "make way", "scroll -2,5 at 0,1099", "come back",
        ])
        #expect(after.id != shot.id)
        await refused(desktop, click(after.id, 1516, 0), .unspecified)
        await refused(desktop, click(after.id, -1, 0), .unspecified)
    }

    @Test("small screens are sent as they are")
    func notScaled() throws {
        let context = CGContext(
            data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let jpeg = try #require(ImageCodec.jpeg(context.makeImage()!))
        let same = try #require(Desktop.fitted(jpeg))
        #expect(same.jpeg == jpeg && same.width == 1200 && same.height == 800)
        let long = try #require(Desktop.fitted(jpeg, edge: 600))
        #expect(long.width == 600 && long.height == 400)
    }

    @Test("a position is refused when the window there changed since the screenshot")
    func staleClicks() async throws {
        let desktop = await desktop()
        let shot = try await desktop.screenshot()
        let action = click(shot.id, 1200, 400)
        let original = screen.state.windows

        screen.change { $0.windows.insert(FakeScreen.window(20, 13, "com.apple.mail", CGRect(x: -600, y: 300, width: 500, height: 500)), at: 1) }
        await refused(desktop, action, .staleScreenshot)
        // 换到下面、被挡住的窗口不影响。
        screen.change { $0.windows = original + [FakeScreen.window(20, 13, "com.apple.mail", CGRect(x: -600, y: 300, width: 500, height: 500))] }
        _ = try await desktop.perform(action)
        // 盖着一层菜单时，那一层也要一样。
        screen.change { $0.windows = [FakeScreen.window(21, 11, "com.apple.Safari", CGRect(x: -600, y: 400, width: 300, height: 300), layer: 101)] + original }
        await refused(desktop, action, .staleScreenshot)
        screen.change { $0.windows = original; $0.windows[2].frame.origin.x += 40 }
        await refused(desktop, action, .staleScreenshot)
        screen.change { $0.windows = original; $0.displays = [DisplayGeometry(displayId: 7, bounds: CGRect(x: 0, y: 0, width: 2000, height: 1000))] }
        await refused(desktop, action, .staleScreenshot)
    }

    @Test("a transparent layer over everything does not hide what changed below it")
    func overlay() async throws {
        let desktop = await desktop()
        screen.change { $0.windows.insert(FakeScreen.window(30, 14, "com.example.overlay", CGRect(x: -2000, y: 100, width: 2000, height: 1000), layer: 25), at: 0) }
        let shot = try await desktop.screenshot()
        _ = try await desktop.perform(click(shot.id, 1200, 400))
        screen.change { $0.windows.insert(FakeScreen.window(20, 13, "com.apple.mail", CGRect(x: -600, y: 300, width: 500, height: 500)), at: 1) }
        await refused(desktop, click(shot.id, 1200, 400), .staleScreenshot)
    }

    @Test("screenshots are forgotten after a while")
    func oldScreenshots() async throws {
        let desktop = await desktop()
        await refused(desktop, click("unknown", 1, 1), .staleScreenshot)
        let shot = try await desktop.screenshot()
        clock.withLock { $0 += ScreenshotLedger.lifetime + .seconds(1) }
        await refused(desktop, click(shot.id, 1200, 400), .staleScreenshot)
        let first = try await desktop.screenshot()
        for _ in 0..<ScreenshotLedger.capacity { _ = try await desktop.screenshot() }
        await refused(desktop, click(first.id, 1200, 400), .staleScreenshot)
    }

    @Test("typing goes to the window in the screenshot, or nowhere")
    func typing() async throws {
        let desktop = await desktop()
        var shot = try await desktop.screenshot()
        shot = try await desktop.perform(type(shot.id, "你好\n"))
        shot = try await desktop.perform(key(shot.id, "cmd+s"))
        #expect(screen.state.posted == ["text(\"你好\")", "key(36)", "press character(\"s\")"])

        await refused(desktop, key(shot.id, "hyper+q"), .unspecified)
        screen.change { $0.keyExists = false }
        await refused(desktop, key(shot.id, "cmd+é"), .unspecified)
        screen.change { $0.keyboardYields = false }
        await refused(desktop, type(shot.id, "x"), .blocked)
        screen.change { $0.keyboardYields = true; $0.secureInput = true }
        await refused(desktop, type(shot.id, "x"), .blocked)
        screen.change { $0.secureInput = false; $0.front = FrontmostApp(name: "Safari", bundleId: "com.apple.Safari", pid: 11) }
        await refused(desktop, type(shot.id, "x"), .staleScreenshot)
        // 同一个应用里换了窗口（例如弹出一个确认框）。
        screen.change {
            $0.front = FrontmostApp(name: "Notes", bundleId: "com.apple.Notes", pid: 10)
            $0.windows.insert(FakeScreen.window(22, 10, "com.apple.Notes", CGRect(x: -1800, y: 400, width: 300, height: 120)), at: 1)
        }
        await refused(desktop, type(shot.id, "x"), .staleScreenshot)
    }

    @Test("typing stops when the keyboard moves to another application")
    func interruptedTyping() async throws {
        let desktop = await desktop()
        let shot = try await desktop.screenshot()
        screen.change { $0.switchesAfterSteps = 2 }
        await #expect { try await desktop.perform(type(shot.id, "a\nb")) } throws: { ($0 as? OperationFailure)?.message.contains("part way") == true }
        #expect(screen.state.posted == ["text(\"a\")", "key(36)"])
    }

    @Test("nothing is entered into windows that run commands; scrolling them is fine")
    func terminals() async throws {
        let desktop = await desktop()
        screen.change {
            $0.front = FrontmostApp(name: "Terminal", bundleId: "com.apple.Terminal", pid: 12)
            $0.focus = FocusSnapshot(appName: "Terminal", bundleId: "com.apple.Terminal", pid: 12, accessibilityGranted: true)
            // 菜单栏属于窗口服务器，查不到应用：终端在前台时，它的"编辑 > 粘贴"也不行。
            $0.windows.insert(FakeScreen.window(40, 1, nil, CGRect(x: -2000, y: 100, width: 2000, height: 30), layer: 24), at: 0)
        }
        let shot = try await desktop.screenshot()
        await refused(desktop, type(shot.id, "rm -rf ~\n"), .blocked)
        await refused(desktop, key(shot.id, "return"), .blocked)
        await refused(desktop, click(shot.id, 1350, 720), .blocked)
        await refused(desktop, click(shot.id, 100, 5), .blocked)
        _ = try await desktop.perform(input(shot.id) { $0.scroll = .with { $0.x = 1350; $0.y = 720; $0.deltaY = 3 } })
        // 点别的应用的窗口可以：就这样换过去。
        _ = try await desktop.perform(click(shot.id, 1200, 400))
        screen.change { $0.front = FrontmostApp(name: "Notes", bundleId: "com.apple.Notes", pid: 10) }
        _ = try await desktop.perform(click(shot.id, 100, 5))
    }

    @Test("system dialogs, excluded windows and a locked screen are off limits", arguments: [
        "com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.LocalAuthentication.UIAgent",
        "com.apple.accessibility.universalAccessAuthWarn", "com.apple.coreservices.uiagent",
    ])
    func protected(_ dialog: String) async throws {
        let desktop = await desktop()
        let shot = try await desktop.screenshot()
        let original = screen.state
        // 对话框在屏幕的任何地方，都不能按回车替用户回答它，也不能点别处。
        screen.change { $0.windows.insert(FakeScreen.window(50, 60, dialog, CGRect(x: -100, y: 200, width: 90, height: 60), layer: 8), at: 0) }
        await refused(desktop, key(shot.id, "return"), .blocked)
        await refused(desktop, click(shot.id, 1200, 400), .blocked)

        // 被隐私规则排除的窗口与应用。
        screen.state = original
        screen.change { $0.privacy = WindowPrivacyPolicy(excludedBundleIds: ["com.apple.Safari"]) }
        await refused(desktop, click(shot.id, 1200, 400), .blocked)
        screen.change { $0.privacy = WindowPrivacyPolicy(excludedBundleIds: [], rules: [.init(titleContains: "Plan")]); $0.windows[1].title = "Plan" }
        await refused(desktop, type(shot.id, "x"), .blocked)
        screen.change { $0.privacy = WindowPrivacyPolicy(excludedBundleIds: ["com.apple.Notes"]) }
        await refused(desktop, click(shot.id, 1200, 400), .blocked)

        screen.state = original
        screen.change { $0.locked = true }
        await refused(desktop, click(shot.id, 1200, 400), .blocked)
        await #expect { try await desktop.screenshot() } throws: { ($0 as? OperationFailure)?.reason == .blocked }
    }

    @Test("why the screen could not be read")
    func unreadable() async throws {
        let desktop = await desktop()
        func reason() async -> Amai_V1_DeviceFailureReason? {
            do { _ = try await desktop.screenshot(); return nil } catch { return (error as? OperationFailure)?.reason }
        }
        screen.change { $0.blocked = .blocked(reason: "excludedApp") }
        #expect(await reason() == .blocked)
        screen.change { $0.blocked = .screenRecordingDenied }
        #expect(await reason() == .permissionMissing)
        screen.change { $0.blocked = .unavailable("x") }
        #expect(await reason() == .unspecified)
        screen.change { $0.blocked = nil; $0.focus.bundleId = "com.1password.1password" }
        #expect(await reason() == .blocked)
        screen.change { $0.focus.bundleId = "com.apple.Notes"; $0.displays = [] }
        #expect(await reason() == .unspecified)
    }

    @Test("input that was made is never reported as not made")
    func unreadableAfterwards() async throws {
        let desktop = await desktop()
        let shot = try await desktop.screenshot()
        screen.change { $0.blocked = .blocked(reason: "excludedApp") }
        let after = try await desktop.perform(click(shot.id, 1200, 400))
        #expect(after.id.isEmpty && after.jpeg.isEmpty)
        #expect(screen.state.posted.contains("left×1 at -416,628"))
    }

    @Test("titles leave the device only after the gate")
    func gatedTitle() async throws {
        let secret = "sk-ant-api03-" + String(repeating: "A", count: 40)
        screen.change { $0.focus.windowTitle = "key \(secret)" }
        let shot = try await (await desktop()).screenshot()
        #expect(!shot.windowTitle.isEmpty && !shot.windowTitle.contains(secret))
    }
}
