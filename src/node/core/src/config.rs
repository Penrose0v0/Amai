//! `config.json`：由用户决定、Node 启动时读一次的设置。
//!
//! 这个文件不只属于 Node：归 Hub 的设置（记忆模型等）的初始值也在里面，Hub 第一次接管数据时从中导入。
//! 所以这里只认识自己的几项；写入时逐项改，其余的原样保留。
//!
//! 文件可以手改，读的时候逐项检查：不合法的那一项用缺省值并报告是哪一项，其余的照用户写的来。
//! 唯独排除规则不能悄悄换成缺省值——那等于把用户不许采集的内容采进来，见 [`Loaded::exclusions_intact`]。

mod hot_key;
mod language;
mod problem;
mod regional_format;

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use amai_contract::hub::PrivacyLevel;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::files;
use crate::instance::{BaseDirectories, Instance, Os};

pub use hot_key::HotKey;
pub use language::Language;
pub use problem::problem;
pub use regional_format::RegionalFormat;

type Object = Map<String, Value>;

#[derive(Clone, Debug, PartialEq)]
pub struct Configuration {
    pub screen: ScreenConfiguration,
    pub exclusions: ExclusionConfiguration,
    pub spool: SpoolLimits,
    pub memory: MemoryConfiguration,
    /// 事后识别可以占用的时间比例（识别耗时 / 总时间），大于 0、不超过 1。它限制的是有积压时的速度。
    pub recognition_duty_cycle: f64,
    pub chat_hot_key: HotKey,
    /// Hub 上还没有设定过助手的授权时给它的初始值。设定过之后以 Hub 为准。
    pub initial_assistant_access: AssistantAccess,
}

impl Configuration {
    pub fn default_for(instance: &Instance, os: Os, language: Language) -> Self {
        Self {
            screen: ScreenConfiguration::default(),
            exclusions: ExclusionConfiguration::default_for(os),
            spool: SpoolLimits::default(),
            memory: MemoryConfiguration { root: instance.default_memory_root(), language },
            recognition_duty_cycle: 0.3,
            chat_hot_key: HotKey::chat_default(instance, os),
            initial_assistant_access: AssistantAccess::default(),
        }
    }
}

// MARK: 采集

/// 什么时候截图。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptureTrigger {
    /// 点击、输入停顿、滚动停止、切换应用时截图；没有任何事件时按间隔兜底（ADR-0013）。
    Events,
    /// 只按固定的间隔。
    Timer,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ScreenConfiguration {
    pub interval: Duration,
    /// 原始缓冲里画面的高度上限。
    pub target_height: u32,
    /// 原始缓冲的编码质量，0–1。缺省值是小号界面文字仍然可读的最低质量。
    pub encode_quality: f64,
    pub trigger: CaptureTrigger,
    /// 识别文字用的画面的高度上限。缩得太小会让同一画面两次识别的结果不一致，而按内容去重靠的正是结果稳定（E2）。
    pub recognition_height: u32,
}

impl ScreenConfiguration {
    const INTERVALS: [f64; 6] = [1.0, 5.0, 10.0, 20.0, 30.0, 60.0];
    const TARGET_HEIGHTS: [u64; 2] = [720, 1080];
    const RECOGNITION_HEIGHTS: std::ops::RangeInclusive<u64> = 720..=4320;
}

impl Default for ScreenConfiguration {
    fn default() -> Self {
        Self {
            interval: Duration::from_secs(10),
            target_height: 1080,
            encode_quality: 0.55,
            trigger: CaptureTrigger::Events,
            recognition_height: 2160,
        }
    }
}

/// 原始缓冲的上限：两个都满足才保留。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SpoolLimits {
    pub max_bytes: u64,
    pub max_age: Duration,
}

impl SpoolLimits {
    /// 更小的上限几乎一写入就触发清理，只会是写错了。
    const MIN_BYTES: u64 = 64 << 20;
    const MIN_AGE: Duration = Duration::from_secs(600);
}

impl Default for SpoolLimits {
    fn default() -> Self {
        Self { max_bytes: 2 << 30, max_age: Duration::from_secs(72 * 3600) }
    }
}

/// 某个应用里标题含指定文字的窗口不采集。
///
/// 两个条件都留空的规则匹配所有窗口：宁可多排除。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowPrivacyRule {
    /// 只对这个应用生效；`None` 表示任何应用。
    #[serde(rename = "bundleId", default, skip_serializing_if = "Option::is_none")]
    pub app_id: Option<String>,
    /// 标题包含这段文字即命中（不分大小写与全半角）。留空表示这个应用的所有窗口。
    #[serde(rename = "titleContains", default)]
    pub title_contains: String,
}

/// 不采集什么。应用标识是平台内的写法（macOS 的 bundle id，Windows 的可执行文件名或包名），比较时不分大小写。
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ExclusionConfiguration {
    #[serde(rename = "bundleIds")]
    pub app_ids: Vec<String>,
    pub app_names: Vec<String>,
    /// 写下这份配置时缺省名单的版本，见 `DEFAULTS_ADDED`。
    pub defaults_revision: u32,
    pub window_rules: Vec<WindowPrivacyRule>,
    pub exclude_private_browsing: bool,
}

impl ExclusionConfiguration {
    /// 密码框有安全输入保护，但在密码管理器里**查看**的密码是普通文字。
    const MACOS_APPS: [&'static str; 6] = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        // macOS 15 起系统自带的"密码"。
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
    ];
    /// 可执行文件名，打包应用是包名（不带随签名证书变化的发布者哈希，见 [`crate::perception::privacy::AppIds`]）。
    const WINDOWS_APPS: [&'static str; 6] = [
        // MSI 与旧的安装包。
        "1Password.exe",
        // 商店版（bitwarden/clients 的 electron-builder.json：appx.identityName）。
        "8bitSolutionsLLC.bitwardendesktop",
        // MSIX 安装包（winget 清单 AgileBits.1Password：包系列名 `Agilebits.1Password_amwd9z03whsfe`）。
        "Agilebits.1Password",
        // 安装包与便携版（同一个 electron-builder.json 的 productName）。
        "Bitwarden.exe",
        // KeePass 2 与 KeePassXC 都没有打包应用。
        "KeePass.exe",
        "KeePassXC.exe",
    ];

    const DEFAULTS_REVISION: u32 = 2;
    /// 缺省名单各版本新增的条目，只补给更早版本写下的配置，补一次：之后用户移除了某一条，不会在下次启动时又被加回来。
    /// 没有写版本的配置是版本 1。
    const DEFAULTS_ADDED: [(u32, &'static str); 1] = [(2, "com.apple.Passwords")];

    fn default_apps(os: Os) -> &'static [&'static str] {
        match os {
            Os::MacOs => &Self::MACOS_APPS,
            Os::Windows => &Self::WINDOWS_APPS,
        }
    }

    pub fn default_for(os: Os) -> Self {
        Self {
            app_ids: Self::default_apps(os).iter().map(|id| (*id).to_owned()).collect(),
            app_names: Vec::new(),
            defaults_revision: Self::DEFAULTS_REVISION,
            window_rules: Vec::new(),
            exclude_private_browsing: true,
        }
    }

    /// 读不懂的地方一律报错，不挑能读的用：漏掉一条就是采集了用户不许采集的内容。
    fn decode(stored: &Value, os: Os) -> Option<Self> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Stored {
            bundle_ids: Option<Vec<String>>,
            app_names: Option<Vec<String>>,
            defaults_revision: Option<u32>,
            window_rules: Option<Vec<WindowPrivacyRule>>,
            exclude_private_browsing: Option<bool>,
        }
        let stored = Stored::deserialize(stored).ok()?;
        let defaults = Self::default_for(os);
        let revision = stored.defaults_revision.unwrap_or(1);
        let app_ids = match stored.bundle_ids {
            None => defaults.app_ids,
            Some(mut ids) => {
                for (added, id) in Self::DEFAULTS_ADDED {
                    let applies = added > revision && Self::default_apps(os).contains(&id);
                    if applies && !ids.iter().any(|existing| existing.eq_ignore_ascii_case(id)) {
                        ids.push(id.to_owned());
                    }
                }
                ids
            }
        };
        Some(Self {
            app_ids,
            app_names: stored.app_names.unwrap_or_default(),
            defaults_revision: revision.max(Self::DEFAULTS_REVISION),
            window_rules: stored.window_rules.unwrap_or_default(),
            exclude_private_browsing: stored.exclude_private_browsing.unwrap_or(true),
        })
    }
}

// MARK: 记忆与助手

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MemoryConfiguration {
    /// Markdown 导出的目录，可以以 `~` 开头。
    pub root: String,
    /// 新安装时记忆语言的初始值；之后以 Hub 为准。
    pub language: Language,
}

impl MemoryConfiguration {
    pub fn directory(&self, base: &BaseDirectories) -> PathBuf {
        base.expand(&self.root)
    }

    /// 绝对路径，或以 `~` 开头。相对路径没有意义：应用的当前目录不由用户决定。
    fn accepts(root: &str, os: Os) -> bool {
        if root == "~" || root.starts_with("~/") {
            return true;
        }
        match os {
            Os::MacOs => root.starts_with('/'),
            Os::Windows => {
                let bytes = root.as_bytes();
                let drive = bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':';
                (drive && matches!(bytes[2], b'\\' | b'/')) || root.starts_with(r"\\") || root.starts_with(r"~\")
            }
        }
    }
}

/// 助手可以读的范围与各自的等级上限。没有出现的范围禁止访问。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AssistantAccess(BTreeMap<&'static str, u8>);

impl AssistantAccess {
    /// 六个记忆主题、活动记录、感知数据。
    const SCOPES: [&'static str; 8] = [
        "activity",
        "memory:finance",
        "memory:general",
        "memory:goals",
        "memory:health",
        "memory:social",
        "memory:work",
        "observation",
    ];
    /// 可以开放给下游 Agent 的最高等级：L3 与 L4 不对任何 Agent 开放。
    const HIGHEST: u8 = 2;
    const PERSONAL: u8 = 1;

    /// 不认识的范围忽略，高于 L2 的按 L2。
    fn new<S: AsRef<str>>(levels: impl IntoIterator<Item = (S, u8)>) -> Self {
        let known = levels.into_iter().filter_map(|(scope, level)| {
            let scope = Self::SCOPES.into_iter().find(|known| *known == scope.as_ref())?;
            Some((scope, level.min(Self::HIGHEST)))
        });
        Self(known.collect())
    }

    fn decode(stored: &Value) -> Option<Self> {
        let levels: BTreeMap<String, i64> = Deserialize::deserialize(stored).ok()?;
        Some(Self::new(levels.into_iter().filter_map(|(scope, level)| {
            let level = u8::try_from(level).ok().filter(|level| *level <= 4)?;
            Some((scope, level))
        })))
    }

    /// v0.3.0 之前按分区勾选的写法：勾选的开放到 L1，`daily` 是活动记录。那时只要勾了任何一个就能检索感知数据。
    fn from_categories(stored: &Value) -> Option<Self> {
        let names: Vec<String> = Deserialize::deserialize(stored).ok()?;
        let scope = |name: String| if name == "daily" { "activity".to_owned() } else { format!("memory:{name}") };
        let mut access = Self::new(names.into_iter().map(|name| (scope(name), Self::PERSONAL)));
        if !access.0.is_empty() {
            access.0.insert("observation", Self::PERSONAL);
        }
        Some(access)
    }

    /// 各范围的上限，按范围名排序。
    pub fn ceilings(&self) -> impl Iterator<Item = (&'static str, PrivacyLevel)> {
        self.0.iter().map(|(scope, level)| {
            let level = match level {
                0 => PrivacyLevel::L0,
                1 => PrivacyLevel::L1,
                _ => PrivacyLevel::L2,
            };
            (*scope, level)
        })
    }
}

impl Default for AssistantAccess {
    /// 综合、工作、目标、活动记录与感知数据开放到 L1；社交、健康、财务不开放。
    fn default() -> Self {
        let scopes = ["memory:general", "memory:work", "memory:goals", "activity", "observation"];
        Self::new(scopes.map(|scope| (scope, Self::PERSONAL)))
    }
}

// MARK: 文件

/// 读出来的配置。
#[derive(Clone, Debug, PartialEq)]
pub struct Loaded {
    pub configuration: Configuration,
    /// 用了缺省值的项，写成文件里的路径（`screen.interval`）；整个文件读不出来时是 `config.json`。没有问题时为空。
    pub problems: Vec<String>,
    /// `exclusions` 就是用户写下的（或文件里没有写、本来就是缺省的）。
    ///
    /// 为 `false` 时**不能自动恢复采集**：用户可能排除了缺省名单以外的应用，此刻不知道是哪些。
    /// 等用户改好文件，或者看到提示之后自己再打开。
    pub exclusions_intact: bool,
}

#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("config.json: {0}")]
    Io(#[from] io::Error),
    #[error("config.json is not a JSON object")]
    Invalid,
}

#[derive(Clone, Debug)]
pub struct ConfigFile {
    path: PathBuf,
    os: Os,
    defaults: Configuration,
}

impl ConfigFile {
    /// `language` 是新安装时的记忆语言（[`Language::initial`]）。
    pub fn new(path: impl Into<PathBuf>, instance: &Instance, os: Os, language: Language) -> Self {
        Self { path: path.into(), os, defaults: Configuration::default_for(instance, os, language) }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// 读出配置。文件还不存在时写一份缺省的：用户可以照着改，Hub 也从里面取记忆语言的初始值。
    pub fn load(&self) -> Loaded {
        let object = match self.read() {
            Ok(Some(object)) => object,
            Ok(None) => {
                if let Err(error) = self.write(&self.defaults.to_object()) {
                    tracing::warn!(%error, "the default configuration could not be written");
                }
                return Loaded { configuration: self.defaults.clone(), problems: Vec::new(), exclusions_intact: true };
            }
            Err(error) => {
                tracing::error!(%error, "the configuration could not be read; using the defaults");
                let problems = vec!["config.json".to_owned()];
                return Loaded { configuration: self.defaults.clone(), problems, exclusions_intact: false };
            }
        };
        let loaded = self.decode(&object);
        if loaded.exclusions_intact {
            self.save_new_default_exclusions(&object, &loaded.configuration.exclusions);
        }
        loaded
    }

    /// 换掉聊天快捷键，其余的内容不动。文件读不懂时不写：整个覆盖会连同用户的排除规则一起丢掉。
    pub fn set_chat_hot_key(&self, hot_key: HotKey) -> Result<(), ConfigError> {
        let mut object = self.read()?.unwrap_or_else(|| self.defaults.to_object());
        section(&mut object, "assistant").insert("chatHotKey".into(), json!(hot_key));
        self.write(&object)
    }

    /// 补给旧配置的缺省条目只补一次，所以补完要连同版本一起存下来。存不下来时下次启动再补。
    fn save_new_default_exclusions(&self, object: &Object, exclusions: &ExclusionConfiguration) {
        let Some(stored) = object.get("exclusions") else { return };
        let is_current =
            stored.get("defaultsRevision").and_then(Value::as_u64) == Some(exclusions.defaults_revision.into());
        if is_current || stored.get("bundleIds").is_none_or(Value::is_null) {
            return;
        }
        let mut object = object.clone();
        let section = section(&mut object, "exclusions");
        section.insert("bundleIds".into(), json!(exclusions.app_ids));
        section.insert("defaultsRevision".into(), json!(exclusions.defaults_revision));
        if let Err(error) = self.write(&object) {
            tracing::warn!(%error, "the updated default exclusions could not be saved");
        }
    }

    fn read(&self) -> Result<Option<Object>, ConfigError> {
        let data = match std::fs::read(&self.path) {
            Ok(data) => data,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error.into()),
        };
        // Windows 的一些编辑器会在开头加上 BOM。
        let text = data.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(&data);
        serde_json::from_slice(text).map(Some).map_err(|_| ConfigError::Invalid)
    }

    fn write(&self, object: &Object) -> Result<(), ConfigError> {
        if let Some(directory) = self.path.parent() {
            std::fs::create_dir_all(directory)?;
        }
        let mut text = serde_json::to_vec_pretty(object).map_err(io::Error::from)?;
        text.push(b'\n');
        Ok(files::replace_durably(&self.path, &text)?)
    }

    fn decode(&self, object: &Object) -> Loaded {
        let defaults = &self.defaults;
        let mut problems = Vec::new();

        let mut screen = Section::new(object, "screen", &mut problems);
        let screen = ScreenConfiguration {
            interval: screen.read("interval", defaults.screen.interval, |value| {
                value.as_f64().filter(|v| ScreenConfiguration::INTERVALS.contains(v)).map(Duration::from_secs_f64)
            }),
            target_height: screen.read("targetHeight", defaults.screen.target_height, |value| {
                integer(value).filter(|v| ScreenConfiguration::TARGET_HEIGHTS.contains(v))?.try_into().ok()
            }),
            encode_quality: screen.read("encodeQuality", defaults.screen.encode_quality, |value| {
                value.as_f64().filter(|v| (0.0..=1.0).contains(v))
            }),
            trigger: screen.read("trigger", defaults.screen.trigger, |value| match value.as_str()? {
                "events" => Some(CaptureTrigger::Events),
                "timer" => Some(CaptureTrigger::Timer),
                _ => None,
            }),
            recognition_height: screen.read("recognitionHeight", defaults.screen.recognition_height, |value| {
                integer(value).filter(|v| ScreenConfiguration::RECOGNITION_HEIGHTS.contains(v))?.try_into().ok()
            }),
        };

        let exclusions = match object.get("exclusions").filter(|stored| !stored.is_null()) {
            None => Some(defaults.exclusions.clone()),
            Some(stored) => ExclusionConfiguration::decode(stored, self.os),
        };
        let exclusions_intact = exclusions.is_some();
        if !exclusions_intact {
            problems.push("exclusions".to_owned());
        }

        let mut spool = Section::new(object, "spool", &mut problems);
        let spool = SpoolLimits {
            max_bytes: spool.read("maxBytes", defaults.spool.max_bytes, |value| {
                integer(value).filter(|v| *v >= SpoolLimits::MIN_BYTES)
            }),
            max_age: spool.read("maxAge", defaults.spool.max_age, |value| {
                let age = Duration::try_from_secs_f64(value.as_f64()?).ok()?;
                (age >= SpoolLimits::MIN_AGE).then_some(age)
            }),
        };

        let mut memory = Section::new(object, "memory", &mut problems);
        let memory = MemoryConfiguration {
            root: memory.read("root", defaults.memory.root.clone(), |value| {
                let root = value.as_str()?.trim();
                MemoryConfiguration::accepts(root, self.os).then(|| root.to_owned())
            }),
            language: memory.read("language", defaults.memory.language, |value| Language::from_tag(value.as_str()?)),
        };

        let recognition_duty_cycle = Section::new(object, "observations", &mut problems).read(
            "ocrDutyCycle",
            defaults.recognition_duty_cycle,
            |value| value.as_f64().filter(|v| *v > 0.0 && *v <= 1.0),
        );

        let mut assistant = Section::new(object, "assistant", &mut problems);
        let chat_hot_key = assistant.read("chatHotKey", defaults.chat_hot_key, |value| HotKey::deserialize(value).ok());
        let legacy = assistant.fields.and_then(|fields| fields.get("memoryCategories"));
        let legacy = legacy.and_then(AssistantAccess::from_categories);
        let initial_assistant_access = assistant.read(
            "memoryAccess",
            legacy.unwrap_or_else(|| defaults.initial_assistant_access.clone()),
            AssistantAccess::decode,
        );

        let configuration = Configuration {
            screen,
            exclusions: exclusions.unwrap_or_else(|| defaults.exclusions.clone()),
            spool,
            memory,
            recognition_duty_cycle,
            chat_hot_key,
            initial_assistant_access,
        };
        Loaded { configuration, problems, exclusions_intact }
    }
}

impl Configuration {
    fn to_object(&self) -> Object {
        let object = json!({
            "screen": {
                "interval": self.screen.interval.as_secs(),
                "targetHeight": self.screen.target_height,
                "encodeQuality": self.screen.encode_quality,
                "trigger": match self.screen.trigger {
                    CaptureTrigger::Events => "events",
                    CaptureTrigger::Timer => "timer",
                },
                "recognitionHeight": self.screen.recognition_height,
            },
            "exclusions": self.exclusions,
            "spool": { "maxBytes": self.spool.max_bytes, "maxAge": self.spool.max_age.as_secs() },
            "memory": { "root": self.memory.root, "language": self.memory.language.tag() },
            "observations": { "ocrDutyCycle": self.recognition_duty_cycle },
            "assistant": { "memoryAccess": self.initial_assistant_access.0, "chatHotKey": self.chat_hot_key },
        });
        match object {
            Value::Object(object) => object,
            _ => unreachable!("built as an object above"),
        }
    }
}

/// 文件里的一段。逐项读，不合法的记下来。
struct Section<'a> {
    name: &'static str,
    fields: Option<&'a Object>,
    problems: &'a mut Vec<String>,
}

impl<'a> Section<'a> {
    fn new(object: &'a Object, name: &'static str, problems: &'a mut Vec<String>) -> Self {
        let fields = match object.get(name) {
            None | Some(Value::Null) => None,
            Some(Value::Object(fields)) => Some(fields),
            Some(_) => {
                problems.push(name.to_owned());
                None
            }
        };
        Self { name, fields, problems }
    }

    /// 没有写（或写成 null）时是缺省值；写了但 `parse` 不接受时也用缺省值，并记下来。
    fn read<T>(&mut self, key: &str, default: T, parse: impl FnOnce(&Value) -> Option<T>) -> T {
        match self.fields.and_then(|fields| fields.get(key)).filter(|value| !value.is_null()) {
            None => default,
            Some(value) => parse(value).unwrap_or_else(|| {
                self.problems.push(format!("{}.{key}", self.name));
                default
            }),
        }
    }
}

/// 非负整数。`10.0` 也接受：手改的 JSON 里两种写法都会出现。
fn integer(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| {
        let number = value.as_f64()?;
        let whole = number.fract() == 0.0 && (0.0..=9_007_199_254_740_992.0).contains(&number);
        whole.then_some(number as u64)
    })
}

/// 取出（没有时新建）一段以便修改。
fn section<'a>(object: &'a mut Object, name: &str) -> &'a mut Object {
    let value = object.entry(name).or_insert(Value::Null);
    if !value.is_object() {
        *value = Value::Object(Object::new());
    }
    value.as_object_mut().expect("just made an object")
}

#[cfg(test)]
mod tests;
