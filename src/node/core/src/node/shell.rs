//! 核心请外壳做的事：窗口、系统的对话框与文件管理器、登录时打开、升级、进程的生命周期。
//!
//! 外壳（`src/node/app`）实现它。方法可能在任意线程上调用，要很快返回：需要主线程的由外壳自己转过去。

use std::path::{Path, PathBuf};
use std::sync::Arc;
#[cfg(any(test, feature = "testing"))]
use std::sync::Mutex;

use amai_contract::node as pb;
use futures::future::BoxFuture;
use futures::stream::{self, BoxStream, StreamExt};
use tokio::sync::watch;

pub use pb::watch_navigation_response::Destination;

/// 系统给出的原因，会显示给用户。
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("{0}")]
pub struct ShellError(pub String);

/// 在文件管理器里显示什么。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reveal<'a> {
    /// 打开这个文件夹。
    Folder(&'a Path),
    /// 打开它所在的文件夹并选中它。
    Item(&'a Path),
}

pub trait Shell: Send + Sync + 'static {
    /// 打开窗口，已经打开的带到最前。要到哪一页由页面从 [`Navigator`] 取。
    fn show_window(&self, window: pb::Window);
    /// 打开引导。
    fn show_onboarding(&self);
    /// 引导完成了，关掉它。
    fn close_onboarding(&self);
    /// 收起助手面板，焦点还给之前的应用。
    fn hide_panel(&self);
    /// 有操作在等用户决定：面板自己出现，键盘留在用户正在用的应用里。已经开着时不动它。
    fn show_panel_for_approvals(&self);
    /// 没有等着决定的了：自己出现、用户又没有碰过的面板收起。
    fn approvals_settled(&self);

    // Agent 操作这台设备时（ADR-0031），点击与输入从不落到 Amai 自己的窗口上：批准的按钮在那里，否则它可以批准自己。

    /// 自己的窗口对鼠标透明（或恢复原样）。做完才完成；返回 false 表示没有做到，这时不能点击。
    fn set_mouse_transparent(&self, transparent: bool) -> BoxFuture<'static, bool>;
    /// 交出键盘：键盘在助手面板上时还给前台应用，面板留在原处。返回 false 表示交不出去（Amai 自己是前台应用），这时不能输入。
    fn yield_keyboard(&self) -> BoxFuture<'static, bool>;

    /// 系统的文件夹选择框；用户取消时为 `None`。
    fn choose_folder(&self) -> BoxFuture<'static, Option<PathBuf>>;
    fn reveal(&self, what: Reveal) -> Result<(), ShellError>;
    /// 用系统的浏览器打开。核心只会给出 http 与 https 的地址。
    fn open_url(&self, url: &str) -> Result<(), ShellError>;

    fn open_at_login(&self) -> pb::OpenAtLogin;
    fn set_open_at_login(&self, enabled: bool) -> Result<pb::OpenAtLogin, ShellError>;
    /// 打开系统设置里管理"登录时打开"的页面。
    fn open_login_item_settings(&self) -> Result<(), ShellError>;

    /// 收尾（`Node::stop`）之后重新打开应用。立即返回。
    fn relaunch(&self);
}

/// 升级由外壳做：各平台的办法不同（Homebrew、安装包），都要先退出应用。
pub trait Updater: Send + Sync + 'static {
    /// 安装新版本：请用户确认、收尾、退出、升级、重新打开。不能原地升级时打开下载页面。立即返回。
    fn install(&self);
    /// 不再提示上一次升级失败。
    fn dismiss_failure(&self);
}

/// 没有界面的 Node（测试、验证工具）：什么都不做，需要用户的操作都当作取消。
pub struct NoShell;

impl Updater for NoShell {
    fn install(&self) {}
    fn dismiss_failure(&self) {}
}

impl Shell for NoShell {
    fn show_window(&self, _: pb::Window) {}
    fn show_onboarding(&self) {}
    fn close_onboarding(&self) {}
    fn hide_panel(&self) {}
    fn show_panel_for_approvals(&self) {}
    fn approvals_settled(&self) {}
    fn set_mouse_transparent(&self, _: bool) -> BoxFuture<'static, bool> {
        Box::pin(std::future::ready(true))
    }
    fn yield_keyboard(&self) -> BoxFuture<'static, bool> {
        Box::pin(std::future::ready(true))
    }
    fn choose_folder(&self) -> BoxFuture<'static, Option<PathBuf>> {
        Box::pin(std::future::ready(None))
    }
    fn reveal(&self, _: Reveal) -> Result<(), ShellError> {
        Err(ShellError("no shell".into()))
    }
    fn open_url(&self, _: &str) -> Result<(), ShellError> {
        Err(ShellError("no shell".into()))
    }
    fn open_at_login(&self) -> pb::OpenAtLogin {
        pb::OpenAtLogin::Unavailable
    }
    fn set_open_at_login(&self, _: bool) -> Result<pb::OpenAtLogin, ShellError> {
        Ok(pb::OpenAtLogin::Unavailable)
    }
    fn open_login_item_settings(&self) -> Result<(), ShellError> {
        Err(ShellError("no shell".into()))
    }
    fn relaunch(&self) {}
}

/// 让窗口打开到某个位置。
///
/// 窗口可能还没有打开：位置先留着，页面准备好之后来取。每个窗口只留最后一个，取走就没有了——重新加载页面时不会又跳过去一次。
pub struct Navigator {
    shell: Arc<dyn Shell>,
    main: Slot,
    settings: Slot,
}

type Slot = watch::Sender<Option<Destination>>;

impl Navigator {
    pub fn new(shell: Arc<dyn Shell>) -> Arc<Self> {
        Arc::new(Self { shell, main: Slot::default(), settings: Slot::default() })
    }

    /// 主窗口：默认的页面。
    pub fn show_main(&self) {
        self.go(pb::Window::Main, pb::MainDefault::default().into());
    }

    /// 主窗口：某一天的活动。
    pub fn show_activity(&self, day: &str) {
        let destination = pb::ActivityDay { day: day.to_owned(), ..Default::default() };
        self.go(pb::Window::Main, destination.into());
    }

    /// 主窗口：一个记忆类别；空表示全部。
    pub fn show_memory(&self, category: &str) {
        let destination = pb::MemoryCategory { category: category.to_owned(), ..Default::default() };
        self.go(pb::Window::Main, destination.into());
    }

    /// 没有指明哪一页（`Unspecified`）时，页面停在上次的那一页，由它自己记着。
    pub fn show_settings(&self, page: pb::SettingsPage) {
        self.go(pb::Window::Settings, Destination::SettingsPage(page.into()));
    }

    fn go(&self, window: pb::Window, destination: Destination) {
        if let Some(slot) = self.slot(window) {
            slot.send_replace(Some(destination));
            self.shell.show_window(window);
        }
    }

    fn slot(&self, window: pb::Window) -> Option<&Slot> {
        match window {
            pb::Window::Main => Some(&self.main),
            pb::Window::Settings => Some(&self.settings),
            pb::Window::Unspecified => None,
        }
    }

    /// 一个窗口要去的位置：先给还没有取走的那一个，之后有新的就给。不认识的窗口为 `None`。
    pub fn watch(self: &Arc<Self>, window: pb::Window) -> Option<BoxStream<'static, Destination>> {
        let receiver = self.slot(window)?.subscribe();
        let state = (self.clone(), receiver);
        Some(
            stream::unfold(state, move |(navigator, mut receiver)| async move {
                loop {
                    receiver.wait_for(Option::is_some).await.ok()?;
                    // 同一个窗口至多一个页面在取；万一有两个，只给先取到的。
                    if let Some(destination) = navigator.slot(window)?.send_replace(None) {
                        return Some((destination, (navigator, receiver)));
                    }
                }
            })
            .boxed(),
        )
    }
}

/// 测试用：记下核心要求做了什么。
#[cfg(any(test, feature = "testing"))]
#[derive(Default)]
pub struct RecordingShell {
    pub calls: Mutex<Vec<String>>,
    pub folder: Mutex<Option<PathBuf>>,
}

#[cfg(any(test, feature = "testing"))]
impl RecordingShell {
    fn record(&self, call: impl Into<String>) {
        self.calls.lock().unwrap().push(call.into());
    }

    pub fn take_calls(&self) -> Vec<String> {
        std::mem::take(&mut self.calls.lock().unwrap())
    }
}

#[cfg(any(test, feature = "testing"))]
impl Shell for RecordingShell {
    fn show_window(&self, window: pb::Window) {
        self.record(if window == pb::Window::Settings { "show settings" } else { "show main" });
    }
    fn show_onboarding(&self) {
        self.record("onboarding");
    }
    fn close_onboarding(&self) {
        self.record("close onboarding");
    }
    fn hide_panel(&self) {
        self.record("hide panel");
    }
    fn show_panel_for_approvals(&self) {
        self.record("show panel for approvals");
    }
    fn approvals_settled(&self) {
        self.record("approvals settled");
    }
    fn set_mouse_transparent(&self, transparent: bool) -> BoxFuture<'static, bool> {
        self.record(format!("mouse transparent {transparent}"));
        Box::pin(std::future::ready(true))
    }
    fn yield_keyboard(&self) -> BoxFuture<'static, bool> {
        self.record("yield keyboard");
        Box::pin(std::future::ready(true))
    }
    fn choose_folder(&self) -> BoxFuture<'static, Option<PathBuf>> {
        self.record("choose folder");
        Box::pin(std::future::ready(self.folder.lock().unwrap().clone()))
    }
    fn reveal(&self, what: Reveal) -> Result<(), ShellError> {
        self.record(format!("reveal {what:?}"));
        Ok(())
    }
    fn open_url(&self, url: &str) -> Result<(), ShellError> {
        self.record(format!("open {url}"));
        Ok(())
    }
    fn open_at_login(&self) -> pb::OpenAtLogin {
        pb::OpenAtLogin::Off
    }
    fn set_open_at_login(&self, enabled: bool) -> Result<pb::OpenAtLogin, ShellError> {
        self.record(format!("open at login {enabled}"));
        Ok(if enabled { pb::OpenAtLogin::On } else { pb::OpenAtLogin::Off })
    }
    fn open_login_item_settings(&self) -> Result<(), ShellError> {
        self.record("open login items");
        Ok(())
    }
    fn relaunch(&self) {
        self.record("relaunch");
    }
}

#[cfg(test)]
impl Updater for RecordingShell {
    fn install(&self) {
        self.record("install update");
    }
    fn dismiss_failure(&self) {
        self.record("dismiss update failure");
    }
}

#[cfg(test)]
mod tests {
    use futures::FutureExt;

    use super::*;

    #[tokio::test]
    async fn a_page_gets_the_place_it_was_opened_for_once() {
        let shell = Arc::new(RecordingShell::default());
        let navigator = Navigator::new(shell.clone());
        navigator.show_settings(pb::SettingsPage::Devices);
        navigator.show_activity("2026-12-26");
        // 页面还没有准备好时换了目标：只去最后一个。
        navigator.show_memory("work");
        assert_eq!(shell.take_calls(), ["show settings", "show main", "show main"]);

        let mut main = navigator.watch(pb::Window::Main).unwrap();
        let category = pb::MemoryCategory { category: "work".into(), ..Default::default() };
        assert_eq!(main.next().await, Some(category.into()));
        assert!(main.next().now_or_never().is_none());

        // 重新加载的页面不再跳过去。
        drop(main);
        let mut main = navigator.watch(pb::Window::Main).unwrap();
        assert!(main.next().now_or_never().is_none());
        navigator.show_main();
        assert_eq!(main.next().await, Some(pb::MainDefault::default().into()));

        let mut settings = navigator.watch(pb::Window::Settings).unwrap();
        assert_eq!(settings.next().await, Some(Destination::SettingsPage(pb::SettingsPage::Devices.into())));
        assert!(navigator.watch(pb::Window::Unspecified).is_none());
    }
}
