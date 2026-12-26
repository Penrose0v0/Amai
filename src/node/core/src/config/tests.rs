use super::*;

struct Fixture {
    directory: tempfile::TempDir,
    file: ConfigFile,
}

impl Fixture {
    fn new() -> Self {
        Self::on(Os::MacOs)
    }

    fn on(os: Os) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("Amai/config.json");
        Self { file: ConfigFile::new(path, &Instance::official(), os, Language::Ja), directory }
    }

    fn with(text: &str) -> Self {
        let fixture = Self::new();
        fixture.write(text);
        fixture
    }

    fn write(&self, text: &str) {
        std::fs::create_dir_all(self.file.path().parent().unwrap()).unwrap();
        std::fs::write(self.file.path(), text).unwrap();
    }

    fn text(&self) -> String {
        std::fs::read_to_string(self.file.path()).unwrap()
    }

    fn json(&self) -> Value {
        serde_json::from_str(&self.text()).unwrap()
    }
}

fn defaults() -> Configuration {
    Configuration::default_for(&Instance::official(), Os::MacOs, Language::Ja)
}

fn ceilings(access: &AssistantAccess) -> Vec<(&'static str, PrivacyLevel)> {
    access.ceilings().collect()
}

#[test]
fn a_new_installation_gets_a_file_that_reads_back_as_the_defaults() {
    for os in [Os::MacOs, Os::Windows] {
        let fixture = Fixture::on(os);
        let first = fixture.file.load();
        assert_eq!(first.configuration, Configuration::default_for(&Instance::official(), os, Language::Ja));
        assert!(first.problems.is_empty() && first.exclusions_intact);
        assert_eq!(fixture.file.load(), first);
        assert_eq!(fixture.json()["memory"], json!({ "root": "~/.amai/memory", "language": "ja" }));
        assert_eq!(fixture.json()["screen"]["interval"], json!(10));
    }
}

#[test]
fn defaults_exclude_the_password_managers_of_the_platform() {
    let apps = |os| ExclusionConfiguration::default_for(os).app_ids;
    assert!(apps(Os::MacOs).iter().any(|id| id == "com.apple.Passwords"));
    assert!(apps(Os::Windows).iter().any(|id| id == "1Password.exe"));
    assert!(apps(Os::Windows).iter().all(|id| !id.starts_with("com.")));
}

#[test]
fn missing_and_unknown_keys_use_the_defaults_without_a_warning() {
    let fixture = Fixture::with(
        r#"{"screen": {"interval": 20, "jpegQuality": 0.75}, "spool": {"maxAge": 3600, "maxBytes": null}}"#,
    );
    let loaded = fixture.file.load();
    assert_eq!(loaded.problems, Vec::<String>::new());
    let mut expected = defaults();
    expected.screen.interval = Duration::from_secs(20);
    expected.spool.max_age = Duration::from_secs(3600);
    assert_eq!(loaded.configuration, expected);

    assert_eq!(Fixture::with("{}").file.load().configuration, defaults());
}

#[test]
fn one_bad_value_does_not_discard_the_rest() {
    let cases = [
        ("screen.interval", json!({ "screen": { "interval": 7 } })),
        ("screen.targetHeight", json!({ "screen": { "targetHeight": 900 } })),
        ("screen.encodeQuality", json!({ "screen": { "encodeQuality": 1.5 } })),
        ("screen.trigger", json!({ "screen": { "trigger": "sometimes" } })),
        ("screen.recognitionHeight", json!({ "screen": { "recognitionHeight": 100 } })),
        ("screen", json!({ "screen": [1, 2] })),
        ("spool.maxBytes", json!({ "spool": { "maxBytes": 1024 } })),
        ("spool.maxAge", json!({ "spool": { "maxAge": 60 } })),
        ("spool.maxAge", json!({ "spool": { "maxAge": "72h" } })),
        ("memory.root", json!({ "memory": { "root": "notes/memory" } })),
        ("memory.root", json!({ "memory": { "root": "  " } })),
        ("observations.ocrDutyCycle", json!({ "observations": { "ocrDutyCycle": 0 } })),
        ("assistant.chatHotKey", json!({ "assistant": { "chatHotKey": "cmd-space" } })),
    ];
    for (item, mut content) in cases {
        content["exclusions"] = json!({ "bundleIds": ["com.example.vault"], "defaultsRevision": 2 });
        let loaded = Fixture::with(&content.to_string()).file.load();
        assert_eq!(loaded.problems, [item], "{content}");
        assert!(loaded.exclusions_intact);
        assert_eq!(loaded.configuration.exclusions.app_ids, ["com.example.vault"]);
        let expected = Configuration { exclusions: loaded.configuration.exclusions.clone(), ..defaults() };
        assert_eq!(loaded.configuration, expected, "{content}");
    }
}

/// 边界与已经安装的版本相同：它接受的都接受，过了边界的都不接受。
#[test]
fn values_are_accepted_up_to_their_limits() {
    let limits = [
        ("screen", "interval", json!([1, 5, 10, 20, 30, 60]), json!([0, 2, 59, 61])),
        ("screen", "targetHeight", json!([720, 1080]), json!([719, 1081])),
        ("screen", "recognitionHeight", json!([720, 4320]), json!([719, 4321])),
        ("screen", "encodeQuality", json!([0, 1]), json!([-0.01, 1.01])),
        ("spool", "maxBytes", json!([67_108_864]), json!([67_108_863])),
        ("spool", "maxAge", json!([600]), json!([599])),
        ("observations", "ocrDutyCycle", json!([0.01, 1]), json!([0, 1.01])),
    ];
    for (section, key, accepted, refused) in limits {
        let problems = |value: &Value| {
            let content = json!({ section: { key: value } });
            Fixture::with(&content.to_string()).file.load().problems
        };
        for value in accepted.as_array().unwrap() {
            assert_eq!(problems(value), Vec::<String>::new(), "{section}.{key} = {value}");
        }
        for value in refused.as_array().unwrap() {
            assert_eq!(problems(value), [format!("{section}.{key}")], "{value}");
        }
    }
}

/// 告诉用户的范围就是检查用的范围：照着写的都接受，过了边上的数就不接受。
#[test]
fn what_is_said_to_be_allowed_is_what_is_accepted() {
    use amai_contract::node::{ConfigRule as Rule, ConfigUnit as Unit};
    let accepts = |item: &str, value: &str| {
        let (section, key) = item.split_once('.').unwrap();
        let loaded = Fixture::with(&format!(r#"{{"{section}": {{"{key}": {value}}}}}"#)).file.load();
        assert!(loaded.problems.is_empty() || loaded.problems == [item], "{item} = {value}");
        loaded.problems.is_empty()
    };
    for (item, unit) in [
        ("screen.interval", Unit::Seconds),
        ("screen.targetHeight", Unit::Unspecified),
        ("screen.recognitionHeight", Unit::Unspecified),
        ("screen.encodeQuality", Unit::Unspecified),
        ("screen.trigger", Unit::Unspecified),
        ("spool.maxBytes", Unit::Bytes),
        ("spool.maxAge", Unit::Seconds),
        ("memory.language", Unit::Unspecified),
        ("observations.ocrDutyCycle", Unit::Unspecified),
    ] {
        let problem = problem(item);
        assert_eq!((problem.item.as_str(), problem.unit), (item, unit.into()));
        let rule = problem.rule.as_known().unwrap();
        let accepted: Vec<bool> = problem.values.iter().map(|value| accepts(item, value)).collect();
        let beyond = |index: usize, step: f64| {
            let value: f64 = problem.values[index].parse().unwrap();
            accepts(item, &(value + step).to_string())
        };
        match rule {
            Rule::OneOf => assert!(accepted.len() > 1 && accepted.iter().all(|accepted| *accepted), "{item}"),
            Rule::Between => {
                assert_eq!(accepted, [true, true], "{item}");
                assert!(!beyond(0, -1.0) && !beyond(1, 1.0), "{item}");
            }
            Rule::AboveUpTo => {
                assert_eq!(accepted, [false, true], "{item}");
                assert!(!beyond(1, 1.0), "{item}");
            }
            Rule::AtLeast => {
                assert_eq!(accepted, [true], "{item}");
                assert!(!beyond(0, -1.0), "{item}");
            }
            Rule::AbsolutePath | Rule::Unspecified => panic!("{item}"),
        }
    }
    assert_eq!(problem("memory.root").rule, Rule::AbsolutePath);
    // 读不懂的一整段、整个文件：只有路径。
    for item in ["screen", "exclusions", "assistant.chatHotKey", "config.json"] {
        let expected = amai_contract::node::ConfigProblem { item: item.into(), ..Default::default() };
        assert_eq!(problem(item), expected);
    }
}

#[test]
fn whole_numbers_may_be_written_as_decimals() {
    let fixture = Fixture::with(r#"{"screen": {"interval": 5.0, "targetHeight": 720.0, "recognitionHeight": 1440}}"#);
    let screen = fixture.file.load().configuration.screen;
    assert_eq!((screen.interval, screen.target_height, screen.recognition_height), (Duration::from_secs(5), 720, 1440));
}

#[test]
fn unreadable_exclusions_are_never_treated_as_the_defaults() {
    for exclusions in [
        json!([]),
        json!({ "bundleIds": "com.example.vault" }),
        json!({ "bundleIds": ["com.example.vault", 7] }),
        json!({ "windowRules": [{ "titleContains": 3 }] }),
        json!({ "excludePrivateBrowsing": "yes" }),
    ] {
        let content = json!({ "exclusions": exclusions, "screen": { "interval": 30 } }).to_string();
        let fixture = Fixture::with(&content);
        let loaded = fixture.file.load();
        assert!(!loaded.exclusions_intact, "{content}");
        assert_eq!(loaded.problems, ["exclusions"]);
        // 缺省名单仍然有效，其余的设置照用户写的来，文件不改动。
        assert_eq!(loaded.configuration.exclusions, defaults().exclusions);
        assert_eq!(loaded.configuration.screen.interval, Duration::from_secs(30));
        assert_eq!(fixture.text(), content);
    }
}

#[test]
fn a_file_that_is_not_json_is_reported_and_left_alone() {
    for text in ["", "{\"screen\": ", "[]", "null"] {
        let fixture = Fixture::with(text);
        let loaded = fixture.file.load();
        assert_eq!(loaded.configuration, defaults());
        assert_eq!(loaded.problems, ["config.json"]);
        assert!(!loaded.exclusions_intact);
        let hot_key = HotKey::presets(Os::MacOs)[2];
        assert!(matches!(fixture.file.set_chat_hot_key(hot_key), Err(ConfigError::Invalid)));
        assert_eq!(fixture.text(), text);
    }
}

#[cfg(unix)]
#[test]
fn a_file_that_cannot_be_opened_is_not_a_new_installation() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = Fixture::with(r#"{"exclusions": {"bundleIds": ["com.example.vault"]}}"#);
    let set_mode = |mode| std::fs::set_permissions(fixture.file.path(), PermissionsExt::from_mode(mode)).unwrap();
    set_mode(0o000);
    let loaded = fixture.file.load();
    set_mode(0o600);
    assert_eq!(loaded.problems, ["config.json"]);
    assert!(!loaded.exclusions_intact);
    assert!(fixture.text().contains("com.example.vault"));
}

#[test]
fn new_default_exclusions_are_added_once() {
    let fixture = Fixture::with(
        r#"{"exclusions": {"bundleIds": ["com.1password.1password", "com.example.custom"], "appNames": ["Vault"], "note": 1}}"#,
    );
    let migrated = fixture.file.load().configuration.exclusions;
    assert_eq!(migrated.app_ids, ["com.1password.1password", "com.example.custom", "com.apple.Passwords"]);
    assert_eq!(migrated.app_names, ["Vault"]);
    assert_eq!(fixture.json()["exclusions"]["defaultsRevision"], json!(2));
    assert_eq!(fixture.json()["exclusions"]["note"], json!(1));

    // 用户移除之后不再加回来。
    let mut edited = fixture.json();
    edited["exclusions"]["bundleIds"] = json!(["com.example.custom"]);
    fixture.write(&edited.to_string());
    assert_eq!(fixture.file.load().configuration.exclusions.app_ids, ["com.example.custom"]);

    // 已经有的（大小写不同也算）不重复添加；没有写名单的跟随缺省名单，不写回。
    let same = Fixture::with(r#"{"exclusions": {"bundleIds": ["COM.apple.passwords"]}}"#);
    assert_eq!(same.file.load().configuration.exclusions.app_ids, ["COM.apple.passwords"]);
    let content = r#"{"exclusions": {"appNames": ["Vault"]}}"#;
    let unlisted = Fixture::with(content);
    assert_eq!(unlisted.file.load().configuration.exclusions.app_ids, defaults().exclusions.app_ids);
    assert_eq!(unlisted.text(), content);
}

#[test]
fn window_rules_are_read() {
    let fixture = Fixture::with(
        r#"{"exclusions": {"windowRules": [{"bundleId": "com.example.mail", "titleContains": "Payroll"}, {"titleContains": "密码"}], "excludePrivateBrowsing": false}}"#,
    );
    let exclusions = fixture.file.load().configuration.exclusions;
    let rule = |app_id: Option<&str>, title: &str| WindowPrivacyRule {
        app_id: app_id.map(str::to_owned),
        title_contains: title.to_owned(),
    };
    assert_eq!(exclusions.window_rules, [rule(Some("com.example.mail"), "Payroll"), rule(None, "密码")]);
    assert!(!exclusions.exclude_private_browsing);
}

/// macOS 上已经安装的版本写出的文件（合成数据），加上它不认识的几项。
const WRITTEN_BY_THE_INSTALLED_VERSION: &str = r##"{
  "assistant" : {
    "agent" : {
      "source" : {
        "anthropicEffort" : "high",
        "anthropicModel" : "claude-sonnet-5-5",
        "chatgptModel" : "",
        "chatgptReasoningEffort" : "low",
        "claudeCodeModel" : "sonnet",
        "claudeCodePath" : "",
        "mode" : "claudeCode",
        "openaiBaseURL" : "https://api.openai.com/v1",
        "openaiModel" : "",
        "openaiReasoningEffort" : "",
        "provider" : "anthropic"
      }
    },
    "chatHotKey" : {
      "keyCode" : 49,
      "modifiers" : 2560
    },
    "cloudAcknowledged" : true,
    "memoryAccess" : {
      "activity" : 1,
      "memory:health" : 0,
      "memory:work" : 2,
      "observation" : 1
    },
    "screenUserInput" : false
  },
  "consolidationModel" : {
    "mode" : "apiKey",
    "openaiBaseURL" : "http://127.0.0.1:11434/v1",
    "openaiModel" : "synthetic:9b",
    "provider" : "openai"
  },
  "exclusions" : {
    "appNames" : [
      "Vault"
    ],
    "bundleIds" : [
      "com.1password.1password",
      "com.example.bank"
    ],
    "defaultsRevision" : 2,
    "excludePrivateBrowsing" : true,
    "windowRules" : [
      {
        "bundleId" : "com.example.mail",
        "titleContains" : "Payroll"
      }
    ]
  },
  "extraction" : {
    "modelTag" : "synthetic"
  },
  "future" : {
    "list" : [1, 2.5, null, "文字 \"quoted\" / slash", { "nested" : [] }],
    "large" : 9007199254740993
  },
  "mcp" : {
    "categories" : [
      "general",
      "health"
    ],
    "enabled" : true
  },
  "memory" : {
    "language" : "en",
    "root" : "~/Documents/Memory"
  },
  "memoryGeneration" : {
    "confirmedCloudEngine" : null,
    "enabled" : true,
    "initialBackfillHours" : 24
  },
  "observations" : {
    "backfillHours" : 48,
    "cloudEngineImages" : true,
    "enabled" : true,
    "imageRetentionDays" : null,
    "ocrDutyCycle" : 0.45,
    "source" : "windows",
    "storesImages" : false,
    "textRetentionDays" : 90
  },
  "screen" : {
    "encodeQuality" : 0.55,
    "interval" : 20,
    "recognitionHeight" : 2160,
    "targetHeight" : 1080,
    "trigger" : "timer"
  },
  "spool" : {
    "maxAge" : 86400,
    "maxBytes" : 1073741824
  }
}"##;

#[test]
fn a_file_from_the_installed_version_is_understood() {
    let loaded = Fixture::with(WRITTEN_BY_THE_INSTALLED_VERSION).file.load();
    assert!(loaded.problems.is_empty() && loaded.exclusions_intact);
    let configuration = loaded.configuration;
    assert_eq!(
        configuration.screen,
        ScreenConfiguration {
            interval: Duration::from_secs(20),
            trigger: CaptureTrigger::Timer,
            ..ScreenConfiguration::default()
        }
    );
    assert_eq!(configuration.spool, SpoolLimits { max_bytes: 1 << 30, max_age: Duration::from_secs(86_400) });
    assert_eq!(configuration.exclusions.app_ids, ["com.1password.1password", "com.example.bank"]);
    assert_eq!(configuration.exclusions.app_names, ["Vault"]);
    assert_eq!(configuration.memory, MemoryConfiguration { root: "~/Documents/Memory".into(), language: Language::En });
    assert_eq!(configuration.recognition_duty_cycle, 0.45);
    assert_eq!(configuration.chat_hot_key.title(Os::MacOs), "⌥⇧Space");
    assert_eq!(
        ceilings(&configuration.initial_assistant_access),
        [
            ("activity", PrivacyLevel::L1),
            ("memory:health", PrivacyLevel::L0),
            ("memory:work", PrivacyLevel::L2),
            ("observation", PrivacyLevel::L1),
        ]
    );
}

#[test]
fn saving_the_hot_key_changes_nothing_else() {
    let fixture = Fixture::with(WRITTEN_BY_THE_INSTALLED_VERSION);
    let hot_key = HotKey::presets(Os::MacOs)[0];
    fixture.file.set_chat_hot_key(hot_key).unwrap();
    assert_eq!(fixture.file.load().configuration.chat_hot_key, hot_key);

    let mut expected: Value = serde_json::from_str(WRITTEN_BY_THE_INSTALLED_VERSION).unwrap();
    expected["assistant"]["chatHotKey"] = json!({ "keyCode": 49, "modifiers": 768 });
    // 连同顺序一起比较。
    assert_eq!(fixture.text().trim_end(), serde_json::to_string_pretty(&expected).unwrap());
    assert_eq!(std::fs::read_dir(fixture.directory.path().join("Amai")).unwrap().count(), 1);
}

#[test]
fn saving_the_hot_key_works_without_an_assistant_section() {
    let hot_key = HotKey::presets(Os::MacOs)[1];
    for text in [r#"{"other": 1}"#, r#"{"other": 1, "assistant": null}"#] {
        let fixture = Fixture::with(text);
        fixture.file.set_chat_hot_key(hot_key).unwrap();
        assert_eq!(fixture.json()["other"], json!(1));
        assert_eq!(fixture.file.load().configuration.chat_hot_key, hot_key);
    }
    let missing = Fixture::new();
    missing.file.set_chat_hot_key(hot_key).unwrap();
    assert_eq!(missing.file.load().configuration, Configuration { chat_hot_key: hot_key, ..defaults() });
}

#[test]
fn a_byte_order_mark_is_ignored() {
    let loaded = Fixture::with("\u{feff}{\"screen\": {\"interval\": 60}}").file.load();
    assert!(loaded.problems.is_empty());
    assert_eq!(loaded.configuration.screen.interval, Duration::from_secs(60));
}

#[test]
fn the_memory_directory_must_not_depend_on_the_current_directory() {
    for (root, macos, windows) in [
        ("~", true, true),
        ("~/notes", true, true),
        ("/Volumes/data", true, false),
        (r"C:\Users\me\notes", false, true),
        ("D:/notes", false, true),
        (r"\\server\share", false, true),
        (r"~\notes", false, true),
        ("C:notes", false, false),
        ("notes", false, false),
        ("~other/notes", false, false),
        ("", false, false),
    ] {
        assert_eq!(MemoryConfiguration::accepts(root, Os::MacOs), macos, "{root}");
        assert_eq!(MemoryConfiguration::accepts(root, Os::Windows), windows, "{root}");
    }
    let base = BaseDirectories { app_data: "/data".into(), home: "/home/me".into() };
    let memory = MemoryConfiguration { root: "~/notes".into(), language: Language::En };
    assert_eq!(memory.directory(&base), Path::new("/home/me/notes"));
}

#[test]
fn assistant_access_is_limited_to_known_scopes_and_l2() {
    let read = |assistant: Value| {
        let loaded = Fixture::with(&json!({ "assistant": assistant }).to_string()).file.load();
        ceilings(&loaded.configuration.initial_assistant_access)
    };
    let personal = |scopes: &[&'static str]| scopes.iter().map(|scope| (*scope, PrivacyLevel::L1)).collect::<Vec<_>>();
    let default = personal(&["activity", "memory:general", "memory:goals", "memory:work", "observation"]);

    assert_eq!(read(json!({})), default);
    assert_eq!(read(json!({ "memoryAccess": {} })), []);
    assert_eq!(
        read(json!({ "memoryAccess": { "memory:work": 4, "memory:secret": 1, "activity": 9, "observation": -1 } })),
        [("memory:work", PrivacyLevel::L2)]
    );
    assert_eq!(read(json!({ "memoryAccess": "all" })), default);

    // 按分区勾选的旧写法。
    assert_eq!(
        read(json!({ "memoryCategories": ["work", "daily", "unknown"] })),
        personal(&["activity", "memory:work", "observation"])
    );
    assert_eq!(read(json!({ "memoryCategories": ["unknown"] })), []);
    assert_eq!(
        read(json!({ "memoryCategories": ["work"], "memoryAccess": { "memory:goals": 0 } })),
        [("memory:goals", PrivacyLevel::L0)]
    );
}
