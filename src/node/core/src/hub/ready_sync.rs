//! Hub 每次就绪之后要在它上面做一遍的事：导入凭据、读设置、给出助手授权的初始值、补签 MCP 令牌、设定网络监听。
//!
//! 应用启动的那一刻 Hub 多半还不能调用，之后也可能重新启动或暂时连不上。所以每次就绪都从头做一遍，每一步都能重复做；
//! 各步互不等待，失败的按退避一直重试到成功，Hub 不可用时停下来。

use std::collections::HashMap;
use std::io;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use connectrpc::ConnectError;
use futures::future::BoxFuture;
use tokio_util::task::AbortOnDropHandle;

use super::errors::HubError;
use crate::preferences::PreferenceError;

pub mod assistant_grants;
pub mod network_access;
pub mod secrets_import;

const FIRST_RETRY: Duration = Duration::from_secs(1);
const LONGEST_RETRY: Duration = Duration::from_secs(60);

/// 一步没有完成。会写进日志，所以只有类别，没有路径与内容。
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum SyncError {
    #[error(transparent)]
    Hub(#[from] HubError),
    /// 这台设备上的文件或偏好没有读写成功。
    #[error("local storage: {0}")]
    Local(io::ErrorKind),
}

impl From<io::Error> for SyncError {
    fn from(error: io::Error) -> Self {
        Self::Local(error.kind())
    }
}

impl From<PreferenceError> for SyncError {
    fn from(PreferenceError(error): PreferenceError) -> Self {
        error.into()
    }
}

impl From<SyncError> for ConnectError {
    fn from(error: SyncError) -> Self {
        match error {
            SyncError::Hub(error) => error.into(),
            SyncError::Local(_) => Self::internal(error.to_string()),
        }
    }
}

/// 要做的一步。
pub struct Step {
    name: &'static str,
    run: Box<dyn Fn() -> BoxFuture<'static, Result<(), SyncError>> + Send + Sync>,
    /// 重做时，换掉的那一次可能还没有停下来。拿到它才开始，同一步不会有两次同时在做。
    turn: tokio::sync::Mutex<()>,
}

impl Step {
    pub fn new<Run, Work>(name: &'static str, run: Run) -> Self
    where
        Run: Fn() -> Work + Send + Sync + 'static,
        Work: Future<Output = Result<(), SyncError>> + Send + 'static,
    {
        Self { name, run: Box::new(move || Box::pin(run())), turn: tokio::sync::Mutex::default() }
    }

    async fn until_done(&self) {
        let _turn = self.turn.lock().await;
        let mut attempt = 0;
        while let Err(error) = (self.run)().await {
            attempt += 1;
            let delay = retry_delay(attempt);
            tracing::warn!(target: "hub.sync", step = self.name, attempt, %error, retry_seconds = delay.as_secs(), "a step failed");
            tokio::time::sleep(delay).await;
        }
    }
}

/// 第 `attempt` 次失败之后等多久：1、2、4……60 秒。
fn retry_delay(attempt: u32) -> Duration {
    FIRST_RETRY.saturating_mul(1 << (attempt - 1).min(6)).min(LONGEST_RETRY)
}

/// 释放即停止。
pub struct ReadySync {
    steps: Vec<Arc<Step>>,
    /// 这次就绪之后开始的各步。`None`：Hub 现在不可用。
    running: Mutex<Option<HashMap<&'static str, AbortOnDropHandle<()>>>>,
}

impl ReadySync {
    pub fn new(steps: impl IntoIterator<Item = Step>) -> Self {
        Self { steps: steps.into_iter().map(Arc::new).collect(), running: Mutex::default() }
    }

    /// Hub 可以调用了：全部从头做一遍，还在做（或在等重试）的重新开始。在 tokio 运行时里调用。
    pub fn hub_ready(&self) {
        let running = self.steps.iter().map(|step| (step.name, start(step))).collect();
        *self.running.lock().unwrap() = Some(running);
    }

    /// Hub 不可用了：不再重试，等下一次就绪。
    pub fn hub_gone(&self) {
        *self.running.lock().unwrap() = None;
    }

    /// 只重做一步：它用到的设置变了。Hub 不可用时什么都不做，就绪之后本来就会做。
    pub fn rerun(&self, name: &str) {
        let Some(step) = self.steps.iter().find(|step| step.name == name) else { return };
        if let Some(running) = &mut *self.running.lock().unwrap() {
            running.insert(step.name, start(step));
        }
    }
}

fn start(step: &Arc<Step>) -> AbortOnDropHandle<()> {
    let step = step.clone();
    AbortOnDropHandle::new(tokio::spawn(async move { step.until_done().await }))
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicU32, Ordering};

    use tokio::time::Instant;

    use super::*;
    use crate::hub::errors::HubTransportError;

    fn unreachable() -> SyncError {
        HubError::from(HubTransportError::Unreachable(io::ErrorKind::ConnectionRefused)).into()
    }

    /// 前 `failures` 次失败的一步，记下每次开始的时刻。
    fn flaky(name: &'static str, failures: u32) -> (Step, Arc<Mutex<Vec<Instant>>>) {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let step = Step::new(name, {
            let calls = calls.clone();
            move || {
                let mut calls = calls.lock().unwrap();
                calls.push(Instant::now());
                let failed = calls.len() as u32 <= failures;
                async move { if failed { Err(unreachable()) } else { Ok(()) } }
            }
        });
        (step, calls)
    }

    /// 时钟是暂停的：别的任务都在等时才前进，睡过去就等于让它们做完这段时间里的事。
    async fn pass(seconds: u64) {
        tokio::time::sleep(Duration::from_secs(seconds)).await;
    }

    /// 刚开始的任务轮到了一次。
    async fn started() {
        tokio::time::sleep(Duration::from_millis(1)).await;
    }

    #[tokio::test(start_paused = true)]
    async fn a_failing_step_is_retried_with_growing_delays_until_it_succeeds() {
        let (step, calls) = flaky("settings", 9);
        let sync = ReadySync::new([step]);
        sync.hub_ready();
        pass(600).await;
        let calls = calls.lock().unwrap().clone();
        let delays: Vec<u64> = calls.windows(2).map(|pair| (pair[1] - pair[0]).as_secs()).collect();
        assert_eq!(delays, [1, 2, 4, 8, 16, 32, 60, 60, 60], "and nothing after the success");
    }

    #[tokio::test(start_paused = true)]
    async fn every_step_starts_over_when_the_hub_comes_back() {
        let (first, first_calls) = flaky("first", 0);
        let (second, second_calls) = flaky("second", 0);
        let sync = ReadySync::new([first, second]);
        pass(1).await;
        assert!(first_calls.lock().unwrap().is_empty(), "nothing runs before the hub is ready");
        for round in 1..=2 {
            sync.hub_ready();
            pass(1).await;
            assert_eq!((first_calls.lock().unwrap().len(), second_calls.lock().unwrap().len()), (round, round));
        }
    }

    #[tokio::test(start_paused = true)]
    async fn nothing_is_retried_while_the_hub_is_gone() {
        let (step, calls) = flaky("settings", u32::MAX);
        let sync = ReadySync::new([step]);
        sync.hub_ready();
        pass(4).await;
        sync.hub_gone();
        let before = calls.lock().unwrap().len();
        sync.rerun("settings");
        pass(600).await;
        assert_eq!(calls.lock().unwrap().len(), before);
        sync.hub_ready();
        started().await;
        assert_eq!(calls.lock().unwrap().len(), before + 1);
    }

    #[tokio::test(start_paused = true)]
    async fn a_single_step_can_be_redone_and_a_failing_one_does_not_hold_up_the_others() {
        let (failing, failures) = flaky("failing", u32::MAX);
        let (healthy, calls) = flaky("healthy", 0);
        let sync = ReadySync::new([failing, healthy]);
        sync.hub_ready();
        started().await;
        assert_eq!(calls.lock().unwrap().len(), 1);
        let before = failures.lock().unwrap().len();
        sync.rerun("healthy");
        sync.rerun("unknown");
        started().await;
        assert_eq!(calls.lock().unwrap().len(), 2);
        assert_eq!(failures.lock().unwrap().len(), before, "the other step keeps its own schedule");
    }

    #[tokio::test(start_paused = true)]
    async fn two_runs_of_one_step_never_overlap() {
        let (active, most) = (Arc::new(AtomicU32::new(0)), Arc::new(AtomicU32::new(0)));
        let step = Step::new("slow", {
            let (active, most) = (active.clone(), most.clone());
            move || {
                let (active, most) = (active.clone(), most.clone());
                async move {
                    /// 任务被中止时也会减回去。
                    struct Active(Arc<AtomicU32>);
                    impl Drop for Active {
                        fn drop(&mut self) {
                            self.0.fetch_sub(1, Ordering::SeqCst);
                        }
                    }
                    most.fetch_max(active.fetch_add(1, Ordering::SeqCst) + 1, Ordering::SeqCst);
                    let _active = Active(active);
                    pass(5).await;
                    Ok(())
                }
            }
        });
        let sync = ReadySync::new([step]);
        for _ in 0..4 {
            sync.hub_ready();
            sync.rerun("slow");
            pass(1).await;
        }
        drop(sync);
        started().await;
        assert_eq!((active.load(Ordering::SeqCst), most.load(Ordering::SeqCst)), (0, 1));
    }
}
