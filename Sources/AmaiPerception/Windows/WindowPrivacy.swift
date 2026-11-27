import Foundation

/// 窗口级排除规则：某个应用里标题含指定文字的窗口不采集。
///
/// 两个条件都留空的规则匹配所有窗口——这是 fail-closed 的结果（宁可多排除），设置界面应当拒绝保存这样的规则。
public struct WindowPrivacyRule: Codable, Sendable, Hashable {
    /// 只对这个应用生效；nil 表示任何应用。
    public var bundleId: String?
    /// 标题包含这段文字即命中（不区分大小写与全半角）。留空表示该应用的所有窗口。
    public var titleContains: String

    public init(bundleId: String? = nil, titleContains: String) {
        self.bundleId = bundleId
        self.titleContains = titleContains
    }

    func applies(toBundleId other: String?) -> Bool {
        guard let bundleId else { return true }
        guard let other else { return false }
        return bundleId.caseInsensitiveCompare(other) == .orderedSame
    }

    var needle: String { WindowPrivacyPolicy.fold(titleContains) }
}

public enum WindowPrivacyDecision: Sendable, Equatable {
    case allowed
    case excluded(WindowExclusionReason)
}

public enum WindowExclusionReason: String, Sendable, Equatable {
    case excludedApp
    case titleRule
    case privateBrowsing
    /// 判定不了（窗口的归属或标题读不到，而有规则依赖它）：按排除处理。
    case undetermined
}

/// 逐个窗口的隐私判定。与 `PrivacyPolicy`（决定整次采集做不做）互补：这里决定一次采集里哪些窗口必须被抹掉。
///
/// **fail-closed**：窗口的所属应用解析不出来，或者有规则要看标题而标题读不到，一律按排除处理。
///
/// 被排除的窗口不产生任何窗口快照与元数据（`WindowInventory` 里只留下它的可见区域，没有应用与标题），
/// 它在显示器截图上的可见区域要在文字识别和任何后续处理之前涂黑（`WindowRedaction.blackout`）。
public struct WindowPrivacyPolicy: Sendable, Equatable {
    /// 整个应用都不采集：应用自己的窗口、用户排除的应用。
    public var excludedBundleIds: Set<String>
    /// 按应用名排除（不区分大小写），与 `ExclusionListPolicy.excludedAppNames` 对应。
    public var excludedAppNames: Set<String>
    public var rules: [WindowPrivacyRule]
    /// 是否排除浏览器的无痕 / 隐私浏览窗口。
    public var excludesPrivateBrowsing: Bool
    /// 做无痕窗口识别的浏览器。只对这些应用按标题识别：别的应用里标题碰巧含"Incognito"的窗口不受影响。
    public var browserBundleIds: Set<String>

    public init(
        excludedBundleIds: Set<String> = ExclusionListPolicy.defaultExcludedBundleIds,
        excludedAppNames: Set<String> = [],
        rules: [WindowPrivacyRule] = [],
        excludesPrivateBrowsing: Bool = true,
        browserBundleIds: Set<String> = PrivateBrowsing.browserBundleIds
    ) {
        self.excludedBundleIds = excludedBundleIds
        self.excludedAppNames = Set(excludedAppNames.map { $0.lowercased() })
        self.rules = rules
        self.excludesPrivateBrowsing = excludesPrivateBrowsing
        self.browserBundleIds = browserBundleIds
    }

    /// 沿用整次采集的排除列表（`ExclusionListPolicy`），再加上应用自己的窗口与窗口级规则。
    public init(
        exclusions: ExclusionListPolicy, ownBundleIds: Set<String> = [], rules: [WindowPrivacyRule] = [],
        excludesPrivateBrowsing: Bool = true
    ) {
        self.init(
            excludedBundleIds: exclusions.excludedBundleIds.union(ownBundleIds),
            excludedAppNames: exclusions.excludedAppNames, rules: rules,
            excludesPrivateBrowsing: excludesPrivateBrowsing
        )
    }

    public func decision(for window: RawWindow) -> WindowPrivacyDecision {
        decision(
            isOwnerKnown: window.isOwnerKnown, bundleId: window.bundleId, appName: window.appName, title: window.title
        )
    }

    /// - Parameters:
    ///   - isOwnerKnown: 所属进程是否解析成了应用。false 时无法确认它不是被排除的应用。
    ///   - title: nil 表示读不到（不是空标题）。
    public func decision(
        isOwnerKnown: Bool, bundleId: String?, appName: String? = nil, title: String?
    ) -> WindowPrivacyDecision {
        guard isOwnerKnown else { return .excluded(.undetermined) }
        if let bundleId, excludedBundleIds.contains(where: { $0.caseInsensitiveCompare(bundleId) == .orderedSame }) {
            return .excluded(.excludedApp)
        }
        if let appName, excludedAppNames.contains(appName.lowercased()) { return .excluded(.excludedApp) }

        let applicable = rules.filter { $0.applies(toBundleId: bundleId) }
        // 不看标题的规则先判，读不到标题也能生效。
        if applicable.contains(where: { $0.needle.isEmpty }) { return .excluded(.titleRule) }
        let checksPrivateBrowsing = excludesPrivateBrowsing
            && bundleId.map { id in browserBundleIds.contains { $0.caseInsensitiveCompare(id) == .orderedSame } } == true
        guard !applicable.isEmpty || checksPrivateBrowsing else { return .allowed }

        guard let title else { return .excluded(.undetermined) }
        let folded = Self.fold(title)
        if applicable.contains(where: { folded.contains($0.needle) }) { return .excluded(.titleRule) }
        if checksPrivateBrowsing, PrivateBrowsing.isPrivate(foldedTitle: folded) { return .excluded(.privateBrowsing) }
        return .allowed
    }

    /// 比较前的归一化：不区分大小写与全半角。
    static func fold(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }
}

/// 按窗口标题识别浏览器的无痕 / 隐私浏览窗口。
///
/// **尽力而为，会漏判**：系统没有公开的接口能问出"这个窗口是不是无痕窗口"，这里只认各浏览器写在窗口标题里的字样
/// （中 / 英 / 日的常见写法）。以下情况识别不到：浏览器换了界面语言或改了写法；浏览器不把这个状态写进标题；
/// 不在 `browserBundleIds` 里的浏览器。普通窗口里标题含这些字样的页面也会被排除（偏向多排除）。
/// 这些字样没有逐个浏览器、逐个版本核对过，不能当作对无痕窗口的保证；需要保证时请把整个浏览器加入排除列表。
public enum PrivateBrowsing {
    public static let browserBundleIds: Set<String> = WebEngine.browsers.union([
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "com.brave.Browser.beta", "com.brave.Browser.nightly", "com.operasoftware.OperaGX",
        "com.duckduckgo.macos.browser", "app.zen-browser.zen", "org.torproject.torbrowser",
        "com.kagi.kagimacOS", "com.naver.Whale", "ru.yandex.desktop.yandex-browser",
    ])

    /// 标题里出现任意一个即视为无痕窗口。已按 `WindowPrivacyPolicy.fold` 归一化（小写、半角）。
    static let markers: [String] = [
        // Chromium 系：Chrome「(Incognito)」、Edge「InPrivate」、Brave / Vivaldi / Opera「(Private)」。
        "incognito", "inprivate", "(private)", "private window", "private browsing", "private tab",
        // Safari、Firefox 的英文写法里破折号后面的"Private"。
        "— private", "private —",
        "无痕", "無痕", "隐身", "隱身", "隐私浏览", "隱私瀏覽", "私密浏览", "私密瀏覽", "隐私窗口", "隱私視窗",
        "シークレット", "プライベートブラウズ", "プライベートブラウジング", "プライベートウインドウ", "プライベートウィンドウ",
        "プライベートタブ",
    ].map(WindowPrivacyPolicy.fold)

    public static func isPrivate(title: String) -> Bool {
        isPrivate(foldedTitle: WindowPrivacyPolicy.fold(title))
    }

    static func isPrivate(foldedTitle: String) -> Bool {
        markers.contains { foldedTitle.contains($0) }
    }
}
