//! 与 amai-agent 的接口（它的 docs/api.md）对应的值。接口只增不改：不认识的字段忽略，取值按字符串保留。

use std::collections::{BTreeMap, HashMap};

use bytes::Bytes;
use jiff::Timestamp;
use serde::de::{DeserializeOwned, Error as _};
use serde::ser::SerializeMap;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;

use super::endpoint::AgentError;

/// 解读 Agent 的回答。失败时只说是哪一种内容，不带内容。
pub(super) fn decode<T: DeserializeOwned>(what: &'static str, bytes: &[u8]) -> Result<T, AgentError> {
    serde_json::from_slice(bytes).map_err(|_| AgentError::Malformed(what))
}

/// Agent 给出的错误。`code` 供程序判断，`message` 是给人看的说明（英文）。
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Problem {
    pub code: String,
    #[serde(default)]
    pub message: String,
}

impl Problem {
    pub fn new(code: &str, message: impl Into<String>) -> Self {
        Self { code: code.into(), message: message.into() }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Session {
    pub id: String,
    #[serde(default)]
    pub title: String,
    pub backend: String,
    /// 空：执行层自己的缺省。
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub permissions: String,
    /// 思考强度；空：模型的缺省。
    #[serde(default)]
    pub effort: String,
    /// 从哪里开始的：`api`（这样的客户端）、`chat`（终端）、`job:…`（定时任务）等。
    pub origin: String,
    pub updated_at: Timestamp,
}

/// 搜索到的会话。
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Found {
    #[serde(flatten)]
    pub session: Session,
    /// 符合的那条消息里的一小段；只有标题符合时为空。
    #[serde(default, rename = "match")]
    pub excerpt: String,
}

/// 用户随问题发送的文件，由 Agent 保存，随会话删除。
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct SentFile {
    /// 还在发送时为空。
    pub id: String,
    pub name: String,
    /// MIME 类型。
    #[serde(default, rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub size: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Message {
    /// `user` 或 `assistant`。
    pub role: String,
    pub text: String,
    /// `pending`、`complete`、`interrupted`、`failed`。
    pub status: String,
    /// 这个回答查过的个人记忆的位置。
    #[serde(default, deserialize_with = "null_as_empty")]
    pub sources: Vec<MemorySource>,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub files: Vec<SentFile>,
}

/// 个人记忆里的一处：分类（活动是 `daily`）、小节、日期（YYYY-MM-DD）。
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct MemorySource {
    pub category: String,
    #[serde(default)]
    pub section: Option<String>,
    #[serde(default)]
    pub date: Option<String>,
}

fn null_as_empty<'de, D: Deserializer<'de>, T: Deserialize<'de>>(input: D) -> Result<Vec<T>, D::Error> {
    Ok(Option::deserialize(input)?.unwrap_or_default())
}

#[derive(Clone, PartialEq, Eq)]
pub struct Image {
    pub mime: &'static str,
    pub data: Bytes,
}

impl std::fmt::Debug for Image {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Image({}, {} bytes)", self.mime, self.data.len())
    }
}

impl Serialize for Image {
    fn serialize<S: Serializer>(&self, output: S) -> Result<S::Ok, S::Error> {
        use base64::Engine;
        let mut map = output.serialize_map(Some(2))?;
        map.serialize_entry("mime", self.mime)?;
        map.serialize_entry("data", &base64::engine::general_purpose::STANDARD.encode(&self.data))?;
        map.end()
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ToolStatus {
    #[default]
    Pending,
    Running,
    Completed,
    Failed,
}

impl ToolStatus {
    fn parse(text: &str) -> Option<Self> {
        match text {
            "pending" => Some(Self::Pending),
            "in_progress" => Some(Self::Running),
            "completed" => Some(Self::Completed),
            "failed" => Some(Self::Failed),
            _ => None,
        }
    }
}

/// 一次工具调用。更新只带变化的字段，按 `id` 合并。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Tool {
    pub id: String,
    /// 执行层的叫法，例如 `Bash`、`mcp__amai__search_memory`；有的不给。
    pub name: String,
    pub title: String,
    pub status: ToolStatus,
    /// MCP 工具的参数（它们的标题里没有）。值写成文字。
    pub input: BTreeMap<String, String>,
    /// 完整的命令或参数，以及输出；很长时 Agent 省去了中间。
    pub detail: String,
    pub result: String,
}

/// 工具调用里给出了的字段；`None` 表示没有变化。
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct ToolChange {
    pub id: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    /// 不认识的状态按没有变化处理。
    #[serde(default, deserialize_with = "tool_status")]
    pub status: Option<ToolStatus>,
    #[serde(default, deserialize_with = "tool_input")]
    pub input: Option<BTreeMap<String, String>>,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub result: Option<String>,
}

fn tool_status<'de, D: Deserializer<'de>>(input: D) -> Result<Option<ToolStatus>, D::Error> {
    Ok(Option::<String>::deserialize(input)?.and_then(|text| ToolStatus::parse(&text)))
}

/// 参数的形状由工具决定；不是对象时没有可显示的名称，忽略。
fn tool_input<'de, D: Deserializer<'de>>(input: D) -> Result<Option<BTreeMap<String, String>>, D::Error> {
    Ok(match Value::deserialize(input)? {
        Value::Object(fields) => Some(fields.into_iter().map(|(name, value)| (name, one_line(&value))).collect()),
        _ => None,
    })
}

/// 任意 JSON 值写成一行文字：字符串原样，其余是紧凑的写法。
fn one_line(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Array(items) => format!("[{}]", items.iter().map(one_line).collect::<Vec<_>>().join(", ")),
        Value::Object(fields) => {
            let sorted: BTreeMap<_, _> = fields.iter().collect();
            let fields: Vec<_> = sorted.iter().map(|(name, value)| format!("{name}: {}", one_line(value))).collect();
            format!("{{{}}}", fields.join(", "))
        }
        Value::Null | Value::Bool(_) | Value::Number(_) => value.to_string(),
    }
}

/// 一次询问：某个操作可不可以执行。
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Approval {
    pub id: String,
    pub title: String,
    /// 关于这个操作的全部已知信息，多行。隐藏的字符已由 Agent 转义。
    #[serde(default)]
    pub detail: String,
    /// ACP 的类别：`read`、`edit`、`execute`、`fetch` 等。
    #[serde(default)]
    pub kind: String,
    /// "本会话都允许"会包括什么；空：只能逐次批准。
    #[serde(default)]
    pub grant: String,
    /// 在哪台设备上做；空：Agent 所在的机器（ADR-0033）。
    #[serde(default)]
    pub machine: String,
    pub expires: Timestamp,
    /// 决定之后：`once`、`session`、`deny`、`expired`。
    #[serde(default)]
    pub answer: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Answer {
    Once,
    Session,
    Deny,
}

/// 用户说的一句，与随它发送的文件。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Said {
    pub text: String,
    pub files: Vec<SentFile>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EventKind {
    /// 一轮开始。别的客户端发起的也会收到。
    Started(Said),
    /// 中途发来的一句收下了，执行层还没有看到。
    Waiting(Said),
    /// 等得最久的那一句交给了执行层：之后的内容回答的是它。
    Added(Said),
    Text(String),
    /// 工具调用开始，或有了变化。
    Tool(ToolChange),
    /// 询问；决定之后再来一次，带着 `answer`。
    Approval(Approval),
    /// 没有询问就被拒绝的操作。
    Denied(String),
    /// 一轮结束。中断时回答与错误都有。
    Done(Option<Message>, Option<Problem>),
    /// 这个客户端的请求没有执行。
    Rejected(Problem),
    /// 界面用不到的（压缩、提醒），以及以后新增的。
    Other,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Event {
    pub session: String,
    pub kind: EventKind,
}

impl<'de> Deserialize<'de> for Event {
    /// 先看是哪一种，再读这一种该有的字段：以后新增的事件里同名的字段可以是别的形状。
    fn deserialize<D: Deserializer<'de>>(input: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Fields {
            r#type: String,
            #[serde(default)]
            session: String,
            #[serde(default)]
            text: Value,
            #[serde(default)]
            tool: Value,
            #[serde(default)]
            approval: Value,
            #[serde(default)]
            message: Value,
            #[serde(default)]
            error: Value,
            #[serde(default)]
            files: Value,
        }
        fn read<T: DeserializeOwned, E: serde::de::Error>(value: Value) -> Result<T, E> {
            serde_json::from_value(value).map_err(|_| E::custom("an unexpected field"))
        }
        let fields = Fields::deserialize(input)?;
        let text = || read::<Option<String>, D::Error>(fields.text).map(Option::unwrap_or_default);
        let files = || read::<Option<Vec<SentFile>>, D::Error>(fields.files).map(Option::unwrap_or_default);
        let kind = match fields.r#type.as_str() {
            "started" => EventKind::Started(Said { text: text()?, files: files()? }),
            "waiting" => EventKind::Waiting(Said { text: text()?, files: files()? }),
            "added" => EventKind::Added(Said { text: text()?, files: files()? }),
            "text" => EventKind::Text(text()?),
            "tool" | "tool_update" => EventKind::Tool(read(fields.tool)?),
            "approval" => EventKind::Approval(read(fields.approval)?),
            "denied" => EventKind::Denied(text()?),
            "done" => EventKind::Done(read(fields.message)?, read(fields.error)?),
            "rejected" => EventKind::Rejected(read(fields.error)?),
            _ => EventKind::Other,
        };
        Ok(Self { session: fields.session, kind })
    }
}

/// 连上之后的第一条消息。
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct Hello {
    /// 正在执行的各轮（按会话）从开始到现在的事件，文字已合并。
    #[serde(default)]
    pub running: HashMap<String, Vec<Event>>,
}

/// Agent 经常驻连接发来的一条消息。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum StreamMessage {
    Hello(Hello),
    Event(Event),
}

impl<'de> Deserialize<'de> for StreamMessage {
    fn deserialize<D: Deserializer<'de>>(input: D) -> Result<Self, D::Error> {
        let value = Value::deserialize(input)?;
        let read = if value.get("type").and_then(Value::as_str) == Some("hello") {
            serde_json::from_value(value).map(Self::Hello)
        } else {
            serde_json::from_value(value).map(Self::Event)
        };
        read.map_err(|_| D::Error::custom("not a message of the stream"))
    }
}

/// 客户端经常驻连接发出的请求。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Request {
    /// 开始一轮；正在执行时加进那一轮。`retry` 替换最后一问一答，这时不能正在执行。
    /// `context` 是用户正在看什么，只用于这一轮。
    Prompt {
        session: String,
        text: String,
        /// 先上传好的文件。
        files: Vec<String>,
        retry: bool,
        attachment: Attachment,
    },
    Cancel {
        session: String,
    },
    Answer {
        approval: String,
        answer: Answer,
    },
}

/// 随问题一起交给模型、不保存的内容。
#[derive(Clone, Default, PartialEq, Eq)]
pub struct Attachment {
    pub context: String,
    pub images: Vec<Image>,
}

impl std::fmt::Debug for Attachment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Attachment({} bytes, {} images)", self.context.len(), self.images.len())
    }
}

impl Serialize for Request {
    fn serialize<S: Serializer>(&self, output: S) -> Result<S::Ok, S::Error> {
        let mut map = output.serialize_map(None)?;
        match self {
            Self::Prompt { session, text, files, retry, attachment } => {
                map.serialize_entry("session", session)?;
                map.serialize_entry("prompt", text)?;
                map.serialize_entry(if *retry { "retry" } else { "add" }, &true)?;
                if !files.is_empty() {
                    map.serialize_entry("files", files)?;
                }
                if !attachment.context.is_empty() {
                    map.serialize_entry("context", &attachment.context)?;
                }
                if !attachment.images.is_empty() {
                    map.serialize_entry("images", &attachment.images)?;
                }
            }
            Self::Cancel { session } => {
                map.serialize_entry("session", session)?;
                map.serialize_entry("cancel", &true)?;
            }
            Self::Answer { approval, answer } => {
                map.serialize_entry("approval", approval)?;
                map.serialize_entry("answer", answer)?;
            }
        }
        map.end()
    }
}

// MARK: 设置

#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct Backend {
    pub name: String,
    pub installed: bool,
    /// `own` 有自己的登录；`shared` 用那台机器上已有的登录；`none` 没有；`unknown` 用到时才知道。
    pub login: String,
    #[serde(default)]
    pub model: Option<String>,
    /// 能自己判断哪些操作安全。没有这一项的是 v0.2.0 及更早的 Agent：不能在对话里换模型和权限。
    #[serde(default)]
    pub auto: Option<bool>,
}

impl Backend {
    /// 装好了，而且没有发现缺少登录。
    fn is_usable(&self) -> bool {
        self.installed && self.login != "none"
    }
}

/// 由谁回答、做事之前问到什么程度。没有给出的用 Agent 的缺省，或照旧。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Choice {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backend: Option<String>,
    /// 只与 `backend` 一起给出；空：它自己的缺省。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permissions: Option<String>,
    /// 思考强度；空：模型的缺省。各执行层的级别不同，换了执行层就不再算数。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
}

impl Choice {
    pub fn merge(&mut self, newer: Self) {
        if newer.backend.is_some() {
            if newer.backend != self.backend {
                self.effort = None;
            }
            (self.backend, self.model) = (newer.backend, newer.model);
        }
        self.effort = newer.effort.or(self.effort.take());
        self.permissions = newer.permissions.or(self.permissions.take());
    }

    /// 照 `older` 建的会话改成这个之后，没有留下只属于 `older` 的：没有给出的一项改不回缺省。
    pub(super) fn replaces(&self, older: &Self) -> bool {
        (self.backend.is_some() || older.backend.is_none())
            && (self.permissions.is_some() || older.permissions.is_none())
            && (self.effort.is_some() || older.effort.is_none())
    }
}

/// 一个执行层可以选的模型。
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct Models {
    /// 没有指定时用的那一个。
    #[serde(default)]
    pub default: String,
    #[serde(deserialize_with = "null_as_empty")]
    pub models: Vec<Model>,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Model {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub description: String,
    /// 可以选的思考强度；空：不能选。
    #[serde(default, deserialize_with = "null_as_empty")]
    pub efforts: Vec<Effort>,
    #[serde(default)]
    pub default_effort: String,
}

/// 思考强度的一级。
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Effort {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub description: String,
}

/// Agent 怎样连着 Amai。
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct AmaiSettings {
    pub enabled: bool,
    #[serde(default)]
    pub url: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct Settings {
    pub version: String,
    pub machine: String,
    pub default_backend: String,
    pub permissions: String,
    #[serde(deserialize_with = "null_as_empty")]
    pub backends: Vec<Backend>,
    /// 给其他设备的地址；空：没有打开。
    #[serde(default)]
    pub remote: String,
    #[serde(default)]
    pub fingerprint: String,
    #[serde(default)]
    pub amai: AmaiSettings,
}

impl Settings {
    /// 可以在对话里换模型和权限。
    pub fn is_selectable(&self) -> bool {
        self.backends.iter().any(|backend| backend.auto.is_some())
    }

    /// 新的对话由谁回答：选过的用不了时（换了 Agent、退出了登录）用缺省的。
    pub(super) fn usable(&self, choice: &Choice) -> Choice {
        if !self.is_selectable() {
            return Choice::default();
        }
        let is_usable = |name: &String| self.backends.iter().any(|one| one.name == *name && one.is_usable());
        match &choice.backend {
            Some(name) if !is_usable(name) => Choice { permissions: choice.permissions.clone(), ..Choice::default() },
            _ => choice.clone(),
        }
    }
}

/// 要改的设置；`None` 的不动。改完 Agent 以新设置重新开始，连接断开片刻。
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct SettingsChange {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_backend: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permissions: Option<String>,
    /// 按执行层；空字符串表示它自己的缺省模型。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub models: Option<BTreeMap<String, String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remote: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub amai: Option<AmaiChange>,
}

/// 让 Agent 怎样连 Amai：同机给命令，其他机器给地址、证书指纹与令牌。
#[derive(Clone, Default, PartialEq, Eq, Serialize)]
pub struct AmaiChange {
    pub enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fingerprint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
}

impl std::fmt::Debug for AmaiChange {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "AmaiChange(enabled: {}, by command: {})", self.enabled, self.command.is_some())
    }
}

/// Agent 现在能不能连上 Amai。
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct AmaiStatus {
    pub enabled: bool,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub tools: Vec<String>,
    #[serde(default)]
    pub error: Option<String>,
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::super::turn::Turn;
    use super::*;

    fn events(json: Value) -> Vec<EventKind> {
        let events: Vec<Event> = serde_json::from_value(json).unwrap();
        events.into_iter().map(|event| event.kind).collect()
    }

    #[test]
    fn the_greeting_brings_the_running_turns_and_unknown_events_do_no_harm() {
        let hello = decode("greeting", r#"
            {"type":"hello","version":"0.2.0","machine":"Air","running":{"s1":[
              {"type":"started","session":"s1","text":"找一下"},
              {"type":"tool","session":"s1","tool":{"id":"a","name":"mcp__amai__search_memory","status":"pending"}},
              {"type":"tool_update","session":"s1","tool":{"id":"a","input":{"query":"猫","limit":5,"deep":true,"tags":["x",{"y":1.5}],"none":null}}},
              {"type":"tool_update","session":"s1","tool":{"id":"a","status":"in_progress"}},
              {"type":"tool_update","session":"s1","tool":{"id":"a","status":"a_new_one","input":"not an object"}},
              {"type":"something_new","session":"s1","text":{"not":"text"},"tool":7},
              {"type":"text","session":"s1","text":"好的"},
              {"type":"approval","session":"s1","approval":{"id":"q","title":"rm x","detail":"command: rm x","kind":"execute","grant":"running exactly: rm x","expires":"2026-12-27T10:00:00.123456789+09:00"}}
            ]}}"#.as_bytes());
        let Ok(StreamMessage::Hello(mut hello)) = hello else { panic!("not a greeting: {hello:?}") };
        let turn = Turn::from_events(hello.running.remove("s1").unwrap().into_iter().map(|event| event.kind));
        let part = turn.last();
        assert_eq!((part.said.text.as_str(), part.text.as_str(), turn.is_running), ("找一下", "好的", true));
        let input = [("query", "猫"), ("limit", "5"), ("deep", "true"), ("tags", "[x, {y: 1.5}]"), ("none", "null")];
        let input = input.map(|(name, value)| (name.to_owned(), value.to_owned())).into();
        let name = "mcp__amai__search_memory".into();
        assert_eq!(part.tools, [Tool { id: "a".into(), name, status: ToolStatus::Running, input, ..Tool::default() }]);
        assert_eq!(turn.approvals[0].grant, "running exactly: rm x");
        assert_eq!(turn.approvals[0].expires, "2026-12-27T01:00:00.123456789Z".parse().unwrap());
    }

    #[test]
    fn answered_questions_go_and_the_end_brings_the_answer_and_the_problem() {
        let mut turn = Turn::from_events(events(json!([
            {"type":"approval","session":"s","approval":{"id":"1","title":"a","expires":"2026-12-27T10:00:00Z"}},
            {"type":"approval","session":"s","approval":{"id":"2","title":"b","expires":"2026-12-27T10:00:00Z"}},
            {"type":"approval","session":"s","approval":{"id":"1","title":"a","expires":"2026-12-27T10:00:00Z","answer":"deny"}},
            {"type":"denied","session":"s","text":"a"},
            {"type":"tool","session":"s","tool":{"id":"t","title":"ls","kind":"execute","status":"in_progress"}},
        ])));
        assert_eq!(turn.approvals.iter().map(|approval| approval.id.as_str()).collect::<Vec<_>>(), ["2"]);
        assert_eq!(turn.last().denied, ["a"]);
        for event in events(json!([{
            "type":"done","session":"s","error":{"code":"canceled","message":"stopped"},
            "message":{"seq":2,"role":"assistant","backend":"claude","text":"部分","status":"interrupted",
                       "sources":[{"category":"daily","date":"2026-12-20"}],"created_at":"2026-12-27T10:00:00+09:00"},
        }])) {
            turn.apply(event);
        }
        assert!(!turn.is_running && turn.approvals.is_empty());
        assert_eq!(turn.last().tools[0].status, ToolStatus::Failed);
        assert_eq!(turn.problem.unwrap().code, "canceled");
        let message = turn.message.unwrap();
        assert_eq!((message.text.as_str(), message.status.as_str()), ("部分", "interrupted"));
        let source = MemorySource { category: "daily".into(), section: None, date: Some("2026-12-20".into()) };
        assert_eq!(message.sources, [source]);
    }

    #[test]
    fn what_is_added_ends_one_answer_and_begins_another() {
        let mut turn = Turn::from_events(events(json!([
            {"type":"started","session":"s","text":"画一个","files":[{"id":"f","name":"a.png","type":"image/png","size":3}]},
            {"type":"text","session":"s","text":"好的。\n\n"},
            {"type":"tool","session":"s","tool":{"id":"t","title":"draw","status":"in_progress","detail":"draw --all"}},
            {"type":"waiting","session":"s","text":"蓝色的"},
            {"type":"waiting","session":"s","text":"圆的"},
            {"type":"added","session":"s","text":"蓝色的"},
            {"type":"tool_update","session":"s","tool":{"id":"t","status":"completed","result":"done"}},
            {"type":"text","session":"s","text":"蓝色"},
        ])));
        let file = SentFile { id: "f".into(), name: "a.png".into(), kind: "image/png".into(), size: 3 };
        assert_eq!(turn.parts[0].said, Said { text: "画一个".into(), files: vec![file] });
        let texts: Vec<_> = turn.parts.iter().map(|part| (part.said.text.as_str(), part.text.as_str())).collect();
        assert_eq!(texts, [("画一个", "好的。"), ("蓝色的", "蓝色")]);
        assert_eq!(turn.waiting, [Said { text: "圆的".into(), files: vec![] }]);
        // 之前就开始的调用仍算在之前的回答里。
        let tool = &turn.parts[0].tools[0];
        assert_eq!(
            (tool.status, tool.detail.as_str(), tool.result.as_str()),
            (ToolStatus::Completed, "draw --all", "done")
        );
        assert!(turn.parts[1].tools.is_empty());
        events(json!([{ "type": "done", "session": "s" }])).into_iter().for_each(|event| turn.apply(event));
        assert!(turn.waiting.is_empty());
    }

    #[test]
    fn requests_carry_only_what_they_use() {
        let sent = |request: Request| serde_json::to_value(request).unwrap();
        let prompt = |retry, attachment| Request::Prompt {
            session: "s".into(),
            text: "hi".into(),
            files: if retry { vec!["f".into()] } else { Vec::new() },
            retry,
            attachment,
        };
        assert_eq!(sent(prompt(false, Attachment::default())), json!({ "session": "s", "prompt": "hi", "add": true }));
        let image = Image { mime: "image/jpeg", data: Bytes::from_static(&[1, 2, 3]) };
        assert_eq!(
            sent(prompt(true, Attachment { context: "c".into(), images: vec![image] })),
            json!({ "session": "s", "prompt": "hi", "retry": true, "files": ["f"], "context": "c",
                    "images": [{ "mime": "image/jpeg", "data": "AQID" }] })
        );
        assert_eq!(sent(Request::Cancel { session: "s".into() }), json!({ "session": "s", "cancel": true }));
        let answer = Request::Answer { approval: "q".into(), answer: Answer::Session };
        assert_eq!(sent(answer), json!({ "approval": "q", "answer": "session" }));
        let change = SettingsChange {
            default_backend: Some("codex".into()),
            models: Some([("claude".to_owned(), String::new())].into()),
            amai: Some(AmaiChange {
                enabled: true,
                url: Some("https://h:1/mcp".into()),
                token: Some("t".into()),
                ..Default::default()
            }),
            ..Default::default()
        };
        assert!(!format!("{change:?}").contains("https://h"));
        assert_eq!(
            serde_json::to_value(change).unwrap(),
            json!({ "default_backend": "codex", "models": { "claude": "" },
                    "amai": { "enabled": true, "url": "https://h:1/mcp", "token": "t" } })
        );
    }
}
