//! L4 的本地规则（ADR-0015）：哪些内容绝不能发给云端模型。
//!
//! 只回答这一个问题。L0–L3 的分类需要理解内容，由记忆生成的模型给出。判为 L4 的两类依据：
//!
//! - **内容**：与凭据直接相关的字样（密码、验证码、助记词、私钥、API key、token、CVV 等）。形态固定的密钥本身
//!   在这之前已经被 [`redact`](super::redact()) 永久换掉；这里拦的是规则认不出具体取值、但整行明显是凭据的情况（"密码：hunter2"）。
//! - **所在的应用**：密码与密钥管理器里的全部内容。
//!
//! 这是合理的本地保护，不是零漏检的保证：没有任何字样可依据的敏感内容认不出来。关键词也会误伤
//! （代码里的 `passwordField`），代价是这一行不进任何模型，用户可以手动放开。

use std::sync::LazyLock;

use regex::Regex;

use super::redact::is_alnum_fold;

/// L4 规则集的版本，随每个批次交给 Hub。比 Hub 认识的新时 Hub 会让设备稍后重试，所以要与 Hub 一起升级。
pub const L4_RULES_VERSION: &str = "rules-3";

/// 用着规则 `version` 的 Hub 收不收按这里的规则封装的内容。看不出是哪一版时照常交给它，由它逐条回答。
pub fn is_accepted_with(version: &str) -> bool {
    let number = |version: &str| version.strip_prefix("rules-")?.parse::<u32>().ok();
    number(version).is_none_or(|hub| Some(hub) >= number(L4_RULES_VERSION))
}

/// 内容一律按 L4 处理的应用：密码与密钥管理。以 `.` 结尾的是前缀；其余的匹配应用本身与它名下的组件
/// （`<条目>.…`）。比较时不分大小写。
///
/// 各平台共用一张表，与 Hub（`src/hub/internal/textrules/l4.go`）逐项相同，用同一份向量核对：macOS 是 bundle id，
/// Windows 是可执行文件名，打包应用是 AUMID。打包应用不写发布者散列：从商店安装与从官网安装时散列不同。
const LOCAL_ONLY_APPS: &[&str] = &[
    "com.1password.",
    "com.agilebits.",
    "com.bitwarden.",
    "com.lastpass.",
    "com.dashlane.",
    "org.keepassxc.",
    "com.apple.keychainaccess",
    "com.apple.Passwords",
    "com.apple.systempreferences.Passwords",
    "1Password.exe",
    "Agilebits.",
    "Bitwarden.exe",
    "8bitSolutionsLLC.",
    "LastPass.",
    "LastPass for Desktop.exe",
    "Dashlane.exe",
    "KeePassXC.exe",
    "KeePass.exe",
];

static CJK_WORDS: LazyLock<Regex> =
    LazyLock::new(|| regex("密码|口令|验证码|校验码|动态码|助记词|私钥|パスワード|暗証番号|認証コード|秘密鍵"));

/// 前后不能紧贴字母或数字，由 [`is_credential_text`] 检查。不用 `\b`：下划线算单词字符，
/// `OPENAI_API_KEY`、`db_password` 里的词会因此漏掉。
static ENGLISH_WORDS: LazyLock<Regex> = LazyLock::new(|| {
    regex(
        r"(?i)(?:pass(?:word|wd|phrase|code)|pwd|otp|2fa|one[- ]time (?:code|password)|verification code|security code|recovery (?:code|key|phrase)|seed phrase|private[_ ]key|secret[_ ]key|api[_ -]?key|access[_ -]?token|client[_ -]?secret|cvv|cvc)",
    )
});

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("credential words are constants covered by tests")
}

/// 文字里有没有与凭据直接相关的字样。输入应当是脱敏之后的文字。
pub fn is_credential_text(text: &str) -> bool {
    if CJK_WORDS.is_match(text) {
        return true;
    }
    let mut from = 0;
    while let Some(word) = ENGLISH_WORDS.find_at(text, from) {
        let inside_a_longer_word = text[..word.start()].chars().next_back().is_some_and(is_alnum_fold)
            || text[word.end()..].chars().next().is_some_and(is_alnum_fold);
        if !inside_a_longer_word {
            return true;
        }
        from = word.start() + text[word.start()..].chars().next().map_or(1, char::len_utf8);
    }
    false
}

/// L4 的判定。
#[derive(Clone, Debug, Default)]
pub struct L4Rules {
    additional_apps: Vec<String>,
}

impl L4Rules {
    /// `additional_apps`：用户追加的"内容一律按 L4 处理"的应用，写法与内置名单相同。
    pub fn new(additional_apps: Vec<String>) -> Self {
        Self { additional_apps }
    }

    pub const fn version(&self) -> &'static str {
        L4_RULES_VERSION
    }

    /// `app_id` 是内容所在的应用；整屏的内容用前台应用——应用这项依据只会收紧，宁可多挡。
    pub fn is_prohibited(&self, text: &str, app_id: Option<&str>) -> bool {
        app_id.is_some_and(|app| self.is_local_only_app(app)) || is_credential_text(text)
    }

    /// 这个应用里的内容是否一律按 L4 处理。
    pub fn is_local_only_app(&self, app_id: &str) -> bool {
        let app = app_id.to_lowercase();
        let builtin = LOCAL_ONLY_APPS.iter().copied();
        builtin.chain(self.additional_apps.iter().map(String::as_str)).any(|entry| {
            let entry = entry.to_lowercase();
            match app.strip_prefix(entry.as_str()) {
                Some(rest) => entry.ends_with('.') || rest.is_empty() || rest.starts_with('.'),
                None => false,
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn words_count_only_on_their_own() {
        for text in
            ["密码：hunter2", "验证码 482913", "OPENAI_API_KEY=…", "db_password: x", "Your one-time code is 123456"]
        {
            assert!(is_credential_text(text), "{text}");
        }
        for text in ["今天的会议纪要", "compassword", "passwords", "key results", "desktop", "otpauth", "口罩"]
        {
            assert!(!is_credential_text(text), "{text}");
        }
        // 第一次出现在更长的词里，第二次独立出现。
        assert!(is_credential_text("mypasswords and password"));
    }

    #[test]
    fn only_a_hub_with_older_rules_does_not_take_what_is_sealed_here() {
        assert!(is_accepted_with(L4_RULES_VERSION));
        assert!(is_accepted_with("rules-10"));
        assert!(!is_accepted_with("rules-2"));
        for unknown in ["", "rules-", "3", "rules-x"] {
            assert!(is_accepted_with(unknown), "{unknown}");
        }
    }

    /// 应用名单与每个用例的结论都与 Hub、Swift 版相同。
    #[test]
    fn the_app_list_is_the_shared_one() {
        #[derive(serde::Deserialize)]
        struct Vectors {
            version: String,
            apps: Vec<String>,
            cases: Vec<Case>,
        }
        #[derive(serde::Deserialize)]
        struct Case {
            app_id: String,
            #[serde(default)]
            additional_apps: Vec<String>,
            l4: bool,
        }
        let vectors = include_str!("../../../../proto/conformance/textrules/l4apps.json");
        let vectors: Vectors = serde_json::from_str(vectors).unwrap();
        assert_eq!(vectors.version, L4_RULES_VERSION);
        assert_eq!(vectors.apps, LOCAL_ONLY_APPS);
        assert!(vectors.cases.len() >= 30);
        for case in vectors.cases {
            let rules = L4Rules::new(case.additional_apps);
            assert_eq!(rules.is_prohibited("plain text", Some(&case.app_id)), case.l4, "{} {rules:?}", case.app_id);
        }
    }

    #[test]
    fn password_managers_are_local_only_regardless_of_case() {
        let rules = L4Rules::default();
        for app in [
            "com.1password.1password",
            "COM.AgileBits.OnePassword7",
            "com.apple.passwords",
            "com.apple.Passwords.Extension",
        ] {
            assert!(rules.is_prohibited("普通的一行", Some(app)), "{app}");
        }
        for app in ["com.apple.PasswordsBackup", "com.1passwordx", "com.apple.Notes", ""] {
            assert!(!rules.is_prohibited("普通的一行", Some(app)), "{app}");
        }
        assert!(!rules.is_prohibited("普通的一行", None));
    }

    #[test]
    fn users_can_add_their_own_apps() {
        let rules = L4Rules::new(vec!["Com.Example.Vault".into(), "org.secrets.".into(), String::new()]);
        assert!(rules.is_local_only_app("com.example.vault"));
        assert!(rules.is_local_only_app("com.example.vault.helper"));
        assert!(rules.is_local_only_app("org.Secrets.anything"));
        assert!(!rules.is_local_only_app("com.example.vaults"));
        assert!(!rules.is_local_only_app("com.apple.Notes"));
    }
}
