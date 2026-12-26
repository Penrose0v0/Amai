//! 这台设备自己的设置：界面语言、打开助手的快捷键、登录时打开，以及只供查看的采集参数与文件夹。
//!
//! Hub 上的设置由界面直接向 Hub 读写，不经过这里。

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::node as pb;
use connectrpc::ConnectError;
use jiff::Timestamp;
use tokio::sync::watch;

use super::shell::Shell;
use crate::config::{ConfigFile, Configuration, HotKey, Language, RegionalFormat};
use crate::instance::Os;
use crate::platform::AppCatalog;
use crate::preferences::{self, PreferenceStore};
use crate::wire;

/// 界面能打开的文件夹。
#[derive(Clone, Debug)]
pub struct Folders {
    pub data: PathBuf,
    pub memory: PathBuf,
}

pub struct DeviceSettings {
    options: DeviceSettingsOptions,
    state: Mutex<State>,
    locale: watch::Sender<String>,
    hot_key: watch::Sender<Option<pb::HotKey>>,
    unavailable_hot_key: watch::Sender<Option<String>>,
}

/// [`DeviceSettings`] 需要的一切。
pub struct DeviceSettingsOptions {
    pub config: ConfigFile,
    /// 启动时读到的配置。改了文件要重新启动才生效，所以显示的也是它。
    pub configuration: Configuration,
    pub folders: Folders,
    pub os: Os,
    pub preferences: Arc<dyn PreferenceStore>,
    pub shell: Arc<dyn Shell>,
    pub apps: Arc<dyn AppCatalog>,
    /// 系统的首选语言，从最想要的开始。
    pub system_languages: Vec<String>,
    pub regional_format: RegionalFormat,
}

#[derive(Clone, Copy)]
struct State {
    /// `None` 跟随系统。
    language: Option<Language>,
    hot_key: HotKey,
    /// 引导完成之前不注册快捷键：按出来的面板什么都做不了。
    hot_key_enabled: bool,
    hot_key_registered: bool,
}

impl DeviceSettings {
    pub fn new(options: DeviceSettingsOptions) -> Self {
        let state = State {
            language: preferences::interface_language(&*options.preferences),
            hot_key: options.configuration.chat_hot_key,
            hot_key_enabled: false,
            hot_key_registered: true,
        };
        let settings = Self {
            options,
            state: Mutex::new(state),
            locale: watch::Sender::default(),
            hot_key: watch::Sender::default(),
            unavailable_hot_key: watch::Sender::default(),
        };
        settings.publish(&state);
        settings
    }

    pub fn folders(&self) -> &Folders {
        &self.options.folders
    }

    pub fn config_file(&self) -> &Path {
        self.options.config.path()
    }

    // MARK: 给外壳与状态的

    /// 现在生效的界面语言（`zh-Hans`、`en`、`ja`）。
    pub fn locale(&self) -> watch::Receiver<String> {
        self.locale.subscribe()
    }

    /// 要注册的快捷键。引导完成之前是 `None`。
    pub fn hot_key(&self) -> watch::Receiver<Option<pb::HotKey>> {
        self.hot_key.subscribe()
    }

    /// 没有注册成功的快捷键（显示的写法）。
    pub fn unavailable_hot_key(&self) -> watch::Receiver<Option<String>> {
        self.unavailable_hot_key.subscribe()
    }

    /// 引导完成了。
    pub fn enable_hot_key(&self) {
        self.change(|state| state.hot_key_enabled = true);
    }

    /// 外壳报告：现在的快捷键注册成功没有。
    pub fn hot_key_registered(&self, registered: bool) {
        self.change(|state| state.hot_key_registered = registered);
    }

    fn change(&self, change: impl FnOnce(&mut State)) {
        let mut state = self.state.lock().unwrap();
        change(&mut state);
        self.publish(&state);
    }

    fn publish(&self, state: &State) {
        let os = self.options.os;
        let is_unavailable = state.hot_key_enabled && !state.hot_key_registered;
        replace(&self.locale, self.effective(state.language).tag().to_owned());
        replace(&self.hot_key, state.hot_key_enabled.then(|| state.hot_key.to_message(os)));
        replace(&self.unavailable_hot_key, is_unavailable.then(|| state.hot_key.title(os)));
    }

    fn effective(&self, language: Option<Language>) -> Language {
        language.unwrap_or_else(|| Language::for_interface(&self.options.system_languages))
    }

    // MARK: 给界面的

    /// 要扫一遍导出的文件夹，在阻塞线程上调用。
    pub fn preferences(&self) -> pb::Preferences {
        let DeviceSettingsOptions { os, folders, shell, regional_format, .. } = &self.options;
        let state = *self.state.lock().unwrap();
        let language = self.effective(state.language);
        pb::Preferences {
            interface_language: language_message(state.language).into(),
            locale: language.tag().to_owned(),
            format_locale: regional_format.tag(language),
            open_at_login: shell.open_at_login().into(),
            chat_hot_key: Some(state.hot_key.to_message(*os)).into(),
            hot_key_presets: HotKey::presets(*os).iter().map(|preset| preset.to_message(*os)).collect(),
            hot_key_unavailable: self.unavailable_hot_key.borrow().is_some(),
            memory_folder: folders.memory.display().to_string(),
            data_folder: folders.data.display().to_string(),
            last_export_time: last_export(&folders.memory).map(wire::timestamp).into(),
            ..Default::default()
        }
    }

    /// 只改给出的项，一项失败不影响已经改完的。
    pub fn update(&self, request: &pb::UpdatePreferencesRequest) -> Result<(), ConnectError> {
        if let Some(language) = request.interface_language {
            let language = match language.as_known() {
                Some(pb::InterfaceLanguage::System) => None,
                Some(pb::InterfaceLanguage::ZhHans) => Some(Language::ZhHans),
                Some(pb::InterfaceLanguage::En) => Some(Language::En),
                Some(pb::InterfaceLanguage::Ja) => Some(Language::Ja),
                _ => return Err(ConnectError::invalid_argument("unknown interface language")),
            };
            preferences::set_interface_language(&*self.options.preferences, language).map_err(not_saved)?;
            self.change(|state| state.language = language);
        }
        if let Some(enabled) = request.open_at_login {
            self.options.shell.set_open_at_login(enabled).map_err(not_saved)?;
        }
        if let Some(id) = &request.chat_hot_key {
            let hot_key = HotKey::preset(id, self.options.os)
                .ok_or_else(|| ConnectError::invalid_argument("not one of the offered hot keys"))?;
            self.set_hot_key(hot_key)?;
        }
        Ok(())
    }

    fn set_hot_key(&self, hot_key: HotKey) -> Result<(), ConnectError> {
        // 改配置文件要先读再写，两次改动不能交错：写完才放开。
        let mut state = self.state.lock().unwrap();
        if state.hot_key != hot_key {
            self.options.config.set_chat_hot_key(hot_key).map_err(not_saved)?;
            // 注册的结果由外壳随后报告。先当作成功，免得把上一个快捷键的失败算到它头上。
            (state.hot_key, state.hot_key_registered) = (hot_key, true);
            self.publish(&state);
        }
        Ok(())
    }

    /// 采集的参数与排除名单。要向系统查应用的名称，在阻塞线程上调用。
    pub fn perception(&self) -> pb::GetPerceptionSettingsResponse {
        let DeviceSettingsOptions { configuration: Configuration { screen, spool, exclusions, .. }, apps, .. } =
            &self.options;
        let name = |id: &String| apps.info(id, 0).map_or_else(|| id.clone(), |app| app.name);
        let named = exclusions.app_ids.iter().map(name);
        let mut excluded: Vec<String> = named.chain(exclusions.app_names.iter().cloned()).collect();
        excluded.sort_by_cached_key(|name| (name.to_lowercase(), name.clone()));
        excluded.dedup();
        pb::GetPerceptionSettingsResponse {
            interval_seconds: whole_seconds(screen.interval),
            spool_max_age_seconds: whole_seconds(spool.max_age),
            spool_max_bytes: spool.max_bytes.try_into().unwrap_or(i64::MAX),
            excluded_apps: excluded,
            excludes_private_windows: exclusions.exclude_private_browsing,
            excluded_windows: exclusions
                .window_rules
                .iter()
                .map(|rule| pb::ExcludedWindows {
                    app: rule.app_id.as_ref().map(name).unwrap_or_default(),
                    title_contains: rule.title_contains.clone(),
                    ..Default::default()
                })
                .collect(),
            ..Default::default()
        }
    }
}

fn whole_seconds(duration: Duration) -> i32 {
    duration.as_secs().try_into().unwrap_or(i32::MAX)
}

/// 换成新的值，变了才通知。
fn replace<T: PartialEq>(sender: &watch::Sender<T>, value: T) {
    sender.send_if_modified(|current| {
        let changed = *current != value;
        *current = value;
        changed
    });
}

fn not_saved(error: impl std::error::Error) -> ConnectError {
    ConnectError::internal(error.to_string())
}

fn language_message(language: Option<Language>) -> pb::InterfaceLanguage {
    match language {
        None => pb::InterfaceLanguage::System,
        Some(Language::ZhHans) => pb::InterfaceLanguage::ZhHans,
        Some(Language::En) => pb::InterfaceLanguage::En,
        Some(Language::Ja) => pb::InterfaceLanguage::Ja,
    }
}

/// 导出的 Markdown 上次写入的时刻：最近改过的那个文件。
fn last_export(memory: &Path) -> Option<Timestamp> {
    fn newest(directory: &Path) -> Option<std::time::SystemTime> {
        let entries = std::fs::read_dir(directory).ok()?.flatten();
        let times = entries.filter_map(|entry| {
            let (path, metadata) = (entry.path(), entry.metadata().ok()?);
            if entry.file_name().as_encoded_bytes().starts_with(b".") {
                None
            } else if metadata.is_dir() {
                newest(&path)
            } else {
                path.extension().filter(|extension| *extension == "md").and_then(|_| metadata.modified().ok())
            }
        });
        times.max()
    }
    Timestamp::try_from(newest(memory)?).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::WindowPrivacyRule;
    use crate::instance::Instance;
    use crate::node::shell::RecordingShell;
    use crate::platform::AppInfo;
    use crate::preferences::MemoryPreferences;

    /// 只认识一个应用。
    struct Apps;

    impl AppCatalog for Apps {
        fn info(&self, app_id: &str, _: u32) -> Option<AppInfo> {
            (app_id == "com.apple.Passwords").then(|| AppInfo { name: "Passwords".into(), icon: None })
        }
    }

    fn settings(directory: &Path) -> (DeviceSettings, Arc<MemoryPreferences>) {
        let config =
            ConfigFile::new(directory.join("config.json"), &Instance::official(), Os::MacOs, Language::default());
        let preferences = Arc::new(MemoryPreferences::default());
        let mut configuration = config.load().configuration;
        configuration.exclusions.app_names = vec!["Zebra".into(), "Passwords".into()];
        configuration.exclusions.window_rules = vec![
            WindowPrivacyRule { app_id: Some("com.apple.Passwords".into()), title_contains: String::new() },
            WindowPrivacyRule { app_id: None, title_contains: "Payroll".into() },
        ];
        let folders = Folders { data: directory.join("data"), memory: directory.join("memory") };
        let options = DeviceSettingsOptions {
            config,
            configuration,
            folders,
            os: Os::MacOs,
            preferences: preferences.clone(),
            shell: Arc::new(RecordingShell::default()),
            apps: Arc::new(Apps),
            system_languages: vec!["fr-FR".into(), "ja-JP".into()],
            regional_format: RegionalFormat::new("GB", "HH:mm"),
        };
        (DeviceSettings::new(options), preferences)
    }

    fn language(language: pb::InterfaceLanguage) -> pb::UpdatePreferencesRequest {
        pb::UpdatePreferencesRequest { interface_language: Some(language.into()), ..Default::default() }
    }

    #[test]
    fn the_interface_language_follows_the_system_until_one_is_chosen() {
        let directory = tempfile::tempdir().unwrap();
        let (settings, preferences) = settings(directory.path());
        let mut locale = settings.locale();
        assert_eq!(*locale.borrow_and_update(), "ja");
        settings.update(&language(pb::InterfaceLanguage::En)).unwrap();
        assert!(locale.has_changed().unwrap());
        assert_eq!(*locale.borrow_and_update(), "en");
        assert_eq!(preferences::interface_language(&*preferences), Some(Language::En));

        settings.update(&language(pb::InterfaceLanguage::System)).unwrap();
        let shown = settings.preferences();
        assert_eq!(shown.interface_language.as_known(), Some(pb::InterfaceLanguage::System));
        assert_eq!(shown.locale, "ja");
        assert_eq!(
            shown.format_locale, "ja-GB-u-ca-gregory-hc-h23",
            "the language of the interface, the rest as in the system"
        );
        assert_eq!(preferences::interface_language(&*preferences), None);
        assert!(settings.update(&language(pb::InterfaceLanguage::Unspecified)).is_err());
    }

    #[test]
    fn the_hot_key_is_registered_after_onboarding_and_survives_a_restart() {
        let directory = tempfile::tempdir().unwrap();
        let (first, _) = settings(directory.path());
        let (hot_key, problem) = (first.hot_key(), first.unavailable_hot_key());
        first.hot_key_registered(false);
        assert!(hot_key.borrow().is_none() && problem.borrow().is_none(), "nothing to register before onboarding");
        first.enable_hot_key();
        assert_eq!(hot_key.borrow().as_ref().unwrap().title, "⇧⌘Space");
        assert_eq!(problem.borrow().as_deref(), Some("⇧⌘Space"));
        assert!(first.preferences().hot_key_unavailable);

        let choose =
            |id: &str| pb::UpdatePreferencesRequest { chat_hot_key: Some(id.to_owned()), ..Default::default() };
        first.update(&choose("control+option+space")).unwrap();
        assert_eq!(hot_key.borrow().as_ref().unwrap().id, "control+option+space");
        assert_eq!(*problem.borrow(), None, "the failure belonged to the previous one");
        assert!(first.update(&choose("command+q")).is_err());

        let (second, _) = settings(directory.path());
        let shown = second.preferences();
        assert_eq!(shown.chat_hot_key.as_option().unwrap().id, "control+option+space");
        assert!(shown.hot_key_presets.iter().any(|preset| preset.id == "control+option+space"));
    }

    #[test]
    fn the_last_export_is_the_newest_visible_markdown_file() {
        let directory = tempfile::tempdir().unwrap();
        let (settings, _) = settings(directory.path());
        assert!(settings.preferences().last_export_time.as_option().is_none());
        let memory = directory.path().join("memory");
        std::fs::create_dir_all(memory.join("daily")).unwrap();
        std::fs::create_dir_all(memory.join(".conflicts")).unwrap();
        for (name, seconds) in
            [("work.md", 1_000), ("daily/2026-12-26.md", 2_000), (".conflicts/work.md", 3_000), ("notes.txt", 4_000)]
        {
            let file = std::fs::File::create(memory.join(name)).unwrap();
            file.set_modified(std::time::UNIX_EPOCH + Duration::from_secs(seconds)).unwrap();
        }
        let shown = settings.preferences();
        assert_eq!(shown.last_export_time.as_option().unwrap().seconds, 2_000);
    }

    #[test]
    fn excluded_apps_are_shown_by_name_once_and_sorted() {
        let directory = tempfile::tempdir().unwrap();
        let (settings, _) = settings(directory.path());
        let shown = settings.perception();
        assert_eq!((shown.interval_seconds, shown.spool_max_age_seconds), (10, 72 * 3600));
        assert_eq!(shown.excluded_apps.iter().filter(|name| *name == "Passwords").count(), 1);
        assert_eq!(shown.excluded_apps.last().unwrap(), "Zebra");
        assert!(shown.excluded_apps.contains(&"com.bitwarden.desktop".to_owned()), "an app that is not installed");
        assert!(shown.excludes_private_windows);
        let rules = shown.excluded_windows.iter().map(|rule| (rule.app.as_str(), rule.title_contains.as_str()));
        assert_eq!(rules.collect::<Vec<_>>(), [("Passwords", ""), ("", "Payroll")]);
    }

    #[test]
    fn open_at_login_goes_through_the_shell() {
        let directory = tempfile::tempdir().unwrap();
        let (settings, _) = settings(directory.path());
        settings.update(&pb::UpdatePreferencesRequest { open_at_login: Some(true), ..Default::default() }).unwrap();
        assert_eq!(settings.preferences().open_at_login.as_known(), Some(pb::OpenAtLogin::Off), "asks the shell");
    }
}
