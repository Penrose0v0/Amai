@testable import AmaiCore
import Foundation
import Testing

private struct FakeLive: LiveContextReading {
    var snapshot = FocusSnapshot(appName: "Notes", bundleId: "com.apple.Notes", windowTitle: "Plan", accessibilityGranted: true)
    var text: Result<String, LiveContextError> = .success("")
    var recent: [RecentTextState] = []

    func focus() async -> FocusSnapshot { snapshot }
    func screen(_ scope: ScreenScope, maxAge: TimeInterval, maxHeight: Int) async throws -> ScreenImage { throw LiveContextError.unavailable("") }
    func screenText(_ scope: ScreenScope, maxAge: TimeInterval) async throws -> String { try text.get() }
    func recentStates() async -> [RecentTextState] { recent }
}

@Suite("live context leaves the device only after the egress gate")
struct ScreenedContextTests {
    private let secret = "sk-ant-api03-" + String(repeating: "A", count: 40)

    @Test("secrets are replaced and L4 lines withheld, in every part")
    func screened() async {
        var live = FakeLive()
        live.text = .success("deploy notes\nANTHROPIC key \(secret)\nmy password is hunter2")
        live.snapshot.selectedText = "token \(secret)"
        live.snapshot.windowTitle = "title \(secret)"
        live.recent = [RecentTextState(firstSeen: Date(), lastSeen: Date(), appName: "Terminal", windowTitle: "zsh \(secret)", text: "export KEY=\(secret)", source: .ocr)]
        let context = await ScreenedContext.read(live)
        for text in [context.screenText, context.focus.selectedText, context.focus.windowTitle, context.recentStates.first?.text, context.recentStates.first?.windowTitle] {
            #expect(text?.isEmpty == false && text?.contains(secret) == false)
        }
        #expect(context.screenText.contains("deploy notes") && context.screenText.contains(EgressGate.withheldLine) && !context.screenText.contains("hunter2"))
        #expect(!context.rulesVersion.isEmpty && context.focus.appName == "Notes" && context.blockedReason == nil)
    }

    @Test("everything on a password manager's window is withheld")
    func passwordManager() async {
        var live = FakeLive()
        live.snapshot = FocusSnapshot(appName: "1Password", bundleId: "com.1password.1password", windowTitle: "Vault", accessibilityGranted: true)
        live.text = .success("GitHub\nuser octocat")
        let context = await ScreenedContext.read(live)
        #expect(!context.screenText.contains("octocat") && context.focus.windowTitle?.contains("Vault") == false)
    }

    @Test("the focus read before the panel opened is used; what cannot be read is left out")
    func givenFocus() async {
        var live = FakeLive()
        live.text = .failure(.blocked(reason: "excludedApp"))
        let given = FocusSnapshot(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "News", selectedText: "hello", accessibilityGranted: true)
        var context = await ScreenedContext.read(live, focus: given)
        #expect(context.focus == given && context.screenText.isEmpty && context.blockedReason == "excludedApp")
        live.text = .failure(.screenRecordingDenied)
        context = await ScreenedContext.read(live, focus: given)
        #expect(context.blockedReason == nil && context.screenText.isEmpty)
    }

    @Test("the text that goes with a question names the device, the window, the selection and the recent screens")
    func promptText() throws {
        let zone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let time = try #require(ISO8601DateFormatter().date(from: "2026-12-27T01:05:00Z"))
        var context = ScreenedContext(
            time: time, timeZone: zone,
            focus: FocusSnapshot(appName: "Safari", windowTitle: "News", selectedText: "hello", accessibilityGranted: true), screenText: "line one\nline two",
            recentStates: [RecentTextState(firstSeen: time, lastSeen: time.addingTimeInterval(-120), appName: nil, windowTitle: "zsh", text: "make\nok", source: .ocr)]
        )
        #expect(context.promptText(device: "Pro") == """
        Time: 2026-12-27 10:05 (Sun), Asia/Tokyo
        Device: Pro
        Active app: Safari — window "News"

        Selected text, probably what the message is about:
        \"\"\"
        hello
        \"\"\"

        Text in the front window (OCR, may contain errors):
        line one
        line two

        Recent screens, oldest first:
        - 10:03 Unknown app — "zsh":
          make ⏎ ok
        """)
        context.screenText = String(repeating: "x", count: 5000)
        #expect(context.promptText(device: nil).contains(String(repeating: "x", count: 3000) + "…"))
        context = ScreenedContext(time: time, timeZone: zone, focus: FocusSnapshot(), blockedReason: "excludedApp")
        #expect(context.promptText(device: nil) == "Time: 2026-12-27 10:05 (Sun), Asia/Tokyo\nScreen: not read; the user's privacy settings block it right now (excludedApp).")
    }
}
