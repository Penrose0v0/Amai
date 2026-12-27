//! 用户的桌面：截图，以及依据截图的点击、滚动与键盘输入。
//!
//! 每次输入之前重新核对：画面和那张截图还一样、目标不是受保护的窗口、键盘在该在的地方。任何一条不满足、或者判断不了，
//! 都不做，并向 Agent 说明原因。一次只做一件（[`super::device`] 保证）。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub;
use amai_contract::hub::input_action::Input;
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use uuid::Uuid;

use super::apps;
use super::failure::{Failure, Reason};
use super::keys::{KeyStroke, TypingStep};
use super::ledger::{ScreenshotLedger, TakenScreenshot, front_window, is_same_stack, stack_at};
use super::scope::Scope;
use super::text::{require_plain, require_plain_typing};
use crate::geometry::Point;
use crate::node::screen_context::{ScreenReader, egress_context};
use crate::node::shell::Shell;
use crate::perception::live::{LiveContext, LiveContextError, ScreenScope};
use crate::perception::windows::{WindowDecision, WindowPrivacyPolicy, downscaled};
use crate::platform::{
    FrontmostApp, FrontmostAppSource, InputError, InputPoster, MouseButton, RawWindow, SecureInput,
    SecureInputDetector, SessionLock, WindowListError, WindowListSnapshot,
};
use crate::seal::egress::screen_image;
use crate::seal::pixels;

const SCREENSHOT_MAX_HEIGHT: u32 = 1080;
/// 视觉模型看到的图有上限，更大的会被服务端缩小，Agent 给出的坐标就对不上了：先缩到上限以内。
const MODEL_AREA: f64 = 1_150_000.0;
const MODEL_EDGE: f64 = 1568.0;
const JPEG_QUALITY: u8 = 80;

/// 屏幕上的窗口与现在生效的窗口规则。
pub(super) trait ScreenWindows: Send + Sync {
    fn windows(&self) -> BoxFuture<'_, Result<(WindowListSnapshot, Arc<WindowPrivacyPolicy>), WindowListError>>;
}

impl ScreenWindows for LiveContext {
    fn windows(&self) -> BoxFuture<'_, Result<(WindowListSnapshot, Arc<WindowPrivacyPolicy>), WindowListError>> {
        self.windows().boxed()
    }
}

pub(super) struct Desktop {
    pub reader: ScreenReader,
    pub windows: Arc<dyn ScreenWindows>,
    pub frontmost: Arc<dyn FrontmostAppSource>,
    pub secure_input: Arc<dyn SecureInputDetector>,
    pub session: Arc<dyn SessionLock>,
    pub input: Arc<dyn InputPoster>,
    pub shell: Arc<dyn Shell>,
    pub own_pid: u32,
    /// 输入之后等画面稳定下来再截图。
    pub settle: Duration,
    pub ledger: Mutex<ScreenshotLedger>,
}

/// 此刻的桌面，不含 Amai 自己的窗口（它们会让开，也不在截图里）。
struct View {
    list: WindowListSnapshot,
    privacy: Arc<WindowPrivacyPolicy>,
    front: Option<FrontmostApp>,
}

impl Desktop {
    // MARK: 截图

    /// 截取用户正在用的那块屏幕，涂黑凭据与 L4 的行，记下它的来历。
    pub async fn screenshot(&self) -> Result<hub::DeviceScreenshot, Failure> {
        self.check_unlocked().await?;
        let (list, _) = self.list_windows().await?;
        let live = &self.reader.live;
        // 画面要与刚才的窗口清单对得上：不用后台采集留下的。
        let image = live.screen(ScreenScope::Desktop, Duration::ZERO, SCREENSHOT_MAX_HEIGHT).await;
        let image = image.map_err(|error| match error {
            LiveContextError::Blocked(reason) => {
                Failure::blocked(format!("The screen cannot be read right now ({reason})."))
            }
            LiveContextError::ScreenRecordingDenied => {
                Failure::new(Reason::PermissionMissing, "Screen recording is not allowed for Amai.")
            }
            LiveContextError::Unavailable(_) => Failure::other("The screen could not be captured."),
        })?;
        let display = list.displays.iter().find(|display| Some(display.display_id) == image.display_id);
        let display =
            *display.ok_or_else(|| Failure::other("The displays changed while the screen was being captured."))?;
        // 截的那一刻前台可能正在换，图上是哪一个说不准：截图时的与现在的都查。
        let focus = live.focus().await;
        let apps = [image.app_id.as_deref(), focus.app_id.as_deref()];
        let screened = screen_image(&self.reader.gate, image.jpeg, &*self.reader.recognizer, &apps).await;
        let screened = screened.ok_or_else(|| Failure::blocked("What is on the screen is not shared."))?;
        let sized = blocking(move || fitted(screened, MODEL_AREA, MODEL_EDGE)).await?;
        let (jpeg, width, height) = sized.ok_or_else(|| Failure::other("The screenshot could not be encoded."))?;

        let id = Uuid::new_v4().to_string();
        self.ledger.lock().unwrap().add(TakenScreenshot {
            id: id.clone(),
            width,
            height,
            display,
            front_pid: focus.pid,
            windows: list.windows,
            taken_at: self.reader.clock.monotonic_nanos(),
        });
        let title = focus.window_title.as_deref().unwrap_or_default();
        Ok(hub::DeviceScreenshot {
            id,
            jpeg: jpeg.to_vec(),
            width: width.cast_signed(),
            height: height.cast_signed(),
            window_title: self.reader.gate.screened(title, &egress_context(&focus)),
            app_name: focus.app_name.unwrap_or_default(),
            ..Default::default()
        })
    }

    // MARK: 输入

    /// 做一次输入，交回之后的画面。画面读不到时（隐私规则、权限）图与标识为空：输入已经做了，不能报成没做。
    pub async fn perform(&self, action: &hub::InputAction, scope: &Scope) -> Result<hub::DeviceScreenshot, Failure> {
        self.check_unlocked().await?;
        let now = self.reader.clock.monotonic_nanos();
        let screenshot = self.ledger.lock().unwrap().find(&action.screenshot_id, now);
        let screenshot = screenshot.ok_or_else(|| Failure::stale("That screenshot is unknown or too old."))?;
        match &action.input {
            Some(Input::Click(click)) => {
                let at = self.place(click.x, click.y, &screenshot, false).await?;
                let button = match click.button.as_known() {
                    Some(hub::PointerButton::Right) => MouseButton::Right,
                    _ => MouseButton::Left,
                };
                let count = click.count.clamp(1, 3).unsigned_abs();
                self.on_screen(scope, move |input| input.click(at, button, count)).await?;
            }
            Some(Input::Scroll(scroll)) => {
                let at = self.place(scroll.x, scroll.y, &screenshot, true).await?;
                let (right, down) = (scroll.delta_x, scroll.delta_y);
                self.on_screen(scope, move |input| input.scroll(at, right, down)).await?;
            }
            Some(Input::Type(typing)) => {
                require_plain_typing(&typing.text)?;
                let steps = TypingStep::steps(&typing.text);
                let pid = self.keyboard_target(&screenshot).await?;
                let (frontmost, secure_input) = (self.frontmost.clone(), self.secure_input.clone());
                let cancel = scope.cancel.clone();
                let may_continue = move || {
                    !cancel.is_cancelled()
                        && frontmost.frontmost_app().is_some_and(|front| front.pid == pid)
                        && secure_input_now(&*secure_input) == SecureInput::Inactive
                };
                self.at_keyboard(scope, move |input| input.type_text(pid, &steps, &may_continue)).await?;
            }
            Some(Input::Key(key)) => {
                require_plain(&key.keys)?;
                let stroke = KeyStroke::parse(&key.keys).ok_or_else(|| {
                    Failure::other("Those keys are not understood. Examples: return, cmd+s, shift+tab, down.")
                })?;
                let pid = self.keyboard_target(&screenshot).await?;
                self.at_keyboard(scope, move |input| input.press(pid, &stroke)).await?;
            }
            None => {
                let message = "This version of Amai does not know that kind of input.";
                return Err(Failure::new(Reason::Unsupported, message));
            }
        }
        tokio::time::sleep(self.settle).await;
        Ok(self.screenshot().await.unwrap_or_default())
    }

    /// 自己的窗口让开之后做一次鼠标动作，再回来。让不开就不做：批准的按钮在那里。
    async fn on_screen(
        &self,
        scope: &Scope,
        act: impl FnOnce(&dyn InputPoster) -> Result<(), InputError> + Send + 'static,
    ) -> Result<(), Failure> {
        let (shell, input) = (self.shell.clone(), self.input.clone());
        let acted = scope.finish(async move {
            if !shell.set_mouse_transparent(true).await {
                // 可能只让开了一部分。
                shell.set_mouse_transparent(false).await;
                return Err(Failure::blocked("Amai's own windows could not be moved out of the way."));
            }
            let acted = blocking(move || act(&*input)).await;
            shell.set_mouse_transparent(false).await;
            acted?.map_err(refusal)
        });
        acted.await.unwrap_or_else(|| Err(refusal(InputError::Failed)))
    }

    async fn at_keyboard(
        &self,
        scope: &Scope,
        act: impl FnOnce(&dyn InputPoster) -> Result<(), InputError> + Send + 'static,
    ) -> Result<(), Failure> {
        let input = self.input.clone();
        let acted = scope.finish(async move { blocking(move || act(&*input)).await?.map_err(refusal) });
        acted.await.unwrap_or_else(|| Err(refusal(InputError::Failed)))
    }

    /// 截图上的一个位置现在在屏幕的哪里。画面变了、目标受保护时不给。
    async fn place(&self, x: i32, y: i32, screenshot: &TakenScreenshot, scrolling: bool) -> Result<Point, Failure> {
        let point = screenshot.point(x, y);
        let point = point.ok_or_else(|| Failure::other("The position is outside the screenshot."))?;
        let view = self.look().await?;
        if !view.list.displays.contains(&screenshot.display) {
            return Err(Failure::stale("The displays have changed."));
        }
        let stack = stack_at(point, &view.list.windows);
        let target = stack.first().copied();
        self.check_allowed(&view, target)?;
        // 滚动不会让终端执行什么；点击可以（菜单里的"粘贴"）。菜单栏查不到所属应用，它是前台应用的。
        let front = view.front.as_ref().and_then(|front| front.app_id.as_deref());
        let owner = target.map(|target| if target.is_owner_known { target.app_id.as_deref() } else { front });
        if !scrolling && owner.is_some_and(apps::runs_commands) {
            return Err(runs_commands());
        }
        if !is_same_stack(&stack, &stack_at(point, &screenshot.windows)) {
            return Err(Failure::stale("A different window is at that position now."));
        }
        Ok(point)
    }

    /// 键盘输入会到哪个应用。它必须是截图里前台的那个，窗口也还是那一个；Amai 的面板先把键盘交出来。
    async fn keyboard_target(&self, screenshot: &TakenScreenshot) -> Result<u32, Failure> {
        if !self.shell.yield_keyboard().await {
            return Err(Failure::blocked("Amai itself is in front. Click the window to type into first."));
        }
        let view = self.look().await?;
        let front = view.front.as_ref().ok_or_else(|| Failure::other("No application is in front."))?;
        if front.pid == self.own_pid {
            return Err(Failure::blocked("Amai itself is in front. Click the window to type into first."));
        }
        let target = front_window(front.pid, &view.list.windows);
        self.check_allowed(&view, target)?;
        let detector = self.secure_input.clone();
        match blocking(move || secure_input_now(&*detector)).await? {
            SecureInput::Inactive => {}
            SecureInput::Active => {
                return Err(Failure::blocked("A password field is active. Only the user can type there."));
            }
            SecureInput::Unknown => {
                let message = "Amai could not tell whether a password field is active, so nothing was entered.";
                return Err(Failure::blocked(message));
            }
        }
        if apps::runs_typed_commands(front.app_id.as_deref()) {
            return Err(runs_commands());
        }
        let id = |window: Option<&RawWindow>| window.map(|window| window.window_id);
        if Some(front.pid) != screenshot.front_pid || id(target) != id(front_window(front.pid, &screenshot.windows)) {
            return Err(Failure::stale("A different window has the keyboard now."));
        }
        Ok(front.pid)
    }

    // MARK: 核对

    pub async fn check_unlocked(&self) -> Result<(), Failure> {
        let session = self.session.clone();
        if blocking(move || session.is_locked()).await? {
            Err(Failure::blocked("The screen is locked."))
        } else {
            Ok(())
        }
    }

    async fn list_windows(&self) -> Result<(WindowListSnapshot, Arc<WindowPrivacyPolicy>), Failure> {
        let (mut list, privacy) = self.windows.windows().await.map_err(|error| match error {
            WindowListError::NoDisplay => Failure::other("The display is off."),
            WindowListError::Unavailable => Failure::other("The windows on the screen could not be listed."),
        })?;
        list.windows.retain(|window| window.pid != self.own_pid);
        Ok((list, privacy))
    }

    async fn look(&self) -> Result<View, Failure> {
        let (list, privacy) = self.list_windows().await?;
        let frontmost = self.frontmost.clone();
        let front = blocking(move || frontmost.frontmost_app()).await?;
        Ok(View { list, privacy, front })
    }

    /// 系统的安全对话框开着时，任何输入都不做：只有用户能回答它。被隐私规则排除的应用在前台、目标是被排除的窗口时也不做。
    fn check_allowed(&self, view: &View, target: Option<&RawWindow>) -> Result<(), Failure> {
        let is_dialog = |window: &RawWindow| window.alpha > 0.0 && apps::is_protected(window.app_id.as_deref());
        if view.list.windows.iter().any(is_dialog) {
            return Err(Failure::blocked("A system dialog is open that only the user can answer."));
        }
        if let Some(front) = view.front.as_ref().filter(|front| front.pid != self.own_pid)
            && view.privacy.decide_title(front.app_id.as_deref(), front.name.as_deref(), Some(""))
                != WindowDecision::Allowed
        {
            return Err(Failure::blocked("The application in front is excluded."));
        }
        // 菜单栏等系统界面查不到所属应用；普通窗口查不到时按排除处理。
        if let Some(target) = target
            && (target.is_owner_known || target.layer == 0)
            && view.privacy.decide(target) != WindowDecision::Allowed
        {
            return Err(Failure::blocked("The window at that position is excluded."));
        }
        Ok(())
    }
}

/// 会阻塞的系统调用。
pub(super) async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Result<T, Failure> {
    tokio::task::spawn_blocking(work).await.map_err(|_| Failure::other(""))
}

/// 刚换过焦点时常常一下子判断不了：稍等再看，仍然不行才算数。
fn secure_input_now(detector: &dyn SecureInputDetector) -> SecureInput {
    const RETRIES: u32 = 3;
    const PAUSE: Duration = Duration::from_millis(50);
    for _ in 0..RETRIES {
        match detector.secure_input() {
            SecureInput::Unknown => std::thread::sleep(PAUSE),
            known => return known,
        }
    }
    detector.secure_input()
}

fn runs_commands() -> Failure {
    Failure::blocked(
        "That window can run commands, so nothing is entered there. \
         Use run_command instead, so that the user can approve the command.",
    )
}

fn refusal(error: InputError) -> Failure {
    match error {
        InputError::NoSuchKey => Failure::other("There is no such key on the keyboard."),
        InputError::MorePrivileged => {
            Failure::blocked("That window runs as administrator, and the system does not let Amai use it.")
        }
        InputError::OwnWindow => {
            Failure::blocked("One of Amai's own windows may be at that position, and Amai is not operated this way.")
        }
        InputError::Elsewhere => {
            Failure::stale("The keyboard is in a system menu or panel now. Click the window to type into first.")
        }
        InputError::ModifierHeld => Failure::other("The user is holding a modifier key down. Try again in a moment."),
        InputError::Interrupted => Failure::other(
            "Typing stopped part way because the keyboard focus moved. Take a screenshot to see what was entered.",
        ),
        InputError::Failed => Failure::other("The system did not accept the input."),
    }
}

/// 缩到 `area`（像素数）与 `edge`（长边）以内；本来就在以内的原样返回。
fn fitted(jpeg: Bytes, area: f64, edge: f64) -> Option<(Bytes, u32, u32)> {
    let image = pixels::decode_jpeg(&jpeg)?;
    let (width, height) = (f64::from(image.width()), f64::from(image.height()));
    let ratio = (edge / width.max(height)).min((area / (width * height)).sqrt());
    if ratio >= 1.0 {
        return Some((jpeg, image.width(), image.height()));
    }
    let scaled = downscaled(&image, ((height * ratio) as u32).max(2)).ok()?;
    Some((pixels::encode_jpeg(&scaled, JPEG_QUALITY)?, scaled.width(), scaled.height()))
}

#[cfg(test)]
mod tests;
