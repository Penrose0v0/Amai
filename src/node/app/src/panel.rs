//! 助手面板：什么时候出现，什么时候收起。窗口本身两个平台很不一样，见 `panel/`。
//!
//! 出现之前先请核心读焦点与选区——面板一出现，有的应用就不再给出选区；同时准备网页视图，两样都好了才显示。收起之后网页视图留几分钟，
//! 马上再打开时不用重新加载，回答也接着生成；之后销毁，空闲时不占那几十 MB。

#[cfg(target_os = "macos")]
#[path = "panel/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "panel/windows.rs"]
mod system;

use std::sync::{Mutex, MutexGuard};
use std::time::Duration;

use tauri::{AppHandle, Manager};

use crate::app::{Parts, on_main};
use crate::bridge::Page;
use crate::pages;

#[cfg(all(feature = "demo", windows))]
pub(crate) use system::paint;
pub(crate) use system::{decorate, prepare};

/// 等核心读焦点的时间。平常几十毫秒；要经目标应用的"复制"才读得到选区、对方又迟迟没有反应时才会等到头，那时先显示。
const FOCUS_LIMIT: Duration = Duration::from_secs(2);
/// 失去焦点多久之后收起：切换空间一类会让焦点离开一下又回来。
const LEAVE_DELAY: Duration = Duration::from_millis(300);
/// 收起多久之后销毁网页视图。
const KEEP: Duration = Duration::from_secs(3 * 60);
/// 到时还在回答，隔多久再看一次。
const WHILE_ANSWERING: Duration = Duration::from_secs(10);

#[derive(Default)]
pub(crate) struct Panel(Mutex<State>);

/// 收起时把焦点给谁。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Focus {
    /// 用户收起了面板：还给之前的窗口。
    GiveBack,
    /// 用户已经到了别处，不去动它。
    Leave,
}

impl Panel {
    /// 按了快捷键，或者选了菜单里的那一项。在主线程上调用，立即返回。
    pub fn toggle(&self, app: &AppHandle) {
        let phase = self.state().phase;
        match phase {
            Phase::Hidden => self.open(app),
            // 面板开在别的空间或别的显示器上：用户是要它过来，不是要它收起。
            Phase::Shown if system::come_here() => {}
            Phase::Opening | Phase::Shown => self.hide(app, Focus::GiveBack),
        }
    }

    /// 收起。可以在任意线程上调用。
    pub fn close(&self, app: &AppHandle) {
        self.hide(app, Focus::GiveBack);
    }

    /// 焦点离开了面板，或者离开了应用的另一个窗口。过一会儿还没有回来就收起。
    pub fn lost_focus(&self, app: &AppHandle) {
        let turn = {
            let state = self.state();
            if state.phase != Phase::Shown {
                return;
            }
            state.turn
        };
        let app = app.clone();
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(LEAVE_DELAY).await;
            on_main(&app, move |app| {
                let parts = app.state::<Parts>();
                let is_open = parts.panel.state().is_shown(turn);
                // 焦点到了应用的另一个窗口（设置、来源）时，用户还在用它。
                if is_open && !parts.node.panel_pinned() && system::user_has_left() {
                    parts.panel.hide(app, Focus::Leave);
                }
            })
            .await;
        });
    }

    /// 页面加载好了。面板可能已经显示着：先出现，内容随后。
    pub fn page_loaded(&self) {
        if self.state().phase == Phase::Shown {
            system::focus_page();
        }
    }

    /// 网页视图已经销毁：到时销毁的，或者它的进程没有了。
    pub fn page_closed(&self, app: &AppHandle) {
        let was = self.state().hide();
        system::remove();
        if was == Phase::Shown {
            app.state::<Parts>().node.panel_did_close();
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap()
    }

    fn open(&self, app: &AppHandle) {
        let turn = self.state().begin();
        system::will_open();
        let app = app.clone();
        tauri::async_runtime::spawn(async move {
            let parts = app.state::<Parts>();
            let focus = async {
                if tokio::time::timeout(FOCUS_LIMIT, parts.node.panel_will_open()).await.is_err() {
                    tracing::warn!("the focus was not read in time; the panel opens without it");
                }
            };
            let (is_ready, ()) = tokio::join!(parts.pages.prepare(&app, Page::Assistant), focus);
            on_main(&app, move |app| app.state::<Parts>().panel.appear(app, turn, is_ready)).await;
        });
    }

    /// 准备好了，在主线程上显示。
    fn appear(&self, app: &AppHandle, turn: u64, is_ready: bool) {
        // 中途又按了一次。
        if !self.state().appear(turn) {
            return;
        }
        let parts = app.state::<Parts>();
        if is_ready && system::show(app) {
            parts.node.panel_did_open();
        } else {
            tracing::error!("the assistant panel could not be shown");
            self.state().hide();
            pages::report_failure(parts.strings());
        }
    }

    fn hide(&self, app: &AppHandle, focus: Focus) {
        let (was, turn) = {
            let mut state = self.state();
            (state.hide(), state.turn)
        };
        if was == Phase::Shown {
            if let Err(error) = app.run_on_main_thread(move || system::hide(focus == Focus::GiveBack)) {
                tracing::warn!(%error, "the assistant panel could not be hidden");
            }
            app.state::<Parts>().node.panel_did_close();
        }
        if was != Phase::Hidden {
            tauri::async_runtime::spawn(discard(app.clone(), turn));
        }
    }
}

/// 一直没有再打开就销毁网页视图。正在回答时等它说完：用户可能过一会儿回来看。
async fn discard(app: AppHandle, turn: u64) {
    let parts = app.state::<Parts>();
    tokio::time::sleep(KEEP).await;
    while parts.panel.state().is_hidden(turn) {
        if !parts.node.is_answering() {
            let app = app.clone();
            parts.pages.discard(&app, Page::Assistant, move |parts| parts.panel.state().is_hidden(turn)).await;
            return;
        }
        tokio::time::sleep(WHILE_ANSWERING).await;
    }
}

// MARK: 状态

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum Phase {
    #[default]
    Hidden,
    /// 在读焦点、准备网页视图，还没有出现。
    Opening,
    Shown,
}

#[derive(Debug, Default)]
struct State {
    phase: Phase,
    /// 每次打开与收起加一。等着的任务醒来之后，靠它知道这期间有没有变过。
    turn: u64,
}

impl State {
    fn begin(&mut self) -> u64 {
        self.phase = Phase::Opening;
        self.turn += 1;
        self.turn
    }

    /// 可以显示了。这期间收起过，或者又打开了一次时不显示。
    fn appear(&mut self, turn: u64) -> bool {
        let is_expected = self.phase == Phase::Opening && self.turn == turn;
        if is_expected {
            self.phase = Phase::Shown;
        }
        is_expected
    }

    /// 返回收起之前的样子。
    fn hide(&mut self) -> Phase {
        let was = std::mem::take(&mut self.phase);
        if was != Phase::Hidden {
            self.turn += 1;
        }
        was
    }

    fn is_shown(&self, turn: u64) -> bool {
        self.phase == Phase::Shown && self.turn == turn
    }

    fn is_hidden(&self, turn: u64) -> bool {
        self.phase == Phase::Hidden && self.turn == turn
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_second_press_while_opening_cancels() {
        let mut state = State::default();
        let first = state.begin();
        assert_eq!(state.hide(), Phase::Opening);
        // 第一次的准备这时才做完。
        assert!(!state.appear(first));
        assert_eq!(state.phase, Phase::Hidden);

        // 又打开了一次：只认最近的这一次。
        let second = state.begin();
        assert!(!state.appear(first));
        assert!(state.appear(second));
        assert!(!state.appear(second), "it appears once");
    }

    #[test]
    fn waiting_tasks_only_act_on_their_own_turn() {
        let mut state = State::default();
        let turn = state.begin();
        assert!(!state.is_shown(turn), "it has not appeared yet");
        state.appear(turn);
        assert!(state.is_shown(turn));

        assert_eq!(state.hide(), Phase::Shown);
        let hidden = state.turn;
        assert!(!state.is_shown(turn));
        assert!(state.is_hidden(hidden));
        // 已经收起时再收起，什么也不变：等着销毁网页视图的任务照旧。
        assert_eq!(state.hide(), Phase::Hidden);
        assert!(state.is_hidden(hidden));

        state.begin();
        assert!(!state.is_hidden(hidden), "opened again before it was discarded");
    }
}
