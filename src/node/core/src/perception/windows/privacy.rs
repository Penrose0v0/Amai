//! 逐个窗口的隐私判定：一次采集里哪些窗口必须被抹掉。
//!
//! **fail-closed**：窗口的所属应用解析不出来，或者有规则要看标题而标题读不到，一律按排除处理。
//! 被排除的窗口不产生任何窗口数据，只在清单里留下可见区域，由截图在任何后续处理之前涂黑。

use std::collections::HashSet;
use std::sync::LazyLock;

use serde::{Deserialize, Serialize};
use unicode_normalization::UnicodeNormalization;

use crate::perception::privacy::{AppIds, ExcludedApps};
use crate::platform::{RawWindow, WindowListSnapshot};

/// 某个应用里标题含指定文字的窗口不采集。
///
/// 两个条件都留空的规则匹配所有窗口：宁可多排除。设置界面应当拒绝保存这样的规则。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowPrivacyRule {
    /// 只对这个应用生效；`None` 表示任何应用。
    #[serde(rename = "bundleId", default, skip_serializing_if = "Option::is_none")]
    pub app_id: Option<String>,
    /// 标题包含这段文字即命中（不分大小写与全半角）。留空表示这个应用的所有窗口。
    #[serde(default)]
    pub title_contains: String,
}

impl WindowPrivacyRule {
    fn applies_to(&self, app_id: Option<&str>) -> bool {
        match &self.app_id {
            None => true,
            Some(rule) => app_id.is_some_and(|id| AppIds::from_iter([rule]).contains(id)),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WindowDecision {
    Allowed,
    Excluded(WindowExclusionReason),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WindowExclusionReason {
    ExcludedApp,
    TitleRule,
    PrivateBrowsing,
    /// 判定不了：窗口的归属读不到，或有规则依赖的标题读不到。
    Undetermined,
}

#[derive(Clone, Debug, PartialEq)]
pub struct WindowPrivacyPolicy {
    /// 整个应用都不采集：用户排除的应用，以及 Amai 自己。
    pub excluded_apps: ExcludedApps,
    pub rules: Vec<WindowPrivacyRule>,
    pub excludes_private_browsing: bool,
}

impl WindowPrivacyPolicy {
    pub fn decide(&self, window: &RawWindow) -> WindowDecision {
        if !window.is_owner_known {
            return WindowDecision::Excluded(WindowExclusionReason::Undetermined);
        }
        self.decide_title(window.app_id.as_deref(), window.app_name.as_deref(), window.title.as_deref())
    }

    /// 清单里要排除的窗口。
    pub fn excluded_ids(&self, snapshot: &WindowListSnapshot) -> HashSet<u32> {
        let is_excluded = |window: &&RawWindow| self.decide(window) != WindowDecision::Allowed;
        snapshot.windows.iter().filter(is_excluded).map(|window| window.window_id).collect()
    }

    /// 归属已知的窗口。`title` 为 `None` 表示读不到，不是空标题。
    pub fn decide_title(&self, app_id: Option<&str>, app_name: Option<&str>, title: Option<&str>) -> WindowDecision {
        use WindowExclusionReason::{ExcludedApp, PrivateBrowsing as Private, TitleRule, Undetermined};
        if self.excluded_apps.contains(app_id, app_name) {
            return WindowDecision::Excluded(ExcludedApp);
        }
        let needles: Vec<String> =
            self.rules.iter().filter(|rule| rule.applies_to(app_id)).map(|rule| fold(&rule.title_contains)).collect();
        // 不看标题的规则先判，读不到标题也能生效。
        if needles.iter().any(String::is_empty) {
            return WindowDecision::Excluded(TitleRule);
        }
        let checks_private = self.checks_private_browsing(app_id);
        if needles.is_empty() && !checks_private {
            return WindowDecision::Allowed;
        }
        let Some(title) = title.map(fold) else {
            return WindowDecision::Excluded(Undetermined);
        };
        if needles.iter().any(|needle| title.contains(needle)) {
            return WindowDecision::Excluded(TitleRule);
        }
        if checks_private && PrivateBrowsing::marks(&title) {
            return WindowDecision::Excluded(Private);
        }
        WindowDecision::Allowed
    }

    /// 这个应用的窗口要不要按标题识别无痕浏览。
    pub fn checks_private_browsing(&self, app_id: Option<&str>) -> bool {
        self.excludes_private_browsing && app_id.is_some_and(PrivateBrowsing::is_browser)
    }
}

/// 比较前的归一化：不分大小写与全半角。
fn fold(text: &str) -> String {
    text.trim().nfkc().collect::<String>().to_lowercase()
}

/// 按窗口标题识别浏览器的无痕 / 隐私浏览窗口。
///
/// **尽力而为，会漏判**：系统没有公开的接口能问出一个窗口是不是无痕窗口，这里只认各浏览器写在标题里的字样
/// （中、英、日的常见写法）。浏览器换了界面语言、改了写法、不把这个状态写进标题，或不在名单里时识别不到；
/// 普通窗口里标题含这些字样的页面也会被排除（偏向多排除）。需要保证时应把整个浏览器加入排除列表。
pub struct PrivateBrowsing;

/// 只对浏览器识别：别的应用里标题碰巧含这些字样的窗口不受影响。
static BROWSERS: LazyLock<AppIds> = LazyLock::new(|| {
    let macos = [
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev",
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "com.brave.Browser.nightly",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "com.operasoftware.OperaGX",
        "company.thebrowser.Browser",
        "company.thebrowser.dia",
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "org.torproject.torbrowser",
        "app.zen-browser.zen",
        "com.duckduckgo.macos.browser",
        "com.kagi.kagimacOS",
        "com.naver.Whale",
        "ru.yandex.desktop.yandex-browser",
    ];
    let windows = [
        // Chrome 的各个通道与 Chromium 用同一个文件名；Opera（含 GX）、Firefox（含开发版与 Tor Browser）同理。
        "chrome.exe",
        "msedge.exe",
        "brave.exe",
        "vivaldi.exe",
        "opera.exe",
        "firefox.exe",
        "zen.exe",
        "whale.exe",
        // Yandex 浏览器。
        "browser.exe",
        // 只有打包应用的浏览器，包名取自 winget 清单。
        "TheBrowserCompany.Arc",
        "DuckDuckGo.DesktopBrowser",
        // Firefox 的 MSIX 与商店版（gecko 的 repackage-msix：identity-name）。
        "Mozilla.MozillaFirefox",
        "Mozilla.MozillaFirefoxBeta",
        "Mozilla.MozillaFirefoxDevedition",
        "Mozilla.MozillaFirefoxNightly",
        "Mozilla.Firefox",
        "Mozilla.FirefoxBeta",
        "Mozilla.FirefoxDevedition",
        "Mozilla.FirefoxNightly",
    ];
    macos.into_iter().chain(windows).collect()
});

static MARKERS: LazyLock<Vec<String>> = LazyLock::new(|| {
    [
        // Chromium 系：Chrome「(Incognito)」、Edge「InPrivate」、Brave / Vivaldi / Opera「(Private)」。
        "incognito",
        "inprivate",
        "(private)",
        "private window",
        "private browsing",
        "private tab",
        // Safari、Firefox 的英文写法里破折号后面的"Private"。
        "— private",
        "private —",
        "无痕",
        "無痕",
        "隐身",
        "隱身",
        "隐私浏览",
        "隱私瀏覽",
        "私密浏览",
        "私密瀏覽",
        "隐私窗口",
        "隱私視窗",
        "シークレット",
        "プライベートブラウズ",
        "プライベートブラウジング",
        "プライベートウインドウ",
        "プライベートウィンドウ",
        "プライベートタブ",
    ]
    .iter()
    .map(|marker| fold(marker))
    .collect()
});

impl PrivateBrowsing {
    pub fn is_browser(app_id: &str) -> bool {
        BROWSERS.contains(app_id)
    }

    /// `title` 已经归一化。
    fn marks(title: &str) -> bool {
        MARKERS.iter().any(|marker| title.contains(marker))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use WindowExclusionReason::{ExcludedApp, PrivateBrowsing as Private, TitleRule, Undetermined};

    fn policy(rules: Vec<WindowPrivacyRule>) -> WindowPrivacyPolicy {
        WindowPrivacyPolicy { excluded_apps: ExcludedApps::default(), rules, excludes_private_browsing: true }
    }

    fn rule(app_id: Option<&str>, title_contains: &str) -> WindowPrivacyRule {
        WindowPrivacyRule { app_id: app_id.map(Into::into), title_contains: title_contains.into() }
    }

    fn decide(policy: &WindowPrivacyPolicy, app_id: &str, title: Option<&str>) -> Option<WindowExclusionReason> {
        match policy.decide_title(Some(app_id), Some("Editor"), title) {
            WindowDecision::Allowed => None,
            WindowDecision::Excluded(reason) => Some(reason),
        }
    }

    #[test]
    fn excluded_apps_are_matched_by_id_or_name() {
        let policy = WindowPrivacyPolicy {
            excluded_apps: ExcludedApps::new(["com.example.vault"], ["Secret Notes"]),
            ..policy(vec![])
        };
        assert_eq!(decide(&policy, "COM.Example.Vault", Some("x")), Some(ExcludedApp));
        assert_eq!(decide(&policy, "com.example.editor", Some("x")), None);
        // 按名字排除的应用，没有（或不知道）应用标识也能认出来。
        let by_name = policy.decide_title(None, Some("secret notes"), Some("x"));
        assert_eq!(by_name, WindowDecision::Excluded(ExcludedApp));
    }

    #[test]
    fn title_rules_ignore_case_and_width_and_stay_within_their_app() {
        let policy = policy(vec![rule(Some("com.example.mail"), "Payroll"), rule(None, "体检报告")]);
        assert_eq!(decide(&policy, "com.example.mail", Some("Re: payroll — March")), Some(TitleRule));
        assert_eq!(decide(&policy, "com.example.mail", Some("ＰＡＹＲＯＬＬ")), Some(TitleRule));
        assert_eq!(decide(&policy, "com.example.mail", Some("Lunch")), None);
        assert_eq!(decide(&policy, "com.example.editor", Some("payroll.txt")), None);
        assert_eq!(decide(&policy, "com.example.editor", Some("2026 体检报告.pdf")), Some(TitleRule));
        let without_id = policy.decide_title(None, None, Some("体检报告"));
        assert_eq!(without_id, WindowDecision::Excluded(TitleRule));
    }

    #[test]
    fn a_rule_without_a_title_excludes_the_whole_app_even_when_titles_are_unreadable() {
        let policy = policy(vec![rule(Some("com.example.bank"), "  ")]);
        assert_eq!(decide(&policy, "com.example.bank", None), Some(TitleRule));
        assert_eq!(decide(&policy, "com.example.bank", Some("Anything")), Some(TitleRule));
        assert_eq!(decide(&policy, "com.example.editor", None), None);
    }

    #[test]
    fn unreadable_titles_exclude_the_window_whenever_a_rule_depends_on_them() {
        let scoped = policy(vec![rule(Some("com.example.mail"), "Payroll")]);
        assert_eq!(decide(&scoped, "com.example.mail", None), Some(Undetermined));
        // 没有规则要看这个应用的标题：读不到不影响判定。空标题是读到了，不是读不到。
        assert_eq!(decide(&scoped, "com.example.editor", None), None);
        assert_eq!(decide(&scoped, "com.example.mail", Some("")), None);
        assert_eq!(decide(&policy(vec![rule(None, "secret")]), "com.example.editor", None), Some(Undetermined));
        for browser in ["com.google.Chrome", "msedge.exe"] {
            assert_eq!(decide(&policy(vec![]), browser, None), Some(Undetermined));
        }
    }

    #[test]
    fn a_window_whose_owner_is_unknown_is_excluded_before_anything_else() {
        let policy = WindowPrivacyPolicy { excludes_private_browsing: false, ..policy(vec![]) };
        let mut window = crate::perception::windows::fixtures::window(1, crate::geometry::Rect::default());
        window.app_id = None;
        // 解析出了应用、只是没有应用标识（没有打包的程序）：不算判定失败。
        assert_eq!(policy.decide(&window), WindowDecision::Allowed);
        window.is_owner_known = false;
        assert_eq!(policy.decide(&window), WindowDecision::Excluded(Undetermined));
    }

    #[test]
    fn private_browsing_windows_are_recognized_by_common_wordings() {
        let policy = policy(vec![]);
        for (app_id, title) in [
            ("com.google.Chrome", "New Tab - Google Chrome (Incognito)"),
            ("chrome.exe", "New Incognito tab - Google Chrome (Incognito)"),
            ("com.google.Chrome", "新标签页 - Google Chrome（无痕模式）"),
            ("com.google.Chrome", "新分頁 - Google Chrome (無痕模式)"),
            ("com.google.Chrome", "新しいタブ - Google Chrome（シークレット）"),
            ("com.google.Chrome", "新しいタブ - Google Chrome（ｼｰｸﾚｯﾄ）"),
            ("com.microsoft.edgemac", "New tab - [InPrivate] - Microsoft Edge"),
            ("msedge.exe", "新建标签页 - [InPrivate] - Microsoft Edge"),
            ("com.brave.Browser", "New Private Tab - Brave (Private)"),
            ("com.apple.Safari", "Private Browsing — Start Page"),
            ("com.apple.Safari", "无痕浏览 — 起始页"),
            ("com.apple.Safari", "プライベートブラウズ — スタートページ"),
            ("org.mozilla.firefox", "Example — Mozilla Firefox Private Browsing"),
            ("firefox.exe", "Mozilla Firefox 隐私浏览"),
            ("org.mozilla.firefox", "Mozilla Firefox プライベートブラウジング"),
            ("TheBrowserCompany.Arc_ttt1ap7aakyb4!Arc", "New Tab - Arc (Incognito)"),
        ] {
            assert_eq!(decide(&policy, app_id, Some(title)), Some(Private), "{app_id}: {title}");
        }
    }

    #[test]
    fn ordinary_browser_windows_and_other_apps_are_kept() {
        let on = policy(vec![]);
        assert_eq!(decide(&on, "com.google.Chrome", Some("Swift.org - Google Chrome")), None);
        assert_eq!(decide(&on, "com.apple.Safari", Some("Privacy Policy — Example")), None);
        assert_eq!(decide(&on, "com.example.editor", Some("incognito-notes.md")), None);
        // 偏向多排除：浏览器里标题含这些字样的普通页面也会被排除。
        let help = "What is Incognito mode? - Google Chrome";
        assert_eq!(decide(&on, "com.google.Chrome", Some(help)), Some(Private));
        let off = WindowPrivacyPolicy { excludes_private_browsing: false, ..policy(vec![]) };
        assert_eq!(decide(&off, "com.google.Chrome", Some("New Tab - Google Chrome (Incognito)")), None);
    }
}
