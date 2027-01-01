//! 助手面板：什么时候出现，什么时候收起。窗口本身两个平台很不一样，见 `panel/`。
//!
//! 出现之前先请核心读焦点与选区——面板一出现，有的应用就不再给出选区；同时准备网页视图，两样都好了才显示。收起之后网页视图留几分钟，
//! 马上再打开时不用重新加载；之后销毁，空闲时不占那几十 MB。
//!
//! 有操作等用户批准时面板自己出现（ADR-0030、ADR-0031），键盘留在用户正在用的应用里：用户正在打的字不能落到批准的按钮上。

#[cfg(target_os = "macos")]
#[path = "panel/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "panel/windows.rs"]
mod system;

use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};

use tauri::{AppHandle, Manager};

use crate::app::{Parts, on_main};
use crate::bridge::Page;
use crate::pages;

#[cfg(all(feature = "demo", windows))]
pub(crate) use system::paint;
pub(crate) use system::{decorate, prepare, set_mouse_transparent};

/// 等核心读焦点的时间。平常几十毫秒；要经目标应用的"复制"才读得到选区、对方又迟迟没有反应时才会等到头，那时先显示。
const FOCUS_LIMIT: Duration = Duration::from_secs(2);
/// 失去焦点多久之后收起：切换空间一类会让焦点离开一下又回来。
const LEAVE_DELAY: Duration = Duration::from_millis(300);
/// 在别的应用里按下了鼠标，可能是拖文件过来：隔多久看一次松开了没有。
const DRAG_PAUSE: Duration = Duration::from_millis(50);
/// 收起多久之后销毁网页视图。
const KEEP: Duration = Duration::from_secs(3 * 60);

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

/// 键盘还给前台应用要多久才算没有还成。
const YIELD_LIMIT: Duration = Duration::from_millis(500);
/// 前台应用的窗口接过键盘也要一点时间。
const YIELD_SETTLES: Duration = Duration::from_millis(80);

impl Panel {
    /// 按了快捷键，或者选了菜单里的那一项。在主线程上调用，立即返回。
    pub fn toggle(&self, app: &AppHandle) {
        let (phase, is_uninvited) = {
            let state = self.state();
            (state.phase, state.is_uninvited)
        };
        match phase {
            // 正要自己出现：用户要的是带着键盘、读过焦点的那一种。
            Phase::Opening if is_uninvited => self.open(app, Invited::ByUser),
            Phase::Hidden => self.open(app, Invited::ByUser),
            // 自己出现的面板还没有键盘：快捷键是要用它，不是要关掉。
            Phase::Shown if is_uninvited => {
                self.got_keyboard();
                system::take_keyboard();
            }
            // 面板开在别的空间或别的显示器上：用户是要它过来，不是要它收起。
            Phase::Shown if system::come_here() => {}
            Phase::Opening | Phase::Shown => self.hide(app, Focus::GiveBack),
        }
    }

    /// 收起。可以在任意线程上调用。
    pub fn close(&self, app: &AppHandle) {
        self.hide(app, Focus::GiveBack);
    }

    /// 有操作在等用户决定。已经开着时不动它。可以在任意线程上调用。
    pub fn show_for_approvals(&self, app: &AppHandle) {
        self.state().awaits_decision = true;
        self.on_main(app, |panel, app| {
            // 转到主线程的这段时间里可能已经有了结果。
            let is_needed = {
                let state = panel.state();
                state.phase == Phase::Hidden && state.awaits_decision
            };
            if is_needed {
                panel.open(app, Invited::ByApprovals);
            }
        });
    }

    /// 都决定了，或者到时间了。用户没有碰过的面板不留在屏幕上。可以在任意线程上调用。
    pub fn approvals_settled(&self, app: &AppHandle) {
        self.state().awaits_decision = false;
        self.on_main(app, |panel, app| {
            let is_unwanted = {
                let state = panel.state();
                state.is_uninvited && !state.awaits_decision
            };
            if is_unwanted {
                panel.hide(app, Focus::Leave);
            }
        });
    }

    /// 键盘到了面板上：用户在用它了。在主线程上调用。
    pub fn got_keyboard(&self) {
        self.state().got_keyboard();
    }

    /// 键盘在面板上时还给前台应用，面板留在原处。返回 false 表示交不出去：键盘在应用的另一个窗口上。
    pub async fn yield_keyboard(&self, app: &AppHandle) -> bool {
        let begin = |app: &AppHandle| {
            if !system::has_keyboard() {
                return Some(!system::is_app_in_front());
            }
            let panel = &app.state::<Parts>().panel;
            {
                let mut state = panel.state();
                state.is_yielding = state.phase == Phase::Shown;
            }
            (!system::give_keyboard_back()).then_some(false)
        };
        match on_main(app, begin).await {
            None => return false,
            Some(Some(outcome)) => return outcome,
            Some(None) => {}
        }
        let deadline = Instant::now() + YIELD_LIMIT;
        while on_main(app, |_| system::has_keyboard() || system::is_app_in_front()).await != Some(false) {
            if Instant::now() > deadline {
                return false;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        tokio::time::sleep(YIELD_SETTLES).await;
        true
    }

    /// 焦点离开了面板，或者离开了应用的另一个窗口。过一会儿还没有回来就收起。
    ///
    /// 从别的应用拖文件过来时，一按下鼠标焦点就去了那边：等到松开，松在面板上就留下。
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
            let mut may_be_dragging = false;
            while on_main(&app, move |app| {
                app.state::<Parts>().panel.state().may_leave(turn) && system::is_mouse_down()
            })
            .await
                == Some(true)
            {
                may_be_dragging = true;
                tokio::time::sleep(DRAG_PAUSE).await;
            }
            on_main(&app, move |app| {
                let parts = app.state::<Parts>();
                let is_open = parts.panel.state().may_leave(turn);
                // 焦点到了应用的另一个窗口（设置、来源）时，用户还在用它。
                if !is_open || parts.node.panel_pinned() || !system::user_has_left() {
                    return;
                }
                if may_be_dragging && system::is_under_mouse() {
                    system::take_keyboard();
                } else {
                    parts.panel.hide(app, Focus::Leave);
                }
            })
            .await;
        });
    }

    /// 页面加载好了。面板可能已经显示着：先出现，内容随后。
    pub fn page_loaded(&self) {
        if self.state().page_may_have_keyboard() {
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

    fn on_main(&self, app: &AppHandle, work: impl FnOnce(&Self, &AppHandle) + Send + 'static) {
        let handle = app.clone();
        if let Err(error) = app.run_on_main_thread(move || work(&handle.state::<Parts>().panel, &handle)) {
            tracing::warn!(%error, "the assistant panel could not be reached");
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap()
    }

    fn open(&self, app: &AppHandle, invited: Invited) {
        let turn = self.state().begin(invited);
        system::will_open();
        let app = app.clone();
        tauri::async_runtime::spawn(async move {
            let parts = app.state::<Parts>();
            let focus = async {
                // 自己出现时不读：用户没有要问什么。
                if invited == Invited::ByApprovals {
                    return;
                }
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
        let takes_keyboard = {
            let mut state = self.state();
            if !state.appear(turn) {
                return;
            }
            !state.is_uninvited
        };
        let parts = app.state::<Parts>();
        if is_ready && system::show(takes_keyboard) {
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

/// 一直没有再打开就销毁网页视图。对话在核心里，回答还没有完时也照样接着生成。
async fn discard(app: AppHandle, turn: u64) {
    let parts = app.state::<Parts>();
    tokio::time::sleep(KEEP).await;
    parts.pages.discard(&app, Page::Assistant, move |parts| parts.panel.state().is_hidden(turn)).await;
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

/// 面板为什么打开。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Invited {
    ByUser,
    ByApprovals,
}

#[derive(Debug, Default)]
struct State {
    phase: Phase,
    /// 自己出现的，用户还没有碰过它：不拿键盘，都决定了就收起。
    is_uninvited: bool,
    /// 有操作在等用户决定：失去键盘时不收起。
    awaits_decision: bool,
    /// 接下来失去键盘是要让给别的应用（Agent 要在那里输入），不是用户点了别处。
    is_yielding: bool,
    /// 每次打开与收起加一。等着的任务醒来之后，靠它知道这期间有没有变过。
    turn: u64,
}

impl State {
    fn begin(&mut self, invited: Invited) -> u64 {
        self.phase = Phase::Opening;
        self.is_uninvited = invited == Invited::ByApprovals;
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
        self.is_uninvited = false;
        self.is_yielding = false;
        if was != Phase::Hidden {
            self.turn += 1;
        }
        was
    }

    fn got_keyboard(&mut self) {
        self.is_uninvited = false;
        self.is_yielding = false;
    }

    /// 刚加载好的页面能不能拿键盘。Windows 上拿了键盘，面板就到了前台：自己出现的不能拿，用户可能正在别处打字。
    fn page_may_have_keyboard(&self) -> bool {
        self.phase == Phase::Shown && !self.is_uninvited
    }

    /// 失去键盘的面板该不该收起。
    fn may_leave(&self, turn: u64) -> bool {
        self.phase == Phase::Shown && self.turn == turn && !self.is_yielding && !self.awaits_decision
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
        let first = state.begin(Invited::ByUser);
        assert_eq!(state.hide(), Phase::Opening);
        // 第一次的准备这时才做完。
        assert!(!state.appear(first));
        assert_eq!(state.phase, Phase::Hidden);

        // 又打开了一次：只认最近的这一次。
        let second = state.begin(Invited::ByUser);
        assert!(!state.appear(first));
        assert!(state.appear(second));
        assert!(!state.appear(second), "it appears once");
    }

    #[test]
    fn waiting_tasks_only_act_on_their_own_turn() {
        let mut state = State::default();
        let turn = state.begin(Invited::ByUser);
        assert!(!state.may_leave(turn), "it has not appeared yet");
        state.appear(turn);
        assert!(state.may_leave(turn));

        assert_eq!(state.hide(), Phase::Shown);
        let hidden = state.turn;
        assert!(!state.may_leave(turn));
        assert!(state.is_hidden(hidden));
        // 已经收起时再收起，什么也不变：等着销毁网页视图的任务照旧。
        assert_eq!(state.hide(), Phase::Hidden);
        assert!(state.is_hidden(hidden));

        state.begin(Invited::ByUser);
        assert!(!state.is_hidden(hidden), "opened again before it was discarded");
    }

    #[test]
    fn a_panel_that_came_by_itself_is_the_users_once_touched() {
        let mut state = State::default();
        let turn = state.begin(Invited::ByApprovals);
        state.appear(turn);
        assert!(state.is_uninvited && !state.page_may_have_keyboard());
        state.got_keyboard();
        assert!(!state.is_uninvited && state.page_may_have_keyboard());
        state.hide();
        state.begin(Invited::ByApprovals);
        // 用户在它出现之前按了快捷键：变成用户要的那一种，只出现一次。
        let asked = state.begin(Invited::ByUser);
        assert!(state.appear(asked) && !state.is_uninvited);
    }

    #[test]
    fn it_stays_while_something_waits_or_the_keyboard_was_lent() {
        let mut state = State::default();
        let turn = state.begin(Invited::ByUser);
        state.appear(turn);
        state.awaits_decision = true;
        assert!(!state.may_leave(turn));
        state.awaits_decision = false;
        state.is_yielding = true;
        assert!(!state.may_leave(turn));
        // 用户又回到面板上，之后离开就是真的离开。
        state.got_keyboard();
        assert!(state.may_leave(turn));

        state.is_yielding = true;
        state.awaits_decision = true;
        state.hide();
        assert!(!state.is_yielding);
        assert!(state.awaits_decision, "closing the panel decides nothing");
    }
}
