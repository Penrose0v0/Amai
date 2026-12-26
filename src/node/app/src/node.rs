//! 外壳与核心之间的接口。
//!
//! 外壳只经 [`Node`] 使用核心，核心需要系统界面时只经 [`Shell`]（升级另有 [`Updater`]）。两边都不认识对方的内部：外壳不知道采集、
//! 脱敏与 Hub，核心不知道窗口与 Tauri。集成时由适配层把核心接到 [`Node`] 上；`demo` 里有一份假的。

use std::path::{Path, PathBuf};
use std::sync::Arc;

use amai_contract::{hub, node as pb};
use amai_node_core::service::Api;
use futures::future::BoxFuture;
use tokio::sync::watch;

// MARK: 核心给外壳的

/// 外壳需要核心提供的东西。
///
/// 随时间变化的都是 `watch`：外壳订阅并照做，不问为什么变。没有返回值的方法只是通知，可能在主线程上调用，必须很快返回。
pub trait Node: Send + Sync + 'static {
    /// 应用起来之后调用一次。启动失败也正常返回，失败写进状态（`ISSUE_KIND_STARTUP`）。
    fn start(&self) -> BoxFuture<'static, ()>;

    /// 收尾：停止采集，把已经采到的交给发件箱，关掉本机的 Hub。退出、重新启动、升级、注销与关机之前调用。
    /// 外壳限时等待，到时就退出，所以中途被放弃也不能丢数据。
    fn stop(&self) -> BoxFuture<'static, ()>;

    /// 页面调用的入口。菜单里的操作（暂停、授权、显示配置文件）也走这里，与页面上的按钮是同一条路。
    fn api(&self) -> Api;

    /// 菜单与图标要显示的状态。
    fn status(&self) -> watch::Receiver<ShellStatus>;

    /// 现在生效的界面语言（`Preferences.locale`，例如 `zh-Hans`）。
    fn language(&self) -> watch::Receiver<String>;

    /// 打开助手的快捷键：[`crate::hot_key::HotKeyPreset`] 里的一个。`None` 时不注册（引导还没有完成）。
    fn hot_key(&self) -> watch::Receiver<Option<pb::HotKey>>;
    /// 现在的快捷键注册成功没有。
    fn hot_key_registered(&self, registered: bool);

    /// 有新设备请求连接，要用户确认：显示确认的窗口；变回 `None` 时收起。
    fn pairing(&self) -> watch::Receiver<Option<PairingPrompt>>;
    /// 用户关掉了确认的窗口，没有回答：这个请求不再弹出，让它自己过期。
    fn pairing_dismissed(&self, request_id: &str);

    /// 从菜单打开主窗口：回到默认的页面。核心记下位置，再经 [`Shell::show_window`] 打开窗口。
    fn show_main(&self);
    fn show_settings(&self, page: pb::SettingsPage);

    /// 面板显示之前调用：读焦点与选区。面板一出现，有的应用就不再给出选区了。外壳限时等待，超时就先显示。
    fn panel_will_open(&self) -> BoxFuture<'static, ()>;
    fn panel_did_open(&self);
    fn panel_did_close(&self);
    /// 失去焦点时不自动收起面板。
    fn panel_pinned(&self) -> bool;
    /// 有回答正在生成。这时不丢掉隐藏着的面板页面，再打开时还能接着看。
    fn is_answering(&self) -> bool;

    /// 有没有新版本、上一次升级成没成功，写进状态给页面用。
    fn update_changed(&self, update: pb::Update);
}

/// 菜单与图标需要的状态。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ShellStatus {
    pub node: pb::NodeStatus,
    /// Hub 上记忆生成的进度；还没有连上过时没有。
    pub generation: Option<hub::MemoryGenerationStatus>,
}

/// 一个等待确认的配对请求。确认窗口的内容由页面向 Hub 读取；外壳只认标识，知道现在弹出的是哪一个。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairingPrompt {
    pub request_id: String,
    pub device_name: String,
    pub platform: String,
}

// MARK: 外壳给核心的

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("shell: {0}")]
pub struct ShellError(pub String);

/// 在文件管理器里显示什么。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reveal<'a> {
    /// 打开这个文件夹。
    Folder(&'a Path),
    /// 打开它所在的文件夹并选中它。
    Item(&'a Path),
}

/// 核心请外壳做的事。方法可能在任意线程上调用，很快返回：需要主线程的由外壳自己转过去。
pub trait Shell: Send + Sync + 'static {
    /// 打开窗口，已经打开的带到最前。要到哪一页由页面自己向核心取（`WatchNavigation`）。
    fn show_window(&self, window: pb::Window);
    /// 打开引导。
    fn show_onboarding(&self);
    /// 收起助手面板，焦点还给之前的应用。
    fn hide_panel(&self);

    /// 系统的文件夹选择框；用户取消时为 `None`。
    fn choose_folder(&self) -> BoxFuture<'static, Option<PathBuf>>;
    fn reveal(&self, what: Reveal) -> Result<(), ShellError>;
    /// 用系统的浏览器打开。核心只会给出 http 与 https 的地址，别的拒绝。
    fn open_url(&self, url: &str) -> Result<(), ShellError>;

    fn open_at_login(&self) -> pb::OpenAtLogin;
    /// 返回改完之后的实际状态：系统可能要用户自己去允许，或者这个副本不能登记。
    fn set_open_at_login(&self, enabled: bool) -> Result<pb::OpenAtLogin, ShellError>;

    /// 收尾（[`Node::stop`]）之后重新打开应用。立即返回。
    fn relaunch(&self);
}

/// 升级由外壳做：各平台的办法不同（Homebrew、安装包），都要先退出应用。
/// 核心把 `NodeService.InstallUpdate` 与 `DismissUpdateFailure` 转给它。
pub trait Updater: Send + Sync + 'static {
    /// 安装新版本：请用户确认、收尾、退出、升级、重新打开。不能原地升级时打开下载页面。立即返回。
    fn install(&self);
    /// 不再提示上一次升级失败。
    fn dismiss_failure(&self);
}

/// 创建核心时交给它的两样东西。
#[derive(Clone)]
pub struct Handles {
    pub shell: Arc<dyn Shell>,
    pub updater: Arc<dyn Updater>,
}
