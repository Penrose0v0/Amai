//! 跟着核心的状态变：菜单栏（托盘）、窗口的标题、快捷键、引导与配对的窗口。每一样一个任务，一直运行到应用退出。

use std::time::Duration;

use jiff::Timestamp;
use tauri::{AppHandle, Manager};
use tokio::sync::watch;

use crate::app::{Parts, on_main};
use crate::bridge::Page;
use crate::hot_key::{Combination, HotKeyError};
use crate::tray::Shown;
use crate::tray::model::Input;

/// 菜单开着时隔多久再试。
const WHILE_MENU_OPEN: Duration = Duration::from_millis(500);
/// 图标没有画上去（登录时任务栏还没有准备好）时隔多久再试。
const AFTER_FAILURE: Duration = Duration::from_secs(5);

pub(crate) fn start(app: &AppHandle) {
    tauri::async_runtime::spawn(tray(app.clone()));
    tauri::async_runtime::spawn(language(app.clone()));
    tauri::async_runtime::spawn(hot_key(app.clone()));
    tauri::async_runtime::spawn(onboarding(app.clone()));
    tauri::async_runtime::spawn(pairing(app.clone()));
    tauri::async_runtime::spawn(updates(app.clone()));
}

/// 现在的值，以及之后的每一个值。变得太快时只看最新的。
struct Values<T> {
    receiver: watch::Receiver<T>,
    is_first: bool,
}

impl<T: Clone> Values<T> {
    fn of(receiver: watch::Receiver<T>) -> Self {
        Self { receiver, is_first: true }
    }

    async fn next(&mut self) -> Option<T> {
        if !std::mem::take(&mut self.is_first) {
            self.receiver.changed().await.ok()?;
        }
        Some(self.receiver.borrow_and_update().clone())
    }
}

async fn tray(app: AppHandle) {
    let parts = app.state::<Parts>();
    let (mut status, mut language) = (parts.node.status(), parts.node.language());
    let (mut hot_key, mut update) = (parts.node.hot_key(), parts.updates.state());
    let mut has_failed = false;
    loop {
        let now = Timestamp::now();
        // 先都取出来：取着一个 `watch` 的值时，写它的一方要等。
        let current = status.borrow_and_update().clone();
        let update_state = update.borrow_and_update().clone();
        let hot_key_title = hot_key.borrow_and_update().as_ref().map(|hot_key| hot_key.title.clone());
        language.mark_unchanged();

        let input = Input { status: &current, update: &update_state, hot_key: hot_key_title.as_deref(), now };
        let mut again = None;
        if let Some(content) = parts.tray.changed(&input, parts.strings()) {
            let shown = on_main(&app, |app| {
                let parts = app.state::<Parts>();
                parts.tray.show(app, &parts.commands, content)
            });
            match shown.await {
                Some(Ok(Shown::Done)) => has_failed = false,
                Some(Ok(Shown::MenuOpen)) => again = Some(WHILE_MENU_OPEN),
                Some(Err(error)) => {
                    if !std::mem::replace(&mut has_failed, true) {
                        tracing::warn!(%error, "the tray icon could not be updated");
                    }
                    again = Some(AFTER_FAILURE);
                }
                None => return,
            }
        }
        // 菜单里写着"几分钟前"时，到下一分钟要改。
        let is_relative = current.generation.is_some_and(|generation| generation.processed_until.is_set());
        let again = again.or(is_relative.then_some(Duration::from_secs(60)));
        let changed = tokio::select! {
            changed = status.changed() => changed,
            changed = language.changed() => changed,
            changed = hot_key.changed() => changed,
            changed = update.changed() => changed,
            () = parts.redraw.notified() => Ok(()),
            () = tokio::time::sleep(again.unwrap_or_default()), if again.is_some() => Ok(()),
        };
        if changed.is_err() {
            return;
        }
    }
}

async fn language(app: AppHandle) {
    let mut languages = Values::of(app.state::<Parts>().node.language());
    while languages.next().await.is_some() {
        on_main(&app, |app| {
            let parts = app.state::<Parts>();
            parts.pages.retitle(app, parts.strings());
            #[cfg(target_os = "macos")]
            if let Err(error) = crate::menu::set_main_menu(app, &parts.commands, &parts.name, parts.strings()) {
                tracing::warn!(%error, "the main menu could not be updated");
            }
        })
        .await;
    }
}

async fn hot_key(app: AppHandle) {
    let parts = app.state::<Parts>();
    let mut hot_keys = Values::of(parts.node.hot_key());
    while let Some(hot_key) = hot_keys.next().await {
        let id = hot_key.map(|hot_key| hot_key.id);
        let Some(registered) = on_main(&app, move |_| register(id.as_deref())).await else { return };
        if let Err(error) = &registered {
            tracing::warn!(%error, "the hot key was not registered");
        }
        // 没有要登记的（引导还没有完成）也就没有失败。
        parts.node.hot_key_registered(registered.is_ok());
    }
}

fn register(id: Option<&str>) -> Result<(), HotKeyError> {
    let combination = id.map(|id| Combination::parse(id).ok_or(HotKeyError::Unknown)).transpose();
    crate::app::with_hot_keys(|hot_keys| match combination {
        Ok(combination) => hot_keys.set(combination),
        Err(error) => {
            // 新的组合用不了，旧的也不留着：设置里显示的已经不是它了。
            hot_keys.set(None)?;
            Err(error)
        }
    })
}

/// 引导没有完成时打开它，完成之后关掉。
async fn onboarding(app: AppHandle) {
    let parts = app.state::<Parts>();
    let mut statuses = Values::of(parts.node.status());
    let mut was_required = false;
    while let Some(status) = statuses.next().await {
        let is_required = status.node.onboarding_required;
        match (was_required, is_required) {
            (false, true) => parts.pages.open(&app, Page::Onboarding),
            (true, false) => parts.pages.close(&app, Page::Onboarding),
            _ => {}
        }
        was_required = is_required;
    }
}

/// 有新设备请求连接时弹出确认，不再需要时收起。每个请求一个新的窗口，页面从地址里知道问的是哪一个：对一台设备的回答不会用到
/// 另一台上。
async fn pairing(app: AppHandle) {
    let parts = app.state::<Parts>();
    let mut prompts = Values::of(parts.node.pairing());
    let mut shown = None;
    while let Some(prompt) = prompts.next().await {
        let request = prompt.map(|prompt| prompt.request_id);
        if request == shown {
            continue;
        }
        parts.pages.discard(&app, Page::Pairing, |_| true).await;
        if request.is_some() {
            parts.pages.open(&app, Page::Pairing);
        }
        shown = request;
    }
}

async fn updates(app: AppHandle) {
    let parts = app.state::<Parts>();
    let report = async {
        let mut states = Values::of(parts.updates.state());
        while let Some(state) = states.next().await {
            parts.node.update_changed(state.to_message());
        }
    };
    tokio::join!(parts.updates.run(), report);
}
