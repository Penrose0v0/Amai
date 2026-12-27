//! 设备操控的设备一侧（ADR-0031）：得到授权的 Agent 经 Hub 在这台设备上读屏幕、打开东西、运行命令、点击与输入。
//!
//! 授权与批准在 Hub（用户在界面上决定），这里是另外两道关：
//!
//! - **开关**（[`DeviceControl`]）：用户在这台设备上打开之后才去连接 Hub，缺省是关的；
//! - **执行时的规则**：隐私排除、锁屏、密码输入、系统的授权框、能运行命令的应用、Amai 自己的窗口。判断不了的都拒绝。
//!
//! 系统接口由平台适配层实现（[`crate::platform::ControlSources`]），规则都在这里。命令、路径、输入的文字与屏幕内容
//! 不写进日志与错误。

mod apps;
mod command;
mod desktop;
mod device;
mod failure;
mod inert;
pub mod keys;
mod ledger;
mod link;
mod opener;
mod scope;
mod text;

pub use inert::inert;

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use amai_contract::node as pb;
use tokio::sync::{Mutex, watch};

use self::desktop::Desktop;
use self::device::{Parts, ThisDevice};
use self::link::{Link, Timing};
use self::opener::Opener;
use crate::clock::Clock;
use crate::hub::HubClient;
use crate::node::screen_context::ScreenReader;
use crate::node::shell::Shell;
use crate::perception::live::LiveContext;
use crate::platform::{Platform, Subscription, SystemEvent};
use crate::preferences::{Preference, PreferenceError, PreferenceStore, keys::DEVICE_CONTROL};

/// 停下时最多等进行中的操作这么久：中止一条命令至多要几秒。
const STOP_LIMIT: Duration = Duration::from_secs(10);
const SETTLE: Duration = Duration::from_millis(700);

pub struct DeviceControlOptions<'a> {
    pub hub: HubClient,
    pub platform: &'a Platform,
    pub live: Arc<LiveContext>,
    pub reader: ScreenReader,
    pub shell: Arc<dyn Shell>,
    pub preferences: Arc<dyn PreferenceStore>,
    pub clock: Arc<dyn Clock>,
    /// 用户的主目录。
    pub home: PathBuf,
}

/// 开关，以及开着时到 Hub 的连接。
pub struct DeviceControl {
    preferences: Arc<dyn PreferenceStore>,
    status: Arc<watch::Sender<pb::DeviceControl>>,
    link: Arc<Link<ThisDevice>>,
    /// Node 在运行。开关一次只动一下。
    running: Mutex<bool>,
    _system: Subscription,
}

impl DeviceControl {
    pub fn new(options: DeviceControlOptions) -> Self {
        let DeviceControlOptions { hub, platform, live, reader, shell, preferences, clock, home } = options;
        let control = &platform.control;
        let device = ThisDevice(Arc::new(Parts {
            desktop: Desktop {
                reader,
                windows: live,
                frontmost: platform.frontmost.clone(),
                secure_input: platform.secure_input.clone(),
                session: control.session.clone(),
                input: control.input.clone(),
                shell,
                own_pid: std::process::id(),
                settle: SETTLE,
                ledger: Default::default(),
            },
            opener: Opener { workspace: control.workspace.clone(), home },
            commands: control.commands.clone(),
            permissions: platform.permissions.clone(),
            screen: Arc::default(),
        }));
        let allowed = preferences.flag(DEVICE_CONTROL).unwrap_or(false);
        let status = Arc::new(watch::Sender::new(pb::DeviceControl { allowed, ..Default::default() }));
        let link = Arc::new(Link::new(Arc::new(hub), device, Timing::default(), clock, status.clone()));
        let system = platform.system.subscribe({
            let link = Arc::downgrade(&link);
            Arc::new(move |event| {
                if matches!(event, SystemEvent::DidWake | SystemEvent::NetworkChanged)
                    && let Some(link) = link.upgrade()
                {
                    link.nudge();
                }
            })
        });
        Self { preferences, status, link, running: Mutex::new(false), _system: system }
    }

    pub fn status(&self) -> watch::Receiver<pb::DeviceControl> {
        self.status.subscribe()
    }

    /// 按用户上次的选择开始。
    pub async fn start(&self) {
        let mut running = self.running.lock().await;
        *running = true;
        if self.status.borrow().allowed {
            self.link.start().await;
        }
    }

    /// 断开，等进行中的操作中止。之后打开开关也不再连接。
    pub async fn stop(&self) {
        let mut running = self.running.lock().await;
        *running = false;
        self.disconnect().await;
    }

    /// 打开或关上。打开时先存好才生效；关上时先断开、中止进行中的操作，没有存成也已经关了，但仍报错：下次启动又会是开的。
    pub async fn set_allowed(&self, allowed: bool) -> Result<pb::DeviceControl, PreferenceError> {
        let running = self.running.lock().await;
        let save = || self.preferences.set(DEVICE_CONTROL, Preference::Boolean(allowed));
        if allowed {
            save()?;
        }
        self.status.send_if_modified(|status| std::mem::replace(&mut status.allowed, allowed) != allowed);
        if !allowed {
            self.disconnect().await;
            save()?;
        } else if *running {
            self.link.start().await;
        }
        Ok(self.status.borrow().clone())
    }

    /// Hub 就绪了：不等退避，现在就连。
    pub fn hub_ready(&self) {
        self.link.nudge();
    }

    async fn disconnect(&self) {
        if tokio::time::timeout(STOP_LIMIT, self.link.stop()).await.is_err() {
            tracing::error!(target: "device_control", "an operation did not stop in time");
            self.status.send_modify(|status| status.state = pb::DeviceControlState::Unspecified.into());
        }
    }
}

#[cfg(test)]
pub(crate) mod testing;
