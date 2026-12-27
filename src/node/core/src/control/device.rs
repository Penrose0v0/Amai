//! 这台设备上的执行：把契约里的操作分给实时上下文、桌面、打开与命令四处，把结果写回契约。
//!
//! 读取屏幕与输入一次只做一件（一次点击和随后的截图不能被别的操作插进来）；命令与打开可以同时进行。

use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub;
use amai_contract::hub::DeviceCapability as Capability;
use amai_contract::hub::complete_request::Outcome;
use amai_contract::hub::device_operation::Action;
use futures::FutureExt;
use futures::future::BoxFuture;
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

use super::command::{self, Limits};
use super::desktop::{Desktop, blocking};
use super::failure::{Failure, Reason};
use super::link::Operator;
use super::opener::Opener;
use super::scope::Scope;
use super::text::require_plain;
use crate::platform::{CommandHost, Permission, PermissionSource};
use crate::seal::egress::EgressContext;

#[derive(Clone)]
pub(super) struct ThisDevice(pub Arc<Parts>);

pub(super) struct Parts {
    pub desktop: Desktop,
    pub opener: Opener,
    pub commands: Arc<dyn CommandHost>,
    pub permissions: Arc<dyn PermissionSource>,
    /// 读屏幕与输入排在这里。
    pub screen: Arc<Mutex<()>>,
}

impl Operator for ThisDevice {
    /// 次序固定；缺少系统权限的不列出。
    fn capabilities(&self) -> Vec<Capability> {
        let has = |permission| self.0.permissions.status(permission).allows();
        let mut able = vec![Capability::Open, Capability::Command];
        if has(Permission::ScreenRecording) {
            able.insert(0, Capability::View);
            if has(Permission::Accessibility) {
                able.push(Capability::Input);
            }
        }
        able
    }

    fn shell(&self) -> &'static str {
        self.0.commands.shell()
    }

    fn perform(&self, operation: hub::DeviceOperation, cancel: CancellationToken) -> BoxFuture<'static, Outcome> {
        let parts = self.0.clone();
        async move {
            let limit = Duration::from_secs(operation.timeout_seconds.max(1).unsigned_abs().into());
            let result = match operation.action {
                // 命令自己计时：到时要结束进程，并交回已有的输出。
                Some(Action::Run(action)) => parts.run(&action, limit, cancel).await.map(Outcome::from),
                action => parts.quick(action, limit, cancel).await,
            };
            result.unwrap_or_else(|failure| hub::DeviceFailure::from(failure).into())
        }
        .boxed()
    }
}

impl Parts {
    async fn quick(
        &self,
        action: Option<Action>,
        limit: Duration,
        cancel: CancellationToken,
    ) -> Result<Outcome, Failure> {
        let scope = Scope::new(cancel.child_token());
        let result = tokio::select! {
            result = tokio::time::timeout(limit, self.act(action, &scope)) => {
                result.unwrap_or_else(|_| Err(Failure::other("It took too long.")))
            }
            // 结果不会有人要了。
            () = cancel.cancelled() => Err(Failure::other("Cancelled.")),
        };
        // 到时或被取消：打字停下来，按下的键松开之后才算结束。
        scope.cancel.cancel();
        scope.settled().await;
        result
    }

    async fn act(&self, action: Option<Action>, scope: &Scope) -> Result<Outcome, Failure> {
        match action {
            Some(Action::ReadContext(_)) => {
                self.desktop.check_unlocked().await?;
                Ok(self.desktop.reader.context(None).await.into())
            }
            Some(Action::ReadScreen(_)) => {
                let _turn = self.screen.lock().await;
                Ok(self.desktop.screenshot().await?.into())
            }
            Some(Action::Input(action)) => {
                let scope = scope.with_turn(self.screen.clone().lock_owned().await);
                Ok(self.desktop.perform(&action, &scope).await?.into())
            }
            Some(Action::Open(action)) => {
                let (opener, cancel) = (self.opener.clone(), scope.cancel.clone());
                let opened = blocking(move || {
                    // 排队时已经放弃的不再打开。
                    if cancel.is_cancelled() { Err(Failure::other("Cancelled.")) } else { opener.open(&action) }
                });
                Ok(hub::OpenResult { app_name: opened.await??, ..Default::default() }.into())
            }
            Some(Action::Run(_)) | None => {
                let message = "This version of Amai does not know that operation.";
                Err(Failure::new(Reason::Unsupported, message))
            }
        }
    }

    async fn run(
        &self,
        action: &hub::RunAction,
        timeout: Duration,
        cancel: CancellationToken,
    ) -> Result<hub::RunResult, Failure> {
        require_plain(&action.command)?;
        let directory = match &*action.working_directory {
            "" => self.opener.home.clone(),
            directory => self.opener.absolute(directory)?,
        };
        if !blocking({
            let directory = directory.clone();
            move || directory.is_dir()
        })
        .await?
        {
            return Err(Failure::not_found("The working directory does not exist."));
        }
        let output =
            command::run(&self.commands, &action.command, &directory, timeout, Limits::default(), cancel).await;
        let output = output.map_err(|error| {
            tracing::warn!(kind = %error.kind(), "a command could not be started");
            Failure::other("The command could not be started.")
        })?;
        let screened = |text: &str| self.desktop.reader.gate.screened(text, &EgressContext::default());
        Ok(hub::RunResult {
            exit_code: output.exit_code,
            stdout: screened(&output.stdout),
            stderr: screened(&output.stderr),
            truncated: output.truncated,
            timed_out: output.timed_out,
            ..Default::default()
        })
    }
}

#[cfg(test)]
mod tests;
