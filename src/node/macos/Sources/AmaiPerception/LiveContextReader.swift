import AmaiCore
import AppKit
import CoreGraphics
import Foundation
import os
import ScreenCaptureKit

/// 采集器每次成功截图（或因隐私 / 系统状态没有截图）后通知的对象。
public protocol ScreenCaptureObserver: Sendable {
    func didCapture(_ capture: ScreenCapture, fingerprints: [UInt32: ScreenFingerprint], frontmost: FrontmostApp?, at time: Date) async
    /// 这一次没有截图（被排除的应用在前台、安全输入、暂停、睡眠等）。之前留在内存里的画面不应再被复用。
    func didNotCapture() async
}

/// 截取单个窗口的 I/O 边界。真实实现走 ScreenCaptureKit，测试用假源。
///
/// 截哪个窗口、能不能截，由调用方按窗口清单与隐私规则决定（`LiveContextReader`）；这里只按编号截图，不自己挑窗口。
public protocol WindowFrameSource: Sendable {
    /// 单独截取窗口 `windowId`（窗口清单里的编号，即 `CGWindowID`）；屏幕上找不到这个窗口时返回 nil。
    func captureWindow(id windowId: UInt32, maxHeight: Int) async throws -> CapturedFrame?
}

extension ScreenCaptureKitSource: WindowFrameSource {
    public func captureWindow(id windowId: UInt32, maxHeight: Int) async throws -> CapturedFrame? {
        guard CGPreflightScreenCaptureAccess() else { throw ScreenCaptureError.permissionDenied }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            throw ScreenCaptureError.captureFailed("shareable content")
        }
        guard let window = content.windows.first(where: { $0.windowID == windowId && $0.isOnScreen }) else {
            return nil
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let pixelHeight = window.frame.height * scale
        let ratio = min(1, CGFloat(maxHeight) / max(1, pixelHeight))
        let config = SCStreamConfiguration()
        config.width = max(2, Int(window.frame.width * scale * ratio) & ~1)
        config.height = max(2, Int(pixelHeight * ratio) & ~1)
        config.scalesToFit = true
        config.showsCursor = false
        config.capturesAudio = false
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return CapturedFrame(image: image, displayId: 0)
        } catch {
            throw ScreenCaptureError.captureFailed("window capture")
        }
    }
}

/// 记住"用户正在用的那个应用"：最近一次被激活的、不是 Amai 自己的应用。
/// Amai 的窗口成为前台时，`NSWorkspace.frontmostApplication` 是 Amai 自己，而用户想问的是之前那个应用。
/// （移植自 Eira 的 FrontmostAppTracker。）
public final class TargetAppTracker: FrontmostAppSource, @unchecked Sendable {
    private let current = OSAllocatedUnfairLock<FrontmostApp?>(initialState: nil)
    // 只在主线程上读写。
    @MainActor private var observer: (any NSObjectProtocol)?
    private let ownPid = ProcessInfo.processInfo.processIdentifier

    public init() {}

    @MainActor
    public func start(onActivate: (@Sendable (FrontmostApp) -> Void)? = nil) {
        guard observer == nil else { return }
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ownPid {
            current.withLock { $0 = FrontmostApp(name: app.localizedName, bundleId: app.bundleIdentifier, pid: app.processIdentifier) }
        }
        let ownPid = self.ownPid
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ownPid
            else { return }
            let target = FrontmostApp(name: app.localizedName, bundleId: app.bundleIdentifier, pid: app.processIdentifier)
            self?.current.withLock { $0 = target }
            onActivate?(target)
        }
    }

    @MainActor
    public func stop() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
    }

    public func frontmostApp() async -> FrontmostApp? {
        current.withLock { $0 }
    }
}

/// 交互式屏幕读取（`LiveContextReading` 的实现）。
///
/// 与后台采集共用同一个截图源、OCR、辅助功能读取与隐私策略：
/// - 采集器每次截图后把画面交到这里，留在内存里（每块显示器一帧）。交互式读取在画面还新鲜、
///   前台应用没变时直接复用，否则现截一张。这也绕开了"视频分段写入期间读不到最新截图"的限制；
/// - 同一批画面喂给 `RecentContextBuffer`，形成最近几分钟的文本状态；
/// - 被排除的应用在前台或正在输入密码时，交互式读取同样被拒绝。用户暂停后台采集只停止后台的部分：
///   交互式读取是用户当下主动发起的，仍然可用，但"最近状态"不再积累并被清空。
///
/// **窗口级排除**（无痕窗口、标题规则、被排除应用的非前台窗口、归属判定不了的窗口）与后台采集用同一份
/// `WindowPrivacyPolicy`，这里的每一条出口都经过它：
/// - 整屏现截走 `WindowExclusionPass`（取清单 → 截图 → 再取清单 → 涂黑），与后台采集是同一段代码；
///   留在内存里的"最新帧"和喂给 `RecentContextBuffer` 的画面因此都是涂黑之后的；
/// - 单独截前台窗口之前先判定这个窗口，被排除时整次读取被拒绝，**不退回整屏截图**；
/// - 窗口标题与选区在返回之前经过同一判定；
/// - 窗口清单读不到、画面涂不了时不返回画面与文字（fail-closed）。
public actor LiveContextReader: LiveContextReading, ScreenCaptureObserver {
    public struct Dependencies: Sendable {
        public var screens: any ScreenFrameSource
        public var windows: any WindowFrameSource
        public var target: any FrontmostAppSource
        public var secureInput: any SecureInputDetector
        public var policy: any PrivacyPolicy
        /// 窗口清单与逐窗口的判定：与后台采集（`WindowCapture`）用同一份配置。
        public var windowList: any WindowListSource
        public var windowPrivacy: WindowPrivacyPolicy
        public var windowFilter: WindowFilter
        public var ocr: any TextRecognizer
        public var focus: any FocusReading
        /// 辅助功能读不到选区时的菜单复制回退。只用于聊天快捷键打开面板之前（`focusForChatOpening`）；nil 时不复制。
        public var copier: (any SelectionCopying)?
        public var clock: any AmaiClock
        /// 截图时额外从画面中抠掉的应用（Amai 自己，避免把聊天面板截进去）。
        public var alwaysExcludedBundleIds: Set<String>

        public init(
            screens: any ScreenFrameSource,
            windows: any WindowFrameSource,
            target: any FrontmostAppSource,
            secureInput: any SecureInputDetector,
            policy: any PrivacyPolicy,
            windowList: any WindowListSource,
            windowPrivacy: WindowPrivacyPolicy,
            windowFilter: WindowFilter = WindowFilter(),
            ocr: any TextRecognizer,
            focus: any FocusReading,
            copier: (any SelectionCopying)? = nil,
            clock: any AmaiClock = SystemClock(),
            alwaysExcludedBundleIds: Set<String> = []
        ) {
            self.screens = screens
            self.windows = windows
            self.target = target
            self.secureInput = secureInput
            self.policy = policy
            self.windowList = windowList
            self.windowPrivacy = windowPrivacy
            self.windowFilter = windowFilter
            self.ocr = ocr
            self.focus = focus
            self.copier = copier
            self.clock = clock
            self.alwaysExcludedBundleIds = alwaysExcludedBundleIds
        }
    }

    private struct LatestFrame {
        let frame: CapturedFrame
        let hash: UInt64
        let capturedAt: Date
        let bundleId: String?
    }

    /// 一个状态的文字上限：足够看出"当时屏幕上是什么"，又不至于把上下文撑大。
    static let recentTextLimit = 1200
    /// 一次焦点读取（窗口标题 + 选区）的总时限，超过就当作没有读到。
    static let focusReadLimit: Duration = .milliseconds(1200)
    /// 当前屏幕文字的上限。
    static let screenTextLimit = 6000
    /// 应用切换后等画面稳定再记录的时间。
    static let appSwitchSettle: Duration = .milliseconds(1500)

    /// 复用上一次 OCR 结果的条件：画面哈希相差不超过这么多位、文字网格没有成片变化，且不超过这么久。
    /// 时间限制是因为指纹仍看不出很小的改动（在编辑器里多打了几个字）。
    static let recognitionReuseDistance = 3
    static let recognitionReuseWindow: TimeInterval = 90
    /// 前台窗口被窗口级规则排除时的拒绝原因。不区分是哪一条规则：原因会进入给模型的说明。
    static let excludedWindowReason = "excludedWindow"

    private var deps: Dependencies
    private var targetHeight: Int
    private var lastRecognition: (scope: ScreenScope, fingerprint: ScreenFingerprint, text: String, at: Date)?
    private var latest: LatestFrame?
    private var recent = RecentContextBuffer()
    private var backgroundActive = false
    private var switchTask: Task<Void, Never>?
    /// 隐私规则每换一次加一。本类型是 actor，一次读取在 `await` 截图时挂起，规则可以在这期间更换：
    /// 恢复后比对，变了就丢弃这次截到的画面（它是按旧规则判定的）。
    private var policyGeneration = 0
    private let log = AmaiLog.logger("perception.live")

    public init(dependencies: Dependencies, targetHeight: Int = 1080) {
        self.deps = dependencies
        self.targetHeight = targetHeight
    }

    // MARK: - 与后台采集的衔接

    public func updatePolicy(_ policy: any PrivacyPolicy) {
        deps.policy = policy
        policyGeneration += 1
        forget()
    }

    /// 更换窗口级的排除规则。内存里的画面与最近状态是按旧规则涂黑的，一并丢弃。
    public func updateWindowPrivacy(_ policy: WindowPrivacyPolicy) {
        deps.windowPrivacy = policy
        policyGeneration += 1
        forget()
    }

    public func updateTargetHeight(_ height: Int) {
        targetHeight = height
    }

    /// 后台采集是否在运行（未停止、未被用户暂停）。只有运行时才积累最近状态。
    public func setBackgroundActive(_ active: Bool) {
        backgroundActive = active
        if !active { forget() }
    }

    /// 丢掉内存中的画面与最近状态（暂停、删除数据、策略变化时）。
    public func forget() {
        latest = nil
        lastRecognition = nil
        recent.clear()
        switchTask?.cancel()
    }

    public func didCapture(_ capture: ScreenCapture, fingerprints: [UInt32: ScreenFingerprint], frontmost: FrontmostApp?, at time: Date) {
        guard let frame = Self.focusFrame(capture) else { return }
        let fingerprint = fingerprints[frame.displayId] ?? ImageHashing.fingerprint(frame.image)
        latest = LatestFrame(frame: frame, hash: fingerprint.layoutHash, capturedAt: time, bundleId: frontmost?.bundleId)
        guard backgroundActive else { return }
        noteRecent(frame: frame, fingerprint: fingerprint, app: frontmost, at: time)
    }

    public func didNotCapture() {
        latest = nil
    }

    /// 应用切换：等画面稳定后记一次状态，不必等到下一个采集周期（短暂停留的应用也能留下记录）。
    public func appDidActivate(_ app: FrontmostApp) {
        AccessibilityReader.prepare(pid: app.pid, bundleId: app.bundleId)
        guard backgroundActive else { return }
        switchTask?.cancel()
        switchTask = Task { [weak self] in
            try? await Task.sleep(for: Self.appSwitchSettle)
            guard !Task.isCancelled else { return }
            await self?.recordAfterSwitch(app)
        }
    }

    private func recordAfterSwitch(_ app: FrontmostApp) async {
        guard backgroundActive, (try? checkPolicy(app)) != nil else { return }
        guard let capture = try? await captureDisplays(frontmostPid: app.pid),
              let frame = Self.focusFrame(capture), backgroundActive
        else { return }
        let now = deps.clock.now()
        let fingerprint = ImageHashing.fingerprint(frame.image)
        latest = LatestFrame(frame: frame, hash: fingerprint.layoutHash, capturedAt: now, bundleId: app.bundleId)
        noteRecent(frame: frame, fingerprint: fingerprint, app: app, at: now)
    }

    private func noteRecent(frame: CapturedFrame, fingerprint: ScreenFingerprint, app: FrontmostApp?, at time: Date) {
        // 窗口标题是一次进程间查询，只在画面确实变了、要更新状态时才读。
        let unchanged = recent.isSameAsLast(fingerprint: fingerprint, bundleId: app?.bundleId)
        let title = unchanged ? nil : app.flatMap(readableWindowTitle)
        recent.note(fingerprint: fingerprint, appName: app?.name, bundleId: app?.bundleId, windowTitle: title, at: time) {
            try? JPEGEncoder.encode(Self.scale(frame.image, maxHeight: 1080), quality: 0.7)
        }
    }

    /// 前台窗口的标题；这个窗口被窗口级规则排除（或判定不了）时为 nil。只用于"最近状态"，在 actor 上同步读。
    private func readableWindowTitle(of app: FrontmostApp) -> String? {
        guard deps.focus.isTrusted,
              Self.frontWindowAllowed(
                  pid: app.pid, list: deps.windowList, filter: deps.windowFilter, privacy: deps.windowPrivacy
              ),
              let title = deps.focus.windowTitle(pid: app.pid),
              Self.titleAllowed(title, app: app, privacy: deps.windowPrivacy)
        else { return nil }
        return title
    }

    /// 现在生效的窗口级排除规则。设备操控据此不把输入送进被排除的窗口。
    public var windowPrivacy: WindowPrivacyPolicy { deps.windowPrivacy }

    // MARK: - LiveContextReading

    /// 只经辅助功能读取焦点与选区，不发送任何按键、不碰剪贴板。聊天面板的定期刷新用它。
    public func focus() async -> FocusSnapshot {
        await readFocus(copyFallback: false)
    }

    /// 聊天快捷键打开面板之前调用一次：辅助功能读不到选区时，只在菜单栏"拷贝"可用（有选区的证据）
    /// 时经菜单复制一次，随后恢复剪贴板；不发送按键，不用于任何定期或自动的读取。
    public func focusForChatOpening() async -> FocusSnapshot {
        await readFocus(copyFallback: true)
    }

    private func readFocus(copyFallback: Bool) async -> FocusSnapshot {
        let now = deps.clock.now()
        let trusted = deps.focus.isTrusted
        guard let app = await deps.target.frontmostApp(), (try? checkPolicy(app)) != nil else {
            return FocusSnapshot(accessibilityGranted: trusted, capturedAt: now)
        }
        var snapshot = FocusSnapshot(
            appName: app.name, bundleId: app.bundleId, pid: app.pid, accessibilityGranted: trusted, capturedAt: now
        )
        guard trusted else { return snapshot }
        // AX 查询是同步的进程间调用，放到专用队列并限定总时长，不占用 actor。
        // 窗口清单也在这里读（同一个队列、同一个时限），不在 actor 上多占时间。
        let reader = deps.focus
        let (list, filter, privacy) = (deps.windowList, deps.windowFilter, deps.windowPrivacy)
        // allowed：true 可以读；false 前台窗口被排除或清单读不到；nil 超时，没有判定出来。
        let (allowed, title, read) = await BlockingCall.value(
            within: Self.focusReadLimit, fallback: (Bool?.none, String?.none, SelectionRead.none(.unresponsive))
        ) {
            // 窗口级判定先做：被排除的窗口，标题与选区根本不去读。
            guard Self.frontWindowAllowed(pid: app.pid, list: list, filter: filter, privacy: privacy) else {
                return (false, nil, .none(.unavailable))
            }
            return (true, reader.windowTitle(pid: app.pid), reader.readSelection(pid: app.pid, bundleId: app.bundleId))
        }
        // 辅助功能给的标题与窗口清单里的标题通常相同，但不保证：读到的标题本身也过一遍规则。
        guard allowed != false, title.map({ Self.titleAllowed($0, app: app, privacy: privacy) }) ?? true else {
            // 与应用级排除相同的表达：空快照，不含应用名、标题与选区。
            return FocusSnapshot(accessibilityGranted: trusted, capturedAt: now)
        }
        // 超时：没有判定出来，也没有读到任何内容。只留应用，下面的菜单复制不做。
        guard allowed == true else { return snapshot }
        var selection = read.selection
        if copyFallback { log.info("chat opening read: \(Self.describe(read), privacy: .public)") }
        if copyFallback, let copier = deps.copier, !deps.secureInput.isSecureInputActive(),
           CopyFallback.applies(read: read, amaiHasKeyboard: false, secureInput: false),
           let text = await copier.copySelection(from: app.pid) {
            selection = TextSelection(text: text, pid: app.pid, source: .copy)
        }
        snapshot.windowTitle = title
        snapshot.selectedText = selection?.text
        snapshot.selectionIsCopied = selection?.source == .copy
        return snapshot
    }

    public func screen(_ scope: ScreenScope, maxAge: TimeInterval = 2, maxHeight: Int = 1080) async throws -> ScreenImage {
        try await capturedScreen(scope, maxAge: maxAge, maxHeight: maxHeight).image
    }

    private func capturedScreen(
        _ scope: ScreenScope, maxAge: TimeInterval, maxHeight: Int
    ) async throws -> (image: ScreenImage, fingerprint: ScreenFingerprint) {
        let app = await deps.target.frontmostApp()
        try checkPolicy(app)
        let now = deps.clock.now()

        if scope == .focusedWindow, let app,
           let frame = try await captureFocusedWindow(of: app, maxHeight: maxHeight) {
            return try Self.encode(frame, scope: .focusedWindow, at: now, maxHeight: maxHeight, reused: false)
        }

        // 下面两条路径上的画面（复用的最新帧、现截的整屏）都已经把被排除的窗口涂黑。
        if let latest, now.timeIntervalSince(latest.capturedAt) <= maxAge, latest.bundleId == app?.bundleId {
            return try Self.encode(latest.frame, scope: .desktop, at: latest.capturedAt, maxHeight: maxHeight, reused: true)
        }
        let capture: ScreenCapture
        do {
            capture = try await captureDisplays(frontmostPid: app?.pid)
        } catch ScreenCaptureError.permissionDenied {
            throw LiveContextError.screenRecordingDenied
        } catch let error as LiveContextError {
            throw error
        } catch {
            throw LiveContextError.unavailable("capture failed")
        }
        guard let frame = Self.focusFrame(capture) else { throw LiveContextError.unavailable("no display") }
        latest = LatestFrame(frame: frame, hash: ImageHashing.dHash(frame.image), capturedAt: now, bundleId: app?.bundleId)
        return try Self.encode(frame, scope: .desktop, at: now, maxHeight: maxHeight, reused: false)
    }

    /// 画面与上一次识别时基本相同（且隔得不久）就直接返回上次的文字，不重复 OCR。
    /// 助手在面板唤出时识别一次，用户提交问题时再读一次做确认：屏幕没变的话第二次只花一次截图的时间。
    public func screenText(_ scope: ScreenScope, maxAge: TimeInterval = 2) async throws -> String {
        let (image, fingerprint) = try await capturedScreen(scope, maxAge: maxAge, maxHeight: 1440)
        let now = deps.clock.now()
        if let last = lastRecognition, last.scope == image.scope,
           now.timeIntervalSince(last.at) <= Self.recognitionReuseWindow,
           last.fingerprint.layoutDistance(fingerprint) <= Self.recognitionReuseDistance,
           last.fingerprint.isSameScreen(as: fingerprint) {
            return last.text
        }
        let text = await recognize(image.jpeg, limit: Self.screenTextLimit)
        lastRecognition = (image.scope, fingerprint, text, now)
        return text
    }

    public func recentStates() async -> [RecentTextState] {
        recent.prune(now: deps.clock.now())
        for index in recent.states.indices where recent.states[index].text == nil {
            let jpeg = recent.states[index].jpeg
            let hash = recent.states[index].hash
            let text = await recognize(jpeg, limit: Self.recentTextLimit)
            // OCR 期间状态可能被更新或淘汰：按画面哈希找回原来的那个状态再写入。
            if let current = recent.states.firstIndex(where: { $0.hash == hash && $0.text == nil }) {
                recent.setText(text, at: current)
            }
        }
        return recent.distinctStates()
    }

    // MARK: - Private

    /// 读取结果的类别（不含文字）。
    private static func describe(_ read: SelectionRead) -> String {
        switch read {
        case .text: "text"
        case .unknown: "unknown"
        case .emptyField: "emptyField"
        case .none(let miss): "none(\(miss))"
        }
    }

    private func checkPolicy(_ app: FrontmostApp?) throws {
        let context = CaptureContext(
            frontmostBundleId: app?.bundleId, frontmostAppName: app?.name,
            secureInputActive: deps.secureInput.isSecureInputActive(), userPaused: false
        )
        if case .skip(let reason) = deps.policy.decision(for: context) {
            throw LiveContextError.blocked(reason: reason.rawValue)
        }
    }

    /// 单独截前台应用最靠前的那个窗口（与 `WindowInventory` 的焦点窗口是同一个定义）。
    ///
    /// - 这个窗口被窗口级规则排除、或窗口清单读不到：抛 `blocked`。调用方不得改读整块屏幕——用户问的就是这个窗口。
    /// - 返回 nil：前台应用没有可以单独截的窗口，或没截成。调用方改读整块屏幕（那条路径自己涂黑被排除的窗口）。
    ///
    /// 单独截的窗口里没有别的窗口的画面，所以只需要判定，不需要涂黑。
    private func captureFocusedWindow(of app: FrontmostApp, maxHeight: Int) async throws -> CapturedFrame? {
        let generation = policyGeneration
        let inventory = WindowInventory.build(
            from: try windowSnapshot(), frontmostPid: app.pid, filter: deps.windowFilter, privacy: deps.windowPrivacy
        )
        guard !inventory.frontmostWindowExcluded else {
            throw LiveContextError.blocked(reason: Self.excludedWindowReason)
        }
        guard let target = inventory.focusedWindow else { return nil }

        let captured: CapturedFrame?
        do {
            captured = try await deps.windows.captureWindow(id: target.windowId, maxHeight: maxHeight)
        } catch ScreenCaptureError.permissionDenied {
            throw LiveContextError.screenRecordingDenied
        } catch {
            log.info("window capture failed, falling back to the display")
            return nil
        }
        guard let captured else { return nil }
        guard generation == policyGeneration else { throw LiveContextError.unavailable("interrupted") }

        // 截图要几十毫秒：这期间窗口可能换了内容（标题随之改变，例如网页跳转后命中标题规则）。
        // 截图之后按最新的标题再判定一次；窗口已经不在了就无从确认，丢掉这张图改读整屏。
        guard let current = try windowSnapshot().windows.first(where: { $0.windowId == target.windowId }) else {
            return nil
        }
        if case .excluded = deps.windowPrivacy.decision(for: current) {
            throw LiveContextError.blocked(reason: Self.excludedWindowReason)
        }
        return captured
    }

    /// 读不到窗口清单就无从确认屏幕上没有需要排除的窗口：拒绝这次读取。
    private func windowSnapshot() throws -> WindowListSnapshot {
        do {
            return try deps.windowList.snapshot()
        } catch {
            throw LiveContextError.blocked(reason: SkipReason.policyUnavailable.rawValue)
        }
    }

    /// 前台应用最靠前的窗口能不能读。清单读不到按不能读处理。
    private static func frontWindowAllowed(
        pid: pid_t, list: any WindowListSource, filter: WindowFilter, privacy: WindowPrivacyPolicy
    ) -> Bool {
        guard let snapshot = try? list.snapshot() else { return false }
        return !WindowInventory.build(from: snapshot, frontmostPid: pid, filter: filter, privacy: privacy)
            .frontmostWindowExcluded
    }

    private static func titleAllowed(_ title: String, app: FrontmostApp, privacy: WindowPrivacyPolicy) -> Bool {
        privacy.decision(isOwnerKnown: true, bundleId: app.bundleId, appName: app.name, title: title) == .allowed
    }

    /// 现截整屏，被排除的窗口已经涂黑。与后台采集共用 `WindowExclusionPass`。
    /// 有任何一块屏幕涂不了就整次放弃：不拿另一块屏幕的画面顶替用户正在看的那块。
    private func captureDisplays(frontmostPid: pid_t?) async throws -> ScreenCapture {
        let generation = policyGeneration
        let unavailable = LiveContextError.blocked(reason: SkipReason.policyUnavailable.rawValue)
        guard let pass = try? WindowExclusionPass.begin(
            list: deps.windowList, filter: deps.windowFilter, privacy: deps.windowPrivacy, frontmostPid: frontmostPid
        ) else { throw unavailable }
        let captured = try await deps.screens.captureAll(
            excludingBundleIds: deps.policy.excludedBundleIds.union(deps.alwaysExcludedBundleIds),
            targetHeight: targetHeight, frontmostPid: frontmostPid
        )
        guard generation == policyGeneration else { throw LiveContextError.unavailable("interrupted") }
        guard let redacted = try? pass.redact(captured) else { throw unavailable }
        guard redacted.discarded == 0, !redacted.frames.isEmpty else {
            log.error("live capture discarded: excluded windows could not be masked")
            throw LiveContextError.unavailable("redaction")
        }
        return ScreenCapture(
            frames: redacted.frames.map { CapturedFrame(image: $0.image, displayId: $0.displayId) },
            focusDisplayId: captured.focusDisplayId
        )
    }

    private func recognize(_ jpeg: Data, limit: Int) async -> String {
        guard let result = try? await deps.ocr.recognize(jpeg: jpeg) else { return "" }
        let text = result.lines.filter { $0.confidence >= 0.3 }.map(\.text).joined(separator: "\n")
        // 与抽取层一致：屏幕文字里的凭据先脱敏。
        return String(SecretRedactor.redact(text).text.prefix(limit))
    }

    private static func focusFrame(_ capture: ScreenCapture) -> CapturedFrame? {
        capture.frames.first { $0.displayId == capture.focusDisplayId } ?? capture.frames.first
    }

    private static func encode(
        _ frame: CapturedFrame, scope: ScreenScope, at time: Date, maxHeight: Int, reused: Bool
    ) throws -> (image: ScreenImage, fingerprint: ScreenFingerprint) {
        let scaled = scale(frame.image, maxHeight: maxHeight)
        guard let jpeg = try? JPEGEncoder.encode(scaled, quality: 0.8) else {
            throw LiveContextError.unavailable("encode failed")
        }
        let fingerprint = ImageHashing.fingerprint(scaled)
        let screen = ScreenImage(
            jpeg: jpeg, perceptualHash: fingerprint.layoutHash, scope: scope, capturedAt: time,
            reusedBackgroundFrame: reused, displayId: scope == .desktop ? frame.displayId : nil
        )
        return (screen, fingerprint)
    }

    static func scale(_ image: CGImage, maxHeight: Int) -> CGImage {
        guard image.height > maxHeight, maxHeight > 0 else { return image }
        let ratio = Double(maxHeight) / Double(image.height)
        let width = max(1, Int(Double(image.width) * ratio))
        guard let ctx = CGContext(
            data: nil, width: width, height: maxHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: maxHeight))
        return ctx.makeImage() ?? image
    }
}
