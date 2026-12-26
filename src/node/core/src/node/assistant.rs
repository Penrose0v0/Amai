//! 助手面板在这台设备上的一半：读屏幕、过外发检查，带着它向 Hub 提问；以及面板的状态。
//!
//! 会话、检索、模型调用与对话记录都在 Hub。界面只说"要不要带上屏幕"：它看不到屏幕内容，也不能自己给出一份。
//! 交给 Hub 的每一段文字都逐行检查过（凭据替换、L4 的行换成说明），截图在这里涂黑或整张不发。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::{hub, node as pb};
use bytes::Bytes;
use connectrpc::ConnectError;
use futures::FutureExt;
use futures::future::BoxFuture;
use futures::stream::{BoxStream, StreamExt};
use tokio::sync::{Notify, watch};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use crate::clock::Clock;
use crate::perception::live::{
    FocusSnapshot, LiveContext, LiveContextError, RecentTextSource, RecentTextState, ScreenImage, ScreenScope,
};
use crate::platform::TextRecognizer;
use crate::seal::egress::{EgressContext, EgressGate, screen_image};
use crate::wire::timestamp;

/// 面板关上超过这么久，再打开时换成新的对话：隔了很久再问，多半是新的话题。
const IDLE_NEW_SESSION: Duration = Duration::from_secs(3 * 60);
/// 面板开着时看一次焦点的间隔。换了应用另有通知；同一个应用里换窗口、换标签页、换选区只能这样发现。
const FOCUS_INTERVAL: Duration = Duration::from_millis(1500);
/// 后台采集在这么久之内截到过同一个应用的画面时直接用它，不再现截。
const SCREEN_MAX_AGE: Duration = Duration::from_secs(2);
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

pub type AnswerStream = BoxStream<'static, Result<hub::AskResponse, ConnectError>>;

/// Hub 的 `AssistantService` 里要由 Node 调用的两个方法。
pub trait AssistantHub: Send + Sync + 'static {
    fn prepare_turn(
        &self,
        request: hub::PrepareTurnRequest,
    ) -> BoxFuture<'static, Result<hub::PrepareTurnResponse, ConnectError>>;
    /// 丢弃返回的流即断开连接，Hub 撤回这一轮。
    fn ask(&self, request: hub::AskRequest) -> BoxFuture<'static, Result<AnswerStream, ConnectError>>;
}

// MARK: 屏幕上下文

/// 读屏幕并检查，得到可以交给 Hub 的上下文。
#[derive(Clone)]
pub struct ScreenReader {
    pub live: Arc<dyn LiveScreen>,
    pub gate: EgressGate,
    /// 截图离开设备之前要识别上面的文字，才知道该涂黑哪里。
    pub recognizer: Arc<dyn TextRecognizer>,
    pub clock: Arc<dyn Clock>,
}

fn egress_context(focus: &FocusSnapshot) -> EgressContext<'_> {
    EgressContext {
        app_name: focus.app_name.as_deref(),
        app_id: focus.app_id.as_deref(),
        window_title: focus.window_title.as_deref(),
    }
}

fn has_selection(focus: &FocusSnapshot) -> bool {
    focus.selected_text.as_ref().is_some_and(|text| !text.is_empty())
}

impl ScreenReader {
    /// 当前屏幕的上下文。任何一项读不到都只是缺这一项。
    ///
    /// `handed_over`：面板打开时交接过来的焦点（带着经复制读到的选区），代替现在的焦点交给 Hub。
    async fn context(&self, handed_over: Option<&FocusSnapshot>) -> hub::ScreenContext {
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

    /// 不带屏幕，只带交接过来的焦点（翻译、润色：选中的文字）。
    fn focus_only(&self, focus: &FocusSnapshot) -> hub::ScreenContext {
        hub::ScreenContext { focus: Some(self.focus_message(focus)).into(), ..self.empty_context() }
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

    /// 一张当前窗口的截图。取不到或不能发时只给说明，由 Hub 按固定的文字告诉模型。
    async fn screenshot(&self) -> hub::ScreenAttachment {
        let attachment = |jpeg: Bytes, note: &str| hub::ScreenAttachment {
            jpeg: jpeg.to_vec(),
            note: note.to_owned(),
            scope: "focused_window".to_owned(),
            ..Default::default()
        };
        let withheld = |note: &str| attachment(Bytes::new(), note);
        let image = match self.live.screen(ScreenScope::FocusedWindow, SCREEN_MAX_AGE, SCREENSHOT_MAX_HEIGHT).await {
            Ok(image) => image,
            Err(LiveContextError::Blocked(_)) => return withheld("blocked"),
            Err(LiveContextError::ScreenRecordingDenied) => return withheld("screen recording denied"),
            Err(LiveContextError::Unavailable(_)) => return withheld("unavailable"),
        };
        // 截的那一刻前台可能正在换，图上是哪一个说不准：截图时的与现在的都查。
        let focus = self.live.focus().await;
        let apps = [image.app_id.as_deref(), focus.app_id.as_deref()];
        match screen_image(&self.gate, image.jpeg, &*self.recognizer, &apps).await {
            Some(jpeg) => attachment(jpeg, ""),
            None => withheld("withheld"),
        }
    }
}

// MARK: 面板

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PanelOptions {
    /// 失去焦点时不自动收起。
    pub pinned: bool,
    /// 每条消息都带上当前窗口的截图。用户打开它就是对截图的授权；默认关闭，保持最后一次的选择。
    pub attach_screen: bool,
}

pub struct Assistant {
    reader: ScreenReader,
    hub: Arc<dyn AssistantHub>,
    panel: watch::Sender<pb::PanelState>,
    turn: Mutex<TurnState>,
    /// 前台应用换了：不等下一次轮询。
    focus_changed: Notify,
}

#[derive(Default)]
struct TurnState {
    /// 最近一次读到的焦点，只用来判断变没变。
    focus: Option<FocusSnapshot>,
    /// 打开面板时读到的、只能经复制得到的选区：下一条消息用它，不重新读取（控件树看不到它）。
    handed_over: Option<HandedOver>,
    /// 最近一轮用的焦点与是否检索记忆。重新生成时沿用：否则经复制读到的选区会丢，翻译也会重新挂上记忆来源。
    last: Option<LastTurn>,
    closed_at: Option<Instant>,
    /// 正在生成的回答数。
    answering: usize,
    /// 第几次打开面板。
    opening: u64,
}

struct HandedOver {
    focus: FocusSnapshot,
    /// 打开面板后第一次准备的那个会话；换到别的会话时作废。
    session: Option<String>,
}

struct LastTurn {
    session: String,
    focus: Option<FocusSnapshot>,
    include_memory: bool,
}

impl TurnState {
    /// 交接过来的焦点，如果属于这个会话。
    fn handed_over_to(&mut self, session: &str) -> Option<FocusSnapshot> {
        let given = self.handed_over.as_mut()?;
        if given.session.get_or_insert_with(|| session.to_owned()) == session {
            return Some(given.focus.clone());
        }
        self.handed_over = None;
        None
    }
}

impl Assistant {
    pub fn new(reader: ScreenReader, hub: Arc<dyn AssistantHub>, options: PanelOptions) -> Arc<Self> {
        let panel =
            pb::PanelState { pinned: options.pinned, attach_screen: options.attach_screen, ..Default::default() };
        Arc::new(Self {
            reader,
            hub,
            panel: watch::Sender::new(panel),
            turn: Mutex::default(),
            focus_changed: Notify::new(),
        })
    }

    pub fn watch_panel(&self) -> watch::Receiver<pb::PanelState> {
        self.panel.subscribe()
    }

    /// 有回答正在生成：外壳不能在这时丢掉隐藏着的面板页面。
    pub fn is_answering(&self) -> bool {
        self.turn.lock().unwrap().answering > 0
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
        let start_new_session = {
            let mut turn = self.turn.lock().unwrap();
            let idle = turn.closed_at.take().is_some_and(|closed| closed.elapsed() >= IDLE_NEW_SESSION);
            // 回答还在生成时不换，免得把它停掉。
            let start = idle && turn.answering == 0;
            if start {
                turn.last = None;
            }
            // 上一次交接过来、没有用上的选区多半早已不是当前的选区。
            turn.handed_over = None;
            turn.opening += 1;
            start
        };
        let focus = self.reader.live.focus_for_opening().await;
        if focus.selection_is_copied && has_selection(&focus) {
            self.turn.lock().unwrap().handed_over = Some(HandedOver { focus: focus.clone(), session: None });
        }
        self.panel.send_modify(|panel| panel.start_new_session = start_new_session);
        self.show_focus(focus);
    }

    pub fn did_open(&self) {
        self.panel.send_modify(|panel| {
            panel.visible = true;
            panel.shown_count += 1;
        });
    }

    pub fn did_close(&self) {
        self.turn.lock().unwrap().closed_at = Some(Instant::now());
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
            let should_read = {
                let turn = self.turn.lock().unwrap();
                self.panel.borrow().visible && turn.answering == 0 && turn.handed_over.is_none()
            };
            if should_read {
                let focus = self.reader.live.focus().await;
                self.show_focus(focus);
            }
        }
    }

    fn show_focus(&self, focus: FocusSnapshot) {
        let changed = {
            let mut turn = self.turn.lock().unwrap();
            let parts = |focus: &FocusSnapshot| {
                let selection = focus.selected_text.clone().unwrap_or_default();
                (focus.app_id.clone(), focus.app_name.clone(), focus.window_title.clone(), selection)
            };
            let changed = turn.focus.as_ref().map(parts) != Some(parts(&focus));
            turn.focus = Some(focus.clone());
            changed
        };
        let title =
            focus.window_title.as_deref().map(|title| self.reader.gate.screened(title, &egress_context(&focus)));
        self.panel.send_if_modified(|panel| {
            let revision = panel.focus.as_option().map_or(0, |focus| focus.revision);
            let message = pb::PanelFocus {
                app_id: focus.app_id.clone().unwrap_or_default(),
                app_name: focus.app_name.clone().unwrap_or_default(),
                window_title: title.unwrap_or_default(),
                has_selection: has_selection(&focus),
                accessibility_missing: !focus.accessibility_granted,
                revision: revision + i64::from(changed),
                ..Default::default()
            };
            if panel.focus.as_option() == Some(&message) {
                return false;
            }
            panel.focus = Some(message).into();
            true
        });
    }

    // MARK: 准备与提问

    /// 读屏幕交给 Hub，让它预热模型、更新检索索引。
    pub async fn prepare_turn(&self, session_id: String) -> Result<hub::TurnContextSummary, ConnectError> {
        let handed_over = self.turn.lock().unwrap().handed_over_to(&session_id);
        let context = self.reader.context(handed_over.as_ref()).await;
        let request = hub::PrepareTurnRequest { session_id, context: Some(context).into(), ..Default::default() };
        let reply = self.hub.prepare_turn(request).await?;
        Ok(reply.summary.into_option().unwrap_or_default())
    }

    /// 提问，或重新生成最后一条回答。丢弃返回的流即取消这一轮。
    pub async fn ask(self: &Arc<Self>, request: pb::AskRequest) -> Result<AnswerStream, ConnectError> {
        let (mut answering, focus, include_memory) = self.begin_turn(&request);
        let mut message = hub::AskRequest {
            session_id: request.session_id,
            question: request.question,
            regenerate: request.regenerate,
            include_live_context: request.include_live_context,
            include_memory,
            ..Default::default()
        };
        if request.include_live_context {
            // 提交时再读一次；与准备时相同的话 Hub 沿用准备好的那份。
            message.context = Some(self.reader.context(focus.as_ref()).await).into();
        } else if let Some(focus) = &focus {
            message.context = Some(self.reader.focus_only(focus)).into();
        }
        // 重新生成的是同一个问题，不另外截图。
        if request.attach_screen && !request.regenerate {
            message.attachment = Some(self.reader.screenshot().await).into();
        }
        let answer = self.hub.ask(message).await?;
        Ok(answer
            .inspect(move |event| {
                // 流结束或被丢弃时才算这一轮结束，`answering` 跟着流走。
                if matches!(event, Ok(answer) if matches!(answer.event, Some(hub::ask_response::Event::Finished(_)))) {
                    answering.finish();
                }
            })
            .boxed())
    }

    /// 开始一轮：用哪份焦点、检索不检索记忆，并记下来供重新生成时沿用。
    fn begin_turn(self: &Arc<Self>, request: &pb::AskRequest) -> (Answering, Option<FocusSnapshot>, bool) {
        let mut turn = self.turn.lock().unwrap();
        turn.answering += 1;
        let mut answering = Answering { assistant: self.clone(), used: None, opening: turn.opening };
        if request.regenerate {
            return match turn.last.as_ref().filter(|last| last.session == request.session_id) {
                Some(last) => (answering, last.focus.clone(), last.include_memory),
                None => (answering, None, request.include_memory),
            };
        }
        let focus = turn.handed_over_to(&request.session_id);
        answering.used = turn.handed_over.take();
        turn.last = Some(LastTurn {
            session: request.session_id.clone(),
            focus: focus.clone(),
            include_memory: request.include_memory,
        });
        (answering, focus, request.include_memory)
    }
}

/// 一轮正在进行。
struct Answering {
    assistant: Arc<Assistant>,
    /// 这一轮用掉的选区。停止或出错、没有得到完整的回答时还回去：重试的那一轮再也读不到它。
    used: Option<HandedOver>,
    opening: u64,
}

impl Answering {
    /// 得到了完整的回答：选区用过了。
    fn finish(&mut self) {
        self.used = None;
    }
}

impl Drop for Answering {
    fn drop(&mut self) {
        let mut turn = self.assistant.turn.lock().unwrap();
        turn.answering -= 1;
        // 这期间又打开过面板的话，那时的选区才是当前的。
        if turn.opening == self.opening && turn.handed_over.is_none() {
            turn.handed_over = self.used.take();
        }
    }
}

/// 假的屏幕与 Hub，服务的测试也用。
#[cfg(test)]
pub(crate) mod testing {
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

    #[derive(Default)]
    pub struct FakeHub {
        pub prepared: Mutex<Vec<hub::PrepareTurnRequest>>,
        pub asked: Mutex<Vec<hub::AskRequest>>,
        /// 下一次提问返回的流；没有时是一条完整的（空的）回答。
        pub answers: Mutex<Vec<AnswerStream>>,
    }

    impl AssistantHub for FakeHub {
        fn prepare_turn(
            &self,
            request: hub::PrepareTurnRequest,
        ) -> BoxFuture<'static, Result<hub::PrepareTurnResponse, ConnectError>> {
            self.prepared.lock().unwrap().push(request);
            Box::pin(async { Ok(hub::PrepareTurnResponse::default()) })
        }
        fn ask(&self, request: hub::AskRequest) -> BoxFuture<'static, Result<AnswerStream, ConnectError>> {
            self.asked.lock().unwrap().push(request);
            let answer = self.answers.lock().unwrap().pop().unwrap_or_else(|| {
                let finished = hub::ask_response::Event::Finished(Box::default());
                futures::stream::iter([Ok(hub::AskResponse { event: Some(finished), ..Default::default() })]).boxed()
            });
            Box::pin(async { Ok(answer) })
        }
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
                    captured_at: at(),
                    reused_background_frame: false,
                })),
                recent,
                focus_reads: AtomicUsize::new(0),
            }
        }
    }

    /// 下一次提问得到这些事件的 Hub。
    pub fn hub_with(answer: Vec<hub::AskResponse>) -> Arc<FakeHub> {
        let hub = FakeHub::default();
        hub.answers.lock().unwrap().push(futures::stream::iter(answer.into_iter().map(Ok)).boxed());
        Arc::new(hub)
    }

    pub fn reader(live: Arc<FakeLive>, recognizer: Arc<FakeRecognizer>) -> ScreenReader {
        ScreenReader { live, gate: EgressGate::default(), recognizer, clock: Arc::new(ManualClock::new(at())) }
    }

    pub fn assistant(hub: Arc<FakeHub>) -> Arc<Assistant> {
        let reader = reader(Arc::new(FakeLive::new(Vec::new())), Arc::default());
        Assistant::new(reader, hub, PanelOptions::default())
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::Ordering;

    use super::testing::*;
    use super::*;
    use crate::capture::OcrLine;
    use crate::geometry::UnitRect;
    use crate::rules::L4_RULES_VERSION;
    use crate::seal::egress::WITHHELD_LINE;

    struct Fixture {
        recognizer: Arc<FakeRecognizer>,
        live: Arc<FakeLive>,
        hub: Arc<FakeHub>,
        assistant: Arc<Assistant>,
    }

    fn fixture() -> Fixture {
        fixture_with(Vec::new())
    }

    fn fixture_with(recent: Vec<RecentTextState>) -> Fixture {
        let live = Arc::new(FakeLive::new(recent));
        let recognizer = Arc::new(FakeRecognizer::default());
        let hub = Arc::new(FakeHub::default());
        let reader = reader(live.clone(), recognizer.clone());
        Fixture { assistant: Assistant::new(reader, hub.clone(), PanelOptions::default()), recognizer, live, hub }
    }

    fn question(session: &str) -> pb::AskRequest {
        pb::AskRequest {
            session_id: session.to_owned(),
            question: "What is this?".to_owned(),
            include_live_context: true,
            include_memory: true,
            ..Default::default()
        }
    }

    impl Fixture {
        /// 提问，读完回答。得到的是交给 Hub 的那个请求。
        async fn ask(&self, request: pb::AskRequest) -> hub::AskRequest {
            let _: Vec<_> = self.assistant.ask(request).await.unwrap().collect().await;
            self.hub.asked.lock().unwrap().last().unwrap().clone()
        }
        fn panel(&self) -> pb::PanelState {
            self.assistant.panel.borrow().clone()
        }
    }

    fn selection(request: &hub::ScreenContext) -> Option<&str> {
        request.focus.as_option()?.selected_text.as_deref()
    }

    #[tokio::test]
    async fn everything_read_from_the_screen_is_checked_before_it_leaves() {
        let recent = RecentTextState {
            first_seen: at(),
            last_seen: at(),
            app_name: Some("Terminal".into()),
            window_title: Some("password: hunter2".into()),
            text: "ls\n密码：hunter2".into(),
            source: RecentTextSource::Accessibility,
        };
        let fixture = fixture_with(vec![recent]);
        *fixture.live.focus.lock().unwrap() = focus("Notes", "密码：hunter2", Some("verification code 482913"));
        *fixture.live.text.lock().unwrap() = Ok("deploy notes\n密码：hunter2".into());
        fixture.assistant.prepare_turn("s".into()).await.unwrap();

        let prepared = fixture.hub.prepared.lock().unwrap();
        let context = prepared[0].context.as_option().unwrap();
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
    }

    /// 交接过来的焦点来自之前的应用；屏幕文字是现在这个应用的，要按现在的检查。
    #[tokio::test]
    async fn screen_text_is_checked_against_the_app_it_came_from() {
        let fixture = fixture();
        *fixture.live.opening.lock().unwrap() = copied("Chat", "hello");
        fixture.assistant.will_open().await;
        let vault = FocusSnapshot { app_id: Some(PASSWORD_MANAGER.into()), ..focus("1Password", "Vault", None) };
        *fixture.live.focus.lock().unwrap() = vault;
        *fixture.live.text.lock().unwrap() = Ok("GitHub\nuser octocat".into());
        let asked = fixture.ask(question("s")).await;
        let context = asked.context.as_option().unwrap();
        assert_eq!(selection(context), Some("hello"));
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
            let asked = fixture.ask(pb::AskRequest { attach_screen: true, ..question("s") }).await;
            let attachment = asked.attachment.as_option().unwrap();
            assert!(attachment.jpeg.is_empty(), "{at_capture}");
            assert_eq!(attachment.note, "withheld");
        }
    }

    #[tokio::test]
    async fn a_blocked_screen_is_reported_and_not_sent() {
        let fixture = fixture();
        *fixture.live.text.lock().unwrap() = Err(LiveContextError::Blocked("excludedApp".into()));
        let cases = [
            (Err(LiveContextError::Blocked("excludedApp".into())), "blocked"),
            (Err(LiveContextError::ScreenRecordingDenied), "screen recording denied"),
            (Err(LiveContextError::Unavailable("x".into())), "unavailable"),
        ];
        for (screen, note) in cases {
            *fixture.live.screen.lock().unwrap() = screen;
            let asked = fixture.ask(pb::AskRequest { attach_screen: true, ..question("s") }).await;
            let context = asked.context.as_option().unwrap();
            assert_eq!(context.screen_text, None);
            assert_eq!(context.blocked_reason.as_deref(), Some("excludedApp"));
            let attachment = asked.attachment.as_option().unwrap();
            assert!(attachment.jpeg.is_empty());
            assert_eq!((attachment.note.as_str(), attachment.scope.as_str()), (note, "focused_window"));
        }
    }

    #[tokio::test]
    async fn a_checked_screenshot_is_attached_only_when_asked_for() {
        let fixture = fixture();
        assert!(fixture.ask(question("s")).await.attachment.as_option().is_none());
        let asked = fixture.ask(pb::AskRequest { attach_screen: true, ..question("s") }).await;
        // 没有要遮的就是原来的那份。
        assert_eq!(asked.attachment.as_option().unwrap().jpeg, screenshot());
        // 重新生成的是同一个问题，不另外截图。
        let again = pb::AskRequest { attach_screen: true, regenerate: true, ..question("s") };
        assert!(fixture.ask(again).await.attachment.as_option().is_none());
    }

    #[tokio::test]
    async fn a_secret_on_the_screenshot_is_blacked_out_or_the_screenshot_is_withheld() {
        let fixture = fixture();
        let secret = |bounds| OcrLine { text: "密码：hunter2".into(), confidence: Some(0.9), bounds };
        let ask = pb::AskRequest { attach_screen: true, ..question("s") };
        *fixture.recognizer.0.lock().unwrap() = vec![secret(Some(UnitRect::new(0.0, 0.0, 1.0, 0.5)))];
        let masked = fixture.ask(ask.clone()).await.attachment.into_option().unwrap();
        assert_eq!(masked.note, "");
        assert!(!masked.jpeg.is_empty());
        assert_ne!(masked.jpeg, screenshot());
        // 不知道它在哪里，整张都不发。
        *fixture.recognizer.0.lock().unwrap() = vec![secret(None)];
        let withheld = fixture.ask(ask).await.attachment.into_option().unwrap();
        assert!(withheld.jpeg.is_empty());
        assert_eq!(withheld.note, "withheld");
    }

    #[tokio::test]
    async fn a_copied_selection_is_handed_to_one_question_and_its_regeneration() {
        let fixture = fixture();
        *fixture.live.opening.lock().unwrap() = copied("Chat", "hello");
        fixture.assistant.will_open().await;
        assert!(fixture.panel().focus.as_option().unwrap().has_selection);
        fixture.assistant.prepare_turn("s".into()).await.unwrap();
        let prepared = fixture.hub.prepared.lock().unwrap().pop().unwrap();
        assert_eq!(selection(prepared.context.as_option().unwrap()), Some("hello"));

        let asked = fixture.ask(pb::AskRequest { include_memory: false, ..question("s") }).await;
        assert_eq!(selection(asked.context.as_option().unwrap()), Some("hello"));
        assert!(!asked.include_memory);
        // 重新生成沿用同一份选区与"不检索记忆"，不管这次请求里写的是什么。
        let again = fixture.ask(pb::AskRequest { regenerate: true, ..question("s") }).await;
        assert_eq!(selection(again.context.as_option().unwrap()), Some("hello"));
        assert!(!again.include_memory);
        // 下一个问题重新读取。
        let next = fixture.ask(question("s")).await;
        assert_eq!(selection(next.context.as_option().unwrap()), None);
        assert!(next.include_memory);
    }

    /// 停止或出错之后"重试"的是同一个问题：选区还要有。面板重新打开过就不是当前的了。
    #[tokio::test]
    async fn a_copied_selection_comes_back_when_the_question_was_not_answered() {
        let fixture = fixture();
        *fixture.live.opening.lock().unwrap() = copied("Chat", "hello");
        fixture.assistant.will_open().await;
        drop(fixture.assistant.ask(question("s")).await.unwrap());
        let failed = futures::stream::iter([Err(ConnectError::unavailable("gone"))]).boxed();
        fixture.hub.answers.lock().unwrap().push(failed);
        let retried = fixture.ask(question("s")).await;
        assert_eq!(selection(retried.context.as_option().unwrap()), Some("hello"));
        let answered = fixture.ask(question("s")).await;
        assert_eq!(selection(answered.context.as_option().unwrap()), Some("hello"));
        let next = fixture.ask(question("s")).await;
        assert_eq!(selection(next.context.as_option().unwrap()), None);

        fixture.assistant.will_open().await;
        let stopped = fixture.assistant.ask(question("s")).await.unwrap();
        *fixture.live.opening.lock().unwrap() = focus("Notes", "Plan", None);
        fixture.assistant.will_open().await;
        drop(stopped);
        let later = fixture.ask(question("s")).await;
        assert_eq!(selection(later.context.as_option().unwrap()), None);
    }

    /// 打开面板之后换了会话（新建、切到旧的）：选区是给原来那个会话的。
    #[tokio::test]
    async fn a_copied_selection_does_not_follow_to_another_session() {
        let fixture = fixture();
        *fixture.live.opening.lock().unwrap() = copied("Chat", "hello");
        fixture.assistant.will_open().await;
        fixture.assistant.prepare_turn("first".into()).await.unwrap();
        fixture.assistant.prepare_turn("second".into()).await.unwrap();
        let prepared = fixture.hub.prepared.lock().unwrap().pop().unwrap();
        assert_eq!(selection(prepared.context.as_option().unwrap()), None);
        let asked = fixture.ask(question("first")).await;
        assert_eq!(selection(asked.context.as_option().unwrap()), None);
    }

    #[tokio::test]
    async fn without_live_context_only_the_handed_over_focus_is_sent() {
        let fixture = fixture();
        let plain = pb::AskRequest { include_live_context: false, ..question("s") };
        assert!(fixture.ask(plain.clone()).await.context.as_option().is_none());
        *fixture.live.opening.lock().unwrap() = copied("Chat", "hello");
        fixture.assistant.will_open().await;
        let asked = fixture.ask(plain).await;
        let context = asked.context.as_option().unwrap();
        assert_eq!(selection(context), Some("hello"));
        assert_eq!(context.screen_text, None);
        assert!(context.recent_states.is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn a_panel_reopened_after_a_while_starts_a_new_session_unless_it_is_answering() {
        let fixture = fixture();
        fixture.assistant.will_open().await;
        assert!(!fixture.panel().start_new_session);
        fixture.assistant.did_open();
        fixture.assistant.did_close();
        tokio::time::advance(IDLE_NEW_SESSION - Duration::from_secs(1)).await;
        fixture.assistant.will_open().await;
        assert!(!fixture.panel().start_new_session);

        fixture.assistant.did_close();
        tokio::time::advance(IDLE_NEW_SESSION).await;
        fixture.assistant.will_open().await;
        assert!(fixture.panel().start_new_session);

        fixture.hub.answers.lock().unwrap().push(futures::stream::pending().boxed());
        let answer = fixture.assistant.ask(question("s")).await.unwrap();
        fixture.assistant.did_close();
        tokio::time::advance(IDLE_NEW_SESSION).await;
        fixture.assistant.will_open().await;
        assert!(!fixture.panel().start_new_session);
        assert!(fixture.assistant.is_answering());
        drop(answer);
        assert!(!fixture.assistant.is_answering());
    }

    #[tokio::test(start_paused = true)]
    async fn the_focus_is_followed_only_while_the_panel_is_open_and_idle() {
        let fixture = fixture();
        let cancel = CancellationToken::new();
        let running = tokio::spawn({
            let (assistant, cancel) = (fixture.assistant.clone(), cancel.clone());
            async move { assistant.run(cancel).await }
        });
        let reads = || fixture.live.focus_reads.load(Ordering::SeqCst);
        tokio::time::sleep(Duration::from_secs(60)).await;
        assert_eq!(reads(), 0);

        fixture.assistant.will_open().await;
        fixture.assistant.did_open();
        let revision = || fixture.panel().focus.as_option().unwrap().revision;
        assert_eq!(revision(), 1);
        tokio::time::sleep(Duration::from_secs(4)).await;
        assert!(reads() >= 2);
        assert_eq!(revision(), 1);

        // 只换了选中的文字，其余看上去一样。
        *fixture.live.focus.lock().unwrap() = focus("Notes", "Plan", Some("one"));
        fixture.assistant.frontmost_changed();
        tokio::time::sleep(Duration::from_millis(1)).await;
        assert_eq!(revision(), 2);
        *fixture.live.focus.lock().unwrap() = focus("Notes", "Plan", Some("two"));
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(revision(), 3);

        fixture.hub.answers.lock().unwrap().push(futures::stream::pending().boxed());
        let answer = fixture.assistant.ask(question("s")).await.unwrap();
        let before = reads();
        tokio::time::sleep(Duration::from_secs(10)).await;
        assert_eq!(reads(), before);
        drop(answer);
        fixture.assistant.did_close();
        tokio::time::sleep(Duration::from_secs(10)).await;
        assert!(reads() <= before + 1);
        cancel.cancel();
        running.await.unwrap();
    }

    #[tokio::test]
    async fn options_are_published_once_per_change() {
        let fixture = fixture();
        let mut panel = fixture.assistant.watch_panel();
        fixture.assistant.set_options(PanelOptions { pinned: true, attach_screen: false });
        assert!(panel.has_changed().unwrap());
        assert!(panel.borrow_and_update().pinned);
        fixture.assistant.set_options(PanelOptions { pinned: true, attach_screen: false });
        assert!(!panel.has_changed().unwrap());
    }
}
