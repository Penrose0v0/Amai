//! 配置文件里不能用的一项允许写什么：文件是手改的，只说哪一项不对，还得去查范围。

use std::fmt::Display;

use amai_contract::node::{ConfigProblem, ConfigRule as Rule, ConfigUnit as Unit};

use super::{Language, ScreenConfiguration, SpoolLimits};

/// `item` 是 [`super::Loaded::problems`] 里的写法。没有列在这里的说不出范围，只有它自己。
pub fn problem(item: &str) -> ConfigProblem {
    let (rule, values, unit) = match item {
        "screen.interval" => (Rule::OneOf, texts(ScreenConfiguration::INTERVALS), Unit::Seconds),
        "screen.targetHeight" => (Rule::OneOf, texts(ScreenConfiguration::TARGET_HEIGHTS), Unit::Unspecified),
        "screen.recognitionHeight" => {
            let heights = ScreenConfiguration::RECOGNITION_HEIGHTS;
            (Rule::Between, texts([heights.start(), heights.end()]), Unit::Unspecified)
        }
        "screen.encodeQuality" => (Rule::Between, texts([0, 1]), Unit::Unspecified),
        "screen.trigger" => (Rule::OneOf, quoted(["events", "timer"]), Unit::Unspecified),
        "spool.maxBytes" => (Rule::AtLeast, texts([SpoolLimits::MIN_BYTES]), Unit::Bytes),
        "spool.maxAge" => (Rule::AtLeast, texts([SpoolLimits::MIN_AGE.as_secs()]), Unit::Seconds),
        "memory.root" => (Rule::AbsolutePath, Vec::new(), Unit::Unspecified),
        "memory.language" => (Rule::OneOf, quoted(Language::ALL.map(Language::tag)), Unit::Unspecified),
        "observations.ocrDutyCycle" => (Rule::AboveUpTo, texts([0, 1]), Unit::Unspecified),
        _ => (Rule::Unspecified, Vec::new(), Unit::Unspecified),
    };
    ConfigProblem { item: item.to_owned(), rule: rule.into(), values, unit: unit.into(), ..Default::default() }
}

fn texts<T: Display>(values: impl IntoIterator<Item = T>) -> Vec<String> {
    values.into_iter().map(|value| value.to_string()).collect()
}

fn quoted<const N: usize>(values: [&str; N]) -> Vec<String> {
    texts(values.map(|value| format!("\"{value}\"")))
}
