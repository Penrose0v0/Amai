//! 这台设备上的偏好：界面与外壳记住的小项（采集开着还是暂停、面板的位置）。用户可以手改的设置在 [`crate::config`]。
//!
//! 键名已经存在用户的设备上，两个平台相同，不能改。macOS 存在应用自己的偏好域里（系统设置也会改其中的语言），
//! 其他平台存在一个文件里（[`JsonPreferences`]）。

use std::io;
use std::path::PathBuf;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::config::Language;
use crate::files;

/// 偏好的键名。
pub mod keys {
    /// `running` 或 `paused`：用户最后一次选择的采集状态。退出不改变它，下次启动时恢复。
    pub const CAPTURE_INTENT: &str = "amai.captureIntent";
    pub const ONBOARDING_COMPLETED: &str = "amai.onboardingCompleted";
    /// 已经把这台设备的凭据交给了哪一次接管（[`crate::hub::ready_sync`]）。
    pub const SECRETS_IMPORTED_FOR: &str = "amai.hostSecretsImportedFor";
    /// Hub 上"保存画面"最近一次的取值。远程 Hub 的键在后面加上 `.<Hub 的目录名>`。
    pub const HUB_STORES_IMAGES: &str = "amai.hostStoresImages";
    /// 界面语言，数组。只有用户选过时才有；没有时跟随系统。
    pub const INTERFACE_LANGUAGES: &str = "AppleLanguages";

    /// 这台设备上的 Hub 是否接受其他设备的连接，以及监听的地址（空是所有网络）与端口（没有或 0 是实例的缺省）。
    pub const NETWORK_ENABLED: &str = "hubNetworkEnabled";
    pub const NETWORK_HOST: &str = "hubNetworkHost";
    pub const NETWORK_PORT: &str = "hubNetworkPort";

    /// 谁启动 Hub：`managed`（本机，由应用启动）、`external` 或 `remote`。没有时是 `managed`。
    pub const HUB_LAUNCH: &str = "hostLaunch";
    pub const HUB_DATA_DIRECTORY: &str = "hostDataDirectory";
    pub const HUB_SOCKET: &str = "hostSocket";
    /// `device`（缺省）或 `local`。
    pub const HUB_AUTH: &str = "hostAuth";
    /// 配对过的远程 Hub。
    pub const REMOTE_ADDRESS: &str = "hostRemoteAddress";
    pub const REMOTE_FINGERPRINT: &str = "hostRemoteFingerprint";
    pub const REMOTE_DEVICE: &str = "hostRemoteDevice";
    pub const REMOTE_NAME: &str = "hostRemoteName";

    /// 允许得到授权的 Agent 操作这台设备（ADR-0031）。没有时是不允许。
    pub const DEVICE_CONTROL: &str = "amai.deviceControl";
    /// 助手用哪一个 Amai Agent（[`crate::node::agent`]），JSON 编码的一段数据。
    pub const AGENT: &str = "amai.agent";
    /// 在面板里选过的模型与权限，新的对话沿用，JSON 编码的一段数据。
    pub const AGENT_CHOICE: &str = "amai.agentChoice";

    pub const CHAT_ATTACH_SCREEN: &str = "Amai.ChatWindow.AttachScreen";
    pub const CHAT_PINNED: &str = "Amai.ChatWindow.Pinned";
    /// `{{x, y}, {宽, 高}}`，屏幕坐标。macOS 上原点在主显示器左下角、y 向上。
    pub const CHAT_FRAME: &str = "Amai.ChatWindow.Frame";
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Preference {
    Boolean(bool),
    Integer(i64),
    Text(String),
    List(Vec<String>),
    /// 一段字节，由用到它的地方自己解读。macOS 的偏好系统有这个类型；写在 JSON 里时是 `{"data": "<Base64>"}`。
    Data(#[serde(with = "data_in_json")] Vec<u8>),
}

mod data_in_json {
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use serde::de::Error;
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    #[derive(Serialize, Deserialize)]
    struct Object {
        data: String,
    }

    pub fn serialize<S: Serializer>(data: &[u8], output: S) -> Result<S::Ok, S::Error> {
        Object { data: STANDARD.encode(data) }.serialize(output)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(input: D) -> Result<Vec<u8>, D::Error> {
        STANDARD.decode(Object::deserialize(input)?.data).map_err(|_| D::Error::custom("not Base64"))
    }
}

#[derive(Debug, thiserror::Error)]
#[error("preferences: {0}")]
pub struct PreferenceError(#[from] pub io::Error);

/// 偏好的存放。可以从任意线程调用。
pub trait PreferenceStore: Send + Sync {
    /// 只看这个应用自己写下的，不含系统全局的同名项：系统的语言列表总是存在，混进来就分不出"跟随系统"。
    fn get(&self, key: &str) -> Option<Preference>;
    fn set(&self, key: &str, value: Preference) -> Result<(), PreferenceError>;
    fn remove(&self, key: &str) -> Result<(), PreferenceError>;

    fn text(&self, key: &str) -> Option<String> {
        match self.get(key)? {
            Preference::Text(text) => Some(text),
            _ => None,
        }
    }

    fn flag(&self, key: &str) -> Option<bool> {
        match self.get(key)? {
            Preference::Boolean(flag) => Some(flag),
            _ => None,
        }
    }

    fn number(&self, key: &str) -> Option<i64> {
        match self.get(key)? {
            Preference::Integer(number) => Some(number),
            _ => None,
        }
    }

    fn data(&self, key: &str) -> Option<Vec<u8>> {
        match self.get(key)? {
            Preference::Data(data) => Some(data),
            _ => None,
        }
    }
}

// MARK: 含义

/// 用户最后一次选择的采集状态。采集始终由用户打开，这里只是记住。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptureIntent {
    Running,
    Paused,
}

/// 从来没有选过时为 `None`：不开始采集。
pub fn capture_intent(store: &dyn PreferenceStore) -> Option<CaptureIntent> {
    match store.text(keys::CAPTURE_INTENT)?.as_str() {
        "running" => Some(CaptureIntent::Running),
        "paused" => Some(CaptureIntent::Paused),
        _ => None,
    }
}

pub fn set_capture_intent(store: &dyn PreferenceStore, intent: CaptureIntent) -> Result<(), PreferenceError> {
    let text = match intent {
        CaptureIntent::Running => "running",
        CaptureIntent::Paused => "paused",
    };
    store.set(keys::CAPTURE_INTENT, Preference::Text(text.to_owned()))
}

/// 要不要显示引导。在引导出现之前就用过的用户（选过采集状态）视为已经完成，并记下来。
pub fn needs_onboarding(store: &dyn PreferenceStore) -> bool {
    if store.flag(keys::ONBOARDING_COMPLETED) == Some(true) {
        return false;
    }
    if store.text(keys::CAPTURE_INTENT).is_none() {
        return true;
    }
    if let Err(error) = complete_onboarding(store) {
        tracing::warn!(%error, "onboarding could not be marked as completed");
    }
    false
}

pub fn complete_onboarding(store: &dyn PreferenceStore) -> Result<(), PreferenceError> {
    store.set(keys::ONBOARDING_COMPLETED, Preference::Boolean(true))
}

/// 用户选的界面语言；`None` 是跟随系统。
pub fn interface_language(store: &dyn PreferenceStore) -> Option<Language> {
    match store.get(keys::INTERFACE_LANGUAGES)? {
        // 系统设置里"按应用设置语言"写入的标签带地区（`ja-JP`）。
        Preference::List(tags) => Language::from_tag(tags.first()?),
        _ => None,
    }
}

pub fn set_interface_language(store: &dyn PreferenceStore, language: Option<Language>) -> Result<(), PreferenceError> {
    match language {
        Some(language) => store.set(keys::INTERFACE_LANGUAGES, Preference::List(vec![language.tag().to_owned()])),
        None => store.remove(keys::INTERFACE_LANGUAGES),
    }
}

/// 要不要保存画面，由 Hub 的设置决定；这里记住最近一次知道的值，连不上 Hub 时沿用。
///
/// 从来没有连上过时是**不保存**：不知道用户是否允许。每个 Hub 各记各的，`hub` 是远程 Hub 的目录名，`None` 是本机的。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImagePolicy {
    key: String,
}

impl ImagePolicy {
    pub fn new(hub: Option<&str>) -> Self {
        let key = match hub {
            Some(hub) => format!("{}.{hub}", keys::HUB_STORES_IMAGES),
            None => keys::HUB_STORES_IMAGES.to_owned(),
        };
        Self { key }
    }

    pub fn stores_images(&self, store: &dyn PreferenceStore) -> bool {
        store.flag(&self.key).unwrap_or(false)
    }

    pub fn update(&self, store: &dyn PreferenceStore, stores_images: bool) -> Result<(), PreferenceError> {
        if store.flag(&self.key) == Some(stores_images) {
            return Ok(());
        }
        store.set(&self.key, Preference::Boolean(stores_images))
    }
}

// MARK: 文件

/// 存在一个 JSON 文件里的偏好。每次改动整个换掉文件；没有写成时内存里的值也不变。
pub struct JsonPreferences {
    path: PathBuf,
    values: Mutex<Map<String, Value>>,
    /// 一次写一份。写文件时不占着 `values`：磁盘慢的时候照样读得到。
    writing: Mutex<()>,
}

impl JsonPreferences {
    /// 文件还不存在时从空的开始。内容坏了也一样：采集状态随之丢失，于是不会自动开始采集，用户要重新打开。
    pub fn open(path: impl Into<PathBuf>) -> Result<Self, PreferenceError> {
        let path = path.into();
        let values = match files::when_free(|| std::fs::read(&path)) {
            Ok(data) => serde_json::from_slice(&data).unwrap_or_else(|_| {
                tracing::error!("the preferences file is not valid; starting with empty preferences");
                Map::new()
            }),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Map::new(),
            Err(error) => return Err(error.into()),
        };
        Ok(Self { path, values: Mutex::new(values), writing: Mutex::new(()) })
    }

    fn change(&self, change: impl FnOnce(&mut Map<String, Value>)) -> Result<(), PreferenceError> {
        let _writing = self.writing.lock().unwrap();
        let mut changed = self.values.lock().unwrap().clone();
        change(&mut changed);
        if changed == *self.values.lock().unwrap() {
            return Ok(());
        }
        let text = serde_json::to_vec_pretty(&changed).map_err(io::Error::from)?;
        files::replace_durably(&self.path, &text)?;
        *self.values.lock().unwrap() = changed;
        Ok(())
    }
}

impl PreferenceStore for JsonPreferences {
    fn get(&self, key: &str) -> Option<Preference> {
        Preference::deserialize(self.values.lock().unwrap().get(key)?).ok()
    }

    fn set(&self, key: &str, value: Preference) -> Result<(), PreferenceError> {
        let value = serde_json::to_value(value).map_err(io::Error::from)?;
        self.change(|values| {
            values.insert(key.to_owned(), value);
        })
    }

    fn remove(&self, key: &str) -> Result<(), PreferenceError> {
        self.change(|values| {
            values.shift_remove(key);
        })
    }
}

/// 测试用：只在内存里。
#[cfg(any(test, feature = "testing"))]
#[derive(Default)]
pub struct MemoryPreferences {
    values: Mutex<std::collections::BTreeMap<String, Preference>>,
    refuses_changes: std::sync::atomic::AtomicBool,
}

#[cfg(any(test, feature = "testing"))]
impl MemoryPreferences {
    /// 此后都写不进去，像磁盘满了那样。
    pub fn refuse_changes(&self) {
        self.refuses_changes.store(true, std::sync::atomic::Ordering::SeqCst);
    }

    fn change(
        &self,
        change: impl FnOnce(&mut std::collections::BTreeMap<String, Preference>),
    ) -> Result<(), PreferenceError> {
        if self.refuses_changes.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(std::io::Error::from(std::io::ErrorKind::StorageFull).into());
        }
        change(&mut self.values.lock().unwrap());
        Ok(())
    }
}

#[cfg(any(test, feature = "testing"))]
impl PreferenceStore for MemoryPreferences {
    fn get(&self, key: &str) -> Option<Preference> {
        self.values.lock().unwrap().get(key).cloned()
    }

    fn set(&self, key: &str, value: Preference) -> Result<(), PreferenceError> {
        self.change(|values| _ = values.insert(key.to_owned(), value))
    }

    fn remove(&self, key: &str) -> Result<(), PreferenceError> {
        self.change(|values| _ = values.remove(key))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_file_keeps_every_kind_of_value() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("preferences.json");
        let values = [
            ("text", Preference::Text("a \"b\"".into())),
            ("flag", Preference::Boolean(false)),
            ("number", Preference::Integer(-3)),
            ("list", Preference::List(vec!["ja".into(), "en".into()])),
            ("data", Preference::Data(vec![0, 255, 10])),
        ];
        let store = JsonPreferences::open(&path).unwrap();
        for (key, value) in &values {
            store.set(key, value.clone()).unwrap();
        }
        let reopened = JsonPreferences::open(&path).unwrap();
        for (key, value) in &values {
            assert_eq!(reopened.get(key).as_ref(), Some(value));
        }
        assert_eq!(
            (reopened.text("text").as_deref(), reopened.flag("flag"), reopened.number("number")),
            (Some("a \"b\""), Some(false), Some(-3))
        );
        assert_eq!(reopened.data("data"), Some(vec![0, 255, 10]));
        assert!(std::fs::read_to_string(&path).unwrap().contains(r#""data": "AP8K""#));
        assert_eq!((reopened.text("flag"), reopened.flag("number"), reopened.number("missing")), (None, None, None));

        reopened.remove("text").unwrap();
        assert_eq!(JsonPreferences::open(&path).unwrap().get("text"), None);
        assert_eq!(reopened.flag("flag"), Some(false));
    }

    #[test]
    fn a_failed_write_changes_nothing() {
        let directory = tempfile::tempdir().unwrap();
        let store = JsonPreferences::open(directory.path().join("missing/preferences.json")).unwrap();
        assert!(store.set("flag", Preference::Boolean(true)).is_err());
        assert_eq!(store.get("flag"), None);
    }

    #[test]
    fn a_broken_file_does_not_start_capture() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("preferences.json");
        std::fs::write(&path, r#"{"amai.captureIntent": "running""#).unwrap();
        let store = JsonPreferences::open(&path).unwrap();
        assert_eq!(capture_intent(&store), None);
        // 之后照常可以写。
        set_capture_intent(&store, CaptureIntent::Paused).unwrap();
        assert_eq!(capture_intent(&JsonPreferences::open(&path).unwrap()), Some(CaptureIntent::Paused));
        // 读不了的文件不当作空的：那会在下一次改动时丢掉全部偏好。
        assert!(JsonPreferences::open(directory.path()).is_err());
    }

    #[test]
    fn capture_resumes_only_what_the_user_chose() {
        let store = MemoryPreferences::default();
        assert_eq!(capture_intent(&store), None);
        for intent in [CaptureIntent::Running, CaptureIntent::Paused] {
            set_capture_intent(&store, intent).unwrap();
            assert_eq!(capture_intent(&store), Some(intent));
        }
        assert_eq!(store.text("amai.captureIntent").as_deref(), Some("paused"));
        store.set(keys::CAPTURE_INTENT, Preference::Text("later".into())).unwrap();
        assert_eq!(capture_intent(&store), None);
    }

    #[test]
    fn earlier_users_skip_onboarding() {
        let store = MemoryPreferences::default();
        assert!(needs_onboarding(&store));
        set_capture_intent(&store, CaptureIntent::Paused).unwrap();
        assert!(!needs_onboarding(&store));
        assert_eq!(store.flag("amai.onboardingCompleted"), Some(true));

        let finished = MemoryPreferences::default();
        complete_onboarding(&finished).unwrap();
        assert!(!needs_onboarding(&finished));
    }

    #[test]
    fn the_interface_language_follows_the_system_until_chosen() {
        let store = MemoryPreferences::default();
        assert_eq!(interface_language(&store), None);
        set_interface_language(&store, Some(Language::Ja)).unwrap();
        assert_eq!(store.get("AppleLanguages"), Some(Preference::List(vec!["ja".into()])));
        assert_eq!(interface_language(&store), Some(Language::Ja));
        // 系统设置写入的。
        store.set("AppleLanguages", Preference::List(vec!["zh-Hans-JP".into(), "en".into()])).unwrap();
        assert_eq!(interface_language(&store), Some(Language::ZhHans));
        store.set("AppleLanguages", Preference::List(vec!["fr".into()])).unwrap();
        assert_eq!(interface_language(&store), None);
        set_interface_language(&store, None).unwrap();
        assert_eq!(store.get("AppleLanguages"), None);
    }

    #[test]
    fn images_are_not_stored_until_a_hub_allows_it() {
        let store = MemoryPreferences::default();
        let (local, remote) = (ImagePolicy::new(None), ImagePolicy::new(Some("0a0b0c0d0e0f0a0b")));
        assert!(!local.stores_images(&store) && !remote.stores_images(&store));
        local.update(&store, true).unwrap();
        assert!(local.stores_images(&store) && !remote.stores_images(&store));
        remote.update(&store, false).unwrap();
        assert_eq!(store.flag("amai.hostStoresImages"), Some(true));
        assert_eq!(store.flag("amai.hostStoresImages.0a0b0c0d0e0f0a0b"), Some(false));
    }
}
