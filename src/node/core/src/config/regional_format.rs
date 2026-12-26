//! 日期与数字的写法：语言跟随界面，地区与时制跟随系统。

use super::Language;

/// 系统的地区，以及写时刻用 12 还是 24 小时制。不知道的部分按语言的习惯。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RegionalFormat {
    /// 地区的代码：`GB`、`419`。
    region: Option<String>,
    /// 小时怎样数，Unicode 的 `hc` 的值。
    hour_cycle: Option<&'static str>,
}

impl RegionalFormat {
    /// `region` 是地区的代码，`time_format` 是系统写时刻用的格式（`HH:mm`、`h:mm tt`）。认不出的当作不知道。
    pub fn new(region: &str, time_format: &str) -> Self {
        let region = is_region(region).then(|| region.to_ascii_uppercase());
        Self { region, hour_cycle: hour_cycle(time_format) }
    }

    /// 用这个语言写日期与数字时的 BCP 47 标签，例如 `en-GB-u-ca-gregory-hc-h23`。
    ///
    /// 历法总是公历：月历与"哪一天"都按公历计算，而有的地区（泰国、沙特阿拉伯）不写明就会换成别的。
    pub fn tag(&self, language: Language) -> String {
        let region = self.region.as_ref().map(|region| format!("-{region}")).unwrap_or_default();
        let hour_cycle = self.hour_cycle.map(|cycle| format!("-hc-{cycle}")).unwrap_or_default();
        format!("{}{region}-u-ca-gregory{hour_cycle}", language.tag())
    }
}

/// 两个字母或三位数字。
fn is_region(code: &str) -> bool {
    match code.len() {
        2 => code.bytes().all(|byte| byte.is_ascii_alphabetic()),
        3 => code.bytes().all(|byte| byte.is_ascii_digit()),
        _ => false,
    }
}

/// 格式里第一个表示小时的字母，两个系统的写法相同。引号里的是照写的文字。
fn hour_cycle(time_format: &str) -> Option<&'static str> {
    let mut is_quoted = false;
    time_format.chars().find_map(|character| {
        is_quoted ^= character == '\'';
        match character {
            _ if is_quoted => None,
            'K' => Some("h11"),
            'h' => Some("h12"),
            'H' => Some("h23"),
            'k' => Some("h24"),
            _ => None,
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dates_follow_the_region_and_clock_of_the_system() {
        for (region, time_format, tag) in [
            ("GB", "HH:mm", "en-GB-u-ca-gregory-hc-h23"),
            ("US", "h:mm tt", "en-US-u-ca-gregory-hc-h12"),
            ("419", "h a", "en-419-u-ca-gregory-hc-h12"),
            // 只知道一部分，或都不知道。
            ("jp", "", "en-JP-u-ca-gregory"),
            ("", "H:mm:ss", "en-u-ca-gregory-hc-h23"),
            ("", "", "en-u-ca-gregory"),
            // 不是地区代码的不能写进标签：标签不合法，整个界面都写不出日期。
            ("English", "?", "en-u-ca-gregory"),
            ("4a9", "", "en-u-ca-gregory"),
            ("日本", "", "en-u-ca-gregory"),
        ] {
            assert_eq!(RegionalFormat::new(region, time_format).tag(Language::En), tag);
        }
        let japan = RegionalFormat::new("JP", "H:mm");
        assert_eq!(
            Language::ALL.map(|language| japan.tag(language)),
            ["zh-Hans-JP-u-ca-gregory-hc-h23", "en-JP-u-ca-gregory-hc-h23", "ja-JP-u-ca-gregory-hc-h23",]
        );
    }

    #[test]
    fn the_clock_is_read_from_the_first_hour_in_the_format() {
        for (time_format, expected) in [
            // macOS 的 "j" 模板在几个地区得到的，前两个是用户改过时制的。
            ("aK時", Some("h11")),
            ("Bh时", Some("h12")),
            ("h a", Some("h12")),
            ("HH", Some("h23")),
            ("H時", Some("h23")),
            // Windows 的写法。
            ("tt h:mm", Some("h12")),
            ("HH'h'mm", Some("h23")),
            ("'Kl.' H.mm", Some("h23")),
            ("k:mm", Some("h24")),
            ("mm:ss", None),
            ("", None),
        ] {
            assert_eq!(hour_cycle(time_format), expected, "{time_format}");
        }
    }
}
