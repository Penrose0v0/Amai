//! 一轮对话到现在为止的样子，由事件依次累加得到。断线重连后 Agent 会把这一轮从头说一遍，重新累加即可。

use super::types::{Approval, EventKind, Message, Problem, Said, Tool, ToolChange, ToolStatus};

/// 用户的一句话，与回答它的部分。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Part {
    pub said: Said,
    pub text: String,
    pub tools: Vec<Tool>,
    /// 没有得到允许的操作。
    pub denied: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Turn {
    /// 至少有一个。用户中途说的每一句开始一个新的，之后的内容都算在最后一个里。
    pub parts: Vec<Part>,
    /// 中途说的，执行层还没有看到。
    pub waiting: Vec<Said>,
    /// 还没有回答的询问。
    pub approvals: Vec<Approval>,
    pub is_running: bool,
    /// 结束之后：保存下来的最后一段回答（没有产生文字时没有）与错误。
    pub message: Option<Message>,
    pub problem: Option<Problem>,
}

impl Default for Turn {
    fn default() -> Self {
        Self {
            parts: vec![Part::default()],
            waiting: Vec::new(),
            approvals: Vec::new(),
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

    pub fn last(&self) -> &Part {
        self.parts.last().expect("a turn has a part")
    }

    fn last_mut(&mut self) -> &mut Part {
        self.parts.last_mut().expect("a turn has a part")
    }

    /// 用户在这一轮里说过的全部，包括还等着的。
    pub fn said(&self) -> impl Iterator<Item = &Said> {
        self.parts.iter().map(|part| &part.said).chain(&self.waiting)
    }

    pub fn apply(&mut self, event: EventKind) {
        match event {
            EventKind::Started(said) => self.last_mut().said = said,
            EventKind::Waiting(said) => self.waiting.push(said),
            EventKind::Added(said) => {
                if !self.waiting.is_empty() {
                    self.waiting.remove(0);
                }
                // 保存下来的也是这样。
                let part = self.last_mut();
                part.text = part.text.trim().to_owned();
                self.parts.push(Part { said, ..Part::default() });
            }
            EventKind::Text(piece) => self.last_mut().text += &piece,
            EventKind::Tool(change) => self.apply_tool(change),
            EventKind::Approval(approval) => {
                self.approvals.retain(|known| known.id != approval.id);
                if approval.answer.is_empty() {
                    self.approvals.push(approval);
                }
            }
            EventKind::Denied(title) => self.last_mut().denied.push(title),
            EventKind::Done(message, problem) => {
                self.is_running = false;
                self.approvals.clear();
                self.waiting.clear();
                self.message = message;
                self.problem = problem;
                // 中断时还没有结果的调用不会再有更新。
                for tool in self.parts.iter_mut().flat_map(|part| &mut part.tools) {
                    if matches!(tool.status, ToolStatus::Pending | ToolStatus::Running) {
                        tool.status = ToolStatus::Failed;
                    }
                }
            }
            EventKind::Rejected(_) | EventKind::Other => {}
        }
    }

    fn apply_tool(&mut self, change: ToolChange) {
        // 可能是用户插话之前就开始的。
        let known = self.parts.iter().position(|part| part.tools.iter().any(|tool| tool.id == change.id));
        let part = match known {
            Some(index) => &mut self.parts[index],
            None => self.last_mut(),
        };
        let index = part.tools.iter().position(|tool| tool.id == change.id).unwrap_or_else(|| {
            part.tools.push(Tool { id: change.id, ..Tool::default() });
            part.tools.len() - 1
        });
        let tool = &mut part.tools[index];
        fn set<T>(field: &mut T, value: Option<T>) {
            if let Some(value) = value {
                *field = value;
            }
        }
        set(&mut tool.name, change.name);
        set(&mut tool.title, change.title);
        set(&mut tool.status, change.status);
        set(&mut tool.input, change.input);
        set(&mut tool.detail, change.detail);
        set(&mut tool.result, change.result);
    }
}
