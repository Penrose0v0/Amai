//! 收尾、退出与重新打开。
//!
//! 退出、重新启动、升级、注销与关机都先收尾（[`Node::stop`]）：只做一次，而且限时——到时就退出，没有做完的由核心在下次启动时接着做。

#[cfg(target_os = "macos")]
#[path = "lifecycle/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "lifecycle/windows.rs"]
mod system;

use std::time::Duration;

use tauri::{AppHandle, Manager};
use tokio::sync::OnceCell;

use crate::app::Parts;
use crate::node::Node;
use crate::pages;

pub(crate) use system::{exit, install};
#[cfg(windows)]
pub(crate) use system::{session_is_ending, wait_for_exit};

#[derive(Default)]
pub(crate) struct Lifecycle(OnceCell<()>);

impl Lifecycle {
    /// 正常退出时给核心的时间。它先停下采集，再请 Hub 退出，等满 25 秒就强行结束 Hub：这里要更长，否则轮不到那一步。
    /// 系统注销时等应用的时间更短，由各平台自己缩短。
    pub const LIMIT: Duration = Duration::from_secs(30);

    /// 收尾。已经在收尾时等它结束。
    pub async fn finish(&self, node: &dyn Node) {
        let stop = async {
            if tokio::time::timeout(Self::LIMIT, node.stop()).await.is_err() {
                tracing::error!("the node did not stop in time");
                node.terminate_now();
            }
        };
        self.0.get_or_init(|| stop).await;
    }

    /// 同 [`Self::finish`]，系统只肯等这么久时用。到时算作已经收尾：再等一遍也来不及。
    #[cfg(any(test, windows))]
    pub async fn finish_within(&self, limit: Duration, node: &dyn Node) {
        if tokio::time::timeout(limit, self.finish(node)).await.is_err() {
            tracing::warn!("the session ended before the node had stopped");
            node.terminate_now();
            let _ = self.0.set(());
        }
    }

    /// 已经收尾，可以直接退出。
    pub fn is_finished(&self) -> bool {
        self.0.initialized()
    }
}

/// 收尾。窗口先收起来：核心停下之后，里面的操作都不会成功。
pub(crate) async fn finish(app: &AppHandle) {
    let handle = app.clone();
    let hidden = app.run_on_main_thread(move || {
        handle.state::<Parts>().panel.close(&handle);
        pages::hide_all(&handle);
    });
    if let Err(error) = hidden {
        tracing::warn!(%error, "the windows could not be hidden");
    }
    let parts = app.state::<Parts>();
    parts.lifecycle.finish(&*parts.node).await;
}

/// 用户要退出。立即返回。
pub(crate) fn quit(app: &AppHandle) {
    system::quit(app);
}

/// 收尾之后重新打开应用。立即返回。
pub(crate) fn relaunch(app: &AppHandle) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        finish(&app).await;
        reopen(&app);
    });
}

/// 已经收尾：安排好在退出之后重新打开，然后退出。
pub(crate) fn reopen(app: &AppHandle) {
    if let Err(error) = system::open_after_exit() {
        // 打不开也要退出：核心已经停了，留着只是一个空壳。
        tracing::error!(%error, "the app could not be opened again");
    }
    exit(app);
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::time::Duration;

    use amai_node_core::hub::supervisor::Timing;

    use super::*;
    use crate::demo::fake::{Behavior, FakeNode, no_handles};

    fn node(stop_takes: Duration) -> FakeNode {
        FakeNode::new(no_handles(), Behavior { stop_takes, ..Default::default() })
    }

    #[tokio::test(start_paused = true)]
    async fn the_node_stops_once_and_everyone_waits_for_it() {
        let node = node(Duration::from_secs(3));
        let lifecycle = Arc::new(Lifecycle::default());
        let started = tokio::time::Instant::now();
        tokio::join!(lifecycle.finish(&node), lifecycle.finish(&node));
        assert_eq!(started.elapsed().as_secs(), 3);
        assert_eq!(node.events(), ["stopping", "stopped"]);
        assert!(lifecycle.is_finished());
        lifecycle.finish(&node).await;
        assert_eq!(node.events().len(), 2);
    }

    #[tokio::test(start_paused = true)]
    async fn a_node_that_hangs_does_not_keep_the_app_open() {
        let node = node(Duration::from_secs(3600));
        let started = tokio::time::Instant::now();
        let lifecycle = Lifecycle::default();
        lifecycle.finish(&node).await;
        assert_eq!(started.elapsed(), Lifecycle::LIMIT);
        assert!(lifecycle.is_finished());
        // 卡住的可能是前面的一步，那时还没有轮到请 Hub 退出。
        assert_eq!(node.events(), ["stopping", "the hub was asked to quit"]);
    }

    #[tokio::test(start_paused = true)]
    async fn the_system_ends_the_session_before_a_slow_node_has_stopped() {
        let node = node(Duration::from_secs(20));
        let started = tokio::time::Instant::now();
        let lifecycle = Lifecycle::default();
        lifecycle.finish_within(Duration::from_secs(4), &node).await;
        assert_eq!(started.elapsed().as_secs(), 4);
        assert_eq!(node.events(), ["stopping", "the hub was asked to quit"]);
        // 之后别的通知再来，不再等一遍。
        assert!(lifecycle.is_finished());
    }

    #[test]
    fn the_core_has_time_to_end_a_hub_that_does_not_quit() {
        assert!(Lifecycle::LIMIT > Timing::default().grace);
    }
}
