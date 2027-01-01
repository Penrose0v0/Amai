//! 界面看到的 Agent，由常驻连接上的事件累加得到。

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use tokio::sync::watch;
use tokio::time::{Instant, timeout_at};

use super::client::AgentClient;
use super::conversation::Conversation;
use super::endpoint::{AgentEndpoint, AgentError};
use super::link::{Link, LinkEvent, Timing};
use super::turn::Turn;
use super::types::{Answer, Approval, Choice, EventKind, Request, Session, Settings, SettingsChange};

/// 改过设置之后，等它重新开始、重新连上的上限。
const RESTART_LIMIT: Duration = Duration::from_secs(20);

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentStatus {
    /// 没有选用哪一个，或者停用了。
    Stopped,
    /// 正在连接。`failure` 是上一次失败的原因；第一次连接时没有。
    Connecting {
        failure: Option<AgentError>,
    },
    Connected,
}

/// 一次等着回答的询问，来自任何会话。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Question {
    pub session: String,
    /// 那一轮的问题。
    pub prompt: String,
    pub approval: Approval,
}

/// 由谁回答、做事之前问到什么程度。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Answering {
    pub backend: String,
    /// 空：执行层自己的缺省。
    pub model: String,
    pub permissions: String,
    /// 思考强度；空：模型的缺省。
    pub effort: String,
}

/// 可以随意复制，指的是同一个。
#[derive(Clone)]
pub struct Agent(Arc<Shared>);

struct Shared {
    timing: Timing,
    /// 没有连上时，发送之前最多等多久。
    patience: Duration,
    state: Mutex<State>,
    version: watch::Sender<u64>,
}

pub(super) struct State {
    pub(super) client: Option<AgentClient>,
    link: Option<Link>,
    /// 换过几次 Agent：从上一个那里迟到的消息不再理会。
    pub(super) generation: u64,
    status: AgentStatus,
    /// 最近一次连上时的设置；断开之后保留，界面仍然知道在等哪台机器。
    settings: Option<Settings>,
    /// 正在执行的各轮，按会话。
    pub(super) turns: BTreeMap<String, Turn>,
    /// 连上过几次；每次连上、每开始或结束一轮，`changes` 加一。
    pub(super) connections: u64,
    pub(super) changes: u64,
    pub(super) conversation: Conversation,
    /// 新的对话用什么。
    pub(super) choice: Choice,
    /// 提前建好、还没有问过的会话，与建它时的选择。下一段新的对话用它。
    pub(super) prepared: Option<(Choice, Session)>,
}

impl Agent {
    pub fn new(timing: Timing, patience: Duration) -> Self {
        let state = State {
            client: None,
            link: None,
            generation: 0,
            status: AgentStatus::Stopped,
            settings: None,
            turns: BTreeMap::new(),
            connections: 0,
            changes: 0,
            conversation: Conversation::default(),
            choice: Choice::default(),
            prepared: None,
        };
        Self(Arc::new(Shared { timing, patience, state: Mutex::new(state), version: watch::Sender::new(0) }))
    }

    /// 任何一项变了就有新的值；内容用下面的方法读。
    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.0.version.subscribe()
    }

    pub(super) fn read<T>(&self, read: impl FnOnce(&State) -> T) -> T {
        read(&self.0.state.lock().unwrap())
    }

    pub(super) fn update<T>(&self, change: impl FnOnce(&mut State) -> T) -> T {
        let result = change(&mut self.0.state.lock().unwrap());
        self.0.version.send_modify(|version| *version += 1);
        result
    }

    pub(super) fn patience(&self) -> Duration {
        self.0.patience
    }

    pub fn client(&self) -> Option<AgentClient> {
        self.read(|state| state.client.clone())
    }

    pub fn status(&self) -> AgentStatus {
        self.read(|state| state.status.clone())
    }

    pub fn is_connected(&self) -> bool {
        self.read(State::is_connected)
    }

    /// 连上过几次。
    pub fn connections(&self) -> u64 {
        self.read(|state| state.connections)
    }

    pub fn settings(&self) -> Option<Settings> {
        self.read(|state| state.settings.clone())
    }

    /// 按到期的先后。
    pub fn questions(&self) -> Vec<Question> {
        let mut questions = self.read(|state| {
            let each = state.turns.iter().flat_map(|(session, turn)| {
                turn.approvals.iter().map(move |approval| Question {
                    session: session.clone(),
                    prompt: turn.last().said.text.clone(),
                    approval: approval.clone(),
                })
            });
            each.collect::<Vec<_>>()
        });
        questions.sort_by_key(|question| question.approval.expires);
        questions
    }

    pub fn is_running(&self, session: &str) -> bool {
        self.read(|state| state.turns.contains_key(session))
    }

    /// 改用另一个 Agent；`None` 是停用。已经在用的是它时不动。
    pub fn use_endpoint(&self, endpoint: Option<AgentEndpoint>) {
        let old = self.update(|state| {
            if state.client.as_ref().map(AgentClient::endpoint) == endpoint.as_ref() {
                return None;
            }
            state.generation += 1;
            state.client = endpoint.map(AgentClient::new);
            state.settings = None;
            state.turns.clear();
            state.prepared = None;
            state.conversation.show(None);
            let link = state.client.clone().map(|client| self.link(client, state.generation));
            state.status =
                if link.is_some() { AgentStatus::Connecting { failure: None } } else { AgentStatus::Stopped };
            std::mem::replace(&mut state.link, link)
        });
        drop(old);
    }

    fn link(&self, client: AgentClient, generation: u64) -> Link {
        // 连接由这里持有，它只记着怎样回来。
        let agent: Weak<Shared> = Arc::downgrade(&self.0);
        Link::start(client, self.0.timing.clone(), move |event| {
            if let Some(shared) = agent.upgrade() {
                Agent(shared).handle(generation, event);
            }
        })
    }

    /// 没有连上就现在重试，连着就现在确认对方还在（面板打开、从睡眠中醒来时）。
    pub fn retry_now(&self) {
        self.read(|state| state.link.iter().for_each(Link::hurry));
    }

    pub async fn answer(&self, approval: &str, answer: Answer) -> Result<(), AgentError> {
        let request = Request::Answer { approval: approval.to_owned(), answer };
        self.send_request(self.generation(), &request).await?;
        // 决定会作为事件回来；先拿掉，免得按第二次。
        self.update(|state| state.turns.values_mut().for_each(|turn| turn.approvals.retain(|a| a.id != approval)));
        Ok(())
    }

    /// 改 Agent 的设置，等它以新设置重新开始、重新连上。有任务在执行时它拒绝（`busy`）。
    pub async fn change(&self, change: &SettingsChange) -> Result<(), AgentError> {
        let mut versions = self.subscribe();
        let (client, before) = self.read(|state| (state.client.clone(), state.connections));
        client.ok_or(AgentError::NotConnected)?.change(change).await?;
        let deadline = Instant::now() + RESTART_LIMIT;
        while !self.read(|state| state.connections != before && state.is_connected()) {
            let changed = timeout_at(deadline, versions.changed()).await;
            changed.map_err(|_| AgentError::Unreachable("it did not come back"))?.expect("the agent is still here");
        }
        Ok(())
    }

    /// 重新读取设置：在 Agent 那台机器上装好了执行层、登录了之后。
    pub async fn refresh_settings(&self) -> Result<Settings, AgentError> {
        let generation = self.generation();
        let fresh = self.client().ok_or(AgentError::NotConnected)?.settings().await?;
        self.update(|state| {
            if state.generation == generation {
                state.settings = Some(fresh.clone());
            }
        });
        Ok(fresh)
    }

    pub(super) fn generation(&self) -> u64 {
        self.read(|state| state.generation)
    }

    /// 经常驻连接发给第 `generation` 个 Agent；已经换了别的就不发。
    pub(super) async fn send_request(&self, generation: u64, request: &Request) -> Result<(), AgentError> {
        let requests = self.read(|state| {
            let link = state.link.as_ref().filter(|_| state.generation == generation);
            link.map(Link::requests)
        });
        requests.ok_or(AgentError::NotConnected)?.send(request).await
    }

    /// 等到连上：刚从睡眠中醒来、刚改过设置时马上就好。等不到时是连不上的原因。
    pub(super) async fn connected(&self, patience: Duration) -> Result<(), AgentError> {
        if self.is_connected() {
            return Ok(());
        }
        let mut versions = self.subscribe();
        self.retry_now();
        let deadline = Instant::now() + patience;
        loop {
            let failure = match self.status() {
                AgentStatus::Connected => return Ok(()),
                AgentStatus::Stopped => return Err(AgentError::NotConnected),
                AgentStatus::Connecting { failure } => failure,
            };
            // 等也没有用，要重新配对。
            if let Some(failure) = failure.clone().filter(AgentError::needs_pairing) {
                return Err(failure);
            }
            if timeout_at(deadline, versions.changed()).await.is_err() {
                return Err(failure.unwrap_or(AgentError::Unreachable("timed out")));
            }
        }
    }

    fn handle(&self, generation: u64, event: LinkEvent) {
        self.update(|state| {
            if state.generation != generation {
                return;
            }
            match event {
                LinkEvent::Lost(failure) => {
                    state.status = AgentStatus::Connecting { failure: Some(failure) };
                    // 断开之后在这里答不了。还等着的，重新连上时会再说一遍。
                    state.turns.values_mut().for_each(|turn| turn.approvals.clear());
                }
                LinkEvent::Connected(settings, hello) => {
                    state.status = AgentStatus::Connected;
                    if state.settings.as_ref() != Some(&settings) {
                        // 它是照以前的缺省建的。
                        state.prepared = None;
                    }
                    state.settings = Some(settings);
                    state.connections += 1;
                    state.changes += 1;
                    let running = hello.running.into_iter();
                    let turns = running.map(|(session, events)| {
                        (session, Turn::from_events(events.into_iter().map(|event| event.kind)))
                    });
                    state.turns = turns.collect();
                    self.refresh_conversation(state);
                }
                LinkEvent::Event(event) => self.handle_event(state, &event.session, event.kind),
            }
        });
    }

    fn handle_event(&self, state: &mut State, session: &str, event: EventKind) {
        match &event {
            EventKind::Rejected(problem) => return state.rejected(session, problem.clone()),
            EventKind::Started(said) => {
                state.changes += 1;
                state.turns.insert(session.to_owned(), Turn::default());
                self.accepted(state, session, said);
            }
            EventKind::Waiting(said) => self.accepted(state, session, said),
            EventKind::Added(_) | EventKind::Done(..) => state.changes += 1,
            _ => {}
        }
        // 连上之后开始的一轮都有 `started`；没有的说的是已经结束的。
        let Some(turn) = state.turns.get_mut(session) else { return };
        turn.apply(event);
        let turn = if turn.is_running { turn.clone() } else { state.turns.remove(session).expect("just found") };
        self.show_turn(state, session, &turn);
    }
}

impl State {
    /// 选过的里面现在用得了的。
    pub(super) fn usable_choice(&self) -> Choice {
        self.settings.as_ref().map(|settings| settings.usable(&self.choice)).unwrap_or_default()
    }

    /// 回答下一个问题的。没有连上过时是空的。
    pub(super) fn answering(&self, session: Option<&Session>) -> Answering {
        if let Some(Session { backend, model, permissions, effort, .. }) = session.cloned() {
            return Answering { backend, model, permissions, effort };
        }
        let Some(settings) = &self.settings else { return Answering::default() };
        let choice = self.usable_choice();
        let model = || {
            let default = settings.backends.iter().find(|backend| backend.name == settings.default_backend)?;
            default.model.clone()
        };
        Answering {
            model: if choice.backend.is_some() { choice.model } else { model() }.unwrap_or_default(),
            backend: choice.backend.unwrap_or_else(|| settings.default_backend.clone()),
            permissions: choice.permissions.unwrap_or_else(|| settings.permissions.clone()),
            effort: choice.effort.unwrap_or_default(),
        }
    }

    pub(super) fn is_connected(&self) -> bool {
        self.status == AgentStatus::Connected
    }
}
