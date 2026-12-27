//! 在 Agent 那台机器上安装并登录一个执行层。同一时刻只做一个，进展在 `AgentState.backend_setup`。

use std::sync::Arc;

use amai_contract::node as pb;
use tokio::sync::mpsc;
use tokio_util::task::AbortOnDropHandle;

use super::ChosenAgent;
use super::problem::agent_error;
use crate::agent::{AgentClient, AgentError, BackendSetup as Session, LoginPage, SetupStep};

/// 用户交回的码。界面上一次只能输入一个。
const MAX_CODES: usize = 4;

pub(super) struct BackendSetup {
    backend: String,
    /// 安装程序的最近一行输出。
    progress: String,
    page: Option<LoginPage>,
    codes: mpsc::Sender<String>,
    /// 释放即放弃。
    _task: AbortOnDropHandle<()>,
}

impl BackendSetup {
    pub(super) fn message(&self) -> pb::BackendSetup {
        let page = self.page.as_ref();
        pb::BackendSetup {
            backend: self.backend.clone(),
            progress: self.progress.clone(),
            page_url: page.map(|page| page.url.clone()).unwrap_or_default(),
            page_code: page.map(|page| page.code.clone()).unwrap_or_default(),
            asks_for_code: page.is_some_and(|page| page.asks_for_code),
            ..Default::default()
        }
    }
}

impl ChosenAgent {
    /// 开始安装并登录。已经在进行、或没有连着时不做任何事，返回 false。
    pub fn set_up_backend(self: &Arc<Self>, backend: &str) -> bool {
        self.update(|state| {
            let Some(client) = self.agent.client().filter(|_| state.backend_setup.is_none()) else { return false };
            let (codes, submitted) = mpsc::channel(MAX_CODES);
            let task = tokio::spawn(run(self.clone(), client, backend.to_owned(), submitted));
            state.backend_setup = Some(BackendSetup {
                backend: backend.to_owned(),
                progress: String::new(),
                page: None,
                codes,
                _task: AbortOnDropHandle::new(task),
            });
            state.problem = None;
            true
        })
    }

    /// 登录页给出的码。没有在等它时返回 false。
    pub fn submit_backend_code(&self, code: &str) -> bool {
        let state = self.state.lock().unwrap();
        state.backend_setup.as_ref().is_some_and(|setup| setup.codes.try_send(code.trim().to_owned()).is_ok())
    }

    pub fn cancel_backend_setup(&self) {
        self.update(|state| state.backend_setup = None);
    }

    fn setup_progress(&self, change: impl FnOnce(&mut BackendSetup)) {
        self.update(|state| state.backend_setup.as_mut().map(change));
    }
}

async fn run(chosen: Arc<ChosenAgent>, client: AgentClient, backend: String, codes: mpsc::Receiver<String>) {
    let result = set_up(&chosen, &client, &backend, codes).await;
    if let Err(error) = &result {
        tracing::warn!(target: "agent", %error, "a backend was not set up");
    }
    // 放弃之后这个任务已经停下，走不到这里：`backend_setup` 还是这一次的。
    chosen.update(|state| {
        state.backend_setup = None;
        if let Err(error) = &result {
            state.problem = Some(agent_error(error));
        }
    });
}

async fn set_up(
    chosen: &Arc<ChosenAgent>,
    client: &AgentClient,
    backend: &str,
    mut codes: mpsc::Receiver<String>,
) -> Result<(), AgentError> {
    let mut session = Session::start(client, backend, true).await?;
    loop {
        tokio::select! {
            step = session.next() => match step? {
                SetupStep::Progress(line) => chosen.setup_progress(|setup| setup.progress = line),
                SetupStep::Open(page) => {
                    if !page.is_open
                        && let Err(error) = chosen.options.shell.open_url(&page.url)
                    {
                        // 页面上还有这个地址，用户可以自己打开。
                        tracing::warn!(target: "agent", %error, "the login page was not opened");
                    }
                    chosen.setup_progress(|setup| setup.page = Some(page));
                }
                SetupStep::Done => break,
            },
            Some(code) = codes.recv() => session.submit(&code).await?,
        }
    }
    chosen.agent.refresh_settings().await?;
    // 现在的缺省执行层用不了，就换成刚装好的。没有换成的原因在 `problem`。
    if chosen.cannot_ask().is_some() {
        let change = pb::AgentSettingsChange { default_backend: Some(backend.to_owned()), ..Default::default() };
        let _ = chosen.change_settings(change).await;
    }
    Ok(())
}
