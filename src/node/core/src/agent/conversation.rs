//! 面板里的一段对话。以 Agent 保存的消息为准，加上正在执行的一轮和还没有得到确认的一条。
//!
//! 换到别的对话、断线都不影响正在执行的一轮：它属于 Agent。

use std::future::Future;
use std::sync::Arc;

use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

use super::client::AgentClient;
use super::endpoint::AgentError;
use super::state::{Agent, Answering, State};
use super::turn::Turn;
use super::types::{Attachment, Choice, MemorySource, Message, Problem, Request, Session, Tool};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExchangeStatus {
    /// 还没有得到 Agent 的确认。
    Sending,
    Running,
    Complete,
    /// 中断：有多少算多少。
    Interrupted,
    /// 没有得到回答。
    Failed,
}

/// 一问一答。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Exchange {
    /// 在这个进程里不变。
    pub id: Uuid,
    pub question: String,
    pub answer: String,
    pub status: ExchangeStatus,
    pub sources: Vec<MemorySource>,
    /// 工具调用与没有得到允许的操作。Agent 不保存它们：只有在这里看着执行的一轮才有。
    pub tools: Vec<Tool>,
    pub denied: Vec<String>,
    pub problem: Option<Problem>,
}

impl Exchange {
    pub fn new(question: impl Into<String>, status: ExchangeStatus) -> Self {
        Self {
            id: Uuid::new_v4(),
            question: question.into(),
            answer: String::new(),
            status,
            sources: Vec::new(),
            tools: Vec::new(),
            denied: Vec::new(),
            problem: None,
        }
    }

    fn take_turn(&mut self, turn: &Turn) {
        self.answer.clone_from(&turn.text);
        self.tools.clone_from(&turn.tools);
        self.denied.clone_from(&turn.denied);
        self.problem.clone_from(&turn.problem);
        if turn.is_running {
            self.status = ExchangeStatus::Running;
        } else if let Some(message) = &turn.message {
            self.take_message(message);
        } else {
            let canceled = turn.problem.as_ref().is_some_and(|problem| problem.code == "canceled");
            self.status = if canceled { ExchangeStatus::Interrupted } else { ExchangeStatus::Failed };
        }
    }

    fn take_message(&mut self, message: &Message) {
        if message.role == "assistant" {
            self.answer.clone_from(&message.text);
        }
        self.sources.clone_from(&message.sources);
        self.status = match message.status.as_str() {
            "complete" => ExchangeStatus::Complete,
            "failed" => ExchangeStatus::Failed,
            _ => ExchangeStatus::Interrupted,
        };
    }
}

/// 问题没有被执行的原因。
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum SendError {
    /// 用户自己撤回了。
    #[error("withdrawn")]
    Canceled,
    #[error(transparent)]
    Agent(#[from] AgentError),
}

/// 正在发送的一条。
struct Sending {
    is_retry: bool,
    is_canceled: Arc<CancellationToken>,
    /// 已经发出，等 Agent 确认；从第几次连接发出的。
    sent: Option<(u64, oneshot::Sender<Result<(), SendError>>)>,
}

impl Sending {
    fn settle(self, result: Result<(), SendError>) {
        if let Some((_, confirm)) = self.sent {
            // 问的人可能已经不等了。
            let _ = confirm.send(result);
        }
    }

    fn is(&self, other: &Arc<CancellationToken>) -> bool {
        Arc::ptr_eq(&self.is_canceled, other)
    }
}

#[derive(Default)]
pub(super) struct Conversation {
    /// 还没有问过时没有，第一次发送时创建。
    session: Option<Session>,
    is_loading: bool,
    history: Vec<Arc<Exchange>>,
    /// 正在发送或执行的一问一答，在 `history` 之后。
    current: Option<Arc<Exchange>>,
    /// 正在重新生成：`history` 的最后一问一答将被替换。
    replaces_last: bool,
    sending: Option<Sending>,
}

impl Conversation {
    pub(super) fn show(&mut self, session: Option<Session>) {
        // 正在发送的一条照样送到原来的对话里。
        if let Some(sending) = self.sending.take() {
            sending.settle(Ok(()));
        }
        *self = Self { session, ..Self::default() };
    }

    /// 从已经断开的连接发出、还没有得到确认的一条。
    fn has_unconfirmed(&self, connections: u64) -> bool {
        let sent = self.sending.as_ref().and_then(|sending| sending.sent.as_ref());
        sent.is_some_and(|(connection, _)| *connection < connections)
    }

    /// 没有执行的问题从对话里拿掉。
    fn remove_current(&mut self) {
        self.current = None;
        self.replaces_last = false;
    }
}

/// 一段对话现在的样子。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Chat {
    pub session: Option<Session>,
    pub is_loading: bool,
    pub exchanges: Vec<Arc<Exchange>>,
    /// 正在发送或执行。
    pub is_busy: bool,
    pub answering: Answering,
}

impl Agent {
    pub fn chat(&self) -> Chat {
        self.read(|state| {
            let conversation = &state.conversation;
            let mut exchanges = conversation.history.clone();
            if conversation.replaces_last {
                exchanges.pop();
            }
            exchanges.extend(conversation.current.clone());
            Chat {
                session: conversation.session.clone(),
                is_loading: conversation.is_loading,
                exchanges,
                is_busy: conversation.current.is_some(),
                answering: state.answering(conversation.session.as_ref()),
            }
        })
    }

    /// 正在发送或执行。
    pub fn is_busy(&self) -> bool {
        self.read(|state| state.conversation.current.is_some())
    }

    // MARK: 切换对话

    pub fn start_new(&self) {
        self.update(|state| state.conversation.show(None));
    }

    pub async fn open(&self, session: Session) -> Result<(), AgentError> {
        let client = self.client().ok_or(AgentError::NotConnected)?;
        let id = session.id.clone();
        self.update(|state| {
            state.conversation.show(Some(session));
            state.conversation.is_loading = true;
        });
        let loaded = self.reload(&id, &client).await;
        self.update(|state| {
            if state.is_showing(&id) {
                state.conversation.is_loading = false;
            }
        });
        loaded
    }

    // MARK: 由谁回答

    /// 之后新的对话用什么。
    pub fn prepare(&self, choice: Choice) {
        self.update(|state| state.choice = choice);
    }

    /// 换由谁回答、问到什么程度，从这段对话的下一个问题起。
    pub async fn choose(&self, choice: Choice) -> Result<(), AgentError> {
        let shown = self.update(|state| {
            let Some(session) = &state.conversation.session else {
                state.choice.merge(choice.clone());
                return None;
            };
            Some((session.id.clone(), state.client.clone(), state.generation))
        });
        let Some((id, client, generation)) = shown else { return Ok(()) };
        let changed = client.ok_or(AgentError::NotConnected)?.change_session(&id, &choice).await?;
        self.update(|state| {
            if state.generation == generation && state.is_showing(&id) {
                state.conversation.session = Some(changed);
            }
        });
        Ok(())
    }

    // MARK: 提前准备

    /// 用户多半要提问了：让 Agent 先启动执行层，打字的时间就用来等它。新的对话连会话也先建好。
    pub async fn get_ready(&self) -> Result<(), AgentError> {
        self.connected(self.patience()).await?;
        let (client, generation, shown, prepared, choice) = self.update(|state| {
            let shown = state.conversation.session.as_ref().map(|session| session.id.clone());
            let choice = state.usable_choice();
            // 等回答的时候不留在原处：这时发出的问题要是用上了它，之后就不能再当作没有问过的。
            let prepared = if shown.is_none() { state.prepared.take() } else { None };
            (state.client.clone(), state.generation, shown, prepared, choice)
        });
        let client = client.ok_or(AgentError::NotConnected)?;
        if let Some(shown) = shown {
            return client.warm(Some(&shown), &choice).await.map(drop);
        }
        let prepared = prepared.filter(|(made_for, _)| *made_for == choice).map(|(_, session)| session.id);
        let session = client.warm(prepared.as_deref(), &choice).await?;
        self.update(|state| {
            if state.generation == generation {
                state.prepared = Some((choice, session));
            }
        });
        Ok(())
    }

    /// 新的对话的会话：有提前建好的就用它。
    async fn new_session(&self, client: &AgentClient) -> Result<Session, AgentError> {
        let (choice, prepared) = self.update(|state| (state.usable_choice(), state.prepared.take()));
        match prepared {
            Some((made_for, session)) if made_for == choice => Ok(session),
            Some((made_for, session)) if choice.replaces(&made_for) => {
                client.change_session(&session.id, &choice).await
            }
            _ => client.create_session(&choice).await,
        }
    }

    // MARK: 发送与中断

    /// 问一个问题，等到 Agent 开始执行。失败时它没有被执行，界面把文字还给用户。
    ///
    /// `retry` 替换最后一问一答。`attach` 读取用户正在看的内容；这时问题已经显示出来。
    /// 不能中途丢弃这个 future：对话会停在"正在发送"。
    pub async fn send(
        &self,
        text: String,
        retry: bool,
        attach: impl Future<Output = Attachment>,
    ) -> Result<(), SendError> {
        let is_canceled = Arc::new(CancellationToken::new());
        let begun = self.update(|state| {
            let client = state.client.clone()?;
            let conversation = &mut state.conversation;
            if conversation.current.is_some() {
                return None;
            }
            let is_retry = retry && !conversation.history.is_empty();
            conversation.sending = Some(Sending { is_retry, is_canceled: is_canceled.clone(), sent: None });
            conversation.current = Some(Arc::new(Exchange::new(&text, ExchangeStatus::Sending)));
            conversation.replaces_last = is_retry;
            let target = conversation.session.as_ref().map(|session| session.id.clone());
            Some((client, state.generation, is_retry, target))
        });
        let (client, generation, retry, target) = begun.ok_or(AgentError::NotConnected)?;
        let request = |session, attachment| Request::Prompt { session, text, retry, attachment };
        let result = self.deliver(&client, generation, &is_canceled, target, request, attach).await;
        if result.is_err() {
            self.update(|state| {
                if state.conversation.sending.as_ref().is_some_and(|sending| sending.is(&is_canceled)) {
                    state.conversation.sending = None;
                    self.withdraw(state);
                }
            });
        }
        result
    }

    async fn deliver(
        &self,
        client: &AgentClient,
        generation: u64,
        mine: &Arc<CancellationToken>,
        target: Option<String>,
        request: impl FnOnce(String, Attachment) -> Request,
        attach: impl Future<Output = Attachment>,
    ) -> Result<(), SendError> {
        let check = || if mine.is_cancelled() { Err(SendError::Canceled) } else { Ok(()) };
        let ready = async {
            let attachment = attach.await;
            self.connected(self.patience()).await.map(|()| attachment)
        };
        let attachment = mine.run_until_cancelled(ready).await.ok_or(SendError::Canceled)??;
        let target = match target {
            Some(target) => target,
            None => {
                let created = self.new_session(client).await?;
                let target = created.id.clone();
                self.update(|state| {
                    if state.conversation.sending.as_ref().is_some_and(|sending| sending.is(mine)) {
                        state.conversation.session = Some(created);
                    }
                });
                target
            }
        };
        check()?;
        let request = request(target, attachment);
        let (confirm, confirmed) = oneshot::channel();
        let is_shown = self.update(|state| {
            let connections = state.connections;
            let sending = state.conversation.sending.as_mut().filter(|sending| sending.is(mine));
            sending.map(|sending| sending.sent = Some((connections, confirm))).is_some()
        });
        if !is_shown {
            // 已经换到别的对话：送到原来的就好，不等它开始。
            check()?;
            return Ok(self.send_request(generation, &request).await?);
        }
        // 别的错误说不清到了没有：重新连上之后看 Agent 上有没有它。
        if self.send_request(generation, &request).await == Err(AgentError::NotConnected) {
            return Err(AgentError::NotConnected.into());
        }
        confirmed.await.unwrap_or(Ok(()))
    }

    /// 中断正在执行的一轮。还没有交给 Agent 的问题直接撤回：`send` 得到 [`SendError::Canceled`]。
    pub async fn cancel(&self) -> Result<(), AgentError> {
        let running = self.update(|state| {
            state.conversation.current.as_ref()?;
            let is_connected = state.is_connected();
            let Some(sending) = &mut state.conversation.sending else {
                let session = state.conversation.session.as_ref()?;
                return Some((state.generation, session.id.clone()));
            };
            sending.is_canceled.cancel();
            // 已经发出的，等它开始再中断。连接断了就不等：它要是到了，重新连上时会显示出来。
            if sending.sent.is_none() || !is_connected {
                let sending = state.conversation.sending.take().expect("just found");
                self.withdraw(state);
                sending.settle(Err(SendError::Canceled));
            }
            None
        });
        match running {
            Some((generation, session)) => self.send_request(generation, &Request::Cancel { session }).await,
            None => Ok(()),
        }
    }

    /// 没有执行的问题从对话里拿掉。别的客户端正在这段对话里执行时，显示那一轮。
    fn withdraw(&self, state: &mut State) {
        state.conversation.remove_current();
        let Some(id) = state.conversation.session.as_ref().map(|session| session.id.clone()) else { return };
        if let Some(turn) = state.turns.get(&id).cloned() {
            self.show_turn(state, &id, &turn);
        }
    }

    // MARK: 来自连接的消息

    /// 会话 `id` 的一轮有了变化。
    pub(super) fn show_turn(&self, state: &mut State, id: &str, turn: &Turn) {
        if !state.is_showing(id) {
            return;
        }
        if let Some(sending) = &state.conversation.sending {
            let is_mine = state.conversation.current.as_ref().is_some_and(|current| current.question == turn.prompt);
            // 不是这一条：别的客户端抢先了，这一条会被拒绝。
            if sending.sent.is_none() || !is_mine {
                return;
            }
            self.begin(state);
        }
        state.conversation.show_running(turn);
        if !turn.is_running {
            let finished = state.conversation.current.take();
            state.conversation.history.extend(finished);
            // 以保存下来的为准：别的客户端可能重新生成了最后一轮，断开期间也可能漏了什么。
            self.refresh_conversation(state);
        }
    }

    /// Agent 开始执行正在发送的这一条。
    fn begin(&self, state: &mut State) {
        let Some(sending) = state.conversation.sending.take() else { return };
        if sending.is_retry {
            state.conversation.history.pop();
        }
        state.conversation.replaces_last = false;
        if sending.is_canceled.is_cancelled()
            && let Some(session) = state.conversation.session.as_ref().map(|session| session.id.clone())
        {
            let (agent, generation) = (self.clone(), state.generation);
            // 送不到就是断开了，那时它照常执行，用户可以再停一次。
            tokio::spawn(async move { drop(agent.send_request(generation, &Request::Cancel { session }).await) });
        }
        sending.settle(Ok(()));
    }

    /// 重新读取：断开期间可能执行完了、被别的客户端接着用了，或者刚才那一条根本没有到。
    pub(super) fn refresh_conversation(&self, state: &State) {
        let (Some(session), Some(client)) = (&state.conversation.session, &state.client) else { return };
        let (agent, id, client) = (self.clone(), session.id.clone(), client.clone());
        tokio::spawn(async move {
            let Err(error) = agent.reload(&id, &client).await else { return };
            agent.update(|state| {
                if state.is_showing(&id) && state.conversation.has_unconfirmed(state.connections) {
                    agent.fail_sending(state, error);
                }
            });
        });
    }

    fn fail_sending(&self, state: &mut State, error: AgentError) {
        if let Some(sending) = state.conversation.sending.take() {
            self.withdraw(state);
            sending.settle(Err(error.into()));
        }
    }

    async fn reload(&self, id: &str, client: &AgentClient) -> Result<(), AgentError> {
        let generation = self.generation();
        loop {
            let seen = self.read(|state| state.changes);
            let messages = client.messages(id).await?;
            let done = self.update(|state| {
                if state.generation != generation || !state.is_showing(id) {
                    return true;
                }
                // 读取的时候又开始或结束了一轮：读到的可能是一半。
                if state.changes != seen {
                    return false;
                }
                self.merge(state, id, &messages);
                true
            });
            if done {
                return Ok(());
            }
        }
    }

    /// 用 Agent 保存的消息更新显示的对话。
    fn merge(&self, state: &mut State, id: &str, messages: &[Message]) {
        let turn = state.turns.get(id).cloned();
        let conversation = &mut state.conversation;
        let has_unconfirmed = conversation.has_unconfirmed(state.connections);
        let mut saved = exchanges(messages);
        // 正在执行的一问由事件给出。
        let is_pending = messages.last().is_some_and(|message| message.status == "pending");
        if is_pending && (turn.is_some() || (conversation.sending.is_some() && !has_unconfirmed)) {
            saved.pop();
        }
        // 没有变的沿用原来的：标识不变，工具调用的记录也还在。
        for (saved, known) in saved.iter_mut().zip(&conversation.history) {
            if known.question == saved.question && known.answer == saved.answer {
                *saved = known.clone();
            }
        }
        if has_unconfirmed && let Some(question) = conversation.current.as_ref().map(|current| &current.question) {
            let is_new = !saved.iter().map(|saved| saved.id).eq(conversation.history.iter().map(|known| known.id));
            let is_saved = is_new && saved.last().is_some_and(|last| last.question == *question);
            if !is_saved && turn.as_ref().is_none_or(|turn| turn.prompt != *question) {
                return self.fail_sending(state, AgentError::Unreachable("closed before it arrived"));
            }
            self.begin(state);
        }
        let conversation = &mut state.conversation;
        conversation.history = saved;
        if conversation.sending.is_some() {
            return;
        }
        match turn {
            Some(turn) => conversation.show_running(&turn),
            None => conversation.current = None,
        }
    }
}

impl Conversation {
    /// 当前的一问一答就是正在执行的这一轮。
    fn show_running(&mut self, turn: &Turn) {
        if self.current.as_ref().is_none_or(|current| current.question != turn.prompt) {
            self.current = Some(Arc::new(Exchange::new(&turn.prompt, ExchangeStatus::Running)));
        }
        if let Some(current) = &mut self.current {
            Arc::make_mut(current).take_turn(turn);
        }
    }
}

impl State {
    fn is_showing(&self, id: &str) -> bool {
        self.conversation.session.as_ref().is_some_and(|session| session.id == id)
    }

    /// 正在发送的一条没有执行。
    pub(super) fn rejected(&mut self, id: &str, problem: Problem) {
        if !self.is_showing(id) {
            return;
        }
        let sent = self.conversation.sending.as_mut().and_then(|sending| sending.sent.take());
        if let Some((_, confirm)) = sent {
            let _ = confirm.send(Err(AgentError::Refused(problem).into()));
        }
    }
}

fn exchanges(messages: &[Message]) -> Vec<Arc<Exchange>> {
    let mut exchanges: Vec<Exchange> = Vec::new();
    for message in messages {
        if message.role == "user" {
            exchanges.push(Exchange::new(&message.text, ExchangeStatus::Interrupted));
        }
        if let Some(last) = exchanges.last_mut() {
            last.take_message(message);
        }
    }
    exchanges.into_iter().map(Arc::new).collect()
}
