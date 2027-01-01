//! 面板里的对话。由 Amai Agent 执行并保存（ADR-0030）；以前的内置助手留下的在 Hub 上，只能查看与删除。
//!
//! 随问题交给 Agent 的屏幕上下文与截图都先在这台设备上检查过（[`ScreenReader`](crate::node::screen_context::ScreenReader)），
//! 只用于那一轮，Agent 不保存。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub;
use amai_contract::node as pb;
use futures::future::BoxFuture;
use jiff::{SignedDuration, Timestamp};
use tokio::sync::watch;

use super::Assistant;
use crate::agent::types::{MemorySource, Problem, Session, Tool, ToolStatus};
use crate::agent::{AgentError, Answering, Attachment, Exchange, ExchangeStatus, Image, SendError};
use crate::hub::errors::HubError;
use crate::node::agent::problem::{Failure, agent_error, refused};
use crate::node::screen_context::prompt_text;
use crate::perception::live::FocusSnapshot;
use crate::seal::egress::{EgressContext, WITHHELD_LINE};
use crate::wire::{from_timestamp, timestamp};

/// 面板关上超过这么久，再打开时换成新对话：隔了很久再问，多半是新的话题。旧对话仍在历史里。
const IDLE_NEW_CONVERSATION: SignedDuration = SignedDuration::from_mins(3);
/// 历史里每一边至多列出多少段。
const LISTED: usize = 50;
/// 定时任务的会话也占位置：多取一些再挑。
const FETCHED: u32 = 100;
/// Agent 一次至多给出这么多。
const ALL_SESSIONS: u32 = 1000;
/// 等 Hub 说出这台设备的名称的上限。读屏幕本来就要更久。
const NAME_LIMIT: Duration = Duration::from_secs(1);

/// 助手用到的 Hub：以前的内置助手留下的对话（只有这台设备自己的），与这台设备在 Amai 里的名称。
pub trait AssistantHub: Send + Sync + 'static {
    /// 最近的在前。
    fn sessions(&self, limit: usize) -> BoxFuture<'static, Result<Vec<hub::AssistantSessionSummary>, HubError>>;
    /// 从旧到新。
    fn transcript(&self, session: String) -> BoxFuture<'static, Result<Vec<hub::AssistantMessage>, HubError>>;
    /// 删除一段对话；空字符串删除全部。
    fn delete(&self, session: String) -> BoxFuture<'static, Result<(), HubError>>;
    fn device_name(&self) -> BoxFuture<'static, Result<Option<String>, HubError>>;
}

/// 除了 Agent 保管的以外，面板里的对话还有什么。
#[derive(Default)]
pub(super) struct Talk {
    /// 正在看旧助手留下的一段。
    archived: Option<Archived>,
    /// 最近一问和当时带上的内容。重新生成时沿用：否则经复制读到的选区会丢，屏幕也可能已经换了。
    last_turn: Option<(String, Attachment)>,
    /// 最近一次列出来的，打开其中一段时用。
    listed: Vec<Session>,
    closed: Option<Closed>,
    device_name: Option<String>,
}

struct Closed {
    at: Timestamp,
    was_answering: bool,
}

struct Archived {
    id: String,
    is_loading: bool,
    exchanges: Vec<Arc<Exchange>>,
}

/// 问了一句的结果。
#[derive(Clone, Debug, PartialEq)]
pub enum Asked {
    /// Agent 开始执行了。
    Started,
    /// 一句都不剩：全是密码、验证码一类的字样，没有发出。
    Withheld,
    /// 用户自己撤回了。
    Canceled,
    Failed(pb::AgentProblem),
}

/// 正在显示的对话现在的样子。
#[derive(Clone, Debug, Default, PartialEq)]
struct Shown {
    /// 不含 `exchanges`。
    head: pb::Conversation,
    exchanges: Vec<Arc<Exchange>>,
}

fn not_connected() -> pb::AgentProblem {
    agent_error(&AgentError::NotConnected)
}

/// 做完为止：界面不再等的时候（页面重新加载）对话不能停在半途。
async fn detached<T: Send + 'static>(work: impl Future<Output = T> + Send + 'static) -> Option<T> {
    tokio::spawn(work).await.ok()
}

impl Assistant {
    /// 对话变了；经 [`Agent::subscribe`](crate::agent::Agent::subscribe) 来的不算在内。
    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.talk_version.subscribe()
    }

    fn update_talk<T>(&self, change: impl FnOnce(&mut Talk) -> T) -> T {
        let result = change(&mut self.talk.lock().unwrap());
        self.talk_version.send_modify(|version| *version += 1);
        result
    }

    fn is_showing_archive(&self) -> bool {
        self.talk.lock().unwrap().archived.is_some()
    }

    /// 正在显示的 Agent 的会话。
    pub fn shown_session(&self) -> Option<String> {
        if self.is_showing_archive() {
            return None;
        }
        self.chosen.agent().chat().session.map(|session| session.id)
    }

    // MARK: 给界面的

    /// 从现在的样子开始，每次取一条要发的：第一次是整段，之后只有一问一答变了时只有它。没有变时是 `None`。
    pub fn conversation_updates(self: &Arc<Self>) -> impl FnMut() -> Option<pb::WatchConversationResponse> + use<> {
        let (this, mut last) = (self.clone(), None);
        move || {
            let shown = this.shown();
            let update = match &last {
                Some(last) => difference(last, &shown)?,
                None => whole(&shown),
            };
            last = Some(shown);
            Some(pb::WatchConversationResponse { update: Some(update), ..Default::default() })
        }
    }

    fn shown(&self) -> Shown {
        let withheld_line = WITHHELD_LINE.to_owned();
        if let Some(archived) = &self.talk.lock().unwrap().archived {
            let head = pb::Conversation {
                id: archived.id.clone(),
                archived: true,
                loading: archived.is_loading,
                withheld_line,
                ..Default::default()
            };
            return Shown { head, exchanges: archived.exchanges.clone() };
        }
        let chat = self.chosen.agent().chat();
        let id = chat.session.map(|session| session.id).unwrap_or_default();
        let (loading, busy) = (chat.is_loading, chat.is_busy);
        let Answering { backend, model, permissions } = chat.answering;
        Shown {
            head: pb::Conversation {
                id,
                loading,
                backend,
                model,
                permissions,
                busy,
                withheld_line,
                ..Default::default()
            },
            exchanges: chat.exchanges,
        }
    }

    // MARK: 提问

    /// 问一个问题，等到 Agent 开始执行。没有执行时文字还给用户，经复制读到的选区留给下一次。
    pub async fn ask(self: &Arc<Self>, typed: &str) -> Asked {
        if let Some(problem) = self.cannot_ask() {
            return Asked::Failed(problem);
        }
        let typed = typed.trim();
        let question = if (self.screens_input)() {
            self.reader.gate.screened(typed, &EgressContext::default())
        } else {
            typed.to_owned()
        };
        if question == WITHHELD_LINE {
            return Asked::Withheld;
        }
        self.send(question, false).await
    }

    /// 换掉最后一问的回答。
    pub async fn regenerate(self: &Arc<Self>) -> Asked {
        if let Some(problem) = self.cannot_ask() {
            return Asked::Failed(problem);
        }
        match self.chosen.agent().chat().exchanges.last() {
            Some(last) => self.send(last.question.clone(), true).await,
            None => Asked::Failed(refused(&Problem::new("not_found", "there is nothing to answer again"))),
        }
    }

    fn cannot_ask(&self) -> Option<pb::AgentProblem> {
        if self.is_showing_archive() {
            return Some(refused(&Problem::new("read_only", "this conversation can only be read")));
        }
        if self.is_answering() {
            return Some(refused(&Problem::new("busy", "the previous question is still being answered")));
        }
        self.chosen.cannot_ask()
    }

    async fn send(self: &Arc<Self>, question: String, retry: bool) -> Asked {
        let this = self.clone();
        detached(async move { this.deliver(question, retry).await }).await.unwrap_or(Asked::Canceled)
    }

    async fn deliver(&self, question: String, retry: bool) -> Asked {
        let given = self.handed_over.lock().unwrap().take();
        let earlier = self.talk.lock().unwrap().last_turn.clone();
        let earlier = earlier.filter(|(asked, _)| retry && *asked == question).map(|(_, attachment)| attachment);
        let attached = Mutex::new(None);
        let attach = async {
            let attachment = match earlier {
                Some(attachment) => attachment,
                None => self.attachment(given.as_ref()).await,
            };
            *attached.lock().unwrap() = Some(attachment.clone());
            attachment
        };
        let error = match self.chosen.agent().send(question.clone(), retry, attach).await {
            Ok(()) => {
                let attachment = attached.into_inner().unwrap().unwrap_or_default();
                self.talk.lock().unwrap().last_turn = Some((question, attachment));
                return Asked::Started;
            }
            Err(error) => error,
        };
        if let Some(given) = given {
            // 等的时候又打开了一次面板的话，那时读到的更新。
            self.handed_over.lock().unwrap().get_or_insert(given);
        }
        match error {
            SendError::Canceled => Asked::Canceled,
            SendError::Agent(error) => {
                tracing::warn!(target: "agent", %error, "a question was not delivered");
                Asked::Failed(agent_error(&error))
            }
        }
    }

    /// 用户正在看什么；打开"带上屏幕"时还有当前窗口的截图。用户打开它就是对截图的授权。
    async fn attachment(&self, focus: Option<&FocusSnapshot>) -> Attachment {
        let (context, device) = tokio::join!(self.reader.context(focus), self.device_name());
        self.show_blocked(context.blocked_reason.is_some());
        let mut attachment = Attachment { context: prompt_text(&context, device.as_deref()), images: Vec::new() };
        if self.panel.borrow().attach_screen {
            match self.reader.screenshot().await {
                Ok(data) => {
                    attachment.images.push(Image { mime: "image/jpeg", data });
                    attachment.context += "\n\nAttached: a screenshot of the front window, with secrets painted over.";
                }
                Err(missing) => {
                    attachment.context +=
                        &format!("\n\nThe user asked to attach a screenshot, but there is none: {missing}.");
                }
            }
        }
        attachment
    }

    /// 这台设备在 Amai 里的名称：Agent 要操作用户面前的这台设备时用它。用户随时可以改名，每次都问；一时问不到时用上次的。
    async fn device_name(&self) -> Option<String> {
        if let Ok(Ok(Some(name))) = tokio::time::timeout(NAME_LIMIT, self.hub.device_name()).await {
            self.talk.lock().unwrap().device_name = Some(name);
        }
        self.talk.lock().unwrap().device_name.clone()
    }

    /// 停止正在执行的一轮；还没有交给 Agent 的问题撤回，等着的 [`ask`](Self::ask) 得到 [`Asked::Canceled`]。
    pub async fn stop_answering(&self) -> Result<(), pb::AgentProblem> {
        if self.is_showing_archive() {
            return Ok(());
        }
        self.chosen.agent().cancel().await.map_err(|error| agent_error(&error))
    }

    // MARK: 换对话

    /// 换成新的对话。正在执行的一轮不受影响：它属于 Agent，之后在历史里能看到结果。
    pub fn start_new(&self) {
        self.show(None);
        self.chosen.start_new();
        // 顺便重新准备屏幕上的文字。
        *self.seen.lock().unwrap() = None;
        self.focus_changed.notify_one();
    }

    fn show(&self, archived: Option<Archived>) {
        *self.handed_over.lock().unwrap() = None;
        self.update_talk(|talk| (talk.archived, talk.last_turn) = (archived, None));
    }

    /// 打开历史里的一段，等到读完。已经在显示的不动。
    pub async fn open(self: &Arc<Self>, id: &str, archived: bool) -> Result<(), pb::AgentProblem> {
        if self.is_current(id, archived) {
            return Ok(());
        }
        let (this, id) = (self.clone(), id.to_owned());
        let opened =
            detached(async move { if archived { this.open_archived(id).await } else { this.open_session(id).await } });
        opened.await.unwrap_or_else(|| Err(pb::AgentProblem::default()))
    }

    fn is_current(&self, id: &str, archived: bool) -> bool {
        if archived {
            let talk = self.talk.lock().unwrap();
            return talk.archived.as_ref().is_some_and(|archived| archived.id == id);
        }
        self.shown_session().as_deref() == Some(id)
    }

    async fn open_session(&self, id: String) -> Result<(), pb::AgentProblem> {
        let listed = self.talk.lock().unwrap().listed.iter().find(|session| session.id == id).cloned();
        let session = match listed {
            Some(session) => session,
            None => {
                let client = self.chosen.agent().client().ok_or_else(not_connected)?;
                let sessions = client.sessions(ALL_SESSIONS).await.map_err(|error| agent_error(&error))?;
                let found = sessions.into_iter().find(|session| session.id == id);
                found.ok_or_else(|| refused(&Problem::new("not_found", "the conversation is gone")))?
            }
        };
        self.show(None);
        self.chosen.agent().open(session).await.map_err(|error| agent_error(&error))
    }

    async fn open_archived(&self, id: String) -> Result<(), pb::AgentProblem> {
        self.show(Some(Archived { id: id.clone(), is_loading: true, exchanges: Vec::new() }));
        let transcript = self.hub.transcript(id.clone()).await;
        self.update_talk(|talk| {
            // 等的时候可能已经换到别的了。
            let Some(shown) = talk.archived.as_mut().filter(|archived| archived.id == id) else { return };
            shown.is_loading = false;
            if let Ok(messages) = &transcript {
                shown.exchanges = archived_exchanges(messages);
            }
        });
        transcript.map(drop).map_err(|error| Failure::from(error).message())
    }

    // MARK: 历史

    /// 两边的合在一起，最近的在前。连不上的一边只是缺这一边。
    pub async fn conversations(&self) -> Vec<pb::ConversationSummary> {
        let agent = self.chosen.agent();
        let client = agent.client();
        let own = async {
            match &client {
                Some(client) => client.sessions(FETCHED).await.unwrap_or_default(),
                None => Vec::new(),
            }
        };
        let (own, old) = tokio::join!(own, self.hub.sessions(LISTED));
        // 定时任务的不是对话；没有标题的还没有问过。
        let own = own.into_iter().filter(|session| session.origin.split(':').next() != Some("job"));
        let own: Vec<Session> = own.filter(|session| !session.title.is_empty()).take(LISTED).collect();
        let summaries = own.iter().map(|session| {
            let summary = pb::ConversationSummary {
                id: session.id.clone(),
                title: session.title.clone(),
                update_time: Some(timestamp(session.updated_at)).into(),
                running: agent.is_running(&session.id),
                ..Default::default()
            };
            (session.updated_at, summary)
        });
        let archived = old.unwrap_or_default().into_iter().map(|session| {
            let updated_at = session.update_time.as_option().and_then(from_timestamp).unwrap_or(Timestamp::UNIX_EPOCH);
            let summary = pb::ConversationSummary {
                id: session.id,
                archived: true,
                title: session.title,
                update_time: Some(timestamp(updated_at)).into(),
                ..Default::default()
            };
            (updated_at, summary)
        });
        let mut all: Vec<_> = summaries.chain(archived).collect();
        all.sort_by_key(|(updated_at, _)| std::cmp::Reverse(*updated_at));
        self.talk.lock().unwrap().listed = own;
        all.into_iter().map(|(_, summary)| summary).collect()
    }

    /// 删除一段。正在显示它时换成新的对话。`id` 不能是空的：在 Hub 上那表示全部。
    pub async fn delete(self: &Arc<Self>, id: &str, archived: bool) -> Result<(), pb::AgentProblem> {
        let (this, id) = (self.clone(), id.to_owned());
        let deleted = detached(async move {
            if archived {
                this.hub.delete(id.clone()).await.map_err(|error| Failure::from(error).message())?;
            } else {
                let client = this.chosen.agent().client().ok_or_else(not_connected)?;
                client.delete_session(&id).await.map_err(|error| agent_error(&error))?;
            }
            if this.is_current(&id, archived) {
                this.start_new();
            }
            Ok(())
        });
        deleted.await.unwrap_or_else(|| Err(pb::AgentProblem::default()))
    }

    /// 从这里（和其他用接口的客户端）开始的，以及旧助手留下的。在 Agent 那台机器的终端里开始的不动。
    ///
    /// 返回没能删掉的数目（正在执行的，或中途断开了），与没有做完的原因。
    pub async fn delete_all(self: &Arc<Self>) -> (usize, Option<pb::AgentProblem>) {
        let this = self.clone();
        let deleted = detached(async move {
            let archive = this.hub.delete(String::new()).await;
            let archive = archive.err().map(|error| Failure::from(error).message());
            let (mut left, mut problem) = (0, None);
            if let Some(client) = this.chosen.agent().client() {
                match client.sessions(ALL_SESSIONS).await {
                    Ok(sessions) => {
                        for session in sessions.iter().filter(|session| session.origin == "api") {
                            left += usize::from(client.delete_session(&session.id).await.is_err());
                        }
                    }
                    Err(error) => problem = Some(agent_error(&error)),
                }
            }
            this.start_new();
            (left, archive.or(problem))
        });
        deleted.await.unwrap_or_else(|| (0, Some(pb::AgentProblem::default())))
    }

    // MARK: 面板关上之后

    pub(super) fn remember_closing(&self) {
        let closed = Closed { at: self.reader.clock.now(), was_answering: self.is_answering() };
        self.talk.lock().unwrap().closed = Some(closed);
    }

    /// 关上时还在执行的不换：用户多半是回来看结果的。
    pub(super) fn start_new_if_idle(&self) {
        let Some(closed) = self.talk.lock().unwrap().closed.take() else { return };
        let is_idle = self.reader.clock.now().duration_since(closed.at) >= IDLE_NEW_CONVERSATION;
        if is_idle && !closed.was_answering && !self.is_answering() && !self.shown().exchanges.is_empty() {
            self.start_new();
        }
    }
}

// MARK: 写成契约的样子

fn whole(shown: &Shown) -> pb::watch_conversation_response::Update {
    let exchanges = shown.exchanges.iter().map(|exchange| exchange_message(exchange)).collect();
    pb::Conversation { exchanges, ..shown.head.clone() }.into()
}

/// 只有一问一答变了时只发它。没有变时是 `None`。
fn difference(last: &Shown, shown: &Shown) -> Option<pb::watch_conversation_response::Update> {
    if last.head != shown.head || last.exchanges.len() != shown.exchanges.len() {
        return Some(whole(shown));
    }
    let pairs = last.exchanges.iter().zip(&shown.exchanges);
    let mut changed = pairs.filter(|(old, new)| !Arc::ptr_eq(old, new) && old != new);
    let (old, new) = changed.next()?;
    if changed.next().is_some() || old.id != new.id {
        return Some(whole(shown));
    }
    Some(exchange_message(new).into())
}

fn exchange_message(exchange: &Exchange) -> pb::Exchange {
    pb::Exchange {
        id: exchange.id.to_string(),
        question: exchange.question.clone(),
        answer: exchange.answer.clone(),
        status: match exchange.status {
            ExchangeStatus::Sending => pb::ExchangeStatus::Sending,
            ExchangeStatus::Running => pb::ExchangeStatus::Running,
            ExchangeStatus::Complete => pb::ExchangeStatus::Complete,
            ExchangeStatus::Interrupted => pb::ExchangeStatus::Interrupted,
            ExchangeStatus::Failed => pb::ExchangeStatus::Failed,
        }
        .into(),
        sources: exchange.sources.iter().filter_map(source_message).collect(),
        tools: exchange.tools.iter().map(tool_message).collect(),
        denied: exchange.denied.clone(),
        problem: exchange.problem.as_ref().map(refused).into(),
        ..Default::default()
    }
}

fn tool_message(tool: &Tool) -> pb::ToolCall {
    pb::ToolCall {
        id: tool.id.clone(),
        name: tool.name.clone(),
        title: tool.title.clone(),
        status: match tool.status {
            ToolStatus::Pending => pb::ToolStatus::Pending,
            ToolStatus::Running => pb::ToolStatus::Running,
            ToolStatus::Completed => pb::ToolStatus::Completed,
            ToolStatus::Failed => pb::ToolStatus::Failed,
        }
        .into(),
        input: tool.input.clone().into_iter().collect(),
        ..Default::default()
    }
}

/// Agent 查过的个人记忆，换成主窗口能打开的样子。不认识的类别打不开，不列出。
fn source_message(source: &MemorySource) -> Option<hub::AssistantMemorySource> {
    const DAILY: &str = "daily";
    const TOPICS: [&str; 6] = ["general", "work", "goals", "social", "health", "finance"];
    let category = source.category.as_str();
    let file = if category == DAILY {
        format!("daily/{}.md", source.date.as_deref().unwrap_or_default())
    } else if TOPICS.contains(&category) {
        format!("{category}.md")
    } else {
        return None;
    };
    Some(hub::AssistantMemorySource {
        category: category.to_owned(),
        file,
        section: source.section.clone(),
        date: source.date.clone(),
        ..Default::default()
    })
}

/// 旧助手的对话记录是一条一条的：每个问题与它后面的回答合成一问一答。
fn archived_exchanges(messages: &[hub::AssistantMessage]) -> Vec<Arc<Exchange>> {
    let mut exchanges: Vec<Exchange> = Vec::new();
    for message in messages {
        if message.role == "user" {
            exchanges.push(Exchange::new(&message.text, ExchangeStatus::Complete));
            continue;
        }
        // 前面没有问题的回答也照样列出来。
        if exchanges.last().is_none_or(|exchange| !exchange.answer.is_empty()) {
            exchanges.push(Exchange::new("", ExchangeStatus::Complete));
        }
        let exchange = exchanges.last_mut().expect("just pushed");
        exchange.answer.clone_from(&message.text);
        let sources = message.sources.iter().map(|source| MemorySource {
            category: source.category.clone(),
            section: source.section.clone(),
            date: source.date.clone(),
        });
        exchange.sources = sources.collect();
    }
    exchanges.into_iter().map(Arc::new).collect()
}

#[cfg(test)]
mod tests;
