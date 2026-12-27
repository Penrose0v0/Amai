//! 助手面板在这台设备上的状态：开着没有、用户正在看哪个窗口，以及面板的选项。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::node as pb;
use tokio::sync::{Notify, watch};
use tokio_util::sync::CancellationToken;

use super::screen_context::{ScreenReader, egress_context, has_selection};
use crate::perception::live::FocusSnapshot;

/// 面板开着时看一次焦点的间隔。换了应用另有通知；同一个应用里换窗口、换标签页、换选区只能这样发现。
const FOCUS_INTERVAL: Duration = Duration::from_millis(1500);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PanelOptions {
    /// 失去焦点时不自动收起。
    pub pinned: bool,
    /// 每条消息都带上当前窗口的截图。用户打开它就是对截图的授权；默认关闭，保持最后一次的选择。
    pub attach_screen: bool,
}

pub struct Assistant {
    reader: ScreenReader,
    panel: watch::Sender<pb::PanelState>,
    /// 打开面板时读到的、只能经复制得到的选区：下一条消息用它，不重新读取（控件树看不到它）。
    handed_over: Mutex<Option<FocusSnapshot>>,
    /// 前台应用换了：不等下一次轮询。
    focus_changed: Notify,
}

impl Assistant {
    pub fn new(reader: ScreenReader, options: PanelOptions) -> Arc<Self> {
        let panel =
            pb::PanelState { pinned: options.pinned, attach_screen: options.attach_screen, ..Default::default() };
        Arc::new(Self {
            reader,
            panel: watch::Sender::new(panel),
            handed_over: Mutex::default(),
            focus_changed: Notify::new(),
        })
    }

    pub fn watch_panel(&self) -> watch::Receiver<pb::PanelState> {
        self.panel.subscribe()
    }

    /// 有回答正在生成：外壳不能在这时丢掉隐藏着的面板页面。
    pub fn is_answering(&self) -> bool {
        false
    }

    pub fn set_options(&self, options: PanelOptions) {
        self.panel.send_if_modified(|panel| {
            let changed = panel.pinned != options.pinned || panel.attach_screen != options.attach_screen;
            (panel.pinned, panel.attach_screen) = (options.pinned, options.attach_screen);
            changed
        });
    }

    /// 面板显示之前调用：先读焦点，面板出现之后有些应用就给不出选区了。
    pub async fn will_open(&self) {
        let focus = self.reader.live.focus_for_opening().await;
        // 上一次交接过来、没有用上的选区多半早已不是当前的选区。
        *self.handed_over.lock().unwrap() = (focus.selection_is_copied && has_selection(&focus)).then(|| focus.clone());
        self.show_focus(&focus);
    }

    pub fn did_open(&self) {
        self.panel.send_modify(|panel| {
            panel.visible = true;
            panel.shown_count += 1;
        });
    }

    pub fn did_close(&self) {
        self.panel.send_modify(|panel| panel.visible = false);
    }

    /// 前台应用换了。
    pub fn frontmost_changed(&self) {
        self.focus_changed.notify_one();
    }

    /// 面板开着时跟着用户的焦点，直到取消。
    pub async fn run(&self, cancel: CancellationToken) {
        let mut panel = self.panel.subscribe();
        loop {
            tokio::select! {
                () = cancel.cancelled() => return,
                visible = panel.wait_for(|panel| panel.visible) => if visible.is_err() { return },
            }
            tokio::select! {
                () = cancel.cancelled() => return,
                () = tokio::time::sleep(FOCUS_INTERVAL) => {}
                () = self.focus_changed.notified() => {}
            }
            let should_read = self.panel.borrow().visible && self.handed_over.lock().unwrap().is_none();
            if should_read {
                self.show_focus(&self.reader.live.focus().await);
            }
        }
    }

    fn show_focus(&self, focus: &FocusSnapshot) {
        let title = focus.window_title.as_deref().map(|title| self.reader.gate.screened(title, &egress_context(focus)));
        self.panel.send_if_modified(|panel| {
            let message = pb::PanelFocus {
                app_id: focus.app_id.clone().unwrap_or_default(),
                app_name: focus.app_name.clone().unwrap_or_default(),
                window_title: title.unwrap_or_default(),
                has_selection: has_selection(focus),
                accessibility_missing: !focus.accessibility_granted,
                screen_blocked: panel.focus.as_option().is_some_and(|focus| focus.screen_blocked),
                ..Default::default()
            };
            if panel.focus.as_option() == Some(&message) {
                return false;
            }
            panel.focus = Some(message).into();
            true
        });
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::Ordering;

    use super::*;
    use crate::node::screen_context::testing::*;

    #[tokio::test(start_paused = true)]
    async fn the_focus_is_followed_only_while_the_panel_is_open() {
        let live = Arc::new(FakeLive::new(Vec::new()));
        let assistant = Assistant::new(reader(live.clone(), Arc::default()), PanelOptions::default());
        let cancel = CancellationToken::new();
        let running = tokio::spawn({
            let (assistant, cancel) = (assistant.clone(), cancel.clone());
            async move { assistant.run(cancel).await }
        });
        let reads = || live.focus_reads.load(Ordering::SeqCst);
        tokio::time::sleep(Duration::from_secs(60)).await;
        assert_eq!(reads(), 0);

        assistant.will_open().await;
        assistant.did_open();
        tokio::time::sleep(Duration::from_secs(4)).await;
        assert!(reads() >= 2);
        let has_selection = || assistant.panel.borrow().focus.as_option().unwrap().has_selection;
        assert!(!has_selection());
        *live.focus.lock().unwrap() = focus("Notes", "Plan", Some("one"));
        assistant.frontmost_changed();
        tokio::time::sleep(Duration::from_millis(1)).await;
        assert!(has_selection());

        assistant.did_close();
        tokio::time::sleep(Duration::from_secs(2)).await;
        let before = reads();
        tokio::time::sleep(Duration::from_secs(10)).await;
        assert_eq!(reads(), before);
        cancel.cancel();
        running.await.unwrap();
    }

    #[tokio::test]
    async fn options_are_published_once_per_change() {
        let assistant =
            Assistant::new(reader(Arc::new(FakeLive::new(Vec::new())), Arc::default()), PanelOptions::default());
        let mut panel = assistant.watch_panel();
        assistant.set_options(PanelOptions { pinned: true, attach_screen: false });
        assert!(panel.has_changed().unwrap());
        assert!(panel.borrow_and_update().pinned);
        assistant.set_options(PanelOptions { pinned: true, attach_screen: false });
        assert!(!panel.has_changed().unwrap());
    }
}
