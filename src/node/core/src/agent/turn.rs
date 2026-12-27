//! 一轮对话到现在为止的样子，由事件依次累加得到。断线重连后 Agent 会把这一轮从头说一遍，重新累加即可。

use super::types::{Approval, EventKind, Message, Problem, Tool, ToolChange, ToolStatus};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Turn {
    pub prompt: String,
    pub text: String,
    pub tools: Vec<Tool>,
    /// 还没有回答的询问。
    pub approvals: Vec<Approval>,
    /// 没有得到允许的操作。
    pub denied: Vec<String>,
    pub is_running: bool,
    /// 结束之后：保存下来的回答（没有产生文字时没有）与错误。
    pub message: Option<Message>,
    pub problem: Option<Problem>,
}

impl Default for Turn {
    fn default() -> Self {
        Self {
            prompt: String::new(),
            text: String::new(),
            tools: Vec::new(),
            approvals: Vec::new(),
            denied: Vec::new(),
            is_running: true,
            message: None,
            problem: None,
        }
    }
}

impl Turn {
    pub fn from_events(events: impl IntoIterator<Item = EventKind>) -> Self {
        let mut turn = Self::default();
        events.into_iter().for_each(|event| turn.apply(event));
        turn
    }

    pub fn apply(&mut self, event: EventKind) {
        match event {
            EventKind::Started { prompt } => self.prompt = prompt,
            EventKind::Text(piece) => self.text += &piece,
            EventKind::Tool(change) => self.apply_tool(change),
            EventKind::Approval(approval) => {
                self.approvals.retain(|known| known.id != approval.id);
                if approval.answer.is_empty() {
                    self.approvals.push(approval);
                }
            }
            EventKind::Denied(title) => self.denied.push(title),
            EventKind::Done(message, problem) => {
                self.is_running = false;
                self.approvals.clear();
                self.message = message;
                self.problem = problem;
                // 中断时还没有结果的调用不会再有更新。
                for tool in &mut self.tools {
                    if matches!(tool.status, ToolStatus::Pending | ToolStatus::Running) {
                        tool.status = ToolStatus::Failed;
                    }
                }
            }
            EventKind::Rejected(_) | EventKind::Other => {}
        }
    }

    fn apply_tool(&mut self, change: ToolChange) {
        let index = self.tools.iter().position(|tool| tool.id == change.id).unwrap_or_else(|| {
            self.tools.push(Tool { id: change.id, ..Tool::default() });
            self.tools.len() - 1
        });
        let tool = &mut self.tools[index];
        if let Some(name) = change.name {
            tool.name = name;
        }
        if let Some(title) = change.title {
            tool.title = title;
        }
        if let Some(status) = change.status {
            tool.status = status;
        }
        if let Some(input) = change.input {
            tool.input = input;
        }
    }
}
