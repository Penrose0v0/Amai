import Foundation

/// 一份可以离开这台设备的实时上下文：前台应用与窗口、选中的文字、窗口里的文字、最近几分钟的变化。
/// 每一段文字都已经过外发闸门：凭据替换、逐行的 L4 检测；前台是密码管理器时整段换成说明。
///
/// 交给 Agent 的实时上下文只从这里来：随问题一起发的（助手面板），与 Agent 自己来读的（设备操控，ADR-0031）。
public struct ScreenedContext: Sendable, Equatable {
    public var time: Date
    public var timeZone: TimeZone
    /// 窗口标题与选中的文字已经过闸门。被隐私规则拦下时是空的（不含应用名）。
    public var focus: FocusSnapshot
    /// 前台窗口里的文字（OCR）。
    public var screenText: String
    /// 画面被隐私规则拦下时的原因代码。
    public var blockedReason: String?
    /// 从旧到新。
    public var recentStates: [RecentTextState]
    /// 设备上外发闸门的规则版本。
    public var rulesVersion: String

    public init(
        time: Date, timeZone: TimeZone = .current, focus: FocusSnapshot, screenText: String = "", blockedReason: String? = nil,
        recentStates: [RecentTextState] = [], rulesVersion: String = EgressGate.standard.detector.version
    ) {
        self.time = time
        self.timeZone = timeZone
        self.focus = focus
        self.screenText = screenText
        self.blockedReason = blockedReason
        self.recentStates = recentStates
        self.rulesVersion = rulesVersion
    }

    /// 读一份。任何一项读不到都只是缺这一项。
    /// - Parameter given: 已经读好的焦点（助手面板打开之前读的那一份）；nil 时现读。
    public static func read(
        _ live: any LiveContextReading, focus given: FocusSnapshot? = nil, gate: EgressGate = .standard
    ) async -> ScreenedContext {
        async let reading: Result<String, LiveContextError> = {
            do {
                return .success(try await live.screenText(.focusedWindow, maxAge: 2))
            } catch let error as LiveContextError {
                return .failure(error)
            } catch {
                return .failure(.unavailable("capture failed"))
            }
        }()
        let focus: FocusSnapshot
        if let given { focus = given } else { focus = await live.focus() }
        let front = PrivacyContext(appName: focus.appName, bundleId: focus.bundleId, windowTitle: focus.windowTitle)
        var context = ScreenedContext(
            time: Date(), focus: screened(focus, gate: gate), rulesVersion: gate.detector.version
        )
        switch await reading {
        case .success(let text): context.screenText = gate.screenedData(text, in: front)
        case .failure(.blocked(let reason)): context.blockedReason = reason
        case .failure: break
        }
        context.recentStates = await live.recentStates().map { state in
            // 最近状态来自别的应用：只按文字检测，不套用当前前台应用的依据。
            let source = PrivacyContext(appName: state.appName, windowTitle: state.windowTitle)
            return RecentTextState(
                firstSeen: state.firstSeen, lastSeen: state.lastSeen, appName: state.appName,
                windowTitle: state.windowTitle.map { gate.screenedData($0, in: source) },
                text: gate.screenedData(state.text, in: source), source: state.source
            )
        }
        return context
    }

    /// 只有焦点那一部分。
    public static func screened(_ focus: FocusSnapshot, gate: EgressGate = .standard) -> FocusSnapshot {
        let front = PrivacyContext(appName: focus.appName, bundleId: focus.bundleId, windowTitle: focus.windowTitle)
        var out = focus
        out.windowTitle = focus.windowTitle.map { gate.screenedData($0, in: front) }
        out.selectedText = focus.selectedText.map { gate.screenedData($0, in: front) }
        return out
    }
}

extension ScreenedContext {
    /// 给模型看的样子，随问题一起发给 Agent。标签用英文，内容保持原样；每一段都有上限。
    /// - Parameter device: 这台设备在 Amai 里的名称。Agent 要操作用户面前的这台设备时用它。
    public func promptText(device: String?) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.dateFormat = "yyyy-MM-dd HH:mm (EEE)"
        var lines = ["Time: \(format.string(from: time)), \(timeZone.identifier)"]
        if let device { lines.append("Device: \(device)") }
        if let app = focus.appName {
            lines.append("Active app: \(app)" + (focus.windowTitle.map { " — window \"\($0)\"" } ?? ""))
        }
        if let blockedReason {
            lines.append("Screen: not read; the user's privacy settings block it right now (\(blockedReason)).")
        }
        if let selection = focus.selectedText, !selection.isEmpty {
            lines += ["", "Selected text, probably what the message is about:", "\"\"\"", Self.clipped(selection, 4000), "\"\"\""]
        }
        if !screenText.isEmpty {
            lines += ["", "Text in the front window (OCR, may contain errors):", Self.clipped(screenText, 3000)]
        }
        if !recentStates.isEmpty {
            lines += ["", "Recent screens, oldest first:"]
            format.dateFormat = "HH:mm"
            for state in recentStates.suffix(4) {
                let title = state.windowTitle.map { " — \"\($0)\"" } ?? ""
                lines.append("- \(format.string(from: state.lastSeen)) \(state.appName ?? "Unknown app")\(title):")
                lines.append("  " + Self.clipped(state.text, 500).replacing("\n", with: " ⏎ "))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func clipped(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : text.prefix(limit) + "…"
    }
}
