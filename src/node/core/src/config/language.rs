//! 支持的语言。

/// 界面与新写入的记忆使用的语言。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Language {
    #[default]
    ZhHans,
    En,
    Ja,
}

impl Language {
    pub const ALL: [Self; 3] = [Self::ZhHans, Self::En, Self::Ja];

    pub const fn tag(self) -> &'static str {
        match self {
            Self::ZhHans => "zh-Hans",
            Self::En => "en",
            Self::Ja => "ja",
        }
    }

    /// 把语言标签（`ja-JP`、`en-GB`、`zh_CN`）归到支持的语言。繁体中文与其他语言返回 `None`。
    pub fn from_tag(tag: &str) -> Option<Self> {
        let tag = tag.to_ascii_lowercase().replace('_', "-");
        let mut parts = tag.split('-');
        match parts.next()? {
            "ja" => Some(Self::Ja),
            "en" => Some(Self::En),
            "zh" => {
                let rest: Vec<&str> = parts.collect();
                let traditional = rest.contains(&"hant")
                    || (["tw", "hk", "mo"].iter().any(|region| rest.contains(region)) && !rest.contains(&"hans"));
                (!traditional).then_some(Self::ZhHans)
            }
            _ => None,
        }
    }

    /// 第一次启动时的记忆语言：按系统的首选语言决定一次，之后保存下来，不再跟随系统变化。
    pub fn initial(preferred: &[String]) -> Self {
        preferred.first().and_then(|tag| Self::from_tag(tag)).unwrap_or_default()
    }

    /// 界面跟随系统时的语言：系统的首选语言里第一个支持的，都不支持时用英文。
    pub fn for_interface(preferred: &[String]) -> Self {
        preferred.iter().find_map(|tag| Self::from_tag(tag)).unwrap_or(Self::En)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tags(list: &[&str]) -> Vec<String> {
        list.iter().map(|tag| (*tag).to_owned()).collect()
    }

    #[test]
    fn tags_map_to_the_supported_languages() {
        for (tag, language) in [
            ("ja-JP", Some(Language::Ja)),
            ("en-GB", Some(Language::En)),
            ("zh-Hans-CN", Some(Language::ZhHans)),
            ("zh_CN", Some(Language::ZhHans)),
            ("zh", Some(Language::ZhHans)),
            ("zh-Hans-HK", Some(Language::ZhHans)),
            ("zh-Hant-TW", None),
            ("zh-HK", None),
            ("fr-FR", None),
            ("", None),
        ] {
            assert_eq!(Language::from_tag(tag), language, "{tag}");
        }
        for language in Language::ALL {
            assert_eq!(Language::from_tag(language.tag()), Some(language));
        }
    }

    #[test]
    fn the_initial_memory_language_looks_only_at_the_first_preference() {
        assert_eq!(Language::initial(&tags(&["ja-JP", "en-US"])), Language::Ja);
        assert_eq!(Language::initial(&tags(&["zh-Hans-JP", "ja-JP"])), Language::ZhHans);
        assert_eq!(Language::initial(&tags(&["fr-FR", "ja-JP"])), Language::ZhHans);
        assert_eq!(Language::initial(&[]), Language::ZhHans);
    }

    #[test]
    fn the_interface_uses_the_first_supported_preference() {
        assert_eq!(Language::for_interface(&tags(&["fr-FR", "ja-JP"])), Language::Ja);
        assert_eq!(Language::for_interface(&tags(&["zh-HK", "ja"])), Language::Ja);
        assert_eq!(Language::for_interface(&tags(&["zh-Hant-TW"])), Language::En);
    }
}
