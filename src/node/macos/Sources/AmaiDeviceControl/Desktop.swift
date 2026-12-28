import AmaiCore
import AmaiPerception
import AmaiProtocol
import AmaiSealing
import AppKit
import CoreGraphics
import Foundation

/// 这台 Mac 的桌面：截图，以及依据截图的点击、滚动与键盘输入。
///
/// 一次只做一件（`MacDevice` 保证）。每次输入之前重新核对：画面和那张截图还一样、目标不是受保护的窗口、键盘在该在的地方。
/// 任何一条不满足都不做，向 Agent 说明原因。
actor Desktop {
    struct Dependencies: Sendable {
        var live: any LiveContextReading
        /// 现在生效的窗口级排除规则。
        var privacy: @Sendable () async -> WindowPrivacyPolicy
        var windows: any WindowListSource = SystemWindowListSource()
        var recognizer: any TextRecognizer = VisionTextRecognizer()
        var secureInput: any SecureInputDetector = SystemSecureInputDetector()
        var input: any InputPosting = SystemInput()
        var ownWindows: any OwnWindowsYielding
        /// 现在拿着键盘的应用。
        var front: @Sendable () -> FrontmostApp? = Desktop.systemFrontmost
        /// 屏幕锁着，或这个登录会话不在屏幕上。
        var isLocked: @Sendable () -> Bool = Desktop.systemIsLocked
        var ownPid = ProcessInfo.processInfo.processIdentifier
        /// 输入之后等画面稳定下来再截图。
        var settle: Duration = .milliseconds(700)
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
    }

    private let deps: Dependencies
    private var ledger = ScreenshotLedger()

    init(_ dependencies: Dependencies) {
        deps = dependencies
    }

    // MARK: 截图

    /// 截取用户正在用的那块屏幕，涂黑凭据与 L4 的行，记下它的来历。
    func screenshot() async throws -> Amai_V1_DeviceScreenshot {
        try checkUnlocked()
        let windows = try listWindows()
        let image: ScreenImage
        do {
            image = try await deps.live.screen(.desktop, maxAge: 0, maxHeight: 1080)
        } catch LiveContextError.blocked(let reason) {
            throw OperationFailure(.blocked, "The screen cannot be read right now (\(reason)).")
        } catch LiveContextError.screenRecordingDenied {
            throw OperationFailure(.permissionMissing, "Screen recording is not allowed for Amai.")
        } catch {
            throw OperationFailure(.unspecified, "The screen could not be captured.")
        }
        guard let display = windows.displays.first(where: { $0.displayId == image.displayId }) else {
            throw OperationFailure(.unspecified, "The displays changed while the screen was being captured.")
        }
        let focus = await deps.live.focus()
        let front = PrivacyContext(appName: focus.appName, bundleId: focus.bundleId, windowTitle: focus.windowTitle)
        guard let screened = await EgressImageScreening.screen(jpeg: image.jpeg, recognizer: deps.recognizer, context: front) else {
            throw OperationFailure(.blocked, "What is on the screen is not shared.")
        }
        guard let sized = Self.fitted(screened) else { throw OperationFailure(.unspecified, "The screenshot could not be encoded.") }

        let taken = TakenScreenshot(
            id: UUID().uuidString.lowercased(), width: sized.width, height: sized.height, display: display,
            frontPid: focus.pid, windows: windows.windows, takenAt: deps.now()
        )
        ledger.add(taken)
        let shared = ScreenedContext.screened(focus)
        var out = Amai_V1_DeviceScreenshot()
        out.id = taken.id
        out.jpeg = sized.jpeg
        out.width = Int32(sized.width)
        out.height = Int32(sized.height)
        out.appName = shared.appName ?? ""
        out.windowTitle = shared.windowTitle ?? ""
        return out
    }

    /// 视觉模型看到的图有上限，更大的会被服务端缩小，Agent 给出的坐标就对不上了：在这里先缩到上限以内。
    static func fitted(_ jpeg: Data, area: Double = 1_150_000, edge: Double = 1568) -> (jpeg: Data, width: Int, height: Int)? {
        guard let image = ImageCodec.decode(jpeg) else { return nil }
        let (width, height) = (Double(image.width), Double(image.height))
        let ratio = min(1, edge / max(width, height), (area / (width * height)).squareRoot())
        guard ratio < 1 else { return (jpeg, image.width, image.height) }
        let (w, h) = (max(1, Int(width * ratio)), max(1, Int(height * ratio)))
        guard let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let scaled = context.makeImage(), let data = ImageCodec.jpeg(scaled, quality: 0.8) else { return nil }
        return (data, w, h)
    }

    // MARK: 输入

    /// 做一次输入，交回之后的画面。画面读不到时（隐私规则、权限）图与标识为空：输入已经做了，不能报成没做。
    func perform(_ action: Amai_V1_InputAction) async throws -> Amai_V1_DeviceScreenshot {
        try checkUnlocked()
        guard let screenshot = ledger.screenshot(action.screenshotID, now: deps.now()) else {
            throw OperationFailure(.staleScreenshot, "That screenshot is unknown or too old.")
        }
        switch action.input {
        case .click(let click):
            let point = try await place(click.x, click.y, on: screenshot, scrolling: false)
            await onScreen { await self.deps.input.click(at: point, right: click.button == .right, count: Int(min(max(click.count, 1), 3))) }
        case .scroll(let scroll):
            let point = try await place(scroll.x, scroll.y, on: screenshot, scrolling: true)
            await onScreen { await self.deps.input.scroll(at: point, x: scroll.deltaX, y: scroll.deltaY) }
        case .type(let type):
            let pid = try await keyboardTarget(screenshot)
            let deps = deps
            let finished = await deps.input.type(TypingStep.steps(for: type.text)) {
                !Task.isCancelled && deps.front()?.pid == pid && !deps.secureInput.isSecureInputActive()
            }
            guard finished else {
                throw OperationFailure(.unspecified, "Typing stopped part way because the keyboard focus moved. Take a screenshot to see what was entered.")
            }
        case .key(let key):
            guard let stroke = KeyStroke(key.keys) else { throw OperationFailure(.unspecified, "Those keys are not understood. Examples: return, cmd+s, shift+tab, down.") }
            _ = try await keyboardTarget(screenshot)
            guard await deps.input.press(stroke) else { throw OperationFailure(.unspecified, "There is no such key on the keyboard.") }
        case nil:
            throw OperationFailure(.unsupported, "This version of Amai does not know that kind of input.")
        }
        _ = try? await Deadline.sleep(for: deps.settle)
        return (try? await self.screenshot()) ?? Amai_V1_DeviceScreenshot()
    }

    private func onScreen(_ body: @Sendable () async -> Void) async {
        await deps.ownWindows.setMouseTransparent(true)
        await body()
        await deps.ownWindows.setMouseTransparent(false)
    }

    /// 截图上的一个位置现在在屏幕的哪里。画面变了、目标受保护时不给。
    private func place(_ x: Int32, _ y: Int32, on screenshot: TakenScreenshot, scrolling: Bool) async throws -> CGPoint {
        guard let point = screenshot.point(x: x, y: y) else { throw OperationFailure(.unspecified, "The position is outside the screenshot.") }
        let now = try listWindows()
        guard now.displays.contains(screenshot.display) else { throw OperationFailure(.staleScreenshot, "The displays have changed.") }
        let stack = WindowStack.at(point, in: now.windows)
        try await checkAllowed(windows: now.windows, target: stack.first)
        // 滚动不会让终端执行什么；点击可以（菜单里的"粘贴"）。
        let front = deps.front()
        if !scrolling, let target = stack.first, ScriptingApps.contains(target.isOwnerKnown ? target.bundleId : front?.bundleId) {
            throw Self.scripting
        }
        guard WindowStack.same(stack, WindowStack.at(point, in: screenshot.windows)) else {
            throw OperationFailure(.staleScreenshot, "A different window is at that position now.")
        }
        return point
    }

    /// 键盘输入会到哪个应用。它必须是截图里前台的那个，窗口也还是那一个；Amai 的面板先把键盘交出来。
    private func keyboardTarget(_ screenshot: TakenScreenshot) async throws -> pid_t {
        guard await deps.ownWindows.yieldKeyboard() else {
            throw OperationFailure(.blocked, "Amai itself is in front. Click the window to type into first.")
        }
        let now = try listWindows()
        guard let front = deps.front() else { throw OperationFailure(.unspecified, "No application is in front.") }
        let target = WindowStack.front(of: front.pid, in: now.windows)
        try await checkAllowed(windows: now.windows, target: target)
        guard !deps.secureInput.isSecureInputActive() else {
            throw OperationFailure(.blocked, "A password field is active. Only the user can type there.")
        }
        guard !ScriptingApps.contains(front.bundleId) else { throw Self.scripting }
        guard front.pid == screenshot.frontPid,
              target?.windowId == WindowStack.front(of: front.pid, in: screenshot.windows)?.windowId
        else { throw OperationFailure(.staleScreenshot, "A different window has the keyboard now.") }
        return front.pid
    }

    private static let scripting = OperationFailure(
        .blocked, "That window can run commands, so nothing is entered there. Use run_command instead, so that the user can approve the command."
    )

    // MARK: 规则

    private func checkUnlocked() throws {
        guard !deps.isLocked() else { throw OperationFailure(.blocked, "The screen is locked.") }
    }

    /// 屏幕上的窗口，不含 Amai 自己的（它们对鼠标透明，也不在截图里）。
    private func listWindows() throws -> WindowListSnapshot {
        do {
            var list = try deps.windows.snapshot()
            list.windows.removeAll { $0.pid == deps.ownPid }
            return list
        } catch WindowListError.noDisplay {
            throw OperationFailure(.unspecified, "The display is off.")
        } catch {
            throw OperationFailure(.unspecified, "The windows on the screen could not be listed.")
        }
    }

    /// 系统的安全对话框开着时，任何输入都不做：只有用户能回答它。被隐私规则排除的应用在前台、目标是被排除的窗口时也不做。
    private func checkAllowed(windows: [RawWindow], target: RawWindow?) async throws {
        guard !windows.contains(where: { $0.alpha > 0 && Self.isProtected($0) }) else {
            throw OperationFailure(.blocked, "A system dialog is open that only the user can answer.")
        }
        let privacy = await deps.privacy()
        if let front = deps.front(), front.pid != deps.ownPid,
           privacy.decision(isOwnerKnown: true, bundleId: front.bundleId, appName: front.name, title: "") != .allowed {
            throw OperationFailure(.blocked, "The application in front is excluded.")
        }
        // 菜单栏等系统界面查不到所属应用；普通窗口查不到时按排除处理。
        if let target, target.isOwnerKnown || target.layer == 0, privacy.decision(for: target) != .allowed {
            throw OperationFailure(.blocked, "The window at that position is excluded.")
        }
    }

    /// 要求授权、验证身份、确认打开下载内容的系统界面。
    static func isProtected(_ window: RawWindow) -> Bool {
        window.bundleId.map { protectedBundleIds.contains($0.lowercased()) } ?? false
    }

    private static let protectedBundleIds: Set<String> = [
        "com.apple.securityagent", "com.apple.localauthentication.uiagent", "com.apple.usernotificationcenter",
        "com.apple.accessibility.universalaccessauthwarn", "com.apple.coreservices.uiagent", "com.apple.corelocationagent",
        "com.apple.loginwindow",
    ]

    // MARK: 系统

    static func systemFrontmost() -> FrontmostApp? {
        NSWorkspace.shared.frontmostApplication.map { FrontmostApp(name: $0.localizedName, bundleId: $0.bundleIdentifier, pid: $0.processIdentifier) }
    }

    static func systemIsLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        let locked = (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
        let onConsole = (session[kCGSessionOnConsoleKey as String] as? NSNumber)?.boolValue ?? true
        return locked || !onConsole
    }
}
