//! 外壳自己的文字：菜单、对话框、窗口标题。页面里的文字由页面给出。
//!
//! 译文在编译时嵌入，来源与生成办法见 `scripts/node/export-shell-strings.mjs`。

use std::sync::OnceLock;

use jiff::Timestamp;
use serde::Deserialize;

/// 界面语言。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Language {
    ZhHans,
    #[default]
    En,
    Ja,
}

impl Language {
    /// 语言标签（`zh-Hans`、`ja-JP`、`zh-Hant-TW`）对应的界面语言；没有这种语言时是 `None`。
    pub fn from_tag(tag: &str) -> Option<Self> {
        let language = tag.split(['-', '_']).next()?;
        [("zh", Self::ZhHans), ("en", Self::En), ("ja", Self::Ja)]
            .into_iter()
            .find_map(|(code, value)| language.eq_ignore_ascii_case(code).then_some(value))
    }

    /// 按用户在系统里排的次序，第一种有译文的语言；都没有时用英文。
    pub fn preferred<'a>(tags: impl IntoIterator<Item = &'a str>) -> Self {
        tags.into_iter().find_map(Self::from_tag).unwrap_or_default()
    }

    pub fn tag(self) -> &'static str {
        match self {
            Self::ZhHans => "zh-Hans",
            Self::En => "en",
            Self::Ja => "ja",
        }
    }

    pub fn strings(self) -> &'static Strings {
        static ZH_HANS: OnceLock<Strings> = OnceLock::new();
        static EN: OnceLock<Strings> = OnceLock::new();
        static JA: OnceLock<Strings> = OnceLock::new();
        let (cell, source) = match self {
            Self::ZhHans => (&ZH_HANS, include_str!("../strings/zh-Hans.json")),
            Self::En => (&EN, include_str!("../strings/en.json")),
            Self::Ja => (&JA, include_str!("../strings/ja.json")),
        };
        cell.get_or_init(|| Strings::parse(source).expect("the embedded strings match the fields below"))
    }
}

/// 全部文字。字段与 `strings/source.json` 里的一一对应，多了少了都解析不过。
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Strings {
    pub startup_failed: String,
    pub recording: String,
    pub paused: String,
    pub permission_missing: String,
    pub starting: String,
    pub not_started: String,
    pub generation_off: String,
    pub generated_until: String,

    pub pause: String,
    pub resume: String,
    pub open: String,
    pub ask: String,
    pub settings: String,
    pub quit: String,
    pub continue_setup: String,
    pub update_to: String,
    pub update_failed: String,
    pub update_failed_detail: String,
    pub open_downloads: String,
    pub dismiss: String,

    pub action_grant_screen_recording: String,
    pub action_relaunch: String,
    pub action_open_status: String,
    pub action_open_model_settings: String,
    pub action_open_devices: String,
    pub action_reveal_config: String,
    pub action_open_downloads: String,
    pub action_open_assistant_settings: String,

    pub issue_startup: String,
    pub issue_config: String,
    pub issue_screen_recording: String,
    pub issue_capture_failing: String,
    pub issue_detail: String,
    pub issue_model_not_configured: String,
    pub issue_model_not_confirmed: String,
    pub issue_model_unavailable: String,
    pub issue_generation_failing: String,
    pub issue_hot_key: String,
    pub issue_unknown: String,

    pub hub_unreachable: String,
    pub hub_unreachable_reason: String,
    pub hub_adopting: String,
    pub hub_upgrading: String,
    pub hub_restarting: String,
    pub hub_missing_executable: String,
    pub hub_adoption_failed: String,
    pub hub_database_in_use: String,
    pub hub_upgrade_failed: String,
    pub hub_disk_space: String,
    pub hub_rejected: String,
    pub hub_incompatible: String,
    pub hub_legacy_data: String,
    pub remote_unreachable: String,
    pub remote_needs_pairing: String,
    pub remote_identity_changed: String,

    ago_now: String,
    ago_minute: String,
    ago_minutes: String,
    ago_hour: String,
    ago_hours: String,
    ago_yesterday: String,
    ago_days: String,

    pub window_settings: String,
    pub window_onboarding: String,
    pub window_join: String,

    pub update_confirm: String,
    pub update_confirm_detail: String,
    pub update: String,
    pub cancel: String,

    pub menu_about: String,
    pub menu_hide: String,
    pub menu_hide_others: String,
    pub menu_show_all: String,
    pub menu_edit: String,
    pub menu_undo: String,
    pub menu_redo: String,
    pub menu_cut: String,
    pub menu_copy: String,
    pub menu_paste: String,
    pub menu_select_all: String,
    pub menu_window: String,
    pub menu_minimize: String,
    pub menu_zoom: String,
    pub menu_close: String,

    pub shutdown_reason: String,
}

#[derive(Deserialize)]
struct Source {
    strings: serde_json::Map<String, serde_json::Value>,
    /// Windows 上说法不同的（"这台 Mac"之类）。
    windows: serde_json::Map<String, serde_json::Value>,
}

impl Strings {
    fn parse(source: &str) -> serde_json::Result<Self> {
        Self::parse_for(source, cfg!(windows))
    }

    fn parse_for(source: &str, windows: bool) -> serde_json::Result<Self> {
        let mut source: Source = serde_json::from_str(source)?;
        if windows {
            source.strings.extend(source.windows);
        }
        serde_json::from_value(source.strings.into())
    }

    /// 某个时刻距今多久，用在句子里（"记忆整理到 3 分钟前"）。时钟往回调过时当作刚刚。
    pub fn ago(&self, time: Timestamp, now: Timestamp) -> String {
        let minutes = now.duration_since(time).as_mins();
        let hours = minutes / 60;
        match (minutes, hours) {
            (..1, _) => self.ago_now.clone(),
            (1, _) => self.ago_minute.clone(),
            (..60, _) => fill(&self.ago_minutes, &[&minutes.to_string()]),
            (_, 1) => self.ago_hour.clone(),
            (_, ..24) => fill(&self.ago_hours, &[&hours.to_string()]),
            (_, ..48) => self.ago_yesterday.clone(),
            _ => fill(&self.ago_days, &[&(hours / 24).to_string()]),
        }
    }
}

/// 把 `{0}`、`{1}` 换成参数。参数里的花括号原样保留，不会再被当成占位符。
pub fn fill(text: &str, arguments: &[&str]) -> String {
    let mut result = String::with_capacity(text.len() + arguments.iter().map(|argument| argument.len()).sum::<usize>());
    let mut rest = text;
    while let Some(start) = rest.find('{') {
        let (before, from) = rest.split_at(start);
        result.push_str(before);
        let placeholder = from.find('}').and_then(|end| {
            let argument = arguments.get(from[1..end].parse::<usize>().ok()?)?;
            Some((argument, end + 1))
        });
        match placeholder {
            Some((argument, length)) => {
                result.push_str(argument);
                rest = &from[length..];
            }
            None => {
                result.push('{');
                rest = &from[1..];
            }
        }
    }
    result.push_str(rest);
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALL: [Language; 3] = [Language::ZhHans, Language::En, Language::Ja];

    #[test]
    fn every_language_has_every_string_on_both_platforms() {
        for language in ALL {
            assert!(!language.strings().open.is_empty());
        }
        for source in [
            include_str!("../strings/zh-Hans.json"),
            include_str!("../strings/en.json"),
            include_str!("../strings/ja.json"),
        ] {
            let mac = Strings::parse_for(source, false).unwrap();
            let windows = Strings::parse_for(source, true).unwrap();
            assert!(mac.remote_unreachable.contains("Mac"));
            assert!(!windows.remote_unreachable.contains("Mac"));
            assert!(!windows.window_join.contains("Mac"));
            assert!(!windows.update_confirm_detail.contains("Homebrew"));
        }
    }

    #[test]
    fn languages_are_recognized_from_system_tags() {
        assert_eq!(Language::from_tag("zh-Hant-TW"), Some(Language::ZhHans));
        assert_eq!(Language::from_tag("ja-JP"), Some(Language::Ja));
        assert_eq!(Language::from_tag("en_US"), Some(Language::En));
        assert_eq!(Language::from_tag("fr-FR"), None);
        assert_eq!(Language::from_tag(""), None);
        assert_eq!(Language::preferred(["fr-FR", "ja-JP", "en-US"]), Language::Ja);
        assert_eq!(Language::preferred(["fr-FR"]), Language::En);
        for language in ALL {
            assert_eq!(Language::from_tag(language.tag()), Some(language));
        }
    }

    #[test]
    fn arguments_are_inserted_once_and_verbatim() {
        assert_eq!(fill("v{0} → {1}", &["1.2", "{0}"]), "v1.2 → {0}");
        assert_eq!(fill("{1}：{0}", &["a", "b"]), "b：a");
        assert_eq!(fill("50% {x} {9} {", &["a"]), "50% {x} {9} {");
    }

    #[test]
    fn elapsed_time_reads_naturally() {
        let now: Timestamp = "2026-12-27T12:00:00Z".parse().unwrap();
        let strings = Language::En.strings();
        let ago = |seconds: i64| strings.ago(now - jiff::SignedDuration::from_secs(seconds), now);
        assert_eq!(ago(-600), "just now");
        assert_eq!(ago(59), "just now");
        assert_eq!(ago(60), "1 minute ago");
        assert_eq!(ago(59 * 60 + 59), "59 minutes ago");
        assert_eq!(ago(3600), "1 hour ago");
        assert_eq!(ago(23 * 3600), "23 hours ago");
        assert_eq!(ago(25 * 3600), "yesterday");
        assert_eq!(ago(3 * 86400), "3 days ago");
        assert_eq!(Language::ZhHans.strings().ago(now - jiff::SignedDuration::from_mins(3), now), "3 分钟前");
    }
}
