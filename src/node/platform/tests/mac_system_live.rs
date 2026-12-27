//! 系统信息类适配器在真机上的检查：与系统自带的命令给出的结果对照。
//!
//! 只读系统状态；偏好与钥匙串只用测试自己的域和服务名，用完删除。不输出设备名、地址等本机信息。

#![cfg(target_os = "macos")]

use std::process::Command;
use std::time::Duration;

use amai_node_core::config::Language;
use amai_node_core::platform::{
    AppCatalog, EventCounterSource, IdleTimeSource, PowerSource, SecretStore, SecureInput, SecureInputDetector,
};
use amai_node_core::preferences::{Preference, PreferenceStore};
use amai_node_platform::macos::{
    DefaultsPreferences, KeychainSecretStore, SystemAppCatalog, SystemEventCounterSource, SystemIdleTimeSource,
    SystemPowerSource, SystemSecureInputDetector, device,
};

fn output(program: &str, arguments: &[&str]) -> String {
    let output = Command::new(program).args(arguments).output().expect("running a system tool");
    String::from_utf8_lossy(&output.stdout).trim().to_owned()
}

#[test]
fn counters_only_grow_and_carry_a_mouse_position() {
    let first = SystemEventCounterSource.sample();
    std::thread::sleep(Duration::from_millis(50));
    let second = SystemEventCounterSource.sample();
    // 计数会回绕，只能按差值比较；测试期间最多有人敲了几下。
    for (before, after) in [
        (first.key_down, second.key_down),
        (first.left_mouse_down, second.left_mouse_down),
        (first.scroll_wheel, second.scroll_wheel),
    ] {
        assert!(after.wrapping_sub(before) < 1000);
    }
    let location = second.mouse_location.expect("the mouse has a position");
    assert!(location.x.is_finite() && location.y.is_finite());
}

#[test]
fn idle_time_covers_every_kind_of_input() {
    let any = SystemIdleTimeSource.seconds_since_last_input();
    let keyboard = SystemIdleTimeSource.seconds_since_last_key_down().expect("macOS reports the keyboard separately");
    assert!(any.is_finite() && any >= 0.0);
    assert!(any <= keyboard + 0.1, "any input is at least as recent as the last key press");
}

#[test]
fn secure_input_is_always_known() {
    assert_ne!(SystemSecureInputDetector.secure_input(), SecureInput::Unknown);
}

#[test]
fn power_matches_pmset() {
    let snapshot = SystemPowerSource.snapshot();
    let reported = output("/usr/bin/pmset", &["-g", "batt"]);
    assert_eq!(snapshot.on_ac_power, reported.contains("'AC Power'"));
    let percent = reported
        .lines()
        .find(|line| line.contains("InternalBattery"))
        .and_then(|line| line.split('\t').nth(1)?.split('%').next()?.trim().parse::<i32>().ok());
    match (snapshot.battery_percent, percent) {
        // 两次读取之间可能恰好变了 1%。
        (Some(actual), Some(expected)) => assert!((i32::from(actual) - expected).abs() <= 1),
        (actual, expected) => assert_eq!(actual.is_some(), expected.is_some()),
    }
}

#[test]
fn the_device_reports_its_name_and_addresses() {
    let name = output("/usr/sbin/scutil", &["--get", "ComputerName"]);
    assert!(device::device_name() == name || name.is_empty());

    let addresses = device::local_addresses();
    let interfaces = output("/sbin/ifconfig", &["-a"]);
    let bonjour = format!("{}.local", output("/usr/sbin/scutil", &["--get", "LocalHostName"]));
    for (index, address) in addresses.iter().enumerate() {
        assert!(!addresses[..index].contains(address), "addresses are unique");
        assert!(!address.starts_with("127.") && !address.starts_with("169.254."));
        assert!(interfaces.contains(&format!("inet {address} ")) || *address == bonjour);
    }
    assert!(addresses.last() == Some(&bonjour));
}

/// 用户在应用里选过语言时，系统给这个进程的列表以它开头，而"跟随系统"要的是系统的。
#[test]
fn the_system_languages_are_not_the_one_chosen_in_the_app() {
    const EXPECTED: &str = "AMAI_TEST_SYSTEM_LANGUAGES";
    let languages = device::languages();
    if let Ok(expected) = std::env::var(EXPECTED) {
        assert_eq!(languages.join(" "), expected);
        return;
    }
    assert!(!languages.is_empty());
    let test = "the_system_languages_are_not_the_one_chosen_in_the_app";
    run_again(test, &["-AppleLanguages", "(fr)"], (EXPECTED, &languages.join(" ")));
}

#[test]
fn dates_and_times_follow_the_region_and_clock_of_the_system() {
    const EXPECTED: &str = "AMAI_TEST_REGIONAL_FORMAT";
    let tag = device::regional_format().tag(Language::En);
    if let Ok(expected) = std::env::var(EXPECTED) {
        assert_eq!(tag, expected);
        return;
    }
    assert!(tag.starts_with("en-") && tag.contains("-hc-h"), "{tag}");
    // 系统设置里"24 小时制"的开关写成这两项。都不是时按地区的习惯。
    let test = "dates_and_times_follow_the_region_and_clock_of_the_system";
    for (locale, [force_12, force_24], expected) in [
        ("en_US", ["<false/>", "<false/>"], "en-US-u-ca-gregory-hc-h12"),
        ("en_US", ["<false/>", "<true/>"], "en-US-u-ca-gregory-hc-h23"),
        ("en_US@rg=gbzzzz", ["<false/>", "<false/>"], "en-GB-u-ca-gregory-hc-h23"),
        ("zh-Hans_JP", ["<false/>", "<false/>"], "en-JP-u-ca-gregory-hc-h23"),
        ("ja_JP", ["<true/>", "<false/>"], "en-JP-u-ca-gregory-hc-h11"),
    ] {
        let settings =
            ["-AppleLocale", locale, "-AppleICUForce12HourTime", force_12, "-AppleICUForce24HourTime", force_24];
        run_again(test, &settings, (EXPECTED, expected));
    }
}

/// 换一组系统设置，再运行自己一次。启动参数与应用自己的偏好一样排在全局域之前，又不用写任何偏好。
fn run_again(test: &str, settings: &[&str], (variable, expected): (&str, &str)) {
    let this = std::env::current_exe().expect("the path of this test");
    let status = Command::new(this).args(["--exact", test, "--"]).args(settings).env(variable, expected).status();
    assert!(status.is_ok_and(|status| status.success()), "{settings:?}");
}

#[test]
fn installed_apps_have_a_name_and_an_icon_of_the_requested_size() {
    let catalog = SystemAppCatalog::default();
    let finder = catalog.info("com.apple.finder", 64).expect("the Finder is always installed");
    assert!(!finder.name.is_empty() && !finder.name.ends_with(".app"));
    let icon = finder.icon.clone().expect("an icon");
    assert_eq!(png_size(&icon), (64, 64));
    // 再次询问得到同一份结果，换一个尺寸重新画。
    assert_eq!(catalog.info("com.apple.finder", 64), Some(finder));
    let small = catalog.info("com.apple.finder", 32).and_then(|app| app.icon).expect("an icon");
    assert_eq!(png_size(&small), (32, 32));

    // 只要名字。
    let name = catalog.info("com.apple.finder", 0).expect("the Finder is always installed");
    assert!(!name.name.is_empty() && name.icon.is_none());

    assert_eq!(catalog.info("com.example.not-installed", 64), None);
    assert_eq!(catalog.info("", 64), None);
}

/// PNG 文件头里的宽与高。
fn png_size(png: &[u8]) -> (u32, u32) {
    assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n");
    let number = |at: usize| u32::from_be_bytes(png[at..at + 4].try_into().expect("four bytes"));
    (number(16), number(20))
}

// MARK: 偏好

/// 测试自己的偏好域，结束时连同文件一起删掉。
struct TestDomain(String);

impl TestDomain {
    fn new(purpose: &str) -> Self {
        Self(format!("com.amai.node-test.mac-system.{purpose}.{}", std::process::id()))
    }
}

impl Drop for TestDomain {
    fn drop(&mut self) {
        // 域已经是空的时候 `defaults` 会报错，不影响清理。
        let _ = Command::new("/usr/bin/defaults").args(["delete", &self.0]).output();
        if let Some(home) = std::env::home_dir() {
            let _ = std::fs::remove_file(home.join(format!("Library/Preferences/{}.plist", self.0)));
        }
    }
}

#[test]
fn preferences_are_shared_with_the_defaults_system() {
    let domain = TestDomain::new("shared");
    let preferences = DefaultsPreferences::new(&*domain.0);
    let read = |key: &str| output("/usr/bin/defaults", &["read", &domain.0, key]);

    assert_eq!(preferences.get("flag"), None);
    let values = [
        ("flag", Preference::Boolean(true), "1"),
        ("number", Preference::Integer(-42), "-42"),
        ("text", Preference::Text("一段文字 \"a\"".into()), ""),
        ("list", Preference::List(vec!["ja".into(), "en".into()]), "(\n    ja,\n    en\n)"),
        ("data", Preference::Data(vec![0, 255, 10]), "{length = 3, bytes = 0x00ff0a}"),
    ];
    for (key, value, printed) in values {
        preferences.set(key, value.clone()).expect("writing a preference");
        assert_eq!(preferences.get(key), Some(value));
        if !printed.is_empty() {
            assert_eq!(read(key), printed);
        }
    }

    // 别的程序（包括 Swift 的 `UserDefaults`）写的也读得到，类型照旧区分。
    let written =
        [["flag", "-bool", "false"], ["number", "-int", "7"], ["text", "-string", "7"], ["data", "-data", "7b7d"]];
    for arguments in written {
        let status = Command::new("/usr/bin/defaults").arg("write").arg(&domain.0).args(arguments).status();
        assert!(status.is_ok_and(|status| status.success()));
    }
    assert_eq!(preferences.get("flag"), Some(Preference::Boolean(false)));
    assert_eq!(preferences.get("number"), Some(Preference::Integer(7)));
    assert_eq!(preferences.get("text"), Some(Preference::Text("7".into())));
    assert_eq!(preferences.get("data"), Some(Preference::Data(b"{}".to_vec())));

    preferences.remove("text").expect("removing a preference");
    assert_eq!(preferences.get("text"), None);
    preferences.remove("text").expect("removing it again is not an error");
}

#[test]
fn global_preferences_do_not_leak_into_the_domain() {
    let domain = TestDomain::new("global");
    let preferences = DefaultsPreferences::new(&*domain.0);
    assert!(!output("/usr/bin/defaults", &["read", "-g", "AppleLanguages"]).is_empty());
    assert_eq!(preferences.get("AppleLanguages"), None);

    preferences.set("AppleLanguages", Preference::List(vec!["ja".into()])).expect("writing a preference");
    assert_eq!(preferences.get("AppleLanguages"), Some(Preference::List(vec!["ja".into()])));
    preferences.remove("AppleLanguages").expect("removing a preference");
    assert_eq!(preferences.get("AppleLanguages"), None);
}

// MARK: 钥匙串

/// 测试自己的钥匙串条目。服务名每次不同：钥匙串按程序的签名控制读取，换一次编译再去读旧条目会弹窗。
struct TestService(String);

impl TestService {
    fn new() -> Self {
        let unique = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).expect("a valid clock");
        Self(format!("amai-node-test.mac-system.{}.{}", std::process::id(), unique.as_nanos()))
    }
}

impl Drop for TestService {
    fn drop(&mut self) {
        for account in ["first", "second"] {
            let _ = KeychainSecretStore.delete(&self.0, account);
        }
    }
}

#[test]
fn secrets_round_trip_through_the_login_keychain() {
    let service = TestService::new();
    let store = KeychainSecretStore;
    assert_eq!(store.get(&service.0, "first"), Ok(None));
    store.delete(&service.0, "first").expect("deleting a missing item is not an error");

    let binary: Vec<u8> = (0..=255).collect();
    store.set(&service.0, "first", b"one").expect("adding an item");
    store.set(&service.0, "second", &binary).expect("adding an item");
    store.set(&service.0, "first", b"two").expect("replacing an item");
    assert_eq!(store.get(&service.0, "first"), Ok(Some(b"two".to_vec())));
    assert_eq!(store.get(&service.0, "second"), Ok(Some(binary)));

    // 系统自带的工具看得到这一项（只看属性，不读内容）。
    let shown = output("/usr/bin/security", &["find-generic-password", "-s", &service.0, "-a", "first"]);
    assert!(shown.contains("class: \"genp\"") && shown.contains("\"acct\"<blob>=\"first\""));

    store.delete(&service.0, "first").expect("deleting an item");
    assert_eq!(store.get(&service.0, "first"), Ok(None));
    assert!(store.get(&service.0, "second").is_ok_and(|value| value.is_some()));
}
