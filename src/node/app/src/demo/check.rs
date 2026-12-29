//! 在真的窗口、真的网页视图上逐项检查外壳。
//!
//! 在应用自己的进程里运行：打开窗口、让页面执行脚本、量窗口的位置，再核对假的 Node 记下的事。需要"另一个应用"时启动
//! [`super::bystander`]。每一项写一行，最后一行是合计。

mod app;
#[cfg(target_os = "macos")]
#[path = "check/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "check/windows.rs"]
mod system;

mod ime;
mod pages;
mod panel;

#[cfg(target_os = "macos")]
pub(super) use system::keep_menu_open;

use std::fmt::Debug;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use serde_json::Value;
use tauri::{AppHandle, Manager};
use tokio::sync::oneshot;

use super::fake::FakeNode;
use crate::app::{Parts, on_main};
use crate::bridge::Page;
use crate::lifecycle;

/// 不指名时做的检查，按这个次序。另有 `memory`（要好几分钟）与 `ime`（会换输入法）；macOS 上还有 `full-screen`（会换到全屏的空间）
/// 与 `tray-action`（`tray` 里不弹窗口、不动鼠标的一小部分，用着电脑时也能跑），
/// Windows 上还有 `session`（之后假的 Node 就停了）。
const ALL: &[&str] = &[
    "bridge",
    "confinement",
    "windows",
    "tray",
    "hot-key",
    "panel",
    "approvals",
    #[cfg(windows)]
    "start-menu",
    #[cfg(windows)]
    "material",
    "pairing",
    "folders",
    "single",
    "crash",
    #[cfg(target_os = "macos")]
    "signals",
];

/// 一项等多久算失败。
const LIMIT: Duration = Duration::from_secs(10);

/// 逐组检查，然后像用户那样退出应用。
pub(super) async fn run(app: AppHandle, node: FakeNode, state_directory: PathBuf, names: Vec<String>) {
    let mut check = Check { app: app.clone(), node, state_directory, passed: 0, failed: 0 };
    #[cfg(target_os = "macos")]
    check.on_main(|_| system::forget_places()).await;
    let started = check.until(|check| check.node.events().iter().any(|event| event == "started")).await;
    check.expect("the node starts after the app is up", started, "");
    #[cfg(windows)]
    if !std::env::args().any(|argument| argument == crate::app::IN_BACKGROUND) {
        // 先等它出来再关掉，否则它会在后面的检查中途抢走键盘。
        let shown = check.shown(Page::Main).await;
        check.expect("opening the app brings up its main window", shown.is_some(), shown);
        check.close(Page::Main).await;
    }

    let names = if names.is_empty() { ALL.iter().map(|name| (*name).to_owned()).collect() } else { names };
    for name in names {
        println!("# {name}");
        match name.as_str() {
            "bridge" => pages::bridge(&mut check).await,
            "confinement" => pages::confinement(&mut check).await,
            "windows" => pages::windows(&mut check).await,
            "crash" => pages::crash(&mut check).await,
            "tray" => {
                app::tray(&mut check).await;
                #[cfg(windows)]
                app::quit_with_an_open_menu(&mut check).await;
            }
            "single" => app::single_instance(&mut check).await,
            "memory" => app::memory(&mut check).await,
            #[cfg(target_os = "macos")]
            "signals" => app::signals(&mut check).await,
            "ime" => ime::ime(&mut check).await,
            #[cfg(windows)]
            "session" => app::session(&mut check).await,
            "folders" => app::folders(&mut check).await,
            "hot-key" => panel::hot_key(&mut check).await,
            "panel" => panel::panel(&mut check).await,
            #[cfg(target_os = "macos")]
            "tray-action" => app::tray_action(&mut check).await,
            #[cfg(target_os = "macos")]
            "full-screen" => system::full_screen(&mut check).await,
            "approvals" => panel::approvals(&mut check).await,
            #[cfg(windows)]
            "start-menu" => panel::start_menu(&mut check).await,
            #[cfg(windows)]
            "material" => panel::material(&mut check).await,
            "pairing" => panel::pairing(&mut check).await,
            _ => check.expect("a known check", false, name),
        }
        for page in Page::ALL {
            check.close(page).await;
        }
    }
    println!("{} passed, {} failed", check.passed, check.failed);
    lifecycle::quit(&app);
}

struct Check {
    app: AppHandle,
    node: FakeNode,
    state_directory: PathBuf,
    passed: usize,
    failed: usize,
}

/// 一个窗口现在的样子。位置与大小用各系统自己的单位与原点，只拿来比较。
#[derive(Clone, Debug, PartialEq)]
struct Seen {
    is_visible: bool,
    /// 键盘在这个窗口里。
    has_keyboard: bool,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    title: String,
}

impl Check {
    fn expect(&mut self, what: &str, holds: bool, detail: impl Debug) {
        let detail = format!("{detail:?}");
        let detail = if detail == "\"\"" { String::new() } else { format!("  {detail}") };
        if holds {
            self.passed += 1;
            println!("ok    {what}{detail}");
        } else {
            self.failed += 1;
            println!("FAIL  {what}{detail}");
        }
    }

    async fn until_focused(&self, page: Page) -> bool {
        self.within(Duration::from_secs(3), async || self.seen(page).await.filter(|seen| seen.has_keyboard))
            .await
            .is_some()
    }

    /// 只记下来，不判断对错。
    fn note(&self, what: &str, detail: impl Debug) {
        println!("      {what}  {detail:?}");
    }

    fn parts(&self) -> tauri::State<'_, Parts> {
        self.app.state::<Parts>()
    }

    async fn on_main<T: Send + 'static>(&self, work: impl FnOnce(&AppHandle) -> T + Send + 'static) -> T {
        on_main(&self.app, work).await.expect("the main thread is running")
    }

    async fn until(&self, holds: impl Fn(&Self) -> bool) -> bool {
        self.within(LIMIT, async || holds(self).then_some(())).await.is_some()
    }

    /// 反复看，直到得到一个值。
    async fn within<T>(&self, limit: Duration, look: impl AsyncFn() -> Option<T>) -> Option<T> {
        let deadline = Instant::now() + limit;
        loop {
            if let Some(found) = look().await {
                return Some(found);
            }
            if Instant::now() > deadline {
                return None;
            }
            pause(20).await;
        }
    }

    async fn seen(&self, page: Page) -> Option<Seen> {
        self.on_main(move |app| system::look(app, page)).await
    }

    /// 窗口出现、页面准备好。
    async fn shown(&self, page: Page) -> Option<Seen> {
        let shown = self.within(LIMIT, async || self.seen(page).await.filter(|seen| seen.is_visible)).await?;
        let ready = "return document.documentElement.dataset.ready === 'true'";
        self.within(LIMIT, async || (self.script(page, ready).await == Ok(Value::Bool(true))).then_some(())).await?;
        Some(shown)
    }

    fn exists(&self, page: Page) -> bool {
        self.app.get_webview_window(page.label()).is_some()
    }

    /// 关掉窗口并等它销毁。没有打开的不管。
    async fn close(&self, page: Page) -> bool {
        if page == Page::Assistant {
            self.parts().panel.close(&self.app);
            self.parts().pages.discard(&self.app, page, |_| true).await;
        } else {
            self.parts().pages.close(&self.app, page);
        }
        self.until(|check| !check.exists(page)).await
    }

    /// 在页面里执行 `code`（一个异步函数的函数体），取回它返回的值。抛出的错误在 `Err` 里。
    async fn script(&self, page: Page, code: &str) -> Result<Value, String> {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let window = self.app.get_webview_window(page.label()).ok_or("no window")?;
        let start = format!(
            "window.outcomes ??= {{}}; (async () => {{ {code} }})()\
             .then((value) => ({{ value }}), (error) => ({{ error: String(error) }}))\
             .then((outcome) => {{ window.outcomes[{id}] = outcome }}); null"
        );
        window.eval(start).map_err(|error| error.to_string())?;
        let outcome = self.within(LIMIT, async || {
            let (reply, result) = oneshot::channel();
            let reply = Mutex::new(Some(reply));
            // 页面在这期间重新加载过时，结果不会再来。
            let take = format!(
                "JSON.stringify(window.outcomes ? window.outcomes[{id}] ?? null : {{ error: 'the page is a new one' }})"
            );
            let asked = window.eval_with_callback(take, move |json| {
                if let Some(reply) = reply.lock().unwrap().take() {
                    let _ = reply.send(json);
                }
            });
            asked.ok()?;
            let json = tokio::time::timeout(LIMIT, result).await.ok()?.ok()?;
            let text: String = serde_json::from_str(&json).ok()?;
            serde_json::from_str::<Value>(&text).ok().filter(|outcome| !outcome.is_null())
        });
        match outcome.await {
            None => Err("the page did not answer".into()),
            Some(outcome) => match outcome.get("error") {
                Some(error) => Err(error.as_str().unwrap_or_default().to_owned()),
                None => Ok(outcome.get("value").cloned().unwrap_or(Value::Null)),
            },
        }
    }

    fn count_events(&self, event: &str) -> usize {
        self.node.events().iter().filter(|noted| *noted == event).count()
    }

    /// 假的 Node 记下的事里，从第 `from` 件起有没有这一件。
    fn has_event(&self, from: usize, event: &str) -> bool {
        self.node.events().iter().skip(from).any(|noted| noted == event)
    }
}

async fn pause(milliseconds: u64) {
    tokio::time::sleep(Duration::from_millis(milliseconds)).await;
}
