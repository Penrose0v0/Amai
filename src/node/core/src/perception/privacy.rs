//! 隐私排除的名单与"这一次采不采"的判定。逐个窗口的判定见 [`super::windows::WindowPrivacyPolicy`]。

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use super::windows::{WindowPrivacyPolicy, WindowPrivacyRule};
use crate::config::ExclusionConfiguration;
use crate::platform::{FrontmostApp, SecureInput};

/// 整次采集被跳过的原因。写进占位记录与批次，取值是持久化的。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SkipReason {
    UserPaused,
    /// 用户正在密码框里输入，或判断不了是不是。
    SecureInput,
    ExcludedApp,
    /// 确认不了排除规则已经生效（读不到窗口清单等）。
    PolicyUnavailable,
}

impl SkipReason {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::UserPaused => "userPaused",
            Self::SecureInput => "secureInput",
            Self::ExcludedApp => "excludedApp",
            Self::PolicyUnavailable => "policyUnavailable",
        }
    }
}

// MARK: 应用名单

/// 一组应用标识，不分大小写。
///
/// Windows 打包应用的标识是 AUMID（`包名_发布者哈希!入口`）。哈希由签名证书决定，会随证书更换（1Password 换过一次），
/// 一个包也可以有几个入口，所以名单里只写包名（`Agilebits.1Password`）或包系列名（带哈希）时同样命中。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AppIds(BTreeMap<String, String>);

impl AppIds {
    pub fn contains(&self, app_id: &str) -> bool {
        let app_id = app_id.to_lowercase();
        if self.0.contains_key(&app_id) {
            return true;
        }
        let Some((family, _)) = app_id.split_once('!') else { return false };
        let name = family.rsplit_once('_').map_or(family, |(name, _)| name);
        self.0.contains_key(family) || self.0.contains_key(name)
    }

    /// 配置里的写法，大小写不变。
    pub fn iter(&self) -> impl Iterator<Item = &str> {
        self.0.values().map(String::as_str)
    }

    pub fn insert(&mut self, app_id: &str) {
        let app_id = app_id.trim();
        if !app_id.is_empty() {
            self.0.entry(app_id.to_lowercase()).or_insert_with(|| app_id.to_owned());
        }
    }
}

impl<S: AsRef<str>> FromIterator<S> for AppIds {
    fn from_iter<I: IntoIterator<Item = S>>(ids: I) -> Self {
        let mut set = Self::default();
        for id in ids {
            set.insert(id.as_ref());
        }
        set
    }
}

/// 被排除的应用。前台是其中之一时整次不采集；它们的窗口在别的应用在前台时逐个抹掉。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ExcludedApps {
    pub ids: AppIds,
    /// 应用名，小写。
    names: BTreeSet<String>,
}

impl ExcludedApps {
    pub fn new<S: AsRef<str>>(ids: impl IntoIterator<Item = S>, names: impl IntoIterator<Item = S>) -> Self {
        let names = names.into_iter().map(|name| name.as_ref().trim().to_lowercase()).filter(|name| !name.is_empty());
        Self { ids: ids.into_iter().collect(), names: names.collect() }
    }

    pub fn contains(&self, app_id: Option<&str>, app_name: Option<&str>) -> bool {
        app_id.is_some_and(|id| self.ids.contains(id))
            || app_name.is_some_and(|name| self.names.contains(&name.trim().to_lowercase()))
    }

    /// 这一次采集要不要整个跳过。
    pub fn skip_reason(
        &self,
        frontmost: Option<&FrontmostApp>,
        secure_input: SecureInput,
        user_paused: bool,
    ) -> Option<SkipReason> {
        if user_paused {
            return Some(SkipReason::UserPaused);
        }
        if secure_input != SecureInput::Inactive {
            return Some(SkipReason::SecureInput);
        }
        frontmost
            .is_some_and(|app| self.contains(app.app_id.as_deref(), app.name.as_deref()))
            .then_some(SkipReason::ExcludedApp)
    }
}

/// 一次采集要遵守的全部排除规则。改规则时整个换掉，正在进行的采集继续用它开始时的那一份、结果作废。
#[derive(Clone, Debug, PartialEq)]
pub struct ExclusionRules {
    /// 前台是其中之一时整次不采集。
    pub apps: ExcludedApps,
    /// 逐个窗口的判定。除了上面的应用还包括 Amai 自己：它的窗口不采集，但它在前台时照常采集别的窗口。
    pub windows: Arc<WindowPrivacyPolicy>,
}

impl ExclusionRules {
    /// 按用户的配置。`own_app_ids` 是 Amai 自己。
    pub fn configured<S: AsRef<str>>(
        configuration: &ExclusionConfiguration,
        own_app_ids: impl IntoIterator<Item = S>,
    ) -> Self {
        let ExclusionConfiguration { app_ids, app_names, window_rules, exclude_private_browsing, .. } = configuration;
        Self::new(ExcludedApps::new(app_ids, app_names), window_rules.clone(), *exclude_private_browsing, own_app_ids)
    }

    pub fn new<S: AsRef<str>>(
        apps: ExcludedApps,
        window_rules: Vec<WindowPrivacyRule>,
        exclude_private_browsing: bool,
        own_app_ids: impl IntoIterator<Item = S>,
    ) -> Self {
        let mut excluded_apps = apps.clone();
        for id in own_app_ids {
            excluded_apps.ids.insert(id.as_ref());
        }
        let windows = WindowPrivacyPolicy {
            excluded_apps,
            rules: window_rules,
            excludes_private_browsing: exclude_private_browsing,
        };
        Self { apps, windows: Arc::new(windows) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::instance::Os;

    fn front(name: Option<&str>, app_id: Option<&str>) -> FrontmostApp {
        FrontmostApp { name: name.map(Into::into), app_id: app_id.map(Into::into), pid: 7 }
    }

    fn skip(apps: &ExcludedApps, app: &FrontmostApp) -> Option<SkipReason> {
        apps.skip_reason(Some(app), SecureInput::Inactive, false)
    }

    #[test]
    fn excluded_apps_match_by_id_or_name_without_regard_to_case() {
        let apps = ExcludedApps::new(["com.Example.Vault"], ["Secret Notes"]);
        assert_eq!(skip(&apps, &front(None, Some("com.example.vault"))), Some(SkipReason::ExcludedApp));
        assert_eq!(skip(&apps, &front(Some("SECRET notes"), None)), Some(SkipReason::ExcludedApp));
        assert_eq!(skip(&apps, &front(Some("Editor"), Some("com.example.editor"))), None);
        assert_eq!(apps.skip_reason(None, SecureInput::Inactive, false), None);
        // 空条目（手改配置留下的）不匹配任何应用。
        let blank = ExcludedApps::new(["", "  "], [""]);
        assert_eq!(skip(&blank, &front(Some(""), Some(""))), None);
    }

    #[test]
    fn packaged_windows_apps_match_by_package_name_whatever_the_publisher_hash_and_entry_point() {
        let apps: AppIds = ["Agilebits.1Password", "TheBrowserCompany.Arc_ttt1ap7aakyb4"].into_iter().collect();
        assert!(apps.contains("Agilebits.1Password_amwd9z03whsfe!OnePassword"));
        assert!(apps.contains("AgileBits.1Password_gh85et3mt782r!App"));
        assert!(apps.contains("TheBrowserCompany.Arc_ttt1ap7aakyb4!Arc"));
        assert!(!apps.contains("TheBrowserCompany.Arc_other!Arc"));
        assert!(!apps.contains("Agilebits.1PasswordHelper_amwd9z03whsfe!App"));
        // 只有打包应用（带 `!`）按包名匹配。
        assert!(!apps.contains("Agilebits.1Password_amwd9z03whsfe"));
    }

    #[test]
    fn secure_input_that_cannot_be_determined_is_treated_as_active() {
        let apps = ExcludedApps::default();
        for state in [SecureInput::Active, SecureInput::Unknown] {
            assert_eq!(apps.skip_reason(None, state, false), Some(SkipReason::SecureInput));
            assert_eq!(apps.skip_reason(None, state, true), Some(SkipReason::UserPaused));
        }
    }

    #[test]
    fn default_lists_cover_password_managers_on_both_platforms() {
        let defaults = |os| ExclusionRules::configured(&ExclusionConfiguration::default_for(os), [""; 0]).apps;
        let macos = defaults(Os::MacOs);
        for id in ["com.apple.Passwords", "com.1password.1password", "org.keepassxc.keepassxc"] {
            assert_eq!(skip(&macos, &front(None, Some(id))), Some(SkipReason::ExcludedApp), "{id}");
        }
        let windows = defaults(Os::Windows);
        for id in [
            "1password.exe",
            "Bitwarden.exe",
            "KEEPASSXC.EXE",
            "KeePass.exe",
            "Agilebits.1Password_amwd9z03whsfe!App",
            "8bitSolutionsLLC.bitwardendesktop_h4e712dmw3xyy!bitwardendesktop",
        ] {
            assert_eq!(skip(&windows, &front(None, Some(id))), Some(SkipReason::ExcludedApp), "{id}");
        }
        assert_eq!(skip(&windows, &front(None, Some("chrome.exe"))), None);
    }

    #[test]
    fn everything_the_user_configured_applies_and_amai_itself_does_not_stop_capture() {
        let rule = WindowPrivacyRule { app_id: None, title_contains: "bank".into() };
        let configuration = ExclusionConfiguration {
            app_ids: vec!["com.example.vault".into()],
            app_names: vec!["Secret Notes".into()],
            window_rules: vec![rule.clone()],
            exclude_private_browsing: false,
            ..ExclusionConfiguration::default_for(Os::MacOs)
        };
        let rules = ExclusionRules::configured(&configuration, ["com.example.self"]);
        assert_eq!(rules.apps, ExcludedApps::new(["com.example.vault"], ["Secret Notes"]));
        assert_eq!((&rules.windows.rules, rules.windows.excludes_private_browsing), (&vec![rule], false));
        // 自己的窗口要排除，自己在前台时照常采集别的窗口。
        assert!(rules.windows.excluded_apps.contains(Some("com.Example.Self"), None));
        assert!(rules.windows.excluded_apps.contains(Some("com.example.vault"), None));
        assert_eq!(skip(&rules.apps, &front(None, Some("com.example.self"))), None);
    }
}
