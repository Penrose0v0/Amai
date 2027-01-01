//! 助手面板：开着没有、用户正在看哪个窗口、面板的选项，以及面板里的对话（[`conversation`]）。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::node as pb;
use tokio::sync::{Notify, watch};
use tokio_util::sync::CancellationToken;

use super::agent::ChosenAgent;
use super::screen_context::{SCREEN_MAX_AGE, ScreenReader, egress_context, has_selection};
use crate::perception::live::{FocusSnapshot, LiveContextError, ScreenScope};
use conversation::{Prepared, Talk};

pub mod conversation;

pub use conversation::{Asked, AssistantHub, Question};

/// 面板开着时看一次焦点的间隔。换了应用另有通知；同一个应用里换窗口、换标签页、换选区只能这样发现。
const FOCUS_INTERVAL: Duration = Duration::from_millis(1500);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PanelOptions {
    /// 失去焦点时不自动收起。
    pub pinned: bool,
    /// 每条消息都带上当前窗口的截图。用户打开它就是对截图的授权；默认关闭，保持最后一次的选择。
    pub attach_screen: bool,
}

pub struct AssistantOptions {
    pub reader: ScreenReader,
    pub panel: PanelOptions,
    pub chosen: Arc<ChosenAgent>,
    pub hub: Arc<dyn AssistantHub>,
    /// 用户输入的文字要不要也检查（Hub 的设置）。
    pub screens_input: Box<dyn Fn() -> bool + Send + Sync>,
}

pub struct Assistant {
    reader: ScreenReader,
    chosen: Arc<ChosenAgent>,
    hub: Arc<dyn AssistantHub>,
    screens_input: Box<dyn Fn() -> bool + Send + Sync>,
    talk: Mutex<Talk>,
    prepared: Mutex<Prepared>,
    talk_version: watch::Sender<u64>,
    panel: watch::Sender<pb::PanelState>,
    /// 打开面板时读到的、只能经复制得到的选区：下一条消息用它，不重新读取（控件树看不到它）。
    handed_over: Mutex<Option<FocusSnapshot>>,
    /// 上次看到的应用、窗口与选区：换了才重新准备屏幕上的文字。
    seen: Mutex<Option<Seen>>,
    /// 前台应用换了：不等下一次轮询。
    focus_changed: Notify,
}

#[derive(PartialEq, Eq)]
struct Seen {
    app_name: Option<String>,
    window_title: Option<String>,
    selected_text: Option<String>,
}

impl Assistant {
    pub fn new(options: AssistantOptions) -> Arc<Self> {
        let AssistantOptions { reader, panel, chosen, hub, screens_input } = options;
        let panel = pb::PanelState { pinned: panel.pinned, attach_screen: panel.attach_screen, ..Default::default() };
        Arc::new(Self {
            reader,
            chosen,
            hub,
            screens_input,
            talk: Mutex::default(),
            prepared: Mutex::default(),
            talk_version: watch::Sender::new(0),
            panel: watch::Sender::new(panel),
            handed_over: Mutex::default(),
            seen: Mutex::default(),
            focus_changed: Notify::new(),
        })
    }

    pub fn watch_panel(&self) -> watch::Receiver<pb::PanelState> {
        self.panel.subscribe()
    }

    /// 有回答正在生成。
    fn is_answering(&self) -> bool {
        self.chosen.agent().is_busy()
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
        // 早于读焦点：换新对话时会丢掉以前交接的选区。
        self.start_new_if_idle();
        self.get_agent_ready();
        let focus = self.reader.live.focus_for_opening().await;
        // 上一次交接过来、没有用上的选区多半早已不是当前的选区。
        *self.handed_over.lock().unwrap() = (focus.selection_is_copied && has_selection(&focus)).then(|| focus.clone());
        self.show_focus(&focus);
    }

    /// 启动执行层要几秒，用户打字的时候就让它启动。不等它，也不为它报错：真有问题时，提问会说明。
    fn get_agent_ready(&self) {
        if self.chosen.cannot_ask().is_some() || self.is_answering() {
            return;
        }
        let agent = self.chosen.agent().clone();
        tokio::spawn(async move {
            if let Err(error) = agent.get_ready().await {
                tracing::debug!(target: "agent", %error, "the agent was not started ahead of the question");
            }
        });
    }

    pub fn did_open(&self) {
        // 确认 Agent 还连着，不等到用户问了才发现。
        self.chosen.agent().retry_now();
        self.panel.send_modify(|panel| {
            panel.visible = true;
            panel.shown_count += 1;
        });
    }

    pub fn did_close(&self) {
        self.remember_closing();
        self.panel.send_modify(|panel| panel.visible = false);
    }

    /// 前台应用换了。
    pub fn frontmost_changed(&self) {
        self.focus_changed.notify_one();
    }

    /// 面板开着时跟着用户的焦点，并在用户打字的时候先读好屏幕（发送时屏幕没有变就直接用），直到取消。
    pub async fn run(&self, cancel: CancellationToken) {
        let mut panel = self.panel.subscribe();
        loop {
            tokio::select! {
                () = cancel.cancelled() => return,
                visible = panel.wait_for(|panel| panel.visible) => if visible.is_err() { return },
            }
            self.warm_up().await;
            while self.panel.borrow().visible {
                tokio::select! {
                    () = cancel.cancelled() => return,
                    () = tokio::time::sleep(FOCUS_INTERVAL) => {}
                    () = self.focus_changed.notified() => {}
                }
                let should_read = self.panel.borrow().visible && self.handed_over.lock().unwrap().is_none();
                // 读焦点很便宜，识别屏幕上的文字不便宜：换了应用、窗口或选区才重新准备。
                if should_read && self.show_focus(&self.reader.live.focus().await) {
                    self.warm_up().await;
                }
            }
        }
    }

    /// 读一次屏幕上的文字，顺便知道会不会被隐私规则拦下。
    async fn warm_up(&self) {
        if self.chosen.cannot_ask().is_some() || self.is_answering() {
            return;
        }
        match self.reader.live.screen_text(ScreenScope::FocusedWindow, SCREEN_MAX_AGE).await {
            Ok(_) => self.show_blocked(false),
            Err(LiveContextError::Blocked(_)) => self.show_blocked(true),
            Err(_) => {}
        }
    }

    fn show_blocked(&self, is_blocked: bool) {
        self.panel.send_if_modified(|panel| {
            let focus = panel.focus.get_or_insert_default();
            std::mem::replace(&mut focus.screen_blocked, is_blocked) != is_blocked
        });
    }

    /// 返回应用、窗口或选区换了没有。
    fn show_focus(&self, focus: &FocusSnapshot) -> bool {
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
        let seen = Some(Seen {
            app_name: focus.app_name.clone(),
            window_title: focus.window_title.clone(),
            selected_text: focus.selected_text.clone().filter(|text| !text.is_empty()),
        });
        let mut last = self.seen.lock().unwrap();
        let has_changed = *last != seen;
        *last = seen;
        has_changed
    }
}

/// 连着假的 Agent、看着假的屏幕的助手。
#[cfg(test)]
pub(crate) mod testing {
    use std::collections::BTreeMap;
    use std::sync::atomic::{AtomicBool, Ordering};

    use amai_contract::hub;
    use futures::future::BoxFuture;
    use tokio::time::Instant;

    use super::*;
    use crate::agent::testing::FakeAgent;
    use crate::agent::{Agent, Timing};
    use crate::clock::ManualClock;
    use crate::hub::errors::{HubError, HubTransportError};
    use crate::hub::testing::MemorySecrets;
    use crate::node::agent::ChosenAgentOptions;
    use crate::node::agent::connection::Connection;
    use crate::node::screen_context::testing::{FakeLive, at, reader};
    use crate::node::shell::RecordingShell;
    use crate::preferences::MemoryPreferences;

    /// 以前的内置助手留下的对话。
    #[derive(Default)]
    pub struct Archive {
        pub transcripts: Mutex<BTreeMap<String, Vec<hub::AssistantMessage>>>,
        pub name: Mutex<Option<String>>,
        pub is_gone: AtomicBool,
    }

    impl Archive {
        fn read<T: Send + 'static>(
            &self,
            read: impl FnOnce(&mut BTreeMap<String, Vec<hub::AssistantMessage>>) -> T,
        ) -> BoxFuture<'static, Result<T, HubError>> {
            let result = match self.is_gone.load(Ordering::SeqCst) {
                true => Err(HubTransportError::Closed.into()),
                false => Ok(read(&mut self.transcripts.lock().unwrap())),
            };
            Box::pin(std::future::ready(result))
        }
    }

    impl AssistantHub for Archive {
        fn sessions(&self, _: usize) -> BoxFuture<'static, Result<Vec<hub::AssistantSessionSummary>, HubError>> {
            let summary = |(id, messages): (&String, &Vec<hub::AssistantMessage>)| hub::AssistantSessionSummary {
                id: id.clone(),
                title: messages[0].text.clone(),
                update_time: messages[0].create_time.clone(),
                ..Default::default()
            };
            self.read(|transcripts| transcripts.iter().map(summary).collect())
        }

        fn transcript(&self, session: String) -> BoxFuture<'static, Result<Vec<hub::AssistantMessage>, HubError>> {
            self.read(move |transcripts| transcripts[&session].clone())
        }

        fn delete(&self, session: String) -> BoxFuture<'static, Result<(), HubError>> {
            self.read(move |transcripts| transcripts.retain(|id, _| !session.is_empty() && *id != session))
        }

        fn device_name(&self) -> BoxFuture<'static, Result<Option<String>, HubError>> {
            let name = self.name.lock().unwrap().clone();
            Box::pin(std::future::ready(Ok(name)))
        }
    }

    pub struct Fixture {
        pub assistant: Arc<Assistant>,
        pub chosen: Arc<ChosenAgent>,
        pub live: Arc<FakeLive>,
        pub clock: Arc<ManualClock>,
        pub archive: Arc<Archive>,
        pub shell: Arc<RecordingShell>,
        pub screens_input: Arc<AtomicBool>,
    }

    impl Fixture {
        /// `agent`：装在这台设备上并且启用了的。
        pub fn new(agent: Option<&FakeAgent>) -> Self {
            let preferences = Arc::new(MemoryPreferences::default());
            if agent.is_some() {
                Connection::save(Some(&Connection::local()), &*preferences).unwrap();
            }
            let shell = Arc::new(RecordingShell::default());
            let options = ChosenAgentOptions {
                local: agent.map(FakeAgent::local),
                preferences,
                secrets: Arc::new(MemorySecrets::default()),
                secret_service: "com.amai.node-test.agent".into(),
                device_name: "Test Device".into(),
                local_addresses: Arc::new(Vec::new),
                shell: shell.clone(),
            };
            let timing = Timing { backoff: vec![Duration::from_millis(100)], ..Timing::default() };
            let chosen = ChosenAgent::new(Agent::new(timing, Duration::from_secs(5)), options);
            if agent.is_some() {
                chosen.start();
            }
            let live = Arc::new(FakeLive::new(Vec::new()));
            let (archive, clock) = (Arc::new(Archive::default()), Arc::new(ManualClock::new(at())));
            let screens_input = Arc::new(AtomicBool::new(true));
            let assistant = Assistant::new(AssistantOptions {
                reader: ScreenReader { clock: clock.clone(), ..reader(live.clone(), Arc::default()) },
                panel: PanelOptions::default(),
                chosen: chosen.clone(),
                hub: archive.clone(),
                screens_input: Box::new({
                    let screens_input = screens_input.clone();
                    move || screens_input.load(Ordering::SeqCst)
                }),
            });
            Self { assistant, chosen, live, clock, archive, shell, screens_input }
        }

        pub async fn idle(&self) {
            until("the answer", || !self.assistant.is_answering()).await;
        }
    }

    pub async fn until(what: &str, mut condition: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(20);
        while !condition() {
            assert!(Instant::now() < deadline, "timed out waiting for: {what}");
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::Ordering;

    use super::testing::{Fixture, until};
    use super::*;
    use crate::agent::testing::FakeAgent;
    use crate::node::screen_context::testing::focus;

    #[tokio::test(start_paused = true)]
    async fn the_focus_is_followed_only_while_the_panel_is_open() {
        let Fixture { assistant, live, .. } = Fixture::new(None);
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

    /// 用户还没有打完字，就已经知道窗口会不会被隐私规则拦下。
    #[tokio::test]
    async fn the_screen_is_read_when_the_panel_opens_and_when_the_window_changes() {
        let agent = FakeAgent::start().await;
        let fixture = Fixture::new(Some(&agent));
        let Fixture { assistant, live, .. } = &fixture;
        let block = |reason: &str| *live.text.lock().unwrap() = Err(LiveContextError::Blocked(reason.into()));
        block("a private window");
        let running = tokio::spawn({
            let assistant = assistant.clone();
            async move { assistant.run(CancellationToken::new()).await }
        });
        until("connected", || fixture.chosen.agent().is_connected()).await;
        assistant.will_open().await;
        assistant.did_open();
        let is_blocked = || assistant.panel.borrow().focus.as_option().is_some_and(|focus| focus.screen_blocked);
        until("blocked", is_blocked).await;
        *live.text.lock().unwrap() = Ok("nothing private".into());
        *live.focus.lock().unwrap() = focus("Notes", "Another page", None);
        assistant.frontmost_changed();
        until("not blocked", || !is_blocked()).await;
        running.abort();
    }

    #[tokio::test]
    async fn options_are_published_once_per_change() {
        let Fixture { assistant, .. } = Fixture::new(None);
        let mut panel = assistant.watch_panel();
        assistant.set_options(PanelOptions { pinned: true, attach_screen: false });
        assert!(panel.has_changed().unwrap());
        assert!(panel.borrow_and_update().pinned);
        assistant.set_options(PanelOptions { pinned: true, attach_screen: false });
        assert!(!panel.has_changed().unwrap());
    }
}
