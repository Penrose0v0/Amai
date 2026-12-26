//! 真实的浏览器打开的无痕窗口认不认得出来。用临时的配置目录与合成的网页，不碰用户自己的浏览器。
//!
//! 要在已登录的桌面会话里运行（`--ignored`），没有安装的浏览器跳过。
#![cfg(windows)]

#[path = "win_system_fixture/mod.rs"]
mod fixture;

use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

use amai_node_core::blocking::BlockingLane;
use amai_node_core::clock::SystemClock;
use amai_node_core::perception::privacy::ExcludedApps;
use amai_node_core::perception::windows::{PrivateWindows, WindowDecision, WindowExclusionReason, WindowPrivacyPolicy};
use amai_node_core::platform::{RawWindow, WindowListSnapshot, WindowListSource};
use amai_node_platform::windows::SystemAccessibilityReader;
use amai_node_platform::windows::windows::DesktopWindows;
use fixture::{Fixture, Turn, bring_to_front};
use tempfile::TempDir;
use tokio::time::sleep;

const PAGE: &str = "Amai Test Page";

struct Browser {
    app_id: &'static str,
    program: PathBuf,
    private: &'static str,
}

fn installed() -> impl Iterator<Item = Browser> {
    let folder = |variable: &str| PathBuf::from(std::env::var_os(variable).unwrap_or_default());
    let browser =
        |app_id, folder: PathBuf, path: &str, private| Browser { app_id, program: folder.join(path), private };
    [
        browser("chrome.exe", folder("ProgramFiles"), "Google/Chrome/Application/chrome.exe", "--incognito"),
        browser("msedge.exe", folder("ProgramFiles(x86)"), "Microsoft/Edge/Application/msedge.exe", "--inprivate"),
        browser(
            "brave.exe",
            folder("ProgramFiles"),
            "BraveSoftware/Brave-Browser/Application/brave.exe",
            "--incognito",
        ),
        browser("vivaldi.exe", folder("LOCALAPPDATA"), "Vivaldi/Application/vivaldi.exe", "--incognito"),
    ]
    .into_iter()
    .filter(|browser| browser.program.exists())
}

/// 浏览器的一次运行，用临时的配置目录。
struct Running {
    process: Child,
    _profile: TempDir,
}

impl Drop for Running {
    fn drop(&mut self) {
        let id = self.process.id().to_string();
        let _ = Command::new("taskkill").args(["/T", "/F", "/PID", &id]).stdout(Stdio::null()).status();
        let _ = self.process.wait();
        // 子进程退出之后，配置目录才删得掉。
        std::thread::sleep(Duration::from_millis(500));
    }
}

struct Session {
    window: RawWindow,
    _browser: Running,
}

impl Session {
    /// 打开一个窗口，等网页的标题显示出来。
    async fn open(browser: &Browser, language: &str, is_private: bool) -> Self {
        let profile = tempfile::tempdir().unwrap();
        let mut command = Command::new(&browser.program);
        command.arg(format!("--user-data-dir={}", profile.path().display())).arg(format!("--lang={language}"));
        command.args(["--no-first-run", "--no-default-browser-check", "--disable-sync", "--disable-extensions"]);
        command.args(is_private.then_some(browser.private));
        command.arg(format!("data:text/html,<title>{PAGE}</title><h1>{PAGE}</h1>"));
        command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        let running = Running { process: command.spawn().unwrap(), _profile: profile };
        let started = Instant::now();
        loop {
            let shows_the_page = |window: &RawWindow| {
                window.pid == running.process.id() && window.title.as_ref().is_some_and(|title| title.contains(PAGE))
            };
            let windows = DesktopWindows::new().snapshot().unwrap().windows;
            if let Some(window) = windows.into_iter().find(shows_the_page) {
                return Self { window, _browser: running };
            }
            assert!(started.elapsed() < Duration::from_secs(30), "{} did not open", browser.app_id);
            sleep(Duration::from_millis(100)).await;
        }
    }

    fn listed(&self) -> WindowListSnapshot {
        let mut snapshot = DesktopWindows::new().snapshot().unwrap();
        snapshot.windows.retain(|window| window.window_id == self.window.window_id);
        snapshot
    }
}

/// 合成应用自己：由 [`Fixture::open`] 启动。
#[test]
#[ignore = "started by the other tests"]
fn fixture_process() {
    fixture::serve();
}

/// 第一次问就要认得出来，窗口不用到过前台：在那之前露在旁边的也会被截到。
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs a signed-in desktop"]
async fn private_windows_are_recognized_in_every_interface_language() {
    let _turn = Turn::take();
    let excluded_apps = ExcludedApps::new::<&str>([], []);
    let policy = WindowPrivacyPolicy { excluded_apps, rules: Vec::new(), excludes_private_browsing: true };
    let reader = Arc::new(SystemAccessibilityReader::default());
    let private = PrivateWindows::new(reader, Arc::new(BlockingLane::new("test")), Arc::new(SystemClock));
    let mut failures = Vec::new();
    for browser in installed() {
        for language in ["en-US", "zh-CN", "ja"] {
            for is_private in [true, false] {
                let session = Session::open(&browser, language, is_private).await;
                assert_eq!(session.window.app_id.as_deref(), Some(browser.app_id));
                let other = Fixture::open("Amai Test Front");
                assert!(bring_to_front(other.window()));

                let mut snapshot = session.listed();
                let started = Instant::now();
                private.reveal(&mut snapshot, &policy).await;
                let took = started.elapsed();
                let decision = policy.decide(&snapshot.windows[0]);
                let expected = match is_private {
                    true => WindowDecision::Excluded(WindowExclusionReason::PrivateBrowsing),
                    false => WindowDecision::Allowed,
                };
                println!(
                    "{} {language}: listed as {:?}, then {:?}: {decision:?} in {took:?}",
                    browser.app_id, session.window.title, snapshot.windows[0].title,
                );
                if decision != expected {
                    failures.push((browser.app_id, language, is_private));
                }
            }
        }
    }
    assert!(failures.is_empty(), "{failures:?}");
}
