//! 把用户正在看的内容读成一份可以离开这台设备的上下文：前台应用与窗口、选中的文字、窗口里的文字、最近几分钟的变化，与当前窗口的截图。
//!
//! 每一段文字都逐行检查过（凭据替换、L4 的行换成说明），截图在这里涂黑或整张不发。
//! 交给 Agent 的实时上下文只从这里来：随问题一起发的（助手面板），与它自己来读的（设备操控，ADR-0031）。

use std::fmt::Write as _;
use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub;
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use jiff::tz::TimeZone;

use crate::clock::Clock;
use crate::perception::live::{
    FocusSnapshot, LiveContext, LiveContextError, RecentTextSource, RecentTextState, ScreenImage, ScreenScope,
};
use crate::platform::TextRecognizer;
use crate::seal::egress::{EgressContext, EgressGate, screen_image};
use crate::wire::{from_timestamp, timestamp};

/// 后台采集在这么久之内截到过同一个应用的画面时直接用它，不再现截。
pub(crate) const SCREEN_MAX_AGE: Duration = Duration::from_secs(2);
const SCREENSHOT_MAX_HEIGHT: u32 = 1080;

/// 助手用到的读屏能力（[`crate::perception::live`]）。被隐私策略拦下时，焦点是空的，读屏返回 `Blocked`。
pub trait LiveScreen: Send + Sync + 'static {
    fn focus(&self) -> BoxFuture<'_, FocusSnapshot>;
    /// 面板打开之前读一次：控件树看不到选区时，允许经目标应用的"复制"读到它。
    fn focus_for_opening(&self) -> BoxFuture<'_, FocusSnapshot>;
    fn screen(
        &self,
        scope: ScreenScope,
        max_age: Duration,
        max_height: u32,
    ) -> BoxFuture<'_, Result<ScreenImage, LiveContextError>>;
    fn screen_text(&self, scope: ScreenScope, max_age: Duration) -> BoxFuture<'_, Result<String, LiveContextError>>;
    fn recent_states(&self) -> BoxFuture<'_, Vec<RecentTextState>>;
}

impl LiveScreen for LiveContext {
    fn focus(&self) -> BoxFuture<'_, FocusSnapshot> {
        self.focus().boxed()
    }
    fn focus_for_opening(&self) -> BoxFuture<'_, FocusSnapshot> {
        self.focus_for_opening().boxed()
    }
    fn screen(
        &self,
        scope: ScreenScope,
        max_age: Duration,
        max_height: u32,
    ) -> BoxFuture<'_, Result<ScreenImage, LiveContextError>> {
        self.screen(scope, max_age, max_height).boxed()
    }
    fn screen_text(&self, scope: ScreenScope, max_age: Duration) -> BoxFuture<'_, Result<String, LiveContextError>> {
        self.screen_text(scope, max_age).boxed()
    }
    fn recent_states(&self) -> BoxFuture<'_, Vec<RecentTextState>> {
        self.recent_states().boxed()
    }
}

/// 读屏幕并检查。
#[derive(Clone)]
pub struct ScreenReader {
    pub live: Arc<dyn LiveScreen>,
    pub gate: EgressGate,
    /// 截图离开设备之前要识别上面的文字，才知道该涂黑哪里。
    pub recognizer: Arc<dyn TextRecognizer>,
    pub clock: Arc<dyn Clock>,
}

pub(crate) fn egress_context(focus: &FocusSnapshot) -> EgressContext<'_> {
    EgressContext {
        app_name: focus.app_name.as_deref(),
        app_id: focus.app_id.as_deref(),
        window_title: focus.window_title.as_deref(),
    }
}

pub(crate) fn has_selection(focus: &FocusSnapshot) -> bool {
    focus.selected_text.as_ref().is_some_and(|text| !text.is_empty())
}

impl ScreenReader {
    /// 当前屏幕的上下文。任何一项读不到都只是缺这一项。
    ///
    /// `handed_over`：助手面板打开时交接过来的焦点（带着经复制读到的选区），代替现在的焦点。
    pub async fn context(&self, handed_over: Option<&FocusSnapshot>) -> hub::ScreenContext {
        let mut context = self.empty_context();
        let (text, current) =
            tokio::join!(self.live.screen_text(ScreenScope::FocusedWindow, SCREEN_MAX_AGE), self.live.focus());
        context.focus = Some(self.focus_message(handed_over.unwrap_or(&current))).into();
        match text {
            // 按现在的前台应用检查：屏幕文字是它的，交接过来的焦点可能是之前的另一个应用。
            Ok(text) if !text.is_empty() => {
                context.screen_text = Some(self.gate.screened(&text, &egress_context(&current)));
            }
            Err(LiveContextError::Blocked(reason)) => context.blocked_reason = Some(reason),
            _ => {}
        }
        context.recent_states = self.live.recent_states().await.iter().map(|state| self.recent_state(state)).collect();
        context
    }

    fn empty_context(&self) -> hub::ScreenContext {
        hub::ScreenContext {
            capture_time: Some(timestamp(self.clock.now())).into(),
            time_zone: jiff::tz::TimeZone::system().iana_name().unwrap_or("UTC").to_owned(),
            l4_rules_version: self.gate.rules_version().to_owned(),
            ..Default::default()
        }
    }

    fn focus_message(&self, focus: &FocusSnapshot) -> hub::AssistantFocus {
        let context = egress_context(focus);
        let screened = |text: &Option<String>| text.as_deref().map(|text| self.gate.screened(text, &context));
        hub::AssistantFocus {
            app_name: focus.app_name.clone(),
            bundle_id: focus.app_id.clone(),
            window_title: screened(&focus.window_title),
            selected_text: screened(&focus.selected_text),
            selection_is_copied: focus.selection_is_copied,
            accessibility_granted: focus.accessibility_granted,
            capture_time: Some(timestamp(focus.captured_at)).into(),
            ..Default::default()
        }
    }

    fn recent_state(&self, state: &RecentTextState) -> hub::AssistantRecentState {
        // 来自别的应用：按它自己的应用名与标题检查，不套用当前的前台应用。
        let context = EgressContext {
            app_name: state.app_name.as_deref(),
            app_id: None,
            window_title: state.window_title.as_deref(),
        };
        hub::AssistantRecentState {
            first_seen: Some(timestamp(state.first_seen)).into(),
            last_seen: Some(timestamp(state.last_seen)).into(),
            app_name: state.app_name.clone(),
            window_title: state.window_title.as_deref().map(|title| self.gate.screened(title, &context)),
            text: self.gate.screened(&state.text, &context),
            source: match state.source {
                RecentTextSource::Ocr => "ocr",
                RecentTextSource::Accessibility => "accessibility",
            }
            .to_owned(),
            ..Default::default()
        }
    }

    /// 一张当前窗口的截图，凭据与 L4 的行已经涂黑。
    pub async fn screenshot(&self) -> Result<Bytes, NoScreenshot> {
        let image = self.live.screen(ScreenScope::FocusedWindow, SCREEN_MAX_AGE, SCREENSHOT_MAX_HEIGHT).await.map_err(
            |error| match error {
                LiveContextError::Blocked(_) => NoScreenshot::Blocked,
                LiveContextError::ScreenRecordingDenied => NoScreenshot::ScreenRecordingDenied,
                LiveContextError::Unavailable(_) => NoScreenshot::Unavailable,
            },
        )?;
        // 截的那一刻前台可能正在换，图上是哪一个说不准：截图时的与现在的都查。
        let focus = self.live.focus().await;
        let apps = [image.app_id.as_deref(), focus.app_id.as_deref()];
        screen_image(&self.gate, image.jpeg, &*self.recognizer, &apps).await.ok_or(NoScreenshot::Withheld)
    }
}

/// 没有截图的原因。写成给模型看的一句英文。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum NoScreenshot {
    #[error("their privacy settings block it right now")]
    Blocked,
    #[error("Amai has no permission to record the screen")]
    ScreenRecordingDenied,
    #[error("the window could not be captured")]
    Unavailable,
    #[error("it shows something that must not leave this device")]
    Withheld,
}

/// 上下文写成给模型看的样子，随问题一起发给 Agent。标签用英文，内容保持原样；每一段都有上限。
///
/// `device`：这台设备在 Amai 里的名称。Agent 要操作用户面前的这台设备时用它。
pub fn prompt_text(context: &hub::ScreenContext, device: Option<&str>) -> String {
    let zone = TimeZone::get(&context.time_zone).unwrap_or(TimeZone::UTC);
    let format = |time: Option<&_>, format: &str| {
        let time = time.and_then(from_timestamp).unwrap_or(jiff::Timestamp::UNIX_EPOCH);
        time.to_zoned(zone.clone()).strftime(format).to_string()
    };
    let mut out =
        format!("Time: {}, {}", format(context.capture_time.as_option(), "%Y-%m-%d %H:%M (%a)"), context.time_zone);
    if let Some(device) = device {
        let _ = write!(out, "\nDevice: {device}");
    }
    let focus = context.focus.as_option();
    if let Some(app) = focus.and_then(|focus| focus.app_name.as_deref()) {
        let _ = write!(out, "\nActive app: {app}");
        if let Some(title) = focus.and_then(|focus| focus.window_title.as_deref()) {
            let _ = write!(out, " — window \"{title}\"");
        }
    }
    if let Some(reason) = &context.blocked_reason {
        let _ = write!(out, "\nScreen: not read; the user's privacy settings block it right now ({reason}).");
    }
    if let Some(selection) = focus.and_then(|focus| focus.selected_text.as_deref()).filter(|text| !text.is_empty()) {
        let _ = write!(
            out,
            "\n\nSelected text, probably what the message is about:\n\"\"\"\n{}\n\"\"\"",
            clipped(selection, 4000)
        );
    }
    if let Some(text) = context.screen_text.as_deref().filter(|text| !text.is_empty()) {
        let _ = write!(out, "\n\nText in the front window (OCR, may contain errors):\n{}", clipped(text, 3000));
    }
    if !context.recent_states.is_empty() {
        out.push_str("\n\nRecent screens, oldest first:");
        for state in &context.recent_states[context.recent_states.len().saturating_sub(4)..] {
            let time = format(state.last_seen.as_option(), "%H:%M");
            let _ = write!(out, "\n- {time} {}", state.app_name.as_deref().unwrap_or("Unknown app"));
            if let Some(title) = &state.window_title {
                let _ = write!(out, " — \"{title}\"");
            }
            let _ = write!(out, ":\n  {}", clipped(&state.text, 500).replace('\n', " ⏎ "));
        }
    }
    out
}

fn clipped(text: &str, limit: usize) -> std::borrow::Cow<'_, str> {
    match text.char_indices().nth(limit) {
        Some((end, _)) => format!("{}…", &text[..end]).into(),
        None => text.into(),
    }
}

/// 假的屏幕，用到读屏的各处测试也用。
#[cfg(test)]
pub(crate) mod testing {
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::*;
    use crate::capture::{OcrLine, OcrResult};
    use crate::clock::ManualClock;
    use crate::image::PixelImage;
    use crate::platform::RecognizeError;

    pub struct FakeLive {
        pub focus: Mutex<FocusSnapshot>,
        pub opening: Mutex<FocusSnapshot>,
        pub text: Mutex<Result<String, LiveContextError>>,
        pub screen: Mutex<Result<ScreenImage, LiveContextError>>,
        pub recent: Vec<RecentTextState>,
        pub focus_reads: AtomicUsize,
    }

    impl LiveScreen for FakeLive {
        fn focus(&self) -> BoxFuture<'_, FocusSnapshot> {
            self.focus_reads.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { self.focus.lock().unwrap().clone() })
        }
        fn focus_for_opening(&self) -> BoxFuture<'_, FocusSnapshot> {
            Box::pin(async { self.opening.lock().unwrap().clone() })
        }
        fn screen(
            &self,
            scope: ScreenScope,
            _: Duration,
            max_height: u32,
        ) -> BoxFuture<'_, Result<ScreenImage, LiveContextError>> {
            assert_eq!((scope, max_height), (ScreenScope::FocusedWindow, 1080));
            Box::pin(async { self.screen.lock().unwrap().clone() })
        }
        fn screen_text(&self, _: ScreenScope, _: Duration) -> BoxFuture<'_, Result<String, LiveContextError>> {
            Box::pin(async { self.text.lock().unwrap().clone() })
        }
        fn recent_states(&self) -> BoxFuture<'_, Vec<RecentTextState>> {
            Box::pin(async { self.recent.clone() })
        }
    }

    /// 截图上的文字：交给它什么就认出什么。
    #[derive(Default)]
    pub struct FakeRecognizer(pub Mutex<Vec<OcrLine>>);

    impl TextRecognizer for FakeRecognizer {
        fn recognize(&self, _: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
            Box::pin(async { Ok(OcrResult { lines: self.0.lock().unwrap().clone() }) })
        }
    }

    /// 一张可以解码的小截图。
    pub fn screenshot() -> Bytes {
        let mut jpeg = Vec::new();
        let image = PixelImage::filled(32, 32, [255, 255, 255]);
        jpeg_encoder::Encoder::new(&mut jpeg, 90).encode(image.bytes(), 32, 32, jpeg_encoder::ColorType::Bgra).unwrap();
        jpeg.into()
    }

    pub const PASSWORD_MANAGER: &str = "com.1password.1password";

    pub fn at() -> jiff::Timestamp {
        "2026-12-27T01:00:00Z".parse().unwrap()
    }

    pub fn focus(app: &str, title: &str, selection: Option<&str>) -> FocusSnapshot {
        FocusSnapshot {
            app_name: Some(app.to_owned()),
            app_id: Some(format!("com.example.{}", app.to_lowercase())),
            pid: Some(1),
            window_title: Some(title.to_owned()),
            selected_text: selection.map(str::to_owned),
            selection_is_copied: false,
            accessibility_granted: true,
            captured_at: at(),
        }
    }

    pub fn copied(app: &str, selection: &str) -> FocusSnapshot {
        FocusSnapshot { selection_is_copied: true, ..focus(app, "Chat", Some(selection)) }
    }

    impl FakeLive {
        pub fn new(recent: Vec<RecentTextState>) -> Self {
            Self {
                focus: Mutex::new(focus("Notes", "Plan", None)),
                opening: Mutex::new(focus("Notes", "Plan", None)),
                text: Mutex::new(Ok("Quarterly plan\nfinish the sync".into())),
                screen: Mutex::new(Ok(ScreenImage {
                    jpeg: screenshot(),
                    app_id: Some("com.example.notes".into()),
                    fingerprint: 0,
                    scope: ScreenScope::FocusedWindow,
                    display_id: None,
                    captured_at: at(),
                    reused_background_frame: false,
                })),
                recent,
                focus_reads: AtomicUsize::new(0),
            }
        }
    }

    pub fn reader(live: Arc<FakeLive>, recognizer: Arc<FakeRecognizer>) -> ScreenReader {
        ScreenReader { live, gate: EgressGate::default(), recognizer, clock: Arc::new(ManualClock::new(at())) }
    }
}

#[cfg(test)]
mod tests {
    use super::testing::*;
    use super::*;
    use crate::capture::OcrLine;
    use crate::geometry::UnitRect;
    use crate::rules::L4_RULES_VERSION;
    use crate::seal::egress::WITHHELD_LINE;

    struct Fixture {
        recognizer: Arc<FakeRecognizer>,
        live: Arc<FakeLive>,
        reader: ScreenReader,
    }

    fn fixture_with(recent: Vec<RecentTextState>) -> Fixture {
        let live = Arc::new(FakeLive::new(recent));
        let recognizer = Arc::new(FakeRecognizer::default());
        Fixture { reader: reader(live.clone(), recognizer.clone()), recognizer, live }
    }

    fn fixture() -> Fixture {
        fixture_with(Vec::new())
    }

    fn state(app: &str, title: &str, text: &str) -> RecentTextState {
        RecentTextState {
            first_seen: at(),
            last_seen: at(),
            app_name: Some(app.into()),
            window_title: Some(title.into()),
            text: text.into(),
            source: RecentTextSource::Accessibility,
        }
    }

    #[tokio::test]
    async fn everything_read_from_the_screen_is_checked_before_it_leaves() {
        let fixture = fixture_with(vec![state("Terminal", "password: hunter2", "ls\n密码：hunter2")]);
        *fixture.live.focus.lock().unwrap() = focus("Notes", "密码：hunter2", Some("verification code 482913"));
        *fixture.live.text.lock().unwrap() = Ok("deploy notes\n密码：hunter2".into());
        let context = fixture.reader.context(None).await;
        assert_eq!(context.screen_text.as_deref(), Some(&*format!("deploy notes\n{WITHHELD_LINE}")));
        let focus = context.focus.as_option().unwrap();
        assert_eq!(focus.app_name.as_deref(), Some("Notes"));
        assert_eq!(focus.window_title.as_deref(), Some(WITHHELD_LINE));
        assert_eq!(focus.selected_text.as_deref(), Some(WITHHELD_LINE));
        assert_eq!(context.recent_states[0].text, format!("ls\n{WITHHELD_LINE}"));
        assert_eq!(context.recent_states[0].window_title.as_deref(), Some(WITHHELD_LINE));
        assert_eq!(context.recent_states[0].source, "accessibility");
        assert_eq!(context.l4_rules_version, L4_RULES_VERSION);
        assert!(!context.time_zone.is_empty());
        let prompt = prompt_text(&context, Some("Mac"));
        assert!(!prompt.contains("hunter2") && !prompt.contains("482913"), "{prompt}");
    }

    /// 交接过来的焦点来自之前的应用；屏幕文字是现在这个应用的，要按现在的检查。
    #[tokio::test]
    async fn screen_text_is_checked_against_the_app_it_came_from() {
        let fixture = fixture();
        let vault = FocusSnapshot { app_id: Some(PASSWORD_MANAGER.into()), ..focus("1Password", "Vault", None) };
        *fixture.live.focus.lock().unwrap() = vault;
        *fixture.live.text.lock().unwrap() = Ok("GitHub\nuser octocat".into());
        let context = fixture.reader.context(Some(&copied("Chat", "hello"))).await;
        assert_eq!(context.focus.as_option().unwrap().selected_text.as_deref(), Some("hello"));
        assert_eq!(context.screen_text.as_deref(), Some(WITHHELD_LINE));
    }

    /// 截图与读焦点之间换了应用：哪一边是密码管理器都不发。
    #[tokio::test]
    async fn a_screenshot_is_withheld_when_a_password_manager_was_in_front_before_or_after() {
        for (at_capture, afterwards) in
            [(PASSWORD_MANAGER, "com.example.notes"), ("com.example.notes", PASSWORD_MANAGER)]
        {
            let fixture = fixture();
            fixture.live.screen.lock().unwrap().as_mut().unwrap().app_id = Some(at_capture.into());
            fixture.live.focus.lock().unwrap().app_id = Some(afterwards.into());
            assert_eq!(fixture.reader.screenshot().await, Err(NoScreenshot::Withheld), "{at_capture}");
        }
    }

    #[tokio::test]
    async fn a_blocked_screen_is_reported_and_not_sent() {
        let fixture = fixture();
        *fixture.live.text.lock().unwrap() = Err(LiveContextError::Blocked("excludedApp".into()));
        let context = fixture.reader.context(None).await;
        assert_eq!(context.screen_text, None);
        assert_eq!(context.blocked_reason.as_deref(), Some("excludedApp"));
        let blocked = "Screen: not read; the user's privacy settings block it right now (excludedApp).";
        assert!(prompt_text(&context, None).contains(blocked));
        let cases = [
            (LiveContextError::Blocked("excludedApp".into()), NoScreenshot::Blocked),
            (LiveContextError::ScreenRecordingDenied, NoScreenshot::ScreenRecordingDenied),
            (LiveContextError::Unavailable("x".into()), NoScreenshot::Unavailable),
        ];
        for (error, expected) in cases {
            *fixture.live.screen.lock().unwrap() = Err(error);
            assert_eq!(fixture.reader.screenshot().await, Err(expected));
        }
    }

    #[tokio::test]
    async fn a_secret_on_the_screenshot_is_blacked_out_or_the_screenshot_is_withheld() {
        let fixture = fixture();
        // 没有要遮的就是原来的那份。
        assert_eq!(fixture.reader.screenshot().await, Ok(screenshot()));
        let secret = |bounds| OcrLine { text: "密码：hunter2".into(), confidence: Some(0.9), bounds };
        *fixture.recognizer.0.lock().unwrap() = vec![secret(Some(UnitRect::new(0.0, 0.0, 1.0, 0.5)))];
        let masked = fixture.reader.screenshot().await.unwrap();
        assert_ne!(masked, screenshot());
        // 不知道它在哪里，整张都不发。
        *fixture.recognizer.0.lock().unwrap() = vec![secret(None)];
        assert_eq!(fixture.reader.screenshot().await, Err(NoScreenshot::Withheld));
    }

    /// 与 Swift 版逐字相同：Agent 的提示词按它写。
    #[test]
    fn the_prompt_names_each_part_and_keeps_it_short() {
        let time = |seconds| Some(timestamp(at() + jiff::SignedDuration::from_secs(seconds))).into();
        let recent = |index: i64| hub::AssistantRecentState {
            last_seen: time(index * 60),
            app_name: (index != 1).then(|| "Mail".to_owned()),
            window_title: (index != 1).then(|| format!("Inbox {index}")),
            text: format!("line {index}\nsecond"),
            ..Default::default()
        };
        let context = hub::ScreenContext {
            capture_time: time(0),
            time_zone: "Asia/Tokyo".into(),
            focus: Some(hub::AssistantFocus {
                app_name: Some("Notes".into()),
                window_title: Some("Plan".into()),
                selected_text: Some("字".repeat(4001)),
                ..Default::default()
            })
            .into(),
            screen_text: Some("Quarterly plan".into()),
            recent_states: (0..5).map(recent).collect(),
            ..Default::default()
        };
        let expected = format!(
            "Time: 2026-12-27 10:00 (Sun), Asia/Tokyo\nDevice: Study Mac\nActive app: Notes — window \"Plan\"\n\n\
             Selected text, probably what the message is about:\n\"\"\"\n{}…\n\"\"\"\n\n\
             Text in the front window (OCR, may contain errors):\nQuarterly plan\n\n\
             Recent screens, oldest first:\n\
             - 10:01 Unknown app:\n  line 1 ⏎ second\n\
             - 10:02 Mail — \"Inbox 2\":\n  line 2 ⏎ second\n\
             - 10:03 Mail — \"Inbox 3\":\n  line 3 ⏎ second\n\
             - 10:04 Mail — \"Inbox 4\":\n  line 4 ⏎ second",
            "字".repeat(4000)
        );
        assert_eq!(prompt_text(&context, Some("Study Mac")), expected);
    }
}
