//! 读焦点：前台窗口的标题与选中的文字，以及为此让应用事先做的准备。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::watch;
use tokio::time::{Instant, timeout};

use super::capture::{EXCLUDED_WINDOW, ReadContext, blocked};
use super::{FocusSnapshot, LiveContext, LiveContextError, State};
use crate::blocking::BlockingLane;
use crate::perception::windows::WindowDecision;
use crate::platform::{FocusReading, FrontmostApp, Permission, SecureInput, SelectionSource};

/// 读一次焦点（判定窗口、读标题与选区）的时限，到时只给出是哪个应用。
pub(super) const FOCUS_LIMIT: Duration = Duration::from_millis(1200);
/// 打开面板前的读取总共最多这么久，包括经"复制"读选区：用户按下快捷键之后，面板要等它。
pub(super) const OPENING_LIMIT: Duration = Duration::from_secs(2);
const PREPARE_LIMIT: Duration = Duration::from_secs(1);

/// 每次有应用来到前台都让它做准备（[`SelectionSource::prepare`]）。这会改变那个应用的状态，所以不允许读取的应用不去碰。
pub(super) async fn prepare_apps(
    mut target: watch::Receiver<Option<FrontmostApp>>,
    state: Arc<Mutex<State>>,
    selection: Arc<dyn SelectionSource>,
    target_reads: Arc<BlockingLane>,
) {
    loop {
        let app = target.borrow_and_update().clone();
        if let Some(app) = app {
            let rules = state.lock().unwrap().rules.clone();
            if !rules.apps.contains(app.app_id.as_deref(), app.name.as_deref()) {
                let selection = selection.clone();
                target_reads.call(PREPARE_LIMIT, move || selection.prepare(&app)).await;
            }
        }
        if target.changed().await.is_err() {
            return;
        }
    }
}

impl LiveContext {
    /// 只读控件树，不碰剪贴板。面板打开后的定期刷新用它。
    pub async fn focus(&self) -> FocusSnapshot {
        self.read_focus(false).await
    }

    /// 面板打开**之前**调用一次：控件树给不出选区时，允许经目标应用自己的"复制"读取（平台确认有选区才做，
    /// 之后还原剪贴板）。
    pub async fn focus_for_opening(&self) -> FocusSnapshot {
        self.read_focus(true).await
    }

    async fn read_focus(&self, may_copy: bool) -> FocusSnapshot {
        let empty = FocusSnapshot {
            app_name: None,
            app_id: None,
            pid: None,
            window_title: None,
            selected_text: None,
            selection_is_copied: false,
            accessibility_granted: self.sources.permissions.status(Permission::Accessibility).allows(),
            captured_at: self.sources.clock.now(),
        };
        // 不允许读时什么都不给，连是哪个应用也不说。
        self.readable_focus(empty.clone(), may_copy).await.unwrap_or(empty)
    }

    async fn readable_focus(&self, empty: FocusSnapshot, may_copy: bool) -> Result<FocusSnapshot, LiveContextError> {
        let started = Instant::now();
        let read = self.begin().await?;
        let Some(app) = read.app.clone() else { return Ok(empty) };
        let only_app =
            FocusSnapshot { app_name: app.name.clone(), app_id: app.app_id.clone(), pid: Some(app.pid), ..empty };
        if !only_app.accessibility_granted {
            return Ok(only_app);
        }
        let Some(mut reading) = self.read_app(&read, &app, false, FOCUS_LIMIT).await? else { return Ok(only_app) };
        if may_copy
            && reading.selected_text.is_none()
            && self.secure_input().await == SecureInput::Inactive
            && let limit = OPENING_LIMIT.saturating_sub(started.elapsed())
            && let Some(copied) = self.read_app(&read, &app, true, limit).await?
        {
            reading = copied;
        }
        self.ensure_current(&read)?;
        Ok(FocusSnapshot {
            window_title: reading.window_title,
            selected_text: reading.selected_text,
            selection_is_copied: reading.selection_is_copied,
            ..only_app
        })
    }

    /// 前台窗口的标题与选区。没有在时限内读到时为 `None`。
    async fn read_app(
        &self,
        read: &ReadContext,
        app: &FrontmostApp,
        may_copy: bool,
        limit: Duration,
    ) -> Result<Option<FocusReading>, LiveContextError> {
        let reading = async {
            // 先判定窗口：被排除的窗口，标题与选区根本不去读，更不会去复制。
            self.front_window(read).await?;
            let (selection, app) = (self.sources.selection.clone(), app.clone());
            Ok(self.target_reads.call(limit, move || selection.read(&app, may_copy)).await)
        };
        let Some(reading) = timeout(limit, reading).await.unwrap_or(Ok(None))? else { return Ok(None) };
        // 控件树给的标题通常与窗口清单里的相同，但不保证，所以读到的标题本身也过一遍规则。
        let decide = |title| read.rules.windows.decide_title(app.app_id.as_deref(), app.name.as_deref(), Some(title));
        if reading.window_title.as_deref().is_some_and(|title| decide(title) != WindowDecision::Allowed) {
            return Err(blocked(EXCLUDED_WINDOW));
        }
        Ok(Some(reading))
    }
}
