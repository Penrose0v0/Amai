import CoreGraphics
import Foundation
import Testing
@testable import AmaiPerception

@Suite("WindowPrivacy")
struct WindowPrivacyTests {
    private func decide(
        _ policy: WindowPrivacyPolicy, bundle: String? = "com.example.editor", title: String? = "Notes",
        ownerKnown: Bool = true
    ) -> WindowPrivacyDecision {
        policy.decision(isOwnerKnown: ownerKnown, bundleId: bundle, title: title)
    }

    @Test("the default policy excludes the same password managers as the capture policy")
    func defaults() {
        let policy = WindowPrivacyPolicy()
        #expect(policy.excludedBundleIds == ExclusionListPolicy.defaultExcludedBundleIds)
        #expect(decide(policy, bundle: "com.1password.1password") == .excluded(.excludedApp))
        #expect(decide(policy, bundle: "COM.1Password.1Password") == .excluded(.excludedApp))
        #expect(decide(policy) == .allowed)
    }

    @Test("the window policy can be built from the capture policy's exclusion list, including app names")
    func fromExclusionList() {
        let exclusions = ExclusionListPolicy(excludedBundleIds: ["com.example.vault"], excludedAppNames: ["Secret Notes"])
        let policy = WindowPrivacyPolicy(exclusions: exclusions, ownBundleIds: ["com.example.self"])
        #expect(decide(policy, bundle: "com.example.vault") == .excluded(.excludedApp))
        #expect(decide(policy, bundle: "com.example.self") == .excluded(.excludedApp))
        // 按应用名排除的应用没有（或不知道）bundle id 也能认出来。
        #expect(policy.decision(isOwnerKnown: true, bundleId: nil, appName: "secret notes", title: "x") == .excluded(.excludedApp))
        #expect(policy.decision(isOwnerKnown: true, bundleId: "com.example.editor", appName: "Editor", title: "x") == .allowed)
        let window = RawWindow(windowId: 1, pid: 1, bundleId: "com.example.other", appName: "Secret Notes", title: "x", frame: .zero)
        #expect(policy.decision(for: window) == .excluded(.excludedApp))
    }

    @Test("title rules match by bundle id and a case- and width-insensitive substring")
    func titleRules() {
        let policy = WindowPrivacyPolicy(excludedBundleIds: [], rules: [
            WindowPrivacyRule(bundleId: "com.example.mail", titleContains: "Payroll"),
            WindowPrivacyRule(titleContains: "体检报告"),
        ])
        #expect(decide(policy, bundle: "com.example.mail", title: "Re: payroll — March") == .excluded(.titleRule))
        #expect(decide(policy, bundle: "com.example.mail", title: "ＰＡＹＲＯＬＬ") == .excluded(.titleRule))
        #expect(decide(policy, bundle: "com.example.mail", title: "Lunch") == .allowed)
        // 限定了应用的规则不影响别的应用。
        #expect(decide(policy, bundle: "com.example.editor", title: "payroll.txt") == .allowed)
        // 没有限定应用的规则对所有应用生效，包括没有 bundle id 的进程。
        #expect(decide(policy, bundle: "com.example.editor", title: "2026 体检报告.pdf") == .excluded(.titleRule))
        #expect(decide(policy, bundle: nil, title: "体检报告") == .excluded(.titleRule))
    }

    @Test("a rule with an empty title excludes every window of that app, even without a title")
    func emptyTitleRule() {
        let policy = WindowPrivacyPolicy(excludedBundleIds: [], rules: [
            WindowPrivacyRule(bundleId: "com.example.bank", titleContains: "  "),
        ])
        #expect(decide(policy, bundle: "com.example.bank", title: nil) == .excluded(.titleRule))
        #expect(decide(policy, bundle: "com.example.bank", title: "Anything") == .excluded(.titleRule))
        #expect(decide(policy, bundle: "com.example.editor", title: nil) == .allowed)
    }

    @Test("fail-closed: an unreadable title excludes the window whenever a rule depends on it")
    func unreadableTitle() {
        let scoped = WindowPrivacyPolicy(excludedBundleIds: [], rules: [
            WindowPrivacyRule(bundleId: "com.example.mail", titleContains: "Payroll"),
        ])
        #expect(decide(scoped, bundle: "com.example.mail", title: nil) == .excluded(.undetermined))
        // 没有规则要看这个应用的标题：读不到标题不影响判定。
        #expect(decide(scoped, bundle: "com.example.editor", title: nil) == .allowed)
        // 空标题是读到了，不是读不到。
        #expect(decide(scoped, bundle: "com.example.mail", title: "") == .allowed)

        let global = WindowPrivacyPolicy(excludedBundleIds: [], rules: [WindowPrivacyRule(titleContains: "secret")])
        #expect(decide(global, bundle: "com.example.editor", title: nil) == .excluded(.undetermined))

        let browsers = WindowPrivacyPolicy(excludedBundleIds: [])
        #expect(decide(browsers, bundle: "com.google.Chrome", title: nil) == .excluded(.undetermined))
    }

    @Test("fail-closed: an unresolved owner is excluded before anything else")
    func unresolvedOwner() {
        let policy = WindowPrivacyPolicy(excludedBundleIds: [], excludesPrivateBrowsing: false)
        #expect(decide(policy, bundle: nil, title: "Notes", ownerKnown: false) == .excluded(.undetermined))
        // 解析出了应用、只是没有 bundle id（非打包的程序）：不算判定失败。
        #expect(decide(policy, bundle: nil, title: "Notes", ownerKnown: true) == .allowed)
    }

    @Test(
        "private browsing windows are recognized by common title wordings",
        arguments: [
            ("com.google.Chrome", "New Tab - Google Chrome (Incognito)"),
            ("com.google.Chrome", "新标签页 - Google Chrome（无痕模式）"),
            ("com.google.Chrome", "新分頁 - Google Chrome (無痕模式)"),
            ("com.google.Chrome", "新しいタブ - Google Chrome（シークレット）"),
            ("com.microsoft.edgemac", "New tab - [InPrivate] - Microsoft Edge"),
            ("com.brave.Browser", "New Private Tab - Brave (Private)"),
            ("com.apple.Safari", "Private Browsing — Start Page"),
            ("com.apple.Safari", "无痕浏览 — 起始页"),
            ("com.apple.Safari", "プライベートブラウズ — スタートページ"),
            ("org.mozilla.firefox", "Example — Mozilla Firefox Private Browsing"),
            ("org.mozilla.firefox", "Mozilla Firefox 隐私浏览"),
            ("org.mozilla.firefox", "Mozilla Firefox プライベートブラウジング"),
        ]
    )
    func privateBrowsing(bundle: String, title: String) {
        #expect(decide(WindowPrivacyPolicy(excludedBundleIds: []), bundle: bundle, title: title) == .excluded(.privateBrowsing))
        #expect(PrivateBrowsing.isPrivate(title: title))
    }

    @Test("ordinary browser windows are kept; other apps are not checked for private-browsing wording")
    func notPrivate() {
        let policy = WindowPrivacyPolicy(excludedBundleIds: [])
        #expect(decide(policy, bundle: "com.google.Chrome", title: "Swift.org - Google Chrome") == .allowed)
        #expect(decide(policy, bundle: "com.apple.Safari", title: "Privacy Policy — Example") == .allowed)
        #expect(decide(policy, bundle: "com.example.editor", title: "incognito-notes.md") == .allowed)
        // 偏向多排除：浏览器里标题含这些字样的普通页面也会被排除。
        #expect(decide(policy, bundle: "com.google.Chrome", title: "What is Incognito mode? - Google Chrome") == .excluded(.privateBrowsing))
        // 关掉识别后不再排除。
        let off = WindowPrivacyPolicy(excludedBundleIds: [], excludesPrivateBrowsing: false)
        #expect(decide(off, bundle: "com.google.Chrome", title: "New Tab - Google Chrome (Incognito)") == .allowed)
    }
}
