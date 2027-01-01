//! 新版本与升级。
//!
//! 有没有新版本由核心定时检查（`amai_node_core::update`），怎样安装各平台不同：macOS 交给 Homebrew，Windows 下载并运行签过名的
//! 安装包。共同的是次序：请用户确认，做好应用还能照常运行时能做的准备，收尾，启动安装，退出，由安装的一方重新打开应用。

#[cfg(target_os = "macos")]
#[path = "update/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "update/windows.rs"]
mod system;

use amai_contract::node as pb;
use amai_node_core::update::{ReleaseFeed, UpdateChecker};
use futures::future::BoxFuture;
use tokio::sync::{Mutex, watch};

pub(crate) use system::SystemInstaller;
#[cfg(windows)]
pub(crate) use system::is_configured;

/// 菜单与页面要显示的。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UpdateState {
    /// 比正在运行的更新的正式版本。
    pub available: Option<String>,
    /// 能不能原地升级。不能时引导到下载页面（开发构建、手动下载的副本）。
    pub can_install: bool,
    /// 用户确认了，正在下载、准备安装。
    pub is_installing: bool,
    /// 上一次升级没有成功，用户还没有确认知道了。
    pub failure: Option<UpdateFailure>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdateFailure {
    /// 要升级到的版本。
    pub version: String,
    /// 安装的一方给出的说明，可能为空。
    pub detail: String,
}

impl UpdateState {
    pub fn to_message(&self) -> pb::Update {
        pb::Update {
            available_version: self.available.clone().unwrap_or_default(),
            can_install: self.can_install,
            failed_version: self.failure.as_ref().map(|failure| failure.version.clone()).unwrap_or_default(),
            ..Default::default()
        }
    }
}

/// 启动安装。应用已经收尾；成功之后要立即退出。失败时给出说明。
pub(crate) type Launch = Box<dyn FnOnce() -> Result<(), String> + Send>;

/// 一个平台安装新版本的办法。
pub(crate) trait Installer: ReleaseFeed {
    fn can_install(&self) -> bool;
    /// 上一次升级的失败。读过之后不再返回。
    fn take_failure(&self) -> Option<UpdateFailure>;
    /// 应用照常运行时能做的准备（下载、核对签名）。失败时给出说明，应用不受影响。
    fn prepare(&self, version: &str) -> BoxFuture<'_, Result<Launch, String>>;
}

/// 升级途中要外壳做的事。
pub(crate) trait Host: Sync {
    /// 请用户确认升级到这个版本。
    fn confirm(&self, version: &str) -> BoxFuture<'_, bool>;
    /// 收尾：停止采集，把已经采到的保存好，关掉本机的 Hub。
    fn finish(&self) -> BoxFuture<'_, ()>;
    /// 收尾之后立即退出。
    fn exit(&self);
    /// 收尾之后重新打开应用。
    fn reopen(&self);
    fn open_downloads(&self);
}

pub(crate) struct Updates {
    installer: Box<dyn Installer>,
    checker: UpdateChecker,
    state: watch::Sender<UpdateState>,
    /// 一次只安装一个：确认框开着、正在下载时再点一次没有作用。
    installing: Mutex<()>,
}

impl Updates {
    pub fn new(installer: Box<dyn Installer>, running_version: &str) -> Self {
        let state = UpdateState {
            can_install: installer.can_install(),
            failure: installer.take_failure(),
            ..UpdateState::default()
        };
        Self {
            installer,
            checker: UpdateChecker::new(running_version),
            state: watch::Sender::new(state),
            installing: Mutex::new(()),
        }
    }

    pub fn state(&self) -> watch::Receiver<UpdateState> {
        self.state.subscribe()
    }

    /// 定时检查，一直运行。
    pub async fn run(&self) {
        let mut available = self.checker.available();
        let follow = async {
            while available.changed().await.is_ok() {
                let version = available.borrow_and_update().clone();
                self.state.send_modify(|state| state.available = version);
            }
        };
        tokio::join!(self.checker.run(&*self.installer), follow);
    }

    pub fn dismiss_failure(&self) {
        self.state.send_if_modified(|state| state.failure.take().is_some());
    }

    pub async fn install(&self, host: &dyn Host) {
        let Ok(_installing) = self.installing.try_lock() else { return };
        let Some(version) = self.state.borrow().available.clone() else { return };
        if !self.installer.can_install() {
            host.open_downloads();
            return;
        }
        if !host.confirm(&version).await {
            return;
        }
        self.state.send_modify(|state| (state.is_installing, state.failure) = (true, None));
        let launch = match self.installer.prepare(&version).await {
            Ok(launch) => launch,
            Err(detail) => {
                tracing::warn!(version, "the update could not be prepared");
                let failure = Some(UpdateFailure { version, detail });
                self.state.send_modify(|state| (state.is_installing, state.failure) = (false, failure));
                return;
            }
        };
        host.finish().await;
        match launch() {
            Ok(()) => host.exit(),
            Err(detail) => {
                // 已经收尾，不能接着运行：照常重新打开，失败的记录让菜单说明原因。
                tracing::error!(version, detail, "the update could not be started");
                host.reopen();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex as SyncMutex};

    use bytes::Bytes;

    use super::*;

    /// 记下先后做了什么。
    #[derive(Clone, Default)]
    struct Log(Arc<SyncMutex<Vec<&'static str>>>);

    impl Log {
        fn note(&self, step: &'static str) {
            self.0.lock().unwrap().push(step);
        }
        fn take(&self) -> Vec<&'static str> {
            std::mem::take(&mut self.0.lock().unwrap())
        }
    }

    struct FakeInstaller {
        log: Log,
        can_install: bool,
        prepare: Result<Result<(), String>, String>,
        /// 准备之前等在这里：看下载期间的状态。
        gate: Arc<tokio::sync::Semaphore>,
    }

    impl ReleaseFeed for FakeInstaller {
        fn latest_release(&self) -> BoxFuture<'_, Option<Bytes>> {
            Box::pin(async { Some(Bytes::from_static(br#"{"tag_name":"v0.6.0"}"#)) })
        }
    }

    impl Installer for FakeInstaller {
        fn can_install(&self) -> bool {
            self.can_install
        }
        fn take_failure(&self) -> Option<UpdateFailure> {
            None
        }
        fn prepare(&self, version: &str) -> BoxFuture<'_, Result<Launch, String>> {
            assert_eq!(version, "0.6.0");
            self.log.note("prepare");
            let (log, prepared, gate) = (self.log.clone(), self.prepare.clone(), self.gate.clone());
            Box::pin(async move {
                let _permit = gate.acquire().await;
                prepared.map(|launched| -> Launch {
                    Box::new(move || {
                        log.note("launch");
                        launched
                    })
                })
            })
        }
    }

    struct FakeHost {
        log: Log,
        confirms: bool,
    }

    impl Host for FakeHost {
        fn confirm(&self, _: &str) -> BoxFuture<'_, bool> {
            self.log.note("confirm");
            Box::pin(std::future::ready(self.confirms))
        }
        fn finish(&self) -> BoxFuture<'_, ()> {
            self.log.note("finish");
            Box::pin(std::future::ready(()))
        }
        fn exit(&self) {
            self.log.note("exit");
        }
        fn reopen(&self) {
            self.log.note("reopen");
        }
        fn open_downloads(&self) {
            self.log.note("open downloads");
        }
    }

    async fn updates(can_install: bool, prepare: Result<Result<(), String>, String>) -> (Updates, Log) {
        let (updates, log, _) = gated_updates(can_install, prepare, 1).await;
        (updates, log)
    }

    async fn gated_updates(
        can_install: bool,
        prepare: Result<Result<(), String>, String>,
        permits: usize,
    ) -> (Updates, Log, Arc<tokio::sync::Semaphore>) {
        let (log, gate) = (Log::default(), Arc::new(tokio::sync::Semaphore::new(permits)));
        let installer = FakeInstaller { log: log.clone(), can_install, prepare, gate: gate.clone() };
        let updates = Updates::new(Box::new(installer), "0.5.0");
        let mut state = updates.state();
        tokio::select! {
            () = updates.run() => unreachable!(),
            state = state.wait_for(|state| state.available.is_some()) => {
                assert_eq!(state.unwrap().available.as_deref(), Some("0.6.0"));
            }
        }
        (updates, log, gate)
    }

    #[tokio::test(start_paused = true)]
    async fn an_update_is_prepared_before_the_app_winds_down() {
        let (updates, log) = updates(true, Ok(Ok(()))).await;
        updates.install(&FakeHost { log: log.clone(), confirms: true }).await;
        assert_eq!(log.take(), ["confirm", "prepare", "finish", "launch", "exit"]);

        updates.install(&FakeHost { log: log.clone(), confirms: false }).await;
        assert_eq!(log.take(), ["confirm"]);
    }

    #[tokio::test(start_paused = true)]
    async fn a_failed_download_leaves_the_app_running() {
        let (updates, log) = updates(true, Err("no network".into())).await;
        updates.install(&FakeHost { log: log.clone(), confirms: true }).await;
        assert_eq!(log.take(), ["confirm", "prepare"]);
        let state = updates.state().borrow().clone();
        assert_eq!(state.failure, Some(UpdateFailure { version: "0.6.0".into(), detail: "no network".into() }));
        // 还能再试一次。
        assert_eq!(state.available.as_deref(), Some("0.6.0"));
        assert_eq!(state.to_message().failed_version, "0.6.0");

        updates.dismiss_failure();
        assert_eq!(updates.state().borrow().failure, None);
    }

    #[tokio::test(start_paused = true)]
    async fn a_download_in_progress_is_shown_until_it_ends() {
        let (updates, log, gate) = gated_updates(true, Err("no network".into()), 0).await;
        let host = FakeHost { log: log.clone(), confirms: true };
        let mut state = updates.state();
        assert!(!state.borrow_and_update().is_installing);
        let follow = async {
            assert!(state.wait_for(|state| state.is_installing).await.unwrap().failure.is_none());
            // 其间再点一次没有作用。
            updates.install(&host).await;
            gate.add_permits(1);
        };
        tokio::join!(updates.install(&host), follow);
        assert_eq!(log.take(), ["confirm", "prepare"]);
        let state = updates.state().borrow().clone();
        assert!(!state.is_installing && state.failure.is_some());
    }

    #[tokio::test(start_paused = true)]
    async fn an_installer_that_does_not_start_reopens_the_app() {
        let (updates, log) = updates(true, Ok(Err("denied".into()))).await;
        updates.install(&FakeHost { log: log.clone(), confirms: true }).await;
        assert_eq!(log.take(), ["confirm", "prepare", "finish", "launch", "reopen"]);
    }

    #[tokio::test(start_paused = true)]
    async fn copies_that_cannot_update_themselves_point_to_the_downloads() {
        let (updates, log) = updates(false, Ok(Ok(()))).await;
        updates.install(&FakeHost { log: log.clone(), confirms: true }).await;
        assert_eq!(log.take(), ["open downloads"]);
        assert!(!updates.state().borrow().can_install);
    }
}
