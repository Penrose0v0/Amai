//! 假的 Node：状态在内存里，内容是合成的。外壳要的每一样它都给得出来，页面能走到的每一条路它都接得住。

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::{hub, node as pb};
use amai_node_core::config::{HotKey, Language, RegionalFormat};
use amai_node_core::hub::Priority;
use amai_node_core::hub::pairing::PairingPrompt;
use amai_node_core::instance::Os;
use amai_node_core::node::shell::Shell;
use amai_node_core::service::{Api, Body, HubForward, full_body};
use buffa::Message;
use bytes::Bytes;
use connectrpc::{ConnectError, Response as RpcResponse, Router, handler_fn, streaming_handler_fn};
use futures::StreamExt;
use futures::future::BoxFuture;
use http::{Request, Response};
use tokio::sync::watch;
use tokio_stream::wrappers::WatchStream;

use crate::node::{Handles, Node, ShellStatus};

const NODE: &str = "amai.node.v1.NodeService";
const ASSISTANT: &str = "amai.node.v1.AssistantService";
const DEVICES: &str = "amai.node.v1.DeviceService";

/// 假的 Node 按什么脾气行事。
#[derive(Clone, Debug)]
pub struct Behavior {
    pub onboarding_required: bool,
    pub language: Language,
    /// 收尾要多久。
    pub stop_takes: Duration,
    /// 面板打开之前读焦点要多久。
    pub focus_takes: Duration,
    /// 回答的每一段之间隔多久。看着对话的流在回答完成时结束，检查才看得到流的末尾；真的 Node 一直开着。
    pub answer_pace: Duration,
    /// 识别人物要多久。
    pub identify_takes: Duration,
    /// 用户的选择存不下来，像磁盘满了那样。
    pub cannot_save: bool,
    /// 每发生一件事就写到标准错误。
    pub narrates: bool,
}

impl Default for Behavior {
    fn default() -> Self {
        Self {
            onboarding_required: false,
            language: Language::En,
            stop_takes: Duration::from_millis(200),
            focus_takes: Duration::from_millis(30),
            answer_pace: Duration::from_millis(80),
            identify_takes: Duration::from_secs(3),
            cannot_save: false,
            narrates: false,
        }
    }
}

#[derive(Clone)]
pub struct FakeNode(Arc<State>);

struct State {
    handles: Handles,
    behavior: Mutex<Behavior>,
    status: watch::Sender<ShellStatus>,
    language: watch::Sender<String>,
    preferences: Mutex<pb::Preferences>,
    hot_key: watch::Sender<Option<pb::HotKey>>,
    pairing: watch::Sender<Option<PairingPrompt>>,
    panel: watch::Sender<pb::PanelState>,
    destinations: HashMap<i32, watch::Sender<Option<pb::WatchNavigationResponse>>>,
    conversation: watch::Sender<pb::Conversation>,
    /// 外壳与页面做过什么，给检查用。
    events: Mutex<Vec<String>>,
}

impl FakeNode {
    pub fn new(handles: Handles, behavior: Behavior) -> Self {
        // 正在使用的 Amai 不会用的那一个：演示不抢它的快捷键。
        let hot_key = HotKey::presets(Os::CURRENT).last().expect("there are presets").to_message(Os::CURRENT);
        let status = pb::NodeStatus {
            recording: Some(pb::Recording { state: pb::RecordingState::Paused.into(), ..Default::default() }).into(),
            onboarding_required: behavior.onboarding_required,
            platform: if cfg!(windows) { pb::Platform::Windows } else { pb::Platform::Macos }.into(),
            app_version: env!("CARGO_PKG_VERSION").into(),
            ..Default::default()
        };
        let preferences = pb::Preferences {
            interface_language: pb::InterfaceLanguage::System.into(),
            locale: behavior.language.tag().into(),
            format_locale: format_locale(behavior.language),
            chat_hot_key: Some(hot_key.clone()).into(),
            hot_key_presets: HotKey::presets(Os::CURRENT).iter().map(|key| key.to_message(Os::CURRENT)).collect(),
            ..Default::default()
        };
        let destinations =
            [pb::Window::Main, pb::Window::Settings].map(|window| (window as i32, watch::Sender::new(None)));
        Self(Arc::new(State {
            handles,
            status: watch::Sender::new(ShellStatus { node: status, generation: None }),
            language: watch::Sender::new(behavior.language.tag().into()),
            preferences: Mutex::new(preferences),
            hot_key: watch::Sender::new((!behavior.onboarding_required).then_some(hot_key)),
            pairing: watch::Sender::new(None),
            panel: watch::Sender::default(),
            destinations: destinations.into(),
            conversation: watch::Sender::default(),
            events: Mutex::default(),
            behavior: Mutex::new(behavior),
        }))
    }

    pub fn shell(&self) -> &Arc<dyn Shell> {
        &self.0.handles.shell
    }

    pub fn note(&self, event: impl Into<String>) {
        self.0.note(event);
    }

    pub fn change_behavior(&self, change: impl FnOnce(&mut Behavior)) {
        change(&mut self.0.behavior.lock().unwrap());
    }

    pub fn events(&self) -> Vec<String> {
        self.0.events.lock().unwrap().clone()
    }

    pub fn change_status(&self, change: impl FnOnce(&mut ShellStatus)) {
        self.0.status.send_modify(change);
    }

    pub fn panel_state(&self) -> pb::PanelState {
        self.0.panel.borrow().clone()
    }

    pub fn is_answering(&self) -> bool {
        self.0.conversation.borrow().busy
    }

    pub fn set_pinned(&self, pinned: bool) {
        self.0.panel.send_modify(|panel| panel.pinned = pinned);
    }

    pub fn set_language(&self, language: Language) {
        self.0.set_language(language);
    }

    pub fn set_hot_key(&self, hot_key: Option<pb::HotKey>) {
        self.0.hot_key.send_replace(hot_key);
    }

    /// 一台合成的设备请求连接。
    pub fn ask_for_pairing(&self, request_id: Option<&str>) {
        self.0.pairing.send_replace(request_id.map(|id| PairingPrompt {
            request_id: id.into(),
            device_name: "Synthetic Laptop".into(),
            platform: "macos".into(),
        }));
    }
}

impl State {
    fn note(&self, event: impl Into<String>) {
        let event = event.into();
        if self.behavior().narrates {
            eprintln!("node: {event}");
        }
        self.events.lock().unwrap().push(event);
    }

    fn behavior(&self) -> Behavior {
        self.behavior.lock().unwrap().clone()
    }

    fn set_language(&self, language: Language) {
        let mut preferences = self.preferences.lock().unwrap();
        preferences.locale = language.tag().into();
        preferences.format_locale = format_locale(language);
        self.language.send_replace(language.tag().into());
    }

    fn go(&self, window: pb::Window, destination: pb::watch_navigation_response::Destination) {
        let response = pb::WatchNavigationResponse { destination: Some(destination), ..Default::default() };
        self.destinations[&(window as i32)].send_replace(Some(response));
        self.handles.shell.show_window(window);
    }
}

impl Node for FakeNode {
    fn start(&self) -> BoxFuture<'static, ()> {
        let state = self.0.clone();
        Box::pin(async move {
            tokio::time::sleep(Duration::from_millis(100)).await;
            state.note("started");
            if !state.behavior().onboarding_required {
                state.status.send_modify(|status| set_recording(status, true));
            }
        })
    }

    fn stop(&self) -> BoxFuture<'static, ()> {
        let state = self.0.clone();
        Box::pin(async move {
            state.note("stopping");
            tokio::time::sleep(state.behavior().stop_takes).await;
            state.note("stopped");
        })
    }

    fn terminate_now(&self) {
        self.0.note("the hub was asked to quit");
    }

    fn api(&self) -> Api {
        Api::new(router(&self.0), Arc::new(FakeHub(self.0.clone())))
    }

    fn status(&self) -> watch::Receiver<ShellStatus> {
        self.0.status.subscribe()
    }

    fn language(&self) -> watch::Receiver<String> {
        self.0.language.subscribe()
    }

    fn hot_key(&self) -> watch::Receiver<Option<pb::HotKey>> {
        self.0.hot_key.subscribe()
    }

    fn hot_key_registered(&self, registered: bool) {
        self.0.note(format!("hot key registered: {registered}"));
        self.0.preferences.lock().unwrap().hot_key_unavailable = !registered;
        let title = self.0.hot_key.borrow().as_ref().map(|hot_key| hot_key.title.clone()).unwrap_or_default();
        self.0.status.send_modify(|status| {
            status.node.issues.retain(|issue| issue.kind != pb::IssueKind::HotKey);
            if !registered {
                status.node.issues.push(pb::Issue {
                    kind: pb::IssueKind::HotKey.into(),
                    actions: vec![pb::IssueAction::OpenAssistantSettings.into()],
                    detail: title,
                    ..Default::default()
                });
            }
        });
    }

    fn pairing(&self) -> watch::Receiver<Option<PairingPrompt>> {
        self.0.pairing.subscribe()
    }

    fn pairing_dismissed(&self, request_id: &str) {
        self.0.note(format!("pairing dismissed: {request_id}"));
        self.0.pairing.send_replace(None);
    }

    fn show_main(&self) {
        self.0.go(pb::Window::Main, pb::MainDefault::default().into());
    }

    fn show_settings(&self, page: pb::SettingsPage) {
        self.0.go(pb::Window::Settings, pb::watch_navigation_response::Destination::SettingsPage(page.into()));
    }

    fn panel_will_open(&self) -> BoxFuture<'static, ()> {
        let state = self.0.clone();
        Box::pin(async move {
            state.note("panel will open");
            tokio::time::sleep(state.behavior().focus_takes).await;
        })
    }

    fn panel_did_open(&self) {
        self.0.note("panel did open");
        self.0.panel.send_modify(|panel| {
            panel.visible = true;
            panel.shown_count += 1;
            panel.focus = Some(pb::PanelFocus {
                app_id: "com.example.editor".into(),
                app_name: "Synthetic Editor".into(),
                window_title: "notes.txt".into(),
                ..Default::default()
            })
            .into();
        });
    }

    fn panel_did_close(&self) {
        self.0.note("panel did close");
        self.0.panel.send_modify(|panel| panel.visible = false);
    }

    fn panel_pinned(&self) -> bool {
        self.0.panel.borrow().pinned
    }

    fn update_changed(&self, update: pb::Update) {
        self.0.status.send_modify(|status| status.node.update = Some(update).into());
    }
}

/// 日期按语言的习惯写，不随运行检查的电脑变。
fn format_locale(language: Language) -> String {
    RegionalFormat::default().tag(language)
}

fn set_recording(status: &mut ShellStatus, recording: bool) {
    let state = if recording { pb::RecordingState::Running } else { pb::RecordingState::Paused };
    status.node.recording = Some(pb::Recording { state: state.into(), ..Default::default() }).into();
}

// MARK: 本机的方法

/// 登记一个同步算出结果的方法。
macro_rules! unary {
    ($router:ident, $state:expr, $service:expr, $method:expr, $request:ty, |$given:ident, $message:ident| $body:expr) => {
        $router = $router.route($service, $method, {
            let state: Arc<State> = $state.clone();
            handler_fn(move |_, $message: $request| {
                let $given = state.clone();
                async move { RpcResponse::ok($body) }
            })
        });
    };
}

fn router(state: &Arc<State>) -> Router {
    let mut router = Router::new();

    unary!(router, state, NODE, "GetStatus", pb::GetStatusRequest, |state, _request| pb::GetStatusResponse {
        status: Some(state.status.borrow().node.clone()).into(),
        ..Default::default()
    });
    router = router.route(NODE, "SetRecording", {
        let state = state.clone();
        handler_fn(move |_, request: pb::SetRecordingRequest| {
            let state = state.clone();
            async move {
                state.note(format!("set recording: {}", request.recording));
                let cannot_save = state.behavior().cannot_save;
                // 存不下来时，暂停照样生效。
                if !(cannot_save && request.recording) {
                    state.status.send_modify(|status| set_recording(status, request.recording));
                }
                if cannot_save {
                    return Err(ConnectError::internal("not saved"));
                }
                let recording = state.status.borrow().node.recording.clone();
                RpcResponse::ok(pb::SetRecordingResponse { recording, ..Default::default() })
            }
        })
    });
    unary!(router, state, NODE, "GetPreferences", pb::GetPreferencesRequest, |state, _request| {
        let open_at_login = state.handles.shell.open_at_login();
        let mut preferences = state.preferences.lock().unwrap().clone();
        preferences.open_at_login = open_at_login.into();
        pb::GetPreferencesResponse { preferences: Some(preferences).into(), ..Default::default() }
    });
    unary!(router, state, NODE, "UpdatePreferences", pb::UpdatePreferencesRequest, |state, request| {
        if let Some(language) = request.interface_language.and_then(|language| language.as_known()) {
            state.preferences.lock().unwrap().interface_language = language.into();
            state.set_language(match language {
                pb::InterfaceLanguage::ZhHans => Language::ZhHans,
                pb::InterfaceLanguage::Ja => Language::Ja,
                pb::InterfaceLanguage::En => Language::En,
                _ => state.behavior().language,
            });
        }
        if let Some(hot_key) = request.chat_hot_key.and_then(|id| HotKey::preset(&id, Os::CURRENT)) {
            let hot_key = hot_key.to_message(Os::CURRENT);
            state.preferences.lock().unwrap().chat_hot_key = Some(hot_key.clone()).into();
            state.hot_key.send_replace(Some(hot_key));
        }
        if let Some(enabled) = request.open_at_login {
            let result = state.handles.shell.set_open_at_login(enabled);
            state.note(format!("open at login {enabled}: {result:?}"));
        }
        pb::UpdatePreferencesResponse {
            preferences: Some(state.preferences.lock().unwrap().clone()).into(),
            ..Default::default()
        }
    });
    unary!(router, state, NODE, "RequestPermission", pb::RequestPermissionRequest, |state, _request| {
        state.note("request permission");
        pb::RequestPermissionResponse::default()
    });
    unary!(router, state, NODE, "RevealFolder", pb::RevealFolderRequest, |state, _request| {
        state.note("reveal folder");
        pb::RevealFolderResponse::default()
    });
    unary!(router, state, NODE, "OpenExternal", pb::OpenExternalRequest, |state, _request| {
        state.note("open external");
        pb::OpenExternalResponse::default()
    });
    unary!(router, state, NODE, "OpenSettings", pb::OpenSettingsRequest, |state, request| {
        state.go(pb::Window::Settings, pb::watch_navigation_response::Destination::SettingsPage(request.page));
        pb::OpenSettingsResponse::default()
    });
    unary!(router, state, NODE, "InstallUpdate", pb::InstallUpdateRequest, |state, _request| {
        state.handles.updater.install();
        pb::InstallUpdateResponse::default()
    });
    unary!(router, state, NODE, "DismissUpdateFailure", pb::DismissUpdateFailureRequest, |state, _request| {
        state.handles.updater.dismiss_failure();
        pb::DismissUpdateFailureResponse::default()
    });
    unary!(router, state, NODE, "FinishOnboarding", pb::FinishOnboardingRequest, |state, _request| {
        state.note("onboarding finished");
        state.status.send_modify(|status| {
            status.node.onboarding_required = false;
            set_recording(status, true);
        });
        let hot_key = state.preferences.lock().unwrap().chat_hot_key.clone().into_option();
        state.hot_key.send_replace(hot_key);
        state.handles.shell.close_onboarding();
        pb::FinishOnboardingResponse::default()
    });
    unary!(router, state, NODE, "ReopenOnboarding", pb::ReopenOnboardingRequest, |state, _request| {
        state.handles.shell.show_onboarding();
        pb::ReopenOnboardingResponse::default()
    });
    unary!(router, state, NODE, "Relaunch", pb::RelaunchRequest, |state, _request| {
        state.handles.shell.relaunch();
        pb::RelaunchResponse::default()
    });
    unary!(router, state, ASSISTANT, "SetPanelOptions", pb::SetPanelOptionsRequest, |state, request| {
        state.panel.send_modify(|panel| {
            panel.pinned = request.pinned.unwrap_or(panel.pinned);
            panel.attach_screen = request.attach_screen.unwrap_or(panel.attach_screen);
        });
        pb::SetPanelOptionsResponse { state: Some(state.panel.borrow().clone()).into(), ..Default::default() }
    });
    unary!(router, state, ASSISTANT, "ClosePanel", pb::ClosePanelRequest, |state, _request| {
        state.handles.shell.hide_panel();
        pb::ClosePanelResponse::default()
    });
    unary!(router, state, ASSISTANT, "Ask", pb::AskRequest, |state, request| {
        ask(state, request.question);
        pb::AskResponse { outcome: pb::AskOutcome::Started.into(), ..Default::default() }
    });
    unary!(router, state, DEVICES, "DismissPairingRequest", pb::DismissPairingRequestRequest, |state, request| {
        state.note(format!("pairing dismissed: {}", request.request_id));
        state.pairing.send_replace(None);
        pb::DismissPairingRequestResponse::default()
    });

    let given = state.clone();
    let router = router.route_server_stream(
        NODE,
        "WatchStatus",
        streaming_handler_fn(move |_, _: pb::WatchStatusRequest| {
            let states = WatchStream::new(given.status.subscribe());
            let responses = states.map(|status: ShellStatus| {
                Ok(pb::WatchStatusResponse { status: Some(status.node).into(), ..Default::default() })
            });
            async move { RpcResponse::stream_ok(responses) }
        }),
    );
    let given = state.clone();
    let router = router.route_server_stream(
        NODE,
        "WatchNavigation",
        streaming_handler_fn(move |_, request: pb::WatchNavigationRequest| {
            let window = request.window.as_known().unwrap_or_default() as i32;
            let destinations = given.destinations.get(&window).map(|sender| WatchStream::new(sender.subscribe()));
            async move {
                let destinations = destinations.ok_or_else(|| ConnectError::invalid_argument("window"))?;
                RpcResponse::stream_ok(destinations.filter_map(|to| std::future::ready(to.map(Ok))))
            }
        }),
    );
    let given = state.clone();
    let router = router.route_server_stream(
        ASSISTANT,
        "WatchPanel",
        streaming_handler_fn(move |_, _: pb::WatchPanelRequest| {
            let states = WatchStream::new(given.panel.subscribe());
            let responses =
                states.map(|state| Ok(pb::WatchPanelResponse { state: Some(state).into(), ..Default::default() }));
            async move { RpcResponse::stream_ok(responses) }
        }),
    );
    let given = state.clone();
    router.route_server_stream(
        ASSISTANT,
        "WatchConversation",
        streaming_handler_fn(move |_, _: pb::WatchConversationRequest| {
            let conversation = conversation(given.clone());
            async move { RpcResponse::stream_ok(conversation) }
        }),
    )
}

/// 合成的回答：把问题逐字说回去，说够 40 段。页面看不看都照样说完。
fn ask(state: Arc<State>, question: String) {
    state.note(format!("asked: {question}"));
    let id = state.conversation.borrow().exchanges.len().to_string();
    state.conversation.send_modify(|conversation| {
        conversation.busy = true;
        conversation.exchanges.push(pb::Exchange {
            id,
            question: question.clone(),
            status: pb::ExchangeStatus::Running.into(),
            ..Default::default()
        });
    });
    let pace = state.behavior().answer_pace;
    tokio::spawn(async move {
        for word in question.chars().cycle().take(40) {
            tokio::time::sleep(pace).await;
            state.conversation.send_modify(|conversation| {
                if let Some(exchange) = conversation.exchanges.last_mut() {
                    exchange.answer.push(word);
                }
            });
        }
        state.note("answered");
        state.conversation.send_modify(|conversation| {
            conversation.busy = false;
            if let Some(exchange) = conversation.exchanges.last_mut() {
                exchange.status = pb::ExchangeStatus::Complete.into();
            }
        });
    });
}

/// 有一个页面在看着对话；它取消、流被丢弃时记下来。
struct Watching(Arc<State>);

impl Drop for Watching {
    fn drop(&mut self) {
        self.0.note("conversation left");
    }
}

/// 每次变化给出最后一问一答，回答完成时结束。
fn conversation(
    state: Arc<State>,
) -> impl futures::Stream<Item = Result<pb::WatchConversationResponse, ConnectError>> + Send + 'static {
    use pb::watch_conversation_response::Update;

    let changes = state.conversation.subscribe();
    futures::stream::unfold((Some(changes), Watching(state)), |(changes, watching)| async move {
        let mut changes = changes?;
        changes.changed().await.ok()?;
        let (exchange, busy) = {
            let conversation = changes.borrow_and_update();
            (conversation.exchanges.last().cloned().unwrap_or_default(), conversation.busy)
        };
        let update = Some(Update::Exchange(Box::new(exchange)));
        let response = pb::WatchConversationResponse { update, ..Default::default() };
        Some((Ok(response), (busy.then_some(changes), watching)))
    })
}

// MARK: Hub 的方法

/// 转发给 Hub 的调用由它回答。
struct FakeHub(Arc<State>);

impl HubForward for FakeHub {
    fn forward(
        &self,
        request: Request<Bytes>,
        _: Priority,
    ) -> BoxFuture<'static, Result<Response<Body>, ConnectError>> {
        let state = self.0.clone();
        Box::pin(async move {
            let path = request.uri().path();
            if let Some(id) = path.strip_prefix("/v1/observations/").and_then(|rest| rest.strip_suffix("/image")) {
                return image(id);
            }
            match path {
                // 收到什么就还回什么：检查大的请求与响应。
                "/amai.v1.ObservationService/ListFrames" => Ok(proto(request.into_body())),
                "/amai.v1.PeopleService/IdentifyPeople" => {
                    state.note("identifying people");
                    tokio::time::sleep(state.behavior().identify_takes).await;
                    state.note("people identified");
                    Ok(proto(Bytes::new()))
                }
                "/amai.v1.PairingService/ListPairingRequests" => {
                    let requests = state.pairing.borrow().iter().map(pairing_request).collect();
                    reply(&hub::ListPairingRequestsResponse { requests, ..Default::default() })
                }
                "/amai.v1.PairingService/ApprovePairingRequest" => {
                    state.note("pairing approved");
                    let code = hub::ApprovePairingRequestResponse {
                        code: "K7QM-3XPD".into(),
                        expires_in_seconds: 300,
                        ..Default::default()
                    };
                    reply(&code)
                }
                "/amai.v1.PairingService/DenyPairingRequest" => {
                    state.note("pairing denied");
                    state.pairing.send_replace(None);
                    reply(&hub::DenyPairingRequestResponse::default())
                }
                _ => Err(ConnectError::unimplemented("the synthetic hub does not know this method")),
            }
        })
    }
}

fn pairing_request(prompt: &PairingPrompt) -> hub::PairingRequest {
    hub::PairingRequest {
        request_id: prompt.request_id.clone(),
        device_name: prompt.device_name.clone(),
        platform: prompt.platform.clone(),
        ..Default::default()
    }
}

fn reply(message: &impl Message) -> Result<Response<Body>, ConnectError> {
    Ok(proto(message.encode_to_vec().into()))
}

fn proto(body: Bytes) -> Response<Body> {
    Response::builder().header("content-type", "application/proto").body(full_body(body)).expect("static headers")
}

/// 一张合成的画面：标识决定颜色。`missing` 没有画面，带着原因。
fn image(id: &str) -> Result<Response<Body>, ConnectError> {
    if id == "missing" {
        let reply = Response::builder().status(404).header("x-amai-image-unavailable", "expired");
        return Ok(reply.body(full_body(Bytes::new())).expect("static headers"));
    }
    const SIDE: u16 = 64;
    let shade = id.bytes().fold(0u8, |sum, byte| sum.wrapping_mul(31).wrapping_add(byte));
    let pixels: Vec<u8> = (0..usize::from(SIDE) * usize::from(SIDE))
        .flat_map(|index| [shade, (index % usize::from(SIDE)) as u8 * 4, (index / usize::from(SIDE)) as u8 * 4])
        .collect();
    let mut jpeg = Vec::new();
    jpeg_encoder::Encoder::new(&mut jpeg, 85)
        .encode(&pixels, SIDE, SIDE, jpeg_encoder::ColorType::Rgb)
        .map_err(|_| ConnectError::internal("jpeg"))?;
    Ok(Response::builder().header("content-type", "image/jpeg").body(full_body(jpeg)).expect("static headers"))
}

/// 单元测试用：没有外壳的 [`Handles`]。
#[cfg(test)]
pub fn no_handles() -> Handles {
    use amai_node_core::node::shell::NoShell;
    Handles { shell: Arc::new(NoShell), updater: Arc::new(NoShell) }
}
