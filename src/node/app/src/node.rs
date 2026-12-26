//! 外壳需要核心提供的东西。
//!
//! 外壳只经 [`Node`] 使用核心，核心需要系统界面时只经 [`Shell`] 与 [`Updater`]。两边都不认识对方的内部：外壳不知道采集、脱敏
//! 与 Hub，核心不知道窗口与 Tauri。`demo` 里有一份假的 [`Node`]。

use std::sync::Arc;

use amai_contract::{hub, node as pb};
use amai_node_core::hub::pairing::PairingPrompt;
use amai_node_core::node::shell::{Shell, Updater};
use amai_node_core::service::Api;
use futures::future::BoxFuture;
use tokio::sync::watch;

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

    /// 打开助手的快捷键。`None` 时不登记（引导还没有完成）。
    fn hot_key(&self) -> watch::Receiver<Option<pb::HotKey>>;
    /// 现在的快捷键登记成功没有。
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

/// 创建核心时交给它的两样东西。
#[derive(Clone)]
pub struct Handles {
    pub shell: Arc<dyn Shell>,
    pub updater: Arc<dyn Updater>,
}
