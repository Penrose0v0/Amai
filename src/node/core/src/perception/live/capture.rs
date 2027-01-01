//! 截前台窗口与整屏，以及截之前、截之后的判定。

use std::sync::Arc;
use std::time::Duration;

use jiff::Timestamp;

use super::{LiveContext, LiveContextError, ScreenScope, State, TEXT_IMAGE_HEIGHT, compute};
use crate::image::PixelImage;
use crate::perception::privacy::{ExclusionRules, SkipReason};
use crate::perception::recent::is_within;
use crate::perception::windows::{
    RedactedDisplay, WindowDecision, WindowExclusionPass, WindowFilter, WindowInfo, WindowInventory,
};
use crate::platform::{FrontmostApp, Permission, ScreenCaptureError, SecureInput, WindowListError, WindowListSnapshot};

/// 窗口清单、密码输入的判断平时几毫秒。到时按判断不了处理。
const CHECK_LIMIT: Duration = Duration::from_secs(1);
/// 前台窗口被窗口级规则排除时的原因代码。
pub(super) const EXCLUDED_WINDOW: &str = "excludedWindow";

/// 一次读取开始时的前台应用与规则。
pub(super) struct ReadContext {
    pub app: Option<FrontmostApp>,
    pub rules: Arc<ExclusionRules>,
    rules_version: u64,
    cache_version: u64,
}

/// 可以读的一张画面。
pub(super) struct Shot {
    pub image: PixelImage,
    pub scope: ScreenScope,
    pub display_id: Option<u32>,
    pub captured_at: Timestamp,
    pub reused: bool,
}

pub(super) fn blocked(reason: &str) -> LiveContextError {
    LiveContextError::Blocked(reason.to_owned())
}

impl LiveContext {
    /// 整次读取的判定：被排除的应用在前台、正在输入密码时拒绝。
    pub(super) async fn begin(&self) -> Result<ReadContext, LiveContextError> {
        let app = self.target.current();
        let read = {
            let state = self.state();
            ReadContext {
                app,
                rules: state.rules.clone(),
                rules_version: state.rules_version,
                cache_version: state.cache_version,
            }
        };
        let secure_input = self.secure_input().await;
        match read.rules.apps.skip_reason(read.app.as_ref(), secure_input, false) {
            Some(reason) => Err(blocked(reason.as_str())),
            None => Ok(read),
        }
    }

    /// 没有屏幕录制权限时窗口标题也读不到，浏览器窗口会被判定不了的规则拦下：先说清楚是缺权限。
    pub(super) async fn begin_screen(&self) -> Result<ReadContext, LiveContextError> {
        let read = self.begin().await?;
        if self.sources.permissions.status(Permission::ScreenRecording).allows() {
            Ok(read)
        } else {
            Err(LiveContextError::ScreenRecordingDenied)
        }
    }

    pub(super) async fn secure_input(&self) -> SecureInput {
        let detector = self.sources.secure_input.clone();
        self.checks.call(CHECK_LIMIT, move || detector.secure_input()).await.unwrap_or(SecureInput::Unknown)
    }

    /// 读到一半规则换了：已经读到的是按旧规则判定的，不能用。
    pub(super) fn ensure_current(&self, read: &ReadContext) -> Result<(), LiveContextError> {
        if self.state().rules_version == read.rules_version {
            Ok(())
        } else {
            Err(LiveContextError::unavailable("interrupted"))
        }
    }

    /// 把读到的留在内存里，除非这期间清空过。
    pub(super) fn remember(&self, read: &ReadContext, store: impl FnOnce(&mut State)) {
        let mut state = self.state();
        if state.cache_version == read.cache_version {
            store(&mut state);
        }
    }

    /// 屏幕上的窗口，辅助功能里注明的无痕窗口也认了出来。读不到清单就无从确认屏幕上没有需要排除的窗口。
    async fn window_list(&self, rules: &ExclusionRules) -> Result<WindowListSnapshot, LiveContextError> {
        self.list_windows(rules).await.map_err(|_| blocked(SkipReason::PolicyUnavailable.as_str()))
    }

    pub(super) async fn list_windows(&self, rules: &ExclusionRules) -> Result<WindowListSnapshot, WindowListError> {
        let windows = self.sources.windows.clone();
        let list = self.checks.call(CHECK_LIMIT, move || windows.snapshot()).await;
        let mut list = list.unwrap_or(Err(WindowListError::Unavailable))?;
        self.private_windows.reveal(&mut list, &rules.windows).await;
        Ok(list)
    }

    /// 前台应用最靠前的窗口。它被排除时报错；没有可以单独读的窗口时为 `None`。
    pub(super) async fn front_window(&self, read: &ReadContext) -> Result<Option<WindowInfo>, LiveContextError> {
        let Some(app) = &read.app else { return Ok(None) };
        let list = self.window_list(&read.rules).await?;
        // 最后一个参数只影响要涂黑的范围，与哪个窗口是焦点无关。
        let inventory =
            WindowInventory::build(&list, Some(app.pid), &WindowFilter::default(), &read.rules.windows, false);
        if inventory.frontmost_window_excluded {
            return Err(blocked(EXCLUDED_WINDOW));
        }
        Ok(inventory.focused_window().cloned())
    }

    /// 单独截一个窗口。截到的画面里没有别的窗口，不需要涂黑，但用之前要经 [`Self::is_still_allowed`] 确认。
    /// 没截成时为 `None`，调用方改读整屏。
    pub(super) async fn capture_window(
        &self,
        window: &WindowInfo,
        max_height: u32,
    ) -> Result<Option<PixelImage>, LiveContextError> {
        match self.sources.screen.capture_window(window.window_id, max_height).await {
            Ok(image) => Ok(image),
            Err(ScreenCaptureError::PermissionDenied) => Err(LiveContextError::ScreenRecordingDenied),
            Err(error) => {
                tracing::warn!(%error, "the front window could not be captured; reading the display instead");
                Ok(None)
            }
        }
    }

    /// 截图与读控件树要几十到几百毫秒，这期间窗口可能换了内容，标题随之改变（网页跳转后命中标题规则）：
    /// 按最新的标题再判定一次。窗口已经不在了就无从确认，返回 `false`，调用方丢掉读到的、改读整屏。
    pub(super) async fn is_still_allowed(
        &self,
        read: &ReadContext,
        window: &WindowInfo,
    ) -> Result<bool, LiveContextError> {
        let list = self.window_list(&read.rules).await?;
        let Some(current) = list.windows.iter().find(|current| current.window_id == window.window_id) else {
            return Ok(false);
        };
        match read.rules.windows.decide(current) {
            WindowDecision::Allowed => Ok(true),
            WindowDecision::Excluded(_) => Err(blocked(EXCLUDED_WINDOW)),
        }
    }

    /// 用户正在操作的那块显示器，被排除的窗口已经涂黑。
    ///
    /// 现截的不会比识别文字需要的更小，调用方再缩到 `max_height`：它会留下来，接着可能就用来识别。
    pub(super) async fn capture_display(
        &self,
        read: &ReadContext,
        max_age: Duration,
        max_height: u32,
    ) -> Result<Shot, LiveContextError> {
        let pid = read.app.as_ref().map(|app| app.pid);
        let now = self.sources.clock.now();
        if let Some(latest) = &self.state().latest
            && latest.pid == pid
            && is_within(now, latest.captured_at, max_age)
        {
            let (image, captured_at) = (latest.image.clone(), latest.captured_at);
            let display_id = Some(latest.display_id);
            return Ok(Shot { image, scope: ScreenScope::Desktop, display_id, captured_at, reused: true });
        }

        let screen = &self.sources.screen;
        let rules = &read.rules;
        let before = self.window_list(rules).await?;
        let removed_by_system = screen.removes_excluded_apps();
        let pass =
            WindowExclusionPass::begin(&before, pid, WindowFilter::default(), rules.windows.clone(), removed_by_system);
        let request = pass.capture_request(max_height.max(TEXT_IMAGE_HEIGHT));
        let captured = screen.capture_displays(request).await.map_err(|error| match error {
            ScreenCaptureError::PermissionDenied => LiveContextError::ScreenRecordingDenied,
            ScreenCaptureError::NoDisplay => LiveContextError::unavailable("no display"),
            ScreenCaptureError::Failed(_) => LiveContextError::unavailable("capture failed"),
        })?;
        let after = self.window_list(rules).await?;
        let focus = captured.focus_display_id;
        let mut redacted = compute(move || pass.redact(captured, &after)).await?;
        // 有任何一块屏幕涂不了就整次放弃：不拿另一块屏幕的画面顶替用户正在看的那块。
        if redacted.discarded > 0 {
            tracing::error!("a live capture was discarded: excluded windows could not be masked");
            return Err(LiveContextError::unavailable("redaction"));
        }
        let chosen = redacted.displays.iter().position(|display| Some(display.display_id) == focus).unwrap_or(0);
        if redacted.displays.is_empty() {
            return Err(LiveContextError::unavailable("no display"));
        }
        let RedactedDisplay { display_id, image, .. } = redacted.displays.swap_remove(chosen);
        self.remember(read, |state| self.keep_latest(state, image.clone(), pid, display_id, now));
        Ok(Shot { image, scope: ScreenScope::Desktop, display_id: Some(display_id), captured_at: now, reused: false })
    }
}
