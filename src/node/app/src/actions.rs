//! 核心请外壳做的事（[`Shell`]、[`Updater`]），以及升级途中外壳要做的（[`update::Host`]）。

use std::future::ready;
use std::path::PathBuf;

use amai_contract::node as pb;
use amai_node_core::instance::Instance;
use amai_node_core::node::shell::{Reveal, Shell, ShellError, Updater};
use amai_node_core::update::RELEASES_PAGE;
use futures::future::BoxFuture;
use tauri::{AppHandle, Manager};

use crate::app::{Parts, on_main};
use crate::bridge::Page;
use crate::dialogs::{self, Question};
use crate::lifecycle;
use crate::login::{self, LoginItem};
use crate::strings::fill;
use crate::{external, panel, update};

pub(crate) struct Actions {
    app: AppHandle,
    login: LoginItem,
    /// 不问用户，直接用这个文件夹（[`Verification`](crate::verify::Verification)）。
    chosen_folder: Option<PathBuf>,
}

impl Actions {
    pub fn new(app: AppHandle, instance: &Instance, chosen_folder: Option<PathBuf>) -> Self {
        Self { app, login: LoginItem::new(instance), chosen_folder }
    }

    /// 外壳还没有准备好（核心在创建自己的时候就来调用）时不做。
    fn with_parts(&self, act: impl FnOnce(&Parts)) {
        match self.app.try_state::<Parts>() {
            Some(parts) => act(&parts),
            None => tracing::warn!("the node asked for the interface before it was ready"),
        }
    }
}

impl Shell for Actions {
    fn show_window(&self, window: pb::Window) {
        let page = match window {
            pb::Window::Main => Page::Main,
            pb::Window::Settings => Page::Settings,
            pb::Window::Unspecified => return,
        };
        self.with_parts(|parts| parts.pages.open(&self.app, page));
    }

    fn show_onboarding(&self) {
        self.with_parts(|parts| parts.pages.open(&self.app, Page::Onboarding));
    }

    fn close_onboarding(&self) {
        self.with_parts(|parts| parts.pages.close(&self.app, Page::Onboarding));
    }

    fn hide_panel(&self) {
        self.with_parts(|parts| parts.panel.close(&self.app));
    }

    fn show_panel_for_approvals(&self) {
        self.with_parts(|parts| parts.panel.show_for_approvals(&self.app));
    }

    fn approvals_settled(&self) {
        self.with_parts(|parts| parts.panel.approvals_settled(&self.app));
    }

    fn set_mouse_transparent(&self, transparent: bool) -> BoxFuture<'static, bool> {
        let app = self.app.clone();
        Box::pin(async move { on_main(&app, move |_| panel::set_mouse_transparent(transparent)).await == Some(true) })
    }

    fn yield_keyboard(&self) -> BoxFuture<'static, bool> {
        let app = self.app.clone();
        Box::pin(async move {
            match app.try_state::<Parts>() {
                Some(parts) => parts.panel.yield_keyboard(&app).await,
                None => false,
            }
        })
    }

    fn choose_folder(&self) -> BoxFuture<'static, Option<PathBuf>> {
        match self.chosen_folder.clone() {
            Some(folder) => Box::pin(ready(folder.is_dir().then_some(folder))),
            None => Box::pin(dialogs::choose_folder()),
        }
    }

    fn reveal(&self, what: Reveal) -> Result<(), ShellError> {
        external::reveal(what)
    }

    fn open_url(&self, url: &str) -> Result<(), ShellError> {
        external::open_url(url)
    }

    fn open_at_login(&self) -> pb::OpenAtLogin {
        self.login.status()
    }

    fn set_open_at_login(&self, enabled: bool) -> Result<pb::OpenAtLogin, ShellError> {
        self.login.set(enabled)
    }

    fn open_login_item_settings(&self) -> Result<(), ShellError> {
        login::open_settings()
    }

    fn relaunch(&self) {
        lifecycle::relaunch(&self.app);
    }
}

impl Updater for Actions {
    fn install(&self) {
        install_update(&self.app);
    }

    fn dismiss_failure(&self) {
        self.with_parts(|parts| parts.updates.dismiss_failure());
    }
}

/// 立即返回，确认、下载与安装在后台进行。
pub(crate) fn install_update(app: &AppHandle) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        if let Some(parts) = app.try_state::<Parts>() {
            parts.updates.install(&Host(&app)).await;
        }
    });
}

/// 立即返回：交给浏览器可能要几秒，菜单里的操作在主线程上。
pub(crate) fn open_downloads() {
    tauri::async_runtime::spawn_blocking(|| {
        if let Err(error) = external::open_url(RELEASES_PAGE) {
            tracing::warn!(%error, "the downloads page could not be opened");
        }
    });
}

struct Host<'a>(&'a AppHandle);

impl update::Host for Host<'_> {
    fn confirm(&self, version: &str) -> BoxFuture<'_, bool> {
        let strings = self.0.state::<Parts>().strings();
        Box::pin(dialogs::confirm(Question {
            title: fill(&strings.update_confirm, &[version]),
            detail: strings.update_confirm_detail.clone(),
            accept: strings.update.clone(),
            cancel: strings.cancel.clone(),
        }))
    }

    fn finish(&self) -> BoxFuture<'_, ()> {
        Box::pin(lifecycle::finish(self.0))
    }

    fn exit(&self) {
        lifecycle::exit(self.0);
    }

    fn reopen(&self) {
        lifecycle::reopen(self.0);
    }

    fn open_downloads(&self) {
        open_downloads();
    }
}
