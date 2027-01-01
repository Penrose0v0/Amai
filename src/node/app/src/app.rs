//! 把外壳的各部分接起来：建立应用，执行菜单里的命令，处理窗口与页面的变化。

use std::cell::RefCell;
use std::ffi::OsString;
use std::io;
use std::path::PathBuf;
use std::sync::Arc;

use amai_contract::node as pb;
use amai_node_core::config::Language;
use amai_node_core::instance::Instance;
use buffa::Message;
use bytes::Bytes;
use tauri::{AppHandle, Manager, RunEvent, WebviewWindow};
use tokio::sync::{Notify, oneshot};

use crate::actions::{self, Actions};
use crate::bridge::{self, Bridge, Calls, Page};
use crate::hot_key::{HotKeyError, HotKeys};
use crate::lifecycle::{self, Lifecycle};
use crate::menu::{Command, Commands};
use crate::node::{Handles, Node};
use crate::pages::{self, Pages};
use crate::panel::Panel;
use crate::single_instance::{self, Claim};
use crate::startup::explain;
use crate::strings::Strings;
use crate::tray::Tray;
use crate::update::{SystemInstaller, Updates};
use crate::verify::Verification;
use crate::{context, dialogs, follow};

/// 由系统在登录时启动，或者自己重新打开：不打开窗口。
pub(crate) const IN_BACKGROUND: &str = "--background";
/// 先等一个进程（后面跟着编号）结束：重新打开应用的那一个。
#[cfg(windows)]
pub(crate) const AFTER: &str = "--after";

pub struct Options {
    pub instance: Instance,
    /// 外壳自己的状态（窗口位置、升级的记录、网页视图的数据）放在哪里，也用来认出同一个实例。目录要已经存在。
    pub state_directory: PathBuf,
    /// 正在运行的版本，例如 `0.5.0`。
    pub version: String,
    /// 起不来时用什么语言告诉用户。起来之后跟随 [`Node::language`]。
    pub language: Language,
}

/// 应用没有起来的原因。
#[derive(Debug, thiserror::Error)]
pub enum RunError {
    /// 找不到、建不出来或者写不进去。`directory` 不进日志：里面有用户名。
    #[error("the data directory cannot be used: {error}")]
    DataDirectory { directory: PathBuf, error: io::Error },
    #[error("the system did not provide what the app needs: {0}")]
    System(#[from] io::Error),
    #[error("the app could not be created: {0}")]
    App(#[from] tauri::Error),
}

/// 运行应用，直到退出。在主线程上调用。返回错误时用户还不知道，由调用的一方说（[`explain`]）。
///
/// 已经有一个在运行时让它打开主窗口，然后立即返回。`create` 在事件循环开始之后、在主线程上调用一次，处在 tokio 的运行时里；
/// 它返回之前还不能使用给它的 [`Handles`]。
pub fn run(options: Options, create: impl FnOnce(Handles) -> Arc<dyn Node> + Send + 'static) -> Result<(), RunError> {
    run_with(options, create, |_| {})
}

/// `ready` 在外壳的各部分都起来之后调用。
pub(crate) fn run_with(
    options: Options,
    create: impl FnOnce(Handles) -> Arc<dyn Node> + Send + 'static,
    ready: impl FnOnce(&AppHandle) + Send + 'static,
) -> Result<(), RunError> {
    /// 核心与界面的调用大多在等待；重计算各自另有线程。
    const WORKERS: usize = 4;

    crate::panics::record_only_where();
    let arguments = Arguments::parse(std::env::args_os().skip(1));
    #[cfg(windows)]
    if let Some(process) = arguments.after {
        lifecycle::wait_for_exit(process);
    }
    let claim = single_instance::claim(&options.state_directory).map_err(|error| {
        let directory = options.state_directory.clone();
        RunError::DataDirectory { directory, error }
    });
    let Claim::First(_lock) = claim? else {
        tracing::info!("another copy is running");
        if !arguments.in_background {
            single_instance::wake_running(&options.state_directory);
        }
        return Ok(());
    };

    let runtime =
        tokio::runtime::Builder::new_multi_thread().worker_threads(WORKERS).thread_name("amai").enable_all().build()?;
    tauri::async_runtime::set(runtime.handle().clone());
    let _entered = runtime.enter();

    let context = context();
    let mut builder = tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![bridge::node_call, bridge::node_cancel])
        .register_asynchronous_uri_scheme_protocol(bridge::IMAGE_SCHEME, bridge::serve_image)
        .on_menu_event(|app, event| {
            let command = app.state::<Parts>().commands.get(event.id());
            if let Some(command) = command {
                perform(app, command);
            }
        })
        .setup(move |app| {
            let language = options.language;
            if let Err(error) = set_up(app.handle(), options, &arguments, create) {
                // 事件循环已经在转，错误回不到 `run` 的调用者那里；交给 Tauri 的话它会直接崩溃。
                tracing::error!(%error, "the app could not be set up");
                explain(&error, language);
                std::process::exit(1);
            }
            ready(app.handle());
            Ok(())
        });
    #[cfg(target_os = "macos")]
    {
        builder = builder
            .enable_macos_default_menu(false)
            // 登录时启动的菜单栏应用不抢走用户正在用的应用。
            .activate_ignoring_other_apps(false)
            .on_web_content_process_terminate(|webview| {
                if let Some(page) = Page::from_label(webview.label()) {
                    let app = webview.app_handle();
                    app.state::<Parts>().page_crashed(app, page);
                }
            });
    }
    #[cfg(windows)]
    if crate::update::is_configured(context.config()) {
        builder = builder.plugin(tauri_plugin_updater::Builder::new().build());
    }

    #[cfg_attr(windows, expect(unused_mut, reason = "only macOS changes it"))]
    let mut app = builder.build(context)?;
    // 菜单栏应用，不在程序坞里。
    #[cfg(target_os = "macos")]
    app.set_activation_policy(tauri::ActivationPolicy::Accessory);
    app.run(|app, event| match event {
        // 最后一个窗口关掉之后，应用还在菜单栏（托盘）里。
        RunEvent::ExitRequested { code: None, api, .. } => api.prevent_exit(),
        // 应用正在运行时又从访达或聚焦打开了一次。
        #[cfg(target_os = "macos")]
        RunEvent::Reopen { .. } => open_main(app),
        // 注销时，事件循环自己的窗口可能比 `system_window` 先收到通知，那样会直接退出。已经收尾的不会再等。
        #[cfg(windows)]
        RunEvent::Exit => lifecycle::session_is_ending(app, None),
        _ => {}
    });
    Ok(())
}

/// 命令行参数，都由应用自己给出。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Arguments {
    in_background: bool,
    #[cfg(windows)]
    after: Option<u32>,
}

impl Arguments {
    /// 系统（例如访达）可能加上别的参数，不认识的都不管。
    fn parse(arguments: impl IntoIterator<Item = OsString>) -> Self {
        let arguments: Vec<_> = arguments.into_iter().filter_map(|argument| argument.into_string().ok()).collect();
        Self {
            in_background: arguments.iter().any(|argument| argument == IN_BACKGROUND),
            #[cfg(windows)]
            after: arguments.iter().skip_while(|argument| *argument != AFTER).nth(1).and_then(|id| id.parse().ok()),
        }
    }
}

// MARK: 各部分

/// 外壳的各部分，放在 Tauri 的状态里。
pub(crate) struct Parts {
    pub node: Arc<dyn Node>,
    /// 应用的名字：`Amai`，开发构建是 `Amai Dev`。菜单栏的应用菜单里用。
    #[cfg(target_os = "macos")]
    pub name: String,
    pub pages: Pages,
    pub panel: Panel,
    pub tray: Tray,
    pub commands: Commands,
    pub updates: Updates,
    pub lifecycle: Lifecycle,
    /// 状态没有变，图标的样子要变：任务栏换了深浅或缩放。
    pub redraw: Notify,
}

fn set_up(
    app: &AppHandle,
    options: Options,
    arguments: &Arguments,
    create: impl FnOnce(Handles) -> Arc<dyn Node>,
) -> Result<(), RunError> {
    let Options { instance, state_directory, version, .. } = options;
    let verification = Verification::requested(&instance, &state_directory);
    let chosen_folder = verification.as_ref().map(Verification::chosen_folder);
    let actions = Arc::new(Actions::new(app.clone(), &instance, chosen_folder));
    let node = create(Handles { shell: actions.clone(), updater: actions });

    let calls = Calls::default();
    app.manage(Bridge::new(node.clone(), calls.clone()));
    let name = instance.display_name();
    // 与正式安装同时运行时，菜单栏上分得出是哪一个。
    let badge = (!instance.is_official()).then(|| name.trim_start_matches("Amai ").to_owned());
    #[cfg(target_os = "macos")]
    let installer = SystemInstaller::new(&instance, &version);
    #[cfg(windows)]
    let installer = SystemInstaller::new(app.clone(), &state_directory, &version);
    app.manage(Parts {
        tray: Tray::new(app, name.clone(), badge, perform)?,
        pages: Pages::new(calls, name.clone(), state_directory.clone(), !instance.is_official()),
        panel: Panel::default(),
        commands: Commands::default(),
        updates: Updates::new(Box::new(installer), &version),
        lifecycle: Lifecycle::default(),
        redraw: Notify::new(),
        #[cfg(target_os = "macos")]
        name,
        node: node.clone(),
    });

    lifecycle::install(app);
    #[cfg(target_os = "macos")]
    single_instance::listen(app, &state_directory);
    #[cfg(windows)]
    {
        crate::system_window::install(app, &state_directory).map_err(io::Error::from)?;
        crate::webview2::discard_crash_dumps(&crate::webview2::directory(&state_directory));
    }
    listen_for_hot_key(app);
    follow::start(app);
    if let Some(verification) = verification {
        tauri::async_runtime::spawn(verification.serve(app.clone(), node.clone()));
    }
    tauri::async_runtime::spawn(node.start());
    // 引导没有走完时从引导开始。Windows 上用户自己打开应用时也要看到窗口：任务栏的角落里多一个图标不算有反应。
    let needs_onboarding = node.status().borrow().node.onboarding_required;
    if needs_onboarding || (cfg!(windows) && !arguments.in_background) {
        open_main(app);
    }
    Ok(())
}

impl Parts {
    pub fn strings(&self) -> &'static Strings {
        Strings::of(Language::from_tag(&self.node.language().borrow()).unwrap_or(Language::En))
    }

    /// 菜单里的操作，与页面上的按钮走同一条路。没有做成时用 `failure` 说明：菜单已经收起，没有别的地方可以写。
    fn call(&self, method: &'static str, message: &impl Message, failure: [&'static str; 2]) {
        let api = self.node.api();
        let request = http::Request::post(format!("/amai.node.v1.NodeService/{method}"))
            .header(http::header::CONTENT_TYPE, "application/proto")
            .body(Bytes::from(message.encode_to_vec()))
            .expect("a method name is a valid path");
        tauri::async_runtime::spawn(async move {
            let status = api.call(request).await.status();
            if !status.is_success() {
                tracing::warn!(method, %status, "a menu command failed");
                dialogs::report(failure[0], failure[1]);
            }
        });
    }

    /// 页面加载好了，可以显示它的窗口。
    pub fn page_loaded(&self, window: &WebviewWindow, page: Page) {
        match page {
            Page::Assistant => self.panel.page_loaded(),
            _ if self.pages.is_first_load(page) => pages::show(window, page),
            _ => {}
        }
    }

    /// 核心正在问用户的配对请求。
    pub fn asked_request(&self) -> Option<String> {
        self.node.pairing().borrow().as_ref().map(|prompt| prompt.request_id.clone())
    }

    /// 窗口关掉了，网页视图已经销毁。`request` 是配对确认问的那一个请求。
    pub fn page_closed(&self, app: &AppHandle, page: Page, request: Option<&str>) {
        match page {
            Page::Assistant => self.panel.page_closed(app),
            Page::Pairing => {
                // 核心还在问同一个，说明是用户自己关掉的。
                if let Some(request) = request.filter(|request| self.asked_request().as_deref() == Some(*request)) {
                    self.node.pairing_dismissed(request);
                }
            }
            Page::Main | Page::Settings | Page::Onboarding => {}
        }
    }

    /// 网页的进程崩溃了：重新加载，内容都在核心里，页面会重新取。
    pub fn page_crashed(&self, app: &AppHandle, page: Page) {
        self.pages.page_gone(page);
        if !self.pages.should_reload(page) {
            tracing::error!(page = page.label(), "a page keeps crashing; giving up on it");
            return self.page_lost(app, page);
        }
        tracing::warn!(page = page.label(), "a page crashed; loading it again");
        if let Some(window) = app.get_webview_window(page.label())
            && let Err(error) = window.reload()
        {
            tracing::warn!(page = page.label(), %error, "a crashed page could not be loaded again");
        }
    }

    /// 网页视图不能再用了：销毁窗口，再打开时是新的。
    pub fn page_lost(&self, app: &AppHandle, page: Page) {
        if let Some(window) = app.get_webview_window(page.label())
            && let Err(error) = window.destroy()
        {
            tracing::warn!(page = page.label(), %error, "a window could not be destroyed");
        }
    }
}

// MARK: 命令

/// 执行菜单里的一项。立即返回。
fn perform(app: &AppHandle, command: Command) {
    let parts = app.state::<Parts>();
    let strings = parts.strings();
    let failure = [&*strings.command_failed, &strings.command_failed_detail];
    match command {
        Command::SetRecording(recording) => {
            let failure = if recording {
                [&*strings.resume_not_saved, &strings.resume_not_saved_detail]
            } else {
                [&*strings.pause_not_saved, &strings.pause_not_saved_detail]
            };
            parts.call("SetRecording", &pb::SetRecordingRequest { recording, ..Default::default() }, failure);
        }
        Command::OpenMain => open_main(app),
        Command::Ask => parts.panel.toggle(app),
        Command::OpenSettings(page) => parts.node.show_settings(page),
        Command::ContinueSetup => parts.pages.open(app, Page::Onboarding),
        Command::GrantScreenRecording => {
            let kind = pb::PermissionKind::ScreenRecording.into();
            parts.call("RequestPermission", &pb::RequestPermissionRequest { kind, ..Default::default() }, failure);
        }
        Command::RevealConfig => {
            let folder = pb::Folder::Config.into();
            parts.call("RevealFolder", &pb::RevealFolderRequest { folder, ..Default::default() }, failure);
        }
        Command::OpenDownloads => actions::open_downloads(),
        Command::InstallUpdate => actions::install_update(app),
        Command::DismissUpdateFailure => parts.updates.dismiss_failure(),
        Command::Relaunch => lifecycle::relaunch(app),
        Command::Quit => lifecycle::quit(app),
    }
}

/// 打开主窗口；引导还没有完成时打开引导。
pub(crate) fn open_main(app: &AppHandle) {
    let Some(parts) = app.try_state::<Parts>() else { return };
    if parts.node.status().borrow().node.onboarding_required {
        parts.pages.open(app, Page::Onboarding);
    } else {
        parts.node.show_main();
    }
}

// MARK: 主线程

thread_local! {
    /// 登记与按下都在主线程上。
    static HOT_KEYS: RefCell<Option<HotKeys>> = const { RefCell::new(None) };
}

fn listen_for_hot_key(app: &AppHandle) {
    let app = app.clone();
    match HotKeys::new(move || app.state::<Parts>().panel.toggle(&app)) {
        Ok(hot_keys) => HOT_KEYS.set(Some(hot_keys)),
        Err(error) => tracing::error!(%error, "the system does not deliver hot keys"),
    }
}

/// 只在主线程上调用。
pub(crate) fn with_hot_keys(act: impl FnOnce(&mut HotKeys) -> Result<(), HotKeyError>) -> Result<(), HotKeyError> {
    HOT_KEYS.with_borrow_mut(|hot_keys| hot_keys.as_mut().map_or(Err(HotKeyError::Refused(0)), act))
}

/// 在主线程上执行并取回结果。应用正在退出、主线程不再处理时为 `None`。
pub(crate) async fn on_main<T: Send + 'static>(
    app: &AppHandle,
    work: impl FnOnce(&AppHandle) -> T + Send + 'static,
) -> Option<T> {
    let (reply, result) = oneshot::channel();
    let handle = app.clone();
    app.run_on_main_thread(move || {
        let _ = reply.send(work(&handle));
    })
    .ok()?;
    result.await.ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn arguments_come_from_the_app_itself() {
        let parse = |arguments: &[&str]| Arguments::parse(arguments.iter().map(OsString::from));
        assert_eq!(parse(&[]), Arguments::default());
        assert!(parse(&["-psn_0_1", "--background"]).in_background);
        assert_eq!(parse(&["-psn_0_1"]), Arguments::default());
        #[cfg(windows)]
        {
            assert_eq!(parse(&["--after", "123", "--background"]), Arguments { in_background: true, after: Some(123) });
            assert_eq!(parse(&["--after", "x"]), Arguments::default());
            assert_eq!(parse(&["--after"]), Arguments::default());
        }
    }
}
